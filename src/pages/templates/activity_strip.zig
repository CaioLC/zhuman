//! `activity_strip` — the strip under the view tabs that says what the actor is doing, from an
//! identity map keyed by its state: the `idle`/`working`/`building` glyph, the subject, metadata,
//! and exact `dim`/`accent`/`warn` styling. The identity map is a pure table (unit-tested) whose
//! semantic **tone** (a theme role) the render resolves against the theme. A state change is a
//! **live announcement** (the `TextAnnounce` event), so a screen reader hears "Building shelter".
//!
//! A focus view suppresses the strip without losing state: the identity and subject live in the
//! caller's sim state, not in the strip, so hiding it keeps their values for when it returns.

const std = @import("std");
const ha = @import("ha");

const uic = ha.ui_client;
const el = uic.elements;
const style = uic.style;
const Style = style.Style;
const El = el.El;

/// A strip's semantic tone: a theme role, not a `Color`, so the identity map stays pure and
/// testable; `style.roleColor` resolves it against the live theme.
const Role = style.ThemeRole;

/// Border-box geometry: 12px copy in a 32px dashed strip, with 7px vertical and
/// 9px horizontal insets and 10px between the three columns.
const strip_h: f32 = 32;
const strip_pad_x: f32 = 9;
const strip_gap: f32 = 10;
const strip_font: f32 = 12;

/// What the actor is doing. The identity map's key.
pub const ActivityState = enum { idle, working, building };

/// The presentation an activity resolves to — a pure table row.
pub const ActivityIdentity = struct {
    signal: []const u8,
    tone: Role,
};

/// The **identity map** (pure, tested): signal and semantic tone per state.
pub fn activityIdentity(state: ActivityState) ActivityIdentity {
    return switch (state) {
        .idle => .{ .signal = "\u{25CB} IDLING", .tone = .dim },
        .working => .{ .signal = "\u{25CF} WORKING", .tone = .acc },
        .building => .{ .signal = "\u{25A0} BUILDING", .tone = .warn },
    };
}

/// Build the activity strip: state signal + fg subject + state-toned metadata, in a 32px dashed
/// border-box with three columns. When `state` differs from `last`, emit a live announcement
/// ("Building shelter") and return the state to remember.
pub fn activity_strip(parent: El, id: []const u8, state: ActivityState, subject: []const u8, metadata: []const u8, last: ActivityState) !ActivityState {
    const ctx = parent.ctx;
    const idn = activityIdentity(state);
    const state_color = style.roleColor(ctx, idn.tone);

    // One full-width 32px border-box with a dashed line-2 edge. Its 9px insets are the content
    // row's padding, which the row's percentage width (a border box) takes out of the share.
    const strip = try parent.box(id, .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .{ .fixed = strip_h }, .overflow = .clip,
    }, .{Style{ .outline_ink = .line2, .outline_width = 1, .outline_style = .dashed }});

    // Every visible field is 12px, but the subject lives in a wrapper lane; box centering avoids
    // mixing a direct text baseline with wrapper references and gives the columns one center line.
    const content = try strip.box("content", .{
        .anchor = .center, .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children,
        .flow = .{ .dir = .row, .cross = .center },
    }, .{style.pad_sym(strip_pad_x, 0)});

    try content.label("signal", idn.signal, .{Style{ .font = strip_font, .text = state_color }});

    // The subject lane's margins are the 10px on either side of it; the trailing one stays
    // without metadata, so the subject never runs into the right inset.
    const subject_lane = try content.box("subject_lane", .{
        .w = .grow, .h = .fit_children, .overflow = .clip,
        .margin = .{ .before = strip_gap, .after = strip_gap },
    }, .{});
    try subject_lane.label("subject", subject, .{Style{ .font = strip_font, .ink = .fg }});

    if (metadata.len > 0) {
        try content.label("metadata", metadata, .{Style{ .font = strip_font, .text = state_color }});
    }

    // Live announcement on a state change (idle→working→building). Composed from the same
    // subject the strip shows, so what is spoken matches what is drawn.
    if (state != last and state != .idle) {
        var buf: [64]u8 = undefined;
        const verb = switch (state) {
            .working => "Working",
            .building => "Building",
            .idle => unreachable,
        };
        const msg = std.mem.print(&buf, "{s} {s}", .{ verb, subject }) catch subject;
        if (ha.sim.events.TextAnnounce.of(msg)) |ev| _ = ctx.res.events.writer(ha.sim.events.TextAnnounce).push(ev);
    }
    return state;
}

// ============================ Tests (pure identity map) =================================

test "activity identity map mirrors prototype signal and tone" {
    const idle = activityIdentity(.idle);
    try std.testing.expectEqualStrings("\u{25CB} IDLING", idle.signal);
    try std.testing.expectEqual(Role.dim, idle.tone);

    const working = activityIdentity(.working);
    try std.testing.expectEqualStrings("\u{25CF} WORKING", working.signal);
    try std.testing.expectEqual(Role.acc, working.tone);

    const building = activityIdentity(.building);
    try std.testing.expectEqualStrings("\u{25A0} BUILDING", building.signal);
    try std.testing.expectEqual(Role.warn, building.tone);
}

test "activity strip geometry mirrors prototype border box" {
    try std.testing.expectEqual(@as(f32, 32), strip_h);
    try std.testing.expectEqual(@as(f32, 9), strip_pad_x);
    try std.testing.expectEqual(@as(f32, 10), strip_gap);
    try std.testing.expectEqual(@as(f32, 12), strip_font);
}
