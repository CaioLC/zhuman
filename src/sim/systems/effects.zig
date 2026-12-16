//! `effects` — the body and the larder settled on what an agent holds.
//!
//! The interpreter (`queries/effects.zig`) derives a verb's terms and a building's price, and
//! stores neither. The body and the larder are the exception to "derive, never store": their
//! components have other writers (the metabolism), so `apply` computes what the goods and the
//! buildings contribute (`effects.contribution`), diffs it against `comp.Granted`, and applies the
//! delta — raising the ceiling fills what it adds, lowering it only clamps.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../roster.zig");
const dist = @import("../kernel/dist.zig");
const stacks = @import("../queries/stacks.zig");
const stacks_sys = @import("./stacks.zig");
const effects = @import("../queries/effects.zig");
const Difficulty = @import("../res.zig").Difficulty;

const World = @import("../ecs.zig").World;
const Entity = @import("../ecs.zig").Entity;
const Catalog = roster.Catalog;
const Resource = roster.Resource;

/// Bring the body and the larder in line with what the owned goods now contribute. Called
/// after any change of ownership. The ceiling moves by the delta: a rise fills what it adds
/// (a first night in a real bed), a fall only clamps (a night's rest is kept) — the
/// asymmetry is the designed lifecycle. Quality moves by its delta; spoilage is rescaled.
pub fn apply(w: *World, e: Entity, cat: *const Catalog) void {
    const granted = w.get(e, comp.Granted) orelse return;
    const goods = stacks.of(w, e);
    const now = effects.contribution(cat, &goods, w.get(e, comp.Buildings));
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
        stacks_sys.put(w, cat, e, gi, @floatFromInt(by));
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

fn verbOf(w: *World, e: Entity, cat: *const Catalog, id: []const u8) ?effects.Verb {
    return effects.verb(cat, effects.holdingsOf(w, e).?, cat.actionIndex(id).?, .temperate);
}

/// What an agent can do and how its body stands: every Act I verb's terms, the vigor and the
/// larder.
const Snapshot = struct {
    verbs: [16]?effects.Verb = @splat(null),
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
            s.verbs[n] = effects.verb(cat, effects.holdingsOf(w, e).?, ai, .temperate);
            n += 1;
        }
        return s;
    }
};

/// Two verbs' terms, bit for bit: every amount they consume and every draw they yield.
fn expectTerms(a: *const effects.Verb, b: *const effects.Verb) !void {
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
    const h = effects.holdingsOf(&w, e).?;
    const forage = cat.action("forage").?;
    const v = verbOf(&w, e, &cat, "forage").?;
    try expectTerms(&.{ .consumes = forage.input.consumes, .output = forage.output }, &v);
    try testing.expect(effects.held(&cat, h, cat.actionIndex("scavenge").?));
    try testing.expect(!effects.held(&cat, h, cat.actionIndex("fish").?));
    try testing.expect(effects.held(&cat, .{ .goods = h.goods }, cat.actionIndex("forage").?)); // no gate: everyone's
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

test "a gate passes on one unit of a good or a held verb" {
    var cat = try roster.load(testing.allocator, .{
        .actions =
        \\.{
        \\    .{ .id = "fish", .name = "Fish", .input = .{ .consumes = .{ .energy = 1.0 }, .requires = .{ .any = .{ "rod", "net" } } } },
        \\    .{ .id = "smoke", .name = "Smoke", .input = .{ .consumes = .{ .energy = 1.0 }, .requires = .{ .all = .{ "fish", "rack" } } } },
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
    }, null);
    defer cat.deinit();
    var h = effects.Holdings{};
    const fish = cat.actionIndex("fish").?;
    const smoke = cat.actionIndex("smoke").?;
    try testing.expect(!effects.held(&cat, h, fish));
    h.goods.amount[cat.goodIndex("net").?] = 2; // any one of the list; a second unit is stock
    try testing.expect(effects.held(&cat, h, fish));
    try testing.expect(!effects.held(&cat, h, smoke)); // no rack yet
    h.goods.amount[cat.goodIndex("rack").?] = 1;
    try testing.expect(effects.held(&cat, h, smoke)); // the verb gate passes through the fish
    h.goods.amount[cat.goodIndex("net").?] = 0;
    try testing.expect(!effects.held(&cat, h, smoke));
    try testing.expectEqualStrings("fish", effects.firstUnmet(&cat, h, &cat.actions[smoke].input.requires).?);
    // A verb with no gate is everyone's.
    try testing.expect(effects.held(&cat, h, cat.actionIndex("idle").?));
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
        const v = effects.terms(&cat, &none, null, fish, want.d);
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
        const p = effects.price(&cat, cellar, want.d);
        try testing.expectEqual(want.energy, p.energy);
        try testing.expectEqual(want.biomass, p.biomass);
        try testing.expectEqual(rec.input.consumes.hours, p.hours);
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
