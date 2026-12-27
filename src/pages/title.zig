//! The title screen (`title.html`): the route before a run. The menu offers Continue (the latest
//! save; disabled while there is none), New game (the arrival scene, then the run), Settings,
//! Credits and Quit. Behind it the
//! attract loop shows the game receded: a ticking stockline, the merchant strip, work filling,
//! the settlement's readout and an event log. The loop is canned (the prototype's own copy, its tick every
//! 160ms, a log line every 3.4s) and a pure function of how long the title has been showing,
//! so a fixture that pins the time reproduces the frame.

const std = @import("std");
const ha = @import("ha");

const uic = ha.ui_client;
const World = ha.sim.ecs.World;
const t = @import("./templates/root.zig");

const tick_s: f32 = 0.16;
const log_s: f32 = 3.4;

const Stock = struct { key: []const u8, value: f32, max: ?f32 = null, drift: f32 };
const stocks = [_]Stock{
    .{ .key = "VI", .value = 13, .max = 15, .drift = 0.05 },
    .{ .key = "FO", .value = 23, .drift = 0.11 },
    .{ .key = "MA", .value = 30, .drift = 0.13 },
    .{ .key = "FI", .value = 6, .drift = 0.05 },
    .{ .key = "FU", .value = 4, .drift = 0.04 },
    .{ .key = "ME", .value = 2, .drift = 0.02 },
    .{ .key = "MI", .value = 9, .drift = 0.04 },
    .{ .key = "CO", .value = 42, .drift = 0.07 },
};

const Work = struct { name: []const u8, at: f32, rate: f32 };
const work = [_]Work{
    .{ .name = "Forage", .at = 0.32, .rate = 0.011 },
    .{ .name = "Garden bed", .at = 0.68, .rate = 0.004 },
    .{ .name = "Split wood", .at = 0.11, .rate = 0.008 },
};

/// Lines in the game's own voice; the ground should not read as filler.
const log_lines = [_][]const u8{
    "You return with 4 materials.",
    "Mira Halt took 6 materials at 4 coin.",
    "The garden bed is ready to collect.",
    "Tomas Dace is short on materials and has food to spare.",
    "A merchant is taking orders beside the east path.",
    "Seven people now share the settlement\u{2019}s stores.",
    "You eat. Vigor climbs.",
    "A new recipe is within reach: Fishing net.",
    "Odd Ryne will not take charcoal \u{2014} he has forty spare.",
    "The carpenter bench still lacks materials and metal.",
    "Charcoal clears at 3 coin, down from 4.",
    "Split wood finishes. The hatchet holds.",
};

/// The Status rail's SETTLEMENT list: the people, then production against demand.
const rail = [_]t.TitleRailRow{
    .{ .label = "Population", .value = "7/12" },
    .{ .label = "Energy", .value = "+7 / \u{2212}5" },
    .{ .label = "Food", .value = "+14 / \u{2212}8" },
    .{ .label = "Materials", .value = "+12 / \u{2212}10" },
    .{ .label = "Fiber", .value = "+9 / \u{2212}12" },
    .{ .label = "Fuel", .value = "+6 / \u{2212}4" },
    .{ .label = "Metal", .value = "+2 / \u{2212}2" },
    .{ .label = "Minerals", .value = "+3 / \u{2212}4" },
    .{ .label = "Coin", .value = "+10 / \u{2212}6" },
};

/// The start of the run clock, in minutes of day 43 (19:08).
const clock_start: u32 = 19 * 60 + 8;

/// A stock's value after `n` ticks: a bounded wander around its start, deterministic in `n`.
fn wander(s: Stock, n: u32, i: usize) f32 {
    const x: f32 = @floatFromInt(n);
    const phase: f32 = @floatFromInt(i * 7 + 3);
    const amp = s.drift * 6 * 8;
    var v = s.value + amp * (@sin(x * 0.037 + phase) + 0.5 * @sin(x * 0.113 + phase * 1.7));
    v = @max(0, v);
    if (s.max) |m| v = @min(m, v);
    return v;
}

fn hhmm(arena: std.mem.Allocator, minutes: u32) ![]const u8 {
    const m = minutes % (24 * 60);
    return arena.print("{d:0>2}:{d:0>2}", .{ m / 60, m % 60 });
}

/// The attract frame `seconds` into the title.
fn attract(arena: std.mem.Allocator, seconds: f32) !t.TitleAttract {
    const n: u32 = @intFromFloat(@max(0, seconds) / tick_s);
    const minutes = clock_start + 7 * n;

    var stock_text = try arena.alloc([]const u8, stocks.len);
    for (stocks, 0..) |s, i| {
        const v = wander(s, n, i);
        stock_text[i] = if (s.max) |m|
            try arena.print("{s}: {d:.0}/{d:.0}", .{ s.key, v, m })
        else
            try arena.print("{s}: {d:.0}", .{ s.key, v });
    }

    var bars = try arena.alloc(t.TitleWork, work.len);
    for (work, 0..) |w, i| {
        const at = @mod(w.at + w.rate * @as(f32, @floatFromInt(n)), 1.0);
        bars[i] = .{ .name = w.name, .fraction = at, .pct = try arena.print("{d:.0}%", .{at * 100}) };
    }

    // Three lines, newest first: the title opens with three already pushed, then one more
    // every 3.4s, each stamped with the run clock at its push.
    const pushes: u32 = 3 + @as(u32, @intFromFloat(@max(0, seconds) / log_s));
    const lines = try arena.alloc(t.TitleLogLine, 3);
    for (lines, 0..) |*l, k| {
        const idx = pushes - 1 - @as(u32, @intCast(k));
        const at_tick: u32 = if (idx < 3) 0 else @intFromFloat(@as(f32, @floatFromInt(idx - 2)) * log_s / tick_s);
        const opening = [_]u32{ 0, 23, 54 };
        const stamp = clock_start + 7 * at_tick + (if (idx < 3) opening[idx] else 54);
        l.* = .{ .time = try hhmm(arena, stamp), .text = log_lines[idx % log_lines.len] };
    }

    return .{
        .stocks = stock_text,
        .run = try arena.print("Act II \u{00b7} Day {d}", .{43 + minutes / (24 * 60)}),
        .strip_signal = "MERCHANT",
        .strip_copy = "9 lots \u{00b7} salt, oil, nails, cloth, glass, tools",
        .work = bars,
        .rail = &rail,
        .log = lines,
    };
}

