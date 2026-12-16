//! The schedule: the systems the simulation runs, per `GameState`, in the order it runs, and
//! `tick`, the one call the host makes per frame, which runs the run's save and load before them.
//!
//! A state's `handle` set reads the intents and runs every tick, paused or not, so an intent
//! the UI wrote applies the next frame and a slider does not snap back while the menu is open.
//! Its `update` set spends time and detects what time changed, and runs only while time passes
//! (`time.dt > 0`). `log` is last in both of an act's sets, after every writer of a fact: a fact
//! a handler writes while the run is paused becomes its line in the same tick instead of
//! expiring unread, and its cursor makes the second run of a tick read nothing twice. The
//! transitions are systems too: `new_run` in every `handle` set, `begin_run` entering Act I,
//! `cross_curtain` entering Act II, and the detectors `detect_death`, `detect_shelter` and
//! `detect_exchange` late in the acts' `update` sets. Act III runs Act II's sets without the
//! merchant's clock and the Exchange detector.
//!
//! `reload` opens every state's `handle` set: a roster the host's watch saw change
//! (`RosterChanged`) is re-read and swapped in before any other system reads the catalog.
//!
//! `holdings` follows it in every `handle` set, so it runs every tick, paused or not: goods are
//! made there, at one point in the tick, before any system reads what an agent holds.
//!
//! `debug.poke`, the developer's door the template audit and fixture harnesses write through, runs
//! in every act's `handle` set after the handlers and `new_run`. The title and game over do not run
//! it: a harness begins a run with `NewRun` and moves it to those states from Act I. Its `hold`
//! zeroes `time.dt` after the tick has decided to run the `update` set, which runs and spends none.
//!
//! `save.save_run` and `save.load_run` are in no set: `tick` runs them in every state, before the
//! pending transition and the sets, since the title's Continue loads and the session menu saves
//! and loads over each act, the curtain and game over. A load replaces the world, `Sim` and the
//! state, and the engine picks the transition and the sets from the state at the top of its tick,
//! so a load inside a set would leave the rest of that set, and the `update` set of the state the
//! tick began in, running on the loaded world. Run before them, a load drops every event written
//! before it, so no system reads an intent naming an entity of the run that is gone, and its
//! `Loaded` is the tick's first fact, which `log` words at the end of the loaded act's `handle`
//! set and the host hears after the tick. It writes the state directly, so no transition of the
//! old run applies, and zeroes `time.dt` before `tick` decides on the `update` set, so the loaded
//! run's first tick runs its `handle` set alone and the run begins where it was saved. The save
//! runs first, before the transition, so `canSave` sees a transition still pending and the file
//! holds the run the last frame showed.

const std = @import("std");
const engine = @import("ecs");
const ecs = @import("./ecs.zig");
const GameState = @import("./state.zig").GameState;
const Resources = @import("./res.zig").Resources;
const Difficulty = @import("./res.zig").Difficulty;

const tick_sys = @import("./systems/tick.zig");
const labor = @import("./systems/labor.zig");
const build = @import("./systems/build.zig");
const generators = @import("./systems/generators.zig");
const holdings = @import("./systems/holdings.zig");
const passerby = @import("./systems/passerby.zig");
const ration = @import("./systems/ration.zig");
const barter = @import("./systems/barter.zig");
const merchant = @import("./systems/merchant.zig");
const exchange = @import("./systems/exchange.zig");
const neighbours = @import("./systems/neighbours.zig");
const reload = @import("./systems/reload.zig");
const save = @import("./systems/save.zig");
const run = @import("./systems/run.zig");
const curtain = @import("./systems/curtain.zig");
const log = @import("./systems/log.zig");
const debug = @import("./systems/debug.zig");

const act_two_handle = .{ reload.reload, holdings.holdings, labor.labor, build.build, build.cancel, generators.generators_toggle, generators.generators_attach, generators.generators_collect, ration.ration, merchant.merchant_deal, exchange.raise_exchange, neighbours.neighbour_deal, neighbours.set_post, run.new_run, debug.poke, log.log };

