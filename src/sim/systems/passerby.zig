//! The passerby: the update system that advances the Act I encounter on the sim clock
//! (`tick`) and states each arrival and departure as an event. A departure is when the
//! passerby takes stock of the visit (`remember`), on the run's own chance. The camp a
//! visit waits on is read here, from the world: the building kinds the player has raised
//! (`capital.buildingsOwned`), none without a player.

const std = @import("std");
const ecs = @import("../ecs.zig");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const events = @import("../events.zig");
const capital = @import("../queries/capital.zig");
const market = @import("../queries/market.zig");
const roster = @import("../formats/roster.zig");
const res_mod = @import("../res.zig");
const market_mod = @import("../market.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Encounter = market_mod.Encounter;
const Schedule = market_mod.Schedule;
const Event = market_mod.Event;
const Ware = market_mod.Ware;
const Flow = market_mod.Flow;
const passerby_swing = market_mod.passerby_swing;

pub fn passerby(
    w: *const World,
    sim: *res_mod.Sim,
    time: *const res_mod.Time,
    cfg: *const res_mod.Config,
    cat: *const roster.Catalog,
    player: ecs.MaybeSingle(.{ Entity, comp.Holdings, ecs.With(tag.Player) }),
    arrived: ecs.EventWriter(events.Arrived),
    departed: ecs.EventWriter(events.Departed),
) void {
    const kinds: u32 = if (player.get()) |p| capital.buildingsOwned(w, p[0], cat) else 0;
    switch (tick(&sim.encounter, time.dt, .{}, cfg.secs_per_day, kinds)) {
        .none => {},
        .arrived => _ = arrived.push(.{ .who = .passerby }),
        .departed => {
            remember(&sim.encounter, cfg, sim.prng.random());
            _ = departed.push(.{ .who = .passerby });
        },
    }
}

/// Advance the encounter by `dt` seconds against `sched`, the player owning `kinds` buildable
/// good kinds. Deterministic and clock-driven: the same elapsed time always produces the same
/// transitions, and nothing here reads the calendar day. Returns the transition that fired this
/// tick (`none` if still within a phase). A phase can only advance one step per tick; `dt` is a
/// frame delta, far smaller than any phase, so that is never a real limit.
///
/// While `kinds` is below `sched.camp_kinds` an absent encounter stands still: its gap does not
/// count down, so no visit begins and none is banked. A run starts with no gap left, so the
/// first camp is seen approaching the tick it stands; a gap interrupted by the camp's loss
/// resumes where it stopped. A visit already under way runs its course whatever `kinds` is.
fn tick(enc: *Encounter, dt: f32, sched: Schedule, spd: f32, kinds: u32) Event {
    if (enc.phase == .absent and kinds < sched.camp_kinds) return .none;
    enc.remaining -= dt;
    if (enc.remaining > 0) return .none;

    return switch (enc.phase) {
        .absent => {
            // The gap elapsed — someone is approaching.
            enc.phase = .approaching;
            enc.remaining = sched.approach_days * spd;
            return .none; // approaching is not yet an event the player can act on
        },
        .approaching => {
            // Arrival: a new visit. Bump identity, refill the satchel.
            enc.phase = .present;
            enc.id += 1;
            enc.remaining = sched.linger_days * spd;
            enc.stock = sched.satchel;
            enc.visit = @splat(0);
            enc.sold = @splat(0);
            enc.bought = @splat(0);
            return .arrived;
        },
        .present => {
            // The visit ended — they move on.
            enc.phase = .departed;
            enc.remaining = sched.depart_days * spd;
            return .departed;
        },
        .departed => {
            // Back to the quiet gap.
            enc.phase = .absent;
            enc.remaining = sched.gap_days * spd;
            enc.stock = @splat(0); // nothing to trade while absent
            return .none;
        },
    };
}

/// The visit is over: roll every ware's level against what moved (`market.reprice`). Food for
/// materials is one exchange met from both tabs, so food's flow is every lot that moved
/// food out of the satchel against every lot that moved it in; a tool's is its own lots.
fn remember(enc: *Encounter, cfg: *const res_mod.Config, rng: std.Random) void {
    const f = @backingInt(Ware.food);
    const b = @backingInt(Ware.biomass);
    for (&enc.level, 0..) |*l, i| {
        if (i == b) continue;
        const flow: Flow = if (i == f)
            .{ .out = @as(u32, enc.bought[f]) + enc.sold[b], .in = @as(u32, enc.bought[b]) + enc.sold[f] }
        else
            .{ .out = enc.bought[i], .in = enc.sold[i] };
        l.* = std.math.clamp(market.reprice(cfg, l.*, flow, rng), -passerby_swing, passerby_swing);
    }
}

// ============================ Tests ==========================================

const testing = std.testing;
const tuning: res_mod.Config = .{};
const secs_per_day: f32 = 120.0; // an arbitrary clock for the encounter's own tests
const Phase = market_mod.Phase;

const spawn_player = @import("./run.zig").spawn_player;
const stacks_sys = @import("./stacks.zig");

/// Give `e` one each of the first `n` buildings of the catalog that a recipe raises.
fn camp(w: *World, e: Entity, cat: *const roster.Catalog, n: u32) void {
    var left = n;
    for (cat.goods) |*g| {
        if (left == 0) return;
        if (!g.tag(tag.Building) or roster.raised_by(cat, g.name) == null) continue;
        stacks_sys.set(w, cat, e, roster.tag_of(g), 1);
        left -= 1;
    }
}

test "passerby emits Arrived when the encounter opens and Departed when it ends" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{ .catalog = try roster.load(testing.allocator, roster.shipped, null) };
    defer res.catalog.deinit();
    res.events.update();
    const sched = Schedule{};
    const spd = res.config.secs_per_day;
    camp(&w, spawn_player(&w), &res.catalog, sched.camp_kinds);
    res.time.dt = 0.001;
    ecs.run(&w, &res, passerby); // absent → approaching: no event
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Arrived));
    res.time.dt = sched.approach_days * spd;
    ecs.run(&w, &res, passerby);
    try testing.expectEqual(@as(usize, 1), res.events.len(events.Arrived));
    try testing.expect(market.dealable(&res.sim.encounter));
    res.time.dt = sched.linger_days * spd;
    ecs.run(&w, &res, passerby);
    try testing.expectEqual(@as(usize, 1), res.events.len(events.Departed));
    var cursor: u64 = 0;
    try testing.expectEqual(events.Who.passerby, res.events.readerAt(events.Departed, &cursor).next().?.who);
}

