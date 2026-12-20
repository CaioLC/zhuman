//! The reads of the ledger, where a record's amounts meet an agent's holdings.
//!
//! Everything an agent holds is a good, one entity per good per holder, the buildings among them
//! (`queries/holdings.zig`). A stockpile (`food`, `biomass` …, a field of `roster.Cost`) is no thing
//! of its own: it is the total of the goods that count toward it (`holdings.total`). So the labor,
//! build and generator paths read whether an agent can pay a `roster.Cost` — its stockpiles and
//! its item lines (`short`, `shortGood`, `affords`) — off its goods. An amount may be spent to
//! exactly zero — the strict gate is energy's, and energy is the body's, not the ledger's. A good's
//! amount is fractional. `receiptOf` is a cost's item lines as the receipt an event carries, and
//! `hasGood` says whether a receipt names a good. What moves the amounts is `systems/ledger.zig`.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../roster.zig");
const stacks = @import("./stacks.zig");

const World = @import("../ecs.zig").World;
const Entity = @import("../ecs.zig").Entity;
const Catalog = roster.Catalog;
const Resource = roster.Resource;
const Receipt = @FieldType(@import("../events.zig").WorkDone, "receipt");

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

/// Whether a receipt names a good: a deposit that may change what the agent can do.
pub fn hasGood(r: *const Receipt) bool {
    for (r.slice()) |d| if (d.item == .good and d.qty > 0) return true;
    return false;
}
