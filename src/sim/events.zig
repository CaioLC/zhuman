//! The simulation's events: the store's namespace (`ecs.Events(@This(), ReaderId)`, held on
//! `sim.Resources.events`). Every public struct here is an event, plain fixed-size data: it names
//! an agent by its entity, a good or a building by its tag (`ecs.Tag`), a recipe by its id held
//! inline (`kernel/text.zig`'s `Id`), a roster file by its `roster.File`, an amount by number,
//! the goods an action moved by a `Receipt` (`event_data.zig`), and a web address or a line of
//! text held inline (`Inline`).
//!
//! A system writes an event through an `EventWriter(T)` param and reads one through an
//! `EventReader(T, id)` param. The UI, the host and the developer's harnesses run outside the
//! schedule: they write through `events.writer(T)` and read with cursors of their own.

const ecs = @import("ecs");
const comp = @import("./components.zig");
const log = @import("./kernel/log.zig");
const GameState = @import("./state.zig").GameState;
const Id = @import("./kernel/text.zig").Id;
const Inline = @import("./kernel/text.zig").Inline;
const Tag = @import("./ecs.zig").Tag;
const Receipt = @import("./event_data.zig").Receipt;
const RosterFile = @import("./formats/roster.zig").File;
const Entity = ecs.Entity;

/// Every reader the simulation runs
pub const ReaderId = enum { actions, generators, ration, run, save, slots, load, debug, reload, holdings, log };

// —— the run ——————————————————————————————————————————————————————————————————————

pub const RunBegin = struct {};
pub const RunStarted = struct {};
pub const RunSave = struct { slot: u8 };
pub const RunSaveSuccess = struct { slot: u8 };
pub const RunSaveFailure = struct {
    pub const Why = enum { cannot_save, write_failed };
    slot: u8,
    why: Why,
};
pub const RunLoad = struct { slot: u8 };
pub const RunLoadSuccess = struct { slot: u8, dropped: u32 };
pub const RunLoadFailure = struct { slot: u8 };
pub const RosterChanged = struct {};
/// The roster reloaded: the catalog is what the files hold now.
pub const RosterReloaded = struct {};
/// The roster did not load and the catalog stays: `file` is the one refused, null when the load
/// ran out of memory.
pub const RosterRefused = struct { file: ?RosterFile };
pub const ActEnded = struct { act: GameState };

// —— actions ——————————————————————————————————————————————————————————————————————

pub const ActionBegin = struct { entity: Entity, recipe: Id };
pub const ActionError = struct { entity: Entity, recipe: Id };
pub const ActionCancelRequest = struct { entity: Entity };
pub const ActionCancelConfirmed = struct { entity: Entity, recipe: Id, refund: Receipt = .{} };
/// `entity`'s work in progress stopped: a roster reload took its recipe away.
pub const ActionDropped = struct { entity: Entity, doing: comp.Busy.Doing };
pub const ActionBegun = struct {
    entity: Entity,
    doing: comp.Busy.Doing,
    energy: f32 = 0,
    paid: Receipt = .{},
};
pub const ActionDone = struct {
    entity: Entity,
    doing: comp.Busy.Doing,
    receipt: Receipt = .{},
    owned: u32 = 0,
    first_good: ?Tag = null,
};

// —— generators ———————————————————————————————————————————————————————————————————

pub const GeneratorToggle = struct { agent: Entity, building: Entity };
pub const GeneratorAttach = struct { agent: Entity, building: Entity, slot: u8 };
pub const GeneratorCollect = struct { agent: Entity, building: Entity };
pub const GeneratorCollected = struct { agent: Entity, building: Entity, slot: u8 };

// —— goods ————————————————————————————————————————————————————————————————————————

/// `amount` of the good tagged `good` lands with `holder`. Goods are made at one point in a tick,
/// so a system that yields one writes this and the `holdings` system adds it at the start of the
/// next tick, to the holder's entity for that good or to a new one.
pub const Deposit = struct { holder: Entity, good: Tag, amount: f32 };

/// The goods or buildings `agent` owns changed.
pub const GoodsChanged = struct { agent: Entity };

/// One unit of `agent`'s good `good` broke.
pub const GoodBroke = struct { agent: Entity, good: Tag };

// —— the body —————————————————————————————————————————————————————————————————————

pub const RationSet = struct { agent: Entity, rate: f32 };
/// `agent`'s condition moved, as the `condition` system found it: from where it was to where its
/// vigor now puts it.
pub const ConditionChanged = struct { agent: Entity, from: comp.Condition, to: comp.Condition };
pub const FoodRanOut = struct { agent: Entity };
pub const Died = struct { agent: Entity };

// —— what the UI asks of the app ——————————————————————————————————————————————————

/// The game should close: the title's Quit writes it. The host loop hears it and ends
/// (`main.zig`); no system reads it.
pub const AppQuit = struct {};

