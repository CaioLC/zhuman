//! Capital: the build path over the authored roster's buildings, and what owning a good or a
//! building does.
//!
//! A building is a record in `assets/roster/buildings.zon` (`roster.zig`); an agent owns it as
//! a count on `comp.Buildings`, and a building that costs nothing stands without one. A good is
//! a record in `assets/roster/goods.zon`, held as a stack (`rules/stacks.zig`): a verb's yield
//! makes it, a trade moves it. Every change of ownership *settles* the body and larder
//! (`effects.apply`). What a good or a building does to a **verb** is never stored —
//! `effects.verb` derives it. `quote` is the one gate calculation: the `quotes` system writes its
//! answer onto `comp.Quotes` for the BUILD row and a decider, and `begin` asks it again at
//! apply time.
//!
//! Gates beside the price. A building's `input.requires` lists goods, buildings, verbs and
//! technologies in `any`/`all` (`effects.gatesMet`, the verbs' own gate reading). `unlock` —
//! standing conditions, read at `begin` and not again, so a dip mid-build doesn't stop work
//! already paid for. The affordability gates are asymmetric on purpose: energy is strict
//! (vigor may never reach zero), a resource may be spent to exactly zero.
//!
//! Every building and good carries a count, and owning one is no reason you can't make
//! another. **Only the first unit carries the effect**: a second pair of sandals is stock, not
//! a deeper discount, so the effect lands on the way in from absent and leaves with the last
//! unit; losing a spare keeps it.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../data/roster.zig");
const effects = @import("./effects.zig");
const ledger = @import("./ledger.zig");
const actions = @import("./actions.zig");
const migration = @import("../data/migration.zig");
const ecs = @import("../ecs.zig");
const res_mod = @import("../res.zig");
const world = @import("../ecs.zig");
const events = @import("../events.zig");
const condition = @import("./condition.zig");
const stacks = @import("./stacks.zig");

const World = world.World;
const Entity = world.Entity;
const Resources = res_mod.Resources;
const Difficulty = res_mod.Difficulty;
const Catalog = roster.Catalog;
const Reason = events.Refused.Reason;

// --- the quote ---------------------------------------------------------------------------

