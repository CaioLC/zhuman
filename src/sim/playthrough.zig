//! A scripted Act I: the whole schedule ticked from a new run to the shelter, driven only by the
//! intents a page writes (`BeginLabor`, `BeginBuild`, `SetRation`, `Barter`), under three simple
//! policies, one for each way of making a living (`Path`):
//!
//! - the **generalist** buys the fishing rod and the hatchet, makes its own food and its own
//!   materials, and trades with the passerby for nothing but tools;
//! - the **fisher** buys the rod and then the net, fishes beyond what it eats and sells the
//!   surplus for the materials it builds with;
//! - the **woodcutter** buys the hatchet and then the work gloves, and with the gloves splits
//!   wood beyond what it builds with and buys its food.
//!
//! All three build a camp bare-handed first (no passerby comes before it), save for their tools,
//! raise the same goods in the same order, eat the ration their food's price supports, and
//! leave the generators uncollected. Deterministic — the run's prng is seeded.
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
const stacks = @import("./queries/stacks.zig");
const effects = @import("./queries/effects.zig");
const market = @import("./queries/market.zig");
const res_mod = @import("./res.zig");
const dist = @import("./kernel/dist.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Resources = res_mod.Resources;

/// A way of making a living in Act I.
const Path = enum { generalist, fisher, woodcutter };

/// A tool the passerby carries: its ware on the board and its good in the roster.
const Tool = struct { ware: res_mod.market.Ware, good: []const u8 };

const rod = Tool{ .ware = .fish_hook, .good = "fish_rod" };
const net = Tool{ .ware = .fish_net, .good = "fish_net" };
const hatchet = Tool{ .ware = .whetstone, .good = "hatchet" };
const gloves = Tool{ .ware = .work_gloves, .good = "work_gloves" };

/// The tools a path buys, in order.
fn toolsOf(path: Path) []const Tool {
    return switch (path) {
        .generalist => &.{ rod, hatchet },
        .fisher => &.{ rod, net },
        .woodcutter => &.{ hatchet, gloves },
    };
}

/// One step of the camp: a building to raise, or a good to make by its recipe.
const Step = union(enum) {
    build: []const u8,
    make: []const u8,
};

/// The steps every path takes, in order; the shelter follows once its unlock passes. The first
/// two are the cheapest camp, which brings the passerby; the shelter's gates and its count of
/// buildings ask for the rest.
const build_order = [_]Step{
    .{ .build = "leaf_bed" },
    .{ .build = "root_cellar" },
    .{ .make = "sandals" },
    .{ .make = "rope_bag" },
    .{ .build = "farm_bed" },
    .{ .build = "wire_snares" },
    .{ .build = "coop" },
};

/// The verb that makes good `id`: the first whose yield names it.
fn recipeOf(cat: *const roster.Catalog, id: []const u8) u16 {
    for (cat.actions, 0..) |a, ai| for (a.output.items) |it| {
        if (std.mem.eql(u8, it.id, id)) return @intCast(ai);
    };
    unreachable;
}

/// Whether step `s` is done: the building raised, or the good held.
fn stepDone(w: *const World, e: Entity, cat: *const roster.Catalog, s: Step) bool {
    return switch (s) {
        .build => |id| capital.buildingCount(w, e, cat.buildingIndex(id).?) > 0,
        .make => |id| capital.owns(w, e, cat, id),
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

fn push(res: *Resources, fact: anytype) void {
    _ = res.events.writer(@TypeOf(fact)).push(fact);
}

/// What the agent holds that the policies read.
const Kit = struct {
    rod: bool,
    net: bool,
    hatchet: bool,
    gloves: bool,

    fn of(goods: *const stacks.Held, cat: *const roster.Catalog) Kit {
        return .{
            .rod = owns(goods, cat, rod.good),
            .net = owns(goods, cat, net.good),
            .hatchet = owns(goods, cat, hatchet.good),
            .gloves = owns(goods, cat, gloves.good),
        };
    }

    fn fishes(self: Kit) bool {
        return self.rod or self.net;
    }

    fn chops(self: Kit) bool {
        return self.hatchet;
    }
};

fn owns(goods: *const stacks.Held, cat: *const roster.Catalog, id: []const u8) bool {
    return goods.has(cat.goodIndex(id).?);
}

/// The mean units of `resource` a verb yields the holder of `goods` and `blds` for a unit of
/// energy, on the terms those and the run's difficulty make of it (`effects.terms`).
fn perEnergy(cat: *const roster.Catalog, goods: *const stacks.Held, blds: ?*const comp.Buildings, d: res_mod.Difficulty, verb: []const u8, comptime resource: []const u8) f32 {
    const terms = effects.terms(cat, goods, blds, cat.actionIndex(verb).?, d);
    const draw = @field(terms.output, resource) orelse return 0;
    return dist.stats(draw.asDist()).mean / terms.consumes.energy;
}

/// The food a unit of energy brings the agent on `path` with `kit`: what it catches or gathers,
/// or for a woodcutter what its wood buys at the passerby's asking rate.
fn foodPerEnergy(cat: *const roster.Catalog, goods: *const stacks.Held, blds: ?*const comp.Buildings, d: res_mod.Difficulty, path: Path, kit: Kit) f32 {
    const gathered = perEnergy(cat, goods, blds, d, if (kit.fishes()) "fish" else "forage", "food");
    if (path != .woodcutter or !kit.gloves) return gathered;
    return @max(gathered, perEnergy(cat, goods, blds, d, "chop_wood", "biomass") / res_mod.market.food_ask);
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
    const sched = res_mod.market.Schedule{};
    const cycle = sched.gap_days + sched.approach_days + sched.linger_days + sched.depart_days;
    const food_a_day = sched.satchel[@backingInt(res_mod.market.Ware.food)] * 0.8 / cycle;
    return @max(cfg.metabolism_rate_min, food_a_day / base_rate);
}

/// One decision, between two ticks, written as the intents a page writes. It asks the gates
/// itself, `capital.quote` for the building it weighs and `actions.quote` for a verb it begins,
/// and reads the band from `Config.condition`.
fn decide(w: *const World, res: *Resources, e: Entity, path: Path) void {
    const cat = &res.catalog;
    const vigor = w.get(e, comp.Vigor).?;
    const larder = w.get(e, comp.InventoryFood).?;
    const food = larder.v;
    const biomass = w.get(e, comp.InventoryBiomass).?.v;
    const held = stacks.of(w, e);
    const goods = &held;
    const blds = w.get(e, comp.Buildings);
    const band = res.config.condition(vigor.v / vigor.max);
    const met = w.get(e, comp.Metabolism).?;
    const kit = Kit.of(goods, cat);

    // Eat what the food's price supports; with next to nothing in the larder, the meagerest
    // ration starves slowest.
    // The woodcutter's larder is bought once the gloves make wood cheap enough to live on; it
    // eats no more than the passerby carries.
    const buying = path == .woodcutter and kit.gloves;
    const priced_ration = rationFor(&res.config, met.base_rate, foodPerEnergy(cat, goods, blds, res.sim.difficulty, path, kit));
    const ration = if (buying) @min(priced_ration, suppliedRation(&res.config, met.base_rate)) else priced_ration;
    const rate: f32 = if (food < 0.5) res.config.metabolism_rate_min else ration;
    if (met.rate != rate) push(res, events.SetRation{ .agent = e, .rate = rate });
    const eats_a_day = met.base_rate * rate;

    // The next step: the first of the order not done, then the shelter. A step is a building to
    // raise (`t`) or a good to make (`make`), and `cost` is the materials it asks.
    var next: ?Step = null;
    for (build_order) |step| if (!stepDone(w, e, cat, step)) {
        next = step;
        break;
    };
    const shelter = cat.buildingIndex("shelter").?;
    const t: ?u16 = if (next) |step| switch (step) {
        .build => |id| cat.buildingIndex(id).?,
        .make => null,
    } else shelter;
    const make: ?u16 = if (next) |step| switch (step) {
        .make => |id| recipeOf(cat, id),
        .build => null,
    } else null;
    const cost: f32 = if (t) |b| effects.price(cat, b, res.sim.difficulty).biomass else effects.terms(cat, goods, blds, make.?, res.sim.difficulty).consumes.biomass;
    const roofing = next == null;
    const unlock = cat.buildings[shelter].unlock.?;
    // What the roof asks of the larder: its floor, what a rest to its vigor eats at this
    // ration's recovery, and a margin.
    const rest_days = @max(0, unlock.vigor_abs - vigor.v) / res.config.regen(rate, larder.quality);
    const roof_larder = unlock.food + rest_days * eats_a_day + shelter_margin;

    // The next tool of the path not yet owned.
    var next_tool: ?Tool = null;
    for (toolsOf(path)) |tool| if (!owns(goods, cat, tool.good)) {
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
                const tool_keep: f32 = if (next_tool) |tool| market.tool_price(tool.ware).food * market.modifier(res_mod.market.passerby_swing) + 1 else 0;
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
                const purse = if (roofing) @max(0, biomass - effects.price(cat, shelter, res.sim.difficulty).biomass) else biomass;
                const lots: u16 = @intFromFloat(@min(short, @min(@floor(purse / price), @as(f32, @floatFromInt(q.stock)))));
                if (lots > 0 and food < want - 1) push(res, events.Barter{ .agent = e, .quote = q, .lots = lots });
            },
        }
    }

    if (w.has(e, comp.Busy)) return;

    // Once the camp stands, every material saves for the path's tools before anything else is
    // built: a tool pays for itself sooner than a bed does.
    const camp = capital.buildingsOwned(w, e, cat) >= (res_mod.market.Schedule{}).camp_kinds;
    const saving = camp and next_tool != null;
    if (!saving) {
        if (t) |b| if (capital.quote(w, e, cat, res.sim.difficulty, b)) |q| switch (q.standing) {
            .ready => return push(res, events.BeginBuild{ .agent = e, .bi = b }),
            // The order is on hand and only the body is short: rest until it is not.
            .energy => if (food >= food_floor) return,
            else => {},
        };
        if (make) |m| if (actions.quote(w, e, cat, res.config, res.sim.difficulty, m)) |q| switch (q.standing) {
            .ready => return begin(w, res, e, m),
            .energy => if (food >= food_floor) return,
            else => {},
        };
    }

    // Food is fished while the bait can be paid, and foraged otherwise.
    const fish = cat.actionIndex("fish").?;
    const baited = kit.fishes() and biomass >= effects.terms(cat, goods, blds, fish, res.sim.difficulty).consumes.biomass;
    const gather = if (baited) fish else cat.actionIndex("forage").?;
    const labor = cat.actionIndex(if (kit.chops()) "chop_wood" else "scavenge").?;
    // What the path does for materials: the fisher fishes for sale while the catch will sell.
    const selling = path == .fisher and kit.fishes();
    const work = if (selling and food < catch_cap) gather else labor;
    // Saving for a tool, the larder holds the food the tool costs once its materials are in
    // hand: held any sooner it only rots.
    const dearest = market.modifier(res_mod.market.passerby_swing);
    const tool_food: f32 = if (saving and biomass >= market.tool_price(next_tool.?.ware).biomass * dearest) market.tool_price(next_tool.?.ware).food * dearest + 1 else 0;
    // A bought larder is gathered for only when a visit is too far off.
    const floor: f32 = @max(tool_food, if (buying) bought_floor else food_floor);
    const roof = effects.price(cat, shelter, res.sim.difficulty).biomass;
    const for_shelter = roofing and biomass >= roof;

    // Rested work only: a weary body yields less, so it waits for the larder to restore it.
    if (band != .alive and food >= 0.5) return;
    if (for_shelter) {
        // Materials in hand: fill the larder, then rest to the vigor the roof asks. A
        // woodcutter splits the wood the shortfall will cost, and with that in hand forages.
        if (food >= roof_larder) return; // resting
        const paid_for = biomass >= roof + (roof_larder - food) * res_mod.market.food_ask * dearest;
        return begin(w, res, e, if (buying and !paid_for and food >= bought_floor) labor else gather);
    }
    if (food < floor) return begin(w, res, e, gather);
    // A woodcutter with its next build and its next larder paid for has wood enough: it forages.
    if (buying and biomass >= cost + eats_a_day * bought_days * res_mod.market.food_ask * dearest) return begin(w, res, e, gather);
    begin(w, res, e, work);
}

/// Begin verb `ai` when its quote is ready (`actions.quote`) and the body is rested enough to
/// lock a full yield (or the larder is empty, when foraging cannot wait).
fn begin(w: *const World, res: *Resources, e: Entity, ai: u16) void {
    const v = actions.quote(w, e, &res.catalog, res.config, res.sim.difficulty, ai) orelse return;
    if (!v.ready()) return;
    const vigor = w.get(e, comp.Vigor).?;
    const starving = w.get(e, comp.InventoryFood).?.v < 0.5;
    if (!starving and vigor.v < res.config.weary_frac * vigor.max) return;
    // And with vigor to spare after the work is paid: a body worked to its last breath dies of
    // the first missed meal.
    const held = stacks.of(w, e);
    const energy = effects.terms(&res.catalog, &held, w.get(e, comp.Buildings), ai, res.sim.difficulty).consumes.energy;
    if (!starving and vigor.v - energy < vigor_reserve) return;
    push(res, events.BeginLabor{ .agent = e, .ai = ai });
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
        out.food = w.get(e, comp.InventoryFood).?.v;
        out.materials = w.get(e, comp.InventoryBiomass).?.v;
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
