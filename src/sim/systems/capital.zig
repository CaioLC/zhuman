//! Capital: the build path over the authored roster's buildings, and what owning a good or a
//! building does.
//!
//! A building is a record in `assets/roster/buildings.zon` (`roster.zig`); an agent owns it as
//! a count on `comp.Buildings`, and a building that costs nothing stands without one. A good is
//! a record in `assets/roster/goods.zon`, held as a stack (`systems/stacks.zig`): a verb's yield
//! makes it, a trade moves it. Every change of ownership *settles* the body and larder
//! (`effects.apply`). What a good or a building does to a **verb** is never stored —
//! `effects.verb` derives it. `begin` asks the build's quote at apply time; the quote, the gates
//! and what an agent owns are read in `queries/capital.zig`.
//!
//! Every building and good carries a count, and owning one is no reason you can't make
//! another. **Only the first unit carries the effect**: a second pair of sandals is stock, not
//! a deeper discount, so the effect lands on the way in from absent and leaves with the last
//! unit; losing a spare keeps it.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../roster.zig");
const effects = @import("../queries/effects.zig");
const effects_sys = @import("./effects.zig");
const ledger = @import("../queries/ledger.zig");
const ledger_sys = @import("./ledger.zig");
const actions = @import("./actions.zig");
const ecs = @import("../ecs.zig");
const res_mod = @import("../res.zig");
const world = @import("../ecs.zig");
const events = @import("../events.zig");
const views = @import("../views.zig");
const stacks = @import("../queries/stacks.zig");
const stacks_sys = @import("./stacks.zig");
const capital = @import("../queries/capital.zig");

const World = world.World;
const Entity = world.Entity;
const Resources = res_mod.Resources;
const Catalog = roster.Catalog;
const Reason = events.Refused.Reason;
const Receipt = @FieldType(events.WorkDone, "receipt");

// --- build / acquire / release ------------------------------------------------------------

/// Begin building `bi`: pay the energy, the resources and the goods upfront and start the work
/// — the building, and whatever it does, arrives only when `finish` resolves,
/// `input.consumes.hours` later. Emits `WorkBegun` and returns null; when the quote is not ready
/// it changes nothing and returns why. Dying mid-build loses the work.
pub fn begin(w: *World, e: Entity, res: *Resources, bi: u16) ?Reason {
    const cat = &res.catalog;
    if (bi >= cat.buildings.len) return .unavailable;
    const q = capital.quote(w, e, cat, res.sim.difficulty, bi) orelse return .unavailable;
    if (!q.ready()) return switch (q.standing) {
        .ready => unreachable,
        inline else => |t| @field(Reason, @tagName(t)),
    };
    const price = &q.price;
    const vigor = w.get(e, comp.Vigor).?;
    const was = views.Condition.ofVigor(&res.config, vigor);
    vigor.v -= price.energy;
    // The band the toll moves is the build's, not the metabolism's (`views.Condition`).
    const crossing = views.Condition.crossing(was, views.Condition.ofVigor(&res.config, vigor));
    ledger_sys.pay(w, e, cat, price, 1);
    _ = res.events.writer(events.WorkBegun).push(.{
        .agent = e,
        .doing = .{ .build = bi },
        .weary = views.Condition.wearied(crossing),
        .energy = price.energy,
        .paid = ledger.receiptOf(cat, price, 1),
    });
    const total = res_mod.hours_to_secs(price.hours, res.config.secs_per_day);
    // quality is a labor concept — a build either completes or it doesn't, so lock 1.
    w.add(e, comp.Busy{ .doing = .{ .build = bi }, .total = total, .remaining = total, .quality = 1 });
    return null;
}

fn ensureBuildings(w: *World, e: Entity) *comp.Buildings {
    if (w.get(e, comp.Buildings)) |b| return b;
    w.add(e, comp.Buildings{});
    return w.get(e, comp.Buildings).?;
}