/// Why a build cannot begin right now, or `ready`: the standing `comp.Quotes` carries per
/// building. The order is the precedence: a technology not yet researched says "tech" before
/// anything else, then an `any`/`all` gate that does not pass "needs", standing conditions
/// before the body.
pub const Standing = comp.Quotes.BuildStanding;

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
    if (effects.firstUnmet(cat, h, &rec.input.requires)) |gate| {
        q.standing = if (cat.techIndex(gate) != null) .tech else .needs;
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

/// Whether every technology a building's gates name is researched for this agent. None named
/// means yes; an agent without a board has researched nothing.
pub fn techMet(w: *const World, e: Entity, cat: *const Catalog, bi: u16) bool {
    const h = effects.holdingsOf(w, e) orelse return false;
    return effects.techMet(cat, h, &cat.buildings[bi].input.requires);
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
/// standing, a verb held, a technology researched.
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

/// How many building **kinds** the agent has raised — two root cellars are one. A building that
/// stands without a build is not one raised.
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
pub fn ownsMilestone(w: *const World, e: Entity, cat: *const Catalog, m: roster.Milestone) bool {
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

// --- build / acquire / release ------------------------------------------------------------

/// Begin building `bi`: pay the energy, the resources and the goods upfront and start the work
/// — the building, and whatever it does, arrives only when `finish` resolves,
/// `input.consumes.hours` later. Emits `WorkBegun` and returns null; when the quote is not ready
/// it changes nothing and returns why. Dying mid-build loses the work.
pub fn begin(w: *World, e: Entity, res: *Resources, bi: u16) ?Reason {
    const cat = &res.catalog;
    if (bi >= cat.buildings.len) return .unavailable;
    const q = quote(w, e, cat, res.sim.difficulty, bi) orelse return .unavailable;
    if (!q.ready()) return switch (q.standing) {
        .ready => unreachable,
        inline else => |t| @field(Reason, @tagName(t)),
    };
    const price = &q.price;
    const vigor = w.get(e, comp.Vigor).?;
    vigor.v -= price.energy;
    // The band the toll moves is the build's, not the metabolism's (`rules/condition`).
    const crossing = if (w.get(e, comp.Condition)) |c| condition.refresh(&res.config, vigor, c) else null;
    ledger.pay(w, e, cat, price, 1);
    _ = res.events.writer(events.WorkBegun).push(.{
        .agent = e,
        .doing = .{ .build = bi },
        .weary = condition.wearied(crossing),
        .energy = price.energy,
        .paid = ledger.receiptOf(cat, price, 1),
        .act = migration.actOf(w, e),
    });
    const total = res_mod.hours_to_secs(price.hours, res.config.secs_per_day);
    // quality is a labor concept — a build either completes or it doesn't, so lock 1.
    w.add(e, comp.Busy{ .doing = .{ .build = bi }, .total = total, .remaining = total, .quality = 1 });
    return null;
}

fn ensureBuildings(w: *World, e: Entity) *comp.Buildings {
    if (w.get(e, comp.Buildings)) |b| return b;
    w.add(e, comp.Buildings{});
    return w.get(e, comp.Buildings).?;
}

/// Completion of a build: own one more unit, settle its effect if this is the first (a repeat
/// build is stock, not a second effect), and emit `WorkDone` with the unit as its receipt and
/// the count now owned, then `GoodsChanged`. Called by `systems.resolve_busy`.
pub fn finish(w: *World, e: Entity, res: *Resources, bi: u16) void {
    const cat = &res.catalog;
    const b = ensureBuildings(w, e);
    const was = b.count[bi];
    b.count[bi] += 1;
    const owned = b.count[bi];
    if (was == 0) {
        settle(w, e, cat);
        ensureIfGenerating(w, e, cat);
    }
    var receipt = ledger.Receipt{};
    receipt.add(.{ .building = bi }, 1);
    _ = res.events.writer(events.WorkDone).push(.{
        .agent = e,
        .doing = .{ .build = bi },
        .receipt = receipt,
        .owned = owned,
        .act = migration.actOf(w, e),
    });
    _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// Own `units` more of a good that arrived without a verb (a trade). The effect lands once, on
/// the way in from absent. Emits `GoodsChanged`; the trade states its own outcome.
pub fn acquire(w: *World, e: Entity, res: *Resources, gi: u16, units: u32) void {
    if (!w.has(e, comp.Granted)) return;
    const was = stacks.amount(w, e, gi);
    stacks.put(w, &res.catalog, e, gi, @floatFromInt(units));
    if (was == 0 and units > 0) {
        settle(w, e, &res.catalog);
        ensureIfGenerating(w, e, &res.catalog);
    }
    if (units > 0) _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// After a verb's yield or a payment moved goods: settle the body and larder, give the agent
/// generator state if a good opened a generator, and emit `GoodsChanged`.
pub fn goodsMoved(w: *World, e: Entity, res: *Resources) void {
    settle(w, e, &res.catalog);
    ensureIfGenerating(w, e, &res.catalog);
    _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// Lose up to `units` of a good, spares first; the effect leaves with the last unit.
/// Emits `GoodsChanged` when any left. Returns how many actually left.
pub fn release(w: *World, e: Entity, res: *Resources, gi: u16, units: u32) u32 {
    const had = stacks.amount(w, e, gi);
    const taken: u32 = @min(@as(u32, @intFromFloat(@floor(had))), units);
    stacks.put(w, &res.catalog, e, gi, -@as(f32, @floatFromInt(taken)));
    if (had > 0 and stacks.amount(w, e, gi) == 0) settle(w, e, &res.catalog);
    if (taken > 0) _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
    return taken;
}

/// Break one unit: `release` plus `GoodBroke`. Nothing calls it (nothing reads a good's
/// `decay`); it is the one path for losing a good to breakage.
pub fn break_one(w: *World, e: Entity, res: *Resources, gi: u16) void {
    if (release(w, e, res, gi, 1) == 0) return;
    _ = res.events.writer(events.GoodBroke).push(.{ .agent = e, .gi = gi });
}

/// Abandon a build in progress: salvage `config.cancel_refund` of the build's resources, at the
/// price the run's difficulty sets now (`effects.price`), and free the body. The energy and every hour already spent are gone — this is an exit from a
/// four-day build with an emptying larder, not an undo. The refund is flat rather than
/// prorated because the resources are charged in full at `begin` and nothing draws them down
/// over time. Refuses on a labor verb (half-foraging is not a thing you can take materials back
/// from) and on an idle body, returning `nothing_to_cancel`; otherwise emits `BuildCancelled`
/// with what came back and returns null.
pub fn cancel_build(w: *World, e: Entity, res: *Resources) ?Reason {
    const busy = w.get(e, comp.Busy) orelse return .nothing_to_cancel;
    const bi = switch (busy.doing) {
        .build => |b| b,
        .labor => return .nothing_to_cancel,
    };
    const cat = &res.catalog;
    const price = effects.price(cat, bi, res.sim.difficulty);
    const refund = ledger.refund(w, e, cat, &price, res.config.cancel_refund);
    w.remove(e, comp.Busy);
    if (ledger.hasGood(&refund)) goodsMoved(w, e, res);
    _ = res.events.writer(events.BuildCancelled).push(.{ .agent = e, .bi = bi, .refund = refund, .act = migration.actOf(w, e) });
    return null;
}

/// Every change of ownership ends here: the body and larder take the goods' contribution.
/// Public for a fixture that sets counts by hand.
pub fn settle(w: *World, e: Entity, cat: *const Catalog) void {
    effects.apply(w, e, cat);
}


/// A record name in sentence position — "Your fishing rod broke." — by lowering the first
/// letter; names are authored in sentence case.
pub fn lowerName(name: []const u8, buf: *[48]u8) []const u8 {
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    if (n > 0) buf[0] = std.ascii.toLower(buf[0]);
    return buf[0..n];
}

// --- generators ---------------------------------------------------------------------------

/// Where a held generator's cycle stands: the standing `comp.Quotes` carries per generator.
pub const GeneratorStanding = comp.Quotes.GeneratorStanding;

/// One running generator's authoritative state and collection gate: the recipe `ai` attached
/// to generator `bi`.
pub const GeneratorQuote = struct {
    bi: u16,
    ai: u16,
    rec: *const roster.Action,
    /// The recipe's effective terms: the cycle's hours, the collection's energy and resources,
    /// and the yield.
    verb: effects.Verb,
    standing: GeneratorStanding,
    progress: f32,
    total: f32,
    short: ?roster.Resource = null,

    pub fn ready(self: GeneratorQuote) bool {
        return self.standing == .ready;
    }

    pub fn fraction(self: GeneratorQuote) f32 {
        if (self.total <= 0) return 1;
        return std.math.clamp(self.progress / self.total, 0, 1);
    }
};

fn ensureGenerators(w: *World, e: Entity) *comp.Generators {
    if (w.get(e, comp.Generators)) |state| return state;
    w.add(e, comp.Generators{});
    return w.get(e, comp.Generators).?;
}

/// Give the agent its generator state once it has a generator, so the cycle starts
/// accumulating; an agent that has none is left without one.
fn ensureIfGenerating(w: *World, e: Entity, cat: *const Catalog) void {
    if (w.has(e, comp.Generators)) return;
    const h = effects.holdingsOf(w, e) orelse return;
    if (effects.holdsGenerator(cat, h)) w.add(e, comp.Generators{});
}

/// The recipe generator `bi` runs for the agent whose state is `state`: the one the player
/// attached (`attach_recipe`), or else its only one (`soleRecipe`). Null for a generator that
/// lists several recipes and has none attached — it stands empty — and for a building that is
/// no generator.
pub fn attachedOf(cat: *const Catalog, state: *const comp.Generators, bi: usize) ?u16 {
    if (state.attached[bi]) |ai| return ai;
    return soleRecipe(cat, bi);
}

/// The recipe generator `bi` runs without one attached: its only recipe, or null for a
/// generator that lists several (the player chooses) and for a building that is no generator.
pub fn soleRecipe(cat: *const Catalog, bi: usize) ?u16 {
    const b = &cat.buildings[bi];
    if (b.recipes.len != 1) return null;
    return cat.actionIndex(b.recipes[0]);
}

/// The recipe building `id` runs without one attached (`soleRecipe`), or null: what a
/// fixture's mode corner names.
pub fn generatorOf(cat: *const Catalog, id: []const u8) ?u16 {
    return soleRecipe(cat, cat.buildingIndex(id) orelse return null);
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

/// Recipe `ai`'s effective terms as its generator runs it for agent `e`, or null when it is not
/// running: no generator runs it, the agent has not raised that generator, the recipe is not the
/// one attached, or one of the recipe's own gates fails.
pub fn runningTerms(w: *const World, e: Entity, cat: *const Catalog, d: Difficulty, ai: u16) ?effects.Verb {
    const bi = cat.runBy(ai) orelse return null;
    const state = w.get(e, comp.Generators) orelse return null;
    if (attachedOf(cat, state, bi) != ai) return null;
    const h = effects.holdingsOf(w, e) orelse return null;
    if (!h.hasBuilding(cat, bi) or !effects.gatesMet(cat, h, &cat.actions[ai].input.requires)) return null;
    return effects.terms(cat, &h.goods, h.buildings, ai, d);
}

/// Quote collection without consulting `Busy`: generators mature beside body-occupying work.
/// Null when recipe `ai` is not running on one of the agent's generators (`runningTerms`), or
/// the agent has no body.
pub fn generator_quote(w: *const World, e: Entity, cat: *const Catalog, cfg: res_mod.Config, d: Difficulty, ai: u16) ?GeneratorQuote {
    const rec = &cat.actions[ai];
    const v = runningTerms(w, e, cat, d, ai) orelse return null;
    const state = w.get(e, comp.Generators).?;
    const vigor = w.get(e, comp.Vigor) orelse return null;
    const total = res_mod.hours_to_secs(v.consumes.hours, cfg.secs_per_day);
    const progress = @min(state.progress[ai], total);
    var q = GeneratorQuote{ .bi = cat.runBy(ai).?, .ai = ai, .rec = rec, .verb = v, .standing = .ready, .progress = progress, .total = total };
    if (state.mode[ai] == .off) {
        q.standing = .off;
    } else if (progress < total) {
        q.standing = .charging;
    } else if (v.consumes.energy >= vigor.v) {
        q.standing = .energy;
    } else if (ledger.short(w, e, &v.consumes, 1)) |r| {
        q.standing = .short;
        q.short = r;
    } else if (ledger.shortGood(w, e, cat, &v.consumes, 1) != null) {
        q.standing = .short;
    }
    return q;
}

/// Accumulate every running generator recipe that is not `off` toward readiness, then collect
/// every `auto` one whose quote is ready, through the same settlement a player's collection
/// takes (`collect`). An `auto` generator the agent cannot pay for (`energy`, `short`) keeps its
/// full cycle and is collected on the first frame it can be; a recipe that stops running (its
/// generator gone, another attached) keeps its progress and does not accumulate. `Busy` is deliberately ignored. The collections
/// run after the query, since a collection writes beyond the iterated storages.
pub fn run_generators(w: *World, res: *Resources) void {
    const cat = &res.catalog;
    var due: [ecs.MAX_ENTITIES]Entity = undefined;
    var n: usize = 0;
    var q: ecs.Query(.{ Entity, comp.Generators }) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity = entry[0];
        const state: *comp.Generators = entry[1];
        var auto_full = false;
        for (0..cat.actions.len) |i| {
            if (cat.runBy(i) == null or state.mode[i] == .off) continue;
            const v = runningTerms(w, e, cat, res.sim.difficulty, @intCast(i)) orelse continue;
            const total = res_mod.hours_to_secs(v.consumes.hours, res.config.secs_per_day);
            state.progress[i] = @min(total, state.progress[i] + res.time.dt);
            if (state.mode[i] == .auto and state.progress[i] >= total) auto_full = true;
        }
        if (auto_full) {
            due[n] = e;
            n += 1;
        }
    }
    for (due[0..n]) |e| {
        for (0..cat.actions.len) |i| {
            if (cat.runBy(i) == null) continue;
            const ai: u16 = @intCast(i);
            const state = w.get(e, comp.Generators) orelse break;
            if (state.mode[ai] != .auto) continue;
            const gq = generator_quote(w, e, cat, res.config, res.sim.difficulty, ai) orelse continue;
            if (gq.ready()) collect(w, e, res, gq);
        }
    }
}

/// Move a running generator recipe to its next mode: on, auto, off, then on again
/// (`Generators.Mode.next`). Every mode keeps the accumulated progress. Returns `unavailable`,
/// changing nothing, for a recipe that is not running on one of the agent's generators.
pub fn toggle_generator(w: *World, e: Entity, cat: *const Catalog, ai: u16) ?Reason {
    if (ai >= cat.actions.len) return .unavailable;
    _ = runningTerms(w, e, cat, .temperate, ai) orelse return .unavailable;
    const state = ensureGenerators(w, e);
    state.mode[ai] = state.mode[ai].next();
    return null;
}

/// Attach recipe `ai` to generator `bi`: the agent has raised it, it lists the recipe, and the
/// recipe's own gates pass. The recipe attached before stops and keeps its progress. Returns
/// `unavailable`, changing nothing, otherwise.
pub fn attach_recipe(w: *World, e: Entity, cat: *const Catalog, bi: u16, ai: u16) ?Reason {
    if (bi >= cat.buildings.len or ai >= cat.actions.len or cat.runBy(ai) != bi) return .unavailable;
    const h = effects.holdingsOf(w, e) orelse return .unavailable;
    if (!h.hasBuilding(cat, bi) or !effects.gatesMet(cat, h, &cat.actions[ai].input.requires)) return .unavailable;
    ensureGenerators(w, e).attached[bi] = ai;
    return null;
}

/// The player's collection: refuses unless the quote is ready, then settles the cycle
/// (`collect`). This never creates or inspects `Busy`, so collecting does not interrupt other
/// work. Returns why it refused (`unavailable` for a recipe not running on a generator, else
/// the quote's standing), changing nothing, or null.
pub fn collect_generator(w: *World, e: Entity, res: *Resources, ai: u16) ?Reason {
    const cat = &res.catalog;
    if (ai >= cat.actions.len) return .unavailable;
    const q = generator_quote(w, e, cat, res.config, res.sim.difficulty, ai) orelse return .unavailable;
    switch (q.standing) {
        .ready => {},
        .charging => return .not_ready,
        .off => return .off,
        .energy => return .energy,
        .short => return .short,
    }
    collect(w, e, res, q);
    return null;
}

/// Settle one ready cycle, the one path for both a player's and an `auto` collection: pay the
/// verb's energy from vigor and its resources, draw its yield, restore its vigor, refresh the
/// condition band, restart accumulation and emit `Collected`. `q` must be ready.
fn collect(w: *World, e: Entity, res: *Resources, q: GeneratorQuote) void {
    std.debug.assert(q.ready());
    const ai = q.ai;
    const cat = &res.catalog;
    const vigor = w.get(e, comp.Vigor).?;
    vigor.v -= q.verb.consumes.energy;
    ledger.pay(w, e, cat, &q.verb.consumes, 1);
    const receipt = ledger.draw(w, e, cat, &q.verb.output, q.verb.items, res.random(), 1, 1);
    if (q.verb.consumes.items.len > 0 or ledger.hasGood(&receipt)) goodsMoved(w, e, res);
    const restored = @max(0, @min(q.verb.output.vigor, vigor.max - vigor.v));
    vigor.v += restored;
    // A collection's net toll is the collection's, not hunger: the band takes it silently
    // (`rules/condition`).
    if (w.get(e, comp.Condition)) |c| _ = condition.refresh(&res.config, vigor, c);
    ensureGenerators(w, e).progress[ai] = 0;
    _ = res.events.writer(events.Collected).push(.{ .agent = e, .ai = ai, .receipt = receipt, .vigor = restored, .act = migration.actOf(w, e) });
}

// ============================ Tests ==========================================

const testing = std.testing;

/// The simulation's resources with the shipped catalog. The caller deinits the catalog.
fn test_res() !Resources {
    return test_res_over(roster.shipped);
}

fn test_res_over(src: roster.Sources) !Resources {
    return .{
        .sim = .{ .prng = std.Random.DefaultPrng.init(7) },
        .catalog = try roster.load(testing.allocator, src, null),
    };
}

/// Word the facts the rules emitted, as the frame's log system does.
fn logged(w: *World, res: *Resources) void {
    world.run(w, res, @import("../systems/log.zig").log);
}

fn spawn_test_agent(w: *World, materials: f32) Entity {
    return w.spawn(.{
        comp.Vigor{ .v = 10, .max = 10 },
        comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0.05 },
        comp.InventoryBiomass{ .v = materials },
        comp.Buildings{},
        comp.Granted{},
    });
}

fn count(w: *World, e: Entity, cat: *const Catalog, id: []const u8) u32 {
    if (cat.goodIndex(id)) |gi| return @intFromFloat(stacks.amount(w, e, gi));
    return w.get(e, comp.Buildings).?.count[cat.buildingIndex(id).?];
}

fn heldVerb(w: *World, e: Entity, cat: *const Catalog, id: []const u8) bool {
    return effects.held(cat, effects.holdingsOf(w, e).?, cat.actionIndex(id).?);
}

test "build pays upfront and starts the work; finish raises the garden bed and opens its recipe" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const bed = cat.buildingIndex("farm_bed").?;
    const price = cat.buildings[bed].input.consumes;
    const e = spawn_test_agent(&w, price.biomass); // exactly the order — spendable to 0
    try testing.expect(!heldVerb(&w, e, cat, "tend_garden")); // no bed, no recipe

    try testing.expect(begin(&w, e, &res, bed) == null);

    // Paid and busy — the bed doesn't exist until the work completes.
    try testing.expectEqual(@as(u32, 0), count(&w, e, cat, "farm_bed"));
    try testing.expect(!heldVerb(&w, e, cat, "tend_garden"));
    try testing.expectEqual(10 - price.energy, w.get(e, comp.Vigor).?.v);
    try testing.expectEqual(@as(f32, 0), w.get(e, comp.InventoryBiomass).?.v); // spent to 0
    const b = w.get(e, comp.Busy).?;
    try testing.expect(b.isBuild(bed));
    try testing.expectEqual(res_mod.hours_to_secs(price.hours, res.config.secs_per_day), b.total);

    finish(&w, e, &res, bed);
    logged(&w, &res);
    try testing.expectEqual(@as(u32, 1), count(&w, e, cat, "farm_bed"));
    try testing.expect(heldVerb(&w, e, cat, "tend_garden")); // the recipe it runs
    try testing.expect(w.has(e, comp.Generators)); // and the generator state it needs
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    var want: [160]u8 = undefined;
    const line = try std.mem.print(&want, "{s} built. {s}", .{ cat.buildings[bed].name, cat.buildings[bed].copy });
    try testing.expectEqualStrings(line, res.sim.log.get(0).text());
}

test "begin refuses when unaffordable or busy; the quote says why" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const rod = cat.buildingIndex("wire_snares").?;
    const order = cat.buildings[rod].input.consumes.biomass;
    const e = spawn_test_agent(&w, order - 1); // one material short

    try testing.expectEqual(Standing.short, quote(&w, e, cat, .temperate, rod).?.standing);
    try testing.expectEqual(roster.Resource.biomass, quote(&w, e, cat, .temperate, rod).?.short.?);
    try testing.expectEqual(Reason.short, begin(&w, e, &res, rod).?);
    try testing.expect(!w.has(e, comp.Busy)); // refused, no work started
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v); // unpaid

    w.get(e, comp.InventoryBiomass).?.v = order + 12;
    _ = begin(&w, e, &res, rod); // starts the build
    try testing.expectEqual(Standing.busy, quote(&w, e, cat, .temperate, rod).?.standing);
    try testing.expectEqual(Reason.busy, begin(&w, e, &res, rod).?); // must refuse, not double-pay
    try testing.expectEqual(@as(f32, 12), w.get(e, comp.InventoryBiomass).?.v); // paid once

    w.remove(e, comp.Busy);
    finish(&w, e, &res, rod);
    try testing.expectEqual(@as(u32, 1), quote(&w, e, cat, .temperate, rod).?.count); // owned, and still buildable
    _ = begin(&w, e, &res, rod); // 12 materials short of a second
    try testing.expect(!w.has(e, comp.Busy));
}

test "a repeat build is stock: the count rises, the effect does not" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const bed = cat.buildingIndex("wire_snares").?;
    const e = spawn_test_agent(&w, cat.buildings[bed].input.consumes.biomass * 3);

    _ = begin(&w, e, &res, bed);
    finish(&w, e, &res, bed);
    w.remove(e, comp.Busy);
    const once = w.get(e, comp.Vigor).?.max;
    try testing.expectEqual(@as(u32, 1), count(&w, e, cat, "leaf_bed"));
    try testing.expectEqual(@as(f32, 11), once); // the first bed is capital in use

    _ = begin(&w, e, &res, bed);
    finish(&w, e, &res, bed);
    w.remove(e, comp.Busy);
    try testing.expectEqual(@as(u32, 2), count(&w, e, cat, "leaf_bed"));
    try testing.expectEqual(once, w.get(e, comp.Vigor).?.max); // no second ceiling
    logged(&w, &res);
    try testing.expectEqualStrings("Another leaf bed. You have 2.", res.sim.log.get(0).text());
    try testing.expectEqual(@as(u32, 1), buildingsOwned(&w, e, cat)); // kinds, not units
}

test "a spare good keeps its effect; the last one takes it" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const sandals = cat.goodIndex("sandals").?;
    const forage = cat.actionIndex("forage").?;
    const e = spawn_test_agent(&w, 0);
    const base = effects.verb(cat, effects.holdingsOf(&w, e).?, forage, .temperate).?.consumes.energy;
    acquire(&w, e, &res, sandals, 2);
    const once = effects.verb(cat, effects.holdingsOf(&w, e).?, forage, .temperate).?.consumes.energy;
    try testing.expect(once < base); // the first pair is capital in use

    // Losing a spare keeps the discount; losing the last pair takes it back.
    break_one(&w, e, &res, sandals);
    try testing.expectEqual(@as(u32, 1), count(&w, e, cat, "sandals"));
    try testing.expectEqual(once, effects.verb(cat, effects.holdingsOf(&w, e).?, forage, .temperate).?.consumes.energy);
    break_one(&w, e, &res, sandals);
    try testing.expectEqual(@as(u32, 0), count(&w, e, cat, "sandals"));
    try testing.expectEqual(base, effects.verb(cat, effects.holdingsOf(&w, e).?, forage, .temperate).?.consumes.energy);
    logged(&w, &res);
    try testing.expectEqualStrings("Your sandals broke.", res.sim.log.get(0).text());
}

