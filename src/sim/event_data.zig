//! The shapes that exist only for events to carry, and more than one event carries. `events.zig`
//! cannot hold them, since every public struct there is an event. A shape only one event carries
//! nests in that event instead (`DebugPoke.LogLine`, `RunSaveFailure.Why`).

const Tag = @import("./ecs.zig").Tag;

/// What a payment, a draw or a refund moved, one line per good: `ActionBegun.paid`,
/// `ActionDone.receipt` and `ActionCancelConfirmed.refund`.
pub const Receipt = struct {
    /// The most lines a receipt holds; a line past it is dropped.
    pub const capacity = 12;

    /// One moved amount of one good.
    pub const Line = struct {
        good: Tag,
        qty: f32,
    };

    /// Zeroed past `len`, so two receipts with the same lines compare equal (`std.meta.eql`).
    lines: [capacity]Line = @splat(.{ .good = @fromBackingInt(0), .qty = 0 }),
    len: u8 = 0,

    /// Append a line; a line past the capacity is dropped.
    pub fn add(self: *Receipt, good: Tag, qty: f32) void {
        if (self.len == self.lines.len) return;
        self.lines[self.len] = .{ .good = good, .qty = qty };
        self.len += 1;
    }

    pub fn slice(self: *const Receipt) []const Line {
        return self.lines[0..self.len];
    }

    /// The sum of every line's quantity.
    pub fn total(self: *const Receipt) f32 {
        var t: f32 = 0;
        for (self.slice()) |l| t += l.qty;
        return t;
    }

    /// Whether a line moved some of a good: what the agent holds changed, and with it what the
    /// agent can do.
    pub fn hasGood(self: *const Receipt) bool {
        for (self.slice()) |l| if (l.qty > 0) return true;
        return false;
    }
};

// ============================ Tests =====================================================

const std = @import("std");
const testing = std.testing;

test "a receipt keeps its lines in order, sums them, and drops a line past its capacity" {
    var r = Receipt{};
    r.add(.Wood, 1.5);
    r.add(.Berries, 2);
    try testing.expectEqual(@as(usize, 2), r.slice().len);
    try testing.expectEqual(Receipt.Line{ .good = .Wood, .qty = 1.5 }, r.slice()[0]);
    try testing.expectEqual(@as(f32, 3.5), r.total());
    for (0..Receipt.capacity) |_| r.add(.Fish, 1);
    try testing.expectEqual(@as(u8, Receipt.capacity), r.len);
}

test "two receipts with the same lines are equal" {
    var a = Receipt{};
    var b = Receipt{};
    a.add(.Rope, 4);
    b.add(.Rope, 4);
    try testing.expect(std.meta.eql(a, b));
}

test "a receipt names a good only when a line moved some of one" {
    var r = Receipt{};
    try testing.expect(!r.hasGood());
    r.add(.Wood, 0);
    try testing.expect(!r.hasGood());
    r.add(.Berries, 1);
    try testing.expect(r.hasGood());
}
