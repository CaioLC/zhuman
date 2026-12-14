//! `roster_files` — where the roster's files are, the copies the binary carries, and the catalog loaded from them.

const std = @import("std");
const roster = @import("./roster.zig");

const Allocator = std.mem.Allocator;
const Catalog = roster.Catalog;

pub const Error = roster.Error;

pub const File = enum {
    actions,
    goods,
    recipes,
    technologies,

    pub fn path(self: File) []const u8 {
        return switch (self) {
            .actions => "assets/roster/actions.zon",
            .goods => "assets/roster/goods.zon",
            .recipes => "assets/roster/recipes.zon",
            .technologies => "assets/roster/technologies.zon",
        };
    }
};

/// Every file's path, in `File` order: what the host's watch looks at (`reload.zig`).
pub const file_paths = paths: {
    const names = @typeInfo(File).@"enum".field_names;
    var out: [names.len][]const u8 = undefined;
    for (names, &out) |name, *p| p.* = @field(File, name).path();
    break :paths out;
};

/// The files' bytes. `recipes` and `technologies` default to no records.
pub const Sources = struct {
    actions: [:0]const u8,
    goods: [:0]const u8,
    recipes: [:0]const u8 = ".{}",
    technologies: [:0]const u8 = ".{}",
};

/// The copy compiled into the binary.
pub const shipped = Sources{
    .actions = @embedFile("actions.zon"),
    .goods = @embedFile("goods.zon"),
    .recipes = @embedFile("recipes.zon"),
    .technologies = @embedFile("technologies.zon"),
};

/// The directory, relative to the working directory, whose files override the shipped ones.
pub const roster_dir = "assets/roster";

/// The most bytes one file may hold.
const max_file_bytes = 4 << 20;

/// Which file a load failed on, and why.
pub const Diagnostics = struct {
    file: File = .actions,
    /// Why the file was refused (`roster.Diagnostics`).
    refused: roster.Diagnostics = .{},
    /// Why the file could not be read; empty when it was.
    unread_buf: [64]u8 = undefined,
    unread_len: usize = 0,

    /// Why, in words, without the file's path.
    pub fn message(self: *const Diagnostics) []const u8 {
        if (self.unread_len > 0) return self.unread_buf[0..self.unread_len];
        return self.refused.message();
    }
};

/// The catalog of `src`, checked across its files (`Catalog.check`). On an error nothing is
/// kept, and `diag`, if given, names the file and says why.
pub fn load(gpa: Allocator, src: Sources, diag: ?*Diagnostics) Error!Catalog {
    var scratch = Diagnostics{};
    const d = diag orelse &scratch;
    d.unread_len = 0;
    var cat = Catalog.init(gpa);
    errdefer cat.deinit();
    d.file = .actions;
    try cat.load_actions(src.actions, &d.refused);
    d.file = .goods;
    try cat.load_goods(src.goods, &d.refused);
    d.file = .recipes;
    try cat.load_recipes(src.recipes, &d.refused);
    d.file = .technologies;
    try cat.load_technologies(src.technologies, &d.refused);
    d.file = .goods;
    try cat.check(&d.refused);
    return cat;
}

/// The catalog of `dir`: each file it holds replaces the shipped copy of that file, and a file
/// it lacks falls back to the shipped one. A file that is there and cannot be read fails the
/// load like a parse error.
pub fn loadDir(gpa: Allocator, io: std.Io, dir: std.Io.Dir, diag: ?*Diagnostics) Error!Catalog {
    const names = @typeInfo(File).@"enum".field_names;
    var src = shipped;
    var owned: [names.len]?[:0]u8 = @splat(null);
    defer for (owned) |o| if (o) |bytes| gpa.free(bytes);
    inline for (names, 0..) |name, i| {
        const file: File = @field(File, name);
        if (dir.readFileAllocOptions(io, std.fs.path.basename(file.path()), gpa, .limited(max_file_bytes), .of(u8), 0)) |bytes| {
            owned[i] = bytes;
            @field(src, name) = bytes;
        } else |err| switch (err) {
            error.FileNotFound => {},
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                if (diag) |d| {
                    d.file = file;
                    const why = std.mem.print(&d.unread_buf, "cannot read: {s}", .{@errorName(err)}) catch d.unread_buf[0..0];
                    d.unread_len = why.len;
                }
                return error.Invalid;
            },
        }
    }
    return load(gpa, src, diag);
}

/// The catalog of `roster_dir` when the working directory has one, else the shipped one.
pub fn loadData(gpa: Allocator, io: std.Io, diag: ?*Diagnostics) Error!Catalog {
    var dir = std.Io.Dir.cwd().openDir(io, roster_dir, .{}) catch return load(gpa, shipped, diag);
    defer dir.close(io);
    return loadDir(gpa, io, dir, diag);
}

const testing = std.testing;

test "the shipped files load" {
    var d = Diagnostics{};
    var cat = load(testing.allocator, shipped, &d) catch |err| {
        std.debug.print("{s}: {s}\n", .{ d.file.path(), d.message() });
        return err;
    };
    defer cat.deinit();
    try testing.expect(cat.actions.len > 0);
    try testing.expect(cat.goods.len > 0);
    try testing.expect(cat.recipes.len > 0);
    try testing.expect(cat.tech.len > 0);
    try testing.expectEqualStrings("assets/roster/goods.zon", file_paths[1]);
}

test "a directory overrides the files it holds and falls back for the rest; a broken file is named" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "goods.zon", .data = ".{ .{ .name = \"Berries\", .attr = .{ .food = 9.0, .good = true }, .effects = null, .copy = null } }" });
    {
        var cat = try loadDir(testing.allocator, testing.io, tmp.dir, null);
        defer cat.deinit();
        try testing.expectEqual(@as(usize, 1), cat.goods.len); // the directory's goods
        try testing.expectEqual(@as(?f32, 9.0), cat.goods[0].attr.food);
        try testing.expect(roster.find_action(&cat, "forage") != null); // the shipped verbs
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "recipes.zon", .data = ".{ .{ .di = \"make_spear\" } }" });
    var d = Diagnostics{};
    try testing.expectError(error.Invalid, loadDir(testing.allocator, testing.io, tmp.dir, &d));
    try testing.expectEqual(File.recipes, d.file);
    try testing.expect(std.mem.startsWith(u8, d.message(), "1:"));
}
