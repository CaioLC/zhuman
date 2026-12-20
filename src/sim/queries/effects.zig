//! The interpreter of the authored roster's gates, and the terms of a verb and of a build.
//!
//! What an agent can do, and on what terms, is a pure function of the catalog and what the agent
//! holds (`holdings.Tally`): the goods it holds, the buildings among them. `held` says whether a verb
//! is the agent's: every gate passing, so a verb with no gate is everyone's — `any` of a list,
//! `all` of a list; a good or a building passes while one unit is held, a building no recipe
//! raises always does, and a recipe while it is held. `verb` returns a held verb's terms: its
//! recipe's cost and output at the run's difficulty (`Difficulty`: the energy and the resources
//! by its cost, the yields by its yield, the hours never). A building's cost is `price`, the cost
//! of the recipe that raises it, scaled the same way to whole units. Nothing is cached. A
//! building's own gates are read by the same `gatesMet` (`capital.quote`).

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

/// A verb's terms for one agent: its recipe's cost and output at the run's difficulty. The gates
/// are the recipe's own.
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

fn expectCost(a: roster.Cost, b: roster.Cost) !void {
    inline for (@typeInfo(roster.Cost).@"struct".field_names) |field| {
        if (comptime @FieldType(roster.Cost, field) == f32) try testing.expectEqual(@field(a, field), @field(b, field));
    }
    try testing.expectEqual(a.items.ptr, b.items.ptr);
}

test "temperate is the authored terms bit for bit, for every recipe, and every price" {
    var cat = try fixture();
    defer cat.deinit();
    for (cat.recipes) |*r| {
        const v = terms(r, .temperate);
        try expectCost(r.cost, v.cost);
        try testing.expectEqual(r.output.items.ptr, v.output.items.ptr);
        try testing.expectEqual(@as(f32, 1), v.yield);
        if (roster.raises(&cat, r) != null) try expectCost(r.cost, price(r, .temperate));
    }
}

test "a harsher run scales the energy and the resources, to the tenth for a verb and whole for a build, and its yields; never the hours" {
    var cat = try fixture();
    defer cat.deinit();
    const fish = terms(roster.find_recipe(&cat, "go_fish").?, .harsh); // 3.0e, 6h, 0.2 materials
    try testing.expectApproxEqAbs(@as(f32, 3.8), fish.cost.energy, 1e-5); // 3.75, to the tenth
    try testing.expectApproxEqAbs(@as(f32, 0.3), fish.cost.biomass, 1e-5); // 0.25, to the tenth
    try testing.expectEqual(@as(f32, 6), fish.cost.hours);
    try testing.expectEqual(Difficulty.harsh.yield(), fish.yield);
    const shelter = price(roster.find_recipe(&cat, "make_shelter").?, .harsh); // 120 materials
    try testing.expectEqual(@as(f32, 150), shelter.biomass);
}

test "a verb is held while its gates pass; a generator's recipe and a building's never are" {
    var cat = try fixture();
    defer cat.deinit();
    var h = Tally{};
    const recipe = struct {
        fn of(c: *const Catalog, id: []const u8) *const Recipe {
            return roster.find_recipe(c, id).?;
        }
    }.of;
    try testing.expect(held(&cat, &h, recipe(&cat, "forage"))); // no gate
    try testing.expect(!held(&cat, &h, recipe(&cat, "go_fish")));
    try testing.expectEqualStrings("FishingRod", firstUnmet(&cat, &h, &recipe(&cat, "go_fish").gates.?).?); // `any`'s first
    h.amount.set(.FishingNet, 1);
    try testing.expect(held(&cat, &h, recipe(&cat, "go_fish"))); // one of `any`
    try testing.expect(verb(&cat, &h, recipe(&cat, "go_fish"), .temperate) != null);
    try testing.expect(verb(&cat, &h, recipe(&cat, "hunt"), .temperate) == null);
    h.amount.set(.FarmBed, 1);
    try testing.expect(!held(&cat, &h, recipe(&cat, "tend_garden"))); // the farm bed runs it
    h.amount.set(.Firepit, 1);
    h.amount.set(.RopeBag, 1);
    h.amount.set(.LeafBed, 1);
    try testing.expect(gatesMet(&cat, &h, &recipe(&cat, "make_shelter").gates.?));
    try testing.expect(!held(&cat, &h, recipe(&cat, "make_shelter"))); // it is built
}

test "a gate passes on a good held, a building no recipe raises and a recipe held; a name the catalog lacks never" {
    var cat = try fixture();
    defer cat.deinit();
    var h = Tally{};
    try testing.expect(gatePasses(&cat, &h, "Shack")); // nothing raises it
    try testing.expect(!gatePasses(&cat, &h, "Firepit"));
    try testing.expect(!gatePasses(&cat, &h, "burn_charcoal")); // gated by the firepit
    h.amount.set(.Firepit, 1);
    try testing.expect(gatePasses(&cat, &h, "Firepit"));
    try testing.expect(gatePasses(&cat, &h, "burn_charcoal"));
    try testing.expect(!gatePasses(&cat, &h, "NoSuchThing"));
}
