//! Actions: per-agent labor over the authored roster, in two halves: `begin` pays and starts the
//! work, `finish` draws and deposits its yield. `cancel` abandons the work in progress, labor or
//! a build. A verb is a recipe, named by its id. Whether an agent holds a verb, the gate and the
//! labor lines are read in `queries/actions.zig`.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../formats/roster.zig");
const actions = @import("../queries/actions.zig");
const effects = @import("../queries/effects.zig");
const ledger = @import("../queries/ledger.zig");
const ledger_sys = @import("./ledger.zig");
const res_mod = @import("../res.zig");
const world = @import("../ecs.zig");
const events = @import("../events.zig");
const holdings = @import("../queries/holdings.zig");
const stacks_sys = @import("./stacks.zig");
const Id = @import("../kernel/text.zig").Id;

const Resources = res_mod.Resources;
const Band = res_mod.Band;
const World = world.World;
const Entity = world.Entity;
const Reason = events.Refused.Reason;
const Tag = world.Tag;
const Receipt = @FieldType(events.WorkDone, "receipt");

/// The **begin** half: gate → pay → start the work. The yield resolves only at completion.
/// Quality is locked here: the band the tile advertised at the click is the band the draw
/// will use, even if the metabolism drains the body while working. Emits `WorkBegun`, which
/// carries what it paid for the line the log writes as the work begins, and returns null; when
/// the quote is not ready it changes nothing and returns why.
pub fn begin(w: *World, e: Entity, res: *Resources, id: []const u8) ?Reason {
    const cat = &res.catalog;
    const r = roster.find_recipe(cat, id) orelse return .unavailable;
    const q = actions.quote(w, e, cat, res.config, res.sim.difficulty, r) orelse return .unavailable;
    if (!q.ready()) return refusal(q.standing);
    const vigor = w.get(e, comp.Vigor).?;

    // Pay the price upfront. The strict energy gate keeps vigor > 0, so labor alone can't
    // kill — running the body to death takes starving it of the refill. The band the toll
    // moves is labor's, carried on `WorkBegun.weary`, not the metabolism's (`Band`).
    const was = res.config.condition(vigor.v / vigor.max);
    vigor.v -= q.verb.cost.energy;
    const crossing = Band.crossing(was, res.config.condition(vigor.v / vigor.max));
    const paid = ledger_sys.pay(w, e, cat, &q.verb.cost, 1);
    if (ledger.hasGood(&paid)) goodsMoved(w, e, res);

    _ = res.events.writer(events.WorkBegun).push(.{
        .agent = e,
        .doing = .{ .labor = roster.id_of(r) },
        .weary = Band.wearied(crossing),
        .energy = q.verb.cost.energy,
        .paid = paid,
    });

    const total = res_mod.hours_to_secs(q.verb.cost.hours, res.config.secs_per_day);
    w.add(e, comp.Busy{ .doing = .{ .labor = roster.id_of(r) }, .total = total, .remaining = total, .quality = q.quality });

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

/// After a verb paid or yielded goods: emit `GoodsChanged`.
fn goodsMoved(w: *World, e: Entity, res: *Resources) void {
    _ = w;
    _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// The **finish** half: draw each yield at the quality locked at begin (the spread *is* the
/// risk — no separate success roll), deposit, and emit `WorkDone` with the receipt; a good that
/// lands is a `GoodsChanged` (`goodsMoved`). A verb lost mid-task (the tool was sold while
/// fishing, or a roster reload dropped the recipe) finishes as nothing, `WorkLost`, rather than
/// a crash.
pub fn finish(w: *World, e: Entity, res: *Resources, id: Id, quality: f32) void {
    const cat = &res.catalog;
    const r = roster.find_recipe(cat, id.slice());
    const v = (if (r) |rec| actions.verbOf(w, e, cat, rec, res.sim.difficulty) else null) orelse {
        _ = res.events.writer(events.WorkLost).push(.{ .agent = e, .doing = .{ .labor = id } });
        return;
    };
    // Which of the goods the verb yields the agent held none of, so the first to land is news.
    var none: [Receipt.capacity]?Tag = @splat(null);
    for (v.output.items, 0..) |it, k| {
        if (k == none.len) break;
        const g = roster.find_good_named(cat, it.name) orelse continue;
        const t = roster.tag_of(g);
        if (holdings.amount(w, e, t) == 0) none[k] = t;
    }
    const receipt = ledger_sys.draw(w, e, cat, &v.output, v.yield, res.random(), quality, 1);
    if (ledger.hasGood(&receipt)) goodsMoved(w, e, res);
    var first_good: ?Tag = null;
    for (none) |maybe| if (maybe) |t| if (holdings.amount(w, e, t) > 0) {
        first_good = t;
        break;
    };
    _ = res.events.writer(events.WorkDone).push(.{
        .agent = e,
        .doing = .{ .labor = id },
        .receipt = receipt,
        .first_good = first_good,
    });
}

/// Abandon the work in progress, labor or a build: salvage `config.cancel_refund` of the item
/// lines of the recipe's cost at the run's difficulty now (a verb's terms, a build's price;
/// `ledger_sys.refund` gives no stockpile back, since which goods paid it was the payment's
/// choice), and free the body. The energy and every hour already spent are gone: this is an
/// exit, not an undo. The refund is flat rather than prorated because the cost is charged in full
/// at the begin and nothing draws it down over time. A recipe the roster no longer has salvages
/// nothing. Emits `ActionCancelConfirmed` with what came back and returns null; on an idle body it
/// changes nothing and returns `nothing_to_cancel`.
pub fn cancel(w: *World, e: Entity, res: *Resources) ?Reason {
    const doing = (w.get(e, comp.Busy) orelse return .nothing_to_cancel).doing;
    const cat = &res.catalog;
    const id = switch (doing) {
        inline else => |r| r,
    };
    const refund = if (roster.find_recipe(cat, id.slice())) |r| blk: {
        const cost = switch (doing) {
            .labor => effects.terms(r, res.sim.difficulty).cost,
            .build => effects.price(r, res.sim.difficulty),
        };
        break :blk ledger_sys.refund(w, e, cat, &cost, res.config.cancel_refund);
    } else Receipt{};
    w.remove(e, comp.Busy);
    if (ledger.hasGood(&refund)) goodsMoved(w, e, res);
    _ = res.events.writer(events.ActionCancelConfirmed).push(.{ .agent = e, .recipe = id, .refund = refund });
    return null;
}

// ============================ Tests ==========================================

const testing = std.testing;
const capital_sys = @import("./capital.zig");

/// The one live event of `T`, or null when there is none.
fn only(res: *Resources, comptime T: type) ?T {
    var cursor: u64 = 0;
    const r = res.events.readerAt(T, &cursor);
    const first = r.next() orelse return null;
    std.debug.assert(r.next() == null);
    return first;
}

/// The simulation's resources with the shipped catalog. The prng is seeded fixed so a test's
/// draws are reproducible. The caller deinits the catalog.
fn test_res() !Resources {
    return .{
        .sim = .{ .prng = std.Random.DefaultPrng.init(42) },
        .catalog = try roster.load(testing.allocator, roster.shipped, null),
    };
}

/// Word the events emitted so far, as the frame's log system does.
fn logged(w: *World, res: *Resources) void {
    world.run(w, res, @import("./log.zig").log);
}

/// An agent with `vigor` and `materials` of wood; Forage, which has no gate, is its.
fn spawn_agent(w: *World, res: *Resources, vigor: f32, materials: f32) Entity {
    const e = w.spawn(.{ comp.Vigor{ .v = vigor, .max = 10 }, comp.Holdings{} });
    if (materials > 0) stacks_sys.put(w, &res.catalog, e, .Wood, materials);
    return e;
}

test "begin pays upfront and starts the work silently; finish deposits and logs the one line" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    // 0 materials on purpose: a zero-input action must act at stock 0.
    const e = spawn_agent(&w, &res, 10, 0);

    try testing.expect(begin(&w, e, &res, "forage") == null);
    logged(&w, &res);

    // Paid and busy — but nothing delivered yet.
    try testing.expectApproxEqAbs(@as(f32, 8.3), w.get(e, comp.Vigor).?.v, 1e-5); // 10 − 1.7 energy
    const b = w.get(e, comp.Busy).?;
    try testing.expect(b.isLabor("forage"));
    try testing.expectEqual(res_mod.hours_to_secs(4, res.config.secs_per_day), b.total); // Forage's 4h
    try testing.expectEqual(@as(f32, 1.0), b.quality); // locked at full strength
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Berries)); // no deposit
    try testing.expect(res.sim.tutorial_done); // a successful begin sets run-progression memory

    // A second begin while busy must refuse, leaving no trace.
    try testing.expectEqual(Reason.busy, begin(&w, e, &res, "forage").?);
    try testing.expectApproxEqAbs(@as(f32, 8.3), w.get(e, comp.Vigor).?.v, 1e-5); // unpaid

    logged(&w, &res);
    try testing.expectEqual(@as(usize, 1), res.sim.log.count); // the payment, as the work begins
    try testing.expectEqualStrings("You spent 1.7e.", res.sim.log.get(0).text());
    finish(&w, e, &res, b.doing.labor, b.quality);
    logged(&w, &res);
    try testing.expect(holdings.amount(&w, e, .Berries) >= 0); // yield deposited (≥ 0 draw)
    try testing.expectEqual(@as(usize, 2), res.sim.log.count); // and the yield, as it finishes
    try testing.expect(std.mem.startsWith(u8, res.sim.log.get(0).text(), "You gathered "));
}

