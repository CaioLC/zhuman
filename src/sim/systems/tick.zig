const std = @import("std");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const ecs = @import("../ecs.zig");
const res_mod = @import("../res.zig");
const world = @import("../ecs.zig");
const actions = @import("./actions.zig");
const capital = @import("../queries/capital.zig");
const capital_sys = @import("./capital.zig");
const ledger = @import("../queries/ledger.zig");
const ledger_sys = @import("./ledger.zig");
const holdings = @import("../queries/holdings.zig");
const effects = @import("../queries/effects.zig");
const roster = @import("../formats/roster.zig");
const events = @import("../events.zig");
const Id = @import("../kernel/text.zig").Id;
const Resources = res_mod.Resources;
const World = world.World;
const Entity = world.Entity;
const Query = ecs.Query;
const With = ecs.With;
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
    sim: *res_mod.Sim,
    time: *const res_mod.Time,
    cfg: *const res_mod.Config,
    requested: *const res_mod.Requested,
    q: Query(.{ comp.Vigor, With(tag.Player) }),
) void {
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
    time: *const res_mod.Time,
    cfg: *const res_mod.Config,
    q: Query(.{ comp.Owner, With(comp.Food) }),
) void {
    const dt_days = time.dt / cfg.secs_per_day;
    var it = q.iter();
    while (it.next()) |owner| owner.amount = @max(0, owner.amount - owner.amount * cfg.spoils_per_day * dt_days);
}

/// The metabolism loop: every agent with a `Metabolism` eats continuously from the food it
/// holds — no eat action, eating happens regardless; the *rate* is the agent's standing choice
/// (`Metabolism.rate`, a bounded scalar). It pays its ration as the `food` stockpile across the
/// goods that count toward it (`ledger_sys.pay`: the soonest-spoiling first). While the food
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
    w: *World,
    cat: *const roster.Catalog,
    time: *const res_mod.Time,
    cfg: *const res_mod.Config,
    ran_out: EventWriter(events.FoodRanOut),
    crossed: EventWriter(events.BandCrossed),
    q: Query(.{ Entity, comp.Vigor, comp.Metabolism }),
) void {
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
            _ = ledger_sys.pay(w, e, cat, &.{ .food = if (eaten < food) eaten else std.math.inf(f32) }, 1);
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

/// Tick every act in progress, at the pace the body's eating keeps (`Config.pace`: the hours a
/// job is authored at are its hours at the normal ration, and a body with no metabolism works
/// at that pace), and resolve the ones whose time is up: dispatch `doing`
/// back to its completion half (deposit + receipt for labor, the building for a build) and
/// drop the `Busy`. Collect-then-apply, like `despawn_dead`: finishing removes from the
/// storage this query iterates. Runs after `metabolize` (the body pays its keep while
/// working) and before `mark_dead` (a death this frame still forfeits nothing extra —
/// the work either resolved just now or despawns with the agent).
pub fn resolve_busy(
    res: *Resources,
    w: *World,
    q: Query(.{ Entity, comp.Busy }),
) void {
    var done: [world.MAX_ENTITIES]Entity = undefined;
    var n: usize = 0;
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const b: *comp.Busy = entry;
        b.remaining -= res.time.dt * paceOf(w, &res.config, e);
        if (b.remaining <= 0) {
            done[n] = e;
            n += 1;
        }
    }
    for (done[0..n]) |e| {
        const b = w.get(e, comp.Busy).?.*; // copy out before removing the slot
        w.remove(e, comp.Busy);
        switch (b.doing) {
            // labor: draw at the locked quality, deposit, receipt
            .labor => |id| actions.finish(w, e, res, id, b.quality),
            // capital: own the building, settle what it does, receipt
            .build => |id| capital_sys.finish(w, e, res, id),
        }
    }
}

/// The pace agent `e` works at: its ration's, read off its metabolism and whether it holds food.
fn paceOf(w: *const World, cfg: *const res_mod.Config, e: Entity) f32 {
    const met = w.get(e, comp.Metabolism) orelse return 1;
    return cfg.pace(met.rate, holdings.total(w, e, comp.Food) > 0);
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
        const e: Entity, const vigor: *comp.Vigor = entry;
        if (vigor.v <= 0 and !w.has(e, tag.Dead)) {
            w.add(e, tag.Dead{});
            _ = died.push(.{ .agent = e });
        }
    }
}

/// Reap every entity tagged `Dead`, and the stacks it held. Collects ids first, then despawns:
/// `despawn` swap-removes from the `Dead` storage this query iterates, so mutating mid-walk
/// would shuffle the dense array and skip entities. Once the actor is gone, the UI
/// (which queries it with `MaybeSingle`) shows the "start over" screen.
pub fn despawn_dead(
    w: *World,
    q: Query(.{ Entity, tag.Dead }),
) void {
    var dead: [world.MAX_ENTITIES]Entity = undefined;
    var n: usize = 0;
    var it = q.iter();
    while (it.next()) |entry| {
        dead[n] = entry[0]; // entry = .{ Entity, *Dead }; we only need the id
        n += 1;
    }
    for (dead[0..n]) |e| @import("./stacks.zig").despawnWith(w, e);
}

