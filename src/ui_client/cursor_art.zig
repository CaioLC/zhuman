//! The cursor art: one pixel map for every `cursor.Kind`, converted to RGBA at compile time.
//! Each glyph is line art drawn the way the game draws a box: a dark body, a one-pixel line,
//! and a one-pixel dark halo around the outside so the line still parts from a light ground.
//! A map names palette roles, not colours: `.` is transparent, `#` the body and halo (the
//! theme's `bg`), `o` the line (`fg`), `g` the gold line (`acc`). `rgba(art, scale, theme)`
//! resolves them against the `Theme` it is given, so the cursors follow the installed
//! palette. Every pixel is fully opaque or fully transparent. Each map is `size` x `size`
//! logical pixels; `rgba(art, 2, theme)` is its nearest-neighbour doubling, the alternate
//! image SDL picks on a 2x display. Pure data and SDL-free.

const std = @import("std");
const theme_mod = @import("./theme.zig");

const Theme = theme_mod.Theme;

pub const size = 32;

pub const Art = struct {
    rows: [size]*const [size]u8,
    hot_x: u8,
    hot_y: u8,
};

/// A tail-less pennant: a vertical left edge, a 45-degree right edge down to the shoulder,
/// a flat step back, and a 45-degree run down-left to the foot. The hotspot is the line's tip.
pub const arrow: Art = .{
    .hot_x = 1,
    .hot_y = 1,
    .rows = .{
        "###.............................",
        "#o##............................",
        "#oo##...........................",
        "#o#o##..........................",
        "#o##o##.........................",
        "#o###o##........................",
        "#o####o##.......................",
        "#o#####o##......................",
        "#o######o##.....................",
        "#o#######o##....................",
        "#o########o##...................",
        "#o#########o##..................",
        "#o##########o##.................",
        "#o####oooooooo#.................",
        "#o###o#########.................",
        "#o##o##.........................",
        "#o#o##..........................",
        "#oo##...........................",
        "#o##............................",
        "###.............................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
    },
};

/// A pointing hand, index finger up. The hotspot is the top of the fingertip, centred
/// across the finger.
pub const pointer: Art = .{
    .hot_x = 15,
    .hot_y = 11,
    .rows = .{
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        ".............#####..............",
        "............##ooo##.............",
        "............#o###o#.............",
        "............#o###o#.............",
        "............#o###o#.............",
        "............#o###o#.............",
        "............#o###o#.............",
        "............#o###o########......",
        "............#o###oooo#ooo####...",
        "............#o###o###o###ooo##..",
        "............#o###o###o###o##o#..",
        "..........###o##############o#..",
        "..........#ooo##############o#..",
        "..........#o##o#############o#..",
        "..........#o###o############o#..",
        "..........##o##############o##..",
        "...........##o#############o#...",
        "............##o############o#...",
        ".............##o###########o#...",
        "..............#o###########o#...",
        "..............#ooooooooooooo#...",
        "..............###############...",
    },
};

/// A thin terminal-style I-beam with split serifs, its line in gold so it parts from the
/// cream text it sits over. The hotspot is the middle of the beam.
pub const text: Art = .{
    .hot_x = 15,
    .hot_y = 15,
    .rows = .{
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "............#######.............",
        "............#gg#gg#.............",
        "............###g###.............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "..............#g#...............",
        "............###g###.............",
        "............#gg#gg#.............",
        "............#######.............",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
    },
};

/// An open hand, palm toward the viewer, thumb out to the left. The hotspot is the palm.
pub const grab: Art = .{
    .hot_x = 15,
    .hot_y = 15,
    .rows = .{
        "................................",
        "................................",
        "............#####...............",
        "........#####ooo#####...........",
        ".......##oooo###oooo##..........",
        ".......#o###o###o###o####.......",
        ".......#o###o###o###oooo##......",
        ".......#o###o###o###o###o#......",
        "...#####o###o###o###o###o#......",
        "..##oo##o###o###o###o###o#......",
        "..#o##o#o###o###o###o###o#......",
        "..#o###oo###o###o###o###o#......",
        "..##o###o###o###o###o###o#......",
        "...##o######o###o###o###o#......",
        "....##o#################o#......",
        ".....##o################o#......",
        "......##o###############o#......",
        ".......##o#############o##......",
        "........#o############o##.......",
        "........##o###########o#........",
        ".........#o###########o#........",
        ".........#ooooooooooooo#........",
        ".........###############........",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
    },
};

/// A closed hand, its line gold: gold is pressed. The hotspot is the palm.
pub const grabbing: Art = .{
    .hot_x = 15,
    .hot_y = 15,
    .rows = .{
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        ".........#############..........",
        "........##ggg#ggg#ggg####.......",
        "........#g###g###g###ggg##......",
        "........#g###g###g###g##g#......",
        ".......###g#############g#......",
        "......##ggg#############g#......",
        "......#g################g#......",
        "......#g################g#......",
        "......##g###############g#......",
        ".......##g##############g#......",
        "........##g############g##......",
        ".........##g###########g#.......",
        "..........#g###########g#.......",
        "..........#ggggggggggggg#.......",
        "..........###############.......",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
    },
};

/// A filled octagon token with a top-left to bottom-right bar. The hotspot is its centre.
pub const not_allowed: Art = .{
    .hot_x = 15,
    .hot_y = 15,
    .rows = .{
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "...........#########............",
        "..........##ooooooo##...........",
        ".........##ooooooooo##..........",
        "........##oo#######oo##.........",
        ".......##ooo########oo##........",
        "......##ooooo########oo##.......",
        "......#oo##ooo########oo#.......",
        "......#oo###ooo#######oo#.......",
        "......#oo####ooo######oo#.......",
        "......#oo#####ooo#####oo#.......",
        "......#oo######ooo####oo#.......",
        "......#oo#######ooo###oo#.......",
        "......#oo########ooo##oo#.......",
        "......##oo########ooooo##.......",
        ".......##oo########ooo##........",
        "........##oo#######oo##.........",
        ".........##ooooooooo##..........",
        "..........##ooooooo##...........",
        "...........#########............",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
    },
};