/// The systems per state, in the order they run.
pub const schedule = engine.Schedule(GameState, .{
    .title = .{ .handle = .{ reload.reload, holdings.holdings, run.new_run } },
    .act_one = .{
        .on_enter = .{run.begin_run},
        .handle = .{ reload.reload, holdings.holdings, labor.labor, build.build, build.cancel, generators.generators_toggle, generators.generators_attach, generators.generators_collect, ration.ration, barter.barter, neighbours.post_offer, run.new_run, debug.poke, log.log },
        .update = .{ tick_sys.advance_clock, tick_sys.update_food, tick_sys.metabolize, tick_sys.resolve_busy, tick_sys.track_reach, passerby.passerby, generators.generators, tick_sys.mark_dead, tick_sys.despawn_dead, run.detect_death, curtain.detect_shelter, log.log },
    },
    .act_two = .{
        .on_enter = .{curtain.cross_curtain},
        .handle = act_two_handle,
        .update = .{ tick_sys.advance_clock, tick_sys.update_food, tick_sys.metabolize, tick_sys.resolve_busy, generators.generators, merchant.merchant, tick_sys.mark_dead, tick_sys.despawn_dead, run.detect_death, curtain.detect_exchange, log.log },
    },
    .act_three = .{
        .handle = act_two_handle,
        .update = .{ tick_sys.advance_clock, tick_sys.update_food, tick_sys.metabolize, tick_sys.resolve_busy, generators.generators, tick_sys.mark_dead, tick_sys.despawn_dead, run.detect_death, log.log },
    },
    .game_over = .{ .handle = .{ reload.reload, holdings.holdings, run.new_run } },
});

/// One frame of the simulation: open the frame's events, carry out a save and a load asked for,
/// apply a pending transition, run the current state's `handle` set, and its `update` set while
/// time passes.
pub fn tick(w: *ecs.World, res: *Resources) void {
    res.events.update();
    ecs.run(w, res, save.save_run);
    ecs.run(w, res, save.load_run);
    schedule.tick(w, res, &res.states, res.time.dt > 0);
}

// ============================ Tests ==========================================

const testing = std.testing;
const comp = @import("./components.zig");
const tag = @import("./tags.zig");
const events = @import("./events.zig");
const roster = @import("./roster.zig");
const states_list = @typeInfo(GameState).@"enum".field_names;

/// Whether system `f` reads an intent or fact through a scheduled reader: a handler.
fn readsEvents(comptime f: anytype) bool {
    for (@typeInfo(@TypeOf(f)).@"fn".param_types) |PT| {
        const T = PT.?;
        if (@typeInfo(T) == .@"struct" and @hasDecl(T, "_system_param_kind") and T._system_param_kind == .event_reader) return true;
    }
    return false;
}

test "log is last in every update set that runs anything" {
    inline for (states_list) |name| {
        const s = @field(GameState, name);
        const update = comptime schedule.setOf(s, .update);
        if (update.len > 0) {
            try testing.expectEqual(@as(?usize, update.len - 1), comptime schedule.indexOf(s, .update, log.log));
        }
    }
}

test "log is last in every act's handle set" {
    inline for ([_]GameState{ .act_one, .act_two, .act_three }) |s| {
        const handle = comptime schedule.setOf(s, .handle);
        try testing.expectEqual(@as(?usize, handle.len - 1), comptime schedule.indexOf(s, .handle, log.log));
    }
}

test "debug.poke follows new_run in every act's handle set" {
    inline for ([_]GameState{ .act_one, .act_two, .act_three }) |s| {
        const at = comptime schedule.indexOf(s, .handle, debug.poke).?;
        try testing.expect(at > comptime schedule.indexOf(s, .handle, run.new_run).?);
    }
}

test "reload opens every state's handle set" {
    inline for (states_list) |name| {
        try testing.expectEqual(@as(?usize, 0), comptime schedule.indexOf(@field(GameState, name), .handle, reload.reload));
    }
}

test "holdings follows reload in every state's handle set" {
    inline for (states_list) |name| {
        try testing.expectEqual(@as(?usize, 1), comptime schedule.indexOf(@field(GameState, name), .handle, holdings.holdings));
    }
}

test "new_run is in every state's handle set" {
    inline for (states_list) |name| {
        try testing.expect(comptime schedule.indexOf(@field(GameState, name), .handle, run.new_run) != null);
    }
}

test "no handler is in an update set" {
    inline for (states_list) |name| {
        const update = comptime schedule.setOf(@field(GameState, name), .update);
        inline for (update) |sys| try testing.expect(comptime !readsEvents(sys));
    }
    try testing.expect(comptime readsEvents(labor.labor)); // the test can tell a handler
}

test "only an act has an update set" {
    inline for ([_]GameState{ .title, .game_over }) |s| try testing.expectEqual(@as(usize, 0), comptime schedule.setOf(s, .update).len);
}

test "death is detected after the dead are despawned" {
    try testing.expect(comptime schedule.indexOf(.act_one, .update, run.detect_death).? >
        schedule.indexOf(.act_one, .update, tick_sys.despawn_dead).?);
}

