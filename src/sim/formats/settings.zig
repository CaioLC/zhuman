//! `settings` — what the player chooses: `Settings`, kept between launches in the settings file,
//! below. `Difficulty` is one of them, and the type whose multipliers the simulation scales its
//! terms by.
//!
//! The settings file is `settings.zon`, in the per-user preference folder the saves share. Each
//! field is read on its own, so a bad field keeps its default and the good ones still load.
//!
//! `Store` writes the settings once they have held still for `settle_s`, and on quit (`flush`),
//! through a temporary file renamed over the old one.

const std = @import("std");

const Allocator = std.mem.Allocator;

/// How hard the land is: the multipliers on what every verb and build costs and what every
/// verb yields. `effects.terms` and `effects.price` apply them, so every reader of a verb's
/// terms or a good's price (the systems, the quotes, the cards) sees the same scaled numbers.
/// The run's difficulty is the player's setting, `Settings.difficulty`: a change applies at once.
pub const Difficulty = enum {
    abundant,
    temperate,
    harsh,
    barren,

    /// The multiplier on a verb's or a build's energy and resources. Hours are time, not a
    /// cost, and are never scaled.
    pub fn cost(self: Difficulty) f32 {
        return switch (self) {
            .abundant => 0.8,
            .temperate => 1.0,
            .harsh => 1.25,
            .barren => 1.5,
        };
    }

    /// The multiplier on a verb's yields: each draw's scale and its vigor restored.
    pub fn yield(self: Difficulty) f32 {
        return switch (self) {
            .abundant => 1.25,
            .temperate => 1.0,
            .harsh => 0.8,
            .barren => 0.65,
        };
    }

    /// What a cost is rounded to once it is scaled: the step its card prints. A verb's tile
    /// prints its costs to the tenth (`−1.7e −0.2ma`), a build's row prints whole units.
    pub const Step = enum { tenth, whole };

    /// An authored cost at this difficulty. Temperate returns it untouched. Otherwise the
    /// scaled amount is rounded to the nearest `step` (half away from zero), so the amount
    /// charged is the amount shown; a nonzero cost never rounds below one step.
    pub fn costOf(self: Difficulty, authored: f32, step: Step) f32 {
        if (self == .temperate or authored <= 0) return authored;
        const per: f32 = switch (step) {
            .tenth => 10,
            .whole => 1,
        };
        return @max(@round(authored * self.cost() * per) / per, 1 / per);
    }

    /// An authored yield at this difficulty: the draw's scale, unrounded (a draw is not a
    /// count). Temperate returns it untouched.
    pub fn yieldOf(self: Difficulty, authored: f32) f32 {
        if (self == .temperate) return authored;
        return authored * self.yield();
    }
};

/// The player's settings, shared by the title screen and the session menu. Kept between
/// launches in the settings file (below), which the host reads before the window
/// opens and writes when they change. Window mode, UI scale, brightness and text act on the
/// host. Difficulty acts on the simulation, which holds the settings as a resource group
/// (`sim.Resources.settings`) and reads it there; a load sets it to the difficulty the save was at.
pub const Settings = struct {
    pub const UiScale = enum {
        p90,
        p100,
        p110,
        p125,

        /// The 100% option renders at 1.1× the authored size, the demo's baseline; the
        /// options are percentages of it.
        pub const base: f32 = 1.1;

        pub fn factor(self: UiScale) f32 {
            return base * @as(f32, switch (self) {
                .p90 => 0.9,
                .p100 => 1.0,
                .p110 => 1.1,
                .p125 => 1.25,
            });
        }
    };
    /// BRIGHTNESS's range and step, in percent; 100 is the palette as authored.
    pub const Brightness = struct {
        pub const min: f32 = 80;
        pub const max: f32 = 140;
        pub const step: f32 = 5;
    };
    /// How glyphs are rasterized: `sharp` is one-bit, every pixel ink or not; `smooth` is
    /// anti-aliased.
    pub const Text = enum { sharp, smooth };
    /// Whether the game shows in a window or fills the display.
    pub const Window = enum { windowed, fullscreen };

    difficulty: Difficulty = .temperate,
    ui_scale: UiScale = .p100,
    /// Percent; the host multiplies every painted colour by `brightnessFactor` before present.
    brightness: f32 = 100,
    /// The text feature reads it where a span is rasterized.
    text: Text = .sharp,
    /// The window mode; the game launches in the one the settings file holds, windowed by
    /// default.
    window: Window = .windowed,

    /// The multiply brightness asks of every painted colour: 1 at 100%.
    pub fn brightnessFactor(self: Settings) f32 {
        return self.brightness / 100;
    }
};

