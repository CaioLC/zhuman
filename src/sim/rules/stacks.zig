//! `stacks` — the goods an agent holds, as entities.
//!
//! A stack is one entity per good per holder: `comp.Stack { good, holder, amount }`, plus one
//! component per resource the good's record counts toward (`comp.Food`, `comp.Fuel` …, each
//! the record's `per_unit`), `comp.Decay` when the good decays and `comp.Wear` when it wears.
//! The record is the blueprint: `put` spawns the stack from it the first time a holder gets the
//! good, and a stack that comes to zero despawns. Amounts are fractional. A holder's goods are a query over the stacks;
//! `Held` is that query folded into an amount per good, which a gate and an effect read. A
//! holder's stacks despawn with it (`despawnWith`), so no stack outlives the entity it names.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../data/roster.zig");
const ecs = @import("../ecs.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Catalog = roster.Catalog;
const Resource = roster.Resource;

/// A holder's goods, an amount per catalog index; zero is not held.
pub const Held = struct {
    amount: [roster.max_goods]f32 = @splat(0),

    /// Whether good `gi` is held: an amount above zero.
    pub fn has(self: *const Held, gi: usize) bool {
        return self.amount[gi] > 0;
    }
};

/// Everything `holder` holds.
pub fn of(w: *const World, holder: Entity) Held {
    var h = Held{};
    var q: ecs.ConstQuery(.{comp.Stack}) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |s| {
        if (s.holder == holder) h.amount[s.good] += s.amount;
    }
    return h;
}

/// The stack of good `gi` `holder` holds, or null.
pub fn find(w: *const World, holder: Entity, gi: u16) ?Entity {
    var q: ecs.ConstQuery(.{ Entity, comp.Stack }) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const s: *const comp.Stack = entry;
        if (s.holder == holder and s.good == gi) return e;
    }
    return null;
}

/// How much of good `gi` `holder` holds.
pub fn amount(w: *const World, holder: Entity, gi: u16) f32 {
    const e = find(w, holder, gi) orelse return 0;
    return w.get(e, comp.Stack).?.amount;
}

/// The component that carries how much of `r` one unit counts for.
pub fn ComponentOf(comptime r: Resource) type {
    return switch (r) {
        .food => comp.Food,
        .biomass => comp.Biomass,
        .fiber => comp.Fiber,
        .fuel => comp.Fuel,
        .metal => comp.Metal,
        .minerals => comp.Minerals,
        .coin => comp.Coin,
    };
}

/// A stack of `n` of good `gi` for `holder`, spawned from the good's record.
fn spawn(w: *World, cat: *const Catalog, holder: Entity, gi: u16, n: f32) void {
    const g = &cat.goods[gi];
    const e = w.spawn(.{comp.Stack{ .good = gi, .holder = holder, .amount = n }});
    inline for (comptime std.enums.values(Resource)) |r| {
        const per = g.get(r);
        if (per > 0) w.add(e, ComponentOf(r){ .per_unit = per });
    }
    if (g.decay) |rate| w.add(e, comp.Decay{ .rate = rate });
    if (g.wear) |per_use| w.add(e, comp.Wear{ .per_use = per_use });
}

/// Move `delta` of good `gi` to `holder` (negative to take, never below zero): the stack grows,
/// is spawned from the record, or despawns at zero.
pub fn put(w: *World, cat: *const Catalog, holder: Entity, gi: u16, delta: f32) void {
    if (find(w, holder, gi)) |e| {
        const s = w.get(e, comp.Stack).?;
        s.amount = @max(0, s.amount + delta);
        if (s.amount <= 0) w.despawn(e);
    } else if (delta > 0) spawn(w, cat, holder, gi, delta);
}

/// Set `holder`'s amount of good `gi`.
pub fn set(w: *World, cat: *const Catalog, holder: Entity, gi: u16, n: f32) void {
    put(w, cat, holder, gi, n - amount(w, holder, gi));
}

/// Despawn every stack `holder` holds.
pub fn despawnHeld(w: *World, holder: Entity) void {
    var gone: [ecs.MAX_ENTITIES]Entity = undefined;
    var n: usize = 0;
    var q: ecs.Query(.{ Entity, comp.Stack }) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const s: *comp.Stack = entry;
        if (s.holder == holder) {
            gone[n] = e;
            n += 1;
        }
    }
    for (gone[0..n]) |e| w.despawn(e);
}

/// Despawn `holder` and every stack it holds.
pub fn despawnWith(w: *World, holder: Entity) void {
    despawnHeld(w, holder);
    w.despawn(holder);
}

// ============================ Tests =====================================================

const testing = std.testing;

test "a stack spawns from its good's record, grows, and despawns at zero" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const agent = w.spawn(.{comp.Granted{}});
    const wood = cat.goodIndex("wood").?;
    put(&w, &cat, agent, wood, 2.5);
    const e = find(&w, agent, wood).?;
    try testing.expectEqual(@as(f32, 1), w.get(e, comp.Biomass).?.per_unit); // wood counts as materials
    try testing.expect(!w.has(e, comp.Food));
    put(&w, &cat, agent, wood, 1);
    try testing.expectEqual(@as(f32, 3.5), amount(&w, agent, wood));
    try testing.expectEqual(@as(f32, 3.5), of(&w, agent).amount[wood]);
    put(&w, &cat, agent, wood, -10); // never below zero
    try testing.expect(find(&w, agent, wood) == null);
    try testing.expectEqual(@as(f32, 0), amount(&w, agent, wood));
}

test "a holder's stacks are its own, and go with it" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const a = w.spawn(.{comp.Granted{}});
    const b = w.spawn(.{comp.Granted{}});
    const egg = cat.goodIndex("egg").?;
    set(&w, &cat, a, egg, 2);
    set(&w, &cat, b, egg, 5);
    try testing.expectEqual(@as(f32, 2), amount(&w, a, egg));
    try testing.expect(w.has(find(&w, a, egg).?, comp.Decay)); // eggs decay
    despawnWith(&w, b);
    try testing.expect(find(&w, b, egg) == null);
    try testing.expectEqual(@as(f32, 2), amount(&w, a, egg));
}
