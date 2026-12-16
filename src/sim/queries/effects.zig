//! The interpreter of the authored roster's gates, its goods' `GoodEffect`s and its buildings'
//! `Effect` vocabulary.
//!
//! What an agent can do, and on what terms, is a pure function of the catalog and what the
//! agent holds (`Holdings`): the goods it holds and the buildings it has raised.
//! `held` says whether a verb is the agent's: every gate passing, so a verb with no gate is
//! everyone's — `any` of a list, `all` of a list; a good passes while
//! one unit is held, a building while one stands (one that costs nothing always does), a verb
//! while it is held. `verb` returns a held verb's effective terms
//! by folding every held good's effect, then every standing building's, into the base record,
//! in roster order, then scaling it by the run's difficulty (`Difficulty`: the energy
//! and resources by its cost, the yields by its yield, the hours never). A building's cost is
//! `price`, scaled by the same cost. Nothing is cached and there is no remove path — losing a
//! good is just a different input to the same function, which is what keeps a trade → sell →
//! trade cycle bit-exact. A building's own gates are read by the same `gatesMet`
//! (`capital.quote`). Goods on one verb stack, and a second unit of a good is stock: it carries
//! no second effect. `contribution` is what the goods and the buildings give the body and the
//! larder, which `apply` (`systems/effects.zig`) settles.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../roster.zig");
const stacks = @import("./stacks.zig");
const ledger = @import("./ledger.zig");
const Difficulty = @import("../res.zig").Difficulty;

const World = @import("../ecs.zig").World;
const Entity = @import("../ecs.zig").Entity;
const Catalog = roster.Catalog;
const Effect = roster.Effect;
const Resource = roster.Resource;

/// A verb's effective terms for one agent: the base record's costs and yields with every
/// held good's effect folded in, at the run's difficulty. The gates are the record's own.
pub const Verb = struct {
    consumes: roster.Consumes,
    output: roster.Output,
    /// What the goods' modifiers make of every good the verb yields: `output.items` stays the
    /// authored draws, and `draw` (`systems/ledger.zig`) moves each by this.
    items: ledger.ItemScale = .{},
};

/// What a gate reads of an agent: the goods it holds and the buildings it has raised (none when
/// null).
pub const Holdings = struct {
    goods: stacks.Held = .{},
    buildings: ?*const comp.Buildings = null,

    /// Whether building `bi` stands for the agent: raised, or costing nothing.
    pub fn hasBuilding(self: Holdings, cat: *const Catalog, bi: usize) bool {
        if (cat.buildings[bi].stands()) return true;
        const b = self.buildings orelse return false;
        return b.count[bi] > 0;
    }
};

/// Agent `e`'s holdings — its stacks folded into `goods` (`stacks.of`) — or null when it is no
/// agent: no `comp.Granted`, so nothing it could own settles on it.
pub fn holdingsOf(w: *const World, e: Entity) ?Holdings {
    if (!w.has(e, comp.Granted)) return null;
    return .{
        .goods = stacks.of(w, e),
        .buildings = w.get(e, comp.Buildings),
    };
}

/// Whether one gate entry passes: a good held or a building standing (one unit is all that
/// counts), or a verb held. An id the catalog lacks never passes.
pub fn gatePasses(cat: *const Catalog, h: Holdings, id: []const u8) bool {
    if (cat.goodIndex(id)) |gi| return h.goods.has(gi);
    if (cat.buildingIndex(id)) |bi| return h.hasBuilding(cat, bi);
    if (cat.actionIndex(id)) |ai| return held(cat, h, ai);
    return false;
}

fn anyPasses(cat: *const Catalog, h: Holdings, ids: []const []const u8) bool {
    for (ids) |id| if (gatePasses(cat, h, id)) return true;
    return false;
}

