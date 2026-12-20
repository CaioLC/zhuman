//! A scripted Act I: the whole schedule ticked from a new run to the shelter, driven only by the
//! events a page writes (`BeginLabor`, `BeginBuild`, `AttachRecipe`, `ToggleGenerator`,
//! `CollectGenerator`, `SetRation`, `Barter`), under three simple policies, one for each way of
//! making a living (`Path`):
//!
//! - the **generalist** buys the fishing rod and the hatchet, makes its own food and its own
//!   materials, and trades with the passerby for nothing but tools;
//! - the **fisher** buys the rod and then the net, fishes beyond what it eats and sells the
//!   surplus for the materials it builds with;
//! - the **woodcutter** buys the hatchet and then the work gloves, and with the gloves splits
//!   wood beyond what it builds with and buys its food.
//!
//! All three build a camp bare-handed first (no passerby comes before it), save for their tools,
//! raise the same buildings and make the same goods on the Shack in the same order, eat the ration
//! their food's price supports, and leave the other generators uncollected. A policy reads its
//! food and its materials as stockpiles, each the total of the goods that count toward it.
//! Deterministic — the run's prng is seeded.
//!
//! The test measures rather than judges: it plays each path on every seed up to a cap of
//! simulated days and prints, per path, how many runs stood the shelter and on which day
//! (mean, min, max), how many died and on which day, and how many reached the cap. How long the
//! act takes is balance, read from that table; the test fails only when the script itself
//! breaks.

