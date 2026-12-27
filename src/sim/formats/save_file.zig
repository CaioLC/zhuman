//! `save_file` — a saved run: the shape of its file, and the file written and read as ZON.
//!
//! A `Save` holds the world, the run's resources (its clock, its log, the stream of chance, the
//! difficulty) and the state as ZON, one `AgentSave` record per live entity that is no holding.
//! Goods, buildings and work are saved by name or recipe id, so a save survives a roster edit.
//!
//! A component or a resource group this file does not name is a compile error, so neither is
//! forgotten. File IO goes through the `std.Io.Dir` the caller passes; `systems/save.zig` makes
//! the run a `Save` and a `Save` the run. `saves` names the slots' files; `SaveSlots` is what each
//! holds.

const std = @import("std");
const comp = @import("../components.zig");
const tags = @import("../tags.zig");
const res_mod = @import("../res.zig");
const logmod = @import("../kernel/log.zig");
const GameState = @import("../state.zig").GameState;

const Allocator = std.mem.Allocator;

/// The shape's version: what a capture writes.
pub const version: u32 = 6;

/// The oldest version a load reads. A file's generator records (`generators`, `attached`) are
/// passed over: a generator's run lives on its building (`GeneratorRun`). A version-2 or -3 file
/// made in Act II does not parse, because it holds a water balance, which the game does not have,
/// and a neighbour of the `carrier` trade, which `NeighboursSave` does not read; one made in Act I
/// holds neither and loads.
pub const oldest: u32 = 2;

/// The largest file `read` accepts.
pub const max_bytes: usize = 4 * 1024 * 1024;

/// Every tag, by its declaration name.
const Tag = @import("../ecs.zig").Tag;

/// The plain components: saved as they are, under these field names of `AgentSave`.
pub const plain = .{
    .{ "vigor", comp.Vigor },
    .{ "metabolism", comp.Metabolism },
};
/// Naming a recipe, saved by its id.
const keyed = .{comp.Busy};
/// A holding's own: saved under its holder (`GoodSave`), `Owner` as the amount and a generator's
/// `GeneratorRun` as its run.
const holding = .{ comp.Owner, comp.GeneratorRun };
/// What a definition's `.attr` sets on a holding: not saved, and spawned again from the roster on
/// load.
const defined = .{ comp.Food, comp.Biomass, comp.Fiber, comp.Fuel, comp.Metal, comp.Minerals, comp.Coin, comp.Decay, comp.Wear, comp.Milestone, comp.WaterC, comp.Generator };
/// Not saved: `Holdings` is rebuilt from the owned goods every tick (`systems/holdings.zig`), and
/// `Condition` is what the vigor says (`systems/condition.zig`).
const excluded = .{ comp.Holdings, comp.Condition };

/// The resource groups the save holds, in `SimSave` and `Save.state`: the clock of `time`, `log`
/// as lines, `random`'s stream, the difficulty of `settings`, and the state `states` is in.
const saved_groups = .{ "time", "log", "random", "settings", "states" };
/// The ones it does not: the tuning and the roster are the build's, the doors to the disk the
/// host's, the slot list what the saves folder holds, the events a frame's, and the rest the
/// device's, the launch's and a frame's.
const unsaved_groups = .{ "config", "catalog", "disk", "saves", "events" } ++
    .{ "font", "renderer", "window", "icons", "renderer_generation", "demo", "dev", "environ", "reduced_motion" } ++
    .{ "input", "cursor" };

/// The save slots: `slot_count` files in the saves folder (`Disk.saves_dir`), one run each.
/// `systems/save.zig` writes and reads them (`RunSave`, `RunLoad`) and lists what each holds
/// (`SaveSlots`).
pub const saves = struct {
    pub const slot_count = 3;

    const files = [slot_count][]const u8{ "slot1.zon", "slot2.zon", "slot3.zon" };

    /// The file of slot `i` in the saves folder.
    pub fn slotFile(i: usize) []const u8 {
        return files[i];
    }
};

fn named(comptime T: type) bool {
    inline for (plain) |p| if (p[1] == T) return true;
    inline for (keyed ++ holding ++ defined ++ excluded) |K| if (K == T) return true;
    return false;
}