/// The title screen's root id. Its state (`TitleState`: the sub-screen and the attract clock) is
/// on that root, so the title opens on its menu, its clock at zero, whenever it comes up.
pub const root_id = "title";

pub fn ui_title(ctx: *uic.UiCtx, world: *const World) !uic.Trees {
    _ = world;
    const st = uic.rootState(ctx, root_id, uic.UiState.TitleState);
    st.attract_s += ctx.res.time.real_dt;
    const latest = ctx.res.saves.latest();
    const r = try t.title_screen(ctx, root_id, try attract(ctx.arena, st.attract_s), latest != null);
    if (r.changed.window) applyWindow(ctx);
    if (r.changed.ui_scale_grew) growWindowForScale(ctx);
    switch (r.action) {
        .none => {},
        // The next tick loads it, and the build, hearing `RunLoadSuccess`, sets the route, the
        // menu and the pause.
        .continue_game => if (latest) |i| {
            _ = ctx.res.events.writer(ha.sim.events.RunLoad).push(.{ .slot = @intCast(i) });
        },
        // The arrival scene plays first (`openArrival`, once the screen has darkened); its
        // Begin starts the run (`beginRun`).
        .new_game => ctx.inner.session.fade.to(.arrival),
        .quit => {
            _ = ctx.res.events.writer(ha.sim.events.AppQuit).push(.{});
        },
    }
    return try uic.oneRoot(ctx.arena, r.root);
}

/// Open the arrival scene, which plays from its first frame.
pub fn openArrival(ctx: *uic.UiCtx) void {
    ctx.inner.session.route = .arrival;
}

/// Leave for the title screen, the run left behind it and held still.
pub fn openTitle(ctx: *uic.UiCtx) void {
    const s = &ctx.inner.session;
    s.route = .title;
    s.curtain.reset();
    ctx.res.time.paused = true;
}

/// Begin a new run. The schedule begins it from the event; the route, the pause and the
/// curtain are reset here. The curtain keeps its cursor, so an event already heard is not heard
/// again.
pub fn beginRun(ctx: *uic.UiCtx) void {
    _ = ctx.res.events.writer(ha.sim.events.RunBegin).push(.{});
    const s = &ctx.inner.session;
    s.route = .game;
    ctx.res.time.paused = false;
    s.curtain.reset();
}

/// Apply the window setting a settings panel changed: windowed or fullscreen. Leaving
/// fullscreen restores the window to its previous windowed size, because SDL does this.
pub fn applyWindow(ctx: *uic.UiCtx) void {
    const win = ctx.res.window;
    switch (ctx.res.settings.window) {
        .windowed => win.setFullscreen(false) catch {},
        .fullscreen => win.setFullscreen(true) catch {},
    }
}

/// Grow the window after UI SCALE moved to a larger factor (`growWindow`).
pub fn growWindowForScale(ctx: *uic.UiCtx) void {
    growWindow(ctx.res.window, ctx.res.settings.ui_scale.factor());
}

/// Grow `win` so the reference view zoomed by `factor` (`view.ref_w`×`ref_h` × the factor)
/// fits: after UI SCALE moved to a larger factor, and at launch for the scale the settings
/// file holds. Never shrinks, never grows past the display's usable bounds, and leaves a
/// fullscreen or maximized window alone. A resized window is recentred on its display. SDL
/// errors are swallowed, as in `applyWindow`.
pub fn growWindow(win: ha.sdl.video.Window, factor: f32) void {
    const flags = win.getFlags();
    if (flags.fullscreen or flags.maximized) return;
    const cur_w, const cur_h = win.getSize() catch return;
    const display = win.getDisplayForWindow() catch null;
    const usable = if (display) |d| d.getUsableBounds() catch null else null;
    // The size set is the client area; the usable bounds hold the decorations too, so the
    // title bar stays on screen once the window is recentred.
    const borders = win.getBordersSize() catch null;
    const bw: f32 = if (borders) |b| @floatFromInt(b.left + b.right) else 0;
    const bh: f32 = if (borders) |b| @floatFromInt(b.top + b.bottom) else 0;
    const g = uic.view.grownWindow(
        @floatFromInt(cur_w),
        @floatFromInt(cur_h),
        factor,
        if (usable) |u| @as(f32, @floatFromInt(u.w)) - bw else null,
        if (usable) |u| @as(f32, @floatFromInt(u.h)) - bh else null,
    );
    const w: usize = @intFromFloat(g.w);
    const h: usize = @intFromFloat(g.h);
    if (w == cur_w and h == cur_h) return;
    win.setSize(w, h) catch {};
    win.setPosition(.{ .centered = display }, .{ .centered = display }) catch {};
}

test "the attract frame is deterministic in time and keeps three log lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = try attract(arena.allocator(), 5);
    const b = try attract(arena.allocator(), 5);
    try std.testing.expectEqualStrings(a.stocks[0], b.stocks[0]);
    try std.testing.expectEqual(@as(usize, 3), a.log.len);
    try std.testing.expectEqualStrings("Act II \u{00b7} Day 43", (try attract(arena.allocator(), 0)).run);
}
