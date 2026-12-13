//! `effects` — the interpreter of the authored roster's gates, its goods' `GoodEffect`s and
//! its buildings' `Effect` vocabulary.
//!
//! What an agent can do, and on what terms, is a pure function of the catalog and what the
//! agent holds (`Holdings`): the goods it holds, the buildings it has raised and its research.
//! `held` says whether a verb is the agent's: every gate passing, so a verb with no gate is
//! everyone's — `any` of a list, `all` of a list; a good passes while
//! one unit is held, a building while one stands (one that costs nothing always does), a verb
//! while it is held, a technology once researched. `verb` returns a held verb's effective terms
//! by folding every held good's effect, then every standing building's, into the base record,
//! in roster order, then scaling it by the run's difficulty (`Difficulty`: the energy
//! and resources by its cost, the yields by its yield, the hours never). A building's cost is
//! `price`, scaled by the same cost. Nothing is cached and there is no remove path — losing a
//! good is just a different input to the same function, which is what keeps a trade → sell →
//! trade cycle bit-exact. A building's own gates are read by the same `gatesMet`
//! (`capital.quote`). Goods on one verb stack, and a second unit of a good is stock: it carries
//! no second effect.
//!
//! The body and the larder are the exception to "derive, never store": their components have
//! other writers (the metabolism), so `apply` computes what the goods and the buildings
//! contribute, diffs it against `comp.Granted`, and applies the delta — raising the ceiling
//! fills what it adds, lowering it only clamps.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../kernel/roster.zig");
const dist = @import("../kernel/dist.zig");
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
    /// authored draws, and `ledger.draw` moves each by this.
    items: ledger.ItemScale = .{},
};

/// What a gate reads of an agent: the goods it holds, the buildings it has raised (none when
/// null) and its research board (nothing researched when null).
pub const Holdings = struct {
    goods: stacks.Held = .{},
    buildings: ?*const comp.Buildings = null,
    research: ?*const comp.Research = null,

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
        .research = w.get(e, comp.Research),
    };
}

/// Whether one gate entry passes: a good held or a building standing (one unit is all that
/// counts), a verb held, or a technology researched on the agent's board. An id the catalog
/// lacks never passes, and an agent without a board has researched nothing.
pub fn gatePasses(cat: *const Catalog, h: Holdings, id: []const u8) bool {
    if (cat.goodIndex(id)) |gi| return h.goods.has(gi);
    if (cat.buildingIndex(id)) |bi| return h.hasBuilding(cat, bi);
    if (cat.actionIndex(id)) |ai| return held(cat, h, ai);
    if (cat.techIndex(id)) |ti| {
        const research = h.research orelse return false;
        return research.state[ti] == .researched;
    }
    return false;
}

fn anyPasses(cat: *const Catalog, h: Holdings, ids: []const []const u8) bool {
    for (ids) |id| if (gatePasses(cat, h, id)) return true;
    return false;
}

/// The first gate entry of `req` that stands in the way, or null when every gate passes:
/// `any`'s first entry when none of it passes, else the first of `all` that does not.
/// Technologies come before goods and verbs, because the research board settles them, so a
/// recipe waiting on a tile says so before anything it lacks in hand.
pub fn firstUnmet(cat: *const Catalog, h: Holdings, req: *const roster.Requires) ?[]const u8 {
    for ([_]bool{ true, false }) |techs| {
        if (req.any.len > 0 and (cat.techIndex(req.any[0]) != null) == techs and !anyPasses(cat, h, req.any)) return req.any[0];
        for (req.all) |id| if ((cat.techIndex(id) != null) == techs and !gatePasses(cat, h, id)) return id;
    }
    return null;
}

/// Whether every gate of `req` passes.
pub fn gatesMet(cat: *const Catalog, h: Holdings, req: *const roster.Requires) bool {
    return firstUnmet(cat, h, req) == null;
}

/// Whether no technology among `req`'s gates stands in the way.
pub fn techMet(cat: *const Catalog, h: Holdings, req: *const roster.Requires) bool {
    const id = firstUnmet(cat, h, req) orelse return true;
    return cat.techIndex(id) == null;
}

