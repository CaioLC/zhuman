//! The debug poke handler: the developer's door. The template audit harness
//! (`pages/debug_page.zig`) sets one component of an agent to a sample value through a `DebugPoke`
//! event, and the fixture harness (`pages/fixture.zig`) seeds a whole screen state through the
//! same door, so both hold only `*const World`. A poke is never refused, and a poke at an agent
//! without the component (or with no agent at all) changes nothing.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const tags = @import("../tags.zig");
const roster = @import("../formats/roster.zig");
const res_mod = @import("../res.zig");
const holdings = @import("../queries/holdings.zig");
const States = @import("../state.zig").States;
const hours_to_secs = @import("../kernel/time.zig").hours_to_secs;

const World = ecs.World;
const Entity = ecs.Entity;
const Catalog = roster.Catalog;

pub fn poke(
    w: *World,
    res: ecs.Res(.{ Catalog, res_mod.Config }),
    res_mut: ecs.ResMut(.{ res_mod.Time, res_mod.Log, States }),
    debug_pokes: ecs.EventReader(events.DebugPoke, .debug),
) void {
    const cat: *const Catalog, const cfg: *const res_mod.Config = res.get();
    const time: *res_mod.Time, const log: *res_mod.Log, const states: *States = res_mut.get();
    while (debug_pokes.next()) |it| switch (it.what) {
        .vigor => |v| if (w.get(it.agent, comp.Vigor)) |vigor| {
            vigor.v = v.v;
            vigor.max = v.max;
            // A poke is not something that happened to the body: its condition comes off, and the
            // `condition` system gives it again at what the new vigor says, unsaid.
            w.remove(it.agent, comp.Condition);
        },
        .rate => |r| if (w.get(it.agent, comp.Metabolism)) |met| {
            met.rate = cfg.clampMetabolism(r);
        },
        .good => |g| if (w.has(it.agent, comp.Holdings)) {
            // Its entity for the good, kept at zero once spent, or a new one from the definition.
            const n: f32 = @floatFromInt(g.count);
            if (holdings.find(w, it.agent, g.good)) |held| {
                w.get(held, comp.Owner).?.amount = n;
            } else if (n > 0) switch (g.good) {
                inline else => |t| _ = roster.spawn_good(w, cat, ecs.TagType(t), it.agent, n),
            };
        },
        .generator_mode => |g| if (generatorOf(w, it.agent, g.building) != null) {
            runOf(w, g.building).mode = g.mode;
        },
        .attach => |a| if (generatorOf(w, it.agent, a.building)) |gen| {
            if (a.slot) |slot| if (slot >= gen.v.len) continue;
            runOf(w, a.building).attached = a.slot;
        },
        .busy => |b| if (w.has(it.agent, comp.Vigor)) {
            const id = switch (b.doing) {
                .labor, .build => |named| named,
            };
            const r = roster.find_recipe(cat, id.slice()) orelse continue;
            const total = hours_to_secs(r.cost.hours, time.secs_per_day);
            if (w.has(it.agent, comp.Busy)) w.remove(it.agent, comp.Busy);
            w.add(it.agent, comp.Busy{ .doing = b.doing, .total = total, .remaining = total * b.left });
        },
        .day => |d| {
            time.elapsed = dayStart(time.secs_per_day, d);
            log.now = time.elapsed;
        },
        .clear_log => {
            const now = log.now;
            log.* = .{ .now = now };
        },
        .log_line => |l| {
            const now = log.now;
            log.now = dayStart(time.secs_per_day, l.day) + hours_to_secs(l.hour, time.secs_per_day);
            log.push(l.tone, l.slice());
            log.now = now;
        },
        .state => |s| states.set(s),
        .hold => time.dt = 0,
    };
}

/// The recipes `building` runs, when it is a generator the agent holds; else null.
fn generatorOf(w: *const World, agent: Entity, building: Entity) ?*const comp.Generator {
    if (building >= ecs.MAX_ENTITIES) return null;
    const owner = w.get(building, comp.Owner) orelse return null;
    if (owner.holder != agent) return null;
    return w.get(building, comp.Generator);
}