// ============================ The settings file ============================================

/// The file's name in the preference folder.
pub const file_name = "settings.zon";

/// The shape's version: what a write puts in the file.
pub const version: u32 = 1;

/// The largest file `read` accepts.
pub const max_bytes: usize = 64 * 1024;

/// How long the settings hold still, in real seconds, before a change is written: long enough
/// that a slider drag or a run of key steps settles into one write, short enough that a crash
/// loses at most the last second's change.
pub const settle_s: f32 = 1.0;

/// A setting, by its `Settings` field name.
pub const Field = std.meta.FieldEnum(Settings);

/// The file as written: the version, then every setting.
const File = struct {
    version: u32 = version,
    difficulty: Difficulty,
    ui_scale: Settings.UiScale,
    brightness: f32,
    text: Settings.Text,
    window: Settings.Window,
};

comptime {
    for (@typeInfo(Settings).@"struct".field_names) |name| {
        if (!@hasField(File, name)) @compileError("settings.File does not hold Settings." ++ name);
    }
}

/// What a read kept at its default, and why.
pub const Report = struct {
    /// The text is not ZON, or not a struct: every setting is its default.
    corrupt: bool = false,
    /// The fields whose value was rejected and kept at its default.
    rejected: std.EnumSet(Field) = .empty,
    /// Fields this build does not know, ignored.
    unknown: u32 = 0,
    /// The file's version when it is not this build's (missing reads as null).
    other_version: bool = false,

    pub fn clean(self: Report) bool {
        return !self.corrupt and self.rejected.count() == 0 and self.unknown == 0 and !self.other_version;
    }
};

/// The settings in `src`, each bad field at its default, and what was bad.
pub fn decode(gpa: Allocator, src: [:0]const u8) error{OutOfMemory}!struct { Settings, Report } {
    var out: Settings = .{};
    var report: Report = .{};
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var ast = try std.zig.Ast.parse(gpa, src, .{ .mode = .zon });
    defer ast.deinit(gpa);
    if (ast.errors.len > 0) return .{ out, .{ .corrupt = true } };
    var zoir = try std.zig.ZonGen.generate(gpa, ast, .{ .parse_str_lits = false });
    defer zoir.deinit(gpa);
    if (zoir.hasCompileErrors()) return .{ out, .{ .corrupt = true } };

    const root = std.zig.Zoir.Node.Index.root.get(&zoir);
    const lit = switch (root) {
        .struct_literal => |s| s,
        .empty_literal => return .{ out, .{ .other_version = true } },
        else => return .{ out, .{ .corrupt = true } },
    };
    var saw_version = false;
    for (lit.names, 0..) |name_nts, i| {
        const name = name_nts.get(&zoir);
        const node = lit.vals.at(@intCast(i));
        if (std.mem.eql(u8, name, "version")) {
            saw_version = true;
            const v = parseField(u32, arena, &ast, &zoir, node) orelse 0;
            if (v != version) report.other_version = true;
            continue;
        }
        const field = std.meta.stringToEnum(Field, name) orelse {
            report.unknown += 1;
            continue;
        };
        switch (field) {
            inline else => |f| {
                const T = @FieldType(Settings, @tagName(f));
                if (parseField(T, arena, &ast, &zoir, node)) |v| {
                    if (valid(f, v)) {
                        @field(out, @tagName(f)) = v;
                        continue;
                    }
                }
                report.rejected.insert(f);
            },
        }
    }
    if (!saw_version) report.other_version = true;
    return .{ out, report };
}

