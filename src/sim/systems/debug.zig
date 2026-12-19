//! The debug poke handler: the developer's door. The template audit harness
//! (`pages/debug_page.zig`) sets one component of an agent to a sample value through a `DebugPoke`
//! event, and the fixture harness (`pages/fixture.zig`) seeds a whole screen state through the
//! same door, so both hold only `*const World`. A poke is a developer's door, not a decision: it
//! is never refused, and a poke at an agent without the component (or with no agent at all)
//! changes nothing.
//!
//! `rate` is clamped into the configured band by `Config.clampMetabolism`, as `SetRation` is;
//! `good` sets one good's count, `building` one building's (adding the component when the agent
//! has none), and `settle` then lets their effects follow (`capital.settle`), so a harness sets
//! several counts and settles once. `generator_mode` sets the mode of one of the agent's
//! generators, as the toggle's cycle would leave it, adding its `GeneratorRun` when it has none.
//! `stock` moves one resource's balance to its amount (`ledger.move`); `attach` and `recipe_mode`
//! set what a generator building runs and the mode of a recipe in `comp.Generators`; `busy`
//! replaces the work in progress with the verb or building named, its total the record's hours;
//! `reach_seen` marks seen what `track_reach` would announce of the agent's listed buildings now.
//!
//! The run's variants set `Sim`: the clock (`day`, the log's `now` with it), the log (`clear_log`,
//! then `log_line`, each line stamped at its own time and the log's clock left as it was), the
//! passerby (`present` visit 1, with `market.Schedule`'s full satchel), the merchant, the neighbour
//! book (seeded when it is not, as `neighbour_deal` seeds it), the Exchange and the population;
//! `state` requests a transition, as a detector does. `hold` zeroes the tick's `time.dt`: the
//! `update` set still runs, as `schedule.tick` decided at the top of the tick, and spends no time.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const res_mod = @import("../res.zig");
const capital = @import("../queries/capital.zig");
const capital_sys = @import("./capital.zig");
const effects = @import("../queries/effects.zig");
const ledger = @import("../queries/ledger.zig");
const ledger_sys = @import("./ledger.zig");
const neighbours = @import("./neighbours.zig");
const Catalog = @import("../roster.zig").Catalog;
const Resource = @import("../roster.zig").Resource;
const States = @import("../state.zig").States;

const World = ecs.World;

