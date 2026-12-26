//! The tick systems, in tick order: the clock, the spoiling of food, the metabolism, and the
//! reaping of the dead. Each runs in every act's `update` set, so only while time passes.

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
const Query = ecs.Query;
const QueryMut = ecs.QueryMut;
const Res = ecs.Res;
const ResMut = ecs.ResMut;
const With = ecs.With;
const Maybe = ecs.Maybe;
const EventWriter = ecs.EventWriter;
const Band = res_mod.Band;

/// Advance the run clock while the actor lives. Driven by the player's presence — with no
/// player (dead) the clock freezes, so the game-over screen shows the day you died. With one
/// player this bumps `elapsed` once for the frame it finds one.
///
/// It is also the day boundary: on the frame the clock enters a new day, the difficulty the
/// player has asked for becomes the run's (`Sim.difficulty`), so a change in the settings
/// applies from the next day onward and every system after this one sees the new terms.
pub fn advance_clock(
    res: Res(.{ res_mod.Time, res_mod.Config, res_mod.Requested }),
    res_mut: ResMut(.{res_mod.Sim}),
    q: Query(.{ comp.Vigor, With(tag.Player) }),
) void {
    const time: *const res_mod.Time, const cfg: *const res_mod.Config, const requested: *const res_mod.Requested = res.get();
    const sim: *res_mod.Sim = res_mut.get();
    var it = q.iter();
    if (it.next() != null) {
        const day = @floor(sim.elapsed / cfg.secs_per_day);
        sim.elapsed += time.dt;
        if (@floor(sim.elapsed / cfg.secs_per_day) != day) sim.difficulty = requested.difficulty;
    }
    sim.log.now = sim.elapsed; // lines pushed this frame carry the current game time
}

/// Spoil every food good held by `Config.spoils_per_day` of it per in-game day, in proportion to
/// how much there is: food rots, so a surplus can't simply be banked forever, and a big store
/// rots fastest. Every good that counts toward food rots at that one rate.
pub fn update_food(
    res: Res(.{ res_mod.Time, res_mod.Config }),
    q: QueryMut(.{ comp.Owner, With(comp.Food) }),
) void {
    const time: *const res_mod.Time, const cfg: *const res_mod.Config = res.get();
    const dt_days = time.dt / cfg.secs_per_day;
    var it = q.iter();
    while (it.next()) |owner| owner.amount = @max(0, owner.amount - owner.amount * cfg.spoils_per_day * dt_days);
}

/// The metabolism loop: every agent with a `Metabolism` eats continuously from the food it
/// holds — no eat action, eating happens regardless; the *rate* is the agent's standing choice
/// (`Metabolism.rate`, a bounded scalar). It eats its ration out of the food goods it holds
/// (`eat`: the soonest-spoiling first). While the food
/// feeds it the body regains vigor at `Config.regen(rate)` a day, clamped at `max`: a saturating
/// curve, so eating more restores more by ever less; **no food starves vigor down** instead, at
/// `starve_per_day × rate`: the drain is proportional to the ration missed, so a body kept on a
/// feast starves faster than one kept on scraps. This is the drain that makes `mark_dead` fire,
/// and the clock pressure that makes every action intentional: ration and stay weak, feast and
/// burn the stock.
/// The food running out is an event once, on the frame it happens: `FoodRanOut`; so is a change
/// of condition band, `BandCrossed`, the band before the tick's change against the band after
/// (`Band`). Runs after `update_food` (spoilage claims its share first) and before
/// `mark_dead` (starving to 0 dies the same frame).
pub fn metabolize(
    w: *const World,
    res: Res(.{ res_mod.Time, res_mod.Config }),
    ran_out: EventWriter(events.FoodRanOut),
    crossed: EventWriter(events.BandCrossed),
    q: QueryMut(.{ Entity, comp.Vigor, comp.Metabolism }),
    foods: Foods,
) void {
    const time: *const res_mod.Time, const cfg: *const res_mod.Config = res.get();
    const dt_days = time.dt / cfg.secs_per_day;
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const vigor: *comp.Vigor, const met: *comp.Metabolism = entry;
        const was = cfg.condition(vigor.v / vigor.max);
        const food = holdings.total(w, e, comp.Food);

        if (food > 0) {
            const want = met.base_rate * cfg.clampMetabolism(met.rate) * dt_days;
            const eaten = @min(food, want);
            // Eating the last of it spends every food good to nothing, not to a rounding's crumb.
            eat(foods, e, if (eaten < food) eaten else std.math.inf(f32));
            // The ration sets the pace of recovery (`Config.regen`); food that runs out mid-tick
            // restores the share of the tick it fed.
            const fed = if (want > 0) eaten / want else 0;
            vigor.v = @min(vigor.v + cfg.regen(met.rate) * dt_days * fed, vigor.max);
            // Edge-triggered — once, on the frame the food runs out.
            if (eaten >= food) _ = ran_out.push(.{ .agent = e });
        } else {
            // Hunger is the ration missed: the appetite the policy sets is what the body lacks.
            vigor.v = @max(0, vigor.v - cfg.starve_per_day * cfg.clampMetabolism(met.rate) * dt_days);
        }

        if (Band.crossing(was, cfg.condition(vigor.v / vigor.max))) |c| _ = crossed.push(.{ .agent = e, .from = c.from, .to = c.to });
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

/// Tag any actor whose `Vigor` has drained to zero as `Dead` — vigor `0` is death — and emit
/// `Died`. Guards on `has` so it tags once. Starvation (`metabolize` on an empty larder) is what
/// drains vigor to zero in practice; labor can't (its energy gate is strict).
pub fn mark_dead(
    w: *World,
    died: EventWriter(events.Died),
    q: Query(.{ Entity, comp.Vigor }),
) void {
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const vigor: *const comp.Vigor = entry;
        if (vigor.v <= 0 and !w.has(e, tag.Dead)) {
            w.add(e, tag.Dead{});
            _ = died.push(.{ .agent = e });
        }
    }
}

