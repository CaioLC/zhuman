//! The schedule: the systems the simulation runs, per `GameState`, in the order it runs, and
//! `tick`, the one call the host makes per frame.
//!
//! A state's `handle` set runs every tick, paused or not; its `update` set runs only while time
//! passes (`time.dt > 0`). `log` is last in both sets, after every writer of an event, so an
//! event written while paused becomes its line in the same tick instead of expiring unread.
//! `condition` runs after what takes vigor in each: the handlers, then `vigor`.
//!
//! `save.save_run`, `save.list_slots` and `save.load_run` are in no set: `tick` runs them first in
//! every state, because a load inside a set would leave the rest of that set running on the loaded
//! world. `list_slots` runs between the two, so it hears a save before a load drops its event.

const std = @import("std");
const engine = @import("ecs");
const ecs = @import("./ecs.zig");
const GameState = @import("./state.zig").GameState;
const Resources = @import("./res.zig").Resources;
const Difficulty = @import("./res.zig").Difficulty;

const tick_sys = @import("./systems/tick.zig");
const condition = @import("./systems/condition.zig");
const actions_sys = @import("./systems/actions.zig");
const generators = @import("./systems/generators.zig");
const holdings = @import("./systems/holdings.zig");
const ration = @import("./systems/ration.zig");
const reload = @import("./systems/reload.zig");
const save = @import("./systems/save.zig");
const run = @import("./systems/run.zig");
const curtain = @import("./systems/curtain.zig");
const log = @import("./systems/log.zig");
const debug = @import("./systems/debug.zig");
const decay = @import("./systems/decay.zig");
const vigor = @import("./systems/vigor.zig");

const act_two_handle = .{ reload.reload, holdings.holdings, actions_sys.begin, actions_sys.cancel, generators.generators_toggle, generators.generators_attach, generators.generators_collect, ration.ration, run.new_run, debug.poke, condition.condition, log.log };

/// The systems per state, in the order they run.
pub const schedule = engine.Schedule(GameState, .{
    .title = .{ .handle = .{ reload.reload, holdings.holdings, run.new_run } },
    .act_one = .{
        .on_enter = .{run.begin_run},
        .handle = .{ reload.reload, holdings.holdings, actions_sys.begin, actions_sys.cancel, generators.generators_toggle, generators.generators_attach, generators.generators_collect, ration.ration, run.new_run, debug.poke, condition.condition, log.log },
        .update = .{ tick_sys.advance_clock, decay.decay, vigor.vigor, condition.condition, actions_sys.resolve_busy, generators.generators, tick_sys.mark_dead, tick_sys.despawn_dead, run.detect_death, curtain.detect_shelter, log.log },
    },
    .act_two = .{
        .handle = act_two_handle,
        .update = .{ tick_sys.advance_clock, decay.decay, vigor.vigor, condition.condition, actions_sys.resolve_busy, generators.generators, tick_sys.mark_dead, tick_sys.despawn_dead, run.detect_death, log.log },
    },
    .act_three = .{
        .handle = act_two_handle,
        .update = .{ tick_sys.advance_clock, decay.decay, vigor.vigor, condition.condition, actions_sys.resolve_busy, generators.generators, tick_sys.mark_dead, tick_sys.despawn_dead, run.detect_death, log.log },
    },
    .game_over = .{ .handle = .{ reload.reload, holdings.holdings, run.new_run } },
});

/// One frame of the simulation: open the frame's events, carry out a save asked for, list the
/// slots, carry out a load asked for, apply a pending transition, run the current state's `handle`
/// set, and its `update` set while time passes.
pub fn tick(w: *ecs.World, res: *Resources) void {
    res.events.update();
    ecs.run(w, res, save.save_run);
    ecs.run(w, res, save.list_slots);
    ecs.run(w, res, save.load_run);
    schedule.tick(w, res, &res.states, res.time.dt > 0);
}

// ============================ Tests ==========================================

const testing = std.testing;
const comp = @import("./components.zig");
const tag = @import("./tags.zig");
const events = @import("./events.zig");
const roster = @import("./formats/roster.zig");
const Id = @import("./kernel/text.zig").Id;
const states_list = @typeInfo(GameState).@"enum".field_names;

