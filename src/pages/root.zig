//! The game's screen builders (`ui_*`) and `build_ui` live in this module.
//! This is how we display game *content* into UI components.

const std = @import("std");
const ha = @import("ha");

const comp = ha.sim.comp;
const tag = ha.sim.tag;
const uic = ha.ui_client;
const ecs = ha.sim.ecs;
const actions = ha.sim.queries.actions;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;

// Pages
const p_act_one = @import("./play_game.zig").ui_playgame;
const p_gameover = @import("./gameover.zig").ui_gameover;
const act_one_end = @import("./act_one_end.zig");
const p_act_one_end = act_one_end.ui_act_one_end;
const p_debug = @import("./debug_page.zig").debug_page;
const title_page = @import("./title.zig");
const p_title = title_page.ui_title;
const p_arrival = @import("./arrival.zig").ui_arrival;
const p_thanks = @import("./thanks.zig").ui_thanks;
const fixture = @import("./fixture.zig");
const t = @import("./templates/root.zig");
pub const palette = @import("./palette.zig");

/// Grow the window to fit the reference view at a UI scale; the host calls it at launch for
/// the scale the settings file holds, before the window is shown (`title.growWindow`).
pub const growWindow = title_page.growWindow;

/// The session menu's root id: `t.menuState` reaches the open menu's state on it.
const menu_id = t.session_menu_id;

/// Returns a flattened list of *Nodes for the render stage: the routed screen's roots, and
/// over them the fade while one is running.
pub fn build_ui(ui_ctx: *uic.UiCtx, world: *const World) !uic.Trees {
    const roots = try route(ui_ctx, world);
    const dark = try t.fade(ui_ctx, ui_ctx.inner.session.fade.level) orelse return roots;
    var all = std.ArrayList(*uic.Node).empty;
    try all.appendSlice(ui_ctx.arena, roots);
    try all.append(ui_ctx.arena, dark);
    return all.items;
}

/// Make the screen change a fade was leading to. Runs on the frame the dark is whole, before
/// the route is read, so the new screen is the one that comes up out of it.
fn arrive(ctx: *uic.UiCtx, next: uic.screens.Transition) void {
    switch (next) {
        .arrival => title_page.openArrival(ctx),
        .run => title_page.beginRun(ctx),
        .act_two => ctx.inner.session.curtain.dismiss(&ctx.res.time.paused),
        .thanks => act_one_end.openThanks(ctx),
        .title => title_page.openTitle(ctx),
    }
}

/// Hear what a save or a load the tick carried out left for the screens (`sim/systems/save.zig`),
/// with the session's own cursors (`saves_heard`). `RunSaveSuccess` leaves its note as the menu's
/// flash; `RunSaveFailure` and `RunLoadFailure` leave why. `RunLoadSuccess`, the world, the run's
/// resources (the difficulty setting among them) and the state already replaced and the load
/// logged, routes to the game with the menu and the curtain closed and the simulation paused, and
/// forgets the log lines already announced (the log's count came back from the file).
fn hearSaves(ctx: *uic.UiCtx) void {
    const events = ha.sim.events;
    const s = &ctx.inner.session;
    const store = &ctx.res.events;
    var buf: [64]u8 = undefined;
    var saved = store.readerAt(events.RunSaveSuccess, &s.saves_heard.saved);
    while (saved.next()) |f| t.menuState(ctx, menu_id).setFlash(std.mem.print(&buf, "Saved to slot {d}.", .{@as(u32, f.slot) + 1}) catch "Saved.");
    var save_failed = store.readerAt(events.RunSaveFailure, &s.saves_heard.save_failed);
    while (save_failed.next()) |f| t.menuState(ctx, menu_id).setFlash(switch (f.why) {
        .write_failed => "Could not save.",
        .cannot_save => uic.screens.MenuState.cannot_save,
    });
    var load_failed = store.readerAt(events.RunLoadFailure, &s.saves_heard.load_failed);
    while (load_failed.next()) |f| t.menuState(ctx, menu_id).setFlash(std.mem.print(&buf, "Could not load slot {d}.", .{@as(u32, f.slot) + 1}) catch "Could not load.");
    var loaded = store.readerAt(events.RunLoadSuccess, &s.saves_heard.loaded);
    while (loaded.next()) |_| {
        s.route = .game;
        s.menu.open = false;
        t.menuState(ctx, menu_id).* = .{};
        s.curtain.reset();
        ctx.res.time.paused = true;
        s.log_heard = null;
    }
}