pub fn poke(
    w: *World,
    cat: *const Catalog,
    cfg: *const res_mod.Config,
    sim: *res_mod.Sim,
    states: *States,
    time: *res_mod.Time,
    debug_pokes: ecs.EventReader(events.DebugPoke, .debug),
) void {
    while (debug_pokes.next()) |it| switch (it.what) {
        .food => |v| if (w.get(it.agent, comp.InventoryFood)) |food| {
            food.v = v;
        },
        .vigor => |v| if (w.get(it.agent, comp.Vigor)) |vigor| {
            vigor.v = v.v;
            vigor.max = v.max;
        },
        .rate => |r| if (w.get(it.agent, comp.Metabolism)) |met| {
            met.rate = cfg.clampMetabolism(r);
        },
        .biomass => |v| if (w.get(it.agent, comp.InventoryBiomass)) |stock| {
            stock.v = v;
        },
        .good => |g| if (w.has(it.agent, comp.Granted) and g.gi < cat.goods.len) {
            @import("./stacks.zig").set(w, cat, it.agent, g.gi, @floatFromInt(g.count));
        },
        .building => |b| {
            if (!w.has(it.agent, comp.Buildings)) w.add(it.agent, comp.Buildings{});
            const blds = w.get(it.agent, comp.Buildings).?;
            if (b.bi < blds.count.len) blds.count[b.bi] = b.count;
        },
        .settle => if (w.has(it.agent, comp.Granted)) capital_sys.settle(w, it.agent, cat),
        .generator_mode => |g| if (g.building < ecs.MAX_ENTITIES and w.has(g.building, comp.Generator)) {
            const owner = w.get(g.building, comp.Owner) orelse continue;
            if (owner.holder != it.agent) continue;
            if (!w.has(g.building, comp.GeneratorRun)) w.add(g.building, comp.GeneratorRun{});
            w.get(g.building, comp.GeneratorRun).?.mode = g.mode;
        },
        .stock => |s| if (std.enums.fromInt(Resource, s.item)) |r| {
            _ = ledger_sys.move(w, it.agent, r, s.n - ledger.balance(w, it.agent, r));
        },
        .attach => |a| if (w.get(it.agent, comp.Generators)) |gens| {
            if (a.bi < gens.attached.len) gens.attached[a.bi] = a.ai;
        },
        .recipe_mode => |r| if (w.get(it.agent, comp.Generators)) |gens| {
            if (r.ai < gens.mode.len) gens.mode[r.ai] = r.mode;
        },
        .busy => |b| if (w.has(it.agent, comp.Vigor)) {
            const hours = switch (b.doing) {
                .labor => |ai| if (ai < cat.actions.len) cat.actions[ai].input.consumes.hours else continue,
                .build => |bi| if (bi < cat.buildings.len) cat.buildings[bi].input.consumes.hours else continue,
            };
            const total = res_mod.hours_to_secs(hours, cfg.secs_per_day);
            if (w.has(it.agent, comp.Busy)) w.remove(it.agent, comp.Busy);
            w.add(it.agent, comp.Busy{ .doing = b.doing, .total = total, .remaining = total * b.left, .quality = 1 });
        },
        .reach_seen => for (0..cat.buildings.len) |bi| {
            const price = effects.price(cat, bi, sim.difficulty);
            if (capital.listed(w, it.agent, cat, @intCast(bi), 1) and ledger.affords(w, it.agent, cat, &price, 1)) sim.reach_seen[bi] = true;
        },
        .day => |d| {
            sim.elapsed = dayStart(cfg, d);
            sim.log.now = sim.elapsed;
        },
        .clear_log => {
            const now = sim.log.now;
            sim.log = .{ .now = now };
        },
        .log_line => |l| {
            const now = sim.log.now;
            sim.log.now = dayStart(cfg, l.day) + res_mod.hours_to_secs(l.hour, cfg.secs_per_day);
            sim.log.push(l.tone, l.text[0..@min(l.len, l.text.len)]);
            sim.log.now = now;
        },
        .passerby => |p| sim.encounter = switch (p) {
            .absent => .{},
            .present => present: {
                const sched = res_mod.market.Schedule{};
                break :present .{ .phase = .present, .id = 1, .remaining = sched.linger_days * cfg.secs_per_day, .stock = sched.satchel };
            },
        },
        .merchant => |m| {
            sim.merchant.present = m.present;
            sim.merchant.remaining = m.days * cfg.secs_per_day;
            sim.merchant.taken = m.taken;
        },
        .neighbours => if (!sim.neighbours.seeded) neighbours.seed(&sim.neighbours, res_mod.neighbours.people),
        .exchange => |x| sim.exchange = x,
        .population => |p| sim.population = p,
        .state => |s| states.set(s),
        .hold => time.dt = 0,
    };
}

/// Game-seconds at the start of in-game day `day`, counted from 1.
fn dayStart(cfg: *const res_mod.Config, day: u32) f32 {
    return @as(f32, @floatFromInt(day -| 1)) * cfg.secs_per_day;
}

// ============================ Tests ==========================================

const testing = std.testing;