/// The first gate entry of `req` that stands in the way, or null when every gate passes:
/// `any`'s first entry when none of it passes, else the first of `all` that does not.
pub fn firstUnmet(cat: *const Catalog, h: Holdings, req: *const roster.Requires) ?[]const u8 {
    if (req.any.len > 0 and !anyPasses(cat, h, req.any)) return req.any[0];
    for (req.all) |id| if (!gatePasses(cat, h, id)) return id;
    return null;
}

/// Whether every gate of `req` passes.
pub fn gatesMet(cat: *const Catalog, h: Holdings, req: *const roster.Requires) bool {
    return firstUnmet(cat, h, req) == null;
}

/// Whether the agent holds verb `ai`: every gate passing, so a verb with no gate is
/// everyone's. A recipe a generator runs is never held: it is no labor, and runs only on its
/// generator (`systems/generators.zig`). The validator refuses a gate that leads back to
/// its own verb, so the recursion through verb gates ends.
pub fn held(cat: *const Catalog, h: Holdings, ai: usize) bool {
    if (cat.runBy(ai) != null) return false;
    return gatesMet(cat, h, &cat.actions[ai].input.requires);
}

/// The effective terms of verb `ai` for an agent with holdings `h` at difficulty `d`, or null
/// if not held.
pub fn verb(cat: *const Catalog, h: Holdings, ai: usize, d: Difficulty) ?Verb {
    if (!held(cat, h, ai)) return null;
    return terms(cat, &h.goods, h.buildings, ai, d);
}

/// Verb `ai`'s terms with every held good's effect, then every standing building's, folded
/// in, then scaled by difficulty `d` (`harden`), without asking whether the agent holds it.
pub fn terms(cat: *const Catalog, goods: *const stacks.Held, buildings: ?*const comp.Buildings, ai: usize, d: Difficulty) Verb {
    const rec = cat.actions[ai];
    var v = Verb{ .consumes = rec.input.consumes, .output = rec.output };
    for (cat.goods, 0..) |g, gi| {
        if (!goods.has(gi)) continue;
        if (g.effects) |fx| foldGood(&v, rec.id, fx);
    }
    for (cat.buildings, 0..) |b, bi| {
        if (!standing(cat, buildings, bi)) continue;
        foldInto(&v, rec.id, b.effects);
    }
    harden(&v.consumes, d, .tenth);
    if (d != .temperate) {
        for (std.enums.values(Resource)) |r| if (v.output.ptr(r).*) |*draw| {
            const s = draw.scalePtr();
            s.* = d.yieldOf(s.*);
        };
        v.output.vigor = d.yieldOf(v.output.vigor);
    }
    return v;
}

/// A good's effect folded into `v` when it targets verb `id`: each modifier moves its stat —
/// the energy, the hours, or everything the verb yields: its resources, its vigor and its goods
/// (`Verb.items`). A yield the verb does not have stays absent.
fn foldGood(v: *Verb, id: []const u8, fx: roster.GoodEffect) void {
    switch (fx.target) {
        .verb => |target| if (!std.mem.eql(u8, target, id)) return,
        else => return,
    }
    for (fx.mod) |m| switch (m.stat.?) {
        .energy => v.consumes.energy = fold(v.consumes.energy, m.value, m.@"type"),
        .hours => v.consumes.hours = fold(v.consumes.hours, m.value, m.@"type"),
        .output => {
            for (std.enums.values(Resource)) |r| if (v.output.ptr(r).*) |*d| {
                const sc = d.scalePtr();
                sc.* = fold(sc.*, m.value, m.@"type");
            };
            if (v.output.vigor > 0) v.output.vigor = fold(v.output.vigor, m.value, m.@"type");
            v.items = v.items.fold(m.value, m.@"type");
        },
    };
}

