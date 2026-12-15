//! Holdings: the one point in a tick where goods are made. It runs first in every state's
//! `handle` set, right after `reload`, so it runs every tick, paused or not, before any system
//! reads what an agent holds.
//!
//! It lands the `Deposit`s written since it last ran: each adds to the holder's entity for its
//! good, or spawns that entity (`roster.spawn_good`), so a holder has one entity per good. Then it
//! rebuilds each agent's `Holdings` from the owned entities that hold something. Between two runs,
//! a system that pays writes `Owner.amount` in place, so a holding only shrinks within a tick; a
//! good spent to nothing stays listed at zero, which a reader takes as not held, until the next
//! run leaves it out. What is gained lands at the next run.
//!
//! A good spent to nothing is not despawned: it stays its holder's entity for that good, at zero,
//! and the next deposit of the good lands on it, because the engine does not reuse an entity id
//! and a good despawned and spawned again would spend one each time. A holder spends one id per
//! good it has ever held.
//!
//! A good enters a holder's list here and leaves it here, so this is where its first unit arrives
//! and its last unit goes. A holder that carries no `Holdings` (an agent carries one from its
//! spawn) is in no list, though its goods still land.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const tags = @import("../tags.zig");
const roster = @import("../roster.zig");

const World = ecs.World;
const Entity = ecs.Entity;

comptime {
    // One entity per good per holder, and every good is a tag: the list holds them all.
    std.debug.assert(@typeInfo(tags).@"struct".decl_names.len <= comp.Holdings.capacity);
}

pub fn holdings(
    w: *World,
    cat: *const roster.Catalog,
    deposits: ecs.EventReader(events.Deposit, .holdings),
) void {
    while (deposits.next()) |d| land(w, cat, d);
    rebuild(w);
}

/// Add a deposit to the holder's entity for its good, or spawn that entity. A tag `goods.zon`
/// defines no good for lands nowhere.
fn land(w: *World, cat: *const roster.Catalog, d: events.Deposit) void {
    if (d.amount <= 0) return;
    switch (d.good) {
        inline else => |t| {
            const T = @field(tags, @tagName(t));
            if (heldOf(w, d.holder, T)) |owner| {
                owner.amount += d.amount;
            } else {
                _ = roster.spawn_good(w, cat, T, d.holder, d.amount);
            }
        },
    }
}

/// The holder's entity for the good tagged `T`, looked for among the owned entities rather than in
/// `Holdings`, which lists neither a good landed earlier in this run nor one at zero.
fn heldOf(w: *World, holder: Entity, comptime T: type) ?*comp.Owner {
    var q: ecs.Query(.{ comp.Owner, ecs.With(T) }) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |owner| if (owner.holder == holder) return owner;
    return null;
}

/// Every `Holdings`, from the owned entities that hold something.
fn rebuild(w: *World) void {
    {
        var q: ecs.Query(.{comp.Holdings}) = .{ .world = w };
        var it = q.iter();
        while (it.next()) |h| h.len = 0;
    }
    var q: ecs.Query(.{ Entity, comp.Owner }) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const owner: *comp.Owner = entry;
        if (owner.amount <= 0) continue;
        const h = w.get(owner.holder, comp.Holdings) orelse continue;
        if (h.len == comp.Holdings.capacity) continue;
        h.items[h.len] = e;
        h.len += 1;
    }
}

// ============================ Tests ==========================================

const testing = std.testing;
const res_mod = @import("../res.zig");

const Rig = struct {
    w: World,
    res: res_mod.Resources,
    agent: Entity = 0,

    fn init(self: *Rig) !void {
        self.w = try World.init(testing.allocator);
        errdefer self.w.deinit();
        self.res = .{ .catalog = roster.Catalog.init(testing.allocator) };
        errdefer self.res.catalog.deinit();
        try self.res.catalog.load_goods(
            \\.{
            \\    .{ .name = "Berries", .attr = .{ .good = true, .consumable = true, .food = 0.2 }, .effects = null, .copy = null },
            \\    .{ .name = "Wood", .attr = .{ .good = true, .biomass = 1.0 }, .effects = null, .copy = null },
            \\}
        , null);
        self.res.events.update();
        self.agent = self.w.spawn(.{comp.Holdings{}});
    }

    fn deinit(self: *Rig) void {
        self.w.deinit();
        self.res.catalog.deinit();
    }

    fn deposit(self: *Rig, holder: Entity, good: events.Tag, amount: f32) void {
        _ = self.res.events.writer(events.Deposit).push(.{ .holder = holder, .good = good, .amount = amount });
    }

    /// One tick's run: the events written since the last one are read once.
    fn run(self: *Rig) void {
        ecs.run(&self.w, &self.res, holdings);
        self.res.events.update();
    }

    fn held(self: *Rig, holder: Entity) []const Entity {
        return self.w.get(holder, comp.Holdings).?.slice();
    }

    /// The amount `holder` lists of the good tagged `T`, 0 when it lists none.
    fn amountOf(self: *Rig, holder: Entity, comptime T: type) f32 {
        for (self.held(holder)) |e| if (self.w.has(e, T)) return self.w.get(e, comp.Owner).?.amount;
        return 0;
    }
};

