//! A scripted Act I: the whole schedule ticked from a new run to the shelter, driven only by the
//! events a page writes, under one policy. Deterministic, since the run's prng is seeded.
//!
//! The test measures rather than judges: it plays the policy on every seed up to a cap of simulated
//! days and prints the outcomes. It fails only when the script itself breaks.

const std = @import("std");
const ecs = @import("./ecs.zig");
const comp = @import("./components.zig");
const tag = @import("./tags.zig");
const events = @import("./events.zig");
const roster = @import("./formats/roster.zig");
const schedule = @import("./schedule.zig");
const actions = @import("./queries/actions.zig");
const capital = @import("./queries/capital.zig");
const holdings = @import("./queries/holdings.zig");
const effects = @import("./queries/effects.zig");
const generators = @import("./queries/generators.zig");
const res_mod = @import("./res.zig");
const dist = @import("./kernel/dist.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Tag = ecs.Tag;
const Resources = res_mod.Resources;
const Catalog = roster.Catalog;
const Recipe = roster.Recipe;

/// One step of the camp, by its recipe's id: a building to raise, or a good to make on the
/// generator that runs its recipe (the Shack).
const Step = union(enum) {
    build: []const u8,
    make: []const u8,

    fn recipe(self: Step, cat: *const Catalog) *const Recipe {
        return switch (self) {
            inline else => |id| roster.find_recipe(cat, id).?,
        };
    }
};

/// The steps the policy takes, in order; the shelter follows once they are done. The first two
/// are the cheapest buildings; the shelter's gates ask for the leaf bed, the rope bag and the
/// firepit.
const build_order = [_]Step{
    .{ .build = "make_wire_snares" },
    .{ .build = "make_farm_bed" },
    .{ .make = "make_leaf_bed" },
    .{ .make = "make_sandals" },
    .{ .make = "make_rope_bag" },
    .{ .make = "make_firepit" },
};

/// The tag of what recipe `r` yields: the building it raises, or the good it makes.
fn yieldOf(cat: *const Catalog, r: *const Recipe) Tag {
    return roster.tag_of(roster.find_good_named(cat, r.output.items[0].name).?);
}

/// Whether step `s` is done: the building raised, or the good held.
fn stepDone(w: *const World, e: Entity, cat: *const Catalog, s: Step) bool {
    const t = yieldOf(cat, s.recipe(cat));
    return switch (s) {
        .build => capital.buildingCount(w, e, t) > 0,
        .make => capital.owns(w, e, cat, t),
    };
}

/// The larder the policy keeps before it works for materials: thin enough that it gathers food.
const food_floor: f32 = 8;
/// What the policy keeps above the shelter's larder and what a rest to its vigor eats, against
/// spoilage while it rests.
const shelter_margin: f32 = 1.5;
/// The vigor a policy keeps after paying for a piece of work.
const vigor_reserve: f32 = 2.0;
/// The highest ration a policy eats at: beyond it the curve returns next to nothing.
const ration_cap: f32 = 2.0;

fn player(w: *const World) ?Entity {
    var e: Entity = 0;
    while (e < w.next_id) : (e += 1) {
        if (w.has(e, tag.Player) and w.has(e, comp.Vigor)) return e;
    }
    return null;
}

fn push(res: *Resources, ev: anytype) void {
    _ = res.events.writer(@TypeOf(ev)).push(ev);
}

/// The tools the agent holds that the policy reads.
const Kit = struct {
    rod: bool,
    net: bool,
    hatchet: bool,

    fn of(w: *const World, e: Entity, cat: *const Catalog) Kit {
        return .{
            .rod = capital.owns(w, e, cat, .FishingRod),
            .net = capital.owns(w, e, cat, .FishingNet),
            .hatchet = capital.owns(w, e, cat, .Hatchet),
        };
    }

    fn fishes(self: Kit) bool {
        return self.rod or self.net;
    }

    fn chops(self: Kit) bool {
        return self.hatchet;
    }
};

/// The mean amount of the stockpile `C` counts (`comp.Food` for food) that verb `verb` yields for
/// a unit of energy, on the terms the run's difficulty makes of it (`effects.terms`): over the
/// goods it yields, each draw's mean times what one unit counts for.
fn perEnergy(cat: *const Catalog, d: res_mod.Difficulty, verb: []const u8, comptime C: type) f32 {
    const terms = effects.terms(roster.find_recipe(cat, verb).?, d);
    var yield: f32 = 0;
    for (terms.output.items) |it| {
        const g = roster.find_good_named(cat, it.name) orelse continue;
        const per = g.component(C) orelse continue;
        yield += dist.stats(it.draw.scaledBy(terms.yield)).mean * per.v;
    }
    return yield / terms.cost.energy;
}

/// The food a unit of energy brings the agent with `kit`: what it catches or gathers.
fn foodPerEnergy(cat: *const Catalog, d: res_mod.Difficulty, kit: Kit) f32 {
    return perEnergy(cat, d, if (kit.fishes()) "go_fish" else "forage", comp.Food);
}

/// The ration at which one more unit of food stops paying for the energy it takes to get, for
/// food that costs `1 / food_per_energy`: where the recovery curve's slope (`Config.regen`)
/// meets that price.
fn rationFor(cfg: *const res_mod.Config, base_rate: f32, food_per_energy: f32) f32 {
    const k = -@log(1.0 - cfg.regen_at_normal);
    const slope_at_zero = cfg.regen_full_per_day * k; // vigor a day per unit of ration
    const price = base_rate / food_per_energy; // energy a day per unit of ration
    if (slope_at_zero <= price) return cfg.metabolism_rate_min;
    return std.math.clamp(@log(slope_at_zero / price) / k, cfg.metabolism_rate_min, ration_cap);
}

/// One decision, between two ticks, written as the events a page writes. It asks the gates
/// itself, `capital.quote` for the building it weighs, `generators.quote` for the Shack and
/// `actions.quote` for a verb it begins, and reads the body's condition (`comp.Condition`).
fn decide(w: *const World, res: *Resources, e: Entity) void {
    const cat = &res.catalog;
    const d = res.settings.difficulty;
    const vigor = w.get(e, comp.Vigor).?;
    const food = holdings.total(w, e, comp.Food);
    const biomass = holdings.total(w, e, comp.Biomass);
    const band = actions.conditionOf(w, e);
    const met = w.get(e, comp.Metabolism).?;
    const kit = Kit.of(w, e, cat);

    // Eat what the food's price supports; with next to nothing in the larder, the meagerest
    // ration starves slowest.
    const ration = rationFor(&res.config, met.base_rate, foodPerEnergy(cat, d, kit));
    const rate: f32 = if (food < 0.5) res.config.metabolism_rate_min else ration;
    if (met.rate != rate) push(res, events.RationSet{ .agent = e, .rate = rate });
    const eats_a_day = met.base_rate * rate;

    // The next step: the first of the order not done, then the shelter. A step is a building to
    // raise (`build`) or a good to make (`make`), each by its recipe.
    var next: ?Step = null;
    for (build_order) |step| if (!stepDone(w, e, cat, step)) {
        next = step;
        break;
    };
    const shelter = roster.find_recipe(cat, "make_shelter").?;
    const build: ?*const Recipe = if (next) |step| switch (step) {
        .build => step.recipe(cat),
        .make => null,
    } else shelter;
    const make: ?*const Recipe = if (next) |step| switch (step) {
        .make => step.recipe(cat),
        .build => null,
    } else null;
    const roofing = next == null;
    const roof = effects.price(shelter, d);
    // What the roof asks of the larder: what its build's hours eat, what a rest to the vigor its
    // energy asks eats at this ration's recovery, and a margin.
    const rest_days = @max(0, roof.energy - vigor.v) / res.config.regen(rate);
    const roof_larder = (roof.hours / 24 + rest_days) * eats_a_day + shelter_margin;

    // The Shack makes the next good beside the body's work.
    const resting = if (make != null) tend(w, res, e, make.?) else false;

    if (w.has(e, comp.Busy)) return;

    if (build) |r| if (capital.quote(w, e, cat, d, r)) |q| switch (q.standing) {
        // The roof waits for its larder, which `for_shelter` below fills.
        .ready => if (!roofing or food >= roof_larder) return push(res, events.ActionBegin{ .entity = e, .recipe = roster.id_of(r) }),
        // The order is on hand and only the body is short: rest until it is not.
        .energy => if (food >= food_floor) return,
        else => {},
    };
    if (resting and food >= food_floor) return;

    // Food is fished while the bait can be paid, and foraged otherwise.
    const baited = kit.fishes() and biomass >= effects.terms(roster.find_recipe(cat, "go_fish").?, d).cost.biomass;
    const gather: []const u8 = if (baited) "go_fish" else "forage";
    const labor: []const u8 = if (kit.chops()) "chop_wood" else "scavenge";
    const for_shelter = roofing and biomass >= roof.biomass;

    // Rested work only: a weary body yields less, so it waits for the larder to restore it.
    if (band != .well and food >= 0.5) return;
    if (for_shelter) {
        // Materials in hand: fill the larder, then rest to the vigor the roof asks.
        if (food >= roof_larder) return; // resting
        return begin(w, res, e, gather);
    }
    if (food < food_floor) return begin(w, res, e, gather);
    begin(w, res, e, labor);
}

/// Make the good recipe `r` yields on the generator that runs it, as the generator's tile and the
/// recipe dialog write it: attach the recipe, switch the generator on, and collect the cycle once
/// it is ready. The generator is the agent's unit of the building whose `Generator` lists `r` (the
/// Shack), and it runs beside the body's work. Returns whether the body rests: the cycle is ready
/// and only the body is short of its energy.
fn tend(w: *const World, res: *Resources, e: Entity, r: *const Recipe) bool {
    const cat = &res.catalog;
    const building = holdings.find(w, e, roster.tag_of(roster.generator_of(cat, r.id).?)) orelse return false;
    const gen = w.get(building, comp.Generator) orelse return false;
    const slot: u8 = for (gen.v, 0..) |id, i| {
        if (std.mem.eql(u8, id, r.id)) break @intCast(i);
    } else return false;
    const run: comp.GeneratorRun = if (w.get(building, comp.GeneratorRun)) |it| it.* else .{};
    const attached = generators.running(gen, run);
    if (attached == null or attached.? != slot) {
        push(res, events.GeneratorAttach{ .agent = e, .building = building, .slot = slot });
    } else if (run.mode == .off) {
        push(res, events.GeneratorToggle{ .agent = e, .building = building });
    } else if (generators.quote(w, cat, &res.config, res.settings.difficulty, building)) |q| switch (q.standing) {
        .ready => push(res, events.GeneratorCollect{ .agent = e, .building = building }),
        .energy => return true,
        .off, .charging => {},
    };
    return false;
}

/// Begin verb `id` when its quote is ready (`actions.quote`) and the body is rested enough to
/// lock a full yield (or the larder is empty, when foraging cannot wait).
fn begin(w: *const World, res: *Resources, e: Entity, id: []const u8) void {
    const r = roster.find_recipe(&res.catalog, id).?;
    const v = actions.quote(w, e, &res.catalog, res.config, res.settings.difficulty, r) orelse return;
    if (!v.ready()) return;
    const vigor = w.get(e, comp.Vigor).?;
    const starving = holdings.total(w, e, comp.Food) < 0.5;
    if (!starving and vigor.v < res.config.weary_frac * vigor.max) return;
    // And with vigor to spare after the work is paid: a body worked to its last breath dies of
    // the first missed meal.
    if (!starving and vigor.v - v.verb.cost.energy < vigor_reserve) return;
    push(res, events.ActionBegin{ .entity = e, .recipe = roster.id_of(r) });
}

/// How a scripted run ended: the day the shelter stood, or where it stopped.
const Outcome = struct {
    /// The in-game day the shelter stood; null when it did not by the cap, or the body died.
    stood: ?f32,
    died: bool,
    day: f32,
    vigor: f32,
    food: f32,
    materials: f32,
    kinds: u32,
};

/// Play Act I from a new run, the run's prng seeded with `seed`, until the shelter stands, the
/// body dies, or `days` pass.
fn play(seed: u64, days: f32) !Outcome {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = Resources{ .catalog = try roster.load(std.testing.allocator, roster.shipped, null) };
    defer res.catalog.deinit();
    res.random.prng = std.Random.DefaultPrng.init(seed);

    // A new run, as the title's button writes it: the next tick enters Act I and spawns the
    // player at the spawn baselines (`run.begin_run`: its start food, 10 vigor, forage and
    // scavenge).
    push(&res, events.RunBegin{});
    schedule.tick(&w, &res);
    schedule.tick(&w, &res);
    try std.testing.expect(res.states.in(.act_one));
    const e = player(&w).?;

    const spd = res.config.secs_per_day;
    res.time.dt = spd / 400; // 3.6 in-game minutes a tick
    var out = Outcome{ .stood = null, .died = false, .day = 0, .vigor = 0, .food = 0, .materials = 0, .kinds = 0 };
    while (res.time.elapsed < days * spd) {
        decide(&w, &res, e);
        schedule.tick(&w, &res);
        if (!w.has(e, comp.Vigor)) {
            out.died = true;
            break;
        }
        if (capital.ownsMilestone(&w, e, &res.catalog, .act_one)) {
            out.stood = res.time.elapsed / spd;
            break;
        }
    }
    out.day = res.time.elapsed / spd;
    if (!out.died) {
        out.vigor = w.get(e, comp.Vigor).?.v;
        out.food = holdings.total(&w, e, comp.Food);
        out.materials = holdings.total(&w, e, comp.Biomass);
        out.kinds = capital.buildingsOwned(&w, e, &res.catalog);
    }
    return out;
}

/// The seeds the policy is played on.
const seeds = [_]u64{ 0x5eed, 1, 2, 3, 4, 5, 6, 7 };
/// The simulated days a run is played at most, far past any run that finishes, so a script
/// that stalls ends instead of hanging. A run that reaches it is reported, not failed.
const cap_days: f32 = 400;

/// What the runs came to over the seeds.
const Tally = struct {
    stood: u32 = 0,
    sum: f32 = 0,
    min: f32 = std.math.inf(f32),
    max: f32 = 0,
    died: u32 = 0,
    death_days: [seeds.len]f32 = undefined,
    capped: u32 = 0,

    fn add(self: *Tally, out: Outcome) void {
        if (out.stood) |day| {
            self.stood += 1;
            self.sum += day;
            self.min = @min(self.min, day);
            self.max = @max(self.max, day);
        } else if (out.died) {
            self.death_days[self.died] = out.day;
            self.died += 1;
        } else self.capped += 1;
    }
};

const row_format = "{s:<11} {s:>5}  {s:>6} {s:>6} {s:>6}  {s:>4}  {s:<24} {s:>6}\n";

/// The table's row: the runs that stood the shelter and the days they did, the deaths and their
/// days, and the runs that reached the cap.
fn printRow(t: *const Tally) void {
    var cells: [6][8]u8 = undefined;
    const stood = std.fmt.bufPrint(&cells[0], "{d}/{d}", .{ t.stood, seeds.len }) catch unreachable;
    const mean = if (t.stood == 0) "-" else std.fmt.bufPrint(&cells[1], "{d:.1}", .{t.sum / @as(f32, @floatFromInt(t.stood))}) catch unreachable;
    const min = if (t.stood == 0) "-" else std.fmt.bufPrint(&cells[2], "{d:.1}", .{t.min}) catch unreachable;
    const max = if (t.stood == 0) "-" else std.fmt.bufPrint(&cells[3], "{d:.1}", .{t.max}) catch unreachable;
    const died = std.fmt.bufPrint(&cells[4], "{d}", .{t.died}) catch unreachable;
    const capped = std.fmt.bufPrint(&cells[5], "{d}", .{t.capped}) catch unreachable;
    var buf: [seeds.len * 7]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    for (t.death_days[0..t.died], 0..) |day, i| w.print("{s}{d:.1}", .{ if (i == 0) "" else " ", day }) catch break;
    const deaths = if (t.died == 0) "-" else w.buffered();
    std.debug.print(row_format, .{ "policy", stood, mean, min, max, died, deaths, capped });
}

test "the policy plays Act I on every seed and reports the day it stands the shelter or dies" {
    std.debug.print("\nAct I playthrough: {d} seeds, cap {d:.0} days\n", .{ seeds.len, cap_days });
    std.debug.print(row_format, .{ "", "stood", "mean", "min", "max", "died", "death days", "capped" });
    var t: Tally = .{};
    var outs: [seeds.len]Outcome = undefined;
    for (seeds, &outs) |seed, *out| {
        out.* = try play(seed, cap_days);
        t.add(out.*);
    }
    printRow(&t);
    for (seeds, outs) |seed, out| if (out.stood == null and !out.died) {
        std.debug.print("  seed {d} reached the cap: vigor {d:.1} food {d:.1} materials {d:.1} kinds {d}\n", .{ seed, out.vigor, out.food, out.materials, out.kinds });
    };
}

test "the ration a policy eats rises with how cheaply its food comes" {
    const cfg = res_mod.Config{};
    const base = (comp.Metabolism{}).base_rate;
    const dear = rationFor(&cfg, base, 1.0);
    const cheap = rationFor(&cfg, base, 2.5);
    const cheaper = rationFor(&cfg, base, 5.0);
    try std.testing.expect(dear < cheap and cheap < cheaper);
    try std.testing.expect(dear >= cfg.metabolism_rate_min and cheaper <= ration_cap);
    // Food that costs more energy than it can ever restore is worth the least a body eats.
    try std.testing.expectEqual(cfg.metabolism_rate_min, rationFor(&cfg, base, 0.01));
}