test "passerby waits for the player's camp, read from the buildings the player has raised" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{ .catalog = try roster.load(testing.allocator, roster.shipped, null) };
    defer res.catalog.deinit();
    res.events.update();
    const sched = Schedule{};
    // No player at all: no one comes.
    res.time.dt = 0.001;
    ecs.run(&w, &res, passerby);
    try testing.expectEqual(Phase.absent, res.sim.encounter.phase);
    // A bare-handed player, then one building short of a camp: still no one, however long.
    const e = spawn_player(&w);
    camp(&w, e, &res.catalog, sched.camp_kinds - 1);
    res.time.dt = 20 * res.config.secs_per_day;
    ecs.run(&w, &res, passerby);
    try testing.expectEqual(Phase.absent, res.sim.encounter.phase);
    // The camp stands: the passerby is seen approaching on the next tick.
    camp(&w, e, &res.catalog, sched.camp_kinds);
    res.time.dt = 0.001;
    ecs.run(&w, &res, passerby);
    try testing.expectEqual(Phase.approaching, res.sim.encounter.phase);
}

test "encounter walks absent → approaching → present → departed → absent on the clock" {
    var enc = Encounter{}; // absent, remaining 0, id 0
    const sched = Schedule{};

    // First tick from a zeroed absent state: remaining hits 0 immediately → approaching.
    try testing.expectEqual(Event.none, tick(&enc, 0.001, sched, secs_per_day, sched.camp_kinds));
    try testing.expectEqual(Phase.approaching, enc.phase);
    try testing.expectEqual(@as(u32, 0), enc.id); // not a visit yet

    // Burn the approach window → present (an arrival: id bumps, satchel fills).
    try testing.expectEqual(Event.arrived, tick(&enc, sched.approach_days * secs_per_day, sched, secs_per_day, sched.camp_kinds));
    try testing.expectEqual(Phase.present, enc.phase);
    try testing.expectEqual(@as(u32, 1), enc.id);
    try testing.expect(market.dealable(&enc));
    try testing.expectEqual(sched.satchel[@backingInt(Ware.biomass)], market.stockOf(&enc, .biomass));

    // Burn the linger window → departed.
    try testing.expectEqual(Event.departed, tick(&enc, sched.linger_days * secs_per_day, sched, secs_per_day, sched.camp_kinds));
    try testing.expectEqual(Phase.departed, enc.phase);
    try testing.expect(!market.dealable(&enc));

    // Burn the depart beat → absent (satchel cleared, no event).
    try testing.expectEqual(Event.none, tick(&enc, sched.depart_days * secs_per_day, sched, secs_per_day, sched.camp_kinds));
    try testing.expectEqual(Phase.absent, enc.phase);
    try testing.expectEqual(@as(f32, 0), market.stockOf(&enc, .biomass));
}