/// Whether the agent holds verb `ai`: every gate passing, so a verb with no gate is
/// everyone's. A recipe a generator runs is never held: it is no labor, and runs only attached
/// to its generator (`capital.generator_quote`). The validator refuses a gate that leads back to
/// its own verb, so the recursion through verb gates ends.
pub fn held(cat: *const Catalog, h: Holdings, ai: usize) bool {
    if (cat.runBy(ai) != null) return false;
    return gatesMet(cat, h, &cat.actions[ai].input.requires);
}

/// Whether the agent has raised a generator: what gives it generator state (`capital`).
pub fn holdsGenerator(cat: *const Catalog, h: Holdings) bool {
    for (cat.buildings, 0..) |b, bi| if (b.isGenerator() and h.hasBuilding(cat, bi)) return true;
    return false;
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

/// Bring the body and the larder in line with what the owned goods now contribute. Called
/// after any change of ownership. The ceiling moves by the delta: a rise fills what it adds
/// (a first night in a real bed), a fall only clamps (a night's rest is kept) — the
/// asymmetry is the designed lifecycle. Quality moves by its delta; spoilage is rescaled.
pub fn apply(w: *World, e: Entity, cat: *const Catalog) void {
    const granted = w.get(e, comp.Granted) orelse return;
    const goods = stacks.of(w, e);
    const now = contribution(cat, &goods, w.get(e, comp.Buildings));
    if (w.get(e, comp.Vigor)) |vigor| {
        const delta = now.vigor_ceiling - granted.vigor_ceiling;
        if (delta > 0) {
            vigor.max += delta;
            vigor.v = @min(vigor.v + delta, vigor.max);
        } else if (delta < 0) {
            vigor.max += delta;
            if (vigor.v > vigor.max) vigor.v = vigor.max;
        }
    }
    if (w.get(e, comp.InventoryFood)) |food| {
        const q: i16 = @as(i16, food.quality) - @as(i16, granted.food_quality) + @as(i16, now.food_quality);
        food.quality = @intCast(@max(0, q));
        if (now.spoil_scale != granted.spoil_scale) {
            food.spoils = food.spoils / granted.spoil_scale * now.spoil_scale;
        }
    }
    granted.* = .{
        .vigor_ceiling = now.vigor_ceiling,
        .food_quality = now.food_quality,
        .spoil_scale = now.spoil_scale,
    };
}

// ============================ Tests =====================================================
// The interpreter over the shipped roster: base terms, stacks, the body and larder deltas, and the property everything rests on — owning then losing a good or a
// building leaves every verb, the vigor ceiling and the larder exactly where they were.

const testing = std.testing;

fn fixture() !Catalog {
    return roster.load(testing.allocator, roster.shipped, null);
}

/// An agent as the player spawns: rested, a thin larder, nothing held.
fn spawnAgent(w: *World) Entity {
    return w.spawn(.{ comp.Vigor{}, comp.InventoryFood{}, comp.InventoryBiomass{}, comp.Buildings{}, comp.Granted{} });
}

/// Move one of good or building `id` by `by` units.
fn moveOne(w: *World, e: Entity, cat: *const Catalog, id: []const u8, by: i32) void {
    if (cat.goodIndex(id)) |gi| {
        stacks.put(w, cat, e, gi, @floatFromInt(by));
    } else {
        const c = &w.get(e, comp.Buildings).?.count[cat.buildingIndex(id).?];
        c.* = @intCast(@as(i64, c.*) + by);
    }
}

/// Own one more of good or building `id`, settling the body and larder as the build path does.
fn own(w: *World, e: Entity, cat: *const Catalog, id: []const u8) void {
    moveOne(w, e, cat, id, 1);
    apply(w, e, cat);
}

/// Lose one of good or building `id`, spares first.
fn lose(w: *World, e: Entity, cat: *const Catalog, id: []const u8) void {
    moveOne(w, e, cat, id, -1);
    apply(w, e, cat);
}

fn verbOf(w: *World, e: Entity, cat: *const Catalog, id: []const u8) ?Verb {
    return verb(cat, holdingsOf(w, e).?, cat.actionIndex(id).?, .temperate);
}

/// What an agent can do and how its body stands: every Act I verb's terms, the vigor and the
/// larder.
const Snapshot = struct {
    verbs: [16]?Verb = @splat(null),
    max: f32,
    v: f32,
    quality: u8,
    spoils: f32,

    fn take(w: *World, e: Entity, cat: *const Catalog) Snapshot {
        var s = Snapshot{
            .max = w.get(e, comp.Vigor).?.max,
            .v = w.get(e, comp.Vigor).?.v,
            .quality = w.get(e, comp.InventoryFood).?.quality,
            .spoils = w.get(e, comp.InventoryFood).?.spoils,
        };
        var n: usize = 0;
        for (0..cat.actions.len) |ai| {
            if (cat.actionAct(ai) != 1) continue;
            s.verbs[n] = verb(cat, holdingsOf(w, e).?, ai, .temperate);
            n += 1;
        }
        return s;
    }
};

/// Two verbs' terms, bit for bit: every amount they consume and every draw they yield.
fn expectTerms(a: *const Verb, b: *const Verb) !void {
    try testing.expectEqual(a.consumes.energy, b.consumes.energy);
    try testing.expectEqual(a.consumes.hours, b.consumes.hours);
    for (std.enums.values(Resource)) |r| {
        try testing.expectEqual(a.consumes.get(r), b.consumes.get(r));
        try testing.expectEqual(a.output.get(r), b.output.get(r));
    }
    try testing.expectEqual(a.output.vigor, b.output.vigor);
}

fn expectSnapshot(a: Snapshot, b: Snapshot) !void {
    for (a.verbs, b.verbs) |x, y| {
        try testing.expectEqual(x == null, y == null);
        const vx = x orelse continue;
        try expectTerms(&vx, &y.?);
    }
    try testing.expectEqual(a.max, b.max);
    // Current vigor keeps what a raised ceiling filled: that is the fill rule, not drift.
    try testing.expect(b.v >= a.v);
    try testing.expectEqual(a.quality, b.quality);
    try testing.expectEqual(a.spoils, b.spoils);
}

test "with nothing owned, the ungated verbs are held at their base terms and nothing else is" {
    var cat = try fixture();
    defer cat.deinit();
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    const e = spawnAgent(&w);
    const h = holdingsOf(&w, e).?;
    const forage = cat.action("forage").?;
    const v = verbOf(&w, e, &cat, "forage").?;
    try expectTerms(&.{ .consumes = forage.input.consumes, .output = forage.output }, &v);
    try testing.expect(held(&cat, h, cat.actionIndex("scavenge").?));
    try testing.expect(!held(&cat, h, cat.actionIndex("fish").?));
    try testing.expect(held(&cat, .{ .goods = h.goods }, cat.actionIndex("forage").?)); // no gate: everyone's
}

test "owning a good or a building and losing it again leaves every verb, the ceiling and the larder as they were" {
    var cat = try fixture();
    defer cat.deinit();
    for (cat.goods, 0..) |g, gi| {
        if (cat.goodAct(gi) != 1) continue;
        var w = try World.init(std.testing.allocator);
        defer w.deinit();
        try checkReversible(&w, &cat, g.id);
    }
    for (cat.buildings, 0..) |b, bi| {
        if (cat.buildingAct(bi) != 1 or b.stands()) continue;
        var w = try World.init(std.testing.allocator);
        defer w.deinit();
        try checkReversible(&w, &cat, b.id);
    }
}

fn checkReversible(w: *World, cat: *const Catalog, id: []const u8) !void {
    const e = spawnAgent(w);
    w.get(e, comp.Vigor).?.v = 7; // under the ceiling, so a fill on the way in shows
    // A modifier on Split wood works only once the hatchet is owned.
    own(w, e, cat, "hatchet");
    const before = Snapshot.take(w, e, cat);
    own(w, e, cat, id);
    lose(w, e, cat, id);
    try expectSnapshot(before, Snapshot.take(w, e, cat));
}

/// What the roster's work gloves make of Split wood's energy.
const gloves_energy: f32 = 0.85;

test "a spare carries no second effect" {
    var cat = try fixture();
    defer cat.deinit();
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    const e = spawnAgent(&w);
    own(&w, e, &cat, "hatchet");
    own(&w, e, &cat, "work_gloves");
    const with_gloves = verbOf(&w, e, &cat, "chop_wood").?.consumes.energy;
    try testing.expectApproxEqAbs(@as(f32, 5.0) * gloves_energy, with_gloves, 1e-5);
    own(&w, e, &cat, "work_gloves"); // a second pair is stock
    try testing.expectEqual(with_gloves, verbOf(&w, e, &cat, "chop_wood").?.consumes.energy);
    lose(&w, e, &cat, "work_gloves"); // the spare goes first, the discount stays
    try testing.expectEqual(with_gloves, verbOf(&w, e, &cat, "chop_wood").?.consumes.energy);
    lose(&w, e, &cat, "work_gloves");
    try testing.expectEqual(@as(f32, 5.0), verbOf(&w, e, &cat, "chop_wood").?.consumes.energy);
    lose(&w, e, &cat, "hatchet"); // the verb leaves with its tool
    try testing.expect(verbOf(&w, e, &cat, "chop_wood") == null);
}

test "a good's modifiers move its verb: the net cuts fishing's energy and doubles every catch" {
    var cat = try fixture();
    defer cat.deinit();
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    const e = spawnAgent(&w);
    own(&w, e, &cat, "fish_net");
    const base = cat.action("fish").?;
    const v = verbOf(&w, e, &cat, "fish").?;
    try testing.expectApproxEqAbs(base.input.consumes.energy * 0.7, v.consumes.energy, 1e-5);
    try testing.expectEqual(base.input.consumes.hours, v.consumes.hours);
    try testing.expectApproxEqAbs(base.output.food.?.scale() * 2.0, v.output.food.?.scale(), 1e-5);
    try testing.expectEqual(base.output.food.?.kind(), v.output.food.?.kind()); // the shape is kept
}

test "fifty rod → net → sell → sell cycles leave the fishing terms bit-exact" {
    var cat = try fixture();
    defer cat.deinit();
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    const e = spawnAgent(&w);
    own(&w, e, &cat, "fish_rod");
    const rod = verbOf(&w, e, &cat, "fish").?;
    own(&w, e, &cat, "fish_net");
    try testing.expect(verbOf(&w, e, &cat, "fish").?.output.food.?.scale() != rod.output.food.?.scale());
    lose(&w, e, &cat, "fish_net");
    lose(&w, e, &cat, "fish_rod");
    try testing.expect(verbOf(&w, e, &cat, "fish") == null);
    var i: usize = 0;
    while (i < 50) : (i += 1) {
        own(&w, e, &cat, "fish_rod");
        own(&w, e, &cat, "fish_net");
        lose(&w, e, &cat, "fish_net");
        lose(&w, e, &cat, "fish_rod");
    }
    own(&w, e, &cat, "fish_rod");
    const after = verbOf(&w, e, &cat, "fish").?;
    try expectTerms(&rod, &after);
}

test "the body and larder: ceilings fill on the way up and clamp on the way down" {
    var cat = try fixture();
    defer cat.deinit();
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    const e = spawnAgent(&w);
    w.get(e, comp.Vigor).?.v = 8;
    own(&w, e, &cat, "leaf_bed"); // max 11, v 9
    own(&w, e, &cat, "rope_bag"); // max 12, v 10
    try testing.expectEqual(@as(f32, 12), w.get(e, comp.Vigor).?.max);
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v);
    w.get(e, comp.Vigor).?.v = 12;
    lose(&w, e, &cat, "rope_bag"); // max 11, v clamped to 11
    try testing.expectEqual(@as(f32, 11), w.get(e, comp.Vigor).?.v);
    lose(&w, e, &cat, "leaf_bed"); // max 10, v clamped to 10
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.max);
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v);

    // The cookpot slows decay, the root cellar halves spoilage: the two multiply.
    own(&w, e, &cat, "cookpot");
    own(&w, e, &cat, "root_cellar");
    try testing.expectApproxEqAbs(@as(f32, 0.1 * 0.85 * 0.5), w.get(e, comp.InventoryFood).?.spoils, 1e-7);
    lose(&w, e, &cat, "root_cellar");
    lose(&w, e, &cat, "cookpot");
    try testing.expectApproxEqAbs(@as(f32, 0.1), w.get(e, comp.InventoryFood).?.spoils, 1e-7);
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

