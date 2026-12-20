//! The views: display helpers for the player alone, worked out from components, resources and
//! queries when a page or template reads them, and never stored. A component is state the
//! simulation reads or that remembers something; a view is computed when asked and read by
//! nothing in the simulation, whose systems and playthrough ask the queries themselves.
//! `Outlook` is the body's projection at its ration; `labor`, `build` and `generator` are the
//! queries' own answers (`actions.Quote`, `capital.Quote`, `generators.Quote`) at the run's
//! config and difficulty, so a page need not spell those out.
//!
//! A reader asks through `condition` (the agent's band, `res.Band`), `outlook`, `labor`, `build`
//! and `generator`, each worked out on every ask from the simulation's resources, held `*const`.
//! A template that builds one tile or row per entry keeps the answer its driver listed the entry
//! with rather than asking for it again per tile.

const std = @import("std");
const ha = @import("ha");

const comp = ha.sim.comp;
const res_mod = ha.sim.res;
const roster = ha.sim.roster;
const actions = ha.sim.queries.actions;
const capital = ha.sim.queries.capital;
const generators = ha.sim.queries.generators;

const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;
const Catalog = roster.Catalog;
const Config = res_mod.Config;
const Resources = res_mod.Resources;
const Band = res_mod.Band;

/// The body's outlook at the current eating rate, from the vigor, the larder and the metabolism:
/// how many days the larder lasts, and whether and how fast the vigor recovers. The PLAYER lines
/// read it.
pub const Outlook = struct {
    /// The recovery outcome: a tagged result, never a bare number, so a reader renders the
    /// right copy for each state instead of guessing from a sentinel.
    pub const Recovery = union(enum) {
        /// Already at the vigor ceiling: nothing to recover.
        at_ceiling,
        /// No larder: the body is starving, not recovering.
        no_food,
        /// Food has zero quality: it fills the belly but yields no vigor, so no recovery.
        no_quality,
        /// The larder yields some vigor but **cannot reach the ceiling**; carries the days the
        /// larder lasts and the vigor it will have restored by then (a partial recovery).
        partial: struct { days: f32, restored: f32 },
        /// Full vigor is reachable at the current rate; carries the days to reach it.
        recovering: struct { days: f32 },
    };
    /// Days of food at the current rate; `0` when the larder is empty.
    food_days: f32 = 0,
    recovery: Recovery = .no_food,
    /// The pace the body works at on its current ration (`Config.pace`), `1.0` at normal: a
    /// job's authored hours divided by it are the hours the job takes now.
    pace: f32 = 1,

    /// Agent `e`'s outlook, or null when it has no vigor, larder or metabolism. It reads the same
    /// terms the metabolism loop applies, the rate made legal through `Config.clampMetabolism`
    /// as `metabolize` makes it, so the projection cannot disagree with what happens; `pace` is
    /// the body's on that ration (`Config.pace`).
    pub fn of(w: *const World, cfg: *const Config, e: Entity) ?Outlook {
        const vigor = w.get(e, comp.Vigor) orelse return null;
        const food = w.get(e, comp.InventoryFood) orelse return null;
        const met = w.get(e, comp.Metabolism) orelse return null;
        var out = project(.{
            .food = food.v,
            .quality = food.quality,
            .vigor = vigor.v,
            .vigor_max = vigor.max,
            .base_rate = met.base_rate,
            .rate = cfg.clampMetabolism(met.rate),
            .regen_per_day = cfg.regen(met.rate, food.quality),
        });
        out.pace = cfg.pace(met.rate, food.quality, food.v > 0);
        return out;
    }

    /// The inputs, read from the agent's components and the config.
    pub const Inputs = struct {
        food: f32,
        quality: u8,
        vigor: f32,
        vigor_max: f32,
        base_rate: f32,
        rate: f32,
        /// Vigor regained per day while fed at this rate and quality (`Config.regen`).
        regen_per_day: f32,
    };

    /// Project food days and recovery from the current state. Pure; mirrors the metabolism loop's
    /// arithmetic (`metabolize`): consumption per day is `base_rate × rate`, and while the larder
    /// lasts the body regains `regen_per_day` (clamped at the ceiling).
    pub fn project(in: Inputs) Outlook {
        const per_day = @max(0, in.base_rate * in.rate); // food/day consumed
        const food_days: f32 = if (in.food <= 0 or per_day <= 0) 0 else in.food / per_day;

        const deficit = @max(0, in.vigor_max - in.vigor);
        const rec: Recovery = blk: {
            if (deficit <= 0) break :blk .at_ceiling; // already full
            if (in.food <= 0) break :blk .no_food; // starving, not recovering
            if (in.quality == 0) break :blk .no_quality; // food gives no vigor

            const gain_per_day = in.regen_per_day; // vigor gained/day while eating
            if (gain_per_day <= 0) break :blk .no_quality; // degenerate (no recovery at this rate)

            // The most vigor the *current* larder can restore before it runs out.
            const restorable = food_days * gain_per_day;
            if (restorable < deficit) {
                // The larder empties before full — a partial recovery of `restorable`, lasting the
                // food-days window (`food / per_day` days).
                break :blk .{ .partial = .{ .days = food_days, .restored = restorable } };
            }
            // Full is reachable: days = deficit / gain_per_day.
            break :blk .{ .recovering = .{ .days = deficit / gain_per_day } };
        };

        return .{ .food_days = food_days, .recovery = rec };
    }
};

