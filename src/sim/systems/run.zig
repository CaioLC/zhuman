//! The run's lifecycle: a `RunBegin` event requests Act I (`new_run`, in every state's `handle`
//! set), entering Act I begins the run (`begin_run`, its `on_enter`), and a run with no player
//! left requests the game-over state (`detect_death`, after `despawn_dead` in each act). The
//! player is spawned here, so the world is empty until a run begins.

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

/// Read `RunBegin` and request Act I. Several in one tick are one request; from Act I it is a
/// restart.
pub fn new_run(run_begins: ecs.EventReader(events.RunBegin, .run), res_mut: ecs.ResMut(.{States})) void {
    while (run_begins.next()) |_| res_mut.get().set(.act_one);
}

/// Begin a fresh run, entering Act I: retire any living player with the goods it held (a settled
/// actor is still alive at a restart, so spawning over them would leave two), spawn the new one
/// and deposit its `start_food` (`holdings` lands it in the handle set that follows), reset the
/// run's clock and its log (the stream of chance carries over, so a run does not replay the last
/// one's luck), and emit `RunStarted`. A verb with no gate is the player's from the first breath
/// (`effects.held`).
pub fn begin_run(
    w: *World,
    res_mut: ecs.ResMut(.{ res_mod.Time, res_mod.Log }),
    living: LivingPlayer,
    goods: ecs.Query(.{ Entity, comp.Owner }),
    deposits: ecs.EventWriter(events.Deposit),
    started: ecs.EventWriter(events.RunStarted),
) void {
    const time: *res_mod.Time, const log: *res_mod.Log = res_mut.get();
    if (living.get()) |entry| {
        // Collect, then despawn: a despawn swap-removes from the storage the query walks.
        const old: Entity = entry[0];
        var gone: [ecs.MAX_ENTITIES]Entity = undefined;
        var n: usize = 0;
        var it = goods.iter();
        while (it.next()) |good| {
            if (good[1].holder != old) continue;
            gone[n] = good[0];
            n += 1;
        }
        for (gone[0..n]) |e| w.despawn(e);
        w.despawn(old);
    }
    // From the components' field defaults rather than repeated literals, so the starting state has
    // exactly one source.
    const player = w.spawn(.{
        comp.Vigor{}, // rested at the ceiling (10/10)
        comp.Condition.well, // what that vigor says (`systems/condition.zig` keeps it)
        comp.Metabolism{}, // eats continuously from the first breath (the meagerest ration)
        comp.Holdings{}, // the goods it holds, the buildings among them: none yet (`systems/holdings.zig`)
        tag.Player{},
    });
    _ = deposits.push(.{ .holder = player, .good = start_food.good, .amount = start_food.amount });
    time.elapsed = 0;
    log.* = .{};
    _ = started.push(.{});
}

/// Request the game-over state once no player remains. A transition already requested this
/// tick (a new run) stands.
pub fn detect_death(res_mut: ecs.ResMut(.{States}), living: LivingPlayer) void {
    const states: *States = res_mut.get();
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
    _ = res.events.writer(events.RunBegin).push(.{});
    _ = res.events.writer(events.RunBegin).push(.{});
    ecs.run(&w, &res, new_run);
    try testing.expectEqual(@as(?@TypeOf(res.states.current), .act_one), res.states.next);
    try testing.expect(res.states.in(.title));
}

test "begin_run retires the living player, spawns one with its start food, resets the clock and the log and emits RunStarted" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    res.events.update();
    const old = w.spawn(.{ comp.Vigor{}, tag.Player{} });
    const kept = w.spawn(.{ comp.Owner{ .holder = old, .amount = 3 }, tag.Berries{} });
    const stranger = w.spawn(.{comp.Holdings{}});
    const theirs = w.spawn(.{ comp.Owner{ .holder = stranger, .amount = 2 }, tag.Berries{} });
    res.time.elapsed = 99;
    res.time.dt = 0.05;
    res.log.push(.normal, "A line of the run before.");
    const prng_before = res.random.prng;
    var cursor: u64 = 0;
    ecs.run(&w, &res, begin_run);

    try testing.expect(!w.has(old, comp.Vigor));
    try testing.expect(!w.has(kept, comp.Owner)); // what it held is retired with it
    try testing.expect(w.has(theirs, comp.Owner)); // another's goods stay
    const now = (LivingPlayer{ .world = &w }).get().?;
    try testing.expect(now[0] != old);
    try testing.expectEqual(comp.Condition.well, w.get(now[0], comp.Condition).?.*);
    try testing.expectEqual(@as(f32, 0), res.time.elapsed);
    try testing.expectEqual(@as(f32, 0.05), res.time.dt); // the frame's step is the host's
    try testing.expectEqual(@as(usize, 0), res.log.count);
    try testing.expectEqual(prng_before.s, res.random.prng.s);
    try testing.expectEqual(@as(usize, 1), res.events.len(events.RunStarted));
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
    const e = w.spawn(.{ comp.Vigor{}, tag.Player{} });
    ecs.run(&w, &res, detect_death);
    try testing.expectEqual(@as(?@TypeOf(res.states.current), null), res.states.next);
    w.despawn(e);
    ecs.run(&w, &res, detect_death);
    try testing.expectEqual(@as(?@TypeOf(res.states.current), .game_over), res.states.next);
}

test "the player a run begins with holds every verb with no gate from the first breath, and no gated one" {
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
    var res = res_mod.Resources{};
    ecs.run(&w, &res, begin_run);
    const e = (LivingPlayer{ .world = &w }).get().?[0];
    const h = holdings.tally(&w, e).?;
    try testing.expect(effects.held(&cat, &h, roster.find_recipe(&cat, "forage").?));
    try testing.expect(!effects.held(&cat, &h, roster.find_recipe(&cat, "fish").?));
}
