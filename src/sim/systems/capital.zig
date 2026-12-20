//! Capital: the build path over the authored roster's buildings, and what owning a good or a
//! building does.
//!
//! A building is a good whose `.attr` sets `Building` (`assets/roster/goods.zon`), raised by the
//! recipe whose output yields it (`assets/roster/recipes.zon`), which holds its cost and its
//! gates; a build is named by that recipe's id. An agent owns a building as it owns any good, as
//! its tag and an `Owner` (`systems/holdings.zig`), one standing per unit held; a building no recipe
//! raises stands for everyone. A verb's yield makes a good and a trade moves it; a change of
//! ownership is a `GoodsChanged`. `begin` asks the build's quote at apply time; the quote, the
//! gates and what an agent owns are read in `queries/capital.zig`.
//!
//! Every building and good carries a count, and owning one is no reason you can't make another:
//! a second unit is stock.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../formats/roster.zig");
const effects = @import("../queries/effects.zig");
const ledger = @import("../queries/ledger.zig");
const ledger_sys = @import("./ledger.zig");
const ecs = @import("../ecs.zig");
const res_mod = @import("../res.zig");
const events = @import("../events.zig");
const holdings = @import("../queries/holdings.zig");
const stacks_sys = @import("./stacks.zig");
const capital = @import("../queries/capital.zig");
const Id = @import("../kernel/text.zig").Id;

const World = ecs.World;
const Entity = ecs.Entity;
const Tag = ecs.Tag;
const Resources = res_mod.Resources;
const Band = res_mod.Band;
const Catalog = roster.Catalog;
const Reason = events.Refused.Reason;
const Receipt = @FieldType(events.WorkDone, "receipt");

// --- build / acquire / release ------------------------------------------------------------

/// Begin raising a building with recipe `id`, the one whose output yields it: pay the energy, the
/// stockpiles and the goods upfront and start the work — the building, and whatever it does,
/// arrives only when `finish` resolves, the recipe's hours later. Emits `WorkBegun` with the
/// goods paid and returns null; when the quote is not ready it changes nothing and returns why.
/// Dying mid-build loses the work.
pub fn begin(w: *World, e: Entity, res: *Resources, id: []const u8) ?Reason {
    const cat = &res.catalog;
    const r = roster.find_recipe(cat, id) orelse return .unavailable;
    const q = capital.quote(w, e, cat, res.sim.difficulty, r) orelse return .unavailable;
    if (!q.ready()) return switch (q.standing) {
        .ready => unreachable,
        inline else => |t| @field(Reason, @tagName(t)),
    };
    const vigor = w.get(e, comp.Vigor).?;
    const was = res.config.condition(vigor.v / vigor.max);
    vigor.v -= q.price.energy;
    // The band the toll moves is the build's, not the metabolism's (`Band`).
    const crossing = Band.crossing(was, res.config.condition(vigor.v / vigor.max));
    const paid = ledger_sys.pay(w, e, cat, &q.price, 1);
    if (ledger.hasGood(&paid)) goodsMoved(w, e, res);
    _ = res.events.writer(events.WorkBegun).push(.{
        .agent = e,
        .doing = .{ .build = roster.id_of(r) },
        .weary = Band.wearied(crossing),
        .energy = q.price.energy,
        .paid = paid,
    });
    const total = res_mod.hours_to_secs(q.price.hours, res.config.secs_per_day);
    // quality is a labor concept — a build either completes or it doesn't, so lock 1.
    w.add(e, comp.Busy{ .doing = .{ .build = roster.id_of(r) }, .total = total, .remaining = total, .quality = 1 });
    return null;
}

