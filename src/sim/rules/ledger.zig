//! `ledger` — where a record's amounts meet an agent's holdings.
//!
//! A resource is held on that resource's inventory component; a good, as a stack
//! (`rules/stacks.zig`); a building, as a count on `comp.Buildings`. This module is the one
//! switch over `Resource` to those components, so the labor, build, generator and barter paths
//! can check, pay and deposit a `roster.Consumes` or a `roster.Output` — its resources and its
//! item lines — without naming a stock. An amount may be spent to exactly zero — the strict gate
//! is energy's, and energy is the body's, not the ledger's. A good's amount is fractional.

const std = @import("std");
const comp = @import("../components.zig");
const dist = @import("../kernel/dist.zig");
const roster = @import("../kernel/roster.zig");
const stacks = @import("./stacks.zig");

const World = @import("../ecs.zig").World;
const Entity = @import("../ecs.zig").Entity;
const Catalog = roster.Catalog;
const Resource = roster.Resource;

/// The inventory component that holds a resource's balance, or null when the resource has
/// no component: an agent then holds none of it. Coin's is a stand-in (`docs/roadmap.md`).
pub fn Stock(comptime r: Resource) ?type {
    return switch (r) {
        .food => comp.InventoryFood,
        .biomass => comp.InventoryBiomass,
        .fiber => comp.InventoryFiber,
        .fuel => comp.InventoryFuel,
        .metal => comp.InventoryMetal,
        .minerals => comp.InventoryMinerals,
        .coin => comp.InventoryCoin,
    };
}

/// An agent's balance of `r`; zero when it holds no stock of it.
pub fn balance(w: *const World, e: Entity, r: Resource) f32 {
    switch (r) {
        inline else => |rr| {
            if (comptime Stock(rr)) |T| {
                const s = w.get(e, T) orelse return 0;
                return s.v;
            }
            return 0;
        },
    }
}

/// Move `amount` of `r` into the agent's balance (negative to take). Returns false, and
/// moves nothing, when the agent holds no stock of `r`.
pub fn move(w: *World, e: Entity, r: Resource, amount: f32) bool {
    switch (r) {
        inline else => |rr| {
            if (comptime Stock(rr)) |T| {
                const s = w.get(e, T) orelse return false;
                s.v += amount;
                return true;
            }
            return false;
        },
    }
}

/// An item a trade or a receipt can name: a resource, a good or a building by catalog index.
pub const Item = union(enum) {
    resource: Resource,
    good: u16,
    building: u16,
};

/// Resolve an item id against the catalog.
pub fn item(cat: *const Catalog, id: []const u8) ?Item {
    if (Catalog.resource(id)) |r| return .{ .resource = r };
    if (cat.goodIndex(id)) |gi| return .{ .good = gi };
    if (cat.buildingIndex(id)) |bi| return .{ .building = bi };
    return null;
}

/// How much of an item the agent holds: a resource's balance, a good's or a building's count.
pub fn heldItem(w: *const World, e: Entity, it: Item) f32 {
    switch (it) {
        .resource => |r| return balance(w, e, r),
        .good => |gi| return stacks.amount(w, e, gi),
        .building => |bi| {
            const b = w.get(e, comp.Buildings) orelse return 0;
            return @floatFromInt(b.count[bi]);
        },
    }
}

/// Move `n` of good `gi` (negative to take), never below zero.
fn moveGood(w: *World, cat: *const Catalog, e: Entity, gi: u16, n: f32) void {
    stacks.put(w, cat, e, gi, n);
}

/// The first resource, in `Resource` order, whose amount in `req` at `scale` the agent cannot
/// pay, or null when every one is affordable. An amount may be spent to exactly zero.
pub fn short(w: *const World, e: Entity, req: *const roster.Consumes, scale: f32) ?Resource {
    for (std.enums.values(Resource)) |r| {
        const n = req.get(r);
        if (n > 0 and balance(w, e, r) < n * scale) return r;
    }
    return null;
}