comptime {
    for (@typeInfo(comp).@"struct".decl_names) |name| {
        if (!named(@field(comp, name))) @compileError("save_file.zig does not name the component " ++ name ++ ": add it to plain, keyed, holding, defined or excluded");
    }
    for (plain) |p| {
        if (@FieldType(AgentSave, p[0]) != ?p[1]) @compileError("AgentSave." ++ p[0] ++ " is not ?" ++ @typeName(p[1]));
    }
    for (@typeInfo(tags).@"struct".decl_names) |name| {
        if (@sizeOf(@field(tags, name)) != 0) @compileError("the tag " ++ name ++ " carries data a save would lose");
    }
    // Every field's name against every group's, a character at a time.
    @setEvalBranchQuota(20_000);
    for (@typeInfo(res_mod.Resources).@"struct".field_names) |name| {
        var found = false;
        for (saved_groups ++ unsaved_groups) |f| found = found or std.mem.eql(u8, f, name);
        if (!found) @compileError("save_file.zig does not name the resource group Resources." ++ name ++ ": add it to saved_groups or unsaved_groups");
    }
}

/// One good or building an agent holds: `id` is its tag's name (`FishingRod`), `count` its
/// amount, kept at zero once spent, and `run` a generator's run, when it has one.
pub const GoodSave = struct { id: []const u8, count: f32, run: ?RunSave = null };
/// A generator's run (`comp.GeneratorRun`), the recipe attached named by its id rather than its
/// slot in the building's `Generator.v`.
pub const RunSave = struct { attached: ?[]const u8 = null, mode: comp.GeneratorRun.Mode = .off, progress: f32 = 0 };
/// An older file's record of a generator recipe's progress and mode, by the recipe's id (by its
/// good's, in a version-2 file); `off` is an older word for the mode.
pub const GeneratorSave = struct { id: []const u8, progress: f32 = 0, mode: comp.GeneratorRun.Mode = .on, off: bool = false };
/// An older file's record of the recipe attached to a generator, by the generator's id and the
/// recipe's.
pub const AttachSave = struct { building: []const u8, recipe: []const u8 };
/// An older file's balance of one stockpile, the larder's with its quality and its spoilage.
pub const BalanceSave = struct { v: f32 = 0, quality: u8 = 0, spoils: f32 = 0 };
/// An older file's record of what an agent's goods and buildings gave its body and its larder.
pub const GrantedSave = struct { vigor_ceiling: f32 = 0, food_quality: u8 = 0, spoil_scale: f32 = 1 };
/// The work in progress, its recipe by id: a labor's, or the recipe raising a building.
pub const BusySave = struct {
    pub const Doing = union(enum) { labor: []const u8, build: []const u8 };
    doing: Doing,
    total: f32,
    remaining: f32,
    /// An older file's labor quality: a load passes over it, and a capture never writes it.
    quality: ?f32 = null,
};

/// One live entity that is no holding. A null field is a component the entity does not carry.
pub const AgentSave = struct {
    tags: []const Tag = &.{},
    vigor: ?comp.Vigor = null,
    metabolism: ?comp.Metabolism = null,
    /// Everything an agent (an entity carrying `Holdings`) holds, goods and buildings, in entity
    /// order, the ones spent to zero among them; null for an entity that is no agent.
    goods: ?[]const GoodSave = null,
    busy: ?BusySave = null,
    /// An older file's balances: a load passes over them, and a capture never writes them.
    food: ?BalanceSave = null,
    biomass: ?BalanceSave = null,
    fiber: ?BalanceSave = null,
    fuel: ?BalanceSave = null,
    metal: ?BalanceSave = null,
    minerals: ?BalanceSave = null,
    coin: ?BalanceSave = null,
    granted: ?GrantedSave = null,
    /// An older file's list of the verbs the agent held of its own, which agents no longer
    /// have: a load passes over it, and a capture never writes it.
    verbs: ?[]const []const u8 = null,
    /// An older file's buildings, kept apart from its goods: a load places them as goods, and a
    /// capture never writes them.
    buildings: ?[]const GoodSave = null,
    /// An older file's generator records, kept per agent and by recipe: a load passes over
    /// them, and a capture never writes them.
    generators: ?[]const GeneratorSave = null,
    attached: ?[]const AttachSave = null,
};

pub const LineSave = struct { text: []const u8, tone: logmod.Tone = .normal, at: f32 = 0, refused: bool = false };

pub const LogSave = struct {
    pushed: u64 = 0,
    now: f32 = 0,
    /// Oldest first.
    lines: []const LineSave = &.{},
};