/// Completion of a build with recipe `id`: one more unit of the building it raises, its effect
/// settled if this is the first (a repeat build is stock, not a second effect), and `WorkDone`
/// with the unit as its receipt and the count now owned, then `GoodsChanged`. A recipe lost
/// mid-build (a roster reload dropped it, or it no longer raises a building) finishes as
/// nothing, `WorkLost`. Called by `systems.resolve_busy`.
pub fn finish(w: *World, e: Entity, res: *Resources, id: Id) void {
    const cat = &res.catalog;
    const r = roster.find_recipe(cat, id.slice());
    const building = (if (r) |rec| roster.raises(cat, rec) else null) orelse {
        _ = res.events.writer(events.WorkLost).push(.{ .agent = e, .doing = .{ .build = id } });
        return;
    };
    const t = roster.tag_of(building);
    stacks_sys.put(w, cat, e, t, 1);
    var receipt = Receipt{};
    receipt.add(t, 1);
    _ = res.events.writer(events.WorkDone).push(.{
        .agent = e,
        .doing = .{ .build = id },
        .receipt = receipt,
        .owned = capital.buildingCount(w, e, t),
    });
    _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// Own `units` more of the good tagged `good`, arrived without a verb (a trade). Emits
/// `GoodsChanged`; the trade states its own outcome. An entity that is no agent (no
/// `comp.Holdings`) takes nothing.
pub fn acquire(w: *World, e: Entity, res: *Resources, good: Tag, units: u32) void {
    if (!w.has(e, comp.Holdings)) return;
    stacks_sys.put(w, &res.catalog, e, good, @floatFromInt(units));
    if (units > 0) _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// After a verb's yield or a payment moved goods: emit `GoodsChanged`.
pub fn goodsMoved(w: *World, e: Entity, res: *Resources) void {
    _ = w;
    _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// Lose up to `units` of the good tagged `good`. Emits `GoodsChanged` when any left. Returns how
/// many actually left.
pub fn release(w: *World, e: Entity, res: *Resources, good: Tag, units: u32) u32 {
    const had = holdings.amount(w, e, good);
    const taken: u32 = @min(@as(u32, @intFromFloat(@floor(had))), units);
    stacks_sys.put(w, &res.catalog, e, good, -@as(f32, @floatFromInt(taken)));
    if (taken > 0) _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
    return taken;
}

/// Break one unit: `release` plus `GoodBroke`. Nothing calls it (nothing reads a good's
/// `decay`); it is the one path for losing a good to breakage.
pub fn break_one(w: *World, e: Entity, res: *Resources, good: Tag) void {
    if (release(w, e, res, good, 1) == 0) return;
    _ = res.events.writer(events.GoodBroke).push(.{ .agent = e, .good = good });
}

/// Abandon a build in progress: salvage `config.cancel_refund` of the item lines of the raising
/// recipe's price, at the price the run's difficulty sets now (`effects.price`; `ledger_sys.refund`
/// gives no stockpile back, since which goods paid it was the payment's choice), and free the
/// body. The energy and every hour already spent are gone — this is an exit, not an undo. The
/// refund is flat rather than prorated because the cost is charged in full at `begin` and nothing
/// draws it down over time. A recipe the roster no longer has salvages nothing. Refuses on a labor
/// verb (half-foraging is not a thing you can take materials back from) and on an idle body,
/// returning `nothing_to_cancel`; otherwise emits `BuildCancelled` with what came back and returns
/// null.
pub fn cancel_build(w: *World, e: Entity, res: *Resources) ?Reason {
    const busy = w.get(e, comp.Busy) orelse return .nothing_to_cancel;
    const id = switch (busy.doing) {
        .build => |r| r,
        .labor => return .nothing_to_cancel,
    };
    const cat = &res.catalog;
    const refund = if (roster.find_recipe(cat, id.slice())) |r| blk: {
        const price = effects.price(r, res.sim.difficulty);
        break :blk ledger_sys.refund(w, e, cat, &price, res.config.cancel_refund);
    } else Receipt{};
    w.remove(e, comp.Busy);
    if (ledger.hasGood(&refund)) goodsMoved(w, e, res);
    _ = res.events.writer(events.BuildCancelled).push(.{ .agent = e, .recipe = id, .refund = refund });
    return null;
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

/// An agent with `vigor` and `materials` of wood.
fn spawn_test_agent(w: *World, res: *Resources, vigor: f32, materials: f32) Entity {
    const e = w.spawn(.{ comp.Vigor{ .v = vigor, .max = vigor }, comp.Holdings{} });
    if (materials > 0) stacks_sys.put(w, &res.catalog, e, .Wood, materials);
    return e;
}

fn recipe(cat: *const Catalog, id: []const u8) *const roster.Recipe {
    return roster.find_recipe(cat, id).?;
}

fn heldVerb(w: *World, e: Entity, cat: *const Catalog, id: []const u8) bool {
    return effects.held(cat, &holdings.tally(w, e).?, recipe(cat, id));
}

/// The one live event of `T`, or null when there is none.
fn only(res: *Resources, comptime T: type) ?T {
    var cursor: u64 = 0;
    const r = res.events.readerAt(T, &cursor);
    const first = r.next() orelse return null;
    std.debug.assert(r.next() == null);
    return first;
}

/// The last live event of `T`, or null when there is none.
fn last(res: *Resources, comptime T: type) ?T {
    var cursor: u64 = 0;
    const r = res.events.readerAt(T, &cursor);
    var out: ?T = null;
    while (r.next()) |ev| out = ev;
    return out;
}

test "build pays upfront and starts the work; finish raises the root cellar and its first unit" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const cellar = recipe(cat, "make_root_cellar");
    const price = cellar.cost;
    const e = spawn_test_agent(&w, &res, 20, price.biomass); // exactly the order — spendable to 0
    stacks_sys.set(&w, cat, e, .Shovel, 1); // its gate

    try testing.expect(begin(&w, e, &res, "make_root_cellar") == null);

    // Paid and busy — the cellar doesn't exist until the work completes.
    try testing.expectEqual(@as(u32, 0), capital.buildingCount(&w, e, .RootCellar));
    try testing.expectEqual(20 - price.energy, w.get(e, comp.Vigor).?.v);
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Wood)); // spent to 0, in wood
    const b = w.get(e, comp.Busy).?.*;
    try testing.expect(b.isBuild("make_root_cellar"));
    try testing.expectEqual(res_mod.hours_to_secs(price.hours, res.config.secs_per_day), b.total);
    const begun = only(&res, events.WorkBegun).?;
    try testing.expect(begun.doing.build.is("make_root_cellar"));
    try testing.expectEqual(Tag.Wood, begun.paid.slice()[0].good); // the receipt names the goods
    try testing.expectEqual(price.biomass, begun.paid.total());

    w.remove(e, comp.Busy);
    finish(&w, e, &res, b.doing.build);
    try testing.expectEqual(@as(u32, 1), capital.buildingCount(&w, e, .RootCellar));
    try testing.expect(capital.owns(&w, e, cat, .RootCellar));
    const done = only(&res, events.WorkDone).?;
    try testing.expect(done.doing.build.is("make_root_cellar"));
    try testing.expectEqual(Tag.RootCellar, done.receipt.slice()[0].good);
    try testing.expectEqual(@as(u32, 1), done.owned);
}

test "begin refuses when unaffordable or busy, and a name that raises nothing; the quote says why" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const snares = recipe(cat, "make_wire_snares");
    const order = snares.cost.biomass;
    const e = spawn_test_agent(&w, &res, 10, order - 1); // one material short

    try testing.expectEqual(capital.Standing.short, capital.quote(&w, e, cat, .temperate, snares).?.standing);
    try testing.expectEqual(Reason.short, begin(&w, e, &res, "make_wire_snares").?);
    try testing.expect(!w.has(e, comp.Busy)); // refused, no work started
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v); // unpaid
    try testing.expectEqual(Reason.unavailable, begin(&w, e, &res, "forage").?); // labor, not a build
    try testing.expectEqual(Reason.unavailable, begin(&w, e, &res, "make_nothing").?);

    stacks_sys.set(&w, cat, e, .Wood, order + 3);
    try testing.expect(begin(&w, e, &res, "make_wire_snares") == null); // starts the build
    try testing.expectEqual(capital.Standing.busy, capital.quote(&w, e, cat, .temperate, snares).?.standing);
    try testing.expectEqual(Reason.busy, begin(&w, e, &res, "make_wire_snares").?); // must refuse, not double-pay
    try testing.expectEqual(@as(f32, 3), holdings.amount(&w, e, .Wood)); // paid once

    w.remove(e, comp.Busy);
    finish(&w, e, &res, roster.id_of(snares));
    try testing.expectEqual(@as(u32, 1), capital.quote(&w, e, cat, .temperate, snares).?.count); // owned, and still buildable
    _ = begin(&w, e, &res, "make_wire_snares"); // short of a second
    try testing.expect(!w.has(e, comp.Busy));
}

