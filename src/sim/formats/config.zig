//! `config` — the game's knobs, in one file: what the player chooses, and what the simulation
//! is tuned to.
//!
//! - `Settings`, the player's choices, kept between launches in the settings file, below.
//!   `Difficulty` is one of them, and the type whose multipliers the simulation scales its
//!   terms by.
//! - `Config`, the simulation's tuning, which the systems and the queries read through
//!   `Resources.config`. No file holds it.
//!
//! The settings file is `settings.zon`, in the per-user preference folder the saves share
//! (`SDL_GetPrefPath`).
//!
//! The file is ZON, one field per setting and a `version`, written by
//! `std.zon.stringify.serialize` and read field by field: the text is parsed once
//! (`std.zig.Ast` + `std.zig.ZonGen`) and each field is read on its own (`std.zon.parse.fromZoir`),
//! so a bad field keeps its default and the good ones still load. An unknown field is ignored;
//! a value of the wrong type, an enum name this build does not have, or a brightness off its
//! range or its 5-step grid keeps that field's default; text that is not ZON keeps every
//! default. What was wrong is logged once, and nothing is written until the settings change.
//!
//! `Store` writes the settings when they have changed and then held still for `settle_s` of
//! real time, so a drag of BRIGHTNESS over many frames is one write, and on quit if a change
//! is still waiting (`flush`). A write goes to a temporary file renamed over the old one
//! (`std.Io.Dir.createFileAtomic`), so a failed write leaves the file as it was; it is logged
//! and the game goes on. With no folder (`Store.dir` null) the settings hold for the session
//! and nothing is written.

const std = @import("std");
const Band = @import("../res.zig").Band;

const Allocator = std.mem.Allocator;

/// How hard the land is: the multipliers on what every verb and build costs and what every
/// verb yields. `effects.terms` and `effects.price` apply them, so every reader of a verb's
/// terms or a good's price (the systems, the quotes, the cards) sees the same scaled numbers.
/// The run's active difficulty is `Sim.difficulty`; `Requested.difficulty` is the one the
/// player has chosen, which becomes active when a run begins and at each day boundary.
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
/// host. Difficulty acts on the simulation: the host writes it each frame as the run's request
/// (`sim.Requested`), which a new run starts at and a run under way takes from the next day
/// onward; a load sets it to the difficulty the save was at.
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
    /// `build_ui` projects it onto `View.text_smooth` each frame.
    text: Text = .sharp,
    /// The window mode; the game launches in the one the settings file holds, windowed by
    /// default.
    window: Window = .windowed,

    /// The multiply brightness asks of every painted colour: 1 at 100%.
    pub fn brightnessFactor(self: Settings) f32 {
        return self.brightness / 100;
    }
};

