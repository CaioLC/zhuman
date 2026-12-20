//! The simulation's events: the store's namespace (`ecs.Events(@This(), ReaderId)`, held on
//! `sim.Resources.events`). Every public struct here is an event, plain fixed-size data: it names
//! an agent by its entity, a good or a building by its tag (`ecs.Tag`), a recipe by its id held
//! inline (`kernel/text.zig`'s `Id`), and an amount by number.
//!
//! A system writes an event through an `EventWriter(T)` param, or through `events.writer(T)` in an
//! operation it calls, and reads one through an `EventReader(T, id)` param, with the cursor the
//! store keeps for `id`. The UI, the host and the developer's harnesses run outside the schedule:
//! they write through `events.writer(T)` and read with cursors of their own (`events.readerAt`).
//! `systems/log.zig` turns the events it words into `Log` lines.
//!
//! An event a system cannot carry out changes nothing and is answered by `Refused`, which names the
//! event and the gate.
//!
//! `Receipt` is the shape three events carry for what moved (`WorkBegun.paid`, `WorkDone.receipt`,
//! `BuildCancelled.refund`). It is not public, because a public struct here is an event; a file
//! that builds one names it through an event, `@FieldType(events.WorkDone, "receipt")`.
//!
//! The run's lifecycle is events too: `NewRun` asks for a fresh run, `RunBegun` says one began,
//! and `ActEnded` says the player's act ended and the next is requested (`systems/run.zig`,
//! `systems/curtain.zig`). So are its save and load: `SaveRun` and `LoadRun` ask for the run
//! written to a save slot or replaced with the one a slot holds, and `Saved` and `Loaded` say it
//! was (`systems/save.zig`).
//!
//! The host writes one: `RosterChanged`, when its watch sees an `assets/roster/` file change
//! (`kernel/reload.zig`); `systems/reload.zig` reloads the roster.
//!
//! The developer's harnesses write one: `DebugPoke`, which sets a thing outright
//! (`systems/debug.zig`). Its log line carries the line's text in a fixed-size buffer: that is
//! what the line says, not a name for a record.

const ecs = @import("ecs");
const comp = @import("./components.zig");
const tags = @import("./tags.zig");
const log = @import("./log.zig");
const market = @import("./res.zig").market;
const neighbours = @import("./res.zig").neighbours;
const Band = @import("./res.zig").Band;
const Sim = @import("./res.zig").Sim;
const GameState = @import("./state.zig").GameState;