/// Reap every entity tagged `Dead`, and the goods each held. Collects ids first, then despawns:
/// `despawn` swap-removes from the storages these queries walk, so mutating mid-walk would
/// shuffle a dense array and skip entities. Once the actor is gone, the UI (which queries it with
/// `MaybeSingle`) shows the "start over" screen.
pub fn despawn_dead(
    w: *World,
    dead: Query(.{ Entity, tag.Dead }),
    goods: Query(.{ Entity, comp.Owner }),
) void {
    var gone: [ecs.MAX_ENTITIES]Entity = undefined;
    var n: usize = 0;
    var it = dead.iter();
    while (it.next()) |entry| {
        gone[n] = entry[0]; // entry = .{ Entity, *Dead }; we only need the id
        n += 1;
    }
    var held = goods.iter();
    while (held.next()) |entry| {
        const e: Entity, const owner: *const comp.Owner = entry;
        if (n < gone.len and w.has(owner.holder, tag.Dead)) {
            gone[n] = e;
            n += 1;
        }
    }
    for (gone[0..n]) |e| w.despawn(e);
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
fn body(w: *World, cat: *const roster.Catalog, vigor: comp.Vigor, met: comp.Metabolism, food: f32) Entity {
    const e = w.spawn(.{ vigor, met, comp.Holdings{} });
    if (food > 0) _ = roster.spawn_good(w, cat, tag.Corn, e, food);
    return e;
}

/// The food agent `e` holds.
fn foodOf(w: *const World, e: Entity) f32 {
    return holdings.total(w, e, comp.Food);
}

test "update_food rots a share of every food good held, not a flat amount, and nothing else" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    res.time.dt = res.config.secs_per_day / 1000; // a thousandth of a day
    const e = w.spawn(.{comp.Holdings{}});
    _ = roster.spawn_good(&w, &res.catalog, tag.Corn, e, 10);
    _ = roster.spawn_good(&w, &res.catalog, tag.Fish, e, 3);
    _ = roster.spawn_good(&w, &res.catalog, tag.Wood, e, 5);
    for (0..1000) |_| ecs.run(&w, &res, update_food);
    // A tenth a day: 10 loses about one, 3 about 0.3 (compounding takes a hair less). Wood is no
    // food and keeps.
    const kept = @exp(-res.config.spoils_per_day);
    try std.testing.expectApproxEqAbs(10 * kept, holdings.amount(&w, e, .Corn), 1e-2);
    try std.testing.expectApproxEqAbs(3 * kept, holdings.amount(&w, e, .Fish), 1e-2);
    try std.testing.expectEqual(@as(f32, 5), holdings.amount(&w, e, .Wood));
}