test "the hatchet unlocks splitting wood; a building on it refuses until then" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res_over(.{
        .actions =
        \\.{ .{ .id = "chop_wood", .name = "Split wood", .input = .{ .consumes = .{ .energy = 3.0, .hours = 5.0 }, .requires = .{ .any = .{"hatchet"} } },
        \\      .output = .{ .biomass = .{ .uniform = 8.0 } } } }
        ,
        .goods =
        \\.{ .{ .id = "hatchet", .name = "Hatchet" } }
        ,
        .buildings =
        \\.{ .buildings = .{
        \\    .{ .id = "work_gloves", .name = "Chopping block",
        \\       .input = .{ .consumes = .{ .energy = 1.0, .hours = 4.0, .biomass = 4.0 }, .requires = .{ .all = .{"chop_wood"} } },
        \\       .effects = .{ .{ .scale = .{ .target = "chop_wood", .stat = .energy, .by = 0.75 } } } },
        \\} }
        ,
    });
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_test_agent(&w, 100);
    const hatchet = cat.goodIndex("hatchet").?;
    const gloves = cat.buildingIndex("work_gloves").?;
    try testing.expect(!heldVerb(&w, e, cat, "chop_wood")); // not held bare-handed

    // No hatchet ⟹ no Split wood ⟹ the block has nothing to improve.
    try testing.expectEqual(Standing.needs, quote(&w, e, cat, .temperate, gloves).?.standing);
    try testing.expectEqual(Reason.needs, begin(&w, e, &res, gloves).?);
    try testing.expect(!w.has(e, comp.Busy)); // refused, not a panic
    try testing.expectEqual(@as(f32, 100), w.get(e, comp.InventoryBiomass).?.v); // unpaid

    acquire(&w, e, &res, hatchet, 1);
    try testing.expect(heldVerb(&w, e, cat, "chop_wood"));
    try testing.expect(gatesMet(&w, e, cat, gloves));
    _ = begin(&w, e, &res, gloves);
    try testing.expect(w.has(e, comp.Busy));
    w.remove(e, comp.Busy);

    break_one(&w, e, &res, hatchet);
    try testing.expect(!heldVerb(&w, e, cat, "chop_wood")); // the verb leaves with the tool
}

