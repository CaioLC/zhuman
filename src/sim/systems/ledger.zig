//! `ledger` — where a record's amounts move an agent's holdings.
//!
//! Everything an agent holds is a good, one entity per good per holder (`queries/holdings.zig`). A
//! payment spends in place, on the `Owner.amount` of the goods it takes: an item line from its
//! good first, then a stockpile (`food` …) across the goods that count toward it, soonest-spoiling
//! first and then the most per unit (`pay`). What comes in lands on the good's entity or spawns it
//! (`systems/stacks.zig`'s `put`): a recipe's output (`draw`) and a cancelled build's goods
//! (`refund`). What a path checks first is read in `queries/ledger.zig`.

const std = @import("std");
const comp = @import("../components.zig");
const dist = @import("../kernel/dist.zig");
const roster = @import("../roster.zig");
const stacks = @import("./stacks.zig");
const ledger = @import("../queries/ledger.zig");

const World = @import("../ecs.zig").World;
const Entity = @import("../ecs.zig").Entity;
const Catalog = roster.Catalog;
const Resource = roster.Resource;
const Receipt = @FieldType(@import("../events.zig").WorkDone, "receipt");

/// Move `amount` of `r` into the agent's balance (negative to take). Returns false, and
/// moves nothing, when the agent holds no stock of `r`.
pub fn move(w: *World, e: Entity, r: Resource, amount: f32) bool {
    switch (r) {
        inline else => |rr| {
            if (comptime ledger.Stock(rr)) |T| {
                const s = w.get(e, T) orelse return false;
                s.v += amount;
                return true;
            }
            return false;
        },
    }
}

/// Move `n` of good `gi` (negative to take), never below zero.
fn moveGood(w: *World, cat: *const Catalog, e: Entity, gi: u16, n: f32) void {
    stacks.put(w, cat, e, gi, n);
}

/// Pay every resource amount and every good of `req` at `scale`. The caller has checked
/// `ledger.affords`.
pub fn pay(w: *World, e: Entity, cat: *const Catalog, req: *const roster.Consumes, scale: f32) void {
    for (std.enums.values(Resource)) |r| {
        const n = req.get(r);
        if (n > 0) _ = move(w, e, r, -(n * scale));
    }
    for (req.items) |it| {
        const gi = cat.goodIndex(it.id) orelse continue;
        moveGood(w, cat, e, gi, -(it.n * scale));
    }
}

/// Deposit `amount` of `id` (negative to take). A good never goes below zero. Returns false,
/// moving nothing, for an item the agent cannot hold — a building is raised, never given.
pub fn give(w: *World, e: Entity, cat: *const Catalog, id: []const u8, amount: f32) bool {
    switch (ledger.item(cat, id) orelse return false) {
        .resource => |r| return move(w, e, r, amount),
        .good => |gi| {
            moveGood(w, cat, e, gi, amount);
            return true;
        },
        .building => return false,
    }
}

/// Give back `req`'s resource amounts and goods at `scale` — a cancelled build's salvage — and
/// return what came back.
pub fn refund(w: *World, e: Entity, cat: *const Catalog, req: *const roster.Consumes, scale: f32) Receipt {
    const r = ledger.receiptOf(cat, req, scale);
    for (r.slice()) |d| switch (d.item) {
        .resource => |res| _ = move(w, e, res, d.qty),
        .good => |gi| moveGood(w, cat, e, gi, d.qty),
        .building => {},
    };
    return r;
}

/// Draw every yield of `out` at `quality` and `scale` and deposit what comes up: the
/// resources, then the goods. Returns what landed, in that order, so the caller can write the
/// receipt. `out.vigor` is the caller's.
pub fn draw(w: *World, e: Entity, cat: *const Catalog, out: *const roster.Output, items: ledger.ItemScale, rng: std.Random, quality: f32, scale: f32) Receipt {
    var r = Receipt{};
    for (std.enums.values(Resource)) |res| {
        const d = out.get(res) orelse continue;
        const amount = quality * dist.sample(d.asDist(), rng) * scale;
        _ = move(w, e, res, amount);
        r.add(.{ .resource = res }, amount);
    }
    for (out.items) |it| {
        const gi = cat.goodIndex(it.id) orelse continue;
        const n = quality * dist.sample(items.of(it.draw).asDist(), rng) * scale;
        moveGood(w, cat, e, gi, n);
        r.add(.{ .good = gi }, n);
    }
    return r;
}

