const std = @import("std");
const sdl = @import("sdl3");
const cursor_art = @import("./cursor_art.zig");
const Theme = @import("./theme.zig").Theme;

const log = std.log.scoped(.cursor);

/// Host cursor vocabulary. Widgets request one during build; the last hovered control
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

/// The drawn art `kind` shows.
pub fn art(comptime kind: Kind) cursor_art.Art {
    return switch (kind) {
        .default => cursor_art.arrow,
        .pointer => cursor_art.pointer,
        .text => cursor_art.text,
        .grab => cursor_art.grab,
        .grabbing => cursor_art.grabbing,
        .horizontal_resize => cursor_art.ew_resize,
        .not_allowed => cursor_art.not_allowed,
    };
}

/// The SDL system cursor shown for `kind` when its drawn cursor cannot be created. SDL 3
/// has no grab or grabbing shape, so both stand in with the four-way move.
pub fn systemCursor(kind: Kind) sdl.mouse.SystemCursor {
    return switch (kind) {
        .default => .default,
        .pointer => .pointer,
        .text => .text,
        .grab, .grabbing => .move,
        .horizontal_resize => .east_west_resize,
        .not_allowed => .not_allowed,
    };
}

/// Main-thread SDL cursor resources: one drawn colour cursor per kind. A kind whose drawn
/// cursor SDL cannot create logs once and takes its system cursor instead; one SDL cannot
/// create either stays null and shows the platform default, rather than making application
/// startup fail.
pub const PlatformCursors = struct {
    cursors: std.EnumArray(Kind, ?sdl.mouse.Cursor) = .initFill(null),
    active: ?Kind = null,

    /// Every kind's cursor, its art inked from `theme`.
    pub fn init(comptime theme: Theme) PlatformCursors {
        var self: PlatformCursors = .{};
        inline for (comptime std.enums.values(Kind)) |kind| {
            self.cursors.set(kind, initDrawn(art(kind), theme) orelse fallback(kind));
        }
        return self;
    }

    pub fn deinit(self: *PlatformCursors) void {
        // Stop SDL from referring to a cursor before destroying our owned handles.
        sdl.mouse.set(sdl.mouse.getDefault() catch null) catch {};
        for (self.cursors.values) |maybe| {
            if (maybe) |cursor| cursor.deinit();
        }
        self.* = .{};
    }

    pub fn apply(self: *PlatformCursors, kind: Kind) void {
        if (self.active == kind) return;
        sdl.mouse.set(self.cursors.get(kind) orelse (sdl.mouse.getDefault() catch null)) catch return;
        self.active = kind;
    }

    fn fallback(kind: Kind) ?sdl.mouse.Cursor {
        log.warn("the drawn {s} cursor could not be created; using the system cursor", .{@tagName(kind)});
        return sdl.mouse.Cursor.initSystem(systemCursor(kind)) catch null;
    }
};

/// A colour cursor from `a`, with its doubled image attached as the alternate SDL uses on a
/// 2x display; null when SDL cannot build it. A missing alternate leaves the 1x image, which
/// SDL scales.
fn initDrawn(comptime a: cursor_art.Art, comptime theme: Theme) ?sdl.mouse.Cursor {
    const base = artSurface(a, 1, theme) catch return null;
    // SDL_CreateColorCursor copies the images; the surfaces are ours to release.
    defer base.deinit();
    if (artSurface(a, 2, theme)) |double| {
        defer double.deinit();
        base.addAlternateImage(double) catch {};
    } else |_| {}
    return sdl.mouse.Cursor.initColor(base, a.hot_x, a.hot_y) catch null;
}

fn artSurface(comptime a: cursor_art.Art, comptime scale: usize, comptime theme: Theme) !sdl.surface.Surface {
    const side = cursor_art.size * scale;
    const bytes = comptime cursor_art.rgba(a, scale, theme);
    const surface = try sdl.surface.Surface.init(side, side, sdl.pixels.Format.array_rgba_32);
    errdefer surface.deinit();
    const pixels = surface.getPixels() orelse return error.SurfaceNotWritable;
    const pitch = surface.getPitch();
    for (0..side) |y| {
        @memcpy(pixels[y * pitch ..][0 .. side * 4], bytes[y * side * 4 ..][0 .. side * 4]);
    }
    return surface;
}

test {
    _ = cursor_art;
}

test "cursor requests reset to default and later hovered controls win" {
    var state: State = .{};
    state.request(.pointer);
    state.request(.text);
    try std.testing.expectEqual(Kind.text, state.requested);
    state.beginFrame();
    try std.testing.expectEqual(Kind.default, state.requested);
}

test "every kind has drawn art, its hotspot on the glyph" {
    inline for (comptime std.enums.values(Kind)) |kind| {
        const a = art(kind);
        try std.testing.expect(a.rows[a.hot_y][a.hot_x] != '.');
    }
}

test "each kind falls back to its SDL system cursor, the hands to move" {
    try std.testing.expectEqual(sdl.mouse.SystemCursor.default, systemCursor(.default));
    try std.testing.expectEqual(sdl.mouse.SystemCursor.pointer, systemCursor(.pointer));
    try std.testing.expectEqual(sdl.mouse.SystemCursor.text, systemCursor(.text));
    try std.testing.expectEqual(sdl.mouse.SystemCursor.move, systemCursor(.grab));
    try std.testing.expectEqual(sdl.mouse.SystemCursor.move, systemCursor(.grabbing));
    try std.testing.expectEqual(sdl.mouse.SystemCursor.east_west_resize, systemCursor(.horizontal_resize));
    try std.testing.expectEqual(sdl.mouse.SystemCursor.not_allowed, systemCursor(.not_allowed));
}
