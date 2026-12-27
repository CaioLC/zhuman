//! The reads of labor (`systems/actions.zig` holds `begin` and `resolve_busy`, what changes the
//! world): whether an agent holds a verb and on what terms (`holds`, `verbOf`), the one gate
//! calculation (`quote`, answered as a `Quote` with a `Standing`), an agent's condition
//! (`conditionOf`), and what the body is doing, for the activity strip (`doing_label`). A verb is
//! a recipe (`roster.Recipe`), named by its id.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../formats/roster.zig");
const effects = @import("./effects.zig");
const holdings = @import("./holdings.zig");
const res_mod = @import("../res.zig");
const ecs = @import("../ecs.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Catalog = roster.Catalog;
const Recipe = roster.Recipe;
const Difficulty = res_mod.Difficulty;

/// Agent `e`'s condition: its `comp.Condition`, which the `condition` system keeps at what its
/// vigor says; `.well` for an entity that carries none.
pub fn conditionOf(w: *const World, e: Entity) comp.Condition {
    return if (w.get(e, comp.Condition)) |c| c.* else .well;
}

/// Why a verb cannot begin right now, or `ready`: the standing a verb's tile shows.
pub const Standing = enum { ready, busy, energy, short };

/// What one click would do: the verb's effective terms for this agent, the quality it would
/// lock, and whether it can begin now. One calculation for the tile, the gate and a decider.
pub const Quote = struct {
    verb: effects.Verb,
    standing: Standing,
    /// The yield multiplier a begin right now would lock.
    quality: f32,

    pub fn ready(self: Quote) bool {
        return self.standing == .ready;
    }
};

/// Verb `r`'s terms for agent `e`, or null when the agent does not hold it: every gate passing
/// on what it holds, which a verb with no gate always does (`effects.held`), at the run's
/// difficulty `d` (`effects.terms`). An entity that is no agent (no `comp.Holdings`) holds none.
pub fn verbOf(w: *const World, e: Entity, cat: *const Catalog, r: *const Recipe, d: Difficulty) ?effects.Verb {
    const h = holdings.tally(w, e) orelse return null;
    return effects.verb(cat, &h, r, d);
}

/// Whether agent `e` holds verb `r` (see `verbOf`).
pub fn holds(w: *const World, e: Entity, cat: *const Catalog, r: *const Recipe) bool {
    const h = holdings.tally(w, e) orelse return false;
    return effects.held(cat, &h, r);
}

/// The quote for verb `r`, or null when the agent does not hold it or has no body (no `Vigor`).
/// A recipe a generator runs, collected rather than begun (`systems/generators.zig`), and one
/// that raises a building are never held.
pub fn quote(w: *const World, e: Entity, cat: *const Catalog, cfg: res_mod.Config, d: Difficulty, r: *const Recipe) ?Quote {
    const v = verbOf(w, e, cat, r, d) orelse return null;
    const vigor = w.get(e, comp.Vigor) orelse return null;
    var q = Quote{ .verb = v, .standing = .ready, .quality = cfg.yield_of(conditionOf(w, e)) };
    if (w.has(e, comp.Busy)) {
        q.standing = .busy; // one body, one act
    } else if (v.cost.energy >= vigor.v) {
        q.standing = .energy; // strict: spending vigor to exactly 0 is death
    } else if (!holdings.affords(w, e, cat, &v.cost, 1)) {
        q.standing = .short;
    }
    return q;
}

/// What the activity strip says the body is doing: the name of the recipe it works on, or "work"
/// when the catalog no longer has it.
pub fn doing_label(cat: *const Catalog, d: comp.Busy.Doing) []const u8 {
    const id = switch (d) {
        inline else => |r| r,
    };
    const r = roster.find_recipe(cat, id.slice()) orelse return "work";
    return r.name;
}

// ============================ Tests ==========================================

const testing = std.testing;

test "conditionOf reads the component, and an entity without one is well" {
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const weary = w.spawn(.{ comp.Vigor{ .v = 9, .max = 10 }, comp.Condition.weary });
    const bare = w.spawn(.{comp.Vigor{ .v = 1, .max = 10 }});
    try testing.expectEqual(comp.Condition.weary, conditionOf(&w, weary)); // the component, not the vigor
    try testing.expectEqual(comp.Condition.well, conditionOf(&w, bare));
}

test "the activity strip names the recipe the body works on" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const Id = @import("../kernel/text.zig").Id;
    try testing.expectEqualStrings("Forage", doing_label(&cat, .{ .labor = Id.of("forage").? }));
    try testing.expectEqualStrings("Build coop", doing_label(&cat, .{ .build = Id.of("make_coop").? }));
    try testing.expectEqualStrings("work", doing_label(&cat, .{ .labor = Id.of("gone").? }));
}