/// The scale and add effects of a building's `effects` that target verb `id`, folded into `v`.
fn foldInto(v: *Verb, id: []const u8, effects: []const Effect) void {
    for (effects) |e| switch (e) {
        .scale => |t| if (std.mem.eql(u8, t.target, id)) tweak(v, t, .scale),
        .add => |t| if (std.mem.eql(u8, t.target, id)) tweak(v, t, .add),
        else => {},
    };
}

/// Whether building `bi` stands among `buildings` (none when null), or costs nothing.
pub fn standing(cat: *const Catalog, buildings: ?*const comp.Buildings, bi: usize) bool {
    if (cat.buildings[bi].stands()) return true;
    const b = buildings orelse return false;
    return b.count[bi] > 0;
}

/// Building `bi`'s cost at difficulty `d`: what it consumes, with the energy and every
/// resource scaled to whole units (`harden`) and the hours as authored. Every reader of a
/// build's price reads it here: the quote, the begin, a cancel's refund, the BUILD rows.
pub fn price(cat: *const Catalog, bi: usize, d: Difficulty) roster.Consumes {
    var c = cat.buildings[bi].input.consumes;
    harden(&c, d, .whole);
    return c;
}

/// Scale what `c` spends by difficulty `d`'s cost, rounded to `step` (`Difficulty.costOf`):
/// the energy and every resource. The hours are time, not something spent. Temperate changes
/// nothing.
fn harden(c: *roster.Consumes, d: Difficulty, step: Difficulty.Step) void {
    if (d == .temperate) return;
    c.energy = d.costOf(c.energy, step);
    for (std.enums.values(Resource)) |r| {
        const n = c.ptr(r);
        n.* = d.costOf(n.*, step);
    }
}

const Op = roster.Op;

/// Apply one tweak. A scale on an output moves its draw's scale, preserving the distribution's
/// shape; a scale on an absent output is nothing to scale. An `add` on an absent output inserts
/// it as an exact amount, and an `add` on an input adds to its resource's amount, which is how
/// a tool can put a fuel cost on a verb that had none.
fn tweak(v: *Verb, t: Effect.Tweak, op: Op) void {
    switch (t.stat) {
        .energy => v.consumes.energy = fold(v.consumes.energy, t.by, op),
        .hours => v.consumes.hours = fold(v.consumes.hours, t.by, op),
        .input => |r| {
            const n = v.consumes.ptr(r);
            n.* = fold(n.*, t.by, op);
        },
        .output => |r| {
            const slot = v.output.ptr(r);
            if (slot.*) |*d| {
                const s = d.scalePtr();
                s.* = fold(s.*, t.by, op);
            } else if (op == .add) slot.* = .{ .fixed = t.by };
        },
    }
}

fn fold(x: f32, by: f32, op: Op) f32 {
    return switch (op) {
        .scale => x * by,
        .add => x + by,
    };
}

/// What the held goods and standing buildings contribute to the body and the larder.
pub const Contribution = struct {
    vigor_ceiling: f32 = 0,
    food_quality: u8 = 0,
    spoil_scale: f32 = 1,
};

/// What the held goods and the standing buildings contribute to the body and the larder.
pub fn contribution(cat: *const Catalog, goods: *const stacks.Held, buildings: ?*const comp.Buildings) Contribution {
    var c = Contribution{};
    for (cat.goods, 0..) |g, gi| {
        if (goods.has(gi)) if (g.effects) |fx| addGood(&c, fx);
    }
    for (cat.buildings, 0..) |b, bi| {
        if (standing(cat, buildings, bi)) addBody(&c, b.effects);
    }
    return c;
}

/// A good's effect on the holder's own quantities: the decay of its food, which is the
/// larder's spoilage, and its vigor ceiling.
fn addGood(c: *Contribution, fx: roster.GoodEffect) void {
    for (fx.mod) |m| switch (fx.target) {
        .verb => {},
        .decays => c.spoil_scale = fold(c.spoil_scale, m.value, m.@"type"),
        .vigor_ceiling => c.vigor_ceiling = fold(c.vigor_ceiling, m.value, m.@"type"),
    };
}