test "a poke sets the named component, the rate clamped into the band" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    res.events.update();
    const e = w.spawn(.{ comp.Vigor{}, comp.InventoryFood{}, comp.InventoryBiomass{}, comp.Metabolism{}, comp.Granted{}, comp.Buildings{} });
    const bed = w.spawn(.{ comp.Owner{ .holder = e, .amount = 1 }, comp.Generator{ .v = &.{"tend_garden"} } });
    const poker = res.events.writer(events.DebugPoke);
    _ = poker.push(.{ .agent = e, .what = .{ .food = 7.8 } });
    _ = poker.push(.{ .agent = e, .what = .{ .vigor = .{ .v = 14.4, .max = 15 } } });
    _ = poker.push(.{ .agent = e, .what = .{ .rate = 99 } });
    _ = poker.push(.{ .agent = e, .what = .{ .biomass = 31 } });
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .gi = 2, .count = 3 } } });
    _ = poker.push(.{ .agent = e, .what = .{ .generator_mode = .{ .building = bed, .mode = .auto } } });
    ecs.run(&w, &res, poke);
    try testing.expectEqual(@as(f32, 7.8), w.get(e, comp.InventoryFood).?.v);
    try testing.expectEqual(comp.Vigor{ .v = 14.4, .max = 15 }, w.get(e, comp.Vigor).?.*);
    try testing.expectEqual(res.config.metabolism_rate_max, w.get(e, comp.Metabolism).?.rate);
    try testing.expectEqual(@as(f32, 31), w.get(e, comp.InventoryBiomass).?.v);
    try testing.expectEqual(@as(f32, 3), @import("../queries/stacks.zig").amount(&w, e, 2));
    try testing.expectEqual(comp.GeneratorRun.Mode.auto, w.get(bed, comp.GeneratorRun).?.mode);
    // Read once: a second run applies nothing again.
    w.get(e, comp.InventoryFood).?.v = 1;
    ecs.run(&w, &res, poke);
    try testing.expectEqual(@as(f32, 1), w.get(e, comp.InventoryFood).?.v);
}

test "a poke at a missing agent or a missing component changes nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    res.events.update();
    const e = w.spawn(.{comp.Vigor{}});
    const gone = w.spawn(.{comp.InventoryFood{}});
    const theirs = w.spawn(.{ comp.Owner{ .holder = gone, .amount = 1 }, comp.Generator{ .v = &.{"tend_garden"} } });
    w.despawn(gone);
    const poker = res.events.writer(events.DebugPoke);
    _ = poker.push(.{ .agent = gone, .what = .{ .food = 9 } });
    _ = poker.push(.{ .agent = e, .what = .{ .food = 9 } });
    _ = poker.push(.{ .agent = e, .what = .{ .rate = 2 } });
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .gi = 0, .count = 1 } } });
    _ = poker.push(.{ .agent = e, .what = .settle });
    _ = poker.push(.{ .agent = e, .what = .{ .generator_mode = .{ .building = theirs, .mode = .on } } });
    _ = poker.push(.{ .agent = e, .what = .{ .generator_mode = .{ .building = e, .mode = .on } } });
    ecs.run(&w, &res, poke);
    try testing.expectEqual(comp.Vigor{}, w.get(e, comp.Vigor).?.*);
    try testing.expect(!w.has(e, comp.InventoryFood));
    try testing.expect(!w.has(e, comp.Metabolism));
    try testing.expect(!w.has(e, comp.Granted));
    try testing.expect(!w.has(theirs, comp.GeneratorRun));
    try testing.expect(!w.has(e, comp.GeneratorRun));
    try testing.expect(w.get(gone, comp.InventoryFood) == null);
}

