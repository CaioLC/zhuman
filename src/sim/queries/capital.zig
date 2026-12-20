//! The reads of capital (`systems/capital.zig` holds the build path and the doors of
//! ownership): where a build stands, and what an agent owns.
//!
//! A building is a good whose `.attr` sets `Building`, raised by the recipe whose output yields
//! it (`roster.raises`, `roster.raised_by`); that recipe holds its cost and its gates, so a build
//! is named by its raising recipe. A building no recipe raises (the Shack) stands for everyone.
//!
//! `quote` is the one gate calculation: the BUILD row reads its answer, a decider asks it for a
//! building it weighs, and `begin` asks it again at apply time. The gates beside the price are the
//! recipe's `any`/`all`, naming goods, buildings and recipes (`effects.gatesMet`, the verbs' own
//! gate reading). The affordability gates are asymmetric on purpose: energy is strict (vigor may
//! never reach zero), a stockpile may be spent to exactly zero.
//!
//! What an agent owns: a building's units (`buildingCount`, one standing per unit held), the
//! kinds raised (`buildingsOwned`), a good or a building by its tag (`owns`), the building that
//! ends an act (`ownsMilestone`); and the verb a good or a building opens (`opens`).

const std = @import("std");
const comp = @import("../components.zig");
const tags = @import("../tags.zig");
const roster = @import("../formats/roster.zig");
const text = @import("../kernel/text.zig");
const effects = @import("./effects.zig");
const ledger = @import("./ledger.zig");
const holdings = @import("./holdings.zig");
const ecs = @import("../ecs.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Tag = ecs.Tag;
const Difficulty = @import("../res.zig").Difficulty;
const Catalog = roster.Catalog;
const Recipe = roster.Recipe;
const Act = comp.Milestone.Act;

/// Why a build cannot begin right now, or `ready`: the standing a building's BUILD row shows.
/// The order is the precedence: an `any`/`all` gate that does not pass says "needs" before the
/// body.
pub const Standing = enum { ready, needs, busy, energy, short };

pub const Quote = struct {
    /// The recipe that raises the building, which holds its cost and its gates.
    recipe: *const Recipe,
    /// The building it raises.
    building: *const roster.GoodDef,
    /// The build cost at the run's difficulty (`effects.price`): what `begin` charges.
    price: roster.Cost,
    /// Units already raised. Owning some is no reason not to build more.
    count: u32,
    standing: Standing,
    /// How close the build cost is to affordable: the smallest held/needed over its stockpiles
    /// and its goods, 1 when it names none.
    reach: f32,

    pub fn ready(self: Quote) bool {
        return self.standing == .ready;
    }
};

/// The units of the building tagged `building` the agent holds: one stands per unit.
pub fn buildingCount(w: *const World, e: Entity, building: Tag) u32 {
    return @intFromFloat(@floor(holdings.amount(w, e, building)));
}

/// The quote for raising a building with recipe `r` at difficulty `d`, or null when `r` raises
/// no building, or `e` is no agent (no `comp.Holdings`) or has no body (no `Vigor`).
pub fn quote(w: *const World, e: Entity, cat: *const Catalog, d: Difficulty, r: *const Recipe) ?Quote {
    const building = roster.raises(cat, r) orelse return null;
    const h = holdings.tally(w, e) orelse return null;
    const vigor = w.get(e, comp.Vigor) orelse return null;
    var q = Quote{
        .recipe = r,
        .building = building,
        .price = effects.price(r, d),
        .count = buildingCount(w, e, roster.tag_of(building)),
        .standing = .ready,
        .reach = 1,
    };
    q.reach = reachOf(w, e, cat, &q.price);
    if (r.gates) |*g| if (effects.firstUnmet(cat, &h, g) != null) {
        q.standing = .needs;
        return q;
    };
    if (w.has(e, comp.Busy)) {
        q.standing = .busy;
    } else if (q.price.energy >= vigor.v) {
        q.standing = .energy;
    } else if (!ledger.affords(w, e, cat, &q.price, 1)) {
        q.standing = .short;
    }
    return q;
}

/// The smallest held/needed over `cost`'s stockpiles (each the total of the goods that count
/// toward it, `holdings.total`) and its item lines; 1 when it names none, and never above 1. The
/// energy is the body's and the hours the clock's.
fn reachOf(w: *const World, e: Entity, cat: *const Catalog, cost: *const roster.Cost) f32 {
    var r: f32 = 1;
    inline for (@typeInfo(roster.Cost).@"struct".field_names) |field| {
        if (comptime (@FieldType(roster.Cost, field) != f32 or std.mem.eql(u8, field, "energy") or std.mem.eql(u8, field, "hours"))) continue;
        const n = @field(cost, field);
        if (n > 0) r = @min(r, holdings.total(w, e, @field(comp, text.pascal(field))) / n);
    }
    for (cost.items) |it| {
        const g = roster.find_good_named(cat, it.name) orelse continue;
        if (it.n > 0) r = @min(r, holdings.amount(w, e, roster.tag_of(g)) / it.n);
    }
    return r;
}

/// Whether the building recipe `r` raises is one of act `act`'s listed for this agent: raised
/// rather than standing, of the act (`roster.act_of_recipe`), not a milestone, and every gate
/// passing (`effects.gatesMet`). A building whose gate fails is absent from Act I's BUILD shelf,
/// and `track_reach` announces a building only once it is listed.
pub fn listed(w: *const World, e: Entity, cat: *const Catalog, r: *const Recipe, act: Act) bool {
    const building = roster.raises(cat, r) orelse return false;
    if (building.component(comp.Milestone) != null or roster.act_of_recipe(cat, r) != act) return false;
    return gatesMet(w, e, cat, r);
}

/// Whether recipe `r`'s `any` and `all` gates pass for this agent: a good held, a building
/// standing, a recipe held. No gate passes for an entity that is no agent, unless `r` has none.
pub fn gatesMet(w: *const World, e: Entity, cat: *const Catalog, r: *const Recipe) bool {
    return firstUnmetGate(w, e, cat, r) == null;
}

/// The name of the first `any`/`all` gate entry that stands in the way of recipe `r`, or null
/// when they pass (`effects.firstUnmet`). For an entity that is no agent, the first entry.
pub fn firstUnmetGate(w: *const World, e: Entity, cat: *const Catalog, r: *const Recipe) ?[]const u8 {
    const g = r.gates orelse return null;
    const h = holdings.tally(w, e) orelse return if (g.any.len > 0) g.any[0] else if (g.all.len > 0) g.all[0] else null;
    return effects.firstUnmet(cat, &h, &g);
}

/// How many building **kinds** the agent has raised: two root cellars are one. A building no
/// recipe raises stands without a build and is not one raised.
pub fn buildingsOwned(w: *const World, e: Entity, cat: *const Catalog) u32 {
    var n: u32 = 0;
    for (cat.goods) |*g| {
        if (!g.tag(tags.Building) or roster.raised_by(cat, g.name) == null) continue;
        if (buildingCount(w, e, roster.tag_of(g)) > 0) n += 1;
    }
    return n;
}

/// Whether agent `e` owns the good or the building tagged `good`: a good held, or a building
/// standing, which one no recipe raises always does (`holdings.Tally.holds`). An entity that is no
/// agent owns nothing.
pub fn owns(w: *const World, e: Entity, cat: *const Catalog, good: Tag) bool {
    if (!w.has(e, comp.Holdings)) return false;
    if (roster.find_good_named(cat, @tagName(good))) |g| {
        if (g.tag(tags.Building) and roster.raised_by(cat, g.name) == null) return true;
    }
    return holdings.amount(w, e, good) > 0;
}

/// Whether the agent owns a building that ends act `act` (`comp.Milestone`): what the curtain
/// routes on.
pub fn ownsMilestone(w: *const World, e: Entity, cat: *const Catalog, act: Act) bool {
    for (cat.goods) |*g| {
        const m = g.component(comp.Milestone) orelse continue;
        if (m.v == act and buildingCount(w, e, roster.tag_of(g)) > 0) return true;
    }
    return false;
}

/// The first verb whose gate names the good or the building tagged `good`, if one does: the verb
/// owning it opens. A recipe that raises a building, or one a generator runs, is no verb.
pub fn opens(cat: *const Catalog, good: Tag) ?*const Recipe {
    const name = @tagName(good);
    for (cat.recipes) |*r| {
        if (roster.raises(cat, r) != null or roster.generator_of(cat, r.id) != null) continue;
        const g = r.gates orelse continue;
        for ([_][]const []const u8{ g.any, g.all }) |list| for (list) |gate| {
            if (std.mem.eql(u8, gate, name)) return r;
        };
    }
    return null;
}

// ============================ Tests ==========================================

const testing = std.testing;
const stacks_sys = @import("../systems/stacks.zig");

fn shipped() !Catalog {
    return roster.load(testing.allocator, roster.shipped, null);
}

fn spawn_agent(w: *World) Entity {
    return w.spawn(.{ comp.Vigor{ .v = 20, .max = 20 }, comp.Holdings{} });
}

test "a build is quoted by the recipe that raises it: needs, short, energy, busy and ready" {
    var cat = try shipped();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = spawn_agent(&w);
    const cellar = roster.find_recipe(&cat, "make_root_cellar").?;
    try testing.expect(quote(&w, e, &cat, .temperate, roster.find_recipe(&cat, "forage").?) == null); // raises nothing

    var q = quote(&w, e, &cat, .temperate, cellar).?;
    try testing.expectEqualStrings("RootCellar", q.building.name);
    try testing.expectEqual(Standing.needs, q.standing); // no shovel
    try testing.expectEqualStrings("Shovel", firstUnmetGate(&w, e, &cat, cellar).?);
    try testing.expectEqual(@as(f32, 0), q.reach); // no materials

    stacks_sys.set(&w, &cat, e, .Shovel, 1);
    q = quote(&w, e, &cat, .temperate, cellar).?;
    try testing.expectEqual(Standing.short, q.standing);
    stacks_sys.set(&w, &cat, e, .Wood, cellar.cost.biomass / 2);
    try testing.expectApproxEqAbs(@as(f32, 0.5), quote(&w, e, &cat, .temperate, cellar).?.reach, 1e-5);
    stacks_sys.set(&w, &cat, e, .Wood, cellar.cost.biomass); // exactly the price: spendable to 0
    q = quote(&w, e, &cat, .temperate, cellar).?;
    try testing.expect(q.ready());
    try testing.expectEqual(@as(f32, 1), q.reach);
    try testing.expectEqual(@as(u32, 0), q.count);

    w.get(e, comp.Vigor).?.v = cellar.cost.energy; // exactly the energy: strict
    try testing.expectEqual(Standing.energy, quote(&w, e, &cat, .temperate, cellar).?.standing);
    w.get(e, comp.Vigor).?.v = 20;
    w.add(e, comp.Busy{ .doing = .{ .build = roster.id_of(cellar) }, .total = 1, .remaining = 1, .quality = 1 });
    try testing.expectEqual(Standing.busy, quote(&w, e, &cat, .temperate, cellar).?.standing);
}

test "owning a building is holding its tag; the Shack stands for everyone and is no kind raised" {
    var cat = try shipped();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = spawn_agent(&w);
    const stranger = w.spawn(.{comp.Vigor{}});
    try testing.expect(owns(&w, e, &cat, .Shack));
    try testing.expect(!owns(&w, stranger, &cat, .Shack)); // no agent
    try testing.expect(!owns(&w, e, &cat, .RootCellar));
    try testing.expectEqual(@as(u32, 0), buildingsOwned(&w, e, &cat));

    stacks_sys.set(&w, &cat, e, .RootCellar, 2);
    stacks_sys.set(&w, &cat, e, .FarmBed, 1);
    stacks_sys.set(&w, &cat, e, .Wood, 5); // a good, not a building
    try testing.expect(owns(&w, e, &cat, .RootCellar));
    try testing.expect(owns(&w, e, &cat, .Wood));
    try testing.expectEqual(@as(u32, 2), buildingCount(&w, e, .RootCellar));
    try testing.expectEqual(@as(u32, 2), buildingsOwned(&w, e, &cat)); // kinds, not units
    try testing.expectEqual(@as(u32, 2), quote(&w, e, &cat, .temperate, roster.find_recipe(&cat, "make_root_cellar").?).?.count);
}

test "the shelter ends Act I and is never listed; a gated building is listed once its gate passes" {
    var cat = try shipped();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = spawn_agent(&w);
    const shelter = roster.find_recipe(&cat, "make_shelter").?;
    const cellar = roster.find_recipe(&cat, "make_root_cellar").?;
    try testing.expect(!listed(&w, e, &cat, shelter, .act_one)); // a milestone
    try testing.expect(!listed(&w, e, &cat, cellar, .act_one)); // no shovel
    try testing.expect(listed(&w, e, &cat, roster.find_recipe(&cat, "make_farm_bed").?, .act_one)); // no gate
    try testing.expect(!listed(&w, e, &cat, roster.find_recipe(&cat, "make_farm_bed").?, .act_two));
    stacks_sys.set(&w, &cat, e, .Shovel, 1);
    try testing.expect(listed(&w, e, &cat, cellar, .act_one));

    try testing.expect(!ownsMilestone(&w, e, &cat, .act_one));
    stacks_sys.set(&w, &cat, e, .Shelter, 1);
    try testing.expect(ownsMilestone(&w, e, &cat, .act_one));
    try testing.expect(!ownsMilestone(&w, e, &cat, .act_two));
}

test "a good opens the first verb whose gate names it; a building's recipe is no verb" {
    var cat = try shipped();
    defer cat.deinit();
    try testing.expectEqualStrings("go_fish", opens(&cat, .FishingRod).?.id);
    try testing.expectEqualStrings("burn_charcoal", opens(&cat, .Firepit).?.id);
    try testing.expect(opens(&cat, .RopeBag) == null); // only the shelter's recipe names it
    try testing.expect(opens(&cat, .Berries) == null);
}
