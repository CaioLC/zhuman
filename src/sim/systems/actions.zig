//! Actions: the `begin` and `cancel` handlers. `begin` pays for the work and starts it, `finish`
//! draws and deposits its yield, and `abandon` gives up the work in progress

const std = @import("std");
const testing = std.testing;

const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const world = @import("../ecs.zig");
const World = world.World;
const Entity = world.Entity;
const Query = world.Query;
const Maybe = world.Maybe;
const With = world.With;
const Without = world.Without;
const Tag = world.Tag;
const events = @import("../events.zig");
const roster = @import("../formats/roster.zig");
const text = @import("../kernel/text.zig");
const Id = text.Id;
const actions = @import("../queries/actions.zig");
const effects = @import("../queries/effects.zig");
const holdings = @import("../queries/holdings.zig");
const ledger = @import("../queries/ledger.zig");
const res_mod = @import("../res.zig");
const Resources = res_mod.Resources;
const Band = res_mod.Band;
const ledger_sys = @import("./ledger.zig");
const Reason = @import("./refusal.zig").Reason;
const stacks_sys = @import("./stacks.zig");

const Receipt = @FieldType(events.ActionDone, "receipt");

/// Begin the work each `ActionBegin` names: labor, or a build when the recipe raises a building
/// (`roster.raises`). It needs an agent with a body and no work in progress, a recipe the roster
/// has that no generator runs, every gate passing, and the price at the run's difficulty payable:
/// the energy strictly short of the body's vigor, the rest out of the goods held. Otherwise it
/// writes `ActionError` and changes nothing. `ActionBegun` is the player's.
pub fn begin(
    w: *World,
    q: Query(.{ comp.Vigor, Maybe(tag.Player), With(comp.Holdings), Without(comp.Busy) }),
    cat: *const roster.Catalog,
    cfg: *const res_mod.Config,
    sim: *res_mod.Sim,
    read_action_begin: world.EventReader(events.ActionBegin, .actions),
    write_action_begun: world.EventWriter(events.ActionBegun),
    write_action_err: world.EventWriter(events.ActionError),
    write_goods_changed: world.EventWriter(events.GoodsChanged),
) void {
    while (read_action_begin.next()) |it| {
        const e = it.entity;
        const vigor: *comp.Vigor, const player: ?*tag.Player = q.get(e) orelse {
            _ = write_action_err.push(.{ .entity = e, .recipe = it.recipe });
            continue;
        };
        const r = roster.find_recipe(cat, it.recipe.slice()) orelse {
            _ = write_action_err.push(.{ .entity = e, .recipe = it.recipe });
            continue;
        };
        // A build is priced in whole units (`effects.price`), as the BUILD row shows it.
        const build = roster.raises(cat, r) != null;
        const price = if (build) effects.price(r, sim.difficulty) else effects.terms(r, sim.difficulty).cost;
        const doing: comp.Busy.Doing = if (build) .{ .build = it.recipe } else .{ .labor = it.recipe };
        if (roster.generator_of(cat, r.id) != null or !gatesPass(w, e, cat, r) or
            price.energy >= vigor.v or !ledger.affords(w, e, cat, &price, 1))
        {
            _ = write_action_err.push(.{ .entity = e, .recipe = it.recipe });
            continue;
        }

        // Pay: the energy out of vigor, the stockpiles and item lines out of the goods held.
        const was = cfg.condition(vigor.v / vigor.max);
        vigor.v -= price.energy;
        const weary = Band.wearied(Band.crossing(was, cfg.condition(vigor.v / vigor.max)));
        const paid = pay(w, e, cat, &price, 1);
        if (ledger.hasGood(&paid)) _ = write_goods_changed.push(.{ .agent = e });

        // Start the work; its yield lands when `finish` resolves it, the recipe's hours later.
        const total = res_mod.hours_to_secs(price.hours, cfg.secs_per_day);
        w.add(e, comp.Busy{ .doing = doing, .total = total, .remaining = total });
        if (player != null) {
            sim.tutorial_done = true;
            _ = write_action_begun.push(.{
                .entity = e,
                .doing = doing,
                .weary = weary,
                .energy = price.energy,
                .paid = paid,
            });
        }
    }
}

