//! `sim.Resources`: everything a system or a page reaches besides the world, one resource group
//! per field. A system lists the groups it reads in `Res(.{...})` and the ones it writes in
//! `ResMut(.{...})` (`ecs.zig`), by type, so each group is a struct type of its own. The
//! simulation's groups are named here, with the device's handles, which are SDL's, and what
//! the launch settled. What the UI works with that is its own is not here: it is the UI
//! context's (`ui_client`'s `InnerState`), or one node's (the pools).

const std = @import("std");
const settings = @import("./formats/settings.zig");
const roster = @import("./formats/roster.zig");
const save_file = @import("./formats/save_file.zig");
const Events = @import("./ecs.zig").Events;
const States = @import("./state.zig").States;
const sdl = @import("sdl3");
const Fonts = @import("./kernel/font.zig").Fonts;

/// This frame's input, fed by the host's event loop (`kernel/input.zig`).
pub const Input = @import("./kernel/input.zig").Input;
/// The cursor the build asks for this frame, which the host applies (`kernel/cursor.zig`).
pub const Cursor = @import("./kernel/cursor.zig").State;

/// This frame's two timesteps and the run's clock (`kernel/time.zig`).
pub const Time = @import("./kernel/time.zig").Time;
/// The run's event feed, newest first, shown in the HUD log panel (`kernel/log.zig`).
pub const Log = @import("./kernel/log.zig").Log;
/// The simulation's one source of chance (`kernel/random.zig`).
pub const Random = @import("./kernel/random.zig");
/// The player's settings (`formats/settings.zig`): the run's difficulty is `Settings.difficulty`.
pub const Settings = settings.Settings;
pub const Difficulty = settings.Difficulty;
/// What each save slot's file holds (`formats/save_file.zig`).
pub const SaveSlots = save_file.SaveSlots;
/// The loaded roster: its definitions and what is worked out from them (`formats/roster.zig`).
pub const Catalog = roster.Catalog;

/// The host's doors to the disk: its I/O, through which the `reload` system re-reads the roster's
/// files and the save handlers write and read the saves, and the saves folder, which the host
/// opens at launch. Both null in a rig built by hand, where nothing reloads or saves.
pub const Disk = struct {
    io: ?std.Io = null,
    saves_dir: ?std.Io.Dir = null,
};

/// The developer harnesses the environment asks for, read once at launch (`fromEnv`, in
/// `main.zig`). `HA_FIXTURE` names a fixture to render instead of the game; `HA_DEBUG_PAGE` opens
/// the template-audit page, on the entry it names if it names one. Under either, the player's
/// settings file is neither read nor written.
pub const Dev = struct {
    /// The fixture `HA_FIXTURE` names, or null when it is unset or empty.
    fixture: ?[]const u8 = null,
    /// `HA_DEBUG_PAGE`'s value when it opens the page: set, and not empty, `0` or `false`.
    debug_page: ?[]const u8 = null,

    pub fn fromEnv(environ: *const std.process.Environ.Map) Dev {
        const fixture = environ.get("HA_FIXTURE") orelse "";
        const debug = environ.get("HA_DEBUG_PAGE") orelse "";
        const off = debug.len == 0 or std.mem.eql(u8, debug, "0") or std.ascii.eqlIgnoreCase(debug, "false");
        return .{
            .fixture = if (fixture.len > 0) fixture else null,
            .debug_page = if (off) null else debug,
        };
    }

    /// Whether a harness runs instead of the game.
    pub fn harness(self: Dev) bool {
        return self.fixture != null or self.debug_page != null;
    }
};

pub const Resources = struct {
    time: Time = .{},
    log: Log = .{},
    random: Random = .{},
    settings: Settings = .{},
    catalog: Catalog = Catalog.empty,
    disk: Disk = .{},
    saves: SaveSlots = .{},
    /// The events (`events.zig`): written and read through the `EventWriter` and `EventReader`
    /// params; `update()` opens each frame.
    events: Events = .{},
    /// The run's state (`state.zig`): requested by the transition systems through `set`,
    /// applied by `schedule.tick`, read by the UI. Begins on the title.
    states: States = .{},

    // The device and what the launch settled, set once at launch (`main.zig`'s `setup`). The
    // handles are undefined in a rig built by hand, which has no window: such a rig builds no
    // text, image or svg.

    /// The multi-size monospace text backend (`kernel/font.zig`): measure and render at any point
    /// size, one cached `ttf.Font` per size. Held by pointer, owned by `App`.
    font: *Fonts = undefined,
    renderer: *const sdl.render.Renderer = undefined,
    window: sdl.video.Window = undefined,
    /// The sprite sheet of capital-good icons (`assets.icons`, a 2×2 grid), decoded once at
    /// launch; the UI samples cells from it by source rect (`ui_client.icon_sprite`).
    icons: sdl.render.Texture = undefined,
    /// A counter the host loop advances each time SDL reports the renderer's targets or device
    /// reset or lost, when every uploaded texture is dead. The text cache keys on it, so a
    /// texture uploaded under an older generation is never blitted, and a cached slot tells an
    /// ordinary invalidation (free the old texture) from one after a reset (abandon the handle:
    /// freeing it would be a double free). It saturates and never wraps.
    renderer_generation: u32 = 0,
    /// This build is the Act I demo (`zig build -Ddemo`): the Act I curtain leads to the
    /// thank-you instead of to Act II.
    demo: bool = false,
    /// The developer harnesses asked for at launch.
    dev: Dev = .{},
    /// The process environment, owned by `main`'s `std.process.Init` and outliving every
    /// frame; null (every variable unset) in a rig built by hand.
    environ: ?*const std.process.Environ.Map = null,

    /// The reduced-motion preference: off unless `HA_REDUCED_MOTION` asks for it, resolved once
    /// at launch. Under it an optional transition snaps to its end state; functional progress,
    /// state changes and focus cues stay visible.
    reduced_motion: bool = false,

    // What passes between the host loop and the UI each frame.

    /// This frame's input, fed by the host's event loop.
    input: Input = .{},
    /// The cursor the build asks for this frame; the host applies it after the build.
    cursor: Cursor = .{},
};