test "save_run and load_run are in no set: tick runs them, before the table" {
    inline for (states_list) |name| {
        inline for (@typeInfo(engine.SetKind).@"enum".field_names) |kind| {
            const s = @field(GameState, name);
            const k = @field(engine.SetKind, kind);
            try testing.expectEqual(@as(?usize, null), comptime schedule.indexOf(s, k, save.save_run));
            try testing.expectEqual(@as(?usize, null), comptime schedule.indexOf(s, k, save.load_run));
        }
    }
}

fn rig() !Resources {
    var res: Resources = .{ .catalog = try roster.load(testing.allocator, roster.shipped, null) };
    res.time.dt = 0.05;
    return res;
}

/// A rig that saves to and loads from `dir`.
fn keeping(dir: std.Io.Dir) !Resources {
    var res = try rig();
    res.io = testing.io;
    res.saves_dir = dir;
    res.gpa = testing.allocator;
    return res;
}

fn players(w: *ecs.World) usize {
    var it = (ecs.Query(.{ ecs.Entity, comp.Vigor, ecs.With(tag.Player) }){ .world = w }).iter();
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n;
}

fn player(w: *ecs.World) ecs.Entity {
    return (ecs.Single(.{ ecs.Entity, comp.Vigor, ecs.With(tag.Player) }){ .world = w }).get()[0];
}

fn logHas(res: *const Resources, text: []const u8) bool {
    for (0..res.sim.log.count) |i| if (std.mem.eql(u8, res.sim.log.get(i).text(), text)) return true;
    return false;
}

fn newRun(w: *ecs.World, res: *Resources) void {
    _ = res.events.writer(events.NewRun).push(.{});
    tick(w, res);
    tick(w, res);
}

test "a run begins in Act I, and a new run restarts it whole" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    try testing.expect(res.states.in(.title));
    try testing.expectEqual(@as(usize, 0), players(&w));

    newRun(&w, &res);
    try testing.expect(res.states.in(.act_one));
    try testing.expectEqual(@as(usize, 1), players(&w));
    try testing.expect(logHas(&res, "You wake alone. Cold. Hungry."));

    // Later, a new run: one fresh player, a fresh Sim.
    const e = player(&w);
    for (0..10) |_| tick(&w, &res);
    try testing.expect(res.sim.elapsed > res.time.dt);
    newRun(&w, &res);
    try testing.expect(res.states.in(.act_one));
    try testing.expectEqual(@as(usize, 1), players(&w));
    try testing.expect(player(&w) != e);
    try testing.expect(res.sim.elapsed <= res.time.dt);
}

test "a player at vigor 0 ends the run in game over, where the clock stands still" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    newRun(&w, &res);
    const e = player(&w);
    w.get(e, comp.Vigor).?.v = 0;
    w.get(e, comp.InventoryFood).?.v = 0;
    tick(&w, &res);
    try testing.expectEqual(@as(usize, 0), players(&w));
    tick(&w, &res);
    try testing.expect(res.states.in(.game_over));
    const elapsed = res.sim.elapsed;
    tick(&w, &res);
    try testing.expectEqual(elapsed, res.sim.elapsed);
}

test "paused, the intents apply and nothing spends time" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    newRun(&w, &res);
    const e = player(&w);
    res.time.dt = 0;
    const elapsed = res.sim.elapsed;
    _ = res.events.writer(events.SetRation).push(.{ .agent = e, .rate = 1.5 });
    tick(&w, &res);
    try testing.expectApproxEqAbs(@as(f32, 1.5), w.get(e, comp.Metabolism).?.rate, 1e-6);
    try testing.expectEqual(elapsed, res.sim.elapsed);
}

test "paused, a handler's fact still becomes its log line before it expires" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    newRun(&w, &res);
    const e = player(&w);
    res.time.dt = 0;
    // Low enough that Forage's toll wearies, so beginning it writes a line.
    const vigor = w.get(e, comp.Vigor).?;
    vigor.v = vigor.max * 0.4;
    const lines = res.sim.log.count;
    const forage = res.catalog.actionIndex("forage").?;
    _ = res.events.writer(events.BeginLabor).push(.{ .agent = e, .ai = forage });
    tick(&w, &res); // the handler begins the work and the log words WorkBegun, paused
    try testing.expect(w.has(e, comp.Busy));
    try testing.expectEqual(lines + 1, res.sim.log.count);
    tick(&w, &res);
    tick(&w, &res); // the fact has expired; nothing was read twice
    try testing.expectEqual(lines + 1, res.sim.log.count);
}