/// The first good among `req`'s item lines at `scale` the agent holds too few of, by catalog
/// index, or null when every one is held. An unknown id is never held.
pub fn shortGood(w: *const World, e: Entity, cat: *const Catalog, req: *const roster.Consumes, scale: f32) ?u16 {
    for (req.items) |it| {
        const gi = cat.goodIndex(it.id) orelse continue;
        if (stacks.amount(w, e, gi) < it.n * scale) return gi;
    }
    return null;
}

/// Whether the agent can pay all of `req` at `scale`: every resource and every good.
pub fn affords(w: *const World, e: Entity, cat: *const Catalog, req: *const roster.Consumes, scale: f32) bool {
    return short(w, e, req, scale) == null and shortGood(w, e, cat, req, scale) == null;
}

/// Pay every resource amount and every good of `req` at `scale`. The caller has checked
/// `affords`.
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
    switch (item(cat, id) orelse return false) {
        .resource => |r| return move(w, e, r, amount),
        .good => |gi| {
            moveGood(w, cat, e, gi, amount);
            return true;
        },
        .building => return false,
    }
}

/// The most lines a receipt holds: one per resource and up to `receipt_goods` goods.
pub const receipt_goods = 5;

/// What a payment, a draw or a refund moved: one line per item, the resources in `Resource`
/// order and then the goods in their item lines' order. Plain fixed-size data naming items by
/// `Item`, so a fact event can carry it (`sim/events.zig`).
pub const Receipt = struct {
    /// Zeroed past `len`, so two receipts with the same lines compare equal (`std.meta.eql`).
    lines: [@typeInfo(Resource).@"enum".field_names.len + receipt_goods]Deposit = @splat(.{ .item = .{ .resource = .food }, .qty = 0 }),
    len: u8 = 0,

    /// One moved amount of one item.
    pub const Deposit = struct {
        item: Item,
        qty: f32,
    };

    /// Append a line; a line past the capacity is dropped (no record has one).
    pub fn add(self: *Receipt, it: Item, qty: f32) void {
        if (self.len == self.lines.len) return;
        self.lines[self.len] = .{ .item = it, .qty = qty };
        self.len += 1;
    }

    pub fn slice(self: *const Receipt) []const Deposit {
        return self.lines[0..self.len];
    }

    /// The sum of every line's quantity.
    pub fn total(self: *const Receipt) f32 {
        var t: f32 = 0;
        for (self.slice()) |d| t += d.qty;
        return t;
    }
};

/// `req`'s resource amounts and goods at `scale` as a receipt: the resources in `Resource`
/// order, then the goods.
pub fn receiptOf(cat: *const Catalog, req: *const roster.Consumes, scale: f32) Receipt {
    var r = Receipt{};
    for (std.enums.values(Resource)) |res| {
        const n = req.get(res);
        if (n > 0) r.add(.{ .resource = res }, n * scale);
    }
    for (req.items) |it| {
        const gi = cat.goodIndex(it.id) orelse continue;
        r.add(.{ .good = gi }, it.n * scale);
    }
    return r;
}

