//! `web_link` — a web address in running text that opens in the system's browser. Only the
//! address is the link: the words around it stay plain labels in the caller's style.
//!
//! The look is the game's text link (`REPLAY`, `TRADE →`): `dim` ink lifting to the accent
//! while hot, the pointer cursor, focus shown as that same lift. In running text a resting
//! `dim` word does not read as a link on its own, so the address also sits on a hairline
//! `line2` underline that lifts with it. The underline is out of flow, so it adds no height.
//!
//! Activation (a click, or Enter or Space while focused) asks the host to open the address
//! (the `UrlOpen` event, heard by the host loop in `main.zig`) and consumes the click, so a
//! surface under the link does not also act on it. An inactive link (an address still typing
//! itself out) is the same text at the same size in the same ink, with no underline and no
//! control: nothing moves when it becomes a link, and nothing answers a click before it does.

const std = @import("std");
const ha = @import("ha");
const uic = ha.ui_client;
const style = uic.style;
const Style = style.Style;
const El = uic.elements.El;
const UrlOpen = ha.sim.events.UrlOpen;

/// The address's ink: the text link's.
pub const look: Style = .{ .ink = .dim, .on = &.{.{ .when = .hot, .ink = .acc }} };
/// The address before it is a link: the same ink, with no state to follow.
const resting: Style = .{ .ink = .dim };
const underline: Style = .{ .fill_ink = .line2, .on = &.{.{ .when = .hot, .fill_ink = .acc }} };

/// Make `b` the link to `url`: run the control and, on activation, ask the host to open the
/// address by writing `UrlOpen`. An address longer than the event holds is not asked for.
/// Returns the published interaction, for a caller that paints the hot state itself.
pub fn activate(b: El, url: [:0]const u8) uic.UiCtx.Interaction {
    const q = b.control(.{ .name = url, .role = .button, .ring = false });
    if (b.consume(.clicked)) {
        if (UrlOpen.of(url)) |ev| _ = b.ctx.res.events.writer(UrlOpen).push(ev);
    }
    return q;
}

/// The hairline under a link's box, anchored to its bottom edge and out of flow.
pub fn rule(b: El) !void {
    try b.leaf("underline", .{ .anchor = .bottom_left, .w = .{ .pct_of_parent = 1.0 }, .h = .{ .fixed = 1 } }, .{underline});
}

/// `line` with the address `url` inside it a link, in a row: the words before it, the
/// address, the words after it, each as much as `shown` bytes of the line put on screen (a
/// line typing itself out; `line.len` for one shown whole). The address becomes a link once
/// it is all shown. `spec` styles the plain words and sets the address's size; a line without
/// the address is one plain label.
pub fn linked_line(row: El, line: []const u8, shown: usize, url: [:0]const u8, spec: anytype) !void {
    const upto = @min(shown, line.len);
    const at = std.mem.indexOf(u8, line, url) orelse return row.label("text", line[0..upto], spec);
    const end = at + url.len;
    try row.label("text", line[0..@min(upto, at)], spec);
    const b = try row.box("link", .{ .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row } }, .{});
    const part = line[at..std.math.clamp(upto, at, end)];
    // The control comes before the label, whose state rule reads it.
    if (upto >= end) {
        _ = activate(b, url);
        try b.label("text", part, .{ spec, look });
        try rule(b);
    } else {
        try b.label("text", part, .{ spec, resting });
    }
    try row.label("tail", line[end..@max(upto, end)], spec);
}