/// Completion of a build: own one more unit, settle its effect if this is the first (a repeat
/// build is stock, not a second effect), and emit `WorkDone` with the unit as its receipt and
/// the count now owned, then `GoodsChanged`. Called by `systems.resolve_busy`.
pub fn finish(w: *World, e: Entity, res: *Resources, bi: u16) void {
    const cat = &res.catalog;
    const b = ensureBuildings(w, e);
    const was = b.count[bi];
    b.count[bi] += 1;
    const owned = b.count[bi];
    if (was == 0) settle(w, e, cat);
    var receipt = Receipt{};
    receipt.add(bi, 1);
    _ = res.events.writer(events.WorkDone).push(.{
        .agent = e,
        .doing = .{ .build = bi },
        .receipt = receipt,
        .owned = owned,
    });
    _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// Own `units` more of a good that arrived without a verb (a trade). The effect lands once, on
/// the way in from absent. Emits `GoodsChanged`; the trade states its own outcome.
pub fn acquire(w: *World, e: Entity, res: *Resources, gi: u16, units: u32) void {
    if (!w.has(e, comp.Granted)) return;
    const was = stacks.amount(w, e, gi);
    stacks_sys.put(w, &res.catalog, e, gi, @floatFromInt(units));
    if (was == 0 and units > 0) settle(w, e, &res.catalog);
    if (units > 0) _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// After a verb's yield or a payment moved goods: settle the body and larder, and emit
/// `GoodsChanged`.
pub fn goodsMoved(w: *World, e: Entity, res: *Resources) void {
    settle(w, e, &res.catalog);
    _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// Lose up to `units` of a good, spares first; the effect leaves with the last unit.
/// Emits `GoodsChanged` when any left. Returns how many actually left.
pub fn release(w: *World, e: Entity, res: *Resources, gi: u16, units: u32) u32 {
    const had = stacks.amount(w, e, gi);
    const taken: u32 = @min(@as(u32, @intFromFloat(@floor(had))), units);
    stacks_sys.put(w, &res.catalog, e, gi, -@as(f32, @floatFromInt(taken)));
    if (had > 0 and stacks.amount(w, e, gi) == 0) settle(w, e, &res.catalog);
    if (taken > 0) _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
    return taken;
}

/// Break one unit: `release` plus `GoodBroke`. Nothing calls it (nothing reads a good's
/// `decay`); it is the one path for losing a good to breakage.
pub fn break_one(w: *World, e: Entity, res: *Resources, gi: u16) void {
    if (release(w, e, res, gi, 1) == 0) return;
    _ = res.events.writer(events.GoodBroke).push(.{ .agent = e, .gi = gi });
}

/// Abandon a build in progress: salvage `config.cancel_refund` of the build's resources, at the
/// price the run's difficulty sets now (`effects.price`), and free the body. The energy and every hour already spent are gone — this is an exit from a
/// four-day build with an emptying larder, not an undo. The refund is flat rather than
/// prorated because the resources are charged in full at `begin` and nothing draws them down
/// over time. Refuses on a labor verb (half-foraging is not a thing you can take materials back
/// from) and on an idle body, returning `nothing_to_cancel`; otherwise emits `BuildCancelled`
/// with what came back and returns null.
pub fn cancel_build(w: *World, e: Entity, res: *Resources) ?Reason {
    const busy = w.get(e, comp.Busy) orelse return .nothing_to_cancel;
    const bi = switch (busy.doing) {
        .build => |b| b,
        .labor => return .nothing_to_cancel,
    };
    const cat = &res.catalog;
    const price = effects.price(cat, bi, res.sim.difficulty);
    const refund = ledger_sys.refund(w, e, cat, &price, res.config.cancel_refund);
    w.remove(e, comp.Busy);
    if (ledger.hasGood(&refund)) goodsMoved(w, e, res);
    _ = res.events.writer(events.BuildCancelled).push(.{ .agent = e, .bi = bi, .refund = refund });
    return null;
}

/// Every change of ownership ends here: the body and larder take the goods' contribution.
/// Public for a fixture that sets counts by hand.
pub fn settle(w: *World, e: Entity, cat: *const Catalog) void {
    effects_sys.apply(w, e, cat);
}

// ============================ Tests ==========================================

const testing = std.testing;

/// The simulation's resources with the shipped catalog. The caller deinits the catalog.
fn test_res() !Resources {
    return test_res_over(roster.shipped);
}

fn test_res_over(src: roster.Sources) !Resources {
    return .{
        .sim = .{ .prng = std.Random.DefaultPrng.init(7) },
        .catalog = try roster.load(testing.allocator, src, null),
    };
}

/// Word the facts emitted so far, as the frame's log system does.
fn logged(w: *World, res: *Resources) void {
    world.run(w, res, @import("./log.zig").log);
}

fn spawn_test_agent(w: *World, materials: f32) Entity {
    return w.spawn(.{
        comp.Vigor{ .v = 10, .max = 10 },
        comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0.05 },
        comp.InventoryBiomass{ .v = materials },
        comp.Buildings{},
        comp.Granted{},
    });
}

fn count(w: *World, e: Entity, cat: *const Catalog, id: []const u8) u32 {
    if (cat.goodIndex(id)) |gi| return @intFromFloat(stacks.amount(w, e, gi));
    return w.get(e, comp.Buildings).?.count[cat.buildingIndex(id).?];
}

fn heldVerb(w: *World, e: Entity, cat: *const Catalog, id: []const u8) bool {
    return effects.held(cat, effects.holdingsOf(w, e).?, cat.actionIndex(id).?);
}

test "build pays upfront and starts the work; finish raises the garden bed and opens its recipe" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const bed = cat.buildingIndex("farm_bed").?;
    const price = cat.buildings[bed].input.consumes;
    const e = spawn_test_agent(&w, price.biomass); // exactly the order — spendable to 0
    try testing.expect(!heldVerb(&w, e, cat, "tend_garden")); // no bed, no recipe

    try testing.expect(begin(&w, e, &res, bed) == null);

    // Paid and busy — the bed doesn't exist until the work completes.
    try testing.expectEqual(@as(u32, 0), count(&w, e, cat, "farm_bed"));
    try testing.expect(!heldVerb(&w, e, cat, "tend_garden"));
    try testing.expectEqual(10 - price.energy, w.get(e, comp.Vigor).?.v);
    try testing.expectEqual(@as(f32, 0), w.get(e, comp.InventoryBiomass).?.v); // spent to 0
    const b = w.get(e, comp.Busy).?;
    try testing.expect(b.isBuild(bed));
    try testing.expectEqual(res_mod.hours_to_secs(price.hours, res.config.secs_per_day), b.total);

    finish(&w, e, &res, bed);
    logged(&w, &res);
    try testing.expectEqual(@as(u32, 1), count(&w, e, cat, "farm_bed"));
    try testing.expect(heldVerb(&w, e, cat, "tend_garden")); // the recipe it runs
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    var want: [160]u8 = undefined;
    const line = try std.mem.print(&want, "{s} built. {s}", .{ cat.buildings[bed].name, cat.buildings[bed].copy });
    try testing.expectEqualStrings(line, res.sim.log.get(0).text());
}

test "begin refuses when unaffordable or busy; the quote says why" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const rod = cat.buildingIndex("wire_snares").?;
    const order = cat.buildings[rod].input.consumes.biomass;
    const e = spawn_test_agent(&w, order - 1); // one material short

    try testing.expectEqual(capital.Standing.short, capital.quote(&w, e, cat, .temperate, rod).?.standing);
    try testing.expectEqual(roster.Resource.biomass, capital.quote(&w, e, cat, .temperate, rod).?.short.?);
    try testing.expectEqual(Reason.short, begin(&w, e, &res, rod).?);
    try testing.expect(!w.has(e, comp.Busy)); // refused, no work started
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v); // unpaid

    w.get(e, comp.InventoryBiomass).?.v = order + 12;
    _ = begin(&w, e, &res, rod); // starts the build
    try testing.expectEqual(capital.Standing.busy, capital.quote(&w, e, cat, .temperate, rod).?.standing);
    try testing.expectEqual(Reason.busy, begin(&w, e, &res, rod).?); // must refuse, not double-pay
    try testing.expectEqual(@as(f32, 12), w.get(e, comp.InventoryBiomass).?.v); // paid once

    w.remove(e, comp.Busy);
    finish(&w, e, &res, rod);
    try testing.expectEqual(@as(u32, 1), capital.quote(&w, e, cat, .temperate, rod).?.count); // owned, and still buildable
    _ = begin(&w, e, &res, rod); // 12 materials short of a second
    try testing.expect(!w.has(e, comp.Busy));
}

