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

fn fixture() !Catalog {
    return roster.load(testing.allocator, roster.shipped, null);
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

test "short names the first unpayable resource; an amount may be spent to exactly zero" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    const e = w.spawn(.{ comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0 }, comp.InventoryBiomass{ .v = 5 } });
    const both = roster.Consumes{ .biomass = 5, .food = 1 };
    try testing.expectEqual(Resource.food, ledger.short(&w, e, &both, 1).?); // materials are exactly affordable
    const materials = roster.Consumes{ .energy = 9, .biomass = 5 };
    try testing.expect(ledger.short(&w, e, &materials, 1) == null); // energy is not the ledger's
    pay(&w, e, &Catalog.empty, &materials, 1);
    try testing.expectEqual(@as(f32, 0), ledger.balance(&w, e, .biomass));
    try testing.expectEqual(Resource.biomass, ledger.short(&w, e, &.{ .biomass = 1 }, 0.1).?); // scaled
    const r = ledger.receiptOf(&Catalog.empty, &both, 0.5);
    try testing.expectEqual(@as(usize, 2), r.slice().len);
    try testing.expectEqual(ledger.Item{ .resource = .food }, r.slice()[0].item); // `Resource` order
    try testing.expectEqual(@as(f32, 2.5), r.slice()[1].qty);
}

test "a good item moves a fractional amount on its stack, never below zero" {
    var cat = try fixture();
    defer cat.deinit();
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    const e = w.spawn(.{comp.Granted{}});
    const gi = cat.goodIndex("sandals").?;
    try testing.expect(give(&w, e, &cat, "sandals", 2.4));
    try testing.expectApproxEqAbs(@as(f32, 2.4), ledger.heldItem(&w, e, .{ .good = gi }), 1e-6);
    try testing.expect(give(&w, e, &cat, "sandals", -5));
    try testing.expectEqual(@as(f32, 0), ledger.heldItem(&w, e, .{ .good = gi }));
    try testing.expect(!give(&w, e, &cat, "nothing", 1)); // unknown item
}

test "draw samples each yield at quality and scale and reports what landed" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const e = w.spawn(.{ comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0 }, comp.InventoryBiomass{ .v = 0 } });
    const out = roster.Output{ .food = .{ .fixed = 4 }, .biomass = .{ .uniform = 2 } };
    const r = draw(&w, e, &Catalog.empty, &out, .{}, prng.random(), 0.5, 1);
    try testing.expectEqual(@as(usize, 2), r.slice().len);
    try testing.expectEqual(@as(f32, 2), r.slice()[0].qty); // 4 × 0.5 quality
    try testing.expectEqual(@as(f32, 2), ledger.balance(&w, e, .food));
    try testing.expect(ledger.balance(&w, e, .biomass) > 0);
    try testing.expectEqual(ledger.Item{ .resource = .biomass }, r.slice()[1].item);
}

test "a cost's goods are short, paid and refunded, and a yield deposits them" {
    var cat = try fixture();
    defer cat.deinit();
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const e = w.spawn(.{ comp.Granted{}, comp.Buildings{}, comp.InventoryBiomass{ .v = 4 } });
    const plank = cat.goodIndex("plank").?;
    const cost = roster.Consumes{ .biomass = 1, .items = &.{.{ .id = "plank", .n = 2 }} };
    try testing.expectEqual(plank, ledger.shortGood(&w, e, &cat, &cost, 1).?);
    try testing.expect(!ledger.affords(&w, e, &cat, &cost, 1));
    const out = roster.Output{ .items = &.{.{ .id = "plank", .draw = .{ .fixed = 3 } }} };
    const landed = draw(&w, e, &cat, &out, .{}, prng.random(), 1, 1);
    try testing.expect(ledger.hasGood(&landed));
    try testing.expectEqual(ledger.Item{ .good = plank }, landed.slice()[0].item);
    try testing.expect(ledger.affords(&w, e, &cat, &cost, 1));
    pay(&w, e, &cat, &cost, 1);
    try testing.expectEqual(@as(f32, 1), ledger.heldItem(&w, e, .{ .good = plank }));
    const back = refund(&w, e, &cat, &cost, 0.5);
    try testing.expectEqual(@as(f32, 1), back.slice()[1].qty); // 2 × 0.5, after the resource line
    try testing.expectEqual(@as(f32, 2), ledger.heldItem(&w, e, .{ .good = plank }));
}