test "the run's pokes set the clock, the log, the visitors, the book, the Exchange, the population and the state" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    res.events.update();
    const e = w.spawn(.{comp.Vigor{}});
    var line: @FieldType(events.DebugPoke.What, "log_line") = .{ .day = 3, .hour = 6, .tone = .warn, .len = 5, .text = @splat(0) };
    @memcpy(line.text[0..5], "Cold.");
    var taken: @FieldType(res_mod.market.MerchantVisit, "taken") = @splat(0);
    taken[1] = 2;
    res.sim.log.push(.normal, "Before the poke.");
    const poker = res.events.writer(events.DebugPoke);
    _ = poker.push(.{ .agent = e, .what = .{ .day = 4 } });
    _ = poker.push(.{ .agent = e, .what = .clear_log });
    _ = poker.push(.{ .agent = e, .what = .{ .log_line = line } });
    _ = poker.push(.{ .agent = e, .what = .{ .passerby = .present } });
    _ = poker.push(.{ .agent = e, .what = .{ .merchant = .{ .present = false, .days = 1, .taken = taken } } });
    _ = poker.push(.{ .agent = e, .what = .neighbours });
    _ = poker.push(.{ .agent = e, .what = .{ .exchange = .{ .standing = true } } });
    _ = poker.push(.{ .agent = e, .what = .{ .population = 520 } });
    _ = poker.push(.{ .agent = e, .what = .{ .state = .act_two } });
    ecs.run(&w, &res, poke);

    const spd = res.config.secs_per_day;
    try testing.expectEqual(3 * spd, res.sim.elapsed);
    // The log holds the poked line alone, stamped at its own time; the clock is the day's.
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    try testing.expectEqual(@as(u64, 1), res.sim.log.pushed);
    try testing.expectEqualStrings("Cold.", res.sim.log.get(0).text());
    try testing.expectEqual(@import("../log.zig").Tone.warn, res.sim.log.get(0).tone);
    try testing.expectEqual(2 * spd + res_mod.hours_to_secs(6, spd), res.sim.log.get(0).at);
    try testing.expectEqual(res.sim.elapsed, res.sim.log.now);
    // The passerby is here with a full satchel; the merchant away a day, two of lot 1 taken.
    const sched = res_mod.market.Schedule{};
    try testing.expectEqual(res_mod.market.Phase.present, res.sim.encounter.phase);
    try testing.expectEqual(sched.satchel, res.sim.encounter.stock);
    try testing.expect(!res.sim.merchant.present);
    try testing.expectEqual(spd, res.sim.merchant.remaining);
    try testing.expectEqual(taken, res.sim.merchant.taken);
    try testing.expect(res.sim.neighbours.seeded);
    try testing.expect(res.sim.exchange.standing);
    try testing.expectEqual(@as(f32, 520), res.sim.population);
    // The state is a request the next tick applies.
    try testing.expect(res.states.in(.title));
    try testing.expectEqual(@as(?@TypeOf(res.states.current), .act_two), res.states.next);

    // The absent passerby is a fresh encounter.
    _ = poker.push(.{ .agent = e, .what = .{ .passerby = .absent } });
    ecs.run(&w, &res, poke);
    try testing.expectEqual(res_mod.market.Encounter{}, res.sim.encounter);
}

test "a hold poke stills the tick's time, and the update set spends none" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{ .states = .{ .current = .act_one } };
    const e = w.spawn(.{ comp.Vigor{}, @import("../tags.zig").Player{} });
    // A frame's time, as the host sets it before the tick; the hold was written by the last build.
    res.time.dt = 0.05;
    _ = res.events.writer(events.DebugPoke).push(.{ .agent = e, .what = .hold });
    @import("../schedule.zig").tick(&w, &res);
    try testing.expectEqual(@as(f32, 0), res.time.dt);
    try testing.expectEqual(@as(f32, 0), res.sim.elapsed);
    // Without one, the next tick spends its time.
    res.time.dt = 0.05;
    @import("../schedule.zig").tick(&w, &res);
    try testing.expectEqual(@as(f32, 0.05), res.sim.elapsed);
}

test "a busy poke replaces the work in progress, the fraction left of its whole" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{ .catalog = try @import("../roster.zig").load(testing.allocator, @import("../roster.zig").shipped, null) };
    defer res.catalog.deinit();
    res.events.update();
    const e = w.spawn(.{ comp.Vigor{}, comp.Busy{ .doing = .{ .labor = 0 }, .total = 10, .remaining = 1, .quality = 0.5 } });
    _ = res.events.writer(events.DebugPoke).push(.{ .agent = e, .what = .{ .busy = .{ .doing = .{ .build = 0 }, .left = 0.5 } } });
    ecs.run(&w, &res, poke);
    const b = w.get(e, comp.Busy).?;
    try testing.expectEqual(comp.Busy.Doing{ .build = 0 }, b.doing);
    try testing.expect(b.total > 0);
    try testing.expectEqual(b.total * 0.5, b.remaining);
    try testing.expectEqual(@as(f32, 1), b.quality);
}
