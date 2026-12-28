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
const tags = @import("../tags.zig");
const roster = @import("../formats/roster.zig");
const holdings = @import("./holdings.zig");
const Difficulty = @import("../res.zig").Difficulty;

const World = @import("../ecs.zig").World;
const Entity = @import("../ecs.zig").Entity;
const Catalog = roster.Catalog;
const Recipe = roster.Recipe;
const Tally = holdings.Tally;

/// A verb's terms for one agent: its recipe's cost and output at the run's difficulty. The gates
/// are the recipe's own.
pub const Verb = struct {
    cost: roster.Cost,
    output: roster.Output,
    /// The multiplier on the scale of every draw in `output`: the difficulty's yield.
    yield: f32 = 1,
};

/// Whether one gate entry passes: a good or a building the agent has (`Tally.holds`), or a recipe
/// it holds. A name the catalog lacks never passes.
pub fn gatePasses(cat: *const Catalog, h: *const Tally, id: []const u8) bool {
    if (roster.find_good_named(cat, id)) |g| return h.holds(cat, g);
    if (roster.find_recipe(cat, id)) |r| return held(cat, h, r);
    return false;
}

fn anyPasses(cat: *const Catalog, h: *const Tally, ids: []const []const u8) bool {
    for (ids) |id| if (gatePasses(cat, h, id)) return true;
    return false;
}

/// The first gate entry of `gates` that stands in the way, or null when every gate passes:
/// `any`'s first entry when none of it passes, else the first of `all` that does not.
pub fn firstUnmet(cat: *const Catalog, h: *const Tally, gates: *const roster.Gates) ?[]const u8 {
    if (gates.any.len > 0 and !anyPasses(cat, h, gates.any)) return gates.any[0];
    for (gates.all) |id| if (!gatePasses(cat, h, id)) return id;
    return null;
}

/// Whether every gate of `gates` passes.
pub fn gatesMet(cat: *const Catalog, h: *const Tally, gates: *const roster.Gates) bool {
    return firstUnmet(cat, h, gates) == null;
}

/// Whether the agent holds verb `r`: every gate passing, so a verb with no gate is everyone's. A
/// recipe a generator runs, and one that raises a building, is no labor and is never held: the
/// first runs on its generator (`systems/generators.zig`), the second is built (`capital`). The
/// recursion through recipe gates ends because no recipe's gates lead back to it, which the load
/// checks (`roster.Catalog.check`).
pub fn held(cat: *const Catalog, h: *const Tally, r: *const Recipe) bool {
    if (roster.generator_of(cat, r.id) != null or roster.raises(cat, r) != null) return false;
    const gates = r.gates orelse return true;
    return gatesMet(cat, h, &gates);
}

/// The terms of verb `r` for an agent with holdings `h` at difficulty `d`, or null if not held.
pub fn verb(cat: *const Catalog, h: *const Tally, r: *const Recipe, d: Difficulty) ?Verb {
    if (!held(cat, h, r)) return null;
    return terms(r, d);
}

/// `r`'s terms at difficulty `d`, without asking whether the agent holds it: its cost with the
/// energy and the resources scaled to the tenth (`harden`), and its output with the yield.
pub fn terms(r: *const Recipe, d: Difficulty) Verb {
    var v = Verb{ .cost = r.cost, .output = r.output, .yield = d.yield() };
    harden(&v.cost, d, .tenth);
    return v;
}

/// The cost of raising a building with recipe `r` at difficulty `d`: its energy and every
/// resource scaled to whole units (`harden`), the hours as authored. Every reader of a build's
/// price reads it here: the quote, the begin, a cancel's refund, the BUILD rows.
pub fn price(r: *const Recipe, d: Difficulty) roster.Cost {
    var c = r.cost;
    harden(&c, d, .whole);
    return c;
}

/// Scale what `c` spends by difficulty `d`'s cost, rounded to `step` (`Difficulty.costOf`): the
/// energy and every stockpile (`food`, `biomass` …). The hours are time, not something spent, and
/// an item is spent whole. Temperate changes nothing.
fn harden(c: *roster.Cost, d: Difficulty, step: Difficulty.Step) void {
    if (d == .temperate) return;
    inline for (@typeInfo(roster.Cost).@"struct".field_names) |field| {
        if (comptime (@FieldType(roster.Cost, field) != f32 or std.mem.eql(u8, field, "hours"))) continue;
        @field(c, field) = d.costOf(@field(c, field), step);
    }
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