test "a generator accumulates without moving resources and settles only when collected" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const garden = res.catalog.actionIndex("tend_garden").?;
    res.time = .{ .dt = res.config.secs_per_day * res.catalog.actions[garden].input.consumes.hours / 48 }; // half a cycle per tick
    const e = w.spawn(.{
        comp.Vigor{ .v = 10, .max = 10 },
        comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0 },
        comp.InventoryBiomass{ .v = 0.2 }, // exactly one cycle of upkeep
        comp.Buildings{},
        comp.Generators{},
        comp.Granted{},
    });
    w.get(e, comp.Buildings).?.count[res.catalog.buildingIndex("farm_bed").?] = 1;
    w.get(e, comp.Generators).?.mode[garden] = .on;

    run_generators(&w, &res); // halfway through the cycle
    try testing.expectApproxEqAbs(@as(f32, 0.2), w.get(e, comp.InventoryBiomass).?.v, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0), w.get(e, comp.InventoryFood).?.v, 1e-6);
    try testing.expectEqual(GeneratorStanding.charging, generator_quote(&w, e, &res.catalog, res.config, .temperate, garden).?.standing);

    run_generators(&w, &res); // ready, but still no automatic settlement
    try testing.expect(generator_quote(&w, e, &res.catalog, res.config, .temperate, garden).?.ready());
    try testing.expectApproxEqAbs(@as(f32, 0), w.get(e, comp.InventoryFood).?.v, 1e-6);
    try testing.expect(collect_generator(&w, e, &res, garden) == null);
    try testing.expectApproxEqAbs(@as(f32, 0), w.get(e, comp.InventoryBiomass).?.v, 1e-6);
    try testing.expect(w.get(e, comp.InventoryFood).?.v > 0);
    try testing.expectEqual(GeneratorStanding.charging, generator_quote(&w, e, &res.catalog, res.config, .temperate, garden).?.standing);
}