/// The field's value as a `T`, or null when it is not one. Its own source text is parsed on
/// its own, because `std.zon.parse.fromZoir` reads from the root whatever node it is given.
fn parseField(comptime T: type, arena: Allocator, ast: *const std.zig.Ast, zoir: *const std.zig.Zoir, node: std.zig.Zoir.Node.Index) ?T {
    const text = arena.dupeSentinel(u8, ast.getNodeSource(node.getAstNode(zoir)), 0) catch return null;
    var diag: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{ .gpa = arena, .arena = arena, .source = text, .diagnostics = &diag }) catch null;
}

/// Whether `v` is a value the field can hold: BRIGHTNESS is finite, inside its range and on
/// its step's grid; every enum value parsed is one of its names already.
fn valid(comptime f: Field, v: @FieldType(Settings, @tagName(f))) bool {
    if (f != .brightness) return true;
    const b = Settings.Brightness;
    if (!std.math.isFinite(v) or v < b.min or v > b.max) return false;
    const steps = (v - b.min) / b.step;
    return @abs(steps - @round(steps)) < 1e-4;
}

/// `s` as the file's ZON text.
pub fn encode(arena: Allocator, s: Settings) ![]const u8 {
    var file: File = .{ .difficulty = undefined, .ui_scale = undefined, .brightness = undefined, .text = undefined, .window = undefined };
    inline for (@typeInfo(Settings).@"struct".field_names) |name| @field(file, name) = @field(s, name);
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.zon.stringify.serialize(file, .{}, &out.writer);
    try out.writer.writeByte('\n');
    return out.written();
}

/// Write `s` to `file_name` in `dir`, replacing what is there.
pub fn write(io: std.Io, dir: std.Io.Dir, gpa: Allocator, s: Settings) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const text = try encode(arena.allocator(), s);
    var file = try dir.createFileAtomic(io, file_name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.replace(io);
}

/// The settings `file_name` in `dir` holds, defaults for what it does not, and one log line
/// when it holds something bad. A missing file is every default, silently; one that does not
/// read is every default and a warning.
pub fn read(io: std.Io, dir: std.Io.Dir, gpa: Allocator) Settings {
    const src = dir.readFileAllocOptions(io, file_name, gpa, .limited(max_bytes), .of(u8), 0) catch |err| {
        if (err != error.FileNotFound) std.log.warn("{s} did not read ({s}); the settings are their defaults", .{ file_name, @errorName(err) });
        return .{};
    };
    defer gpa.free(src);
    const s, const report = decode(gpa, src) catch {
        std.log.warn("{s} did not read (out of memory); the settings are their defaults", .{file_name});
        return .{};
    };
    if (!report.clean()) logReport(report);
    return s;
}

fn logReport(r: Report) void {
    if (r.corrupt) return std.log.warn("{s} is not a settings file; the settings are their defaults until one changes", .{file_name});
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    var it = r.rejected.iterator();
    var first = true;
    while (it.next()) |f| {
        w.print("{s}{s}", .{ if (first) "" else ", ", @tagName(f) }) catch {};
        first = false;
    }
    std.log.warn("{s}: default kept for [{s}], {d} unknown field(s) ignored{s}", .{
        file_name, w.buffered(), r.unknown, if (r.other_version) ", not this build's version" else "",
    });
}

