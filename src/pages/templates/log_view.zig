//! `log_view` — the normalized EventLog footer: the whole `Log` (up to its 64-entry ring) in a
//! **scroll region** sized to four rows, newest first and **emphasized**, each recolored by its
//! `Tone` (including the `good` role). Each line carries the game day and time it was pushed
//! (`D19 11:45`, from `Entry.at`). At rest the region shows the four newest lines; the wheel or the
//! scrollbar thumb reaches older ones. Pushing a line publishes a **polite live announcement**
//! so a screen reader hears the newest event, and the feed publishes a stable **semantic
//! region** at the screen level so the bridge treats it as one live log.
//!
//! `log_view` works in **logical** px: the El/style seams scale the whole thing to
//! device px, so the reserved height tracks the font.

const std = @import("std");
const ha = @import("ha");

const uic = ha.ui_client;
const el = uic.elements;
const style = uic.style;
const Style = style.Style;
const UiCtx = uic.UiCtx;
const El = el.El;
const Log = ha.sim.kernel.log.Log;
const Tone = ha.sim.kernel.log.Tone;

const sv = @import("./scroll_view.zig");

const footer_row_pad_x: f32 = 5;
const footer_content_gap: f32 = 0;
/// Gap between the stamp column and the message column, logical px.
const stamp_gap: f32 = 8;

/// The game-time stamp for an entry pushed at `at` game-seconds: `D{day} {hh}:{mm}`, with the
/// day counted from 1 as the header does and the time of day from the day's fraction of 24h.
/// Truncated, so a line never reads later than it happened. Written into `buf`.
fn timeStamp(buf: []u8, at: f32, secs_per_day: f32) []const u8 {
    if (!(secs_per_day > 0) or !std.math.isFinite(at)) return "";
    const total_min: u64 = @intFromFloat(@floor(@max(0, at) / secs_per_day * 24 * 60 + 1e-3));
    const day = total_min / (24 * 60) + 1;
    const min_of_day = total_min % (24 * 60);
    return std.mem.print(buf, "D{d} {d:0>2}:{d:0>2}", .{ day, min_of_day / 60, min_of_day % 60 }) catch "";
}

/// The stamp column width in logical px: a widest-case stamp measured in the stamp font, so
/// message text lines up down the feed (falls back to a fixed width on a backend error).
fn stamp_width(ctx: *UiCtx) f32 {
    const px = style.small.font.?;
    const w, _ = ctx.res.platform.font.measure("D000 00:00", px) catch return 72;
    return @floatFromInt(w); // logical, as `line_height` reads its measure
}

/// One log row's height in **logical** px — the body font's line height, measured live (falls
/// back to the font px on a backend error). Used to give the footer a *definite* height so the
/// bottom-anchored footer region resolves (an anchored `fit_children` box would collapse).
fn line_height(ctx: *UiCtx) f32 {
    const px = style.small.font.?;
    _, const h = ctx.res.platform.font.measure("Ag", px) catch return 17;
    return @max(17, @as(f32, @floatFromInt(h)));
}

/// The footer EventLog: the whole `feed` in a scroll region, newest first and emphasized,
/// tone-colored, each with its game-time stamp. The viewport is `lines` rows high (typically 4),
/// so at rest it shows the newest `lines` entries; the wheel or the thumb reaches older ones.
/// `width` is the logical px total footprint, scrollbar gutter included.
pub fn log_view(parent: El, id: []const u8, feed: *const Log, width: f32, lines: usize) !void {
    const ctx = parent.ctx;

    const flines: f32 = @floatFromInt(lines);
    // Rows are exactly one line high, so `lines` rows fill the viewport with no partial row.
    const row_h = line_height(ctx);
    const band = flines * row_h + (flines - 1) * footer_content_gap; // definite height
    // The gutter is always reserved, so rows keep their width when the scrollbar appears.
    const col_w = @max(0, width - sv.scrollbar_w);
    const view = try sv.scroll_view(parent, id, .{
        .width = col_w,
        .height = band,
        .framed = false, // the shell's footer row already frames the log
        .gap = footer_content_gap,
        .name = "Event log",
    }, null);

    // The page announces the log's new lines (`act_page.announceLog`), shown or not; the
    // feed itself is the visible history.

    // One column set for every row: the stamp, then the message. The stamp track is a `px`
    // track at the widest-case stamp, not `auto`: `auto` would take the widest stamp in the
    // feed, narrower than the `D000 00:00` the column reserves, so the messages would shift
    // as the days grow.
    const tracks = try uic.tracks(ctx, &.{
        .{ .basis = .{ .px = stamp_width(ctx) } },
        .{ .basis = .{ .fr = 1 } },
    }, stamp_gap);
    // The content spans the viewport (the gutter is outside it), so a row's `1.0` is definite.
    view.content.set(.{ .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children, .tracks = tracks }, .{});

    var i: usize = 0;
    while (i < feed.count) : (i += 1) {
        const entry = feed.get(i);
        const newest = i == 0;
        const row = try view.content.boxi("log", i, .{
            .flow = .{ .dir = .row, .cross = .center }, .in_tracks = tracks, .w = .{ .pct_of_parent = 1.0 },
            .h = .{ .fixed = row_h },
        }, .{style.pad_each(0, footer_row_pad_x, 0, footer_row_pad_x)});
        // The game-time stamp — clipped at its track, so message text lines up down the feed.
        var sbuf: [24]u8 = undefined;
        const stamp = timeStamp(&sbuf, entry.at, ctx.res.game.config.secs_per_day);
        try row.label_fit("at", stamp, .{ .cell_fill = .clip }, .{ style.small, style.muted });
        // The message — tone-colored; the newest line is emphasized, older lines dim a step
        // toward `dim` unless their tone already carries meaning. A free leaf in the `fr`
        // track: a message longer than the track runs on and the viewport cuts it at its edge.
        // `style.toneRole`: `good` maps to the dedicated `good` role, not the accent.
        const tone_ink = style.toneRole(entry.tone);
        const ink: style.ThemeRole = if (newest) tone_ink else if (entry.tone == .normal) .dim else tone_ink;
        try row.label("m", entry.text(), .{ style.small, Style{ .ink = ink } });
    }
}

// ============================ Tests (pure helper) =======================================

test "timeStamp: day from 1, time of day from the day's fraction" {
    var buf: [24]u8 = undefined;
    const x = std.testing.expectEqualStrings;
    try x("D1 00:00", timeStamp(&buf, 0, 20));
    try x("D1 12:00", timeStamp(&buf, 10, 20));
    try x("D2 06:00", timeStamp(&buf, 25, 20));
    try x("D19 23:59", timeStamp(&buf, 18 * 20 + 19.99, 20)); // truncates, never rounds up
    try x("D1 18:00", timeStamp(&buf, 14.999999, 20)); // float drift absorbed
    try x("", timeStamp(&buf, 5, 0));
}

test "a line's tone paints the role of the same name, normal as fg" {
    const eq = std.testing.expectEqual;
    const R = style.ThemeRole;
    try eq(R.dim, style.toneRole(Tone.dim));
    try eq(R.fg, style.toneRole(Tone.normal));
    try eq(R.good, style.toneRole(Tone.good));
    try eq(R.warn, style.toneRole(Tone.warn));
    try eq(R.danger, style.toneRole(Tone.danger));
}