/// An older file's neighbour book, in the shape it was written in, its per-item arrays read as
/// lists: a load passes over it, and a capture never writes it.
pub const NeighboursSave = struct {
    pub const Agent = struct {
        first: u8 = 0,
        last: u8 = 0,
        trade: enum { forager, fisher, weaver, woodcutter, miner, smith } = .forager,
        sells: []const u16 = &.{},
        buys: []const u16 = &.{},
        ask: []const u16 = &.{},
        bid: []const u16 = &.{},
        coin: u16 = 0,
    };
    pub const Post = struct { qty: u16 = 0, price: u16 = 0 };
    /// One of the lone actor's Act I offers, by the id of what was offered.
    pub const Offer = struct { id: []const u8, qty: u16 };
    pub const Evidence = struct { item: u8, coin: u16 };

    agents: []const Agent = &.{},
    sell_posts: []const Post = &.{},
    buy_posts: []const Post = &.{},
    act_one: []const Offer = &.{},
    history: []const Evidence = &.{},
    seeded: bool = false,
};

/// An older file's Coin Merchant visit, its per-lot arrays read as lists: a load passes over it,
/// and a capture never writes it.
pub const MerchantSave = struct {
    present: bool = true,
    id: u32 = 1,
    remaining: f32 = -1,
    taken: []const u16 = &.{},
    level: []const i8 = &.{},
};

/// An older file's Exchange: a load passes over it, and a capture never writes it.
pub const ExchangeSave = struct { standing: bool = false };

/// An older file's passerby, its per-ware arrays as lists: a load passes over it, and a capture
/// never writes it.
pub const EncounterSave = struct {
    phase: enum { absent, approaching, present, departed } = .absent,
    id: u32 = 0,
    remaining: f32 = 0,
    stock: []const f32 = &.{},
    visit: []const f32 = &.{},
    sold: []const u16 = &.{},
    bought: []const u16 = &.{},
    level: []const i8 = &.{},
};

/// The run's resources: `Time.elapsed`, the stream of `Random`, the `Log` and the difficulty.
pub const SimSave = struct {
    elapsed: f32,
    /// The Xoshiro256 state.
    prng: [4]u64,
    /// An older file's tutorial flag, its population stand-in, its passerby, its list of the
    /// buildings a run had announced within reach, its Coin Merchant visit and its Exchange: a
    /// load passes over them, and a capture never writes them.
    tutorial_done: ?bool = null,
    population: ?f32 = null,
    encounter: ?EncounterSave = null,
    reach_seen: ?[]const []const u8 = null,
    merchant: ?MerchantSave = null,
    exchange: ?ExchangeSave = null,
    /// An older file's neighbour book (`NeighboursSave`): a load passes over it, and a capture
    /// never writes it.
    neighbours: ?NeighboursSave = null,
    log: LogSave,
    /// The run's difficulty; a file written before it loads as temperate, the terms every run
    /// had then.
    difficulty: res_mod.Difficulty = .temperate,
};

pub const Save = struct {
    version: u32,
    /// act_one, act_two or act_three; a save is never made in title or game_over.
    state: GameState,
    sim: SimSave,
    agents: []const AgentSave,
};

/// What a load could not place.
pub const Report = struct {
    /// Records naming a name or an id the roster no longer has: a good or a building, a
    /// generator's attached recipe, or the work in progress; and a holding past the world's spawn
    /// cap.
    dropped: u32 = 0,
};

/// `s` as ZON text. Through `serializeArbitraryDepth`, because `serialize`'s comptime check that
/// the type is not recursive outgrows its branch quota on the `Save` shape; a `Save` is a tree
/// (`systems/save.zig`'s `capture` builds one), with no cycles.
pub fn encode(arena: Allocator, s: *const Save) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(arena);
    try std.zon.stringify.serializeArbitraryDepth(s.*, .{ .emit_default_optional_fields = false }, &out.writer);
    try out.writer.writeByte('\n');
    return out.written();
}

/// ZON text as a `Save`: `error.UnknownVersion` when its version is outside `oldest`..`version`,
/// `error.ParseZon` when it is not a save.
pub fn decode(arena: Allocator, src: [:0]const u8) !Save {
    var diag: std.zon.parse.Diagnostics = undefined;
    const head = std.zon.parse.fromSlice(struct { version: u32 }, .{
        .gpa = arena, .arena = arena, .source = src, .diagnostics = &diag, .ignore_unknown_fields = true,
    }) catch |err| return logged(err, &diag);
    if (head.version < oldest or head.version > version) return error.UnknownVersion;
    return std.zon.parse.fromSlice(Save, .{ .gpa = arena, .arena = arena, .source = src, .diagnostics = &diag }) catch |err| logged(err, &diag);
}