test "each visit bumps a stable identity and refills the satchel" {
    var enc = Encounter{};
    const sched = Schedule{};

    // Run a full cycle to the first arrival.
    _ = tick(&enc, 0.001, sched, secs_per_day, sched.camp_kinds); // → approaching
    _ = tick(&enc, sched.approach_days * secs_per_day, sched, secs_per_day, sched.camp_kinds); // → present (id 1)
    try testing.expectEqual(@as(u32, 1), enc.id);

    // Spend some stock this visit, then complete the cycle back to a second arrival.
    enc.stock[@backingInt(Ware.biomass)] -= 5;
    try testing.expectEqual(sched.satchel[@backingInt(Ware.biomass)] - 5, market.stockOf(&enc, .biomass));
    _ = tick(&enc, sched.linger_days * secs_per_day, sched, secs_per_day, sched.camp_kinds); // → departed
    _ = tick(&enc, sched.depart_days * secs_per_day, sched, secs_per_day, sched.camp_kinds); // → absent
    _ = tick(&enc, sched.gap_days * secs_per_day, sched, secs_per_day, sched.camp_kinds); // → approaching
    _ = tick(&enc, sched.approach_days * secs_per_day, sched, secs_per_day, sched.camp_kinds); // → present (id 2)

    try testing.expectEqual(@as(u32, 2), enc.id); // a *different* passerby
    try testing.expectEqual(sched.satchel[@backingInt(Ware.biomass)], market.stockOf(&enc, .biomass)); // the satchel refilled
}

test "no one sets out for an actor without a camp; the first camp is seen approaching at once" {
    var enc = Encounter{};
    const sched = Schedule{};
    // Below the camp, however long it waits, the encounter stays absent and banks nothing.
    try testing.expectEqual(Event.none, tick(&enc, 30 * secs_per_day, sched, secs_per_day, sched.camp_kinds - 1));
    try testing.expectEqual(Phase.absent, enc.phase);
    try testing.expectEqual(@as(f32, 0), enc.remaining);
    try testing.expectEqual(Event.none, tick(&enc, 0.001, sched, secs_per_day, 0));
    try testing.expectEqual(Phase.absent, enc.phase);
    // The camp stands: the next tick is an approach.
    try testing.expectEqual(Event.none, tick(&enc, 0.001, sched, secs_per_day, sched.camp_kinds));
    try testing.expectEqual(Phase.approaching, enc.phase);
}