/// Whether every gate of `r` passes on what agent `e` holds; a recipe with no gate always does.
fn gatesPass(w: *const World, e: Entity, cat: *const roster.Catalog, r: *const roster.Recipe) bool {
    const gates = r.gates orelse return true;
    const h = holdings.tally(w, e) orelse return false;
    return effects.gatesMet(cat, &h, &gates);
}

/// Pay `cost` at `scale` from what agent `e` holds, in place, and return the goods it took: each
/// item line first, so a stockpile cannot spend a good a line names, then each stockpile
/// (`ledger_sys.spend`). The energy is the body's, paid by the caller, and the hours the clock's.
/// The caller has checked `ledger.affords`. A line naming no good of the catalog is passed over.
pub fn pay(w: *World, e: Entity, cat: *const roster.Catalog, cost: *const roster.Cost, scale: f32) Receipt {
    var r = Receipt{};
    for (cost.items) |it| {
        const g = roster.find_good_named(cat, it.name) orelse continue;
        const t = roster.tag_of(g);
        const ge = holdings.find(w, e, t) orelse continue;
        const owner = w.get(ge, comp.Owner).?;
        const take = @min(owner.amount, it.n * scale);
        owner.amount -= take;
        r.add(t, take);
    }
    inline for (@typeInfo(roster.Cost).@"struct".field_names) |field| {
        if (comptime (@FieldType(roster.Cost, field) != f32 or std.mem.eql(u8, field, "energy") or std.mem.eql(u8, field, "hours"))) continue;
        const n = @field(cost, field);
        if (n > 0) ledger_sys.spend(w, e, cat, @field(comp, text.pascal(field)), n * scale, &r);
    }
    return r;
}

/// Abandon the work in progress of each `ActionCancelRequest`'s agent (`abandon`).
pub fn cancel(
    w: *World,
    res: *Resources,
    action_cancel_requests: world.EventReader(events.ActionCancelRequest, .actions),
) void {
    while (action_cancel_requests.next()) |it| _ = abandon(w, it.entity, res);
}

