//! The views: what the simulation derives from the game state, worked out when read and never
//! stored. A component (`components.zig`) is state the simulation reads or that remembers
//! something; a view is computed from the components by `of`. `Condition` is the band the vigor
//! falls in, `Outlook` the body's projection at its ration, and `Quotes` what each verb, recipe
//! and generator would answer right now.
//!
//! A reader asks through `condition`, `outlook` and `quotes`. The last two are worked out once
//! per agent and kept in `Cache` until the world changes; the band is a comparison and is worked
//! out on every ask. Only a reader outside the tick asks, the page build and the playthrough
//! between ticks: a system inside the tick would keep what the rest of the tick then changes,
//! and the systems run the gates themselves (`actions.quote`, `capital.quote`).

const std = @import("std");
const comp = @import("./components.zig");
const res_mod = @import("./res.zig");
const ecs = @import("./ecs.zig");
const roster = @import("./kernel/roster.zig");
const actions = @import("./rules/actions.zig");
const capital = @import("./rules/capital.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Catalog = roster.Catalog;
const Config = res_mod.Config;
const Resources = res_mod.Resources;

/// The agent's condition band: the vigor fraction against the two thresholds
/// (`Config.condition`). The condition word, the vigor chip's tone and labor's yield step read
/// it. Nothing remembers it: a crossing is the band before a change to the vigor against the
/// band after, taken where the vigor changes. `metabolize` reports its own as `BandCrossed`;
/// `actions.begin` and `capital.begin` carry theirs on `WorkBegun.weary`, because the log words
/// labor's toll ("You feel weak. Work will yield less.") apart from hunger ("You feel weak with
/// hunger.").
pub const Condition = struct {
    /// How tired an agent is: rested, weary (labor yields `Config.weary_yield`), spent.
    pub const Band = enum { alive, weary, spent };
    band: Band = .alive,

    /// A band change: where the agent was and where it is now.
    pub const Crossing = struct { from: Band, to: Band };

    /// The band `vigor` falls in.
    pub fn ofVigor(cfg: *const Config, vigor: *const comp.Vigor) Condition {
        return .{ .band = cfg.condition(vigor.v / vigor.max) };
    }

    /// The crossing from `was` to `now`, or null when the band held.
    pub fn crossing(was: Condition, now: Condition) ?Crossing {
        if (was.band == now.band) return null;
        return .{ .from = was.band, .to = now.band };
    }

    /// Whether a crossing is the first step out of `alive`: what `WorkBegun.weary` says.
    pub fn wearied(c: ?Crossing) bool {
        const step = c orelse return false;
        return step.from == .alive and step.to != .alive;
    }
};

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

/// What each of the agent's verbs, recipes and generators would answer right now, through
/// `actions.quote`, `capital.quote` and `capital.generator_quote`, so a tile, a BUILD row and a
/// decider read one answer. It holds the standings and the per-item numbers, not the terms: a
/// verb's effective terms stay the pure read `actions.verbOf`. Every slot is indexed by the
/// record's catalog index. The handlers do not read it: `begin` and `collect_generator` ask the
/// rule again at apply time, and the rule is the authority.
pub const Quotes = struct {
    /// Why a verb cannot begin right now, or `ready` (`actions.Standing`).
    pub const VerbStanding = enum { ready, busy, energy, short };
    /// Why a build cannot begin right now, or `ready`, in precedence order (`capital.Standing`).
    pub const BuildStanding = enum { ready, tech, needs, unlock, busy, energy, short };
    /// Where a held generator's cycle stands (`capital.GeneratorStanding`).
    pub const GeneratorStanding = enum { charging, off, ready, energy, short };

    /// `short`: the first resource the effective verb consumes that the agent cannot pay.
    pub const Verb = struct {
        standing: VerbStanding,
        short: ?roster.Resource = null,
        /// The yield multiplier a begin right now would lock.
        quality: f32,

        pub fn ready(self: Verb) bool {
            return self.standing == .ready;
        }
    };

    /// `short`: the first resource the record consumes that the agent cannot pay.
    pub const Build = struct {
        standing: BuildStanding,
        short: ?roster.Resource = null,
        /// Units already owned.
        count: u32,
        /// How close the build cost is to affordable: the smallest held/needed over its
        /// resources, 1 when it names none.
        reach: f32,

        pub fn ready(self: Build) bool {
            return self.standing == .ready;
        }
    };

    /// `short`: the first resource the record consumes that the agent cannot pay.
    pub const Generator = struct {
        standing: GeneratorStanding,
        short: ?roster.Resource = null,
        /// Game-seconds accumulated toward the cycle, and the cycle's length.
        progress: f32,
        total: f32,

        pub fn ready(self: Generator) bool {
            return self.standing == .ready;
        }

        /// How far through its cycle, in [0, 1].
        pub fn fraction(self: Generator) f32 {
            if (self.total <= 0) return 1;
            return @min(@max(self.progress / self.total, 0), 1);
        }
    };

    /// By verb index; null: the agent does not hold the verb.
    verbs: [roster.max_actions]?Verb = @splat(null),
    /// By building index; null: not buildable, or the agent has no holdings.
    builds: [roster.max_buildings]?Build = @splat(null),
    /// By verb index; null: not a held generator verb.
    generators: [roster.max_actions]?Generator = @splat(null),

    /// Agent `e`'s quotes at the run's difficulty, or null when it has no vigor.
    pub fn of(w: *const World, res: *const Resources, e: Entity) ?Quotes {
        if (!w.has(e, comp.Vigor)) return null;
        var out: Quotes = undefined;
        fill(w, e, &res.catalog, res.config, res.sim.difficulty, &out);
        return out;
    }

    /// Write every slot of agent `e`'s quotes at difficulty `d`: the verbs the catalog has, its
    /// generator verbs, then its buildings; every slot past the catalog's records is null.
    pub fn fill(w: *const World, e: Entity, cat: *const Catalog, cfg: res_mod.Config, d: res_mod.Difficulty, out: *Quotes) void {
        out.* = .{};
        for (0..cat.actions.len) |i| {
            const ai: u16 = @intCast(i);
            const vq = actions.quote(w, e, cat, cfg, d, ai) orelse continue;
            out.verbs[i] = .{
                .standing = vq.standing,
                .short = vq.short,
                .quality = vq.quality,
            };
        }
        for (0..cat.actions.len) |i| {
            const ai: u16 = @intCast(i);
            const gq = capital.generator_quote(w, e, cat, cfg, d, ai) orelse continue;
            out.generators[i] = .{
                .standing = gq.standing,
                .short = gq.short,
                .progress = gq.progress,
                .total = gq.total,
            };
        }
        for (0..cat.buildings.len) |i| {
            const bi: u16 = @intCast(i);
            if (capital.quote(w, e, cat, d, bi)) |bq| out.builds[i] = .{
                .standing = bq.standing,
                .short = bq.short,
                .count = bq.count,
                .reach = bq.reach,
            };
        }
    }
};

/// The views worked out since the world last changed, one slot each: the agent last asked
/// about and what was worked out for it, null when it had none. `schedule.tick` clears it when
/// the tick ends, and the fixture harness when it has seeded the world (`pages.prepare`): the
/// world changes nowhere else between two reads. The page build asks for one agent a frame, so
/// one slot each is enough.
pub const Cache = struct {
    outlook: ?Slot(Outlook) = null,
    quotes: ?Slot(Quotes) = null,

    pub fn clear(self: *Cache) void {
        self.* = .{};
    }
};

fn Slot(comptime T: type) type {
    return struct { agent: Entity, value: ?T };
}

/// Agent `e`'s condition band, or null when it has no vigor.
pub fn condition(w: *const World, res: *const Resources, e: Entity) ?Condition {
    const vigor = w.get(e, comp.Vigor) orelse return null;
    return Condition.ofVigor(&res.config, vigor);
}

/// Agent `e`'s outlook (`Outlook.of`), worked out on the first ask since the world last changed.
pub fn outlook(w: *const World, res: *Resources, e: Entity) ?Outlook {
    if (res.cache.outlook) |s| if (s.agent == e) return s.value;
    const value = Outlook.of(w, &res.config, e);
    res.cache.outlook = .{ .agent = e, .value = value };
    return value;
}

/// Agent `e`'s quotes (`Quotes.of`), worked out on the first ask since the world last changed.
pub fn quotes(w: *const World, res: *Resources, e: Entity) ?Quotes {
    if (res.cache.quotes) |*s| if (s.agent == e) return s.value;
    const value = Quotes.of(w, res, e);
    res.cache.quotes = .{ .agent = e, .value = value };
    return value;
}

// ============================ Tests =====================================================

const testing = std.testing;

test "a band is the vigor fraction against the two thresholds, and a crossing a change of band" {
    const cfg = Config{};
    var vigor = comp.Vigor{ .v = 10, .max = 10 };
    const rested = Condition.ofVigor(&cfg, &vigor);
    try testing.expectEqual(Condition.Band.alive, rested.band);
    try testing.expect(Condition.crossing(rested, rested) == null);
    vigor.v = 3.4; // below the WEARY 35%
    const weary = Condition.ofVigor(&cfg, &vigor);
    try testing.expectEqual(Condition.Crossing{ .from = .alive, .to = .weary }, Condition.crossing(rested, weary).?);
    vigor.v = 1.0; // below the SPENT 12%
    const spent = Condition.ofVigor(&cfg, &vigor);
    try testing.expectEqual(Condition.Crossing{ .from = .weary, .to = .spent }, Condition.crossing(weary, spent).?);
    try testing.expectEqual(Condition.Crossing{ .from = .spent, .to = .alive }, Condition.crossing(spent, rested).?);
}

test "wearied is a fall out of alive, and nothing else" {
    try testing.expect(Condition.wearied(.{ .from = .alive, .to = .weary }));
    try testing.expect(Condition.wearied(.{ .from = .alive, .to = .spent }));
    try testing.expect(!Condition.wearied(.{ .from = .weary, .to = .spent }));
    try testing.expect(!Condition.wearied(.{ .from = .weary, .to = .alive }));
    try testing.expect(!Condition.wearied(null));
}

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

test "a cached view is worked out on the first ask and kept until the cache is cleared" {
    var w = try World.init(testing.allocator);
    defer w.deinit();
    var res = Resources{};
    const e = w.spawn(.{ comp.Vigor{ .v = 5, .max = 10 }, comp.InventoryFood{ .v = 4, .quality = 1, .spoils = 0 }, comp.Metabolism{} });
    const once = outlook(&w, &res, e).?;
    w.get(e, comp.InventoryFood).?.v = 0;
    try testing.expectEqual(once, outlook(&w, &res, e).?); // the world moved, the cache did not
    res.cache.clear();
    try testing.expect(outlook(&w, &res, e).?.recovery == .no_food);
    try testing.expect(outlook(&w, &res, w.spawn(.{})) == null); // no body, nothing to project
}

test "Quotes answers what the rules answer, slot by slot" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = Resources{ .catalog = try roster.load(testing.allocator, roster.shipped, null) };
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = w.spawn(.{
        comp.Vigor{ .v = 10, .max = 10 },
        comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0 },
        comp.InventoryBiomass{ .v = 0 },
        comp.Buildings{},
        comp.Generators{},
        comp.Granted{},
    });
    const bed = cat.buildingIndex("wire_snares").?;
    const garden = cat.actionIndex("tend_garden").?;
    const fish = cat.actionIndex("fish").?;
    @import("./rules/stacks.zig").set(&w, cat, e, cat.goodIndex("spear").?, 1);
    @import("./rules/stacks.zig").set(&w, cat, e, cat.goodIndex("fish_rod").?, 1); // the rod opens Fish, whose bait is short
    w.get(e, comp.Buildings).?.count[cat.buildingIndex("farm_bed").?] = 1;

    const got = Quotes.of(&w, &res, e).?;
    for (0..cat.actions.len) |i| {
        const want = actions.quote(&w, e, cat, res.config, .temperate, @intCast(i));
        try testing.expectEqual(want == null, got.verbs[i] == null);
        if (want) |v| {
            try testing.expectEqual(v.standing, got.verbs[i].?.standing);
            try testing.expectEqual(v.quality, got.verbs[i].?.quality);
        }
        try testing.expectEqual(capital.generator_quote(&w, e, cat, res.config, .temperate, @intCast(i)) == null, got.generators[i] == null);
    }
    for (0..cat.buildings.len) |i| {
        const want = capital.quote(&w, e, cat, .temperate, @intCast(i));
        try testing.expectEqual(want == null, got.builds[i] == null);
        if (want) |b| {
            try testing.expectEqual(b.standing, got.builds[i].?.standing);
            try testing.expectEqual(b.count, got.builds[i].?.count);
            try testing.expectEqual(b.reach, got.builds[i].?.reach);
        }
    }
    for (cat.actions.len..roster.max_actions) |i| try testing.expect(got.verbs[i] == null);

    // The short slot names the resource that is short.
    const fish_q = got.verbs[fish].?;
    try testing.expectEqual(Quotes.VerbStanding.short, fish_q.standing);
    try testing.expectEqual(roster.Resource.biomass, fish_q.short.?);
    const bed_q = got.builds[bed].?;
    try testing.expectEqual(Quotes.BuildStanding.short, bed_q.standing);
    try testing.expectEqual(roster.Resource.biomass, bed_q.short.?);
    try testing.expectEqual(Quotes.GeneratorStanding.charging, got.generators[garden].?.standing);
}