fn route(ui_ctx: *uic.UiCtx, world: *const World) !uic.Trees {
    const s = &ui_ctx.inner.session;
    ui_ctx.inner.theme = palette.theme;
    // Compute this frame's view metrics from the window's logical (coordinate) size
    // and its pixel density against the 900×820 reference; `dpi_scale` is the one
    // logical→device scale. The layout is solved in logical px; the scale only makes text
    // and hairlines crisp on high-DPI. A query failure degrades to the reference metrics.
    {
        const win = ui_ctx.res.window;
        const lw, const lh = win.getSize() catch .{ @as(usize, @intFromFloat(uic.view.ref_w)), @as(usize, @intFromFloat(uic.view.ref_h)) };
        const density = win.getPixelDensity() catch 1;
        const m = uic.view.computeZoomed(@floatFromInt(lw), @floatFromInt(lh), density, ui_ctx.res.settings.ui_scale.factor());
        ui_ctx.inner.metrics = m;
    }
    // What a save or a load the tick carried out left, heard before the screen is read: the
    // menu's note, and after a load the route and the pause.
    hearSaves(ui_ctx);
    // The fade runs on real time, and the change it leads to is made here, in the dark.
    if (s.fade.advance(ui_ctx.res.time.real_dt, ui_ctx.res.reduced_motion)) |next| arrive(ui_ctx, next);

    // Every page returns its roots in draw order (a dialog's root after the shell it covers).
    // The game is the normal route. The template audit harness is an explicit developer
    // opt-in via a truthy `HA_DEBUG_PAGE` value.
    if (ui_ctx.res.dev.debug_page != null) {
        s.route = .game;
        // The harness samples the live player, so it begins a run if none has begun.
        const states = &ui_ctx.res.states;
        if (states.in(.title) and states.next == null) _ = ui_ctx.res.events.writer(ha.sim.events.RunBegin).push(.{});
        return try withMenu(ui_ctx, world, try p_debug(ui_ctx, world));
    }

    // The deterministic fixture harness: `HA_FIXTURE=<name>` seeds one named screen state and
    // renders it through the production page. A developer opt-in like the debug page; off unless
    // the variable is set and non-empty. See `fixture.zig`.
    if (ui_ctx.res.dev.fixture) |name| return try withMenu(ui_ctx, world, try fixture.build_fixture(ui_ctx, world, name));

    // The curtain is the UI's response to `ActEnded`, heard with its own cursor. The world has
    // crossed into the next act; the curtain holds it still while the player reads.
    var ended = ui_ctx.res.events.readerAt(ha.sim.events.ActEnded, &s.curtain.heard);
    while (ended.next()) |ev| {
        // The curtain comes up out of the dark: the world has already crossed, so there is no
        // Act I screen left to fade from. Its scene starts from its first frame, its clock
        // being its own root's.
        if (ev.act == .act_one and s.curtain.show(&ui_ctx.res.time.paused)) {
            s.fade.dip(uic.screens.FadeState.curtain_in_s);
        }
    }

    // Route on the state: the arrival scene between New game and the run, the thank-you the
    // demo ends on, the title before a run (or when Quit to menu left one behind it),
    // the curtain while it is open, the game-over screen once no player remains (the state
    // follows a tick after `despawn_dead`), then the play page, which every act shows.
    const states = &ui_ctx.res.states;
    if (s.route == .arrival) return try p_arrival(ui_ctx);
    if (s.route == .thanks) return try p_thanks(ui_ctx);
    if (s.route == .title or states.in(.title)) return try p_title(ui_ctx, world);
    if (s.curtain.open) {
        const trees = try withMenu(ui_ctx, world, try p_act_one_end(ui_ctx));
        // Still open (Continue closes it): a Resume from the menu does not run the world behind it.
        if (s.curtain.open) ui_ctx.res.time.paused = true;
        return trees;
    }
    const player = ecs.MaybeSingle(.{ Entity, comp.Vigor, ecs.With(tag.Player) }){ .world = world };
    if (states.in(.game_over) or player.get() == null) return try withMenu(ui_ctx, world, try p_gameover(ui_ctx, world));
    return try withMenu(ui_ctx, world, switch (states.current) {
        .act_one, .act_two, .act_three => try p_act_one(ui_ctx, world, .{}),
        .title, .game_over => unreachable, // routed above
    });
}