fn logged(err: error{ OutOfMemory, ParseZon }, diag: *const std.zon.parse.Diagnostics) error{ OutOfMemory, ParseZon } {
    if (err == error.ParseZon) {
        for (diag.errors) |e| std.log.warn("save: {d}:{d}: {s}", .{ e.loc.line + 1, e.loc.column + 1, e.msg });
    }
    return err;
}

/// Write `s` to `sub_path` in `dir`, replacing what is there.
pub fn write(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, gpa: Allocator, s: *const Save) !void {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const text = try encode(arena.allocator(), s);
    var file = try dir.createFileAtomic(io, sub_path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, text);
    try file.replace(io);
}

/// A save read from a file, and the arena that holds its strings and slices.
pub const Loaded = struct {
    save: Save,
    arena: std.heap.ArenaAllocator,

    pub fn deinit(self: *Loaded) void {
        self.arena.deinit();
    }
};

/// Read and parse `sub_path` in `dir`. `error.UnknownVersion` when the file's version is outside
/// `oldest`..`version`; a file that is not a save is `error.ParseZon`, its errors logged as warnings.
pub fn read(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, gpa: Allocator) !Loaded {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const src = try dir.readFileAllocOptions(io, sub_path, a, .limited(max_bytes), .of(u8), 0);
    const s = try decode(a, src);
    return .{ .save = s, .arena = arena };
}

/// What a slot shows: the act, the day and how many people.
pub const Summary = struct { act: u8, day: u32, people: u32 };

/// The act a save's state is in: 2 or 3 past the curtain, else 1.
pub fn actOf(state: GameState) u8 {
    return switch (state) {
        .act_two => 2,
        .act_three => 3,
        .title, .act_one, .game_over => 1,
    };
}

pub fn summary(s: *const Save, cfg: *const res_mod.Config) Summary {
    return .{
        .act = actOf(s.state),
        .day = 1 + std.math.lossyCast(u32, s.sim.elapsed / cfg.secs_per_day),
        .people = people(s),
    };
}

/// How many people a save holds: its records that carry a vigor and are not dead, as the
/// session menu counts the world's (`pages/root.zig`).
fn people(s: *const Save) u32 {
    var n: u32 = 0;
    for (s.agents) |a| {
        if (a.vigor != null and std.mem.indexOfScalar(Tag, a.tags, .Dead) == null) n += 1;
    }
    return n;
}

/// `read` then `summary`; null on any error.
pub fn peek(io: std.Io, dir: std.Io.Dir, sub_path: []const u8, gpa: Allocator, cfg: *const res_mod.Config) ?Summary {
    var loaded = read(io, dir, sub_path, gpa) catch return null;
    defer loaded.deinit();
    return summary(&loaded.save, cfg);
}

/// The slot list, a resource group (`Resources.saves`): what each slot's file holds. The
/// `list_slots` system writes it from the saves folder (`systems/save.zig`); the UI reads it.
pub const SaveSlots = struct {
    /// What each slot's file holds, null for an empty slot.
    slots: [saves.slot_count]?Summary = @splat(null),
    /// Whether the saves folder has been read.
    listed: bool = false,

    /// The filled slot with the latest day, if any.
    pub fn latest(self: *const SaveSlots) ?usize {
        var best: ?usize = null;
        var best_day: u32 = 0;
        for (self.slots, 0..) |slot, i| {
            const s = slot orelse continue;
            if (best == null or s.day > best_day) {
                best = i;
                best_day = s.day;
            }
        }
        return best;
    }
};

// ============================ Tests =====================================================

const testing = std.testing;

test "a file of another version is refused; garbage is a parse error" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "v99.zon", .data = ".{ .version = 99, .anything = .{ .at = \"all\" } }" });
    try testing.expectError(error.UnknownVersion, read(testing.io, tmp.dir, "v99.zon", testing.allocator));
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "junk.zon", .data = "this is not a save" });
    try testing.expectError(error.ParseZon, read(testing.io, tmp.dir, "junk.zon", testing.allocator));
    try testing.expect(peek(testing.io, tmp.dir, "junk.zon", testing.allocator, &.{}) == null);
    try testing.expect(peek(testing.io, tmp.dir, "missing.zon", testing.allocator, &.{}) == null);
}

test "SaveSlots.latest is the filled slot with the latest day" {
    var list = SaveSlots{};
    try testing.expectEqual(@as(?usize, null), list.latest());
    list.slots[2] = .{ .act = 1, .day = 4, .people = 1 };
    try testing.expectEqual(@as(?usize, 2), list.latest());
    list.slots[0] = .{ .act = 2, .day = 9, .people = 3 };
    try testing.expectEqual(@as(?usize, 0), list.latest());
}
