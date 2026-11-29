//! The hand-out archives `zig build dist` writes: a build-time tool that packs files into a
//! `.zip` or a `.tar.gz` at the archive's root, with the standard library's deflate and tar
//! writer and no host tool.
//!
//!     pack <zip|tgz> <output> (<name> <mode> <input>)...
//!
//! `name` is the entry's path inside the archive, `mode` its octal permission bits (`755` for an
//! executable), `input` the file whose bytes it holds. Every entry carries the same timestamp,
//! 1980-01-01 00:00 UTC (the earliest a zip can name), so the same inputs give the same bytes.

const std = @import("std");
const Io = std.Io;
const Writer = Io.Writer;
const flate = std.compress.flate;
const zip = std.zip;

pub const Format = enum { zip, tgz };

pub const Entry = struct {
    name: []const u8,
    mode: u32,
    bytes: []const u8,
};

/// 1980-01-01 00:00 UTC, as seconds since the POSIX epoch (tar) and in MS-DOS form (zip).
const fixed_mtime: u64 = 315532800;
const dos_time: u16 = 0;
const dos_date: u16 = (0 << 9) | (1 << 5) | 1;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);
    if (args.len < 3 or (args.len - 3) % 3 != 0)
        fatal("usage: pack <zip|tgz> <output> (<name> <mode> <input>)...", .{});
    const format = std.meta.stringToEnum(Format, args[1]) orelse fatal("unknown format '{s}'", .{args[1]});

    const entries = try arena.alloc(Entry, (args.len - 3) / 3);
    for (entries, 0..) |*e, i| {
        const a = args[3 + i * 3 ..][0..3];
        e.* = .{
            .name = a[0],
            .mode = std.fmt.parseInt(u32, a[1], 8) catch fatal("bad mode '{s}'", .{a[1]}),
            .bytes = Io.Dir.cwd().readFileAlloc(io, a[2], arena, .unlimited) catch |err|
                fatal("cannot read {s}: {t}", .{ a[2], err }),
        };
    }

    const archive = try pack(arena, format, entries);
    Io.Dir.cwd().writeFile(io, .{ .sub_path = args[2], .data = archive }) catch |err|
        fatal("cannot write {s}: {t}", .{ args[2], err });
}

fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("pack: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}

/// The archive's bytes, allocated with `gpa`.
pub fn pack(gpa: std.mem.Allocator, format: Format, entries: []const Entry) ![]u8 {
    var out = try Writer.Allocating.initCapacity(gpa, 1 << 16);
    errdefer out.deinit();
    switch (format) {
        .zip => try writeZip(gpa, &out.writer, entries),
        .tgz => try writeTarGz(gpa, &out.writer, entries),
    }
    return out.toOwnedSlice();
}

fn deflate(gpa: std.mem.Allocator, bytes: []const u8, container: flate.Container, out: *Writer) !void {
    const window = try gpa.alloc(u8, flate.max_window_len);
    defer gpa.free(window);
    var c = try flate.Compress.init(out, window, container, .best);
    try c.writer.writeAll(bytes);
    try c.finish();
}

fn writeTarGz(gpa: std.mem.Allocator, out: *Writer, entries: []const Entry) !void {
    var tar_bytes = try Writer.Allocating.initCapacity(gpa, 1 << 16);
    defer tar_bytes.deinit();
    var tar: std.tar.Writer = .{ .underlying_writer = &tar_bytes.writer };
    for (entries) |e| try tar.writeFileBytes(e.name, e.bytes, .{ .mode = e.mode, .mtime = fixed_mtime });
    try tar.finishPedantically();
    try deflate(gpa, tar_bytes.written(), .gzip, out);
}

/// A zip of deflated entries (stored where deflate does not shrink one). The central
/// directory says "made by Unix" and carries each entry's mode, which Unix unzip restores and
/// Windows' extractors ignore.
fn writeZip(gpa: std.mem.Allocator, out: *Writer, entries: []const Entry) !void {
    const Located = struct { crc: u32, method: zip.CompressionMethod, size: u32, offset: u32 };
    const located = try gpa.alloc(Located, entries.len);
    defer gpa.free(located);

    var body = try Writer.Allocating.initCapacity(gpa, 1 << 16);
    defer body.deinit();
    for (entries, located) |e, *l| {
        body.clearRetainingCapacity();
        try deflate(gpa, e.bytes, .raw, &body.writer);
        const stored = body.written().len >= e.bytes.len;
        const data = if (stored) e.bytes else body.written();
        l.* = .{
            .crc = std.hash.Crc32.hash(e.bytes),
            .method = if (stored) .store else .deflate,
            .size = std.math.cast(u32, data.len) orelse return error.EntryTooLarge,
            .offset = std.math.cast(u32, out.end) orelse return error.ArchiveTooLarge,
        };
        try out.writeStruct(zip.LocalFileHeader{
            .signature = zip.local_file_header_sig,
            .version_needed_to_extract = 20,
            .flags = .{ .encrypted = false, ._ = 0 },
            .compression_method = l.method,
            .last_modification_time = dos_time,
            .last_modification_date = dos_date,
            .crc32 = l.crc,
            .compressed_size = l.size,
            .uncompressed_size = @intCast(e.bytes.len),
            .filename_len = @intCast(e.name.len),
            .extra_len = 0,
        }, .little);
        try out.writeAll(e.name);
        try out.writeAll(data);
    }

    const cd_offset = std.math.cast(u32, out.end) orelse return error.ArchiveTooLarge;
    for (entries, located) |e, l| {
        try out.writeStruct(zip.CentralDirectoryFileHeader{
            .signature = zip.central_file_header_sig,
            .version_made_by = (3 << 8) | 20, // Unix, spec 2.0
            .version_needed_to_extract = 20,
            .flags = .{ .encrypted = false, ._ = 0 },
            .compression_method = l.method,
            .last_modification_time = dos_time,
            .last_modification_date = dos_date,
            .crc32 = l.crc,
            .compressed_size = l.size,
            .uncompressed_size = @intCast(e.bytes.len),
            .filename_len = @intCast(e.name.len),
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = (0o100000 | e.mode) << 16, // a regular file, its mode
            .local_file_header_offset = l.offset,
        }, .little);
        try out.writeAll(e.name);
    }
    try out.writeStruct(zip.EndRecord{
        .signature = zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(entries.len),
        .record_count_total = @intCast(entries.len),
        .central_directory_size = @intCast(out.end - cd_offset),
        .central_directory_offset = cd_offset,
        .comment_len = 0,
    }, .little);
}

const testing = std.testing;

/// Bytes that deflate shrinks (the repeat) and bytes it does not (one byte), so both zip
/// methods are exercised.
const test_entries = [_]Entry{
    .{ .name = "game.exe", .mode = 0o755, .bytes = "MZ" ++ @as([1600]u8, @splat('z')) },
    .{ .name = "LICENSE.txt", .mode = 0o644, .bytes = "x" },
};

test "a tar.gz holds each entry at the root with its mode and bytes" {
    const archive = try pack(testing.allocator, .tgz, &test_entries);
    defer testing.allocator.free(archive);

    var in: Io.Reader = .fixed(archive);
    var window: [flate.max_window_len]u8 = undefined;
    var gz: flate.Decompress = .init(&in, .gzip, &window);
    var name_buf: [256]u8 = undefined;
    var link_buf: [256]u8 = undefined;
    var it: std.tar.Iterator = .init(&gz.reader, .{ .file_name_buffer = &name_buf, .link_name_buffer = &link_buf });
    for (test_entries) |want| {
        const file = (try it.next()) orelse return error.TestMissingEntry;
        try testing.expectEqualStrings(want.name, file.name);
        try testing.expectEqual(want.mode, file.mode);
        var got: Writer.Allocating = .init(testing.allocator);
        defer got.deinit();
        try it.streamRemaining(file, &got.writer);
        try testing.expectEqualSlices(u8, want.bytes, got.written());
    }
    try testing.expect((try it.next()) == null);
}

test "a zip's central directory names each entry, its mode and its bytes" {
    const archive = try pack(testing.allocator, .zip, &test_entries);
    defer testing.allocator.free(archive);

    // The archive has no comment, so the end record is its last bytes.
    var tail: Io.Reader = .fixed(archive[archive.len - @sizeOf(zip.EndRecord) ..]);
    const end = try tail.takeStruct(zip.EndRecord, .little);
    try testing.expectEqualSlices(u8, &zip.end_record_sig, &end.signature);
    try testing.expectEqual(@as(u16, test_entries.len), end.record_count_total);
    var cd: Io.Reader = .fixed(archive[end.central_directory_offset..]);
    for (test_entries) |want| {
        const h = try cd.takeStruct(zip.CentralDirectoryFileHeader, .little);
        try testing.expectEqualSlices(u8, &zip.central_file_header_sig, &h.signature);
        try testing.expectEqualStrings(want.name, try cd.take(h.filename_len));
        try testing.expectEqual(want.mode, (h.external_file_attributes >> 16) & 0o777);

        var local: Io.Reader = .fixed(archive[h.local_file_header_offset..]);
        const lh = try local.takeStruct(zip.LocalFileHeader, .little);
        try testing.expectEqualStrings(want.name, try local.take(lh.filename_len));
        const data = try local.take(lh.compressed_size);
        const bytes = switch (lh.compression_method) {
            .store => data,
            .deflate => blk: {
                var raw: Io.Reader = .fixed(data);
                var window: [flate.max_window_len]u8 = undefined;
                var inflate: flate.Decompress = .init(&raw, .raw, &window);
                break :blk try inflate.reader.allocRemaining(testing.allocator, .unlimited);
            },
            else => return error.TestUnexpectedMethod,
        };
        defer if (lh.compression_method == .deflate) testing.allocator.free(bytes);
        try testing.expectEqualSlices(u8, want.bytes, bytes);
        try testing.expectEqual(std.hash.Crc32.hash(want.bytes), lh.crc32);
    }
}

test "the same entries give the same archive" {
    for ([_]Format{ .zip, .tgz }) |format| {
        const a = try pack(testing.allocator, format, &test_entries);
        defer testing.allocator.free(a);
        const b = try pack(testing.allocator, format, &test_entries);
        defer testing.allocator.free(b);
        try testing.expectEqualSlices(u8, a, b);
    }
}