test "a gate passes on one unit of a good, a held verb or a researched technology" {
    var cat = try roster.load(testing.allocator, .{
        .actions =
        \\.{
        \\    .{ .id = "fish", .name = "Fish", .input = .{ .consumes = .{ .energy = 1.0 }, .requires = .{ .any = .{ "rod", "net" } } } },
        \\    .{ .id = "smoke", .name = "Smoke", .input = .{ .consumes = .{ .energy = 1.0 }, .requires = .{ .all = .{ "fish", "rack" } } } },
        \\    .{ .id = "cure", .name = "Cure", .input = .{ .consumes = .{ .energy = 1.0 }, .requires = .{ .all = .{ "rack", "salting" } } } },
        \\    .{ .id = "idle", .name = "Idle", .input = .{ .consumes = .{ .energy = 1.0 } } },
        \\}
        ,
        .goods =
        \\.{
        \\    .{ .id = "rod", .name = "Rod" },
        \\    .{ .id = "net", .name = "Net" },
        \\    .{ .id = "rack", .name = "Rack" },
        \\}
        ,
        .technologies =
        \\.{ .{ .id = "salting", .name = "Salting", .coord = .{ .q = 1, .r = 0 }, .cost = .{ .food = 1.0 } } }
        ,
    }, null);
    defer cat.deinit();
    var h = Holdings{};
    const fish = cat.actionIndex("fish").?;
    const smoke = cat.actionIndex("smoke").?;
    try testing.expect(!held(&cat, h, fish));
    h.goods.amount[cat.goodIndex("net").?] = 2; // any one of the list; a second unit is stock
    try testing.expect(held(&cat, h, fish));
    try testing.expect(!held(&cat, h, smoke)); // no rack yet
    h.goods.amount[cat.goodIndex("rack").?] = 1;
    try testing.expect(held(&cat, h, smoke)); // the verb gate passes through the fish
    h.goods.amount[cat.goodIndex("net").?] = 0;
    try testing.expect(!held(&cat, h, smoke));
    try testing.expectEqualStrings("fish", firstUnmet(&cat, h, &cat.actions[smoke].input.requires).?);
    // A verb with no gate is everyone's.
    try testing.expect(held(&cat, h, cat.actionIndex("idle").?));
    // A technology passes once researched; it stands in the way before a good does.
    const cure = cat.actionIndex("cure").?;
    h.goods.amount[cat.goodIndex("rack").?] = 0;
    try testing.expectEqualStrings("salting", firstUnmet(&cat, h, &cat.actions[cure].input.requires).?);
    try testing.expect(!techMet(&cat, h, &cat.actions[cure].input.requires));
    var board = comp.Research{};
    board.state[cat.techIndex("salting").?] = .researched;
    var h2 = Holdings{ .goods = h.goods, .research = &board };
    try testing.expectEqualStrings("rack", firstUnmet(&cat, h2, &cat.actions[cure].input.requires).?);
    h2.goods.amount[cat.goodIndex("rack").?] = 1;
    try testing.expect(held(&cat, h2, cure));
}