/// An agent owning one garden bed, its generator state fresh (Tend garden off), with `biomass`
/// on hand.
fn spawn_gardener(w: *World, cat: *const Catalog, biomass: f32) Entity {
    const e = w.spawn(.{
        comp.Vigor{ .v = 10, .max = 10 },
        comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0 },
        comp.InventoryBiomass{ .v = biomass },
        comp.Buildings{},
        comp.Generators{},
        comp.Granted{},
    });
    w.get(e, comp.Buildings).?.count[cat.buildingIndex("farm_bed").?] = 1;
    return e;
}

test "a generator starts off; the toggle cycles it on, auto and off again, keeping its progress" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const garden = cat.actionIndex("tend_garden").?;
    const e = spawn_gardener(&w, cat, 0);
    const state = w.get(e, comp.Generators).?;
    state.progress[garden] = 3;

    try testing.expectEqual(comp.Generators.Mode.off, state.mode[garden]);
    run_generators(&w, &res);
    try testing.expectEqual(@as(f32, 3), state.progress[garden]);
    for ([_]comp.Generators.Mode{ .on, .auto, .off }) |want| {
        try testing.expect(toggle_generator(&w, e, cat, garden) == null);
        try testing.expectEqual(want, state.mode[garden]);
        try testing.expectEqual(@as(f32, 3), state.progress[garden]);
    }
}

