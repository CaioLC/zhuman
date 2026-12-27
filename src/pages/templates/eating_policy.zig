//! `eating_policy` — the eating policy as a block of PLAYER: a `label … value` line (`Eating
//! policy`, `{word} · {rate}×`), the range input, and the endpoint scale. It has no frame of
//! its own; the panel it sits in is its frame. Domain math remains in `pages/eating.zig`; the
//! nested `slider` owns only range interaction/chrome. The caller supplies and receives the
//! `0..100` policy value.

const std = @import("std");
const ha = @import("ha");

const uic = ha.ui_client;
const el = uic.elements;
const style = uic.style;
const Style = style.Style;
const UiCtx = uic.UiCtx;
const El = el.El;
const eating = @import("../eating.zig");

const slider_mod = @import("./slider.zig");

/// Build the policy block at the full width of its parent (the rail's PLAYER panel, under its
/// sentences). The returned policy value is live; callers map it to their persisted metabolism
/// rate.
pub fn eating_policy(parent: El, id: []const u8, value: f32, enabled: bool) !f32 {
    const ctx = parent.ctx;

    const content = try parent.box(id, .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children, .flow = .{ .dir = .column }, .gap = 5,
    }, .{});

    // Create the three rows in visual order first. Their contents can be attached
    // after the slider resolves this frame's live value without changing sibling order.
    const head = try content.box("head", .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children, .flow = .{ .dir = .row, .main = .space_between, .cross = .baseline },
        .gap = 8,
    }, .{});

    const range_slot = try content.box("range", .{ .w = .{ .pct_of_parent = 1.0 }, .h = .{ .fixed = 18 } }, .{});

    const scale_row = try content.box("scale", .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children, .flow = .{ .dir = .row, .main = .space_between },
        .gap = 8,
    }, .{});

    const range = try slider_mod.slider(range_slot, .{
        .id = "control",
        .label = "Eating policy",
        .value = value,
        .min = 0,
        .max = 100,
        .step = 1,
        .enabled = enabled,
    });
    const new_value = range.value;
    const rate = eating.rate(new_value, .{ .min = ha.sim.comp.Metabolism.rate_min, .max = ha.sim.comp.Metabolism.rate_max });
    const word = eating.word(new_value);

    // The line reads as the panel's other lines do: the name in the body ink, the value small
    // in the value ink.
    try head.label("title", "Eating policy", .{ style.body, style.ink(.fg) });

    var output_buf: [48]u8 = undefined;
    const output = std.mem.print(&output_buf, "{s} \u{00B7} {d:.2}\u{00D7}", .{ word, rate }) catch word;
    try head.label("value", output, .{ Style{ .font = 11, .ink = .fg, .verdict = style.verdict.when(!enabled, .inactive) } });

    try scale_row.label("min", "meager", .{ Style{ .font = 9, .ink = .line2 } });
    try scale_row.label("max", "lavish", .{ Style{ .font = 9, .ink = .line2 } });

    // Replace the generic numeric semantic value published by `slider` with the prototype's
    // richer aria-valuetext. Duplicate-key publication updates in place, preserving order.
    var aria_buf: [64]u8 = undefined;
    const aria = std.mem.print(&aria_buf, "{s}, {d:.2} times normal", .{ word, rate }) catch word;
    ctx.inner.semantics.publish(uic.semantic.describeSlider(
        range.el.get().key,
        "Eating policy",
        aria,
        enabled,
        ctx.isFocused(range.el.get().key),
    ));

    return new_value;
}