/// Whether system `f` reads an event through a scheduled reader: a handler.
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

test "condition follows what takes vigor: the handlers in every act's handle set, vigor in its update set" {
    inline for ([_]GameState{ .act_one, .act_two, .act_three }) |s| {
        const handle = comptime schedule.setOf(s, .handle);
        try testing.expectEqual(@as(?usize, handle.len - 2), comptime schedule.indexOf(s, .handle, condition.condition));
        const at = comptime schedule.indexOf(s, .update, condition.condition).?;
        try testing.expectEqual(at, comptime schedule.indexOf(s, .update, vigor.vigor).? + 1);
        try testing.expect(at < comptime schedule.indexOf(s, .update, actions_sys.resolve_busy).?);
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

test "no handler is in an update set; the log, which closes each, is the one reader there" {
    inline for (states_list) |name| {
        const update = comptime schedule.setOf(@field(GameState, name), .update);
        inline for (update, 0..) |sys, i| {
            if (i + 1 == update.len) continue; // `log`, last by the test above: it reads what the set wrote
            try testing.expect(comptime !readsEvents(sys));
        }
    }
    try testing.expect(comptime readsEvents(actions_sys.begin)); // the test can tell a handler
}

test "only an act has an update set" {
    inline for ([_]GameState{ .title, .game_over }) |s| try testing.expectEqual(@as(usize, 0), comptime schedule.setOf(s, .update).len);
}

test "death is detected after the dead are despawned" {
    try testing.expect(comptime schedule.indexOf(.act_one, .update, run.detect_death).? >
        schedule.indexOf(.act_one, .update, tick_sys.despawn_dead).?);
}

test "save_run, list_slots and load_run are in no set: tick runs them, before the table" {
    inline for (states_list) |name| {
        inline for (@typeInfo(engine.SetKind).@"enum".field_names) |kind| {
            const s = @field(GameState, name);
            const k = @field(engine.SetKind, kind);
            try testing.expectEqual(@as(?usize, null), comptime schedule.indexOf(s, k, save.save_run));
            try testing.expectEqual(@as(?usize, null), comptime schedule.indexOf(s, k, save.list_slots));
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
    res.disk = .{ .io = testing.io, .saves_dir = dir };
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
    for (0..res.log.count) |i| if (std.mem.eql(u8, res.log.get(i).text(), text)) return true;
    return false;
}

fn newRun(w: *ecs.World, res: *Resources) void {
    _ = res.events.writer(events.RunBegin).push(.{});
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

    // Later, a new run: one fresh player, the clock at its start.
    const e = player(&w);
    for (0..10) |_| tick(&w, &res);
    try testing.expect(res.time.elapsed > res.time.dt);
    newRun(&w, &res);
    try testing.expect(res.states.in(.act_one));
    try testing.expectEqual(@as(usize, 1), players(&w));
    try testing.expect(player(&w) != e);
    try testing.expect(res.time.elapsed <= res.time.dt);
}

test "a player at vigor 0 ends the run in game over, where the clock stands still" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    newRun(&w, &res);
    const e = player(&w);
    w.get(e, comp.Vigor).?.v = 0;
    // And no food to regain any from.
    var food: ecs.QueryMut(.{ comp.Owner, ecs.With(comp.Food) }) = .{ .world = &w };
    var it = food.iter();
    while (it.next()) |owner| owner.amount = 0;
    tick(&w, &res);
    try testing.expectEqual(@as(usize, 0), players(&w));
    tick(&w, &res);
    try testing.expect(res.states.in(.game_over));
    const elapsed = res.time.elapsed;
    tick(&w, &res);
    try testing.expectEqual(elapsed, res.time.elapsed);
}

test "paused, the events apply and nothing spends time" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    newRun(&w, &res);
    const e = player(&w);
    res.time.dt = 0;
    const elapsed = res.time.elapsed;
    _ = res.events.writer(events.RationSet).push(.{ .agent = e, .rate = 1.5 });
    tick(&w, &res);
    try testing.expectApproxEqAbs(@as(f32, 1.5), w.get(e, comp.Metabolism).?.rate, 1e-6);
    try testing.expectEqual(elapsed, res.time.elapsed);
}

test "paused, a handler's event still becomes its log line before it expires" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    newRun(&w, &res);
    const e = player(&w);
    res.time.dt = 0;
    // Beginning labor writes a line: what it paid.
    const lines = res.log.count;
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of("forage").? });
    tick(&w, &res); // the handler begins the work and the log words ActionBegun, paused
    try testing.expect(w.has(e, comp.Busy));
    try testing.expectEqual(lines + 1, res.log.count);
    tick(&w, &res);
    tick(&w, &res); // the event has expired; nothing was read twice
    try testing.expectEqual(lines + 1, res.log.count);
}

