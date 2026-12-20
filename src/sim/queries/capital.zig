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
const roster = @import("../roster.zig");
const effects = @import("./effects.zig");
const ledger = @import("./ledger.zig");
const stacks = @import("./stacks.zig");
const res_mod = @import("../res.zig");
const ecs = @import("../ecs.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Resources = res_mod.Resources;
const Difficulty = res_mod.Difficulty;
const Catalog = roster.Catalog;

/// Why a build cannot begin right now, or `ready`: the standing a building's BUILD row shows.
/// The order is the precedence: an `any`/`all` gate that does not pass says "needs",
/// standing conditions before the body.
pub const Standing = enum { ready, needs, unlock, busy, energy, short };

pub const Quote = struct {
    bi: u16,
    rec: *const roster.Building,
    /// The build cost at the run's difficulty (`effects.price`): what `begin` charges.
    price: roster.Consumes,
    /// Units already raised. Owning some is no reason not to build more.
    count: u32,
    standing: Standing,
    /// The first unpayable resource of the build cost when `standing == .short`; null when what
    /// falls short is a good.
    short: ?roster.Resource = null,
    /// How close the build cost is to affordable: the smallest held/needed over its
    /// resources, 1 when it names none.
    reach: f32,

    pub fn ready(self: Quote) bool {
        return self.standing == .ready;
    }
};

/// The count of building `bi` the agent has raised.
pub fn buildingCount(w: *const World, e: Entity, bi: u16) u32 {
    const b = w.get(e, comp.Buildings) orelse return 0;
    return b.count[bi];
}

/// The quote for building `bi` at difficulty `d`, or null when it stands without a build (it
/// costs nothing) or the agent has no holdings.
pub fn quote(w: *const World, e: Entity, cat: *const Catalog, d: Difficulty, bi: u16) ?Quote {
    const rec = &cat.buildings[bi];
    if (rec.stands()) return null;
    const h = effects.holdingsOf(w, e) orelse return null;
    const vigor = w.get(e, comp.Vigor) orelse return null;
    var q = Quote{ .bi = bi, .rec = rec, .price = effects.price(cat, bi, d), .count = buildingCount(w, e, bi), .standing = .ready, .reach = 1 };
    const req = &q.price;
    q.reach = reachOf(w, e, req);
    if (effects.firstUnmet(cat, h, &rec.input.requires) != null) {
        q.standing = .needs;
    } else if (!unlockMet(w, e, cat, bi)) {
        q.standing = .unlock;
    } else if (w.has(e, comp.Busy)) {
        q.standing = .busy;
    } else if (req.energy >= vigor.v) {
        q.standing = .energy;
    } else if (ledger.short(w, e, req, 1)) |r| {
        q.standing = .short;
        q.short = r;
    } else if (ledger.shortGood(w, e, cat, req, 1) != null) {
        q.standing = .short;
    }
    return q;
}

fn reachOf(w: *const World, e: Entity, req: *const roster.Consumes) f32 {
    var r: f32 = 1;
    for (std.enums.values(roster.Resource)) |res| {
        const n = req.get(res);
        if (n <= 0) continue;
        r = @min(r, ledger.balance(w, e, res) / n);
    }
    return r;
}

/// Whether building `bi` is one of act `act`'s listed for this agent: built rather than
/// standing, of the act, not its milestone, and every gate passing (`effects.gatesMet`). A
/// building whose gate fails is absent from Act I's BUILD shelf, and `track_reach` announces a
/// building only once it is listed.
pub fn listed(w: *const World, e: Entity, cat: *const Catalog, bi: u16, act: u8) bool {
    const rec = &cat.buildings[bi];
    if (rec.stands() or rec.milestone != null or cat.buildingAct(bi) != act) return false;
    const h = effects.holdingsOf(w, e) orelse return false;
    return effects.gatesMet(cat, h, &rec.input.requires);
}

/// Whether a building's `any` and `all` gates pass for this agent: a good held, a building
/// standing, a verb held.
pub fn gatesMet(w: *const World, e: Entity, cat: *const Catalog, bi: u16) bool {
    return firstUnmetGate(w, e, cat, bi) == null;
}

/// The id of the first `any`/`all` gate entry that stands in the way of building `bi`, or null
/// when they pass (`effects.firstUnmet`).
pub fn firstUnmetGate(w: *const World, e: Entity, cat: *const Catalog, bi: u16) ?[]const u8 {
    const req = &cat.buildings[bi].input.requires;
    const h = effects.holdingsOf(w, e) orelse return if (req.any.len > 0) req.any[0] else if (req.all.len > 0) req.all[0] else null;
    return effects.firstUnmet(cat, h, req);
}

/// Whether the builder meets the building's standing conditions. No `unlock` means none.
pub fn unlockMet(w: *const World, e: Entity, cat: *const Catalog, bi: u16) bool {
    const u = cat.buildings[bi].unlock orelse return true;
    const vigor = w.get(e, comp.Vigor) orelse return false;
    if (vigor.v < u.vigor_abs) return false; // absolute current vigor, not a fraction
    if (ledger.balance(w, e, .food) < u.food) return false;
    return buildingsOwned(w, e, cat) >= u.buildings;
}

/// How many building **kinds** the agent has raised: two root cellars are one. A building no
/// recipe raises stands without a build and is not one raised.
pub fn buildingsOwned(w: *const World, e: Entity, cat: *const Catalog) u32 {
    const b = w.get(e, comp.Buildings) orelse return 0;
    var n: u32 = 0;
    for (cat.buildings, 0..) |rec, bi| {
        if (!rec.stands() and b.count[bi] > 0) n += 1;
    }
    return n;
}

/// Whether the agent owns `id`: a good held, or a building standing.
pub fn owns(w: *const World, e: Entity, cat: *const Catalog, id: []const u8) bool {
    if (cat.goodIndex(id)) |gi| return stacks.amount(w, e, gi) > 0;
    const bi = cat.buildingIndex(id) orelse return false;
    return effects.standing(cat, w.get(e, comp.Buildings), bi);
}

/// Whether the agent owns the building that ends `m` — what the curtain routes on.
pub fn ownsMilestone(w: *const World, e: Entity, cat: *const Catalog, m: comp.Milestone.Act) bool {
    const b = w.get(e, comp.Buildings) orelse return false;
    for (cat.buildings, 0..) |rec, bi| {
        if (rec.milestone == m and b.count[bi] > 0) return true;
    }
    return false;
}

/// How many humans the agent's buildings house.
pub fn capacity(w: *const World, e: Entity, cat: *const Catalog) u32 {
    const b = w.get(e, comp.Buildings) orelse return 0;
    var n: u32 = 0;
    for (cat.buildings, 0..) |rec, bi| {
        if (b.count[bi] > 0) n += rec.capacity;
    }
    return n;
}

/// The first verb whose gate names `id`, a good or a building, if one does: the verb owning it
/// opens.
pub fn opens(cat: *const Catalog, id: []const u8) ?u16 {
    for (cat.actions, 0..) |a, i| {
        for ([_][]const []const u8{ a.input.requires.any, a.input.requires.all }) |list| for (list) |gate| {
            if (std.mem.eql(u8, gate, id)) return @intCast(i);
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