const std = @import("std");
const ecs = @import("./ecs.zig");
const comp = @import("./components.zig");
const tag = @import("./tags.zig");
const events = @import("./events.zig");
const roster = @import("./roster.zig");
const schedule = @import("./schedule.zig");
const actions = @import("./queries/actions.zig");
const capital = @import("./queries/capital.zig");
const holdings = @import("./queries/holdings.zig");
const effects = @import("./queries/effects.zig");
const generators = @import("./queries/generators.zig");
const market = @import("./queries/market.zig");
const res_mod = @import("./res.zig");
const market_mod = @import("./market.zig");
const dist = @import("./kernel/dist.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Tag = ecs.Tag;
const Resources = res_mod.Resources;
const Catalog = roster.Catalog;
const Recipe = roster.Recipe;

/// A way of making a living in Act I.
const Path = enum { generalist, fisher, woodcutter };

/// A tool the passerby carries: its ware on the board and its good's tag.
const Tool = struct { ware: market_mod.Ware, good: Tag };

const rod = Tool{ .ware = .fish_hook, .good = .FishingRod };
const net = Tool{ .ware = .fish_net, .good = .FishingNet };
const hatchet = Tool{ .ware = .whetstone, .good = .Hatchet };
const gloves = Tool{ .ware = .work_gloves, .good = .WorkGloves };

/// The tools a path buys, in order.
fn toolsOf(path: Path) []const Tool {
    return switch (path) {
        .generalist => &.{ rod, hatchet },
        .fisher => &.{ rod, net },
        .woodcutter => &.{ hatchet, gloves },
    };
}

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

/// The steps every path takes, in order; the shelter follows once they are done. The first two
/// are the cheapest camp, which brings the passerby; the shelter's gates ask for the leaf bed, the
/// rope bag and the firepit.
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

/// The larder a path keeps before it works for materials: thin enough that it gathers food.
const food_floor: f32 = 8;
/// The larder a woodcutter forages below between visits: it buys its food, and forages only
/// when a visit is too far off.
const bought_floor: f32 = 3;
/// The days of eating a woodcutter buys ahead: a gap between visits and a margin for rot.
const bought_days: f32 = 3;
/// The larder above which a fisher stops fishing for sale: more than a visit takes rots first.
const catch_cap: f32 = 40;
/// What a path keeps above the shelter's larder and what a rest to its vigor eats, against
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

/// What the agent holds that the policies read.
const Kit = struct {
    rod: bool,
    net: bool,
    hatchet: bool,
    gloves: bool,

    fn of(w: *const World, e: Entity, cat: *const Catalog) Kit {
        return .{
            .rod = capital.owns(w, e, cat, rod.good),
            .net = capital.owns(w, e, cat, net.good),
            .hatchet = capital.owns(w, e, cat, hatchet.good),
            .gloves = capital.owns(w, e, cat, gloves.good),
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

/// The food a unit of energy brings the agent on `path` with `kit`: what it catches or gathers,
/// or for a woodcutter what its wood buys at the passerby's asking rate.
fn foodPerEnergy(cat: *const Catalog, d: res_mod.Difficulty, path: Path, kit: Kit) f32 {
    const gathered = perEnergy(cat, d, if (kit.fishes()) "go_fish" else "forage", comp.Food);
    if (path != .woodcutter or !kit.gloves) return gathered;
    return @max(gathered, perEnergy(cat, d, "chop_wood", comp.Biomass) / market_mod.food_ask);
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

/// The ration the passerby's satchel can feed between two visits, a fifth of it left to rot.
fn suppliedRation(cfg: *const res_mod.Config, base_rate: f32) f32 {
    const sched = market_mod.Schedule{};
    const cycle = sched.gap_days + sched.approach_days + sched.linger_days + sched.depart_days;
    const food_a_day = sched.satchel[@backingInt(market_mod.Ware.food)] * 0.8 / cycle;
    return @max(cfg.metabolism_rate_min, food_a_day / base_rate);
}

/// One decision, between two ticks, written as the events a page writes. It asks the gates
/// itself, `capital.quote` for the building it weighs, `generators.quote` for the Shack and
/// `actions.quote` for a verb it begins, and reads the band from `Config.condition`.
fn decide(w: *const World, res: *Resources, e: Entity, path: Path) void {
    const cat = &res.catalog;
    const d = res.sim.difficulty;
    const vigor = w.get(e, comp.Vigor).?;
    const food = holdings.total(w, e, comp.Food);
    const biomass = holdings.total(w, e, comp.Biomass);
    const band = res.config.condition(vigor.v / vigor.max);
    const met = w.get(e, comp.Metabolism).?;
    const kit = Kit.of(w, e, cat);

    // Eat what the food's price supports; with next to nothing in the larder, the meagerest
    // ration starves slowest.
    // The woodcutter's larder is bought once the gloves make wood cheap enough to live on; it
    // eats no more than the passerby carries.
    const buying = path == .woodcutter and kit.gloves;
    const priced_ration = rationFor(&res.config, met.base_rate, foodPerEnergy(cat, d, path, kit));
    const ration = if (buying) @min(priced_ration, suppliedRation(&res.config, met.base_rate)) else priced_ration;
    const rate: f32 = if (food < 0.5) res.config.metabolism_rate_min else ration;
    if (met.rate != rate) push(res, events.SetRation{ .agent = e, .rate = rate });
    const eats_a_day = met.base_rate * rate;

    // The next step: the first of the order not done, then the shelter. A step is a building to
    // raise (`build`) or a good to make (`make`), each by its recipe, and `cost` is the materials
    // it asks.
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
    const cost: f32 = if (build) |r| effects.price(r, d).biomass else effects.terms(make.?, d).cost.biomass;
    const roofing = next == null;
    const roof = effects.price(shelter, d);
    // What the roof asks of the larder: what its build's hours eat, what a rest to the vigor its
    // energy asks eats at this ration's recovery (at the larder's quality), and a margin.
    const quality = w.get(e, comp.InventoryFood).?.quality;
    const rest_days = @max(0, roof.energy - vigor.v) / res.config.regen(rate, quality);
    const roof_larder = (roof.hours / 24 + rest_days) * eats_a_day + shelter_margin;

    // The next tool of the path not yet owned.
    var next_tool: ?Tool = null;
    for (toolsOf(path)) |tool| if (!capital.owns(w, e, cat, tool.good)) {
        next_tool = tool;
        break;
    };

    const enc = &res.sim.encounter;
    if (market.dealable(enc)) {
        // The tool, as soon as it can be paid for.
        if (next_tool) |tool| {
            const q = market.buy_quote(enc, tool.ware);
            if (market.takeable(&q, enc, food, biomass)) push(res, events.Barter{ .agent = e, .quote = q, .lots = 1 });
        }
        switch (path) {
            .generalist => {},
            // The fisher sells what it holds above its own larder.
            .fisher => if (kit.fishes()) {
                const tool_keep: f32 = if (next_tool) |tool| market.tool_price(tool.ware).food * market.modifier(market_mod.passerby_swing) + 1 else 0;
                const keep = @max(tool_keep, if (roofing) roof_larder + food_floor else food_floor);
                const q = market.sell_quote(enc, .food);
                const spare = @floor(@max(0, food - keep));
                const lots: u16 = @intFromFloat(@min(spare, @as(f32, @floatFromInt(q.stock))));
                if (lots > 0) push(res, events.Barter{ .agent = e, .quote = q, .lots = lots });
            },
            // The woodcutter buys the days of eating ahead, or the roof's larder out of what
            // the roof itself leaves.
            .woodcutter => if (buying) {
                const want = if (roofing) roof_larder else eats_a_day * bought_days;
                const q = market.buy_quote(enc, .food);
                const price = q.give.qtyOf(.biomass);
                const short = @ceil(@max(0, want - food));
                const purse = if (roofing) @max(0, biomass - roof.biomass) else biomass;
                const lots: u16 = @intFromFloat(@min(short, @min(@floor(purse / price), @as(f32, @floatFromInt(q.stock)))));
                if (lots > 0 and food < want - 1) push(res, events.Barter{ .agent = e, .quote = q, .lots = lots });
            },
        }
    }

    // Once the camp stands, every material saves for the path's tools before anything else is
    // built or made: a tool pays for itself sooner than a bed does.
    const camp = capital.buildingsOwned(w, e, cat) >= (market_mod.Schedule{}).camp_kinds;
    const saving = camp and next_tool != null;
    // The Shack makes the next good beside the body's work.
    const resting = if (!saving and make != null) tend(w, res, e, make.?) else false;

    if (w.has(e, comp.Busy)) return;

    if (!saving) {
        if (build) |r| if (capital.quote(w, e, cat, d, r)) |q| switch (q.standing) {
            // The roof waits for its larder, which `for_shelter` below fills.
            .ready => if (!roofing or food >= roof_larder) return push(res, events.BeginBuild{ .agent = e, .recipe = roster.id_of(r) }),
            // The order is on hand and only the body is short: rest until it is not.
            .energy => if (food >= food_floor) return,
            else => {},
        };
        if (resting and food >= food_floor) return;
    }

    // Food is fished while the bait can be paid, and foraged otherwise.
    const baited = kit.fishes() and biomass >= effects.terms(roster.find_recipe(cat, "go_fish").?, d).cost.biomass;
    const gather: []const u8 = if (baited) "go_fish" else "forage";
    const labor: []const u8 = if (kit.chops()) "chop_wood" else "scavenge";
    // What the path does for materials: the fisher fishes for sale while the catch will sell.
    const selling = path == .fisher and kit.fishes();
    const work = if (selling and food < catch_cap) gather else labor;
    // Saving for a tool, the larder holds the food the tool costs once its materials are in
    // hand: held any sooner it only rots.
    const dearest = market.modifier(market_mod.passerby_swing);
    const tool_food: f32 = if (saving and biomass >= market.tool_price(next_tool.?.ware).biomass * dearest) market.tool_price(next_tool.?.ware).food * dearest + 1 else 0;
    // A bought larder is gathered for only when a visit is too far off.
    const floor: f32 = @max(tool_food, if (buying) bought_floor else food_floor);
    const for_shelter = roofing and biomass >= roof.biomass;

    // Rested work only: a weary body yields less, so it waits for the larder to restore it.
    if (band != .alive and food >= 0.5) return;
    if (for_shelter) {
        // Materials in hand: fill the larder, then rest to the vigor the roof asks. A
        // woodcutter splits the wood the shortfall will cost, and with that in hand forages.
        if (food >= roof_larder) return; // resting
        const paid_for = biomass >= roof.biomass + (roof_larder - food) * market_mod.food_ask * dearest;
        return begin(w, res, e, if (buying and !paid_for and food >= bought_floor) labor else gather);
    }
    if (food < floor) return begin(w, res, e, gather);
    // A woodcutter with its next build and its next larder paid for has wood enough: it forages.
    if (buying and biomass >= cost + eats_a_day * bought_days * market_mod.food_ask * dearest) return begin(w, res, e, gather);
    begin(w, res, e, work);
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
        push(res, events.AttachRecipe{ .agent = e, .building = building, .slot = slot });
    } else if (run.mode == .off) {
        push(res, events.ToggleGenerator{ .agent = e, .building = building });
    } else if (generators.quote(w, cat, &res.config, res.sim.difficulty, building)) |q| switch (q.standing) {
        .ready => push(res, events.CollectGenerator{ .agent = e, .building = building }),
        .energy => return true,
        .off, .charging => {},
    };
    return false;
}

/// Begin verb `id` when its quote is ready (`actions.quote`) and the body is rested enough to
/// lock a full yield (or the larder is empty, when foraging cannot wait).
fn begin(w: *const World, res: *Resources, e: Entity, id: []const u8) void {
    const r = roster.find_recipe(&res.catalog, id).?;
    const v = actions.quote(w, e, &res.catalog, res.config, res.sim.difficulty, r) orelse return;
    if (!v.ready()) return;
    const vigor = w.get(e, comp.Vigor).?;
    const starving = holdings.total(w, e, comp.Food) < 0.5;
    if (!starving and vigor.v < res.config.weary_frac * vigor.max) return;
    // And with vigor to spare after the work is paid: a body worked to its last breath dies of
    // the first missed meal.
    if (!starving and vigor.v - v.verb.cost.energy < vigor_reserve) return;
    push(res, events.BeginLabor{ .agent = e, .recipe = roster.id_of(r) });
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

/// Play Act I from a new run on `path`, the run's prng seeded with `seed`, until the shelter
/// stands, the body dies, or `days` pass.
fn play(path: Path, seed: u64, days: f32) !Outcome {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = Resources{ .catalog = try roster.load(std.testing.allocator, roster.shipped, null) };
    defer res.catalog.deinit();
    res.sim.prng = std.Random.DefaultPrng.init(seed);

    // A new run, as the title's button writes it: the next tick enters Act I and spawns the
    // player at the spawn baselines (`run.spawn_player`: the thin larder, 10 vigor, forage and
    // scavenge).
    push(&res, events.NewRun{});
    schedule.tick(&w, &res);
    schedule.tick(&w, &res);
    try std.testing.expect(res.states.in(.act_one));
    const e = player(&w).?;

    const spd = res.config.secs_per_day;
    res.time.dt = spd / 400; // 3.6 in-game minutes a tick
    var out = Outcome{ .stood = null, .died = false, .day = 0, .vigor = 0, .food = 0, .materials = 0, .kinds = 0 };
    while (res.sim.elapsed < days * spd) {
        decide(&w, &res, e, path);
        schedule.tick(&w, &res);
        if (!w.has(e, comp.Vigor)) {
            out.died = true;
            break;
        }
        if (capital.ownsMilestone(&w, e, &res.catalog, .act_one)) {
            out.stood = res.sim.elapsed / spd;
            break;
        }
    }
    out.day = res.sim.elapsed / spd;
    if (!out.died) {
        out.vigor = w.get(e, comp.Vigor).?.v;
        out.food = holdings.total(&w, e, comp.Food);
        out.materials = holdings.total(&w, e, comp.Biomass);
        out.kinds = capital.buildingsOwned(&w, e, &res.catalog);
    }
    return out;
}

/// The seeds every path is played on.
const seeds = [_]u64{ 0x5eed, 1, 2, 3, 4, 5, 6, 7 };
/// The simulated days a run is played at most, far past any run that finishes, so a script
/// that stalls ends instead of hanging. A run that reaches it is reported, not failed.
const cap_days: f32 = 400;

/// What a path's runs came to over the seeds.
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

/// One row of the table: the path, the runs that stood the shelter and the days they did, the
/// deaths and their days, and the runs that reached the cap.
fn printRow(path: Path, t: *const Tally) void {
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
    std.debug.print(row_format, .{ @tagName(path), stood, mean, min, max, died, deaths, capped });
}

test "each path plays Act I on every seed and reports the day it stands the shelter or dies" {
    std.debug.print("\nAct I playthrough: {d} seeds, cap {d:.0} days\n", .{ seeds.len, cap_days });
    std.debug.print(row_format, .{ "path", "stood", "mean", "min", "max", "died", "death days", "capped" });
    for (std.enums.values(Path)) |path| {
        var t: Tally = .{};
        var outs: [seeds.len]Outcome = undefined;
        for (seeds, &outs) |seed, *out| {
            out.* = try play(path, seed, cap_days);
            t.add(out.*);
        }
        printRow(path, &t);
        for (seeds, outs) |seed, out| if (out.stood == null and !out.died) {
            std.debug.print("  seed {d} reached the cap: vigor {d:.1} food {d:.1} materials {d:.1} kinds {d}\n", .{ seed, out.vigor, out.food, out.materials, out.kinds });
        };
    }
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