test "a repeat build is stock: the count rises, the effect does not" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const bed = cat.buildingIndex("wire_snares").?;
    const e = spawn_test_agent(&w, cat.buildings[bed].input.consumes.biomass * 3);

    _ = begin(&w, e, &res, bed);
    finish(&w, e, &res, bed);
    w.remove(e, comp.Busy);
    const once = w.get(e, comp.Vigor).?.max;
    try testing.expectEqual(@as(u32, 1), count(&w, e, cat, "leaf_bed"));
    try testing.expectEqual(@as(f32, 11), once); // the first bed is capital in use

    _ = begin(&w, e, &res, bed);
    finish(&w, e, &res, bed);
    w.remove(e, comp.Busy);
    try testing.expectEqual(@as(u32, 2), count(&w, e, cat, "leaf_bed"));
    try testing.expectEqual(once, w.get(e, comp.Vigor).?.max); // no second ceiling
    logged(&w, &res);
    try testing.expectEqualStrings("Another leaf bed. You have 2.", res.sim.log.get(0).text());
    try testing.expectEqual(@as(u32, 1), capital.buildingsOwned(&w, e, cat)); // kinds, not units
}

test "a spare good keeps its effect; the last one takes it" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const sandals = cat.goodIndex("sandals").?;
    const forage = cat.actionIndex("forage").?;
    const e = spawn_test_agent(&w, 0);
    const base = effects.verb(cat, effects.holdingsOf(&w, e).?, forage, .temperate).?.consumes.energy;
    acquire(&w, e, &res, sandals, 2);
    const once = effects.verb(cat, effects.holdingsOf(&w, e).?, forage, .temperate).?.consumes.energy;
    try testing.expect(once < base); // the first pair is capital in use

    // Losing a spare keeps the discount; losing the last pair takes it back.
    break_one(&w, e, &res, sandals);
    try testing.expectEqual(@as(u32, 1), count(&w, e, cat, "sandals"));
    try testing.expectEqual(once, effects.verb(cat, effects.holdingsOf(&w, e).?, forage, .temperate).?.consumes.energy);
    break_one(&w, e, &res, sandals);
    try testing.expectEqual(@as(u32, 0), count(&w, e, cat, "sandals"));
    try testing.expectEqual(base, effects.verb(cat, effects.holdingsOf(&w, e).?, forage, .temperate).?.consumes.energy);
    logged(&w, &res);
    try testing.expectEqualStrings("Your sandals broke.", res.sim.log.get(0).text());
}

