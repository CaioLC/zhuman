//! The vigor system: what time does to a body. A body with a `Metabolism` eats its ration out of
//! the food it holds and regains vigor while the food feeds it; one that holds no food starves,
//! at its own `Vigor.starve_per_day`. It runs in every act's `update` set, so only while time
//! passes: after `decay`, before `condition` and `mark_dead`.

const std = @import("std");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const ecs = @import("../ecs.zig");
const res_mod = @import("../res.zig");
const holdings = @import("../queries/holdings.zig");
const roster = @import("../formats/roster.zig");
const events = @import("../events.zig");
const Resources = res_mod.Resources;
const World = ecs.World;
const Entity = ecs.Entity;
const QueryMut = ecs.QueryMut;
const Res = ecs.Res;
const Maybe = ecs.Maybe;
const EventWriter = ecs.EventWriter;

/// What time does to a body: every agent with a `Metabolism` eats continuously from the food it
/// holds — no eat action, eating happens regardless; the *rate* is the agent's standing choice
/// (`Metabolism.rate`, a bounded scalar). It eats its ration out of the food goods it holds
/// (`eat`: the soonest-spoiling first). While the food
/// feeds it the body regains vigor at `Metabolism.regen(rate)` a day, clamped at `max`: a saturating
/// curve, so eating more restores more by ever less; **no food starves vigor down** instead, at
/// its `Vigor.starve_per_day` × rate: the drain is proportional to the ration missed, so a body kept on a
/// feast starves faster than one kept on scraps. This is the drain that makes `mark_dead` fire,
/// and the clock pressure that makes every action intentional: ration and stay weak, feast and
/// burn the stock.
/// The food running out is an event once, on the frame it happens: `FoodRanOut`. Runs after
/// `decay` (spoilage claims its share first), before `condition` (which says what the
/// change did to the body) and before `mark_dead` (starving to 0 dies the same frame).
pub fn vigor(
    w: *const World,
    res: Res(.{res_mod.Time}),
    ran_out: EventWriter(events.FoodRanOut),
    q: QueryMut(.{ Entity, comp.Vigor, comp.Metabolism }),
    foods: Foods,
) void {
    const time: *const res_mod.Time = res.get();
    const dt_days = time.dt / time.secs_per_day;
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const body: *comp.Vigor, const met: *comp.Metabolism = entry;
        const food = holdings.total(w, e, comp.Food);

        if (food > 0) {
            const want = met.base_rate * comp.Metabolism.clamp(met.rate) * dt_days;
            const eaten = @min(food, want);
            // Eating the last of it spends every food good to nothing, not to a rounding's crumb.
            eat(foods, e, if (eaten < food) eaten else std.math.inf(f32));
            // The ration sets the pace of recovery (`Metabolism.regen`); food that runs out mid-tick
            // restores the share of the tick it fed.
            const fed = if (want > 0) eaten / want else 0;
            body.v = @min(body.v + comp.Metabolism.regen(met.rate) * dt_days * fed, body.max);
            // Edge-triggered — once, on the frame the food runs out.
            if (eaten >= food) _ = ran_out.push(.{ .agent = e });
        } else {
            // Hunger is the ration missed: the appetite the policy sets is what the body lacks.
            body.v = @max(0, body.v - body.starve_per_day * comp.Metabolism.clamp(met.rate) * dt_days);
        }
    }
}

/// Every food good held, with what a unit of it counts for and how fast it spoils.
const Foods = QueryMut(.{ comp.Owner, comp.Food, Maybe(comp.Decay) });