test "a load lands before the transition and the sets: the saved run, read by no event from before, spending no time" {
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
    const elapsed = res.time.elapsed;
    _ = res.events.writer(events.RunSave).push(.{ .slot = 0 });
    tick(&w, &res); // the save comes before this tick's update set spends its time
    try testing.expect(res.time.elapsed > elapsed);

    // The run moves on: a transition pending, an event naming its player, and time passing in
    // the tick the load lands in.
    for (0..5) |_| tick(&w, &res);
    res.states.set(.game_over);
    _ = res.events.writer(events.RationSet).push(.{ .agent = e, .rate = 2 });
    _ = res.events.writer(events.RunLoad).push(.{ .slot = 0 });
    tick(&w, &res);
    try testing.expect(res.states.in(.act_one));
    try testing.expectEqual(@as(?GameState, null), res.states.next);
    try testing.expectEqual(elapsed, res.time.elapsed); // no update set ran
    try testing.expectEqual(rate, w.get(player(&w), comp.Metabolism).?.rate); // the event was not read
    try testing.expectEqual(@as(usize, 1), res.events.len(events.RunLoadSuccess)); // for the host, after the tick
    try testing.expectEqualStrings("Loaded slot 1.", res.log.get(0).text()); // worded in the loaded act's handle set
}

test "a save comes before the transition: one asked for while a transition is pending fails" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var res = try keeping(tmp.dir);
    defer res.catalog.deinit();
    newRun(&w, &res);
    res.states.set(.act_one); // a restart, which the tick would apply before any set
    _ = res.events.writer(events.RunSave).push(.{ .slot = 0 });
    tick(&w, &res);
    var cursor: u64 = 0;
    const failed = res.events.readerAt(events.RunSaveFailure, &cursor).next().?;
    try testing.expectEqual(events.RunSaveFailure{ .slot = 0, .why = .cannot_save }, failed);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, @import("./formats/save_file.zig").saves.slotFile(0), .{}));
}

test "the difficulty is the setting: a begin pays at it, and a change applies to the next one" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const forage = roster.find_recipe(&res.catalog, "forage").?;
    const authored = forage.cost.energy;
    res.time.dt = 0; // paused throughout: the handle sets alone

    res.settings.difficulty = .harsh;
    newRun(&w, &res);
    try testing.expectEqual(Difficulty.harsh, res.settings.difficulty); // a new run leaves the setting be
    const e = player(&w);
    const paid = struct {
        /// What a forage begun now takes from the body, the work given up after.
        fn of(wd: *ecs.World, r: *Resources, p: ecs.Entity) f32 {
            const before = wd.get(p, comp.Vigor).?.v;
            _ = r.events.writer(events.ActionBegin).push(.{ .entity = p, .recipe = Id.of("forage").? });
            tick(wd, r);
            _ = r.events.writer(events.ActionCancelRequest).push(.{ .entity = p });
            tick(wd, r);
            return before - wd.get(p, comp.Vigor).?.v;
        }
    }.of;
    try testing.expectApproxEqAbs(Difficulty.harsh.costOf(authored, .tenth), paid(&w, &res, e), 1e-5);

    // Changed mid-run: the next begin pays the new terms.
    res.settings.difficulty = .barren;
    try testing.expectApproxEqAbs(Difficulty.barren.costOf(authored, .tenth), paid(&w, &res, e), 1e-5);
    res.settings.difficulty = .temperate;
    try testing.expectApproxEqAbs(authored, paid(&w, &res, e), 1e-5);
}