test "a visit under way runs its course when the camp is lost; the next waits for it" {
    var enc = Encounter{};
    const sched = Schedule{};
    const camp_kinds = sched.camp_kinds;
    _ = tick(&enc, 0.001, sched, secs_per_day, camp_kinds); // → approaching
    // The camp goes while the passerby is on the way: it still arrives, lingers and leaves.
    try testing.expectEqual(Event.arrived, tick(&enc, sched.approach_days * secs_per_day, sched, secs_per_day, 0));
    try testing.expect(market.dealable(&enc));
    try testing.expectEqual(Event.departed, tick(&enc, sched.linger_days * secs_per_day, sched, secs_per_day, 0));
    _ = tick(&enc, sched.depart_days * secs_per_day, sched, secs_per_day, 0); // → absent
    try testing.expectEqual(Phase.absent, enc.phase);
    // No camp: the gap does not count down, and no new visit begins.
    _ = tick(&enc, 10 * sched.gap_days * secs_per_day, sched, secs_per_day, camp_kinds - 1);
    try testing.expectEqual(Phase.absent, enc.phase);
    try testing.expectApproxEqAbs(sched.gap_days * secs_per_day, enc.remaining, 1e-3);
    // The camp is back: the gap runs in full before the next approach.
    _ = tick(&enc, sched.gap_days * secs_per_day * 0.5, sched, secs_per_day, camp_kinds);
    try testing.expectEqual(Phase.absent, enc.phase);
    _ = tick(&enc, sched.gap_days * secs_per_day * 0.5, sched, secs_per_day, camp_kinds);
    try testing.expectEqual(Phase.approaching, enc.phase);
    try testing.expectEqual(@as(u32, 1), enc.id);
}

test "the passerby remembers across visits: levels survive an arrival, the tallies do not" {
    var prng = std.Random.DefaultPrng.init(5);
    var enc = Encounter{ .phase = .present, .id = 1, .stock = (Schedule{}).satchel };
    const sched = Schedule{};
    // A visit where the hatchet is bought over and over ends dearer, in time.
    const w = @backingInt(Ware.whetstone);
    var visits: u32 = 0;
    while (enc.level[w] < passerby_swing and visits < 200) : (visits += 1) {
        enc.bought[w] = 1;
        remember(&enc, &tuning, prng.random());
    }
    try testing.expect(visits < 200);
    try testing.expect(enc.level[@backingInt(Ware.biomass)] == 0); // materials ride food's level
    const dear = market.buy_quote(&enc, &tuning, .whetstone).give.qtyOf(.biomass);
    try testing.expect(dear > market.tool_price(.whetstone).biomass);
    // It never climbs past the passerby's swing, however often the hatchet sells.
    for (0..50) |_| {
        enc.bought[w] = 1;
        remember(&enc, &tuning, prng.random());
    }
    try testing.expectEqual(passerby_swing, enc.level[w]);
    try testing.expectApproxEqAbs(dear, market.buy_quote(&enc, &tuning, .whetstone).give.qtyOf(.biomass), 1e-6);

    // Leave and come back: the tallies clear, the level stays.
    enc.phase = .present;
    enc.remaining = 0;
    const kept = enc.level;
    _ = tick(&enc, 1, sched, secs_per_day, sched.camp_kinds); // → departed
    _ = tick(&enc, sched.depart_days * secs_per_day, sched, secs_per_day, sched.camp_kinds); // → absent
    _ = tick(&enc, sched.gap_days * secs_per_day, sched, secs_per_day, sched.camp_kinds); // → approaching
    _ = tick(&enc, sched.approach_days * secs_per_day, sched, secs_per_day, sched.camp_kinds); // → present
    try testing.expectEqual(@as(u32, 2), enc.id);
    try testing.expectEqual(@as(u16, 0), enc.bought[w]);
    try testing.expectEqual(kept, enc.level);
    try testing.expectApproxEqAbs(dear, market.buy_quote(&enc, &tuning, .whetstone).give.qtyOf(.biomass), 1e-6);
}