test "the hatchet unlocks splitting wood; a building on it refuses until then" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res_over(.{
        .actions =
        \\.{ .{ .id = "chop_wood", .name = "Split wood", .input = .{ .consumes = .{ .energy = 3.0, .hours = 5.0 }, .requires = .{ .any = .{"hatchet"} } },
        \\      .output = .{ .biomass = .{ .uniform = 8.0 } } } }
        ,
        .goods =
        \\.{ .{ .id = "hatchet", .name = "Hatchet" } }
        ,
        .buildings =
        \\.{ .buildings = .{
        \\    .{ .id = "work_gloves", .name = "Chopping block",
        \\       .input = .{ .consumes = .{ .energy = 1.0, .hours = 4.0, .biomass = 4.0 }, .requires = .{ .all = .{"chop_wood"} } },
        \\       .effects = .{ .{ .scale = .{ .target = "chop_wood", .stat = .energy, .by = 0.75 } } } },
        \\} }
        ,
    });
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_test_agent(&w, 100);
    const hatchet = cat.goodIndex("hatchet").?;
    const gloves = cat.buildingIndex("work_gloves").?;
    try testing.expect(!heldVerb(&w, e, cat, "chop_wood")); // not held bare-handed

    // No hatchet ⟹ no Split wood ⟹ the block has nothing to improve.
    try testing.expectEqual(capital.Standing.needs, capital.quote(&w, e, cat, .temperate, gloves).?.standing);
    try testing.expectEqual(Reason.needs, begin(&w, e, &res, gloves).?);
    try testing.expect(!w.has(e, comp.Busy)); // refused, not a panic
    try testing.expectEqual(@as(f32, 100), w.get(e, comp.InventoryBiomass).?.v); // unpaid

    acquire(&w, e, &res, hatchet, 1);
    try testing.expect(heldVerb(&w, e, cat, "chop_wood"));
    try testing.expect(capital.gatesMet(&w, e, cat, gloves));
    _ = begin(&w, e, &res, gloves);
    try testing.expect(w.has(e, comp.Busy));
    w.remove(e, comp.Busy);

    break_one(&w, e, &res, hatchet);
    try testing.expect(!heldVerb(&w, e, cat, "chop_wood")); // the verb leaves with the tool
}