test "a repeat build is stock: the count rises, one kind raised" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const snares = recipe(cat, "make_wire_snares");
    const e = spawn_test_agent(&w, &res, 10, snares.cost.biomass * 3);

    _ = begin(&w, e, &res, "make_wire_snares");
    w.remove(e, comp.Busy);
    finish(&w, e, &res, roster.id_of(snares));
    try testing.expectEqual(@as(u32, 1), capital.buildingCount(&w, e, .WireSnares));

    _ = begin(&w, e, &res, "make_wire_snares");
    w.remove(e, comp.Busy);
    finish(&w, e, &res, roster.id_of(snares));
    try testing.expectEqual(@as(u32, 2), capital.buildingCount(&w, e, .WireSnares));
    try testing.expectEqual(@as(u32, 2), last(&res, events.WorkDone).?.owned);
    try testing.expectEqual(@as(u32, 1), capital.buildingsOwned(&w, e, cat)); // kinds, not units
}

test "a spare good stays owned; the last one leaves, and its breaking is an event" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_test_agent(&w, &res, 10, 0);
    try testing.expect(!heldVerb(&w, e, cat, "hunt"));
    acquire(&w, e, &res, .Spear, 2);
    try testing.expect(heldVerb(&w, e, cat, "hunt")); // the spear opens the hunt

    // Losing a spare keeps the verb; losing the last spear takes it.
    break_one(&w, e, &res, .Spear);
    try testing.expectEqual(@as(f32, 1), holdings.amount(&w, e, .Spear));
    try testing.expect(heldVerb(&w, e, cat, "hunt"));
    break_one(&w, e, &res, .Spear);
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Spear));
    try testing.expect(!heldVerb(&w, e, cat, "hunt"));
    try testing.expectEqual(Tag.Spear, last(&res, events.GoodBroke).?.good);
    break_one(&w, e, &res, .Spear); // nothing left to break: no event
    try testing.expectEqual(@as(usize, 2), res.events.len(events.GoodBroke));

    // A trade with no agent moves nothing.
    const stranger = w.spawn(.{comp.Vigor{}});
    acquire(&w, stranger, &res, .Spear, 1);
    try testing.expect(holdings.find(&w, stranger, .Spear) == null);
}