// ============================ Tests =====================================================

const testing = std.testing;

/// A catalog of four goods: berries spoil fastest, fish slower, corn not at all, all food; wood is
/// materials.
fn foods() !Catalog {
    var cat = Catalog.init(testing.allocator);
    errdefer cat.deinit();
    try cat.load_goods(
        \\.{
        \\    .{ .name = "Berries", .attr = .{ .good = true, .food = 0.2, .decay = 0.5 }, .effects = null, .copy = null },
        \\    .{ .name = "Fish", .attr = .{ .good = true, .food = 1.0, .decay = 0.3 }, .effects = null, .copy = null },
        \\    .{ .name = "Corn", .attr = .{ .good = true, .food = 0.5 }, .effects = null, .copy = null },
        \\    .{ .name = "Wood", .attr = .{ .good = true, .biomass = 1.0 }, .effects = null, .copy = null },
        \\    .{ .name = "Plank", .attr = .{ .good = true, .biomass = 2.0 }, .effects = null, .copy = null },
        \\}
    , null);
    return cat;
}

test "a resource reads and moves the inventory component; a missing stock holds nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    const e = w.spawn(.{ comp.InventoryFood{ .v = 3, .quality = 1, .spoils = 0 }, comp.InventoryBiomass{ .v = 2 } });
    try testing.expectEqual(@as(f32, 3), ledger.balance(&w, e, .food));
    try testing.expectEqual(@as(f32, 2), ledger.balance(&w, e, .biomass));
    try testing.expectEqual(@as(f32, 0), ledger.balance(&w, e, .fiber)); // no component
    try testing.expect(move(&w, e, .food, 1.5));
    try testing.expectEqual(@as(f32, 4.5), ledger.balance(&w, e, .food));
    try testing.expect(!move(&w, e, .fiber, 1)); // nowhere to put it
    const bare = w.spawn(.{comp.Vigor{}});
    try testing.expectEqual(@as(f32, 0), ledger.balance(&w, bare, .food));
    try testing.expect(!move(&w, bare, .food, 1));
}

test "a stockpile is paid across its goods, soonest-spoiling first, then the most per unit, and the receipt names them" {
    var cat = try foods();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = w.spawn(.{comp.Holdings{}});
    give(&w, &cat, e, .Berries, 10); // 2 food
    give(&w, &cat, e, .Fish, 3); // 3 food
    give(&w, &cat, e, .Corn, 4); // 2 food
    try testing.expectApproxEqAbs(@as(f32, 7), holdings.total(&w, e, comp.Food), 1e-5);
    try testing.expect(!ledger.short(&w, e, &cat, &.{ .food = 7 }, 1)); // spent to exactly zero
    try testing.expect(ledger.short(&w, e, &cat, &.{ .food = 7.5 }, 1));

    const r = pay(&w, e, &cat, &.{ .food = 4, .energy = 9, .hours = 3 }, 1); // energy and hours are not the ledger's
    try testing.expectEqual(@as(usize, 2), r.slice().len);
    try testing.expectEqual(Tag.Berries, r.slice()[0].good);
    try testing.expectApproxEqAbs(@as(f32, 10), r.slice()[0].qty, 1e-5); // all of them first
    try testing.expectEqual(Tag.Fish, r.slice()[1].good);
    try testing.expectApproxEqAbs(@as(f32, 2), r.slice()[1].qty, 1e-5); // then two fish
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Berries)); // kept, at zero
    try testing.expectApproxEqAbs(@as(f32, 1), holdings.amount(&w, e, .Fish), 1e-5);
    try testing.expectEqual(@as(f32, 4), holdings.amount(&w, e, .Corn)); // never spoils: last
    try testing.expectApproxEqAbs(@as(f32, 3), holdings.total(&w, e, comp.Food), 1e-5);
}

