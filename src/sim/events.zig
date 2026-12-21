//! The simulation's events: the store's namespace (`ecs.Events(@This(), ReaderId)`, held on
//! `sim.Resources.events`). Every public struct here is an event, plain fixed-size data: it names
//! an agent by its entity, a good or a building by its tag (`ecs.Tag`), a recipe by its id held
//! inline (`kernel/text.zig`'s `Id`), and an amount by number.
//!
//! A system writes an event through an `EventWriter(T)` param and reads one through an
//! `EventReader(T, id)` param. The UI, the host and the developer's harnesses run outside the
//! schedule: they write through `events.writer(T)` and read with cursors of their own.
//!
//! `Receipt` is not public, because a public struct here is an event; a file that builds one names
//! it through an event, `@FieldType(events.WorkDone, "receipt")`.

const ecs = @import("ecs");
const comp = @import("./components.zig");
const log = @import("./kernel/log.zig");
const market = @import("./market.zig");
const Band = @import("./res.zig").Band;
const GameState = @import("./state.zig").GameState;
const Id = @import("./kernel/text.zig").Id;
const Tag = @import("./ecs.zig").Tag;
const Entity = ecs.Entity;

/// What a payment, a draw or a refund moved, one line per good
const Receipt = struct {
    /// The most lines a receipt holds; a line past it is dropped.
    pub const capacity = 12;

    /// One moved amount of one good.
    pub const Line = struct {
        good: Tag,
        qty: f32,
    };

    /// Zeroed past `len`, so two receipts with the same lines compare equal (`std.meta.eql`).
    lines: [capacity]Line = @splat(.{ .good = @fromBackingInt(0), .qty = 0 }),
    len: u8 = 0,

    /// Append a line; a line past the capacity is dropped.
    pub fn add(self: *Receipt, good: Tag, qty: f32) void {
        if (self.len == self.lines.len) return;
        self.lines[self.len] = .{ .good = good, .qty = qty };
        self.len += 1;
    }

    pub fn slice(self: *const Receipt) []const Line {
        return self.lines[0..self.len];
    }

    /// The sum of every line's quantity.
    pub fn total(self: *const Receipt) f32 {
        var t: f32 = 0;
        for (self.slice()) |l| t += l.qty;
        return t;
    }
};

/// Every reader the simulation runs
pub const ReaderId = enum { labor, build, generators, ration, passerby, barter, merchant, exchange, run, save, load, debug, reload, holdings, log };

pub const Who = enum { passerby, merchant };

// —— the run ——————————————————————————————————————————————————————————————————————

pub const RunBegin = struct {};
pub const RunStarted = struct {};
pub const RunSave = struct { slot: u8 };
pub const RunSaveSuccess = struct { slot: u8 };
pub const RunLoad = struct { slot: u8 };
pub const RunLoadSuccess = struct { slot: u8, dropped: u32 };
pub const RosterChanged = struct {};
pub const ActEnded = struct { act: GameState };

// —— labor and building ———————————————————————————————————————————————————————————

pub const ActionBegin = struct { agent: Entity, recipe: Id };
pub const BeginBuild = struct { agent: Entity, recipe: Id };
pub const CancelBuild = struct { agent: Entity };
pub const BuildCancelled = struct { agent: Entity, recipe: Id, refund: Receipt = .{} };
pub const WorkBegun = struct {
    agent: Entity,
    doing: comp.Busy.Doing,
    weary: bool = false,
    energy: f32 = 0,
    paid: Receipt = .{},
};
pub const WorkDone = struct {
    agent: Entity,
    doing: comp.Busy.Doing,
    receipt: Receipt = .{},
    owned: u32 = 0,
    first_good: ?Tag = null,
};
pub const WorkLost = struct { agent: Entity, doing: comp.Busy.Doing };
pub const RecipeInReach = struct { agent: Entity, recipe: Id };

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
pub const BandCrossed = struct { agent: Entity, from: Band, to: Band };
pub const FoodRanOut = struct { agent: Entity };
pub const Died = struct { agent: Entity };

// —— trade ————————————————————————————————————————————————————————————————————————

pub const PasserbyTrade = struct { agent: Entity, quote: market.Quote, lots: u16 };
pub const MerchantDeal = struct { agent: Entity, lot: u32, lots: u32 };
pub const Traded = struct {
    agent: Entity,
    with: Who,
    direction: market.Direction,
    biomass_moved: f32 = 0,
    acquired: ?Tag = null,
    paid: ?market.Line = null,
    lot: u32 = 0,
    lots: u32 = 0,
};
pub const RaiseExchange = struct { agent: Entity };
pub const ExchangeRaised = struct { agent: Entity };
pub const Arrived = struct { who: Who };
pub const Departed = struct { who: Who };

// —— refusals —————————————————————————————————————————————————————————————————————