test "the shelter waits on its gates, and owning it ends Act I" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const shelter = recipe(cat, "make_shelter");
    const e = spawn_test_agent(&w, &res, 13, shelter.cost.biomass + 80); // the price and 80 over
    stacks_sys.set(&w, cat, e, .Firepit, 1);
    stacks_sys.set(&w, cat, e, .LeafBed, 1);

    // Its gate: without the rope bag the shelter needs it.
    try testing.expectEqual(capital.Standing.needs, capital.quote(&w, e, cat, .temperate, shelter).?.standing);
    try testing.expectEqualStrings("RopeBag", capital.firstUnmetGate(&w, e, cat, shelter).?);
    try testing.expectEqual(Reason.needs, begin(&w, e, &res, "make_shelter").?);
    try testing.expect(!w.has(e, comp.Busy));

    stacks_sys.set(&w, cat, e, .RopeBag, 1);
    try testing.expect(begin(&w, e, &res, "make_shelter") == null);
    try testing.expect(w.get(e, comp.Busy).?.isBuild("make_shelter"));
    try testing.expectEqual(@as(f32, 13 - shelter.cost.energy), w.get(e, comp.Vigor).?.v);
    try testing.expectEqual(@as(f32, 80), holdings.amount(&w, e, .Wood)); // what was over the price
    try testing.expect(!capital.ownsMilestone(&w, e, cat, .act_one));

    w.remove(e, comp.Busy);
    finish(&w, e, &res, roster.id_of(shelter));
    try testing.expect(capital.ownsMilestone(&w, e, cat, .act_one));
}