test "an off generator keeps its progress; on accumulates and waits for the player" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const garden = cat.actionIndex("tend_garden").?;
    const total = res_mod.hours_to_secs(cat.actions[garden].input.consumes.hours, res.config.secs_per_day);
    const e = spawn_gardener(&w, cat, 1);
    const state = w.get(e, comp.Generators).?;
    state.progress[garden] = 3;
    state.mode[garden] = .off;
    res.time = .{ .dt = total };

    run_generators(&w, &res);
    try testing.expectEqual(@as(f32, 3), state.progress[garden]);
    try testing.expectEqual(GeneratorStanding.off, generator_quote(&w, e, cat, res.config, .temperate, garden).?.standing);

    state.mode[garden] = .on;
    run_generators(&w, &res);
    try testing.expectEqual(total, state.progress[garden]); // full, and uncollected
    try testing.expectEqual(@as(f32, 0), w.get(e, comp.InventoryFood).?.v);
}

test "a generator whose building is gone keeps its progress and does not accumulate" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const garden = cat.actionIndex("tend_garden").?;
    const bed = cat.buildingIndex("farm_bed").?;
    const e = spawn_gardener(&w, cat, 1);
    const state = w.get(e, comp.Generators).?;
    state.progress[garden] = 3;
    state.mode[garden] = .auto;
    res.time = .{ .dt = 5 };

    w.get(e, comp.Buildings).?.count[bed] = 0;
    run_generators(&w, &res);
    try testing.expectEqual(@as(f32, 3), state.progress[garden]);
    try testing.expectEqual(comp.Generators.Mode.auto, state.mode[garden]);
    try testing.expect(generator_quote(&w, e, cat, res.config, .temperate, garden) == null);
    try testing.expectEqual(Reason.unavailable, collect_generator(&w, e, &res, garden).?);

    w.get(e, comp.Buildings).?.count[bed] = 2; // a second bed is stock: one cycle runs
    run_generators(&w, &res);
    try testing.expectEqual(@as(f32, 8), state.progress[garden]);
}

test "a generator with several recipes stands empty until one is attached; one with a single recipe runs it" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const shack = cat.buildingIndex("shack").?;
    const bed = cat.buildingIndex("farm_bed").?;
    const sandals = cat.actionIndex("make_sandals").?;
    const rope_bag = cat.actionIndex("make_rope_bag").?;
    const e = spawn_gardener(&w, cat, 1);
    const state = w.get(e, comp.Generators).?;

    // The shack stands for everyone and lists five recipes: it runs none of them yet.
    try testing.expect(attachedOf(cat, state, shack) == null);
    try testing.expect(runningTerms(&w, e, cat, .temperate, sandals) == null);
    try testing.expectEqual(Reason.unavailable, toggle_generator(&w, e, cat, sandals).?);
    // The farm bed lists one: it runs it with nothing attached.
    try testing.expectEqual(cat.actionIndex("tend_garden").?, attachedOf(cat, state, bed).?);
    try testing.expectEqual(cat.actionIndex("tend_garden").?, generatorOf(cat, "farm_bed").?);
    try testing.expect(generatorOf(cat, "shack") == null);

    // Attaching one runs it, off until the player switches it on; another takes its place and
    // the first keeps its progress.
    try testing.expect(attach_recipe(&w, e, cat, shack, rope_bag) == null);
    try testing.expectEqual(rope_bag, attachedOf(cat, state, shack).?);
    try testing.expectEqual(comp.Generators.Mode.off, state.mode[rope_bag]);
    try testing.expect(runningTerms(&w, e, cat, .temperate, rope_bag) != null);
    state.progress[rope_bag] = 4;
    try testing.expect(attach_recipe(&w, e, cat, shack, sandals) == null);
    try testing.expect(runningTerms(&w, e, cat, .temperate, rope_bag) == null);
    try testing.expectEqual(@as(f32, 4), state.progress[rope_bag]);

    // A recipe another generator runs is refused.
    try testing.expectEqual(Reason.unavailable, attach_recipe(&w, e, cat, shack, cat.actionIndex("tend_garden").?).?);
    try testing.expectEqual(sandals, attachedOf(cat, state, shack).?);
}