/// The run of generator `building`, added off when it has none.
fn runOf(w: *World, building: Entity) *comp.GeneratorRun {
    if (!w.has(building, comp.GeneratorRun)) w.add(building, comp.GeneratorRun{});
    return w.get(building, comp.GeneratorRun).?;
}

/// Game-seconds at the start of in-game day `day`, counted from 1.
fn dayStart(secs_per_day: f32, day: u32) f32 {
    return @as(f32, @floatFromInt(day -| 1)) * secs_per_day;
}

// ============================ Tests ==========================================

const testing = std.testing;
const Id = @import("../kernel/text.zig").Id;

fn shipped() !Catalog {
    return roster.load(testing.allocator, roster.shipped, null);
}

test "a poke sets the named component, the rate clamped into the band, and a generator's mode and recipe" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{ .catalog = try shipped() };
    defer res.catalog.deinit();
    res.events.update();
    const e = w.spawn(.{ comp.Vigor{}, comp.Condition.weary, comp.Metabolism{}, comp.Holdings{} });
    const bed = w.spawn(.{ comp.Owner{ .holder = e, .amount = 1 }, comp.Generator{ .v = &.{ "tend_garden", "make_flour" } } });
    const poker = res.events.writer(events.DebugPoke);
    _ = poker.push(.{ .agent = e, .what = .{ .vigor = .{ .v = 14.4, .max = 15 } } });
    _ = poker.push(.{ .agent = e, .what = .{ .rate = 99 } });
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .good = .Sandals, .count = 3 } } });
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .good = .Shack, .count = 1 } } });
    _ = poker.push(.{ .agent = e, .what = .{ .generator_mode = .{ .building = bed, .mode = .auto } } });
    _ = poker.push(.{ .agent = e, .what = .{ .attach = .{ .building = bed, .slot = 1 } } });
    ecs.run(&w, &res, poke);
    try testing.expectEqual(comp.Vigor{ .v = 14.4, .max = 15 }, w.get(e, comp.Vigor).?.*);
    try testing.expect(!w.has(e, comp.Condition)); // off, for the `condition` system to give again
    try testing.expectEqual(res.config.metabolism_rate_max, w.get(e, comp.Metabolism).?.rate);
    try testing.expectEqual(@as(f32, 3), holdings.amount(&w, e, .Sandals));
    try testing.expectEqual(@as(f32, 1), holdings.amount(&w, e, .Shack)); // a building is a good
    try testing.expect(w.has(holdings.find(&w, e, .Shack).?, tags.Building)); // spawned from its definition
    try testing.expectEqual(comp.GeneratorRun{ .attached = 1, .mode = .auto, .progress = 0 }, w.get(bed, comp.GeneratorRun).?.*);
    // Read once: a second run applies nothing again.
    w.get(e, comp.Vigor).?.v = 1;
    ecs.run(&w, &res, poke);
    try testing.expectEqual(@as(f32, 1), w.get(e, comp.Vigor).?.v);
    // Back to none, and a good held set to nothing stays its holder's entity, at zero.
    const sandals = holdings.find(&w, e, .Sandals).?;
    _ = poker.push(.{ .agent = e, .what = .{ .attach = .{ .building = bed, .slot = null } } });
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .good = .Sandals, .count = 0 } } });
    ecs.run(&w, &res, poke);
    try testing.expectEqual(@as(?u8, null), w.get(bed, comp.GeneratorRun).?.attached);
    try testing.expectEqual(@as(f32, 0), w.get(sandals, comp.Owner).?.amount);
}