/// A horizontal double arrow on a one-pixel shaft. The hotspot is its centre.
pub const ew_resize: Art = .{
    .hot_x = 15,
    .hot_y = 15,
    .rows = .{
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "........###.........###.........",
        ".......##o#.........#o##........",
        "......##oo#.........#oo##.......",
        ".....##o#o#.........#o#o##......",
        "....##o##o###########o##o##.....",
        "....#o####ooooooooooo####o#.....",
        "....##o##o###########o##o##.....",
        ".....##o#o#.........#o#o##......",
        "......##oo#.........#oo##.......",
        ".......##o#.........#o##........",
        "........###.........###.........",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
        "................................",
    },
};

/// Every map, for the tests.
const all = [_]Art{ arrow, pointer, text, grab, grabbing, not_allowed, ew_resize };

/// The RGBA8 bytes (row-major, R G B A per pixel) of `art` at `scale` times its logical size,
/// its inks resolved against `theme`.
pub fn rgba(comptime art: Art, comptime scale: usize, comptime theme: Theme) [size * scale * size * scale * 4]u8 {
    @setEvalBranchQuota(200_000);
    const side = size * scale;
    var out: [side * side * 4]u8 = undefined;
    for (0..side) |y| {
        for (0..side) |x| {
            const px = ink(art.rows[y / scale][x / scale], theme) orelse
                @compileError("cursor art uses only '.', '#', 'o' and 'g'");
            @memcpy(out[(y * side + x) * 4 ..][0..4], &px);
        }
    }
    return out;
}

/// The RGBA a map character stands for under `theme`, or null for an unknown character.
fn ink(ch: u8, theme: Theme) ?[4]u8 {
    const c = switch (ch) {
        '.' => return .{ 0, 0, 0, 0 },
        '#' => theme.bg,
        'o' => theme.fg,
        'g' => theme.acc,
        else => return null,
    };
    return .{ c.r, c.g, c.b, 255 };
}

test "each map uses only the four marks" {
    for (all) |art| {
        for (art.rows) |row| {
            for (row) |ch| try std.testing.expect(ink(ch, .{}) != null);
        }
    }
}

test "each hotspot sits on an opaque pixel inside its glyph's bounding box" {
    for (all) |art| {
        var x0: usize = size;
        var y0: usize = size;
        var x1: usize = 0;
        var y1: usize = 0;
        for (art.rows, 0..) |row, y| {
            for (row, 0..) |ch, x| {
                if (ch == '.') continue;
                x0 = @min(x0, x);
                y0 = @min(y0, y);
                x1 = @max(x1, x);
                y1 = @max(y1, y);
            }
        }
        try std.testing.expect(art.rows[art.hot_y][art.hot_x] != '.');
        try std.testing.expect(art.hot_x >= x0 and art.hot_x <= x1 and art.hot_y >= y0 and art.hot_y <= y1);
    }
}

test "the halo is closed: no line pixel touches a transparent one or the canvas edge" {
    for (all) |art| {
        for (art.rows, 0..) |row, y| {
            for (row, 0..) |ch, x| {
                if (ch != 'o' and ch != 'g') continue;
                try std.testing.expect(x > 0 and y > 0 and x < size - 1 and y < size - 1);
                for ([_]usize{ y - 1, y, y + 1 }) |ny| {
                    for ([_]usize{ x - 1, x, x + 1 }) |nx| {
                        try std.testing.expect(art.rows[ny][nx] != '.');
                    }
                }
            }
        }
    }
}

test "gold lines only the I-beam and the pressed hand, and neither mixes in cream" {
    for (all, 0..) |art, i| {
        const golden = i == 2 or i == 4; // text, grabbing
        var cream = false;
        var gold = false;
        for (art.rows) |row| {
            for (row) |ch| {
                cream = cream or ch == 'o';
                gold = gold or ch == 'g';
            }
        }
        try std.testing.expectEqual(golden, gold);
        try std.testing.expectEqual(!golden, cream);
    }
}

test "rgba resolves the marks against the theme and doubles by nearest neighbour" {
    const theme: Theme = .{};
    const one = comptime rgba(arrow, 1, .{});
    const two = comptime rgba(arrow, 2, .{});
    const beam = comptime rgba(text, 1, .{});
    const at = struct {
        fn px(bytes: []const u8, side: usize, x: usize, y: usize) [4]u8 {
            return bytes[(y * side + x) * 4 ..][0..4].*;
        }
    }.px;
    try std.testing.expectEqual([4]u8{ 0, 0, 0, 0 }, at(&one, size, 31, 31));
    try std.testing.expectEqual([4]u8{ theme.bg.r, theme.bg.g, theme.bg.b, 255 }, at(&one, size, 0, 0));
    try std.testing.expectEqual([4]u8{ theme.fg.r, theme.fg.g, theme.fg.b, 255 }, at(&one, size, 1, 1));
    try std.testing.expectEqual([4]u8{ theme.acc.r, theme.acc.g, theme.acc.b, 255 }, at(&beam, size, 15, 15));
    for ([_][2]usize{ .{ 0, 0 }, .{ 1, 0 }, .{ 0, 1 }, .{ 1, 1 } }) |d| {
        try std.testing.expectEqual(at(&one, size, 1, 13), at(&two, size * 2, 2 + d[0], 26 + d[1]));
    }
}