test "a deposit of a good the holder lacks spawns it, listed in the same run, with what its definition sets" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.deposit(rig.agent, .Berries, 3);
    try testing.expectEqual(@as(usize, 0), rig.held(rig.agent).len); // nothing lands before the run
    rig.run();
    try testing.expectEqual(@as(usize, 1), rig.held(rig.agent).len);
    const berries = rig.held(rig.agent)[0];
    try testing.expect(rig.w.has(berries, tags.Berries) and rig.w.has(berries, tags.Good));
    try testing.expectEqual(comp.Owner{ .holder = rig.agent, .amount = 3 }, rig.w.get(berries, comp.Owner).?.*);
    try testing.expectEqual(@as(f32, 0.2), rig.w.get(berries, comp.Food).?.v);
}

test "deposits of one good land on one entity: two in a run, and one more later" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.deposit(rig.agent, .Berries, 3);
    rig.deposit(rig.agent, .Berries, 2);
    rig.deposit(rig.agent, .Wood, 1);
    rig.run();
    try testing.expectEqual(@as(usize, 2), rig.held(rig.agent).len);
    try testing.expectEqual(@as(f32, 5), rig.amountOf(rig.agent, tags.Berries));
    const berries = for (rig.held(rig.agent)) |e| {
        if (rig.w.has(e, tags.Berries)) break e;
    } else unreachable;
    rig.deposit(rig.agent, .Berries, 1);
    rig.run();
    try testing.expectEqual(@as(f32, 6), rig.w.get(berries, comp.Owner).?.amount); // the same entity
    try testing.expectEqual(@as(usize, 2), rig.held(rig.agent).len);
}

test "a good spent to nothing stays listed until the run, which leaves it out; the next deposit lands on it" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.deposit(rig.agent, .Berries, 3);
    rig.deposit(rig.agent, .Wood, 2);
    rig.run();
    const berries = for (rig.held(rig.agent)) |e| {
        if (rig.w.has(e, tags.Berries)) break e;
    } else unreachable;
    const wood = for (rig.held(rig.agent)) |e| {
        if (rig.w.has(e, tags.Wood)) break e;
    } else unreachable;

    // A system pays in place: the list does not change within the tick.
    rig.w.get(berries, comp.Owner).?.amount -= 3;
    rig.w.get(wood, comp.Owner).?.amount -= 2;
    try testing.expectEqual(@as(usize, 2), rig.held(rig.agent).len);
    rig.deposit(rig.agent, .Wood, 1); // refilled before the run
    rig.run();
    try testing.expectEqual(@as(usize, 1), rig.held(rig.agent).len);
    try testing.expectEqual(@as(f32, 0), rig.w.get(berries, comp.Owner).?.amount); // kept, at zero
    try testing.expectEqual(@as(f32, 1), rig.amountOf(rig.agent, tags.Wood));

    rig.deposit(rig.agent, .Berries, 2);
    rig.run();
    try testing.expectEqual(@as(usize, 2), rig.held(rig.agent).len);
    try testing.expectEqual(@as(f32, 2), rig.w.get(berries, comp.Owner).?.amount); // the same entity
    try testing.expectEqual(@as(f32, 1), rig.w.get(wood, comp.Owner).?.amount);
}

test "each holder lists its own goods; a tag with no good and a holder with no Holdings list nothing" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const other = rig.w.spawn(.{comp.Holdings{}});
    const bare = rig.w.spawn(.{comp.Vigor{}});
    rig.deposit(rig.agent, .Berries, 1);
    rig.deposit(other, .Wood, 4);
    rig.deposit(rig.agent, .Player, 1); // a tag goods.zon defines no good for
    rig.deposit(bare, .Wood, 2);
    rig.deposit(rig.agent, .Wood, 0); // nothing
    rig.run();
    try testing.expectEqual(@as(usize, 1), rig.held(rig.agent).len);
    try testing.expectEqual(@as(f32, 1), rig.amountOf(rig.agent, tags.Berries));
    try testing.expectEqual(@as(usize, 1), rig.held(other).len);
    try testing.expectEqual(@as(f32, 4), rig.amountOf(other, tags.Wood));
    try testing.expect(!rig.w.has(bare, comp.Holdings));
}