/// Eat `amount` of food out of the food goods `holder` holds, in place: the soonest-spoiling
/// first (the highest `Decay`, one that does not decay last), then the most food per unit. It
/// stops when no food is left.
fn eat(foods: Foods, holder: Entity, amount: f32) void {
    var left = amount;
    while (left > 0) {
        var best: ?struct { owner: *comp.Owner, per: f32, decay: f32 } = null;
        var it = foods.iter();
        while (it.next()) |entry| {
            const owner: *comp.Owner, const food: *comp.Food, const spoils: ?*comp.Decay = entry;
            if (owner.holder != holder or owner.amount <= 0 or food.v <= 0) continue;
            const decay = if (spoils) |d| d.v else 0;
            if (best) |b| if (decay < b.decay or (decay == b.decay and food.v <= b.per)) continue;
            best = .{ .owner = owner, .per = food.v, .decay = decay };
        }
        const b = best orelse return;
        if (b.owner.amount * b.per >= left) {
            b.owner.amount -= left / b.per;
            return;
        }
        left -= b.owner.amount * b.per;
        b.owner.amount = 0;
    }
}

// ============================ Tests ==========================================

/// The simulation's resources with `time.dt` set; every other field is its default.
fn test_res(dt: f32) Resources {
    return .{ .time = .{ .dt = dt } };
}

/// A catalog of two foods, a food a unit each, and a material.
fn larder() !roster.Catalog {
    var cat = roster.Catalog.init(std.testing.allocator);
    errdefer cat.deinit();
    try cat.load_goods(
        \\.{
        \\    .{ .name = "Corn", .attr = .{ .good = true, .food = 1.0 }, .effects = null, .copy = null },
        \\    .{ .name = "Fish", .attr = .{ .good = true, .food = 1.0 }, .effects = null, .copy = null },
        \\    .{ .name = "Wood", .attr = .{ .good = true, .biomass = 1.0 }, .effects = null, .copy = null },
        \\}
    , null);
    return cat;
}

/// An agent at `vigor` on `met`, holding `food` corn (`larder`'s, a food each).
fn bodyOf(w: *World, cat: *const roster.Catalog, life: comp.Vigor, met: comp.Metabolism, food: f32) Entity {
    const e = w.spawn(.{ life, met, comp.Holdings{} });
    if (food > 0) _ = roster.spawn_good(w, cat, tag.Corn, e, food);
    return e;
}

/// The food agent `e` holds.
fn foodOf(w: *const World, e: Entity) f32 {
    return holdings.total(w, e, comp.Food);
}

test "vigor: a body eats continuously, converting food to vigor (clamped at max)" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    res.time.dt = res.time.secs_per_day / 10; // a tenth of a day
    const met = comp.Metabolism{ .rate = 1.0 }; // the normal ration
    const eats = met.base_rate * met.rate / 10; // what a tick eats
    // Room for a tick and a half of recovery.
    const e = bodyOf(&w, &res.catalog, .{ .v = 5, .max = 5 + comp.Metabolism.regen(met.rate) * 0.15 }, met, eats * 1.5);

    ecs.run(&w, &res, vigor);
    try std.testing.expectApproxEqAbs(eats * 0.5, foodOf(&w, e), 1e-5);
    try std.testing.expectApproxEqAbs(5 + comp.Metabolism.regen(met.rate) / 10, w.get(e, comp.Vigor).?.v, 1e-4);
    try std.testing.expectEqual(@as(usize, 0), res.events.len(events.FoodRanOut));

    // The food covers half of the next tick: half its recovery, which reaches the ceiling.
    ecs.run(&w, &res, vigor);
    try std.testing.expectEqual(@as(f32, 0), foodOf(&w, e));
    try std.testing.expectApproxEqAbs(w.get(e, comp.Vigor).?.max, w.get(e, comp.Vigor).?.v, 1e-4);

    // And a fed body at the ceiling stays there.
    w.get(holdings.find(&w, e, .Corn).?, comp.Owner).?.amount = eats;
    ecs.run(&w, &res, vigor);
    try std.testing.expectEqual(w.get(e, comp.Vigor).?.max, w.get(e, comp.Vigor).?.v);
}

