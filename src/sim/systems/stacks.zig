//! `stacks` — the goods an agent holds, as entities, and what changes them.
//!
//! A stack is one entity per good per holder: the good's tag and `comp.Owner { holder, amount }`,
//! plus what its definition's `.attr` sets (`roster.spawn_good`). The definition is the
//! blueprint: `put` spawns the stack from it the first time a holder gets the good, and a stack
//! that comes to zero stays, at zero, the holder's entity for that good (the engine does not reuse
//! an entity id; `systems/holdings.zig`). Amounts are fractional. A holder's stacks despawn with
//! it (`despawnWith`), so no stack outlives the entity it names. What a holder holds is read in
//! `queries/holdings.zig`.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../formats/roster.zig");
const ecs = @import("../ecs.zig");
const holdings = @import("../queries/holdings.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Catalog = roster.Catalog;
const Tag = ecs.Tag;

/// A stack of `n` of the good tagged `good` for `holder`, spawned from its definition; nothing
/// when `goods.zon` has none.
fn spawn(w: *World, cat: *const Catalog, holder: Entity, good: Tag, n: f32) void {
    switch (good) {
        inline else => |t| _ = roster.spawn_good(w, cat, ecs.TagType(t), holder, n),
    }
}

/// Move `delta` of the good tagged `good` to `holder` (negative to take, never below zero): the
/// stack grows or shrinks, to zero at least, or is spawned from the definition.
pub fn put(w: *World, cat: *const Catalog, holder: Entity, good: Tag, delta: f32) void {
    if (holdings.find(w, holder, good)) |e| {
        const s = w.get(e, comp.Owner).?;
        s.amount = @max(0, s.amount + delta);
    } else if (delta > 0) spawn(w, cat, holder, good, delta);
}

/// Set `holder`'s amount of the good tagged `good`.
pub fn set(w: *World, cat: *const Catalog, holder: Entity, good: Tag, n: f32) void {
    put(w, cat, holder, good, n - holdings.amount(w, holder, good));
}

/// Despawn every stack `holder` holds.
pub fn despawnHeld(w: *World, holder: Entity) void {
    var gone: [ecs.MAX_ENTITIES]Entity = undefined;
    var n: usize = 0;
    var q: ecs.Query(.{ Entity, comp.Owner }) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const s: *comp.Owner = entry;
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

test "a stack spawns from its good's definition, grows, and stays at zero once spent" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const agent = w.spawn(.{comp.Holdings{}});
    put(&w, &cat, agent, .Wood, 2.5);
    const e = holdings.find(&w, agent, .Wood).?;
    try testing.expectEqual(@as(f32, 1), w.get(e, comp.Biomass).?.v); // wood counts as materials
    try testing.expect(!w.has(e, comp.Food));
    put(&w, &cat, agent, .Wood, 1);
    try testing.expectEqual(@as(f32, 3.5), holdings.amount(&w, agent, .Wood));
    try testing.expectEqual(@as(f32, 3.5), holdings.tally(&w, agent).?.amount.get(.Wood));
    put(&w, &cat, agent, .Wood, -10); // never below zero
    try testing.expectEqual(e, holdings.find(&w, agent, .Wood).?); // the same entity, at zero
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, agent, .Wood));
    try testing.expect(!holdings.tally(&w, agent).?.has(.Wood));
}

test "a holder's stacks are its own, and go with it" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const a = w.spawn(.{comp.Holdings{}});
    const b = w.spawn(.{comp.Holdings{}});
    set(&w, &cat, a, .Eggs, 2);
    set(&w, &cat, b, .Eggs, 5);
    try testing.expectEqual(@as(f32, 2), holdings.amount(&w, a, .Eggs));
    try testing.expect(w.has(holdings.find(&w, a, .Eggs).?, comp.Decay)); // eggs decay
    despawnWith(&w, b);
    try testing.expect(holdings.find(&w, b, .Eggs) == null);
    try testing.expectEqual(@as(f32, 2), holdings.amount(&w, a, .Eggs));
}