/// **Eligibility transition tracking.** For each Act I building, when it is first both listed on
/// the BUILD shelf (`capital.listed`: its raising recipe's gates pass) and affordable (the ledger
/// covers the recipe's stockpiles and goods), emit one `RecipeInReach` naming the raising recipe
/// (the log's "A new recipe is within reach: {name}."). A building whose gate fails is absent and
/// never announced. The seen-set is sim state (`Sim.reach_seen`, by the building's tag), so it
/// survives frames untouched by the UI — tab switches, filter/sort changes, and rebuilds cannot
/// re-emit the event; only this tick, on the actual false→true edge, does. A building that leaves
/// the shelf (its gate's tool sold or broke) re-arms; one that only falls short again does not.
/// Cleared by `Sim.reset` so a fresh run re-announces. Runs once per frame over the player.
pub fn track_reach(
    res: *Resources,
    w: *World,
    q: Query(.{ Entity, comp.Vigor, With(tag.Player) }),
) void {
    const cat = &res.catalog;
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity = entry[0];
        for (cat.goods) |*g| {
            if (!g.tag(tag.Building)) continue;
            const r = roster.raised_by(cat, g.name) orelse continue; // stands without a build
            const t = roster.tag_of(g);
            // A later act's building is announced by that act's own edge detector.
            if (!capital.listed(w, e, cat, r, .act_one)) {
                // Absent: its gate failed (a tool sold or broke). Re-arm, so it is announced
                // again when it returns.
                res.sim.reach_seen.remove(t);
                continue;
            }
            if (res.sim.reach_seen.contains(t)) continue;
            const price = effects.price(r, res.sim.difficulty);
            if (!ledger.affords(w, e, cat, &price, 1)) continue;
            res.sim.reach_seen.insert(t);
            _ = res.events.writer(events.RecipeInReach).push(.{ .agent = e, .recipe = roster.id_of(r) });
        }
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
fn body(w: *World, cat: *const roster.Catalog, vigor: comp.Vigor, met: comp.Metabolism, food: f32) Entity {
    const e = w.spawn(.{ vigor, met, comp.Holdings{} });
    @import("./stacks.zig").put(w, cat, e, .Corn, food);
    return e;
}

/// The food agent `e` holds.
fn foodOf(w: *const World, e: Entity) f32 {
    return holdings.total(w, e, comp.Food);
}

/// Word the events the systems emitted, as the frame's log system does.
fn logged(w: *World, res: *Resources) void {
    ecs.run(w, res, @import("./log.zig").log);
}

test "resolve_busy ticks the work and resolves it exactly once, at completion" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try roster.load(std.testing.allocator, roster.shipped, null);
    defer res.catalog.deinit();
    res.time.dt = res_mod.hours_to_secs(2, res.config.secs_per_day); // 2h per tick
    const forage = Id.of("forage").?; // 4h of work
    const e = w.spawn(.{
        comp.Vigor{ .v = 10, .max = 10 },
        comp.Holdings{},
        comp.Busy{ .doing = .{ .labor = forage }, .total = res_mod.hours_to_secs(4, res.config.secs_per_day), .remaining = res_mod.hours_to_secs(4, res.config.secs_per_day), .quality = 1 },
    });

    ecs.run(&w, &res, resolve_busy); // 2h in — still working
    logged(&w, &res);
    try std.testing.expect(w.has(e, comp.Busy));
    try std.testing.expectEqual(@as(usize, 0), res.sim.log.count);

    ecs.run(&w, &res, resolve_busy); // 4h — done: deposit + receipt, Busy gone
    logged(&w, &res);
    try std.testing.expect(!w.has(e, comp.Busy));
    try std.testing.expect(@import("../queries/holdings.zig").amount(&w, e, .Berries) >= 0);
    try std.testing.expectEqual(@as(usize, 1), res.sim.log.count);

    ecs.run(&w, &res, resolve_busy); // idle tick — nothing to resolve
    logged(&w, &res);
    try std.testing.expectEqual(@as(usize, 1), res.sim.log.count);
}