test "vigor spent by a begin is said the same tick: the condition falls, and the log warns once" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    res.time.dt = 0; // paused throughout: the handle sets alone
    newRun(&w, &res);
    const e = player(&w);
    try testing.expectEqual(comp.Condition.well, w.get(e, comp.Condition).?.*);
    w.get(e, comp.Vigor).?.v = 4; // 40%: paying forage's 1.7 lands at 23%, across the WEARY line

    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of("forage").? });
    tick(&w, &res);
    try testing.expectEqual(comp.Condition.weary, w.get(e, comp.Condition).?.*);
    try testing.expectEqualStrings("You feel weak. Work will yield less.", res.log.get(0).text());
    try testing.expect(std.mem.startsWith(u8, res.log.get(1).text(), "You spent "));
    const lines = res.log.count;
    tick(&w, &res); // it holds: nothing more is said
    try testing.expectEqual(lines, res.log.count);
}

test "a starving body's fall is said the tick it happens, before its work is worked off" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    newRun(&w, &res);
    const e = player(&w);
    // No food to regain any from, and a day at the normal ration: 5 falls to 1, across both lines.
    var food: ecs.QueryMut(.{ comp.Owner, ecs.With(comp.Food) }) = .{ .world = &w };
    var it = food.iter();
    while (it.next()) |owner| owner.amount = 0;
    w.get(e, comp.Vigor).?.v = 5;
    w.get(e, comp.Metabolism).?.rate = 1.0;
    res.time.dt = res.time.secs_per_day;
    tick(&w, &res);
    try testing.expectEqual(comp.Condition.spent, w.get(e, comp.Condition).?.*);
    try testing.expect(logHas(&res, "You feel weak. Work will yield less."));
    try testing.expect(logHas(&res, "You are starving."));
}

test "a hold poke stills the tick's time, and the update set spends none" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = Resources{ .states = .{ .current = .act_one } };
    const e = w.spawn(.{ comp.Vigor{}, tag.Player{} });
    // A frame's time, as the host sets it before the tick; the hold was written by the last build.
    res.time.dt = 0.05;
    _ = res.events.writer(events.DebugPoke).push(.{ .agent = e, .what = .hold });
    tick(&w, &res);
    try testing.expectEqual(@as(f32, 0), res.time.dt);
    try testing.expectEqual(@as(f32, 0), res.time.elapsed);
    // Without one, the next tick spends its time.
    res.time.dt = 0.05;
    tick(&w, &res);
    try testing.expectEqual(@as(f32, 0.05), res.time.elapsed);
}

test "a vigor poke moves the condition the same tick, and nothing is said" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    res.time.dt = 0;
    newRun(&w, &res);
    const e = player(&w);
    const lines = res.log.count;
    _ = res.events.writer(events.DebugPoke).push(.{ .agent = e, .what = .{ .vigor = .{ .v = 1, .max = 10 } } });
    tick(&w, &res);
    try testing.expectEqual(comp.Condition.spent, w.get(e, comp.Condition).?.*);
    try testing.expectEqual(lines, res.log.count);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.ConditionChanged));
}

test "labor runs its course: begun by its event, done when its hours pass, its yield landed the tick after" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const held = @import("./queries/holdings.zig");
    newRun(&w, &res);
    const e = player(&w);
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of("forage").? });
    tick(&w, &res);
    try testing.expect(w.get(e, comp.Busy).?.isLabor("forage"));

    // Its hours pass in one long tick: the body is free, and what it gathered is on the way.
    res.time.dt = res.time.secs_per_day;
    tick(&w, &res);
    try testing.expect(!w.has(e, comp.Busy));
    var cursor: u64 = 0;
    const done = res.events.readerAt(events.ActionDone, &cursor).next().?;
    try testing.expect(done.doing.labor.is("forage"));
    try testing.expect(std.mem.startsWith(u8, res.log.get(0).text(), "You gathered "));

    // The next tick's `holdings` lands it, paused or not.
    res.time.dt = 0;
    const before = held.amount(&w, e, .Berries);
    tick(&w, &res);
    try testing.expectApproxEqAbs(before + done.receipt.total(), held.amount(&w, e, .Berries), 1e-4);
}

