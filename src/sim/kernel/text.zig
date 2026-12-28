//! Text utilities: a name between a type's case and a file's, and text held inline (`Inline`, `Id`)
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

/// Text held inline, at most `cap` bytes, so a component or an event can carry it with nothing
/// to point into. Zeroed past `len`, so two with the same text compare equal (`std.meta.eql`).
pub fn Inline(comptime cap: usize) type {
    if (cap > std.math.maxInt(u16)) @compileError("an Inline holds at most 65535 bytes");
    const Len = if (cap <= std.math.maxInt(u8)) u8 else u16;
    return struct {
        const Self = @This();

        /// The most bytes one holds.
        pub const capacity = cap;

        bytes: [cap]u8 = @splat(0),
        len: Len = 0,

        /// `written` held inline, or null when it is longer than `capacity`.
        pub fn of(written: []const u8) ?Self {
            if (written.len > cap) return null;
            var self = Self{ .len = @intCast(written.len) };
            @memcpy(self.bytes[0..written.len], written);
            return self;
        }

        /// `written` held inline; a text longer than `capacity` is a compile error.
        pub fn literal(comptime written: []const u8) Self {
            if (written.len > cap) @compileError(std.fmt.comptimePrint("{d} bytes do not fit an Inline({d})", .{ written.len, cap }));
            return of(written).?;
        }

        pub fn slice(self: *const Self) []const u8 {
            return self.bytes[0..self.len];
        }

        /// The text zero-terminated, which takes the byte past it: `len` is below `capacity`.
        pub fn sliceZ(self: *const Self) [:0]const u8 {
            std.debug.assert(self.len < cap);
            return self.bytes[0..self.len :0];
        }

        /// Whether the text reads `written`.
        pub fn is(self: *const Self, written: []const u8) bool {
            return std.mem.eql(u8, self.slice(), written);
        }
    };
}

/// A recipe's id (`roster.Recipe.id`) held inline, the same across a roster reload.
pub const Id = Inline(31);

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

test "an inline text past 255 bytes counts its length in a u16, and one with a byte to spare ends in zero" {
    const Line = Inline(256);
    try std.testing.expect(@FieldType(Line, "len") == u16);
    try std.testing.expect(@FieldType(Id, "len") == u8);
    const full: [256]u8 = @splat('a');
    try std.testing.expectEqual(@as(usize, 256), Line.of(&full).?.slice().len);
    const url = Inline(8).literal("a.b/c");
    try std.testing.expectEqualStrings("a.b/c", url.sliceZ());
    try std.testing.expectEqual(@as(u8, 0), url.sliceZ().ptr[url.len]);
}

test "lowerName puts a sentence-case name into a sentence" {
    var buf: [48]u8 = undefined;
    try std.testing.expectEqualStrings("fishing rod", lowerName("Fishing rod", &buf));
    try std.testing.expectEqualStrings("", lowerName("", &buf));
}