test "update_food rots a share of every food good held, not a flat amount, and nothing else" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    res.time.dt = res.config.secs_per_day / 1000; // a thousandth of a day
    const put = @import("./stacks.zig").put;
    const e = w.spawn(.{comp.Holdings{}});
    put(&w, &res.catalog, e, .Corn, 10);
    put(&w, &res.catalog, e, .Fish, 3);
    put(&w, &res.catalog, e, .Wood, 5);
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
    logged(&w, &res);
    try std.testing.expectApproxEqAbs(eats * 0.5, foodOf(&w, e), 1e-5);
    try std.testing.expectApproxEqAbs(5 + res.config.regen(met.rate) / 10, w.get(e, comp.Vigor).?.v, 1e-4);
    try std.testing.expectEqual(@as(usize, 0), res.sim.log.count); // nothing crossed

    // The food covers half of the next tick: half its recovery, which reaches the ceiling.
    ecs.run(&w, &res, metabolize);
    try std.testing.expectEqual(@as(f32, 0), foodOf(&w, e));
    try std.testing.expectApproxEqAbs(w.get(e, comp.Vigor).?.max, w.get(e, comp.Vigor).?.v, 1e-4);

    // And a fed body at the ceiling stays there.
    @import("./stacks.zig").set(&w, &res.catalog, e, .Corn, eats);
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

test "metabolize at feast eats the food to nothing and logs it running out" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    res.time.dt = res.config.secs_per_day;
    // Wants twice the normal day, finds one, in two goods.
    const e = body(&w, &res.catalog, .{ .v = 10, .max = 10 }, .{ .rate = 2.0 }, (comp.Metabolism{}).base_rate / 2);
    @import("./stacks.zig").put(&w, &res.catalog, e, .Fish, (comp.Metabolism{}).base_rate / 2);

    ecs.run(&w, &res, metabolize);
    logged(&w, &res);
    try std.testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Corn));
    try std.testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Fish));
    try std.testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v); // clamped at max
    try std.testing.expectEqual(@as(usize, 1), res.sim.log.count); // "Your food has run out."
}

test "metabolize starves vigor down with no food, and its crossings log the thresholds" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    res.time.dt = res.config.secs_per_day;
    const e = body(&w, &res.catalog, .{ .v = 5, .max = 10 }, .{ .rate = 1.0 }, 0);

    ecs.run(&w, &res, metabolize); // 5 → 1 (starve 4/day at the normal ration): crosses weak (3.5) and starving (1.2)
    logged(&w, &res);
    try std.testing.expectEqual(@as(f32, 1), w.get(e, comp.Vigor).?.v);
    try std.testing.expectEqual(@as(usize, 2), res.sim.log.count);

    ecs.run(&w, &res, metabolize); // 1 → 0 (clamped), no re-logging — mark_dead's turn
    logged(&w, &res);
    try std.testing.expectEqual(@as(f32, 0), w.get(e, comp.Vigor).?.v);
    try std.testing.expectEqual(@as(usize, 2), res.sim.log.count);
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

test "resolve_busy works a job off at the pace the body's ration keeps" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    const total: f32 = 100;
    res.time.dt = total / 2; // half the job at the normal pace
    const job = comp.Busy{ .doing = .{ .labor = Id.of("forage").? }, .total = total, .remaining = total, .quality = 1 };
    const put = @import("./stacks.zig").put;
    const normal = w.spawn(.{ job, comp.Metabolism{ .rate = 1.0 } });
    const meager = w.spawn(.{ job, comp.Metabolism{ .rate = res.config.metabolism_rate_min } });
    const feast = w.spawn(.{ job, comp.Metabolism{ .rate = 2.0 } });
    for ([_]Entity{ normal, meager, feast }) |fed| put(&w, &res.catalog, fed, .Corn, 50);
    const unfed = w.spawn(.{ job, comp.Metabolism{ .rate = 2.0 } });
    const bodiless = w.spawn(.{job}); // no metabolism: the normal pace

    ecs.run(&w, &res, resolve_busy);
    const left = struct {
        fn of(wld: *World, e: Entity) f32 {
            return wld.get(e, comp.Busy).?.remaining;
        }
    }.of;
    try std.testing.expectApproxEqAbs(total / 2, left(&w, normal), 1e-3);
    try std.testing.expectApproxEqAbs(total / 2, left(&w, bodiless), 1e-3);
    const slowest = res.config.pace(res.config.metabolism_rate_min, true);
    try std.testing.expectApproxEqAbs(total - total / 2 * slowest, left(&w, meager), 1e-3);
    try std.testing.expectEqual(left(&w, meager), left(&w, unfed)); // a feast with nothing to eat is the slowest pace
    try std.testing.expect(left(&w, feast) < left(&w, normal) and left(&w, normal) < left(&w, meager));
}

/// What `reached` read: how many `RecipeInReach`, and whether one names the recipe asked for.
const Reached = struct { n: usize, names: bool };

/// Every `RecipeInReach` written since `cursor`, the cursor moved past them: how many, and
/// whether one names recipe `id`.
fn reached(res: *Resources, cursor: *u64, id: []const u8) Reached {
    const r = res.events.readerAt(events.RecipeInReach, cursor);
    var out = Reached{ .n = 0, .names = false };
    while (r.next()) |ev| {
        out.n += 1;
        if (ev.recipe.is(id)) out.names = true;
    }
    return out;
}