test "an auto generator collects itself in the run that completes its cycle" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const garden = cat.actionIndex("tend_garden").?;
    const spec = cat.actions[garden].input.consumes;
    const e = spawn_gardener(&w, cat, 0.2); // exactly one cycle of upkeep
    w.get(e, comp.Generators).?.mode[garden] = .auto;
    res.time = .{ .dt = res.config.secs_per_day * spec.hours / 48 }; // half a cycle per tick
    res.events.update();

    run_generators(&w, &res); // halfway through the cycle
    try testing.expectEqual(@as(f32, 0), w.get(e, comp.InventoryFood).?.v);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Collected));

    run_generators(&w, &res); // the cycle completes and is collected in the same run
    try testing.expectEqual(@as(f32, 0), w.get(e, comp.Generators).?.progress[garden]);
    try testing.expect(w.get(e, comp.InventoryFood).?.v > 0);
    try testing.expectApproxEqAbs(@as(f32, 0), w.get(e, comp.InventoryBiomass).?.v, 1e-6);
    try testing.expectApproxEqAbs(@min(10, 10 - spec.energy + cat.actions[garden].output.vigor), w.get(e, comp.Vigor).?.v, 1e-6);
    var cursor: u64 = 0;
    try testing.expectEqual(garden, res.events.readerAt(events.Collected, &cursor).next().?.ai);
    try testing.expectEqual(comp.Generators.Mode.auto, w.get(e, comp.Generators).?.mode[garden]);
}

test "an auto generator the agent cannot pay for waits with its full cycle, then collects" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const garden = cat.actionIndex("tend_garden").?;
    const spec = cat.actions[garden].input.consumes;
    const total = res_mod.hours_to_secs(spec.hours, res.config.secs_per_day);
    const e = spawn_gardener(&w, cat, 1);
    const state = w.get(e, comp.Generators).?;
    state.mode[garden] = .auto;
    state.progress[garden] = total;
    w.get(e, comp.Vigor).?.v = spec.energy; // energy is strict: vigor may not reach zero
    res.time = .{ .dt = 1 };
    res.events.update();

    run_generators(&w, &res);
    run_generators(&w, &res);
    try testing.expectEqual(GeneratorStanding.energy, generator_quote(&w, e, cat, res.config, .temperate, garden).?.standing);
    try testing.expectEqual(total, state.progress[garden]);
    try testing.expectEqual(@as(f32, 0), w.get(e, comp.InventoryFood).?.v);
    try testing.expectEqual(spec.energy, w.get(e, comp.Vigor).?.v);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Collected));

    w.get(e, comp.Vigor).?.v = 10;
    run_generators(&w, &res);
    try testing.expectEqual(@as(f32, 0), state.progress[garden]);
    try testing.expect(w.get(e, comp.InventoryFood).?.v > 0);
    try testing.expectEqual(@as(usize, 1), res.events.len(events.Collected));
}

/// An agent stocked to build a shelter: its gate (the rope bag and leaf bed) and the unlock's
/// three conditions all met, and enough materials for the price.
fn spawn_settler(w: *World, cat: *const Catalog) Entity {
    const e = w.spawn(.{
        comp.Vigor{ .v = 13, .max = 20 }, // 13 >= the absolute 12, max is irrelevant
        comp.InventoryFood{ .v = 25, .quality = 1, .spoils = 0 }, // >= the unlock's 15
        comp.InventoryBiomass{ .v = cat.building("shelter").?.input.consumes.biomass + 80 }, // the price and 80 over
        comp.Buildings{},
        comp.Granted{},
    });
    stacks.set(w, cat, e, cat.goodIndex("rope_bag").?, 1);
    const blds = w.get(e, comp.Buildings).?;
    for ([_][]const u8{ "root_cellar", "farm_bed", "wire_snares", "coop" }) |id| {
        blds.count[cat.buildingIndex(id).?] = 1; // five buildings raised >= the unlock's 5
    }
    return e;
}

test "the shelter is offered only once its standing conditions are met" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const shelter = cat.buildingIndex("shelter").?;
    const e = spawn_settler(&w, cat);

    try testing.expectEqual(@as(u32, 5), buildingsOwned(&w, e, cat));
    try testing.expect(unlockMet(&w, e, cat, shelter));
    try testing.expect(!ownsMilestone(&w, e, cat, .act_one));

    _ = begin(&w, e, &res, shelter);
    try testing.expect(w.get(e, comp.Busy).?.isBuild(shelter));
    try testing.expectEqual(@as(f32, 5), w.get(e, comp.Vigor).?.v); // 13 - 8 energy
    try testing.expectEqual(@as(f32, 80), w.get(e, comp.InventoryBiomass).?.v); // what was over the price

    // Vigor fell below the absolute 12 mid-build — the work is already paid for, so it stands.
    try testing.expect(!unlockMet(&w, e, cat, shelter));

    finish(&w, e, &res, shelter);
    try testing.expect(ownsMilestone(&w, e, cat, .act_one));
    try testing.expectEqual(@as(u32, 4), capacity(&w, e, cat));
}