// —— difficulty ——

test "difficulty scales a verb's energy and resources by its cost and its yields by its yield; never the hours" {
    var cat = try fixture();
    defer cat.deinit();
    const none = stacks.Held{};
    const fish = cat.actionIndex("fish").?;
    const rec = cat.actions[fish];
    // As authored: 3e, 6h, 0.2ma for a Poisson 4.5 of food.
    try testing.expectEqual(@as(f32, 3), rec.input.consumes.energy);
    try testing.expectEqual(@as(f32, 0.2), rec.input.consumes.biomass);
    try testing.expectEqual(@as(f32, 4.5), rec.output.food.?.scale());

    const Want = struct { d: Difficulty, energy: f32, biomass: f32, food: f32 };
    for ([_]Want{
        .{ .d = .abundant, .energy = 2.4, .biomass = 0.2, .food = 5.625 },
        .{ .d = .harsh, .energy = 3.8, .biomass = 0.3, .food = 3.6 }, // 3.75 and 0.25 round half away
        .{ .d = .barren, .energy = 4.5, .biomass = 0.3, .food = 2.925 },
    }) |want| {
        const v = terms(&cat, &none, null, fish, want.d);
        try testing.expectEqual(want.energy, v.consumes.energy);
        try testing.expectEqual(want.biomass, v.consumes.biomass);
        try testing.expectEqual(rec.input.consumes.hours, v.consumes.hours); // time is not a cost
        try testing.expectApproxEqAbs(want.food, v.output.food.?.scale(), 1e-5);
        try testing.expectEqual(dist.Kind.poisson, v.output.food.?.kind()); // the shape is kept
        try testing.expectEqual(@as(f32, 0), v.consumes.food); // an absent cost stays absent
        try testing.expect(v.output.biomass == null); // an absent yield stays absent
    }
}