test "a load lands before the transition and the sets: the saved run, read by no intent from before, spending no time" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var res = try keeping(tmp.dir);
    defer res.catalog.deinit();
    newRun(&w, &res);
    for (0..5) |_| tick(&w, &res);
    const e = player(&w);
    const rate = w.get(e, comp.Metabolism).?.rate;
    const elapsed = res.sim.elapsed;
    _ = res.events.writer(events.SaveRun).push(.{ .slot = 0 });
    tick(&w, &res); // the save comes before this tick's update set spends its time
    try testing.expect(res.sim.elapsed > elapsed);

    // The run moves on: a transition pending, an intent naming its player, and time passing in
    // the tick the load lands in.
    for (0..5) |_| tick(&w, &res);
    res.states.set(.game_over);
    _ = res.events.writer(events.SetRation).push(.{ .agent = e, .rate = 2 });
    _ = res.events.writer(events.LoadRun).push(.{ .slot = 0 });
    tick(&w, &res);
    try testing.expect(res.states.in(.act_one));
    try testing.expectEqual(@as(?GameState, null), res.states.next);
    try testing.expectEqual(elapsed, res.sim.elapsed); // no update set ran
    try testing.expectEqual(rate, w.get(player(&w), comp.Metabolism).?.rate); // the intent was not read
    try testing.expectEqual(@as(usize, 1), res.events.len(events.Loaded)); // for the host, after the tick
    try testing.expectEqualStrings("Loaded slot 1.", res.sim.log.get(0).text()); // worded in the loaded act's handle set
}

test "a save comes before the transition: one asked for while a transition is pending is refused" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var res = try keeping(tmp.dir);
    defer res.catalog.deinit();
    newRun(&w, &res);
    res.states.set(.act_one); // a restart, which the tick would apply before any set
    _ = res.events.writer(events.SaveRun).push(.{ .slot = 0 });
    tick(&w, &res);
    var cursor: u64 = 0;
    const refused = res.events.readerAt(events.Refused, &cursor).next().?;
    try testing.expectEqual(events.Refused{ .agent = null, .intent = .{ .save_run = 0 }, .reason = .cannot_save }, refused);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, @import("./res.zig").saves.slotFile(0), .{}));
}

test "a new run begins at the difficulty asked for; a change mid-run waits for the next day" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const actions = @import("./queries/actions.zig");
    const forage = res.catalog.actionIndex("forage").?;
    const authored = res.catalog.actions[forage].input.consumes.energy;

    res.requested.difficulty = .harsh;
    newRun(&w, &res);
    try testing.expectEqual(Difficulty.harsh, res.sim.difficulty); // from the first breath
    const e = player(&w);
    const energy = struct {
        fn of(wd: *ecs.World, r: *Resources, p: ecs.Entity, ai: u16) f32 {
            return actions.verbOf(wd, p, &r.catalog, ai, r.sim.difficulty).?.consumes.energy;
        }
    }.of;
    try testing.expectEqual(Difficulty.harsh.costOf(authored, .tenth), energy(&w, &res, e, forage));

    // Asked for mid-day: the terms hold until the clock enters the next day.
    res.requested.difficulty = .barren;
    for (0..10) |_| tick(&w, &res);
    try testing.expect(res.sim.elapsed < res.config.secs_per_day);
    try testing.expectEqual(Difficulty.harsh, res.sim.difficulty);
    try testing.expectEqual(Difficulty.harsh.costOf(authored, .tenth), energy(&w, &res, e, forage));
    // Paused, no day passes, and nothing changes either.
    res.time.dt = 0;
    tick(&w, &res);
    try testing.expectEqual(Difficulty.harsh, res.sim.difficulty);

    // The tick that crosses into day 2 makes it the run's, and the terms follow.
    res.time.dt = res.config.secs_per_day - res.sim.elapsed - 0.01;
    tick(&w, &res);
    try testing.expectEqual(Difficulty.harsh, res.sim.difficulty); // a hair short of the day
    res.time.dt = 0.05;
    tick(&w, &res);
    try testing.expectEqual(Difficulty.barren, res.sim.difficulty);
    try testing.expectEqual(Difficulty.barren.costOf(authored, .tenth), energy(&w, &res, e, forage));

    // Back to temperate the day after: the authored terms, bit for bit.
    res.requested.difficulty = .temperate;
    res.time.dt = res.config.secs_per_day;
    tick(&w, &res);
    try testing.expectEqual(Difficulty.temperate, res.sim.difficulty);
    try testing.expectEqual(authored, energy(&w, &res, e, forage));
}
