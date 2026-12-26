//! The reads of what an agent holds, and whether it can pay a cost
const std = @import("std");
const comp = @import("../components.zig");
const tags = @import("../tags.zig");
const roster = @import("../formats/roster.zig");
const text = @import("../kernel/text.zig");
const ecs = @import("../ecs.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Tag = ecs.Tag;
const Catalog = roster.Catalog;
const Receipt = @FieldType(@import("../events.zig").ActionDone, "receipt");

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

/// Whether the agent cannot pay one of `cost`'s stockpiles at `scale`: each the total of the goods
/// that count toward it (`food` is what `comp.Food` its goods carry), less what the item lines
/// take of it, since those are paid first. The energy is the body's, the hours the clock's and the
/// items `shortGood`'s. An amount may be spent to exactly zero.
pub fn short(w: *const World, e: Entity, cat: *const Catalog, cost: *const roster.Cost, scale: f32) bool {
    inline for (@typeInfo(roster.Cost).@"struct".field_names) |field| {
        if (comptime (@FieldType(roster.Cost, field) != f32 or std.mem.eql(u8, field, "energy") or std.mem.eql(u8, field, "hours"))) continue;
        const C = @field(comp, text.pascal(field));
        const n = @field(cost, field);
        if (n > 0) {
            var left = total(w, e, C);
            for (cost.items) |it| {
                const g = roster.find_good_named(cat, it.name) orelse continue;
                if (g.component(C)) |per| left -= it.n * scale * per.v;
            }
            if (left < n * scale) return true;
        }
    }
    return false;
}

/// The first good among `cost`'s item lines at `scale` the agent holds too few of, or null when
/// every one is held. A line naming no good of the catalog is passed over.
pub fn shortGood(w: *const World, e: Entity, cat: *const Catalog, cost: *const roster.Cost, scale: f32) ?Tag {
    for (cost.items) |it| {
        const g = roster.find_good_named(cat, it.name) orelse continue;
        const t = roster.tag_of(g);
        if (amount(w, e, t) < it.n * scale) return t;
    }
    return null;
}

/// Whether the agent can pay all of `cost` at `scale`: every stockpile and every good.
pub fn affords(w: *const World, e: Entity, cat: *const Catalog, cost: *const roster.Cost, scale: f32) bool {
    return !short(w, e, cat, cost, scale) and shortGood(w, e, cat, cost, scale) == null;
}

/// `cost`'s item lines at `scale` as a receipt, in line order. Its stockpiles are no line of it:
/// which goods pay one is the payment's (`systems/actions.zig`'s `pay`).
pub fn receiptOf(cat: *const Catalog, cost: *const roster.Cost, scale: f32) Receipt {
    var r = Receipt{};
    for (cost.items) |it| {
        const g = roster.find_good_named(cat, it.name) orelse continue;
        r.add(roster.tag_of(g), it.n * scale);
    }
    return r;
}

/// Whether a receipt names a good: a deposit that may change what the agent can do.
pub fn hasGood(r: *const Receipt) bool {
    for (r.slice()) |d| if (d.qty > 0) return true;
    return false;
}