test "vigor: the food restores the share of a tick it fed, and more food by ever less" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    res.time.dt = res.time.secs_per_day / 4; // a quarter day
    const starved = comp.Vigor{ .v = 1, .max = 100 };
    // The normal ration finds a third of what it wants this tick: a third of the tick's recovery.
    const wants = (comp.Metabolism{}).base_rate / 4;
    const short = bodyOf(&w, cat, starved, .{ .rate = 1.0 }, wants / 3);
    const meager = bodyOf(&w, cat, starved, .{ .rate = 0.5 }, 20);
    const normal = bodyOf(&w, cat, starved, .{ .rate = 1.0 }, 20);
    const feast = bodyOf(&w, cat, starved, .{ .rate = 2.0 }, 20);

    ecs.run(&w, &res, vigor);
    const gain = struct {
        fn of(wld: *World, e: Entity) f32 {
            return wld.get(e, comp.Vigor).?.v - 1;
        }
    }.of;
    try std.testing.expectApproxEqAbs(comp.Metabolism.regen(1.0) / 4 / 3, gain(&w, short), 1e-4);
    try std.testing.expectApproxEqAbs(comp.Metabolism.regen(1.0) / 4, gain(&w, normal), 1e-4);
    // Twice the food each step, less added each time.
    try std.testing.expect(gain(&w, meager) < gain(&w, normal) and gain(&w, normal) < gain(&w, feast));
    try std.testing.expect(gain(&w, feast) - gain(&w, normal) < gain(&w, normal) - gain(&w, meager));
}

test "vigor: a feast eats the food to nothing and says it ran out" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    res.time.dt = res.time.secs_per_day;
    // Wants twice the normal day, finds one, in two goods.
    const e = bodyOf(&w, &res.catalog, .{ .v = 10, .max = 10 }, .{ .rate = 2.0 }, (comp.Metabolism{}).base_rate / 2);
    _ = roster.spawn_good(&w, &res.catalog, tag.Fish, e, (comp.Metabolism{}).base_rate / 2);

    ecs.run(&w, &res, vigor);
    try std.testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Corn));
    try std.testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Fish));
    try std.testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v); // clamped at max
    try std.testing.expectEqual(@as(usize, 1), res.events.len(events.FoodRanOut));
}

test "vigor: a body eats the soonest-spoiling food first, then the most food per unit, and another's food never" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = roster.Catalog.init(std.testing.allocator);
    defer res.catalog.deinit();
    try res.catalog.load_goods(
        \\.{
        \\    .{ .name = "Berries", .attr = .{ .good = true, .food = 0.2, .decay = 0.5 }, .effects = null, .copy = null },
        \\    .{ .name = "Fish", .attr = .{ .good = true, .food = 1.0, .decay = 0.3 }, .effects = null, .copy = null },
        \\    .{ .name = "Corn", .attr = .{ .good = true, .food = 0.5 }, .effects = null, .copy = null },
        \\    .{ .name = "Flour", .attr = .{ .good = true, .food = 2.0 }, .effects = null, .copy = null },
        \\}
    , null);
    const cat = &res.catalog;
    res.time.dt = res.time.secs_per_day; // a day at the normal ration
    const met = comp.Metabolism{ .rate = 1.0 };
    const day = met.base_rate; // what the day eats
    const e = w.spawn(.{ comp.Vigor{ .v = 5, .max = 10 }, met, comp.Holdings{} });
    _ = roster.spawn_good(&w, cat, tag.Corn, e, 100);
    _ = roster.spawn_good(&w, cat, tag.Flour, e, 100);
    _ = roster.spawn_good(&w, cat, tag.Fish, e, 100);
    _ = roster.spawn_good(&w, cat, tag.Berries, e, 1); // 0.2 food: the first to go, whole
    const other = w.spawn(.{comp.Holdings{}});
    _ = roster.spawn_good(&w, cat, tag.Berries, other, 7);

    ecs.run(&w, &res, vigor);
    try std.testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Berries)); // spoils fastest
    try std.testing.expectApproxEqAbs(100 - (day - 0.2), holdings.amount(&w, e, .Fish), 1e-4); // then the fish
    try std.testing.expectEqual(@as(f32, 100), holdings.amount(&w, e, .Corn)); // what never spoils waits
    try std.testing.expectEqual(@as(f32, 100), holdings.amount(&w, e, .Flour));
    try std.testing.expectEqual(@as(f32, 7), holdings.amount(&w, other, .Berries));

    // With nothing that spoils left, the most food per unit goes first: flour before corn.
    w.get(holdings.find(&w, e, .Fish).?, comp.Owner).?.amount = 0;
    ecs.run(&w, &res, vigor);
    try std.testing.expectApproxEqAbs(100 - day / 2.0, holdings.amount(&w, e, .Flour), 1e-4);
    try std.testing.expectEqual(@as(f32, 100), holdings.amount(&w, e, .Corn));
}

