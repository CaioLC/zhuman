//! `reload` — a watch over files: it looks at their modification times on a timer and reports
//! whether any appeared, changed or went away since the last look. It knows nothing of what the
//! files hold or what a change means to the caller.

const std = @import("std");

/// The modification times of the files at `paths`, relative to the directory looked in, looked
/// at on a timer.
pub fn Watch(comptime paths: []const []const u8) type {
    return struct {
        const Self = @This();

        stamps: [paths.len]i128 = @splat(0),
        primed: bool = false,
        wait: f32 = 0,

        /// How often, in seconds, the files are looked at.
        pub const period: f32 = 0.5;

        /// Whether a file in the working directory appeared, changed or went away since the last
        /// look. Looks at most every `period` seconds of `dt`; the first look only records what
        /// is there.
        pub fn poll(self: *Self, io: std.Io, dt: f32) bool {
            self.wait -= dt;
            if (self.wait > 0) return false;
            self.wait = period;
            return self.look(io, std.Io.Dir.cwd());
        }

        /// Record the files' times in `dir`, a missing one as none; true when they differ from
        /// the last look's.
        pub fn look(self: *Self, io: std.Io, dir: std.Io.Dir) bool {
            var now: [paths.len]i128 = @splat(0);
            for (paths, &now) |path, *t| {
                if (dir.statFile(io, path, .{})) |st| t.* = st.mtime.nanoseconds else |_| {}
            }
            const differs = self.primed and !std.mem.eql(i128, &now, &self.stamps);
            self.stamps = now;
            self.primed = true;
            return differs;
        }
    };
}

// ============================ Tests =====================================================

const testing = std.testing;

test "the watch reports a change only after its first look, and only when a time moves" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "watched.txt", .data = ".{}" });
    var watch = Watch(&.{"watched.txt"}){};
    try testing.expect(!watch.look(testing.io, tmp.dir)); // the first look records
    try testing.expect(!watch.look(testing.io, tmp.dir)); // nothing moved
    var f = try tmp.dir.openFile(testing.io, "watched.txt", .{ .mode = .read_write });
    try f.setTimestamps(testing.io, .{
        .access_timestamp = .{ .new = .fromNanoseconds(0) },
        .modify_timestamp = .{ .new = .fromNanoseconds(std.time.ns_per_s * 1_000_000_000) },
    });
    f.close(testing.io);
    try testing.expect(watch.look(testing.io, tmp.dir));
    try testing.expect(!watch.look(testing.io, tmp.dir));
    try tmp.dir.deleteFile(testing.io, "watched.txt");
    try testing.expect(watch.look(testing.io, tmp.dir)); // a file going away is a change too
}
