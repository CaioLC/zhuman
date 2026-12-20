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

/// An id held inline, at most `capacity` bytes, so a component or an event can carry it with
/// nothing to point into: a recipe's (`roster.Recipe.id`), the same across a roster reload.
/// Zeroed past `len`, so two ids with the same text compare equal (`std.meta.eql`).
pub const Id = struct {
    pub const capacity = 31;

    bytes: [capacity]u8 = @splat(0),
    len: u8 = 0,

    /// `written` as an id, or null when it is longer than `capacity`.
    pub fn of(written: []const u8) ?Id {
        if (written.len > capacity) return null;
        var id = Id{};
        @memcpy(id.bytes[0..written.len], written);
        id.len = @intCast(written.len);
        return id;
    }

    pub fn slice(self: *const Id) []const u8 {
        return self.bytes[0..self.len];
    }

    /// Whether this id reads `written`.
    pub fn is(self: *const Id, written: []const u8) bool {
        return std.mem.eql(u8, self.slice(), written);
    }
};

/// A record name in sentence position — "Your fishing rod broke." — by lowering the first
/// letter; names are authored in sentence case.
pub fn lowerName(name: []const u8, buf: *[48]u8) []const u8 {
    const n = @min(name.len, buf.len);
    @memcpy(buf[0..n], name[0..n]);
    if (n > 0) buf[0] = std.ascii.toLower(buf[0]);
    return buf[0..n];
}

test "snake and pascal are inverses on a type's name" {
    try std.testing.expectEqualStrings("water_c", comptime snake("WaterC"));
    try std.testing.expectEqualStrings("fishing_rod", comptime snake("FishingRod"));
    try std.testing.expectEqualStrings("food", comptime snake("Food"));
    try std.testing.expectEqualStrings("RootCellar", comptime pascal(snake("RootCellar")));
}

test "an id holds its text inline, refuses one too long, and equals another with the same text" {
    const a = Id.of("make_root_cellar").?;
    try std.testing.expectEqualStrings("make_root_cellar", a.slice());
    try std.testing.expect(a.is("make_root_cellar") and !a.is("make_root"));
    try std.testing.expect(std.meta.eql(a, Id.of("make_root_cellar").?));
    const longest: [Id.capacity]u8 = @splat('a');
    const past: [Id.capacity + 1]u8 = @splat('a');
    try std.testing.expect(Id.of(&longest) != null);
    try std.testing.expect(Id.of(&past) == null);
    try std.testing.expect(Id.of("").?.is(""));
}

test "lowerName puts a sentence-case name into a sentence" {
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("fishing rod", lowerName("Fishing rod", &buf));
    try std.testing.expectEqualStrings("", lowerName("", &buf));
}