test "a poke at a missing agent or a missing component changes nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{ .catalog = try shipped() };
    defer res.catalog.deinit();
    res.events.update();
    const e = w.spawn(.{comp.Vigor{}});
    const gone = w.spawn(.{ comp.Vigor{}, comp.Holdings{} });
    const theirs = w.spawn(.{ comp.Owner{ .holder = gone, .amount = 1 }, comp.Generator{ .v = &.{"tend_garden"} } });
    const mine = w.spawn(.{ comp.Owner{ .holder = e, .amount = 1 }, comp.Generator{ .v = &.{"tend_garden"} } });
    w.despawn(gone);
    const poker = res.events.writer(events.DebugPoke);
    _ = poker.push(.{ .agent = gone, .what = .{ .vigor = .{ .v = 9, .max = 9 } } });
    _ = poker.push(.{ .agent = gone, .what = .{ .good = .{ .good = .Sandals, .count = 1 } } });
    _ = poker.push(.{ .agent = e, .what = .{ .rate = 2 } });
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .good = .Sandals, .count = 1 } } }); // no agent
    _ = poker.push(.{ .agent = e, .what = .{ .generator_mode = .{ .building = theirs, .mode = .on } } });
    _ = poker.push(.{ .agent = e, .what = .{ .generator_mode = .{ .building = e, .mode = .on } } });
    _ = poker.push(.{ .agent = e, .what = .{ .attach = .{ .building = mine, .slot = 1 } } }); // no such slot
    _ = poker.push(.{ .agent = e, .what = .{ .busy = .{ .doing = .{ .labor = Id.of("no_such_recipe").? }, .left = 1 } } });
    ecs.run(&w, &res, poke);
    try testing.expectEqual(comp.Vigor{}, w.get(e, comp.Vigor).?.*);
    try testing.expect(!w.has(e, comp.Metabolism));
    try testing.expect(holdings.find(&w, e, .Sandals) == null);
    try testing.expect(holdings.find(&w, gone, .Sandals) == null);
    try testing.expect(!w.has(theirs, comp.GeneratorRun));
    try testing.expect(!w.has(mine, comp.GeneratorRun));
    try testing.expect(!w.has(e, comp.GeneratorRun));
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expect(w.get(gone, comp.Vigor) == null);
}

test "the run's pokes set the clock, the log and the state" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    res.events.update();
    const e = w.spawn(.{comp.Vigor{}});
    res.log.push(.normal, "Before the poke.");
    const poker = res.events.writer(events.DebugPoke);
    _ = poker.push(.{ .agent = e, .what = .{ .day = 4 } });
    _ = poker.push(.{ .agent = e, .what = .clear_log });
    _ = poker.push(.{ .agent = e, .what = .{ .log_line = .of(3, 6, .warn, "Cold.") } });
    _ = poker.push(.{ .agent = e, .what = .{ .state = .act_two } });
    ecs.run(&w, &res, poke);

    const spd = res.time.secs_per_day;
    try testing.expectEqual(3 * spd, res.time.elapsed);
    // The log holds the poked line alone, stamped at its own time; the clock is the day's.
    try testing.expectEqual(@as(usize, 1), res.log.count);
    try testing.expectEqual(@as(u64, 1), res.log.pushed);
    try testing.expectEqualStrings("Cold.", res.log.get(0).text());
    try testing.expectEqual(@import("../kernel/log.zig").Tone.warn, res.log.get(0).tone);
    try testing.expectEqual(2 * spd + hours_to_secs(6, spd), res.log.get(0).at);
    try testing.expectEqual(res.time.elapsed, res.log.now);
    // The state is a request the next tick applies.
    try testing.expect(res.states.in(.title));
    try testing.expectEqual(@as(?@TypeOf(res.states.current), .act_two), res.states.next);
}

test "a busy poke replaces the work in progress, the fraction left of its recipe's hours" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{ .catalog = try shipped() };
    defer res.catalog.deinit();
    res.events.update();
    const e = w.spawn(.{ comp.Vigor{}, comp.Busy{ .doing = .{ .labor = Id.of("forage").? }, .total = 10, .remaining = 1 } });
    const doing = comp.Busy.Doing{ .build = Id.of("make_root_cellar").? };
    _ = res.events.writer(events.DebugPoke).push(.{ .agent = e, .what = .{ .busy = .{ .doing = doing, .left = 0.5 } } });
    ecs.run(&w, &res, poke);
    const b = w.get(e, comp.Busy).?;
    try testing.expectEqual(doing, b.doing);
    const hours = roster.find_recipe(&res.catalog, "make_root_cellar").?.cost.hours;
    try testing.expectEqual(hours_to_secs(hours, res.time.secs_per_day), b.total);
    try testing.expectEqual(b.total * 0.5, b.remaining);
}
