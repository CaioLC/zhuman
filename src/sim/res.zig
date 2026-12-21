//! `sim.Resources`
const std = @import("std");
const comp = @import("./components.zig");
const logmod = @import("./kernel/log.zig");
const rostermod = @import("./formats/roster.zig");
const Events = @import("./ecs.zig").Events;
const Tag = @import("./ecs.zig").Tag;
const market = @import("./market.zig");
const States = @import("./state.zig").States;
const config = @import("./formats/config.zig");

/// In-game hours to game-seconds (a day is 24h mapped onto `Config.secs_per_day`). Action
/// durations are authored in hours (`Requires.hours`), human-readable on the tiles, and ticked
/// in game-seconds (`Busy.remaining`).
pub fn hours_to_secs(h: f32, secs_per_day: f32) f32 {
    return h * secs_per_day / 24.0;
}

/// This frame's two timesteps, written by the host loop before systems run. `real_dt` drives
/// host concerns such as roster watching and UI motion; `dt` is real time multiplied by the
/// selected simulation speed, or zero while paused.
pub const Time = struct {
    real_dt: f32 = 0,
    dt: f32 = 0,
};

/// How hard the land is (`formats/config.zig`, with the game's other knobs). The run's active
/// difficulty is `Sim.difficulty`; `Requested.difficulty` is the one the player has chosen,
/// which becomes active when a run begins and at each day boundary.
pub const Difficulty = config.Difficulty;


/// What the player has asked of the simulation, written by the host each frame from its
/// settings before the tick. Nothing in the sim acts on it directly: `begin_run` and the day
/// boundary (`advance_clock`) copy it into the run.
pub const Requested = struct {
    /// The difficulty chosen in the settings panel: active from a new run's first breath, and
    /// in a run under way from the next day onward.
    difficulty: Difficulty = .temperate,
};

/// How tired an agent is: rested, weary (labor yields `Config.weary_yield`), spent. The band of
/// a vigor is its fraction against the two thresholds, `Config.condition(vigor.v / vigor.max)`.
/// One vocabulary for the condition word, the vigor chip's tone, the "you feel weak" log lines
/// and labor's yield step. Nothing remembers it: a crossing is the band before a change to the
/// vigor against the band after, taken where the vigor changes. `metabolize` reports its own as
/// `BandCrossed`; `actions.begin` and `capital.begin` carry theirs on `WorkBegun.weary`, because
/// the log words labor's toll ("You feel weak. Work will yield less.") apart from hunger ("You
/// feel weak with hunger.").
pub const Band = enum {
    alive,
    weary,
    spent,

    /// A band change: where the agent was and where it is now.
    pub const Crossing = struct { from: Band, to: Band };

    /// The crossing from `was` to `now`, or null when the band held.
    pub fn crossing(was: Band, now: Band) ?Crossing {
        if (was == now) return null;
        return .{ .from = was, .to = now };
    }

    /// Whether a crossing is the first step out of `alive`: what `WorkBegun.weary` says.
    pub fn wearied(c: ?Crossing) bool {
        const step = c orelse return false;
        return step.from == .alive and step.to != .alive;
    }
};

/// The simulation's tuning (`formats/config.zig`), held as `Resources.config`.
pub const Config = config.Config;


/// The run: everything the simulation writes that isn't a component. `reset` starts a fresh
/// one, clearing every field here, which is the point of the grouping.
pub const Sim = struct {
    /// Seconds of game time elapsed this run, advanced while the actor lives (see
    /// `advance_clock`). Drives the day counter.
    elapsed: f32 = 0,
    /// Newest-first event feed shown in the HUD log panel; one feed for the run.
    log: logmod.Log = .{},
    /// The player has successfully begun at least one action this run. Set by
    /// `actions.begin_labor`; run-progression memory.
    tutorial_done: bool = false,
    /// The simulation's one source of chance: every uncertain outcome is rolled against this,
    /// so every actor draws uncertainty from the same stream. Reached through
    /// `Resources.random()`.
    prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0),
    /// Eligibility transition memory: the buildings, by tag, whose prerequisite has been seen
    /// satisfied this run. The `systems.track_reach` tick adds a building the first time and logs
    /// "A new recipe is within reach" exactly once; because it is sim state (not UI), tab switches,
    /// filters, sorts and rebuilds never touch it, so the line cannot repeat. A tag outlasts a
    /// roster reload. Cleared by `reset`.
    reach_seen: std.EnumSet(Tag) = .empty,

    /// The Passerby encounter: the run's one Act I counterparty as a clock-driven state
    /// machine (absent/approaching/present/departed, a stable visit `id`, and a finite
    /// per-visit satchel). Ticked each frame by the passerby system (`passerby.tick`) off the
    /// sim clock (never a hardcoded day); the UI reads it. Cleared by `reset`.
    encounter: market.Encounter = .{},

    /// The Act II Coin Merchant's visits: present or away, a visit identity, the time left,
    /// and the lots sold this visit. Ticked by the `merchant` system in Act II and dealt with by
    /// `merchant_deal` (`systems/merchant.zig`); the merchant dialog and strip read it.
    merchant: market.merchant.Visit = .{},

    /// The Exchange: Act II's milestone, `standing` once it is raised (the settlement then
    /// reads as Act III). Raised by `systems/exchange.zig`. Cleared by `reset`.
    exchange: market.exchange.State = .{},

    /// The settlement's population: a stand-in number (`docs/roadmap.md`). The Exchange's unlock
    /// and the Act II header read it; a fixture sets it to reach every state of the Exchange card.
    population: f32 = 48,

    /// The difficulty this run's terms are computed at (`Difficulty`): set from
    /// `Requested.difficulty` by `begin_run` and at each day boundary by `advance_clock`, and
    /// kept by a save.
    difficulty: Difficulty = .temperate,

    /// Begin a fresh run. The prng is carried over on purpose: rewinding it would make every
    /// run replay the first one's luck.
    pub fn reset(self: *Sim) void {
        self.* = .{ .prng = self.prng };
    }
};