/// What the session menu says about the run behind it: the act (from the state), the day, and
/// how many people: every body not marked dead.
fn session(ctx: *uic.UiCtx, world: *const World) t.MenuSession {
    const living: ecs.Query(.{ comp.Vigor, ecs.Without(tag.Dead) }) = .{ .world = world };
    const act: u8 = switch (ctx.res.states.current) {
        .act_two => 2,
        .act_three => 3,
        .title, .act_one, .game_over => 1,
    };
    return .{
        .act = act,
        .day = 1 + @as(u64, @intFromFloat(ctx.res.time.elapsed / ctx.res.time.secs_per_day)),
        .people = living.count(),
    };
}

/// Append the session menu as the final/topmost root over whichever production or development
/// page was built. A header click or Escape on the page (no dialog open, no visible focus) opens
/// it in this same frame; its modal shell owns focus, Escape, and opener restoration.
fn withMenu(ctx: *uic.UiCtx, world: *const World, roots: uic.Trees) !uic.Trees {
    const s = &ctx.inner.session;
    if (!s.menu.open and roots.len > 0 and t.pageEscape(ctx, roots[0])) s.menu.show(&ctx.res.time.paused);
    if (!s.menu.open) return roots;

    const menu = try t.menu_dialog(ctx, menu_id, session(ctx, world));
    if (menu.changed.window) title_page.applyWindow(ctx);
    if (menu.changed.ui_scale_grew) title_page.growWindowForScale(ctx);
    if (menu.quit) {
        // Quit to menu: the run behind it is left, and the title screen comes up next frame.
        s.menu.open = false;
        s.route = .title;
    } else if (menu.resumed) {
        s.menu.resumeGame(&ctx.res.time.paused);
    }
    if (!s.menu.open) return roots;

    var all = std.ArrayList(*uic.Node).empty;
    try all.appendSlice(ctx.arena, roots);
    try all.append(ctx.arena, menu.root);
    return all.items;
}

test {
    _ = @import("./templates/root.zig");
    _ = palette;
    _ = @import("./tokens.zig");
    _ = @import("./fmt.zig");
    _ = @import("./eating.zig");
    _ = @import("./query.zig");
    _ = @import("./views.zig");
    _ = @import("./play_game.zig");
    _ = @import("./debug_page.zig");
    _ = @import("./gameover.zig");
    _ = @import("./act_one_end.zig");
    _ = @import("./fixture.zig");
    _ = @import("./act_one/status.zig");
    _ = @import("./player.zig");
    _ = @import("./title.zig");
    _ = @import("./arrival.zig");
    _ = @import("./valley.zig");
    _ = @import("./shelter.zig");
    _ = @import("./thanks.zig");
}

/// One frame's simulation and what the build hears of it: the tick, then `hearSaves`.
fn tickAndHear(world: *World, ctx: *uic.UiCtx) void {
    ha.sim.schedule.tick(world, ctx.res);
    hearSaves(ctx);
}