test "an equal spoil is paid from the most per unit first; a stockpile at scale" {
    var cat = try foods();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = w.spawn(.{comp.Holdings{}});
    give(&w, &cat, e, .Wood, 3); // 3 materials
    give(&w, &cat, e, .Plank, 2); // 4 materials
    const r = pay(&w, e, &cat, &.{ .biomass = 6 }, 0.5); // 3 materials
    try testing.expectEqual(@as(usize, 1), r.slice().len);
    try testing.expectEqual(Tag.Plank, r.slice()[0].good);
    try testing.expectApproxEqAbs(@as(f32, 1.5), r.slice()[0].qty, 1e-5);
    try testing.expectEqual(@as(f32, 3), holdings.amount(&w, e, .Wood));
}

test "a cost's goods are short, paid and refunded, and a yield deposits them" {
    var cat = try foods();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const e = w.spawn(.{comp.Holdings{}});
    give(&w, &cat, e, .Wood, 4);
    const cost = roster.Cost{ .biomass = 1, .items = &.{.{ .name = "Plank", .n = 2 }} };
    try testing.expectEqual(Tag.Plank, ledger.shortGood(&w, e, &cat, &cost, 1).?);
    try testing.expect(!ledger.affords(&w, e, &cat, &cost, 1));
    const out = roster.Output{ .items = &.{.{ .name = "Plank", .draw = .{ .fixed = 3 } }} };
    const landed = draw(&w, e, &cat, &out, 1, prng.random(), 1, 1);
    try testing.expect(ledger.hasGood(&landed));
    try testing.expectEqual(Tag.Plank, landed.slice()[0].good);
    try testing.expect(ledger.affords(&w, e, &cat, &cost, 1));
    // Four planks' worth of materials are the two planks the line takes: not enough left over.
    try testing.expect(ledger.short(&w, e, &cat, &.{ .biomass = 7.5, .items = &.{.{ .name = "Plank", .n = 2 }} }, 1));
    const paid = pay(&w, e, &cat, &cost, 1);
    try testing.expectEqual(Tag.Plank, paid.slice()[0].good); // the item line first
    try testing.expectApproxEqAbs(@as(f32, 2), paid.slice()[0].qty, 1e-5);
    try testing.expectEqual(Tag.Plank, paid.slice()[1].good); // then the material, the most per unit
    try testing.expectApproxEqAbs(@as(f32, 0.5), paid.slice()[1].qty, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), holdings.amount(&w, e, .Plank), 1e-5);
    const back = refund(&w, e, &cat, &cost, 0.5);
    try testing.expectEqual(@as(usize, 1), back.slice().len); // the goods only
    try testing.expectApproxEqAbs(@as(f32, 1.5), holdings.amount(&w, e, .Plank), 1e-5);
}

test "draw samples each good at quality, yield and scale and reports what landed" {
    var cat = try foods();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const e = w.spawn(.{comp.Holdings{}});
    const out = roster.Output{ .items = &.{ .{ .name = "Berries", .draw = .{ .fixed = 4 } }, .{ .name = "Wood", .draw = .{ .uniform = 2 } } } };
    const r = draw(&w, e, &cat, &out, 1.5, prng.random(), 0.5, 1);
    try testing.expectEqual(@as(usize, 2), r.slice().len);
    try testing.expectEqual(Tag.Berries, r.slice()[0].good);
    try testing.expectEqual(@as(f32, 3), r.slice()[0].qty); // 4 × 1.5 yield × 0.5 quality
    try testing.expectEqual(@as(f32, 3), holdings.amount(&w, e, .Berries));
    try testing.expectEqual(Tag.Wood, r.slice()[1].good);
}