/// The opening line every run begins with; the log words `RunStarted` as it.
pub const opening_line = "You wake alone. Cold. Hungry.";

/// Global data available to all game systems and UI
pub const Resources = struct {
    sim: Sim = .{},
    config: Config = .{},
    time: Time = .{},
    requested: Requested = .{},
    catalog: rostermod.Catalog = rostermod.Catalog.empty,
    /// The events (`events.zig`). Written through `events.writer(T)` or an
    /// `EventWriter(T)` param, read by the handler and log systems with their stored cursors;
    /// `update()` opens each frame.
    events: Events = .{},
    /// The run's state (`state.zig`): requested by the transition systems through `set`,
    /// applied by `schedule.tick`, read by the UI. Begins on the title.
    states: States = .{},
    /// The host's I/O, through which the `reload` system re-reads the roster's files and the save
    /// handlers write and read the saves; null in a rig built by hand, where nothing reloads or
    /// saves.
    io: ?std.Io = null,
    /// The saves folder, which holds the files of `saves`; the host opens it at launch. Null when
    /// the host has none, and in a rig built by hand: nothing saves.
    saves_dir: ?std.Io.Dir = null,
    /// The allocator a save or a load works in, the host's, set at launch; null in a rig built by
    /// hand, where nothing saves.
    gpa: ?std.mem.Allocator = null,

    /// A `std.Random` over `sim.prng`: call `.float(f32)`, `.boolean()`, etc. on it.
    pub fn random(self: *Resources) std.Random {
        return self.sim.prng.random();
    }
};

/// The save slots: `slot_count` files in the saves folder (`Resources.saves_dir`), one run each,
/// as `save_file.zig` writes it. `systems/save.zig` writes and reads them (`RunSave`, `RunLoad`);
/// the host lists what each holds.
pub const saves = struct {
    pub const slot_count = 3;

    const files = [slot_count][]const u8{ "slot1.zon", "slot2.zon", "slot3.zon" };

    /// The file of slot `i` in the saves folder.
    pub fn slotFile(i: usize) []const u8 {
        return files[i];
    }
};

test "a band is the vigor fraction against the two thresholds, and a crossing a change of band" {
    const cfg = Config{};
    var vigor = comp.Vigor{ .v = 10, .max = 10 };
    const rested = cfg.condition(vigor.v / vigor.max);
    try std.testing.expectEqual(Band.alive, rested);
    try std.testing.expect(Band.crossing(rested, rested) == null);
    vigor.v = 3.4; // below the WEARY 35%
    const weary = cfg.condition(vigor.v / vigor.max);
    try std.testing.expectEqual(Band.Crossing{ .from = .alive, .to = .weary }, Band.crossing(rested, weary).?);
    vigor.v = 1.0; // below the SPENT 12%
    const spent = cfg.condition(vigor.v / vigor.max);
    try std.testing.expectEqual(Band.Crossing{ .from = .weary, .to = .spent }, Band.crossing(weary, spent).?);
    try std.testing.expectEqual(Band.Crossing{ .from = .spent, .to = .alive }, Band.crossing(spent, rested).?);
}

test "wearied is a fall out of alive, and nothing else" {
    try std.testing.expect(Band.wearied(.{ .from = .alive, .to = .weary }));
    try std.testing.expect(Band.wearied(.{ .from = .alive, .to = .spent }));
    try std.testing.expect(!Band.wearied(.{ .from = .weary, .to = .spent }));
    try std.testing.expect(!Band.wearied(.{ .from = .weary, .to = .alive }));
    try std.testing.expect(!Band.wearied(null));
}