/// The settings as the file holds them, and the rule for when to write them again.
pub const Store = struct {
    /// The preference folder; null means nothing is written.
    dir: ?std.Io.Dir = null,
    /// What the file holds, or what a write last tried to put there.
    written: Settings = .{},
    /// The settings as last seen, and the real time they have held still since.
    seen: Settings = .{},
    still_s: f32 = 0,

    /// A store over `dir` whose file holds `loaded`.
    pub fn init(dir: ?std.Io.Dir, loaded: Settings) Store {
        return .{ .dir = dir, .written = loaded, .seen = loaded };
    }

    /// Called once a frame with the live settings and the frame's real time: a change that
    /// has held still for `settle_s` is written.
    pub fn update(self: *Store, io: std.Io, gpa: Allocator, current: Settings, real_dt: f32) void {
        if (!std.meta.eql(current, self.seen)) {
            self.seen = current;
            self.still_s = 0;
            return;
        }
        if (std.meta.eql(current, self.written)) return;
        self.still_s += real_dt;
        if (self.still_s >= settle_s) self.commit(io, gpa, current);
    }

    /// Write a change still waiting; on quit.
    pub fn flush(self: *Store, io: std.Io, gpa: Allocator, current: Settings) void {
        if (!std.meta.eql(current, self.written)) self.commit(io, gpa, current);
    }

    /// Write `current`. It counts as written even when the write fails, so a failure is logged
    /// once per change rather than every frame.
    fn commit(self: *Store, io: std.Io, gpa: Allocator, current: Settings) void {
        self.written = current;
        self.seen = current;
        const dir = self.dir orelse return;
        write(io, dir, gpa, current) catch |err| std.log.warn("{s} was not written: {s}", .{ file_name, @errorName(err) });
    }
};

const testing = std.testing;
const comp = @import("../components.zig");

fn decodeText(src: [:0]const u8) !struct { Settings, Report } {
    return decode(testing.allocator, src);
}

test "every field round-trips through the file" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const s: Settings = .{ .difficulty = .barren, .ui_scale = .p125, .brightness = 135, .text = .smooth, .window = .fullscreen };
    try write(testing.io, tmp.dir, testing.allocator, s);
    try testing.expectEqual(s, read(testing.io, tmp.dir, testing.allocator));
    // And over an existing file.
    const t: Settings = .{ .difficulty = .abundant, .ui_scale = .p90, .brightness = 80 };
    try write(testing.io, tmp.dir, testing.allocator, t);
    try testing.expectEqual(t, read(testing.io, tmp.dir, testing.allocator));
    const text = try tmp.dir.readFileAlloc(testing.io, file_name, testing.allocator, .limited(max_bytes));
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, ".version = 1") != null);
    try testing.expect(std.mem.indexOf(u8, text, ".difficulty = .abundant") != null);
}

test "a missing file is every default" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectEqual(Settings{}, read(testing.io, tmp.dir, testing.allocator));
}

test "a corrupt file is every default" {
    for ([_][:0]const u8{ "this is not ZON", ".{ .difficulty = ", "42", "" }) |src| {
        const s, const r = try decodeText(src);
        try testing.expectEqual(Settings{}, s);
        try testing.expect(r.corrupt);
    }
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = "\x00\xff junk" });
    try testing.expectEqual(Settings{}, read(testing.io, tmp.dir, testing.allocator));
}

test "a bad field keeps its default and the good fields load" {
    const s, const r = try decodeText(
        \\.{ .version = 1, .difficulty = .brutal, .ui_scale = .p110, .brightness = 120, .text = "smooth", .window = .fullscreen, .volume = 3 }
    );
    try testing.expectEqual(Settings{ .ui_scale = .p110, .brightness = 120, .window = .fullscreen }, s);
    try testing.expect(r.rejected.contains(.difficulty));
    try testing.expect(r.rejected.contains(.text));
    try testing.expectEqual(@as(usize, 2), r.rejected.count());
    try testing.expectEqual(@as(u32, 1), r.unknown);
    try testing.expect(!r.corrupt and !r.other_version);
}