/// How far through its cycle generator answer `q` stands, in [0, 1]: the underbar a charging
/// generator's tile fills to.
pub fn cycleFraction(q: generators.Quote) f32 {
    if (q.total <= 0) return 1;
    return @min(@max(q.progress / q.total, 0), 1);
}

/// Agent `e`'s condition band (`res.Band`), or null when it has no vigor.
pub fn condition(w: *const World, res: *const Resources, e: Entity) ?Band {
    const vigor = w.get(e, comp.Vigor) orelse return null;
    return res.config.condition(vigor.v / vigor.max);
}

/// Agent `e`'s outlook at the run's config (`Outlook.of`).
pub fn outlook(w: *const World, res: *const Resources, e: Entity) ?Outlook {
    return Outlook.of(w, &res.config, e);
}

/// What verb `r` by hand would answer for agent `e` right now, at the run's config and difficulty
/// (`actions.quote`): its terms, its standing and the quality a begin would lock. Null when the
/// agent does not hold it, or it is a generator's or a building's recipe.
pub fn labor(w: *const World, res: *const Resources, e: Entity, r: *const roster.Recipe) ?actions.Quote {
    return actions.quote(w, e, &res.catalog, res.config, res.sim.difficulty, r);
}

/// What raising a building with recipe `r` would answer for agent `e` right now, at the run's
/// difficulty (`capital.quote`): the building, the price, the units held, the standing and the
/// reach. Null when `r` raises no building.
pub fn build(w: *const World, res: *const Resources, e: Entity, r: *const roster.Recipe) ?capital.Quote {
    return capital.quote(w, e, &res.catalog, res.sim.difficulty, r);
}

/// Where generator `building` stands for its holder right now, at the run's difficulty
/// (`generators.quote`): the recipe it runs, the standing and the cycle. Null when no agent holds
/// it or it runs no recipe.
pub fn generator(w: *const World, res: *const Resources, building: Entity) ?generators.Quote {
    return generators.quote(w, &res.catalog, &res.config, res.sim.difficulty, building);
}

// ============================ Tests =====================================================

const testing = std.testing;

// A ration for the pure projection: 6 food a day, 8 vigor a day while fed.
const base_in = Outlook.Inputs{ .food = 4, .quality = 1, .vigor = 5, .vigor_max = 10, .base_rate = 6, .rate = 1.0, .regen_per_day = 8 };

test "food_days is food / (base_rate*rate); empty larder is 0 food_days and no_food" {
    // 4 / (6*1.0) = 0.667 days.
    try testing.expectApproxEqAbs(@as(f32, 0.6667), Outlook.project(base_in).food_days, 1e-3);
    // Faster rate ⇒ fewer food days: 4 / (6*2.0) = 0.333.
    var fast = base_in;
    fast.rate = 2.0;
    try testing.expectApproxEqAbs(@as(f32, 0.3333), Outlook.project(fast).food_days, 1e-3);
    // Empty larder: 0 food days, and recovery is the no_food state (not a spurious time).
    var empty = base_in;
    empty.food = 0;
    try testing.expectEqual(@as(f32, 0), Outlook.project(empty).food_days);
    try testing.expect(Outlook.project(empty).recovery == .no_food);
}

test "at ceiling ⇒ at_ceiling (no recovery needed)" {
    var full = base_in;
    full.vigor = full.vigor_max;
    try testing.expect(Outlook.project(full).recovery == .at_ceiling);
}

test "zero-quality food ⇒ no_quality (belly full, no vigor)" {
    var zeroq = base_in;
    zeroq.quality = 0;
    try testing.expect(Outlook.project(zeroq).recovery == .no_quality);
    // Food days still count — you still eat it, it just does not restore vigor.
    try testing.expect(Outlook.project(zeroq).food_days > 0);
}

test "recovering: full reachable ⇒ time = deficit / gain_per_day" {
    // deficit 5, gain/day 8 ⇒ 5/8 = 0.625 days; the larder (4) lasts 0.667 days and restores
    // 0.667*8 = 5.33 vigor ≥ deficit 5, so full is reachable.
    const p = Outlook.project(base_in);
    switch (p.recovery) {
        .recovering => |r| try testing.expectApproxEqAbs(@as(f32, 0.625), r.days, 1e-3),
        else => try testing.expect(false),
    }
}