test "a build runs its course: the Shelter lands the tick after it is done, and owning it ends Act I" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    newRun(&w, &res);
    const e = player(&w);
    // What the shelter asks: its materials, the goods its gates keep, a rested body, and food for
    // the days it takes.
    const shelter = roster.find_recipe(cat, "make_shelter").?;
    _ = roster.spawn_good(&w, cat, tag.Corn, e, 500).?;
    _ = roster.spawn_good(&w, cat, tag.Wood, e, shelter.cost.biomass);
    _ = roster.spawn_good(&w, cat, tag.Firepit, e, 1);
    _ = roster.spawn_good(&w, cat, tag.RopeBag, e, 1);
    _ = roster.spawn_good(&w, cat, tag.LeafBed, e, 1);
    w.get(e, comp.Vigor).?.* = .{ .v = 20, .max = 20 };

    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of("make_shelter").? });
    tick(&w, &res);
    try testing.expect(w.get(e, comp.Busy).?.isBuild("make_shelter"));

    res.time.dt = res.time.secs_per_day / 4;
    var ticks: usize = 0;
    while (w.has(e, comp.Busy)) : (ticks += 1) {
        try testing.expect(ticks < 400);
        tick(&w, &res);
    }
    try testing.expectEqual(@as(?GameState, null), res.states.next); // done, and not owned yet

    res.time.dt = 0.05;
    tick(&w, &res); // `holdings` lands the Shelter, and `detect_shelter` asks for Act II
    try testing.expectEqual(@as(?GameState, .act_two), res.states.next);
    try testing.expectEqual(@as(usize, 1), res.events.len(events.ActEnded));
    tick(&w, &res);
    try testing.expect(res.states.in(.act_two));
}

test "a cancelled build's salvage lands the tick after the cancel" {
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    var res: Resources = .{ .catalog = try roster.load(testing.allocator, .{
        .goods =
        \\.{
        \\    .{ .name = "Berries", .attr = .{ .good = true, .food = 0.2 }, .effects = null, .copy = null },
        \\    .{ .name = "Plank", .attr = .{ .good = true, .biomass = 2.0 }, .effects = null, .copy = null },
        \\    .{ .name = "SawPit", .attr = .{ .building = true }, .effects = null, .copy = null },
        \\}
        ,
        .recipes =
        \\.{
        \\    .{ .id = "make_saw_pit", .name = "Build saw pit", .cost = .{ .energy = 2.0, .hours = 8.0, .items = .{.{ .name = "Plank", .n = 4 }} },
        \\       .gates = null, .output = .{ .items = .{.{ .name = "SawPit", .draw = .{ .fixed = 1.0 } }} } },
        \\}
        ,
    }, null) };
    defer res.catalog.deinit();
    const held = @import("./queries/holdings.zig");
    res.time.dt = 0; // paused throughout: the handle sets alone
    newRun(&w, &res);
    const e = player(&w);
    _ = roster.spawn_good(&w, &res.catalog, tag.Plank, e, 4);

    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of("make_saw_pit").? });
    tick(&w, &res);
    try testing.expectEqual(@as(f32, 0), held.amount(&w, e, .Plank)); // the item line, paid
    _ = res.events.writer(events.ActionCancelRequest).push(.{ .entity = e });
    tick(&w, &res);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectEqual(@as(f32, 0), held.amount(&w, e, .Plank)); // on the way
    tick(&w, &res);
    try testing.expectApproxEqAbs(@as(f32, 2), held.amount(&w, e, .Plank), 1e-5); // half of the four it paid (`actions.cancel`)
    try testing.expectEqual(@as(f32, 0), held.amount(&w, e, .SawPit));
}
