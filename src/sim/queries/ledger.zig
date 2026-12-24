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
const roster = @import("../formats/roster.zig");
const text = @import("../kernel/text.zig");
const holdings = @import("./holdings.zig");

const World = @import("../ecs.zig").World;
const Entity = @import("../ecs.zig").Entity;
const Catalog = roster.Catalog;
const Tag = @import("../ecs.zig").Tag;
const Receipt = @FieldType(@import("../events.zig").ActionDone, "receipt");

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
            var left = holdings.total(w, e, C);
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
        if (holdings.amount(w, e, t) < it.n * scale) return t;
    }
    return null;
}

/// Whether the agent can pay all of `cost` at `scale`: every stockpile and every good.
pub fn affords(w: *const World, e: Entity, cat: *const Catalog, cost: *const roster.Cost, scale: f32) bool {
    return !short(w, e, cat, cost, scale) and shortGood(w, e, cat, cost, scale) == null;
}

/// `cost`'s item lines at `scale` as a receipt, in line order. Its stockpiles are no line of it:
/// which goods pay one is the payment's (`systems/ledger.zig`'s `pay`).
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