test "each standing condition refuses the shelter on its own" {
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const shelter = cat.buildingIndex("shelter").?;
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    // Its gate: without the rope bag the shelter needs it, before any standing condition.
    {
        const e = spawn_settler(&w, cat);
        stacks.set(&w, cat, e, cat.goodIndex("rope_bag").?, 0);
        try testing.expect(unlockMet(&w, e, cat, shelter)); // five buildings still
        try testing.expectEqual(Standing.needs, quote(&w, e, cat, .temperate, shelter).?.standing);
        try testing.expectEqualStrings("rope_bag", firstUnmetGate(&w, e, cat, shelter).?);
        try testing.expectEqual(Reason.needs, begin(&w, e, &res, shelter).?);
    }
    // Too tired: below the absolute 12 current vigor refuses, regardless of the ceiling.
    {
        const e = spawn_settler(&w, cat);
        w.get(e, comp.Vigor).?.v = 7;
        try testing.expectEqual(Standing.unlock, quote(&w, e, cat, .temperate, shelter).?.standing);
        try testing.expectEqual(Reason.unlock, begin(&w, e, &res, shelter).?);
        try testing.expect(!w.has(e, comp.Busy));
    }
    // Boundary: an *absolute* 12, independent of `max`.
    {
        const e = spawn_settler(&w, cat);
        const v = w.get(e, comp.Vigor).?;
        for ([_]f32{ 12, 20, 100 }) |ceiling| {
            v.max = ceiling;
            v.v = 11.99;
            try testing.expect(!unlockMet(&w, e, cat, shelter));
            v.v = 12;
            try testing.expect(unlockMet(&w, e, cat, shelter));
        }
    }
    // Larder too thin.
    {
        const e = spawn_settler(&w, cat);
        w.get(e, comp.InventoryFood).?.v = 14;
        try testing.expect(!unlockMet(&w, e, cat, shelter));
    }
    // Nothing built yet - a full larder is not a settled life.
    {
        const e = spawn_settler(&w, cat);
        w.get(e, comp.Buildings).?.count[cat.buildingIndex("wire_snares").?] = 0;
        try testing.expectEqual(@as(u32, 4), buildingsOwned(&w, e, cat));
        try testing.expect(!unlockMet(&w, e, cat, shelter));
    }
}

test "a building with no unlock has no standing conditions" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_test_agent(&w, 0);
    try testing.expect(unlockMet(&w, e, cat, cat.buildingIndex("coop").?));
}

test "cancel salvages half the build order, frees the body, and opens nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const rod = cat.buildingIndex("farm_bed").?;
    const order = cat.buildings[rod].input.consumes.biomass;
    const price = cat.buildings[rod].input.consumes;
    const e = spawn_test_agent(&w, order);

    _ = begin(&w, e, &res, rod);
    try testing.expectEqual(@as(f32, 0), w.get(e, comp.InventoryBiomass).?.v); // paid in full

    try testing.expect(cancel_build(&w, e, &res) == null);
    logged(&w, &res);
    try testing.expect(!w.has(e, comp.Busy)); // the body is free again
    try testing.expectEqual(@as(u32, 0), count(&w, e, cat, "farm_bed")); // and owns nothing for the trouble
    try testing.expect(!heldVerb(&w, e, cat, "tend_garden"));
    try testing.expectApproxEqAbs(order * res.config.cancel_refund, w.get(e, comp.InventoryBiomass).?.v, 1e-5);
    try testing.expectEqualStrings("You gave up on the garden bed. Salvaged 10 materials.", res.sim.log.get(0).text());
    // The energy is gone with the hours — cancelling is an exit, not an undo.
    try testing.expectEqual(10 - price.energy, w.get(e, comp.Vigor).?.v);
}

test "cancel refuses on labor, and on an idle body" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_test_agent(&w, 5);

    try testing.expectEqual(Reason.nothing_to_cancel, cancel_build(&w, e, &res).?); // nothing in progress

    w.add(e, comp.Busy{ .doing = .{ .labor = res.catalog.actionIndex("forage").? }, .total = 10, .remaining = 4, .quality = 1 });
    try testing.expectEqual(Reason.nothing_to_cancel, cancel_build(&w, e, &res).?); // `Busy` covers labor too
    try testing.expect(w.has(e, comp.Busy)); // still foraging
    try testing.expectEqual(@as(f32, 5), w.get(e, comp.InventoryBiomass).?.v);
}

test "a bought tool folds in; selling it restores the terms without it" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const rod = cat.goodIndex("fish_rod").?;
    const net = cat.goodIndex("fish_net").?;
    const fish = cat.actionIndex("fish").?;
    const e = spawn_test_agent(&w, 0);
    acquire(&w, e, &res, rod, 1);
    const base_energy = cat.actions[fish].input.consumes.energy;
    try testing.expectEqual(base_energy, effects.verb(cat, effects.holdingsOf(&w, e).?, fish, .temperate).?.consumes.energy);

    acquire(&w, e, &res, net, 1); // the net's cut folds in beside the rod, which has none
    try testing.expectApproxEqAbs(base_energy * 0.7, effects.verb(cat, effects.holdingsOf(&w, e).?, fish, .temperate).?.consumes.energy, 1e-6);
    try testing.expectEqual(@as(u32, 1), count(&w, e, cat, "fish_rod")); // the rod is still owned (sellable)

    try testing.expectEqual(@as(u32, 1), release(&w, e, &res, net, 1)); // sell the net
    try testing.expectEqual(base_energy, effects.verb(cat, effects.holdingsOf(&w, e).?, fish, .temperate).?.consumes.energy); // the rod's terms
    try testing.expectEqual(@as(u32, 1), release(&w, e, &res, rod, 1)); // sell the rod too
    try testing.expect(effects.verb(cat, effects.holdingsOf(&w, e).?, fish, .temperate) == null); // no fishing tool left ⇒ the verb goes
    try testing.expectEqual(@as(u32, 0), release(&w, e, &res, rod, 1)); // nothing left to release
}

test "lowerName puts a sentence-case name into a sentence" {
    var buf: [48]u8 = undefined;
    try testing.expectEqualStrings("fishing rod", lowerName("Fishing rod", &buf));
    try testing.expectEqualStrings("", lowerName("", &buf));
}