test "metabolize eats continuously, converting food to vigor (clamped at max)" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    res.time.dt = res.config.secs_per_day / 10; // a tenth of a day
    const met = comp.Metabolism{ .rate = 1.0 }; // the normal ration
    const eats = met.base_rate * met.rate / 10; // what a tick eats
    // Room for a tick and a half of recovery.
    const e = body(&w, &res.catalog, .{ .v = 5, .max = 5 + res.config.regen(met.rate) * 0.15 }, met, eats * 1.5);

    ecs.run(&w, &res, metabolize);
    try std.testing.expectApproxEqAbs(eats * 0.5, foodOf(&w, e), 1e-5);
    try std.testing.expectApproxEqAbs(5 + res.config.regen(met.rate) / 10, w.get(e, comp.Vigor).?.v, 1e-4);
    try std.testing.expectEqual(@as(usize, 0), res.events.len(events.BandCrossed)); // nothing crossed
    try std.testing.expectEqual(@as(usize, 0), res.events.len(events.FoodRanOut));

    // The food covers half of the next tick: half its recovery, which reaches the ceiling.
    ecs.run(&w, &res, metabolize);
    try std.testing.expectEqual(@as(f32, 0), foodOf(&w, e));
    try std.testing.expectApproxEqAbs(w.get(e, comp.Vigor).?.max, w.get(e, comp.Vigor).?.v, 1e-4);

    // And a fed body at the ceiling stays there.
    w.get(holdings.find(&w, e, .Corn).?, comp.Owner).?.amount = eats;
    ecs.run(&w, &res, metabolize);
    try std.testing.expectEqual(w.get(e, comp.Vigor).?.max, w.get(e, comp.Vigor).?.v);
}

test "metabolize restores the share of a tick the food fed, and more food by ever less" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    res.time.dt = res.config.secs_per_day / 4; // a quarter day
    const starved = comp.Vigor{ .v = 1, .max = 100 };
    // The normal ration finds a third of what it wants this tick: a third of the tick's recovery.
    const wants = (comp.Metabolism{}).base_rate / 4;
    const short = body(&w, cat, starved, .{ .rate = 1.0 }, wants / 3);
    const meager = body(&w, cat, starved, .{ .rate = 0.5 }, 20);
    const normal = body(&w, cat, starved, .{ .rate = 1.0 }, 20);
    const feast = body(&w, cat, starved, .{ .rate = 2.0 }, 20);

    ecs.run(&w, &res, metabolize);
    const gain = struct {
        fn of(wld: *World, e: Entity) f32 {
            return wld.get(e, comp.Vigor).?.v - 1;
        }
    }.of;
    try std.testing.expectApproxEqAbs(res.config.regen(1.0) / 4 / 3, gain(&w, short), 1e-4);
    try std.testing.expectApproxEqAbs(res.config.regen(1.0) / 4, gain(&w, normal), 1e-4);
    // Twice the food each step, less added each time.
    try std.testing.expect(gain(&w, meager) < gain(&w, normal) and gain(&w, normal) < gain(&w, feast));
    try std.testing.expect(gain(&w, feast) - gain(&w, normal) < gain(&w, normal) - gain(&w, meager));
}

test "metabolize at feast eats the food to nothing and says it ran out" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    res.time.dt = res.config.secs_per_day;
    // Wants twice the normal day, finds one, in two goods.
    const e = body(&w, &res.catalog, .{ .v = 10, .max = 10 }, .{ .rate = 2.0 }, (comp.Metabolism{}).base_rate / 2);
    _ = roster.spawn_good(&w, &res.catalog, tag.Fish, e, (comp.Metabolism{}).base_rate / 2);

    ecs.run(&w, &res, metabolize);
    try std.testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Corn));
    try std.testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Fish));
    try std.testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v); // clamped at max
    try std.testing.expectEqual(@as(usize, 1), res.events.len(events.FoodRanOut));
}