/// Give back `req`'s resource amounts and goods at `scale` — a cancelled build's salvage — and
/// return what came back.
pub fn refund(w: *World, e: Entity, cat: *const Catalog, req: *const roster.Consumes, scale: f32) Receipt {
    const r = receiptOf(cat, req, scale);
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
/// What a verb's effects make of each good it yields: a draw's scale becomes
/// `scale * by + plus`, never below zero, its shape kept. The identity is the authored draw.
pub const ItemScale = struct {
    by: f32 = 1,
    plus: f32 = 0,

    /// This with one more modifier folded in after the ones it holds.
    pub fn fold(self: ItemScale, value: f32, op: roster.Op) ItemScale {
        return switch (op) {
            .scale => .{ .by = self.by * value, .plus = self.plus * value },
            .add => .{ .by = self.by, .plus = self.plus + value },
        };
    }

    /// `d` with its scale moved.
    pub fn of(self: ItemScale, d: roster.Draw) roster.Draw {
        var out = d;
        const s = out.scalePtr();
        s.* = @max(0, s.* * self.by + self.plus);
        return out;
    }
};

pub fn draw(w: *World, e: Entity, cat: *const Catalog, out: *const roster.Output, items: ItemScale, rng: std.Random, quality: f32, scale: f32) Receipt {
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

/// Whether a receipt names a good: a deposit that may change what the agent can do.
pub fn hasGood(r: *const Receipt) bool {
    for (r.slice()) |d| if (d.item == .good and d.qty > 0) return true;
    return false;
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
    try testing.expectEqual(@as(f32, 3), balance(&w, e, .food));
    try testing.expectEqual(@as(f32, 2), balance(&w, e, .biomass));
    try testing.expectEqual(@as(f32, 0), balance(&w, e, .fiber)); // no component
    try testing.expect(move(&w, e, .food, 1.5));
    try testing.expectEqual(@as(f32, 4.5), balance(&w, e, .food));
    try testing.expect(!move(&w, e, .fiber, 1)); // nowhere to put it
    const bare = w.spawn(.{comp.Vigor{}});
    try testing.expectEqual(@as(f32, 0), balance(&w, bare, .food));
    try testing.expect(!move(&w, bare, .food, 1));
}

test "short names the first unpayable resource; an amount may be spent to exactly zero" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    const e = w.spawn(.{ comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0 }, comp.InventoryBiomass{ .v = 5 } });
    const both = roster.Consumes{ .biomass = 5, .food = 1 };
    try testing.expectEqual(Resource.food, short(&w, e, &both, 1).?); // materials are exactly affordable
    const materials = roster.Consumes{ .energy = 9, .biomass = 5 };
    try testing.expect(short(&w, e, &materials, 1) == null); // energy is not the ledger's
    pay(&w, e, &Catalog.empty, &materials, 1);
    try testing.expectEqual(@as(f32, 0), balance(&w, e, .biomass));
    try testing.expectEqual(Resource.biomass, short(&w, e, &.{ .biomass = 1 }, 0.1).?); // scaled
    const r = receiptOf(&Catalog.empty, &both, 0.5);
    try testing.expectEqual(@as(usize, 2), r.slice().len);
    try testing.expectEqual(Item{ .resource = .food }, r.slice()[0].item); // `Resource` order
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
    try testing.expectApproxEqAbs(@as(f32, 2.4), heldItem(&w, e, .{ .good = gi }), 1e-6);
    try testing.expect(give(&w, e, &cat, "sandals", -5));
    try testing.expectEqual(@as(f32, 0), heldItem(&w, e, .{ .good = gi }));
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
    try testing.expectEqual(@as(f32, 2), balance(&w, e, .food));
    try testing.expect(balance(&w, e, .biomass) > 0);
    try testing.expectEqual(Item{ .resource = .biomass }, r.slice()[1].item);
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
    try testing.expectEqual(plank, shortGood(&w, e, &cat, &cost, 1).?);
    try testing.expect(!affords(&w, e, &cat, &cost, 1));
    const out = roster.Output{ .items = &.{.{ .id = "plank", .draw = .{ .fixed = 3 } }} };
    const landed = draw(&w, e, &cat, &out, .{}, prng.random(), 1, 1);
    try testing.expect(hasGood(&landed));
    try testing.expectEqual(Item{ .good = plank }, landed.slice()[0].item);
    try testing.expect(affords(&w, e, &cat, &cost, 1));
    pay(&w, e, &cat, &cost, 1);
    try testing.expectEqual(@as(f32, 1), heldItem(&w, e, .{ .good = plank }));
    const back = refund(&w, e, &cat, &cost, 0.5);
    try testing.expectEqual(@as(f32, 1), back.slice()[1].qty); // 2 × 0.5, after the resource line
    try testing.expectEqual(@as(f32, 2), heldItem(&w, e, .{ .good = plank }));
}