test "quote: not held, then short, ready, energy, weary quality, busy" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, &res, 10, 0);
    const fish = roster.find_recipe(cat, "go_fish").?;
    try testing.expect(actions.quote(&w, e, cat, res.config, .temperate, fish) == null); // no rod
    stacks_sys.set(&w, cat, e, .FishingRod, 1);
    const q = actions.quote(&w, e, cat, res.config, .temperate, fish).?;
    try testing.expectEqual(actions.Standing.short, q.standing); // the bait
    try testing.expectEqual(@as(f32, 1.0), q.quality);

    stacks_sys.put(&w, cat, e, .Wood, 0.2); // exactly the bait — spendable to 0
    try testing.expect(actions.quote(&w, e, cat, res.config, .temperate, fish).?.ready());
    w.get(e, comp.Vigor).?.v = 3.0; // exactly the price — strict gate refuses
    try testing.expectEqual(actions.Standing.energy, actions.quote(&w, e, cat, res.config, .temperate, fish).?.standing);
    w.get(e, comp.Vigor).?.v = 3.4; // 34%: weary, so the quality drops a step
    try testing.expectEqual(res.config.weary_yield, actions.quote(&w, e, cat, res.config, .temperate, fish).?.quality);
    w.add(e, comp.Busy{ .doing = .{ .labor = roster.id_of(fish) }, .total = 1, .remaining = 1, .quality = 1 });
    try testing.expectEqual(actions.Standing.busy, actions.quote(&w, e, cat, res.config, .temperate, fish).?.standing);
}