const Entity = ecs.Entity;
/// What a payment, a draw or a refund moved, one line per good, fixed-size so an event can carry
/// it. A line names its good by its tag. A resource is the total of the goods that count toward
/// it, so what a resource amount moved is the goods it moved, line by line.
const Receipt = struct {
    /// The most lines a receipt holds; a line past it is dropped.
    pub const capacity = 12;

    /// One moved amount of one good.
    pub const Line = struct {
        /// The good's index in the catalog's goods.
        good: u16,
        qty: f32,
    };

    /// Zeroed past `len`, so two receipts with the same lines compare equal (`std.meta.eql`).
    lines: [capacity]Line = @splat(.{ .good = 0, .qty = 0 }),
    len: u8 = 0,

    /// Append a line; a line past the capacity is dropped.
    pub fn add(self: *Receipt, good: u16, qty: f32) void {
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

/// Every reader the simulation runs, one stored cursor each per event type. The system that
/// carries out an event reads it under its own id (`labor` reads `BeginLabor`, `build` reads
/// `BeginBuild` and `CancelBuild`); `run` reads `NewRun`; `save` reads `SaveRun`; `load` reads
/// `LoadRun`; `debug` reads `DebugPoke`; `reload` reads `RosterChanged`; `holdings` reads
/// `Deposit`; `log` reads the events that say what happened.
pub const ReaderId = enum { labor, build, generators, ration, passerby, barter, merchant, exchange, neighbours, run, save, load, debug, reload, holdings, log };

/// Every tag of `tags.zig`, by name: how an event names a good, the same across a roster reload.
pub const Tag = std.meta.DeclEnum(tags);

/// Who comes and goes on the sim clock.
pub const Who = enum { passerby, merchant };

// —— the run ——————————————————————————————————————————————————————————————————————

/// Begin a fresh run: the current one, if any, is retired. Never refused.
pub const NewRun = struct {};

/// A run began: a fresh player and a reset `Sim`.
pub const RunBegun = struct {};

/// The player's act `act` ended and the next act is requested.
pub const ActEnded = struct { act: GameState };

/// Write the run as it stands, the world, `Sim` and the state, to save slot `slot`, by its index
/// among `res.zig`'s `saves` (`systems/save.zig`'s `save_run`). Refused when the run cannot be
/// saved now (`queries/save.zig`'s `canSave`) or there is nowhere to save it, and when the file
/// cannot be written.
pub const SaveRun = struct { slot: u8 };

/// The run was written to save slot `slot`.
pub const Saved = struct { slot: u8 };

/// Replace the run with the one save slot `slot` holds (`systems/save.zig`'s `load_run`). Every
/// event written before the load is dropped with the run it named. Refused when the slot's file
/// cannot be read, and the run stays as it was.
pub const LoadRun = struct { slot: u8 };

/// The run was replaced with the one save slot `slot` held, in the state it was saved in.
/// `dropped` counts the records that name an id the roster no longer has (`save_file.Report`).
pub const Loaded = struct { slot: u8, dropped: u32 };

/// A file under `assets/roster/` appeared, changed or went away: the host's watch saw it, and
/// `systems/reload.zig` re-reads the roster. Never refused.
pub const RosterChanged = struct {};

// —— labor and building ———————————————————————————————————————————————————————————

/// Begin labor verb `ai` (`actions.begin`).
pub const BeginLabor = struct { agent: Entity, ai: u16 };

/// Begin raising building `bi` (`capital.begin`).
pub const BeginBuild = struct { agent: Entity, bi: u16 };

/// Abandon the build in progress (`capital.cancel_build`).
pub const CancelBuild = struct { agent: Entity };

/// `agent` began `doing`, paying `energy` and the `paid` lines, which the log says as the work
/// begins. `weary` when that payment took it out of the alive band.
pub const WorkBegun = struct {
    agent: Entity,
    doing: comp.Busy.Doing,
    weary: bool = false,
    energy: f32 = 0,
    paid: Receipt = .{},
};

/// `agent` finished `doing` and `receipt` landed. For a build, `owned` is the count of the
/// building raised after it; for labor, `first_good` is the first good it yielded that the
/// agent held none of before.
pub const WorkDone = struct {
    agent: Entity,
    doing: comp.Busy.Doing,
    receipt: Receipt = .{},
    owned: u32 = 0,
    first_good: ?u16 = null,
};

/// `agent`'s work finished as nothing: the verb was lost mid-task.
pub const WorkLost = struct { agent: Entity, doing: comp.Busy.Doing };

/// `agent` abandoned raising building `bi` and `refund` came back.
pub const BuildCancelled = struct { agent: Entity, bi: u16, refund: Receipt = .{} };

/// Building `bi`'s prerequisite became satisfied for `agent`.
pub const RecipeInReach = struct { agent: Entity, bi: u16 };

// —— generators ———————————————————————————————————————————————————————————————————

/// Move the agent's generator `building` to its next mode: on, auto, off, on
/// (`systems/generators.zig`).
pub const ToggleGenerator = struct { agent: Entity, building: Entity };

/// Collect the cycle of the agent's generator `building`.
pub const CollectGenerator = struct { agent: Entity, building: Entity };

/// Attach the recipe at `slot` of the agent's generator `building` (`Generator.v`).
pub const AttachRecipe = struct { agent: Entity, building: Entity, slot: u8 };

/// `agent` collected the cycle of its generator `building`, running the recipe at `slot`.
pub const Collected = struct { agent: Entity, building: Entity, slot: u8 };

// —— goods ————————————————————————————————————————————————————————————————————————

/// `amount` of the good tagged `good` lands with `holder`. Goods are made at one point in a tick,
/// so a system that yields one writes this and the `holdings` system adds it at the start of the
/// next tick, to the holder's entity for that good or to a new one.
pub const Deposit = struct { holder: Entity, good: Tag, amount: f32 };

/// The goods or buildings `agent` owns changed.
pub const GoodsChanged = struct { agent: Entity };

/// One unit of `agent`'s good `gi` broke.
pub const GoodBroke = struct { agent: Entity, gi: u16 };

// —— the body —————————————————————————————————————————————————————————————————————

/// Set the metabolism rate; the handler clamps it into the configured band.
pub const SetRation = struct { agent: Entity, rate: f32 };

/// `agent`'s condition band changed.
pub const BandCrossed = struct { agent: Entity, from: Band, to: Band };

/// `agent`'s larder emptied.
pub const FoodRanOut = struct { agent: Entity };

/// `agent` died.
pub const Died = struct { agent: Entity };

// —— trade ————————————————————————————————————————————————————————————————————————

/// Take `lots` of the passerby's offer `quote` (`barter.resolve`), every line scaled by `lots`.
pub const Barter = struct { agent: Entity, quote: market.Quote, lots: u16 };

/// Offer `qty` of `item` in Act I's MARKET (`neighbours.Offers`); the handler caps it at the
/// agent's spare. Never refused.
pub const PostOffer = struct { agent: Entity, item: neighbours.Holding, qty: u16 };

/// Set the player's post on `side` of item `item` (an index into `neighbours.items`) in Act II's
/// MARKET to `qty` units at `price` coin each (`neighbours.Post`); the handler holds an offer's
/// units to the agent's spare, a want's to `neighbours.post_max`, and the price within
/// `[1, neighbours.post_max]`. Never refused.
pub const SetPost = struct { agent: Entity, side: neighbours.Side, item: u8, qty: u16, price: u16 };

/// Take `lots` of the Coin Merchant's lot `lot`, an index into `res.zig`'s `merchant.lots`.
pub const MerchantDeal = struct { agent: Entity, lot: u32, lots: u32 };

/// Settle a deal with stub neighbour `neighbour`: what the agent gives and takes, per item.
pub const NeighbourDeal = struct {
    agent: Entity,
    neighbour: u8,
    give: [neighbours.bundle_len]u16,
    take: [neighbours.bundle_len]u16,
};

/// `agent` traded with `with` in `direction`, moving `biomass_moved` materials (for a sell to
/// the passerby, what it paid). A merchant trade names the lot by index in the merchant's
/// records (`res.zig`'s `merchant.lots`) and how many lots it took. `acquired` is the good a buy
/// from the passerby brought in, when it was one; `paid` is what the passerby paid for a sell.
pub const Traded = struct {
    agent: Entity,
    with: Who,
    direction: market.Direction,
    biomass_moved: f32 = 0,
    acquired: ?u16 = null,
    paid: ?market.Line = null,
    lot: u32 = 0,
    lots: u32 = 0,
};

/// `agent` settled a deal with stub neighbour `neighbour`; both sides moved.
pub const NeighbourSettled = struct { agent: Entity, neighbour: u8 };

/// Raise the Exchange.
pub const RaiseExchange = struct { agent: Entity };

/// `agent` raised the Exchange.
pub const ExchangeRaised = struct { agent: Entity };

/// A visitor arrived.
pub const Arrived = struct { who: Who };

/// A visitor left.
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
        neighbour_deal,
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
        /// The counterparty does not accept the deal in its own valuation.
        not_wanted,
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
    pub const What = union(enum) {
        /// The agent's larder.
        food: f32,
        /// The agent's vigor and its ceiling.
        vigor: struct { v: f32, max: f32 },
        /// The agent's metabolism rate, clamped into the configured band.
        rate: f32,
        /// The agent's stockpiled materials.
        biomass: f32,
        /// The agent's count of good `gi`, by its index in the catalog's goods.
        good: struct { gi: u16, count: u32 },
        /// The agent's count of building `bi`, by its index in the catalog's buildings.
        building: struct { bi: u16, count: u32 },
        /// What the agent's goods and buildings do, settled on their counts (`capital.settle`).
        settle,
        /// The mode of the agent's generator `building`, as the toggle's cycle would leave it.
        generator_mode: struct { building: Entity, mode: comp.GeneratorRun.Mode },
        /// The agent's balance of one resource, `item` its place in `roster.Resource`.
        stock: struct { item: u8, n: f32 },
        /// The recipe attached to the agent's generator building `bi`: action `ai`, or none.
        attach: struct { bi: u16, ai: ?u16 },
        /// The mode of the agent's generator recipe `ai`, by action index.
        recipe_mode: struct { ai: u16, mode: comp.GeneratorRun.Mode },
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
        /// The run: one line appended to its log, `text[0..len]` in `tone`, stamped at in-game
        /// `day` (from 1) and `hour` of that day.
        log_line: struct { day: u32, hour: f32, tone: log.Tone, len: u16, text: [log.max_len]u8 },
        /// The run: the passerby away (a fresh encounter), or here on a visit with a full satchel.
        passerby: enum { absent, present },
        /// The run: the Coin Merchant here or away, `days` left of that, and the lots taken
        /// this visit.
        merchant: struct { present: bool, days: f32, taken: @FieldType(market.MerchantVisit, "taken") },
        /// The run: the stub neighbour book seeded as the curtain seeds it, if it is not.
        neighbours,
        /// The run: the Exchange.
        exchange: Sim.Exchange,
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