/// A system refused an event it reads, and nothing changed.
pub const Refused = struct {
    /// The agent the refused event named; null for a save or a load, which are the run's.
    agent: ?Entity,
    event: Event,
    reason: Reason,

    /// The event refused, by name; a save or a load names the slot it asked for.
    pub const Event = union(enum) {
        begin_labor,
        begin_build,
        cancel_build,
        toggle_generator,
        collect_generator,
        attach_recipe,
        set_ration,
        barter,
        raise_exchange,
        merchant_deal,
        save_run: u8,
        load_run: u8,
    };

    /// The gate that refused. The labor, build and generator quotes' standings map onto these
    /// by name.
    pub const Reason = enum {
        /// No such verb, recipe or generator for this agent: not held, not buildable, not
        /// owned, or an index the roster does not have.
        unavailable,
        /// A prerequisite verb or tool is not held.
        needs,
        /// The recipe's standing conditions are not met.
        unlock,
        /// The body is occupied.
        busy,
        /// The energy price would take vigor to zero.
        energy,
        /// An input is short.
        short,
        /// The generator's cycle has not matured.
        not_ready,
        /// The generator is switched off.
        off,
        /// No build is in progress.
        nothing_to_cancel,
        /// The counterparty has gone.
        departed,
        /// The offer was made by a visitor who is no longer the one here.
        stale,
        /// The counterparty has no more of it.
        sold_out,
        /// The agent cannot cover the price.
        unaffordable,
        /// The agent does not own the good it offers.
        not_owned,
        /// The milestone's conditions are not met.
        locked,
        /// The milestone already stands.
        already_standing,
        /// The run cannot be saved now: it is in no act or a transition is pending
        /// (`queries/save.zig`'s `canSave`), or there is nowhere to save it (no saves folder, no
        /// such slot).
        cannot_save,
        /// The save file could not be written; the slot holds what it held.
        write_failed,
        /// The save file could not be read: no saves folder or no such slot, no file in the
        /// slot, or one that is not a save of a version the game reads.
        read_failed,
    };
};

// —— the developer's poke —————————————————————————————————————————————————————————

/// The developer's door: a debug-only poke that sets one thing outright, applied by
/// `systems/debug.zig`'s `poke`. The template audit harness (`pages/debug_page.zig`) samples a
/// template through it and the fixture harness (`pages/fixture.zig`) seeds a whole screen state.
/// Never refused. A variant sets one thing of `agent`, or, where its doc says *the run*, the run as
/// a whole (`Sim`, the state), and reads `agent` for nothing.
pub const DebugPoke = struct {
    /// Where `passerby` puts the passerby: away (a fresh encounter), or here on a visit with a
    /// full satchel.
    pub const Encounter = enum { absent, present };

    /// One line `log_line` appends to the run's log: `text[0..len]` in `tone`, stamped at in-game
    /// `day` (from 1) and `hour` of that day.
    pub const LogLine = struct {
        day: u32 = 1,
        hour: f32 = 0,
        tone: log.Tone = .normal,
        len: u16 = 0,
        text: [log.max_len]u8 = @splat(0),

        /// The line `text` says, at `day` and `hour` in `tone`. A text longer than a line holds
        /// is a compile error.
        pub fn of(day: u32, hour: f32, tone: log.Tone, comptime text: []const u8) LogLine {
            if (text.len > log.max_len) @compileError("a log line holds at most " ++ std.fmt.comptimePrint("{d}", .{log.max_len}) ++ " bytes");
            var line = LogLine{ .day = day, .hour = hour, .tone = tone, .len = text.len };
            @memcpy(line.text[0..text.len], text);
            return line;
        }

        /// What the line says.
        pub fn slice(self: *const LogLine) []const u8 {
            return self.text[0..@min(self.len, self.text.len)];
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
        /// The buildings the agent has listed and can afford, marked seen in `Sim.reach_seen`, so
        /// `track_reach` does not announce them.
        reach_seen,
        /// The run: its clock at the start of in-game day `day` (from 1), `Sim.elapsed` and the
        /// log's `now`.
        day: u32,
        /// The run: its log replaced by an empty one, the count of lines pushed with it, the
        /// clock it stamps kept.
        clear_log,
        /// The run: one line appended to its log.
        log_line: LogLine,
        /// The run: the passerby away or here.
        passerby: Encounter,
        /// The run: the Coin Merchant here or away, `days` left of that, and the lots taken
        /// this visit.
        merchant: struct { present: bool, days: f32, taken: @FieldType(market.merchant.Visit, "taken") },
        /// The run: the Exchange.
        exchange: market.exchange.State,
        /// The run: the settlement's population stand-in.
        population: f32,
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

test "a receipt keeps its lines in order, sums them, and drops a line past its capacity" {
    var r = Receipt{};
    r.add(.Wood, 1.5);
    r.add(.Berries, 2);
    try testing.expectEqual(@as(usize, 2), r.slice().len);
    try testing.expectEqual(Receipt.Line{ .good = .Wood, .qty = 1.5 }, r.slice()[0]);
    try testing.expectEqual(@as(f32, 3.5), r.total());
    for (0..Receipt.capacity) |_| r.add(.Fish, 1);
    try testing.expectEqual(@as(u8, Receipt.capacity), r.len);
}

test "two receipts with the same lines are equal" {
    var a = Receipt{};
    var b = Receipt{};
    a.add(.Rope, 4);
    b.add(.Rope, 4);
    try testing.expect(std.meta.eql(a, b));
}
