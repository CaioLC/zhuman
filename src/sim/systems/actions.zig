//! Actions: per-agent labor over the authored roster, in two halves: `begin` pays and starts the
//! work, `finish` draws and deposits its yield. Whether an agent holds a verb, the gate and the
//! labor lines are read in `queries/actions.zig`.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../roster.zig");
const actions = @import("../queries/actions.zig");
const effects_sys = @import("./effects.zig");
const ledger = @import("../queries/ledger.zig");
const ledger_sys = @import("./ledger.zig");
const res_mod = @import("../res.zig");
const world = @import("../ecs.zig");
const events = @import("../events.zig");
const views = @import("../views.zig");
const stacks = @import("../queries/stacks.zig");
const stacks_sys = @import("./stacks.zig");

const Resources = res_mod.Resources;
const World = world.World;
const Entity = world.Entity;
const Reason = events.Refused.Reason;
const Receipt = @FieldType(events.WorkDone, "receipt");

/// The **begin** half: gate → pay → start the work. The yield resolves only at completion.
/// Quality is locked here: the band the tile advertised at the click is the band the draw
/// will use, even if the metabolism drains the body while working. Emits `WorkBegun`, which
/// carries what it paid for the line the log writes as the work begins, and returns null; when
/// the quote is not ready it changes nothing and returns why.
pub fn begin(w: *World, e: Entity, res: *Resources, ai: u16) ?Reason {
    const cat = &res.catalog;
    if (ai >= cat.actions.len) return .unavailable;
    const q = actions.quote(w, e, cat, res.config, res.sim.difficulty, ai) orelse return .unavailable;
    if (!q.ready()) return refusal(q.standing);
    const vigor = w.get(e, comp.Vigor).?;

    // Pay the price upfront. The strict energy gate keeps vigor > 0, so labor alone can't
    // kill — running the body to death takes starving it of the refill. The band the toll
    // moves is labor's, carried on `WorkBegun.weary`, not the metabolism's (`views.Condition`).
    const was = views.Condition.ofVigor(&res.config, vigor);
    vigor.v -= q.verb.consumes.energy;
    const crossing = views.Condition.crossing(was, views.Condition.ofVigor(&res.config, vigor));
    ledger_sys.pay(w, e, cat, &q.verb.consumes, 1);
    if (q.verb.consumes.items.len > 0) goodsMoved(w, e, res);

    _ = res.events.writer(events.WorkBegun).push(.{
        .agent = e,
        .doing = .{ .labor = ai },
        .weary = views.Condition.wearied(crossing),
        .energy = q.verb.consumes.energy,
        .paid = ledger.receiptOf(cat, &q.verb.consumes, 1),
    });

    const total = res_mod.hours_to_secs(q.verb.consumes.hours, res.config.secs_per_day);
    w.add(e, comp.Busy{ .doing = .{ .labor = ai }, .total = total, .remaining = total, .quality = q.quality });

    res.sim.tutorial_done = true; // remember that this run has successfully begun an action
    return null;
}

/// The refusal a quote's standing gives; the names match.
fn refusal(s: actions.Standing) Reason {
    return switch (s) {
        .ready => unreachable,
        inline else => |t| @field(Reason, @tagName(t)),
    };
}