test "vigor: no food starves vigor down, to nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    res.time.dt = res.time.secs_per_day;
    const e = bodyOf(&w, &res.catalog, .{ .v = 5, .max = 10 }, .{ .rate = 1.0 }, 0);

    ecs.run(&w, &res, vigor); // 5 → 1 (starve 4/day at the normal ration)
    try std.testing.expectEqual(@as(f32, 1), w.get(e, comp.Vigor).?.v);

    ecs.run(&w, &res, vigor); // 1 → 0 (clamped) — mark_dead's turn
    try std.testing.expectEqual(@as(f32, 0), w.get(e, comp.Vigor).?.v);
}

test "no food drains vigor in proportion to the ration: a feast starves faster than scraps" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    res.time.dt = res.time.secs_per_day; // one day
    const meager = bodyOf(&w, cat, .{ .v = 10, .max = 10 }, .{ .rate = 0.5 }, 0);
    const normal = bodyOf(&w, cat, .{ .v = 10, .max = 10 }, .{ .rate = 1.0 }, 0);
    const lavish = bodyOf(&w, cat, .{ .v = 10, .max = 10 }, .{ .rate = 2.0 }, 0);

    ecs.run(&w, &res, vigor);
    const per_day = (comp.Vigor{}).starve_per_day;
    try std.testing.expectApproxEqAbs(10 - 0.5 * per_day, w.get(meager, comp.Vigor).?.v, 1e-5);
    try std.testing.expectApproxEqAbs(10 - 1.0 * per_day, w.get(normal, comp.Vigor).?.v, 1e-5);
    try std.testing.expectApproxEqAbs(10 - 2.0 * per_day, w.get(lavish, comp.Vigor).?.v, 1e-5);
}

test "vigor: a body starves at its own rate" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    res.time.dt = res.time.secs_per_day; // one day at the normal ration
    const hardy = bodyOf(&w, cat, .{ .v = 10, .max = 10, .starve_per_day = 1 }, .{ .rate = 1.0 }, 0);
    const frail = bodyOf(&w, cat, .{ .v = 10, .max = 10, .starve_per_day = 6 }, .{ .rate = 1.0 }, 0);

    ecs.run(&w, &res, vigor);
    try std.testing.expectEqual(@as(f32, 9), w.get(hardy, comp.Vigor).?.v);
    try std.testing.expectEqual(@as(f32, 4), w.get(frail, comp.Vigor).?.v);
}

test "Metabolism.regen saturates: the normal ration regains its share of full speed and each further ration less" {
    const full = comp.Metabolism.regen_full_per_day;
    const left = 1.0 - comp.Metabolism.regen_at_normal; // the share of full speed the normal ration leaves
    try std.testing.expectApproxEqAbs(comp.Metabolism.regen_at_normal * full, comp.Metabolism.regen(1.0), 1e-4);
    try std.testing.expectApproxEqAbs((1.0 - @sqrt(left)) * full, comp.Metabolism.regen(0.5), 1e-4);
    try std.testing.expectApproxEqAbs((1.0 - left * left) * full, comp.Metabolism.regen(2.0), 1e-4);
    // Decreasing marginal returns: the second half-ration adds less than the first, and the
    // top of the band is short of full speed by a hair.
    try std.testing.expect(comp.Metabolism.regen(1.0) - comp.Metabolism.regen(0.5) < comp.Metabolism.regen(0.5));
    try std.testing.expect(comp.Metabolism.regen(comp.Metabolism.rate_max) < full);
    try std.testing.expect(comp.Metabolism.regen(comp.Metabolism.rate_max) > 0.99 * full);
}