fn addBody(c: *Contribution, effects: []const Effect) void {
    for (effects) |e| switch (e) {
        .vigor_ceiling => |a| c.vigor_ceiling += a,
        .food_quality => |q| c.food_quality += q,
        .spoil_scale => |s| c.spoil_scale *= s,
        else => {},
    };
}

// ============================ Tests =====================================================

const testing = std.testing;

fn fixture() !Catalog {
    return roster.load(testing.allocator, roster.shipped, null);
}

fn expectTerms(a: *const Verb, b: *const Verb) !void {
    try testing.expectEqual(a.consumes.energy, b.consumes.energy);
    try testing.expectEqual(a.consumes.hours, b.consumes.hours);
    for (std.enums.values(Resource)) |r| {
        try testing.expectEqual(a.consumes.get(r), b.consumes.get(r));
        try testing.expectEqual(a.output.get(r), b.output.get(r));
    }
    try testing.expectEqual(a.output.vigor, b.output.vigor);
}

test "a scale on an absent output is nothing to scale; an add inserts it, or adds to an input" {
    var v = Verb{
        .consumes = .{ .energy = 1, .hours = 1 },
        .output = .{ .food = .{ .normal = 2 } },
    };
    tweak(&v, .{ .target = "x", .stat = .{ .output = .biomass }, .by = 3 }, .scale);
    try testing.expect(v.output.biomass == null);
    tweak(&v, .{ .target = "x", .stat = .{ .output = .food }, .by = 3 }, .scale);
    try testing.expectEqual(roster.Draw{ .normal = 6 }, v.output.food.?); // shape preserved
    tweak(&v, .{ .target = "x", .stat = .{ .input = .biomass }, .by = 1 }, .add);
    try testing.expectEqual(@as(f32, 1), v.consumes.biomass);
    tweak(&v, .{ .target = "x", .stat = .{ .output = .biomass }, .by = 2 }, .add);
    try testing.expectEqual(roster.Draw{ .fixed = 2 }, v.output.biomass.?);
    tweak(&v, .{ .target = "x", .stat = .{ .output = .food }, .by = 1 }, .add);
    try testing.expectEqual(roster.Draw{ .normal = 7 }, v.output.food.?);
}

test "temperate is the authored terms bit for bit, for every verb, owned goods or not, and every price" {
    var cat = try fixture();
    defer cat.deinit();
    var goods = stacks.Held{};
    var buildings = comp.Buildings{};
    for (0..2) |pass| {
        if (pass == 1) {
            for (&goods.amount) |*c| c.* = 1; // every good owned: every tweak folded in
            for (&buildings.count) |*c| c.* = 1;
        }
        for (cat.actions, 0..) |rec, ai| {
            const v = terms(&cat, &goods, &buildings, ai, .temperate);
            if (pass == 0) try expectTerms(&Verb{ .consumes = rec.input.consumes, .output = rec.output }, &v);
            // The scaling is the last step, after every good's tweak: temperate adds nothing.
            var unscaled = Verb{ .consumes = rec.input.consumes, .output = rec.output };
            for (cat.goods, 0..) |g, gi| {
                if (goods.has(gi)) if (g.effects) |fx| foldGood(&unscaled, rec.id, fx);
            }
            for (cat.buildings, 0..) |b, bi| {
                if (standing(&cat, &buildings, bi)) foldInto(&unscaled, rec.id, b.effects);
            }
            try expectTerms(&unscaled, &v);
        }
    }
    for (cat.buildings, 0..) |g, gi| {
        const p = price(&cat, gi, .temperate);
        try testing.expectEqual(g.input.consumes.energy, p.energy);
        try testing.expectEqual(g.input.consumes.hours, p.hours);
        for (std.enums.values(Resource)) |r| try testing.expectEqual(g.input.consumes.get(r), p.get(r));
    }
}