test "difficulty scales a build's price to whole units; never its hours" {
    var cat = try fixture();
    defer cat.deinit();
    const cellar = cat.buildingIndex("root_cellar").?;
    const rec = cat.buildings[cellar];
    try testing.expectEqual(@as(f32, 10), rec.input.consumes.energy);
    try testing.expectEqual(@as(f32, 10), rec.input.consumes.biomass);
    const Want = struct { d: Difficulty, energy: f32, biomass: f32 };
    for ([_]Want{
        .{ .d = .abundant, .energy = 8, .biomass = 8 },
        .{ .d = .harsh, .energy = 13, .biomass = 13 }, // 12.5 rounds half away
        .{ .d = .barren, .energy = 15, .biomass = 15 },
    }) |want| {
        const p = price(&cat, cellar, want.d);
        try testing.expectEqual(want.energy, p.energy);
        try testing.expectEqual(want.biomass, p.biomass);
        try testing.expectEqual(rec.input.consumes.hours, p.hours);
    }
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

test "a scaled cost rounds to its step, half away from zero, and a nonzero cost never rounds to nothing" {
    // Temperate is identity, even off the step.
    try testing.expectEqual(@as(f32, 0.25), Difficulty.temperate.costOf(0.25, .tenth));
    try testing.expectEqual(@as(f32, 0.25), Difficulty.temperate.costOf(0.25, .whole));
    try testing.expectEqual(@as(f32, 5.5), Difficulty.temperate.yieldOf(5.5));
    // To the tenth: 1.7 × 0.8 = 1.36 → 1.4; × 1.5 = 2.55 → 2.6.
    try testing.expectEqual(@as(f32, 1.4), Difficulty.abundant.costOf(1.7, .tenth));
    try testing.expectEqual(@as(f32, 2.6), Difficulty.barren.costOf(1.7, .tenth));
    try testing.expectEqual(@as(f32, 0.2), Difficulty.abundant.costOf(0.2, .tenth)); // 0.16
    try testing.expectEqual(@as(f32, 0.3), Difficulty.barren.costOf(0.2, .tenth));
    // To the whole: 14 × 1.25 = 17.5 → 18; 3 × 0.8 = 2.4 → 2.
    try testing.expectEqual(@as(f32, 18), Difficulty.harsh.costOf(14, .whole));
    try testing.expectEqual(@as(f32, 2), Difficulty.abundant.costOf(3, .whole));
    // Never below one step, and nothing stays nothing.
    try testing.expectEqual(@as(f32, 0.1), Difficulty.abundant.costOf(0.05, .tenth));
    try testing.expectEqual(@as(f32, 1), Difficulty.abundant.costOf(1, .whole));
    try testing.expectEqual(@as(f32, 0), Difficulty.barren.costOf(0, .whole));
    try testing.expectEqual(@as(f32, 0), Difficulty.barren.costOf(0, .tenth));
}