test "metabolize eats the soonest-spoiling food first, then the most food per unit, and another's food never" {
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
    res.time.dt = res.config.secs_per_day; // a day at the normal ration
    const met = comp.Metabolism{ .rate = 1.0 };
    const day = met.base_rate; // what the day eats
    const e = w.spawn(.{ comp.Vigor{ .v = 5, .max = 10 }, met, comp.Holdings{} });
    _ = roster.spawn_good(&w, cat, tag.Corn, e, 100);
    _ = roster.spawn_good(&w, cat, tag.Flour, e, 100);
    _ = roster.spawn_good(&w, cat, tag.Fish, e, 100);
    _ = roster.spawn_good(&w, cat, tag.Berries, e, 1); // 0.2 food: the first to go, whole
    const other = w.spawn(.{comp.Holdings{}});
    _ = roster.spawn_good(&w, cat, tag.Berries, other, 7);

    ecs.run(&w, &res, metabolize);
    try std.testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Berries)); // spoils fastest
    try std.testing.expectApproxEqAbs(100 - (day - 0.2), holdings.amount(&w, e, .Fish), 1e-4); // then the fish
    try std.testing.expectEqual(@as(f32, 100), holdings.amount(&w, e, .Corn)); // what never spoils waits
    try std.testing.expectEqual(@as(f32, 100), holdings.amount(&w, e, .Flour));
    try std.testing.expectEqual(@as(f32, 7), holdings.amount(&w, other, .Berries));

    // With nothing that spoils left, the most food per unit goes first: flour before corn.
    w.get(holdings.find(&w, e, .Fish).?, comp.Owner).?.amount = 0;
    ecs.run(&w, &res, metabolize);
    try std.testing.expectApproxEqAbs(100 - day / 2.0, holdings.amount(&w, e, .Flour), 1e-4);
    try std.testing.expectEqual(@as(f32, 100), holdings.amount(&w, e, .Corn));
}

test "metabolize starves vigor down with no food, and says each band it crosses" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    res.time.dt = res.config.secs_per_day;
    const e = body(&w, &res.catalog, .{ .v = 5, .max = 10 }, .{ .rate = 1.0 }, 0);

    ecs.run(&w, &res, metabolize); // 5 → 1 (starve 4/day at the normal ration): across weak (3.5) and starving (1.2)
    try std.testing.expectEqual(@as(f32, 1), w.get(e, comp.Vigor).?.v);
    var cursor: u64 = 0;
    const crossed = res.events.readerAt(events.BandCrossed, &cursor);
    try std.testing.expectEqual(events.BandCrossed{ .agent = e, .from = .alive, .to = .spent }, crossed.next().?);
    try std.testing.expect(crossed.next() == null);

    ecs.run(&w, &res, metabolize); // 1 → 0 (clamped), the band unchanged — mark_dead's turn
    try std.testing.expectEqual(@as(f32, 0), w.get(e, comp.Vigor).?.v);
    try std.testing.expectEqual(@as(usize, 1), res.events.len(events.BandCrossed));
}

test "no food drains vigor in proportion to the ration: a feast starves faster than scraps" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    res.time.dt = res.config.secs_per_day; // one day
    const meager = body(&w, cat, .{ .v = 10, .max = 10 }, .{ .rate = 0.5 }, 0);
    const normal = body(&w, cat, .{ .v = 10, .max = 10 }, .{ .rate = 1.0 }, 0);
    const lavish = body(&w, cat, .{ .v = 10, .max = 10 }, .{ .rate = 2.0 }, 0);

    ecs.run(&w, &res, metabolize);
    const per_day = res.config.starve_per_day;
    try std.testing.expectApproxEqAbs(10 - 0.5 * per_day, w.get(meager, comp.Vigor).?.v, 1e-5);
    try std.testing.expectApproxEqAbs(10 - 1.0 * per_day, w.get(normal, comp.Vigor).?.v, 1e-5);
    try std.testing.expectApproxEqAbs(10 - 2.0 * per_day, w.get(lavish, comp.Vigor).?.v, 1e-5);
}

test "mark_dead tags a body at vigor zero once, and despawn_dead reaps it with the goods it held" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const dying = body(&w, cat, .{ .v = 0, .max = 10 }, .{}, 3);
    const wood = roster.spawn_good(&w, cat, tag.Wood, dying, 2).?;
    const living = body(&w, cat, .{ .v = 4, .max = 10 }, .{}, 5);

    ecs.run(&w, &res, mark_dead);
    ecs.run(&w, &res, mark_dead); // already tagged: said once
    try std.testing.expect(w.has(dying, tag.Dead) and !w.has(living, tag.Dead));
    try std.testing.expectEqual(@as(usize, 1), res.events.len(events.Died));

    ecs.run(&w, &res, despawn_dead);
    try std.testing.expect(!w.has(dying, comp.Vigor));
    try std.testing.expect(!w.has(wood, comp.Owner)); // what it held went with it
    try std.testing.expect(holdings.find(&w, dying, .Corn) == null);
    try std.testing.expectEqual(@as(f32, 5), holdings.amount(&w, living, .Corn)); // another's goods stay
}
