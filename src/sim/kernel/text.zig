//! text transformation utilities
const std = @import("std");

/// `water_c` as `WaterC`.
pub fn pascal(comptime written: []const u8) []const u8 {
    var buf: [written.len]u8 = undefined;
    var n: usize = 0;
    var upper = true;
    for (written) |c| {
        if (c == '_') {
            upper = true;
            continue;
        }
        buf[n] = if (upper) std.ascii.toUpper(c) else c;
        upper = false;
        n += 1;
    }
    const out = buf[0..n].*;
    return &out;
}

/// `WaterC` as `water_c`: the inverse of `pascal`.
pub fn snake(comptime written: []const u8) []const u8 {
    var buf: [written.len * 2]u8 = undefined;
    var n: usize = 0;
    for (written, 0..) |c, i| {
        if (std.ascii.isUpper(c)) {
            if (i > 0) {
                buf[n] = '_';
                n += 1;
            }
            buf[n] = std.ascii.toLower(c);
        } else buf[n] = c;
        n += 1;
    }
    const out = buf[0..n].*;
    return &out;
}

test "snake and pascal are inverses on a type's name" {
    try std.testing.expectEqualStrings("water_c", comptime snake("WaterC"));
    try std.testing.expectEqualStrings("fishing_rod", comptime snake("FishingRod"));
    try std.testing.expectEqualStrings("food", comptime snake("Food"));
    try std.testing.expectEqualStrings("RootCellar", comptime pascal(snake("RootCellar")));
}