/// The **finish** half: draw each yield (the spread *is* the risk — no separate success roll),
/// deposit, and emit `ActionDone` with the receipt; a good that lands is a `GoodsChanged`. A verb
/// lost mid-task (the tool was sold while fishing, or a roster reload dropped the recipe) finishes
/// as nothing: no yield and no event.
pub fn finish(w: *World, e: Entity, res: *Resources, id: Id) void {
    const cat = &res.catalog;
    const r = roster.find_recipe(cat, id.slice());
    const v = (if (r) |rec| actions.verbOf(w, e, cat, rec, res.sim.difficulty) else null) orelse return;
    // Which of the goods the verb yields the agent held none of, so the first to land is news.
    var none: [Receipt.capacity]?Tag = @splat(null);
    for (v.output.items, 0..) |it, k| {
        if (k == none.len) break;
        const g = roster.find_good_named(cat, it.name) orelse continue;
        const t = roster.tag_of(g);
        if (holdings.amount(w, e, t) == 0) none[k] = t;
    }
    const receipt = ledger_sys.draw(w, e, cat, &v.output, v.yield, res.random(), 1, 1);
    if (ledger.hasGood(&receipt)) _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
    var first_good: ?Tag = null;
    for (none) |maybe| if (maybe) |t| if (holdings.amount(w, e, t) > 0) {
        first_good = t;
        break;
    };
    _ = res.events.writer(events.ActionDone).push(.{
        .entity = e,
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
fn abandon(w: *World, e: Entity, res: *Resources) ?Reason {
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
    if (ledger.hasGood(&refund)) _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
    _ = res.events.writer(events.ActionCancelConfirmed).push(.{ .entity = e, .recipe = id, .refund = refund });
    return null;
}

// ============================ Tests ==========================================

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

/// The player, with `vigor` and `materials` of wood; Forage, which has no gate, is its.
fn spawn_agent(w: *World, res: *Resources, vigor: f32, materials: f32) Entity {
    const e = w.spawn(.{ comp.Vigor{ .v = vigor, .max = 10 }, comp.Holdings{}, tag.Player{} });
    if (materials > 0) stacks_sys.put(w, &res.catalog, e, .Wood, materials);
    return e;
}

/// Write `ActionBegin` for agent `e` and recipe `id`, and run the handler.
fn beginAs(w: *World, res: *Resources, e: Entity, id: []const u8) void {
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of(id).? });
    world.run(w, res, begin);
}

test "begin pays upfront and starts the work silently; finish deposits and logs the one line" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    // 0 materials on purpose: a zero-input action must act at stock 0.
    const e = spawn_agent(&w, &res, 10, 0);

    beginAs(&w, &res, e, "forage");
    logged(&w, &res);

    // Paid and busy — but nothing delivered yet.
    try testing.expectApproxEqAbs(@as(f32, 8.3), w.get(e, comp.Vigor).?.v, 1e-5); // 10 − 1.7 energy
    const b = w.get(e, comp.Busy).?;
    try testing.expect(b.isLabor("forage"));
    try testing.expectEqual(res_mod.hours_to_secs(4, res.config.secs_per_day), b.total); // Forage's 4h
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Berries)); // no deposit
    try testing.expect(res.sim.tutorial_done); // a successful begin sets run-progression memory

    // A second begin while busy must refuse, leaving no trace.
    beginAs(&w, &res, e, "forage");
    try testing.expect(only(&res, events.ActionError) != null);
    try testing.expectApproxEqAbs(@as(f32, 8.3), w.get(e, comp.Vigor).?.v, 1e-5); // unpaid

    logged(&w, &res);
    try testing.expectEqual(@as(usize, 1), res.sim.log.count); // the payment, as the work begins
    try testing.expectEqualStrings("You spent 1.7e.", res.sim.log.get(0).text());
    finish(&w, e, &res, b.doing.labor);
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
    w.add(e, comp.Busy{ .doing = .{ .labor = roster.id_of(fish) }, .total = 1, .remaining = 1 });
    try testing.expectEqual(actions.Standing.busy, actions.quote(&w, e, cat, res.config, .temperate, fish).?.standing);
}

test "begin warns once when its own toll crosses into weakness" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 4, 0); // 40% — paying 1.7 lands at 23%, across the WEARY line

    beginAs(&w, &res, e, "forage");
    logged(&w, &res);
    try testing.expectApproxEqAbs(@as(f32, 2.3), w.get(e, comp.Vigor).?.v, 1e-5); // 4 − 1.7
    try testing.expectEqual(@as(usize, 2), res.sim.log.count); // the payment, then the weakness warning
    try testing.expectEqualStrings("You spent 1.7e.", res.sim.log.get(1).text());
    try testing.expectEqualStrings("You feel weak. Work will yield less.", res.sim.log.get(0).text());
}

test "begin refuses when energy would hit zero, leaving no trace" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 1.7, 0); // exactly the price — strict gate must refuse

    beginAs(&w, &res, e, "forage");
    logged(&w, &res);
    try testing.expect(only(&res, events.ActionError) != null);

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
    beginAs(&w, &res, e, "go_fish");
    logged(&w, &res);
    try testing.expectApproxEqAbs(@as(f32, 2.8), holdings.amount(&w, e, .Wood), 1e-5); // the bait
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    try testing.expectEqualStrings("You spent 3.0e 0.2 Wood.", res.sim.log.get(0).text());
    const b = w.get(e, comp.Busy).?.*;
    finish(&w, e, &res, b.doing.labor);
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
    finish(&w, e, &res, Id.of("go_fish").?);
    logged(&w, &res);
    try testing.expect(only(&res, events.ActionDone) == null);
    try testing.expectEqual(@as(usize, 0), res.sim.log.count);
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

