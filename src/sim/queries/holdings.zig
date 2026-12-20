//! The reads of what an agent holds: one entity per good per holder, the buildings among them,
//! each its good's tag and an `Owner` (`systems/holdings.zig` lands what it gains, and a payment
//! spends it in place). `tally` folds a holder's goods into a `Tally`, an amount per tag, which a
//! gate reads; `find` and `amount` read one good's entity; `total` reads a stockpile, the sum over
//! a holder's goods of each one's amount times what one unit counts for (`comp.Food` …).

const std = @import("std");
const comp = @import("../components.zig");
const tags = @import("../tags.zig");
const roster = @import("../formats/roster.zig");
const ecs = @import("../ecs.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Tag = ecs.Tag;

/// A holder's goods, buildings among them, an amount per tag; zero is not held.
pub const Tally = struct {
    amount: std.EnumArray(Tag, f32) = .initFill(0),

    /// Whether the good tagged `t` is held: an amount above zero.
    pub fn has(self: *const Tally, t: Tag) bool {
        return self.amount.get(t) > 0;
    }

    /// Whether `g` passes a gate: one unit held, or, for a building no recipe raises, always.
    pub fn holds(self: *const Tally, cat: *const roster.Catalog, g: *const roster.GoodDef) bool {
        if (g.tag(tags.Building) and roster.raised_by(cat, g.name) == null) return true;
        return self.has(roster.tag_of(g));
    }
};

/// Everything agent `e` holds, or null when it is no agent: an agent carries `comp.Holdings`.
pub fn tally(w: *const World, e: Entity) ?Tally {
    if (!w.has(e, comp.Holdings)) return null;
    var t = Tally{};
    inline for (comptime std.enums.values(Tag)) |good| {
        if (findTagged(w, e, good)) |ge| t.amount.set(good, w.get(ge, comp.Owner).?.amount);
    }
    return t;
}

/// `holder`'s entity for the good tagged `good`, or null: one per good per holder, kept at zero
/// once spent.
pub fn find(w: *const World, holder: Entity, good: Tag) ?Entity {
    return switch (good) {
        inline else => |t| findTagged(w, holder, t),
    };
}

/// `find` for one tag, a function of its own per tag so each query is worked out on its own.
fn findTagged(w: *const World, holder: Entity, comptime good: Tag) ?Entity {
    var q: ecs.ConstQuery(.{ Entity, comp.Owner, ecs.With(ecs.TagType(good)) }) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const owner: *const comp.Owner = entry;
        if (owner.holder == holder) return e;
    }
    return null;
}

/// How much of the good tagged `good` `holder` holds.
pub fn amount(w: *const World, holder: Entity, good: Tag) f32 {
    const e = find(w, holder, good) orelse return 0;
    return w.get(e, comp.Owner).?.amount;
}

/// How much of a stockpile `holder` holds: over every good it holds that carries `C` (`comp.Food`
/// for food), the amount times what one unit counts for.
pub fn total(w: *const World, holder: Entity, comptime C: type) f32 {
    var sum: f32 = 0;
    var q: ecs.ConstQuery(.{ comp.Owner, C }) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |entry| {
        const owner: *const comp.Owner, const per: *const C = entry;
        if (owner.holder == holder) sum += owner.amount * per.v;
    }
    return sum;
}