test "cancel salvages half the build's goods, frees the body, and raises nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res_over(.{
        .goods =
        \\.{
        \\    .{ .name = "Wood", .attr = .{ .good = true, .biomass = 1.0 }, .effects = null, .copy = null },
        \\    .{ .name = "Plank", .attr = .{ .good = true, .biomass = 2.0 }, .effects = null, .copy = null },
        \\    .{ .name = "SawPit", .attr = .{ .building = true }, .effects = null, .copy = null },
        \\}
        ,
        .recipes =
        \\.{ .{ .id = "make_saw_pit", .name = "Build saw pit", .cost = .{ .energy = 2.0, .hours = 8.0, .biomass = 6.0, .items = .{.{ .name = "Plank", .n = 4 }} },
        \\      .gates = null, .output = .{ .items = .{.{ .name = "SawPit", .draw = .{ .fixed = 1.0 } }} } } }
        ,
    });
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_test_agent(&w, &res, 10, 6);
    stacks_sys.set(&w, cat, e, .Plank, 4);

    try testing.expect(begin(&w, e, &res, "make_saw_pit") == null);
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Plank)); // the item line first
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Wood)); // then the materials

    try testing.expect(cancel_build(&w, e, &res) == null);
    try testing.expect(!w.has(e, comp.Busy)); // the body is free again
    try testing.expectEqual(@as(u32, 0), capital.buildingCount(&w, e, .SawPit)); // and owns nothing for the trouble
    try testing.expectApproxEqAbs(4 * res.config.cancel_refund, holdings.amount(&w, e, .Plank), 1e-5);
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Wood)); // a stockpile is not given back
    const back = only(&res, events.BuildCancelled).?;
    try testing.expect(back.recipe.is("make_saw_pit"));
    try testing.expectEqual(Tag.Plank, back.refund.slice()[0].good);
    // The energy is gone with the hours — cancelling is an exit, not an undo.
    try testing.expectEqual(@as(f32, 8), w.get(e, comp.Vigor).?.v);
}

test "cancel refuses on labor, and on an idle body" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_test_agent(&w, &res, 10, 5);

    try testing.expectEqual(Reason.nothing_to_cancel, cancel_build(&w, e, &res).?); // nothing in progress

    w.add(e, comp.Busy{ .doing = .{ .labor = Id.of("forage").? }, .total = 10, .remaining = 4, .quality = 1 });
    try testing.expectEqual(Reason.nothing_to_cancel, cancel_build(&w, e, &res).?); // `Busy` covers labor too
    try testing.expect(w.has(e, comp.Busy)); // still foraging
    try testing.expectEqual(@as(f32, 5), holdings.amount(&w, e, .Wood));
    try testing.expect(only(&res, events.BuildCancelled) == null);
}

test "a build whose recipe is gone finishes as nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_test_agent(&w, &res, 10, 0);
    finish(&w, e, &res, Id.of("make_nothing").?);
    try testing.expect(only(&res, events.WorkLost).?.doing.build.is("make_nothing"));
    try testing.expect(only(&res, events.WorkDone) == null);
}