/// An agent stocked to build a shelter: its gate (the rope bag and leaf bed) and the unlock's
/// three conditions all met, and enough materials for the price.
fn spawn_settler(w: *World, cat: *const Catalog) Entity {
    const e = w.spawn(.{
        comp.Vigor{ .v = 13, .max = 20 }, // 13 >= the absolute 12, max is irrelevant
        comp.InventoryFood{ .v = 25, .quality = 1, .spoils = 0 }, // >= the unlock's 15
        comp.InventoryBiomass{ .v = cat.building("shelter").?.input.consumes.biomass + 80 }, // the price and 80 over
        comp.Buildings{},
        comp.Granted{},
    });
    stacks_sys.set(w, cat, e, cat.goodIndex("rope_bag").?, 1);
    const blds = w.get(e, comp.Buildings).?;
    for ([_][]const u8{ "root_cellar", "farm_bed", "wire_snares", "coop" }) |id| {
        blds.count[cat.buildingIndex(id).?] = 1; // five buildings raised >= the unlock's 5
    }
    return e;
}

test "the shelter is offered only once its standing conditions are met" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const shelter = cat.buildingIndex("shelter").?;
    const e = spawn_settler(&w, cat);

    try testing.expectEqual(@as(u32, 5), capital.buildingsOwned(&w, e, cat));
    try testing.expect(capital.unlockMet(&w, e, cat, shelter));
    try testing.expect(!capital.ownsMilestone(&w, e, cat, .act_one));

    _ = begin(&w, e, &res, shelter);
    try testing.expect(w.get(e, comp.Busy).?.isBuild(shelter));
    try testing.expectEqual(@as(f32, 5), w.get(e, comp.Vigor).?.v); // 13 - 8 energy
    try testing.expectEqual(@as(f32, 80), w.get(e, comp.InventoryBiomass).?.v); // what was over the price

    // Vigor fell below the absolute 12 mid-build — the work is already paid for, so it stands.
    try testing.expect(!capital.unlockMet(&w, e, cat, shelter));

    finish(&w, e, &res, shelter);
    try testing.expect(capital.ownsMilestone(&w, e, cat, .act_one));
    try testing.expectEqual(@as(u32, 4), capital.capacity(&w, e, cat));
}

test "each standing condition refuses the shelter on its own" {
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const shelter = cat.buildingIndex("shelter").?;
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    // Its gate: without the rope bag the shelter needs it, before any standing condition.
    {
        const e = spawn_settler(&w, cat);
        stacks_sys.set(&w, cat, e, cat.goodIndex("rope_bag").?, 0);
        try testing.expect(capital.unlockMet(&w, e, cat, shelter)); // five buildings still
        try testing.expectEqual(capital.Standing.needs, capital.quote(&w, e, cat, .temperate, shelter).?.standing);
        try testing.expectEqualStrings("rope_bag", capital.firstUnmetGate(&w, e, cat, shelter).?);
        try testing.expectEqual(Reason.needs, begin(&w, e, &res, shelter).?);
    }
    // Too tired: below the absolute 12 current vigor refuses, regardless of the ceiling.
    {
        const e = spawn_settler(&w, cat);
        w.get(e, comp.Vigor).?.v = 7;
        try testing.expectEqual(capital.Standing.unlock, capital.quote(&w, e, cat, .temperate, shelter).?.standing);
        try testing.expectEqual(Reason.unlock, begin(&w, e, &res, shelter).?);
        try testing.expect(!w.has(e, comp.Busy));
    }
    // Boundary: an *absolute* 12, independent of `max`.
    {
        const e = spawn_settler(&w, cat);
        const v = w.get(e, comp.Vigor).?;
        for ([_]f32{ 12, 20, 100 }) |ceiling| {
            v.max = ceiling;
            v.v = 11.99;
            try testing.expect(!capital.unlockMet(&w, e, cat, shelter));
            v.v = 12;
            try testing.expect(capital.unlockMet(&w, e, cat, shelter));
        }
    }
    // Larder too thin.
    {
        const e = spawn_settler(&w, cat);
        w.get(e, comp.InventoryFood).?.v = 14;
        try testing.expect(!capital.unlockMet(&w, e, cat, shelter));
    }
    // Nothing built yet - a full larder is not a settled life.
    {
        const e = spawn_settler(&w, cat);
        w.get(e, comp.Buildings).?.count[cat.buildingIndex("wire_snares").?] = 0;
        try testing.expectEqual(@as(u32, 4), capital.buildingsOwned(&w, e, cat));
        try testing.expect(!capital.unlockMet(&w, e, cat, shelter));
    }
}