/// After a verb paid or yielded goods: settle the body and larder on what the goods now do, and
/// emit `GoodsChanged`.
fn goodsMoved(w: *World, e: Entity, res: *Resources) void {
    effects_sys.apply(w, e, &res.catalog);
    _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// The **finish** half: draw each yield at the quality locked at begin (the spread *is* the
/// risk — no separate success roll), deposit, restore the verb's `vigor` up to the ceiling,
/// and emit `WorkDone` with the receipt. A good that lands settles what it does (`goodsMoved`).
/// A verb lost mid-task (the tool was sold while fishing) finishes as nothing, `WorkLost`,
/// rather than a crash.
pub fn finish(w: *World, e: Entity, res: *Resources, ai: u16, quality: f32) void {
    const cat = &res.catalog;
    const v = actions.verbOf(w, e, cat, ai, res.sim.difficulty) orelse {
        _ = res.events.writer(events.WorkLost).push(.{ .agent = e, .doing = .{ .labor = ai } });
        return;
    };
    // Which of the goods the verb yields the agent held none of, so the first to land is news.
    var none: [Receipt.capacity]?u16 = @splat(null);
    for (v.output.items, 0..) |it, k| {
        if (k == none.len) break;
        const gi = cat.goodIndex(it.id) orelse continue;
        if (stacks.amount(w, e, gi) == 0) none[k] = gi;
    }
    const receipt = ledger_sys.draw(w, e, cat, &v.output, v.items, res.random(), quality, 1);
    if (ledger.hasGood(&receipt)) goodsMoved(w, e, res);
    var first_good: ?u16 = null;
    for (none) |maybe| if (maybe) |gi| if (stacks.amount(w, e, gi) > 0) {
        first_good = gi;
        break;
    };
    if (v.output.vigor > 0) if (w.get(e, comp.Vigor)) |vigor| {
        vigor.v = @max(vigor.v, @min(vigor.v + v.output.vigor, vigor.max));
    };
    _ = res.events.writer(events.WorkDone).push(.{
        .agent = e,
        .doing = .{ .labor = ai },
        .receipt = receipt,
        .first_good = first_good,
    });
}

// ============================ Tests ==========================================

const testing = std.testing;

/// The simulation's resources with the shipped catalog. The prng is seeded fixed so a test's
/// draws are reproducible. The caller deinits the catalog.
fn test_res() !Resources {
    return .{
        .sim = .{ .prng = std.Random.DefaultPrng.init(42) },
        .catalog = try roster.load(testing.allocator, roster.shipped, null),
    };
}

/// Word the facts emitted so far, as the frame's log system does.
fn logged(w: *World, res: *Resources) void {
    world.run(w, res, @import("./log.zig").log);
}

/// An agent with `vigor` and `materials`; Forage, which has no gate, is its.
fn spawn_agent(w: *World, vigor: f32, materials: f32) Entity {
    const e = w.spawn(.{
        comp.Vigor{ .v = vigor, .max = 10 },
        comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0 },
        comp.InventoryBiomass{ .v = materials },
        comp.Buildings{},
        comp.Granted{},
    });
    return e;
}

test "begin pays upfront and starts the work silently; finish deposits and logs the one line" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    // 0 materials on purpose: a zero-input action must act at stock 0.
    const e = spawn_agent(&w, 10, 0);
    const forage = res.catalog.actionIndex("forage").?;

    try testing.expect(begin(&w, e, &res, forage) == null);
    logged(&w, &res);

    // Paid and busy — but nothing delivered yet.
    try testing.expectApproxEqAbs(@as(f32, 8.3), w.get(e, comp.Vigor).?.v, 1e-5); // 10 − 1.7 energy
    const b = w.get(e, comp.Busy).?;
    try testing.expect(b.isLabor(forage));
    try testing.expectEqual(res_mod.hours_to_secs(4, res.config.secs_per_day), b.total); // Forage's 4h
    try testing.expectEqual(@as(f32, 1.0), b.quality); // locked at full strength
    try testing.expectEqual(@as(f32, 0), w.get(e, comp.InventoryFood).?.v); // no deposit
    try testing.expect(res.sim.tutorial_done); // a successful begin sets run-progression memory

    // A second begin while busy must refuse, leaving no trace.
    try testing.expectEqual(Reason.busy, begin(&w, e, &res, forage).?);
    try testing.expectApproxEqAbs(@as(f32, 8.3), w.get(e, comp.Vigor).?.v, 1e-5); // unpaid

    logged(&w, &res);
    try testing.expectEqual(@as(usize, 1), res.sim.log.count); // the payment, as the work begins
    try testing.expectEqualStrings("You spent 1.7e.", res.sim.log.get(0).text());
    finish(&w, e, &res, forage, b.quality);
    logged(&w, &res);
    try testing.expect(w.get(e, comp.InventoryFood).?.v >= 0); // yield deposited (≥ 0 draw)
    try testing.expectEqual(@as(usize, 2), res.sim.log.count); // and the yield, as it finishes
    try testing.expect(std.mem.startsWith(u8, res.sim.log.get(0).text(), "You gathered "));
}

