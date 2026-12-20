//! The run's lifecycle: a `NewRun` event requests Act I (`new_run`, in every state's `handle`
//! set), entering Act I begins the run (`begin_run`, its `on_enter`), and a run with no player
//! left requests the game-over state (`detect_death`, after `despawn_dead` in each act). The
//! player's spawn lives here, so the world is empty until a run begins.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const res_mod = @import("../res.zig");
const roster = @import("../formats/roster.zig");
const States = @import("../state.zig").States;

const World = ecs.World;
const Entity = ecs.Entity;

/// The living player, if any.
const LivingPlayer = ecs.MaybeSingle(.{ Entity, comp.Vigor, ecs.With(tag.Player) });

/// The food a run's player holds from its first breath: a handful of berries (`goods.zon` says
/// how much food a berry is).
pub const start_food: struct { good: ecs.Tag, amount: f32 } = .{ .good = .Berries, .amount = 20 };

fn spawn_agent(world: *World) Entity {
    // Spawn from the components' authoritative default baselines (see `baselines.zig`)
    // rather than repeating literals — `Vigor{}` is rested at the ceiling, `Metabolism{}` eats
    // continuously at the meagerest ration — so the starting state has exactly one source.
    return world.spawn(.{
        comp.Vigor{}, // rested at the ceiling (10/10)
        comp.Metabolism{}, // eats continuously from the first breath (the meagerest ration)
        comp.Holdings{}, // the goods it holds, the buildings among them: none yet (`systems/holdings.zig`)
    });
}

/// Spawn an agent at the spawn baselines and tag it `Player`; a verb with no gate is its from
/// the first breath (`effects.held`).
/// `begin_run` calls it; a test that needs the player without a run calls it directly.
pub fn spawn_player(world: *World) Entity {
    const e = spawn_agent(world);
    world.add(e, tag.Player{});
    return e;
}

/// Read `NewRun` and request Act I. Several in one tick are one request; from Act I it is a
/// restart. Never refused.
pub fn new_run(new_runs: ecs.EventReader(events.NewRun, .run), states: *States) void {
    while (new_runs.next()) |_| states.set(.act_one);
}

/// Begin a fresh run, entering Act I: retire any living player (a settled actor is still alive
/// at a restart, so spawning over them would leave two), spawn the new one and deposit its
/// `start_food` (`holdings` lands it in the handle set that follows), reset `Sim` (the clock, the
/// log, the encounters; the prng carries over), make the difficulty the player has chosen the
/// run's from its first breath, and emit `RunBegun`.
pub fn begin_run(w: *World, sim: *res_mod.Sim, requested: *const res_mod.Requested, living: LivingPlayer, deposits: ecs.EventWriter(events.Deposit), begun: ecs.EventWriter(events.RunBegun)) void {
    if (living.get()) |entry| @import("./stacks.zig").despawnWith(w, entry[0]);
    _ = deposits.push(.{ .holder = spawn_player(w), .good = start_food.good, .amount = start_food.amount });
    sim.reset();
    sim.difficulty = requested.difficulty;
    _ = begun.push(.{});
}

/// Request the game-over state once no player remains. A transition already requested this
/// tick (a new run) stands.
pub fn detect_death(states: *States, living: LivingPlayer) void {
    if (living.get() == null and states.next == null) states.set(.game_over);
}

// ============================ Tests ==========================================

const testing = std.testing;
const effects = @import("../queries/effects.zig");
const holdings = @import("../queries/holdings.zig");

test "new_run requests Act I once for several events, and nothing without one" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    res.events.update();
    ecs.run(&w, &res, new_run);
    try testing.expectEqual(@as(?@TypeOf(res.states.current), null), res.states.next);
    _ = res.events.writer(events.NewRun).push(.{});
    _ = res.events.writer(events.NewRun).push(.{});
    ecs.run(&w, &res, new_run);
    try testing.expectEqual(@as(?@TypeOf(res.states.current), .act_one), res.states.next);
    try testing.expect(res.states.in(.title));
}

test "begin_run retires the living player, spawns one with its start food, resets Sim and emits RunBegun" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    res.events.update();
    const old = spawn_player(&w);
    res.sim.elapsed = 99;
    const prng_before = res.sim.prng;
    var cursor: u64 = 0;
    ecs.run(&w, &res, begin_run);

    try testing.expect(!w.has(old, comp.Vigor));
    const now = (LivingPlayer{ .world = &w }).get().?;
    try testing.expect(now[0] != old);
    try testing.expectEqual(@as(f32, 0), res.sim.elapsed);
    try testing.expectEqual(prng_before.s, res.sim.prng.s);
    try testing.expectEqual(@as(usize, 1), res.events.len(events.RunBegun));
    // Its food is on the way, for `holdings` to land.
    const r = res.events.readerAt(events.Deposit, &cursor);
    const food = r.next().?;
    try testing.expectEqual(now[0], food.holder);
    try testing.expectEqual(start_food.good, food.good);
    try testing.expectEqual(start_food.amount, food.amount);
    try testing.expect(r.next() == null);
}

test "detect_death requests game over only when no player remains" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{ .states = .{ .current = .act_one } };
    const e = spawn_player(&w);
    ecs.run(&w, &res, detect_death);
    try testing.expectEqual(@as(?@TypeOf(res.states.current), null), res.states.next);
    w.despawn(e);
    ecs.run(&w, &res, detect_death);
    try testing.expectEqual(@as(?@TypeOf(res.states.current), .game_over), res.states.next);
}

test "the player holds every verb with no gate from the first breath, and no gated one" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, .{
        .goods =
        \\.{ .{ .name = "FishingRod", .attr = .{ .good = true }, .effects = null, .copy = null } }
        ,
        .recipes =
        \\.{
        \\    .{ .id = "fish", .name = "Fish", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = .{ .all = .{"FishingRod"} }, .output = .{} },
        \\    .{ .id = "forage", .name = "Forage", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = null, .output = .{} },
        \\}
        ,
    }, null);
    defer cat.deinit();
    const e = spawn_player(&w);
    const h = holdings.tally(&w, e).?;
    try testing.expect(effects.held(&cat, &h, roster.find_recipe(&cat, "forage").?));
    try testing.expect(!effects.held(&cat, &h, roster.find_recipe(&cat, "fish").?));
}