/// The simulation's tuning: the numbers the systems and the queries read through
/// `Resources.config`. Never written at runtime, held by no file, and not part of `Sim`, so a
/// fresh run keeps them. They are fields rather than consts scattered across the systems, the
/// queries and the templates.
pub const Config = struct {
    /// Game-seconds per in-game day: the tempo every per-day rate (metabolism, starvation,
    /// spoilage-as-displayed) is expressed against, and the day counter's divisor. It lives
    /// here (not `main.zig`) so library systems can convert per-day rates to per-`dt` amounts.
    secs_per_day: f32 = 20,

    // —— condition bands ——
    /// Vigor fraction at or below which an agent is SPENT.
    spent_frac: f32 = 0.12,
    /// Vigor fraction below which an agent is WEARY.
    weary_frac: f32 = 0.35,
    /// Yield multiplier once an agent is no longer `.alive`. A constant step, not a linear
    /// slide: a slide churned the bands and felt bad.
    weary_yield: f32 = 0.7,

    // —— metabolism ——
    /// Vigor drained per day once the larder is empty, at the normal ration: about 2.5 days
    /// from a full tank to death. The drain scales with `Metabolism.rate` (`tick.metabolize`),
    /// so a meager ration starves slower than this and a lavish one faster.
    starve_per_day: f32 = 4.0,
    /// The share of each food good an agent holds that rots a day (`tick.update_food`), the
    /// same for every good that counts toward food: a surplus cannot simply be banked forever.
    spoils_per_day: f32 = 0.1,
    /// Vigor regained per day at full speed, the limit the body approaches however much it
    /// eats (`regen`).
    regen_full_per_day: f32 = 10.0,
    /// The share of full speed the normal ration regains. It sets the curve: every further
    /// normal ration closes the same share of what is left, so returns to eating diminish.
    regen_at_normal: f32 = 0.8,
    /// The bounded metabolism-rate range and default. `Metabolism.rate` is a scalar multiplier
    /// the player sets continuously; the range and default are config (not UI words), and
    /// `clampMetabolism` is the one place a rate is made legal. Normal is `1.0`; ration and
    /// feast are points inside `[min, max]`. The top is a feast far beyond what a lone actor's
    /// labor can feed. The default, the ration a body begins at, is the meagerest: a run begins
    /// poor, and the normal ration is something to work up to.
    metabolism_rate_min: f32 = 0.5,
    metabolism_rate_max: f32 = 5.0,
    metabolism_rate_default: f32 = 0.5,

    // —— capital ——
    /// Share of a cancelled build's item lines that comes back (`ledger_sys.refund`). Flat, not
    /// prorated by how far the work got: the cost is paid in full at `capital.begin` and nothing
    /// draws it down over time, so a time-proportional refund would imply a consumption schedule
    /// the sim doesn't run. What it means is salvage. The stockpiles, the energy and the hours are
    /// gone: which goods paid a stockpile was the payment's choice, and nothing keeps which.
    cancel_refund: f32 = 0.5,

    // —— trade ——
    /// Materials a food costs to take from the passerby's board, at level 0. The two rates sit
    /// either side of what bare hands make of an hour (about a material for a food), so an actor
    /// good at one of the two gains by trading for the other.
    food_ask: f32 = 1.2,
    /// Materials a food fetches when given to the board, at level 0.
    food_bid: f32 = 0.8,
    /// The chance one traded lot is noticed; `queries.market.noticed` compounds it over a
    /// visit's lots.
    notice_per_lot: f32 = 0.3,
    /// The chance a ware that did not move at all is repriced (`queries.market.reprice`).
    notice_idle: f32 = 0.3,

    /// Which band a vigor fraction falls in. The single definition of the two
    /// thresholds: the band of a vigor is `condition(vigor.v / vigor.max)`.
    pub fn condition(self: Config, frac: f32) Band {
        if (frac <= self.spent_frac) return .spent;
        if (frac < self.weary_frac) return .weary;
        return .alive;
    }

    /// Labor's yield multiplier for an agent in this condition.
    pub fn yield_of(self: Config, c: Band) f32 {
        return if (c == .alive) 1.0 else self.weary_yield;
    }

    /// Vigor regained per day while the food it holds feeds an agent eating at `rate`:
    /// `full × (1 − (1 − at_normal)^rate)`. Saturating, so each further unit of food restores
    /// less than the one before: at the shipped 0.8, half the normal ration regains 55% of full
    /// speed and twice it 96%. `metabolize` applies it and `outlook` projects with it.
    pub fn regen(self: Config, rate: f32) f32 {
        return self.regen_full_per_day * (1.0 - std.math.pow(f32, 1.0 - self.regen_at_normal, self.clampMetabolism(rate)));
    }

    /// How fast a body works at `rate`, as a share of the pace the normal ration keeps: the
    /// recovery curve again (`regen`), so the ration that restores a body faster also moves its
    /// hands faster, by ever less. `1.0` at normal; a body eating the meagerest ration and an
    /// unfed one both work at the slowest pace, the meagerest ration's. `resolve_busy` advances
    /// labor and builds by it and `outlook` publishes it; a generator's cycle is not the body's
    /// work and keeps its clock.
    pub fn pace(self: Config, rate: f32, fed: bool) f32 {
        const slowest = self.regen(self.metabolism_rate_min);
        const now = if (fed) @max(self.regen(rate), slowest) else slowest;
        return now / (self.regen_full_per_day * self.regen_at_normal);
    }

    /// Clamp a metabolism rate into the authoritative `[min, max]` band: the one place a rate
    /// is made legal, used on reset and by any UI that sets the rate.
    pub fn clampMetabolism(self: Config, rate: f32) f32 {
        return std.math.clamp(rate, self.metabolism_rate_min, self.metabolism_rate_max);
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
        if (!@hasField(File, name)) @compileError("config.File does not hold Settings." ++ name);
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

test "Config.clampMetabolism bounds the rate into [min, max]" {
    const cfg = Config{};
    try std.testing.expect(cfg.metabolism_rate_min < 1.0 and 1.0 < cfg.metabolism_rate_max); // normal is inside
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cfg.clampMetabolism(1.0), 1e-6);
    try std.testing.expectApproxEqAbs(cfg.metabolism_rate_min, cfg.clampMetabolism(cfg.metabolism_rate_min / 5), 1e-6); // clamps low
    try std.testing.expectApproxEqAbs(cfg.metabolism_rate_max, cfg.clampMetabolism(cfg.metabolism_rate_max * 5), 1e-6); // clamps high
    try std.testing.expectApproxEqAbs(@as(f32, 1.3), cfg.clampMetabolism(1.3), 1e-6); // in-band untouched
    try std.testing.expectEqual(cfg.metabolism_rate_default, (comp.Metabolism{}).rate); // default matches component
    try std.testing.expectEqual(cfg.metabolism_rate_min, cfg.metabolism_rate_default); // a body begins at the meagerest
}


test "Config.regen saturates: the normal ration regains its share of full speed and each further ration less" {
    const cfg = Config{};
    const full = cfg.regen_full_per_day;
    const left = 1.0 - cfg.regen_at_normal; // the share of full speed the normal ration leaves
    try std.testing.expectApproxEqAbs(cfg.regen_at_normal * full, cfg.regen(1.0), 1e-4);
    try std.testing.expectApproxEqAbs((1.0 - @sqrt(left)) * full, cfg.regen(0.5), 1e-4);
    try std.testing.expectApproxEqAbs((1.0 - left * left) * full, cfg.regen(2.0), 1e-4);
    // Decreasing marginal returns: the second half-ration adds less than the first, and the
    // top of the band is short of full speed by a hair.
    try std.testing.expect(cfg.regen(1.0) - cfg.regen(0.5) < cfg.regen(0.5));
    try std.testing.expect(cfg.regen(cfg.metabolism_rate_max) < full);
    try std.testing.expect(cfg.regen(cfg.metabolism_rate_max) > 0.99 * full);
}


test "Config.pace: the normal ration keeps the pace, a meager or unfed body the slowest, a feast a little more" {
    const cfg = Config{};
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cfg.pace(1.0, true), 1e-5);
    const slowest = cfg.pace(cfg.metabolism_rate_min, true);
    try std.testing.expect(slowest < 1.0 and slowest > 0);
    try std.testing.expectEqual(slowest, cfg.pace(1.0, false)); // unfed
    try std.testing.expectEqual(slowest, cfg.pace(0.01, true)); // below the band
    // More food, more pace, by ever less, and never past what full speed is of normal.
    const feast = cfg.pace(2.0, true);
    const top = cfg.pace(cfg.metabolism_rate_max, true);
    try std.testing.expect(feast > 1.0 and top > feast);
    try std.testing.expect(feast - 1.0 < 1.0 - slowest);
    try std.testing.expect(top < 1.0 / cfg.regen_at_normal);
}
