//! The reads of the stacks (`systems/stacks.zig`): the goods an agent holds, one entity per good
//! per holder. A holder's goods are a query over the stacks: `of` folds it into `Held`, an amount
//! per good, which a gate and an effect read, and `find` and `amount` read one good's stack.
//! `ComponentOf` names the component that carries how much of a resource one unit of a good
//! counts for.

const comp = @import("../components.zig");
const roster = @import("../roster.zig");
const ecs = @import("../ecs.zig");

const World = ecs.World;
const Entity = ecs.Entity;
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
    var q: ecs.ConstQuery(.{comp.Owner}) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |s| {
        if (s.holder == holder) h.amount[s.good] += s.amount;
    }
    return h;
}

/// The stack of good `gi` `holder` holds, or null.
pub fn find(w: *const World, holder: Entity, gi: u16) ?Entity {
    var q: ecs.ConstQuery(.{ Entity, comp.Owner }) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const s: *const comp.Owner = entry;
        if (s.holder == holder and s.good == gi) return e;
    }
    return null;
}

/// How much of good `gi` `holder` holds.
pub fn amount(w: *const World, holder: Entity, gi: u16) f32 {
    const e = find(w, holder, gi) orelse return 0;
    return w.get(e, comp.Owner).?.amount;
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