test "quote: not held, then short, ready, energy, weary quality, busy" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, 10, 0);
    const fish = cat.actionIndex("fish").?;
    stacks_sys.set(&w, cat, e, cat.goodIndex("fish_rod").?, 1);
    const q = actions.quote(&w, e, cat, res.config, .temperate, fish).?;
    try testing.expectEqual(actions.Standing.short, q.standing);
    try testing.expectEqual(roster.Resource.biomass, q.short.?);
    try testing.expectEqual(@as(f32, 1.0), q.quality);

    w.get(e, comp.InventoryBiomass).?.v = 0.2; // exactly the bait — spendable to 0
    try testing.expect(actions.quote(&w, e, cat, res.config, .temperate, fish).?.ready());
    w.get(e, comp.Vigor).?.v = 3.0; // exactly the price — strict gate refuses
    try testing.expectEqual(actions.Standing.energy, actions.quote(&w, e, cat, res.config, .temperate, fish).?.standing);
    w.get(e, comp.Vigor).?.v = 3.4; // 34%: weary, so the quality drops a step
    try testing.expectEqual(res.config.weary_yield, actions.quote(&w, e, cat, res.config, .temperate, fish).?.quality);
    w.add(e, comp.Busy{ .doing = .{ .labor = fish }, .total = 1, .remaining = 1, .quality = 1 });
    try testing.expectEqual(actions.Standing.busy, actions.quote(&w, e, cat, res.config, .temperate, fish).?.standing);
}

test "begin warns once when its own toll crosses into weakness, and locks pre-pay quality" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, 4, 0); // 40% — paying 1.7 lands at 23%, across the WEARY line
    const forage = res.catalog.actionIndex("forage").?;

    _ = begin(&w, e, &res, forage);
    logged(&w, &res);
    try testing.expectApproxEqAbs(@as(f32, 2.3), w.get(e, comp.Vigor).?.v, 1e-5); // 4 − 1.7
    try testing.expectEqual(@as(usize, 2), res.sim.log.count); // the payment, then the weakness warning
    try testing.expectEqualStrings("You spent 1.7e.", res.sim.log.get(1).text());
    try testing.expectEqualStrings("You feel weak. Work will yield less.", res.sim.log.get(0).text());
    // Quality was judged before paying: 40% was not weak, so the locked factor is 1.0.
    try testing.expectEqual(@as(f32, 1.0), w.get(e, comp.Busy).?.quality);
}

test "begin refuses when energy would hit zero, leaving no trace" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, 1.7, 0); // exactly the price — strict gate must refuse
    const forage = res.catalog.actionIndex("forage").?;

    try testing.expectEqual(Reason.energy, begin(&w, e, &res, forage).?);
    logged(&w, &res);

    try testing.expectApproxEqAbs(@as(f32, 1.7), w.get(e, comp.Vigor).?.v, 1e-5); // unpaid
    try testing.expect(!w.has(e, comp.Busy)); // no work started
    try testing.expectEqual(@as(usize, 0), res.sim.log.count); // no lines
    try testing.expect(!res.sim.tutorial_done); // a refused action records no progress
}

test "a resource amount is paid at begin and named in the line the finish writes" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, 10, 3);
    stacks_sys.set(&w, &res.catalog, e, res.catalog.goodIndex("fish_rod").?, 1);
    const fish = res.catalog.actionIndex("fish").?;
    _ = begin(&w, e, &res, fish);
    logged(&w, &res);
    try testing.expectEqual(@as(f32, 2.8), w.get(e, comp.InventoryBiomass).?.v); // the bait
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    try testing.expect(std.mem.startsWith(u8, res.sim.log.get(0).text(), "You spent 3.0e "));
    const b = w.get(e, comp.Busy).?.*;
    finish(&w, e, &res, fish, b.quality);
    logged(&w, &res);
    try testing.expectEqual(@as(usize, 2), res.sim.log.count);
    try testing.expect(std.mem.startsWith(u8, res.sim.log.get(0).text(), "You gathered "));
}

test "a verb lost mid-task finishes as nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, 10, 0);
    const fish = res.catalog.actionIndex("fish").?;
    // Never held the rod: the busy marker is stale, and finishing it must not crash.
    finish(&w, e, &res, fish, 1);
    logged(&w, &res);
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    try testing.expectEqualStrings("The work came to nothing.", res.sim.log.get(0).text());
}
