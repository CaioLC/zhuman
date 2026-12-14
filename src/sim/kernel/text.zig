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