test "begin warns once when its own toll crosses into weakness, and locks pre-pay quality" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 4, 0); // 40% — paying 1.7 lands at 23%, across the WEARY line

    _ = begin(&w, e, &res, "forage");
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
    const e = spawn_agent(&w, &res, 1.7, 0); // exactly the price — strict gate must refuse

    try testing.expectEqual(Reason.energy, begin(&w, e, &res, "forage").?);
    logged(&w, &res);

    try testing.expectApproxEqAbs(@as(f32, 1.7), w.get(e, comp.Vigor).?.v, 1e-5); // unpaid
    try testing.expect(!w.has(e, comp.Busy)); // no work started
    try testing.expectEqual(@as(usize, 0), res.sim.log.count); // no lines
    try testing.expect(!res.sim.tutorial_done); // a refused action records no progress
}

test "a stockpile is paid at begin in the goods that count toward it, and the line names them" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 10, 3);
    stacks_sys.set(&w, &res.catalog, e, .FishingRod, 1);
    _ = begin(&w, e, &res, "go_fish");
    logged(&w, &res);
    try testing.expectApproxEqAbs(@as(f32, 2.8), holdings.amount(&w, e, .Wood), 1e-5); // the bait
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    try testing.expectEqualStrings("You spent 3.0e 0.2 Wood.", res.sim.log.get(0).text());
    const b = w.get(e, comp.Busy).?.*;
    finish(&w, e, &res, b.doing.labor, b.quality);
    logged(&w, &res);
    try testing.expectEqual(@as(usize, 2), res.sim.log.count);
    try testing.expect(std.mem.startsWith(u8, res.sim.log.get(0).text(), "You gathered "));
}