/// A link asks for a web address to be opened in the system's browser
/// (`pages/templates/web_link.zig`). The host loop hears it and opens the address (`main.zig`);
/// no system reads it, and a page never opens one itself. The address is held inline,
/// zero-terminated.
pub const UrlOpen = struct {
    /// The longest address one holds, in bytes.
    pub const capacity = 127;

    /// The address, with a byte to spare for the zero past it.
    address: Inline(capacity + 1) = .{},

    /// The event for `address`, or null for one longer than `capacity`.
    pub fn of(address: []const u8) ?UrlOpen {
        if (address.len > capacity) return null;
        return .{ .address = Inline(capacity + 1).of(address).? };
    }

    /// The address.
    pub fn url(self: *const UrlOpen) [:0]const u8 {
        return self.address.sliceZ();
    }
};

/// A line the UI asks the screen reader to speak, politely (a new log line, the activity
/// strip's change of state). The frame driver hears it after the build and queues it for the
/// accessibility bridge (`ui_client/frame.zig`); no system reads it. The text is held inline.
pub const TextAnnounce = struct {
    /// The longest text one holds, in bytes: a log line's.
    pub const capacity = log.max_len;

    text: Inline(capacity) = .{},

    /// The event for `text`, or null for one longer than `capacity`.
    pub fn of(text: []const u8) ?TextAnnounce {
        return .{ .text = Inline(capacity).of(text) orelse return null };
    }

    /// What to speak.
    pub fn slice(self: *const TextAnnounce) []const u8 {
        return self.text.slice();
    }
};

// —— the developer's poke —————————————————————————————————————————————————————————

/// The developer's door: a debug-only poke that sets one thing outright, applied by
/// `systems/debug.zig`'s `poke`. The template audit harness (`pages/debug_page.zig`) samples a
/// template through it and the fixture harness (`pages/fixture.zig`) seeds a whole screen state.
/// Never refused. A variant sets one thing of `agent`, or, where its doc says *the run*, the run as
/// a whole (its clock, its log, the state), and reads `agent` for nothing.
pub const DebugPoke = struct {
    /// One line `log_line` appends to the run's log: `text` in `tone`, stamped at in-game `day`
    /// (from 1) and `hour` of that day.
    pub const LogLine = struct {
        day: u32 = 1,
        hour: f32 = 0,
        tone: log.Tone = .normal,
        text: Inline(log.max_len) = .{},

        /// The line `text` says, at `day` and `hour` in `tone`. A text longer than a line holds
        /// is a compile error.
        pub fn of(day: u32, hour: f32, tone: log.Tone, comptime text: []const u8) LogLine {
            return .{ .day = day, .hour = hour, .tone = tone, .text = .literal(text) };
        }

        /// What the line says.
        pub fn slice(self: *const LogLine) []const u8 {
            return self.text.slice();
        }
    };

    pub const What = union(enum) {
        /// The agent's vigor and its ceiling.
        vigor: struct { v: f32, max: f32 },
        /// The agent's metabolism rate, clamped into the configured band.
        rate: f32,
        /// The agent's amount of the good or the building tagged `good`, spawned from its
        /// definition the first time.
        good: struct { good: Tag, count: u32 },
        /// The mode of the agent's generator `building`, as the toggle's cycle would leave it.
        generator_mode: struct { building: Entity, mode: comp.GeneratorRun.Mode },
        /// The recipe attached to the agent's generator `building`: the one at `slot` of its
        /// `Generator.v`, or none.
        attach: struct { building: Entity, slot: ?u8 },
        /// The agent's body at work on `doing` at quality 1, the fraction `left` of it to do.
        busy: struct { doing: comp.Busy.Doing, left: f32 },
        /// The run: its clock at the start of in-game day `day` (from 1), `Time.elapsed` and the
        /// log's `now`.
        day: u32,
        /// The run: its log replaced by an empty one, the count of lines pushed with it, the
        /// clock it stamps kept.
        clear_log,
        /// The run: one line appended to its log.
        log_line: LogLine,
        /// The run: state `state` requested, as a transition the next tick applies with its
        /// `on_enter` set.
        state: GameState,
        /// The run: the tick's time held still, `time.dt` zero for the tick the poke lands in, so
        /// the `update` set spends none.
        hold,
    };
    agent: Entity,
    what: What,
};

// ============================ Tests =====================================================

const std = @import("std");
const testing = std.testing;

test "UrlOpen holds an address inline, zero-terminated, and refuses one too long" {
    const ev = UrlOpen.of("https://0rwx.com/").?;
    try testing.expectEqualStrings("https://0rwx.com/", ev.url());
    try testing.expectEqual(@as(u8, 0), ev.url().ptr[ev.url().len]);
    try testing.expect(std.meta.eql(ev, UrlOpen.of("https://0rwx.com/").?));
    const long: [UrlOpen.capacity + 1]u8 = @splat('a');
    try testing.expect(UrlOpen.of(&long) == null);
    try testing.expectEqual(@as(usize, UrlOpen.capacity), UrlOpen.of(long[0..UrlOpen.capacity]).?.url().len);
}