test "cancel salvages half the build order, frees the body, and opens nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const rod = cat.buildingIndex("farm_bed").?;
    const order = cat.buildings[rod].input.consumes.biomass;
    const price = cat.buildings[rod].input.consumes;
    const e = spawn_test_agent(&w, order);

    _ = begin(&w, e, &res, rod);
    try testing.expectEqual(@as(f32, 0), w.get(e, comp.InventoryBiomass).?.v); // paid in full

    try testing.expect(cancel_build(&w, e, &res) == null);
    logged(&w, &res);
    try testing.expect(!w.has(e, comp.Busy)); // the body is free again
    try testing.expectEqual(@as(u32, 0), count(&w, e, cat, "farm_bed")); // and owns nothing for the trouble
    try testing.expect(!heldVerb(&w, e, cat, "tend_garden"));
    try testing.expectApproxEqAbs(order * res.config.cancel_refund, w.get(e, comp.InventoryBiomass).?.v, 1e-5);
    try testing.expectEqualStrings("You gave up on the garden bed. Salvaged 10 materials.", res.sim.log.get(0).text());
    // The energy is gone with the hours — cancelling is an exit, not an undo.
    try testing.expectEqual(10 - price.energy, w.get(e, comp.Vigor).?.v);
}

test "cancel refuses on labor, and on an idle body" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_test_agent(&w, 5);

    try testing.expectEqual(Reason.nothing_to_cancel, cancel_build(&w, e, &res).?); // nothing in progress

    w.add(e, comp.Busy{ .doing = .{ .labor = res.catalog.actionIndex("forage").? }, .total = 10, .remaining = 4, .quality = 1 });
    try testing.expectEqual(Reason.nothing_to_cancel, cancel_build(&w, e, &res).?); // `Busy` covers labor too
    try testing.expect(w.has(e, comp.Busy)); // still foraging
    try testing.expectEqual(@as(f32, 5), w.get(e, comp.InventoryBiomass).?.v);
}

test "a bought tool folds in; selling it restores the terms without it" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const rod = cat.goodIndex("fish_rod").?;
    const net = cat.goodIndex("fish_net").?;
    const fish = cat.actionIndex("fish").?;
    const e = spawn_test_agent(&w, 0);
    acquire(&w, e, &res, rod, 1);
    const base_energy = cat.actions[fish].input.consumes.energy;
    try testing.expectEqual(base_energy, effects.verb(cat, effects.holdingsOf(&w, e).?, fish, .temperate).?.consumes.energy);

    acquire(&w, e, &res, net, 1); // the net's cut folds in beside the rod, which has none
    try testing.expectApproxEqAbs(base_energy * 0.7, effects.verb(cat, effects.holdingsOf(&w, e).?, fish, .temperate).?.consumes.energy, 1e-6);
    try testing.expectEqual(@as(u32, 1), count(&w, e, cat, "fish_rod")); // the rod is still owned (sellable)

    try testing.expectEqual(@as(u32, 1), release(&w, e, &res, net, 1)); // sell the net
    try testing.expectEqual(base_energy, effects.verb(cat, effects.holdingsOf(&w, e).?, fish, .temperate).?.consumes.energy); // the rod's terms
    try testing.expectEqual(@as(u32, 1), release(&w, e, &res, rod, 1)); // sell the rod too
    try testing.expect(effects.verb(cat, effects.holdingsOf(&w, e).?, fish, .temperate) == null); // no fishing tool left ⇒ the verb goes
    try testing.expectEqual(@as(u32, 0), release(&w, e, &res, rod, 1)); // nothing left to release
}