test "a brightness off its range or its grid is rejected, not clamped" {
    for ([_][:0]const u8{ ".{ .brightness = 200 }", ".{ .brightness = 75 }", ".{ .brightness = 112 }", ".{ .brightness = nan }", ".{ .brightness = -inf }" }) |src| {
        const s, const r = try decodeText(src);
        try testing.expectEqual(@as(f32, 100), s.brightness);
        try testing.expect(r.rejected.contains(.brightness));
    }
    const s, const r = try decodeText(".{ .version = 1, .brightness = 85 }");
    try testing.expectEqual(@as(f32, 85), s.brightness);
    try testing.expect(r.clean());
}

test "a missing field is its default, and a file without a version still reads" {
    const s, const r = try decodeText(".{ .window = .fullscreen }");
    try testing.expectEqual(Settings{ .window = .fullscreen }, s);
    try testing.expect(r.other_version and r.rejected.count() == 0);
}

test "a drag of many frames writes once, after the settings hold still" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = Store.init(tmp.dir, .{});
    var s: Settings = .{};
    // Nothing changed: nothing is written.
    for (0..120) |_| store.update(testing.io, testing.allocator, s, 1.0 / 60.0);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, file_name, .{}));
    // A drag: the value moves every frame for 60 frames.
    for (0..60) |i| {
        s.brightness = 80 + @as(f32, @floatFromInt(i % 13)) * 5;
        store.update(testing.io, testing.allocator, s, 1.0 / 60.0);
    }
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, file_name, .{}));
    // Held still, it is written once the settle time has passed, and not again.
    var frames: u32 = 0;
    while (std.meta.eql(store.written, Settings{})) : (frames += 1) store.update(testing.io, testing.allocator, s, 1.0 / 60.0);
    try testing.expect(frames >= 60 and frames <= 62);
    try testing.expectEqual(s, read(testing.io, tmp.dir, testing.allocator));
    try tmp.dir.deleteFile(testing.io, file_name);
    for (0..240) |_| store.update(testing.io, testing.allocator, s, 1.0 / 60.0);
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, file_name, .{}));
}

test "a change still settling is written on quit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var store = Store.init(tmp.dir, .{});
    store.flush(testing.io, testing.allocator, .{});
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, file_name, .{}));
    const s: Settings = .{ .text = .smooth };
    store.update(testing.io, testing.allocator, s, 1.0 / 60.0);
    store.flush(testing.io, testing.allocator, s);
    try testing.expectEqual(s, read(testing.io, tmp.dir, testing.allocator));
}

test "a bad file is not overwritten until a setting changes" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const bad = ".{ .brightness = 200, .text = .smooth }\n";
    try tmp.dir.writeFile(testing.io, .{ .sub_path = file_name, .data = bad });
    const loaded = read(testing.io, tmp.dir, testing.allocator);
    try testing.expectEqual(Settings{ .text = .smooth }, loaded);
    var store = Store.init(tmp.dir, loaded);
    for (0..240) |_| store.update(testing.io, testing.allocator, loaded, 1.0 / 60.0);
    store.flush(testing.io, testing.allocator, loaded);
    const text = try tmp.dir.readFileAlloc(testing.io, file_name, testing.allocator, .limited(max_bytes));
    defer testing.allocator.free(text);
    try testing.expectEqualStrings(bad, text);
}

test "a failed write is logged and the game goes on" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // A directory where the file should be: the rename over it fails.
    try tmp.dir.createDir(testing.io, file_name, .default_dir);
    var store = Store.init(tmp.dir, .{});
    const s: Settings = .{ .window = .fullscreen };
    store.flush(testing.io, testing.allocator, s);
    try testing.expectEqual(s, store.written);
    // With no folder, a change is kept for the session and nothing is written.
    var none = Store.init(null, .{});
    none.flush(testing.io, testing.allocator, s);
    try testing.expectEqual(s, none.written);
}