test "a verb lost mid-task finishes as nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 10, 0);
    // Never held the rod: the busy marker is stale, and finishing it must not crash.
    finish(&w, e, &res, Id.of("go_fish").?, 1);
    logged(&w, &res);
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    try testing.expectEqualStrings("The work came to nothing.", res.sim.log.get(0).text());
}

/// Resources over a roster of a saw pit raised from wood and planks, and flour ground from corn.
fn cancel_res() !Resources {
    return .{
        .sim = .{ .prng = std.Random.DefaultPrng.init(7) },
        .catalog = try roster.load(testing.allocator, .{
            .goods =
            \\.{
            \\    .{ .name = "Wood", .attr = .{ .good = true, .biomass = 1.0 }, .effects = null, .copy = null },
            \\    .{ .name = "Plank", .attr = .{ .good = true, .biomass = 2.0 }, .effects = null, .copy = null },
            \\    .{ .name = "Corn", .attr = .{ .good = true, .food = 1.0 }, .effects = null, .copy = null },
            \\    .{ .name = "Flour", .attr = .{ .good = true }, .effects = null, .copy = null },
            \\    .{ .name = "SawPit", .attr = .{ .building = true }, .effects = null, .copy = null },
            \\}
            ,
            .recipes =
            \\.{
            \\    .{ .id = "make_saw_pit", .name = "Build saw pit", .cost = .{ .energy = 2.0, .hours = 8.0, .biomass = 6.0, .items = .{.{ .name = "Plank", .n = 4 }} },
            \\       .gates = null, .output = .{ .items = .{.{ .name = "SawPit", .draw = .{ .fixed = 1.0 } }} } },
            \\    .{ .id = "make_flour", .name = "Make flour", .cost = .{ .energy = 1.0, .hours = 5.0, .items = .{.{ .name = "Corn", .n = 4 }} },
            \\       .gates = null, .output = .{ .items = .{.{ .name = "Flour", .draw = .{ .fixed = 5.0 } }} } },
            \\}
            ,
        }, null),
    };
}

test "cancel salvages half a build's item lines, frees the body, and raises nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try cancel_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, &res, 10, 6);
    stacks_sys.set(&w, cat, e, .Plank, 4);

    try testing.expect(capital_sys.begin(&w, e, &res, "make_saw_pit") == null);
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Plank)); // the item line first
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Wood)); // then the materials

    try testing.expect(cancel(&w, e, &res) == null);
    try testing.expect(!w.has(e, comp.Busy)); // the body is free again
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .SawPit)); // and owns nothing for the trouble
    try testing.expectApproxEqAbs(4 * res.config.cancel_refund, holdings.amount(&w, e, .Plank), 1e-5);
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Wood)); // a stockpile is not given back
    const back = only(&res, events.ActionCancelConfirmed).?;
    try testing.expect(back.recipe.is("make_saw_pit"));
    try testing.expectEqual(Tag.Plank, back.refund.slice()[0].good);
    // The energy is gone with the hours: cancelling is an exit, not an undo.
    try testing.expectEqual(@as(f32, 8), w.get(e, comp.Vigor).?.v);
}

test "cancel frees a body at labor and salvages its item lines; an idle body refuses" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try cancel_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, &res, 10, 0);
    try testing.expectEqual(Reason.nothing_to_cancel, cancel(&w, e, &res).?); // nothing in progress
    try testing.expect(only(&res, events.ActionCancelConfirmed) == null);

    stacks_sys.set(&w, cat, e, .Corn, 4);
    try testing.expect(begin(&w, e, &res, "make_flour") == null);
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Corn));
    try testing.expect(cancel(&w, e, &res) == null);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectApproxEqAbs(4 * res.config.cancel_refund, holdings.amount(&w, e, .Corn), 1e-5);
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Flour)); // nothing was made
    try testing.expect(only(&res, events.ActionCancelConfirmed).?.recipe.is("make_flour"));
}