test "abandon salvages half a build's item lines, frees the body, and raises nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try cancel_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, &res, 10, 6);
    stacks_sys.set(&w, cat, e, .Plank, 4);

    beginAs(&w, &res, e, "make_saw_pit");
    try testing.expect(w.has(e, comp.Busy));
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Plank)); // the item line first
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Wood)); // then the materials

    try testing.expect(abandon(&w, e, &res) == null);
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

test "abandon frees a body at labor and salvages its item lines; an idle body refuses" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try cancel_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, &res, 10, 0);
    try testing.expectEqual(Reason.nothing_to_cancel, abandon(&w, e, &res).?); // nothing in progress
    try testing.expect(only(&res, events.ActionCancelConfirmed) == null);

    stacks_sys.set(&w, cat, e, .Corn, 4);
    beginAs(&w, &res, e, "make_flour");
    try testing.expect(w.has(e, comp.Busy));
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Corn));
    try testing.expect(abandon(&w, e, &res) == null);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectApproxEqAbs(4 * res.config.cancel_refund, holdings.amount(&w, e, .Corn), 1e-5);
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Flour)); // nothing was made
    try testing.expect(only(&res, events.ActionCancelConfirmed).?.recipe.is("make_flour"));
}

const snares = Id.of("make_wire_snares").?;

test "the begin handler refuses a begin the body cannot pay, and one naming no recipe, without mutating" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 1.7, 0);
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of("forage").? });
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of("no_such_recipe").? });
    world.run(&w, &res, begin);

    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectApproxEqAbs(@as(f32, 1.7), w.get(e, comp.Vigor).?.v, 1e-6);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.ActionBegun));
    try testing.expectEqual(@as(usize, 2), res.events.len(events.ActionError));
}

test "the begin handler begins the work once and emits ActionBegun" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 10, 0);
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of("forage").? });
    world.run(&w, &res, begin);
    world.run(&w, &res, begin); // the event is consumed once

    try testing.expect(w.get(e, comp.Busy).?.isLabor("forage"));
    const begun = only(&res, events.ActionBegun).?;
    try testing.expectEqual(e, begun.entity);
    try testing.expect(begun.doing.labor.is("forage"));
}

test "the begin handler refuses a build the agent is short of, without mutating" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 10, 1); // short of the build order
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = snares });
    world.run(&w, &res, begin);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectEqual(@as(f32, 1), holdings.amount(&w, e, .Wood));
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v);
    try testing.expect(only(&res, events.ActionBegun) == null);
}

test "the begin handler begins a build for a recipe that raises a building; the cancel handler frees the body and emits ActionCancelConfirmed" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const order = roster.find_recipe(&res.catalog, snares.slice()).?.cost.biomass;
    const e = spawn_agent(&w, &res, 10, order);
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = snares });
    world.run(&w, &res, begin);
    try testing.expect(w.get(e, comp.Busy).?.isBuild(snares.slice()));
    const begun = only(&res, events.ActionBegun).?;
    try testing.expect(begun.doing.build.is(snares.slice()));
    try testing.expectEqual(order, begun.paid.total());

    _ = res.events.writer(events.ActionCancelRequest).push(.{ .entity = e });
    world.run(&w, &res, cancel);
    try testing.expect(!w.has(e, comp.Busy));
    const back = only(&res, events.ActionCancelConfirmed).?;
    try testing.expect(back.recipe.is(snares.slice()));
    try testing.expectEqual(@as(usize, 0), back.refund.slice().len); // its cost names no goods to salvage
}

test "the cancel handler refuses on an idle body without mutating" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 10, 5);
    _ = res.events.writer(events.ActionCancelRequest).push(.{ .entity = e });
    world.run(&w, &res, cancel);
    try testing.expectEqual(@as(f32, 5), holdings.amount(&w, e, .Wood));
    try testing.expect(only(&res, events.ActionCancelConfirmed) == null);
}