test "the build hears a save as the menu's note and the slot it filled, and a load as the game, paused" {
    const testing = std.testing;
    const events = ha.sim.events;
    var res = uic.replay.headlessResources();
    res.catalog = try ha.sim.formats.roster.load(testing.allocator, ha.sim.formats.roster.shipped, null);
    defer res.catalog.deinit();
    var ui = uic.UiCtx.init(&res, testing.allocator, undefined);
    defer ui.deinit();
    const s = &ui.inner.session;
    var world = try ha.sim.ecs.World.init(testing.allocator);
    defer world.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    res.disk = .{ .io = testing.io, .saves_dir = tmp.dir };

    const e = world.spawn(.{ ha.sim.comp.Vigor{}, ha.sim.comp.Metabolism{}, ha.sim.comp.Holdings{}, ha.sim.tag.Player{} });
    world.get(e, ha.sim.comp.Vigor).?.v = 6.5;
    res.states = .{ .current = .act_one };
    res.time.elapsed = 45;
    s.menu.show(&res.time.paused);
    _ = res.events.writer(events.RunSave).push(.{ .slot = 0 });
    tickAndHear(&world, &ui);
    try tmp.dir.access(testing.io, "slot1.zon", .{});
    try testing.expectEqualStrings("Saved to slot 1.", t.menuState(&ui, menu_id).flash().?);
    try testing.expectEqual(@as(u32, 3), res.saves.slots[0].?.day);
    try testing.expectEqual(@as(?usize, 0), res.saves.latest());

    // A pending transition refuses the save.
    res.states.set(.act_two);
    _ = res.events.writer(events.RunSave).push(.{ .slot = 1 });
    tickAndHear(&world, &ui);
    try testing.expectEqualStrings("Cannot save now.", t.menuState(&ui, menu_id).flash().?);
    try testing.expect(res.saves.slots[1] == null);

    // An empty slot does not load.
    _ = res.events.writer(events.RunLoad).push(.{ .slot = 2 });
    tickAndHear(&world, &ui);
    try testing.expectEqualStrings("Could not load slot 3.", t.menuState(&ui, menu_id).flash().?);

    // The run moves on; the load puts it back, from the title.
    world.get(e, ha.sim.comp.Vigor).?.v = 1;
    res.states = .{ .current = .game_over };
    s.route = .title;
    s.menu.open = false;
    res.time.paused = false;
    s.log_heard = 7;
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = ha.sim.kernel.text.Id.of("forage").? }); // from the run that is gone
    _ = res.events.writer(events.RunLoad).push(.{ .slot = 0 });
    tickAndHear(&world, &ui);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.ActionBegin));
    try testing.expectEqual(ha.sim.GameState.act_one, res.states.current);
    try testing.expectEqual(@as(f32, 6.5), world.get(0, ha.sim.comp.Vigor).?.v);
    try testing.expectEqual(uic.screens.Route.game, s.route);
    try testing.expect(res.time.paused);
    try testing.expect(!s.menu.open);
    try testing.expectEqual(@as(?u64, null), s.log_heard);
}

test "a load sets the difficulty setting to the save's, and the settings file keeps it" {
    const testing = std.testing;
    const events = ha.sim.events;
    const settings = ha.sim.formats.settings;
    var res = uic.replay.headlessResources();
    res.catalog = try ha.sim.formats.roster.load(testing.allocator, ha.sim.formats.roster.shipped, null);
    defer res.catalog.deinit();
    var ui = uic.UiCtx.init(&res, testing.allocator, undefined);
    defer ui.deinit();
    var world = try ha.sim.ecs.World.init(testing.allocator);
    defer world.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    res.disk = .{ .io = testing.io, .saves_dir = tmp.dir };
    var store: settings.Store = .init(tmp.dir, res.settings);

    _ = world.spawn(.{ ha.sim.comp.Vigor{}, ha.sim.comp.Metabolism{}, ha.sim.comp.Holdings{}, ha.sim.tag.Player{} });
    res.states = .{ .current = .act_one };
    res.settings.difficulty = .harsh;
    _ = res.events.writer(events.RunSave).push(.{ .slot = 0 });
    tickAndHear(&world, &ui);
    res.settings.difficulty = .temperate;

    _ = res.events.writer(events.RunLoad).push(.{ .slot = 0 });
    tickAndHear(&world, &ui);
    try testing.expectEqual(settings.Difficulty.harsh, res.settings.difficulty);
    store.flush(testing.io, testing.allocator, res.settings);
    try testing.expectEqual(settings.Difficulty.harsh, settings.read(testing.io, tmp.dir, testing.allocator).difficulty);
}