test "partial: larder too small to reach full ⇒ partial with restored vigor" {
    // Big deficit, tiny larder: deficit 9 (vigor 1/10), food 1 lasts a sixth of a day and
    // restores only 8/6 = 1.33 < 9.
    var small = base_in;
    small.vigor = 1;
    small.food = 1;
    const p = Outlook.project(small);
    switch (p.recovery) {
        .partial => |r| {
            try testing.expectApproxEqAbs(@as(f32, 8.0 / 6.0), r.restored, 1e-4);
            try testing.expectApproxEqAbs(@as(f32, 1.0 / 6.0), r.days, 1e-3); // food-days window
        },
        else => try testing.expect(false),
    }
}

test "rate min/max shift food_days and recovery time monotonically" {
    const cfg = res_mod.Config{};
    var lo = base_in;
    lo.rate = 0.5;
    lo.regen_per_day = cfg.regen(0.5, 1);
    var hi = base_in;
    hi.rate = 2.0;
    hi.regen_per_day = cfg.regen(2.0, 1);
    // Ration (0.5) stretches the larder; feast (2.0) shortens it.
    try testing.expect(Outlook.project(lo).food_days > Outlook.project(base_in).food_days);
    try testing.expect(Outlook.project(hi).food_days < Outlook.project(base_in).food_days);
    // Feast recovers faster (more gain/day) — fewer days to full when the larder reaches.
    // At rate 2.0: gain/day = 9.6, deficit 5 ⇒ 0.52 days, and a larder of 20 lasts 1.67.
    hi.food = 20;
    switch (Outlook.project(hi).recovery) {
        .recovering => |r| try testing.expectApproxEqAbs(@as(f32, 5.0 / 9.6), r.days, 1e-3),
        else => try testing.expect(false),
    }
}

test "an outlook projects at the clamped rate" {
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const res = Resources{};
    const e = w.spawn(.{
        comp.Vigor{ .v = 5, .max = 10 },
        comp.InventoryFood{ .v = 4, .quality = 1, .spoils = 0 },
        comp.Metabolism{ .rate = 999 }, // clamps to the band's maximum
    });

    const once = Outlook.of(&w, &res.config, e).?;
    const top = res.config.metabolism_rate_max;
    const days = 4.0 / ((comp.Metabolism{}).base_rate * top); // the larder at the top of the band
    try testing.expectApproxEqAbs(days, once.food_days, 1e-4);
    // What the projection says is what that window restores at the clamped rate's recovery.
    const restores = res.config.regen(top, 1) * days;
    switch (once.recovery) {
        .partial => |r| try testing.expectApproxEqAbs(restores, r.restored, 1e-4),
        .recovering => |r| try testing.expectApproxEqAbs(5.0 / res.config.regen(top, 1), r.days, 1e-4),
        else => try testing.expect(false),
    }
}

test "labor, build and generator are the queries' answers at the run's difficulty" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = Resources{ .catalog = try roster.load(testing.allocator, roster.shipped, null) };
    defer res.catalog.deinit();
    res.sim.difficulty = .harsh;
    const cat = &res.catalog;
    const e = w.spawn(.{ comp.Vigor{ .v = 10, .max = 10 }, comp.Holdings{} });
    // The rod opens Fish, whose bait is short; the farm bed is a generator.
    const poker = res.events.writer(ha.sim.events.DebugPoke);
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .good = .FishingRod, .count = 1 } } });
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .good = .FarmBed, .count = 1 } } });
    ha.sim.ecs.run(&w, &res, ha.sim.systems.debug.poke);
    const bed = ha.sim.queries.holdings.find(&w, e, .FarmBed).?;
    w.add(bed, comp.GeneratorRun{ .mode = .on, .progress = 1e9 });

    for (cat.recipes) |*r| {
        const want = actions.quote(&w, e, cat, res.config, .harsh, r);
        const got = labor(&w, &res, e, r);
        try testing.expectEqual(want == null, got == null);
        if (want) |v| {
            try testing.expectEqual(v.standing, got.?.standing);
            try testing.expectEqual(v.verb.cost.energy, got.?.verb.cost.energy);
        }
        const want_b = capital.quote(&w, e, cat, .harsh, r);
        const got_b = build(&w, &res, e, r);
        try testing.expectEqual(want_b == null, got_b == null);
        if (want_b) |b| {
            try testing.expectEqual(b.standing, got_b.?.standing);
            try testing.expectEqual(b.price.biomass, got_b.?.price.biomass);
        }
    }
    try testing.expectEqual(actions.Standing.short, labor(&w, &res, e, roster.find_recipe(cat, "go_fish").?).?.standing);
    try testing.expect(labor(&w, &res, e, roster.find_recipe(cat, "tend_garden").?) == null); // the bed runs it
    try testing.expectEqual(capital.Standing.short, build(&w, &res, e, roster.find_recipe(cat, "make_wire_snares").?).?.standing);
    try testing.expect(build(&w, &res, e, roster.find_recipe(cat, "forage").?) == null); // raises nothing

    const g = generator(&w, &res, bed).?;
    try testing.expectEqual(generators.Standing.ready, g.standing);
    try testing.expectEqualStrings("tend_garden", g.recipe.id);
    try testing.expectEqual(@as(f32, 1), cycleFraction(g));
}