test "track_reach announces a building once it is listed and affordable, not on repeats, and re-arms when it leaves the shelf" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try roster.load(std.testing.allocator, roster.shipped, null);
    defer res.catalog.deinit();
    const set = @import("./stacks.zig").set;
    var cursor: u64 = 0;
    // Nothing stockpiled: every building is short, so nothing is in reach.
    const e = w.spawn(.{ comp.Vigor{}, comp.Holdings{}, tag.Player{} });
    ecs.run(&w, &res, track_reach);
    try std.testing.expectEqual(@as(usize, 0), reached(&res, &cursor, "").n);

    // A hundred and fifty materials: every listed building the stock covers is announced, once
    // each; the root cellar (gated on a shovel) is absent, so it is not.
    set(&w, &res.catalog, e, .Wood, 150);
    ecs.run(&w, &res, track_reach);
    const crude = reached(&res, &cursor, "make_root_cellar");
    try std.testing.expect(crude.n > 0);
    try std.testing.expect(!crude.names);

    // Spending the stock and gathering it again announces nothing new.
    set(&w, &res.catalog, e, .Wood, 0);
    ecs.run(&w, &res, track_reach);
    set(&w, &res.catalog, e, .Wood, 150);
    ecs.run(&w, &res, track_reach);
    try std.testing.expectEqual(@as(usize, 0), reached(&res, &cursor, "").n);

    // Hold a shovel: the root cellar is listed and affordable — one announcement.
    set(&w, &res.catalog, e, .Shovel, 1);
    ecs.run(&w, &res, track_reach);
    const cellar = reached(&res, &cursor, "make_root_cellar");
    try std.testing.expectEqual(@as(usize, 1), cellar.n);
    try std.testing.expect(cellar.names);
    ecs.run(&w, &res, track_reach);
    try std.testing.expectEqual(@as(usize, 0), reached(&res, &cursor, "").n); // no repeat

    // The gate going away (the shovel lost) re-arms the announcement; regaining it announces
    // again.
    set(&w, &res.catalog, e, .Shovel, 0);
    ecs.run(&w, &res, track_reach);
    try std.testing.expectEqual(@as(usize, 0), reached(&res, &cursor, "").n); // losing it says nothing
    set(&w, &res.catalog, e, .Shovel, 1);
    ecs.run(&w, &res, track_reach);
    try std.testing.expectEqual(@as(usize, 1), reached(&res, &cursor, "make_root_cellar").n); // re-armed: one more
}

test "track_reach announces this act's buildings only" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try roster.load(std.testing.allocator, .{
        .goods =
        \\.{
        \\    .{ .name = "FishingRod", .attr = .{ .good = true }, .effects = null, .copy = null },
        \\    .{ .name = "Shelter", .attr = .{ .building = true, .milestone = .act_one }, .effects = null, .copy = null },
        \\    .{ .name = "RootCellar", .attr = .{ .building = true }, .effects = null, .copy = null },
        \\    .{ .name = "Smokehouse", .attr = .{ .building = true }, .effects = null, .copy = null },
        \\}
        ,
        .recipes =
        \\.{
        \\    .{ .id = "go_fish", .name = "Fish", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = .{ .any = .{"FishingRod"} }, .output = .{} },
        \\    .{ .id = "make_shelter", .name = "Build shelter", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = null,
        \\       .output = .{ .items = .{.{ .name = "Shelter", .draw = .{ .fixed = 1.0 } }} } },
        \\    .{ .id = "make_root_cellar", .name = "Build root cellar", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = .{ .all = .{"go_fish"} },
        \\       .output = .{ .items = .{.{ .name = "RootCellar", .draw = .{ .fixed = 1.0 } }} } },
        \\    .{ .id = "make_smokehouse", .name = "Build smokehouse", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = .{ .all = .{ "go_fish", "Shelter" } },
        \\       .output = .{ .items = .{.{ .name = "Smokehouse", .draw = .{ .fixed = 1.0 } }} } },
        \\}
        ,
    }, null);
    defer res.catalog.deinit();
    const e = w.spawn(.{ comp.Vigor{}, comp.Holdings{}, tag.Player{} });
    @import("./stacks.zig").set(&w, &res.catalog, e, .FishingRod, 1);
    ecs.run(&w, &res, track_reach);
    // The root cellar (this act) is announced; the smokehouse (the next act) and the shelter (the
    // act's milestone) are not.
    var cursor: u64 = 0;
    const got = reached(&res, &cursor, "make_root_cellar");
    try std.testing.expectEqual(@as(usize, 1), got.n);
    try std.testing.expect(got.names);
}
