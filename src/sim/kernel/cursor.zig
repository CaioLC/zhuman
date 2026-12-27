//! The cursor the UI asks for: the `Kind` vocabulary, and `State`, the resource group that holds
//! this frame's request. The host applies it to the platform after the build.

const std = @import("std");

/// The cursor vocabulary. Widgets request one during build; the last hovered control
/// built wins, matching paint order without leaking cursor meaning into the generic UI.
pub const Kind = enum {
    default,
    pointer,
    text,
    grab,
    grabbing,
    horizontal_resize,
    not_allowed,
};

pub const State = struct {
    requested: Kind = .default,

    pub fn beginFrame(self: *State) void {
        self.requested = .default;
    }

    pub fn request(self: *State, kind: Kind) void {
        self.requested = kind;
    }
};

test "cursor requests reset to default and later hovered controls win" {
    var state: State = .{};
    state.request(.pointer);
    state.request(.text);
    try std.testing.expectEqual(Kind.text, state.requested);
    state.beginFrame();
    try std.testing.expectEqual(Kind.default, state.requested);
}
