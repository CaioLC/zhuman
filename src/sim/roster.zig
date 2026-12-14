//! `roster` — this maps goods and recipes into game data. All files are on `assets/roster/*.zon`,
//! and this is where they are found, read and loaded.
const std = @import("std");
const dist = @import("./kernel/dist.zig");
const text = @import("./kernel/text.zig");
const comp = @import("./components.zig");
const tag = @import("./tags.zig");
const engine = @import("ecs");

const Allocator = std.mem.Allocator;
const Entity = engine.Entity;
const World = engine.World(comp, tag);

/// Template for `goods.zon` objects, the goods and the buildings.
pub const Good = struct {
    /// Its tag, by name (`FishingRod`, `RootCellar`).
    name: []const u8,
    /// The components and tags to attach on spawn
    attr: []const []const u8,
    /// What holding it does. Nothing reads it (CAT-04).
    effects: ?Effects,
    /// What holding it does, in the player's words.
    copy: ?[]const u8,
};

// TODO: Every field of `Attr` maps onto a component or a tag: a value is a component, a flag a tag.
comptime {
    // load goods.zon, make a list of .attr
    // for attr in []attr, find a matching component or tag
}

/// Template for the Effect messaging interface
pub const Effects = struct {
    on_first: ?[]const u8,
    on_new: ?[]const u8,
    on_destroy: ?[]const u8,
    on_last: ?[]const u8,
};

// TODO: Every Effect name is implemented as an Event
comptime {}

/// Template for `recipes.zon`.
pub const Recipe = struct {
    id: []const u8,
    name: []const u8,
    cost: Cost,
    gates: Gates,
    output: Output,
};

/// What a record spends: the body's energy, the hours, an amount of each resource and an amount
/// of named goods.
pub const Cost = struct {
    energy: f32 = 0,
    hours: f32 = 0,
    food: f32 = 0,
    biomass: f32 = 0,
    fiber: f32 = 0,
    fuel: f32 = 0,
    metal: f32 = 0,
    minerals: f32 = 0,
    items: []const ItemAmount = &.{},
};

/// What a record needs and keeps. An entry is a good's or a building's name, or a recipe's or a
/// technology's id.
pub const Gates = struct {
    /// At least one of these is satisfied.
    any: []const []const u8 = &.{},
    /// Every one of these is satisfied.
    all: []const []const u8 = &.{},
};

/// What a recipe yields: a draw per resource and a draw of named goods.
pub const Output = struct {
    items: []const ItemDraw = &.{},
};

/// An amount of one good, by name.
pub const ItemAmount = struct { name: []const u8, n: f32 };

/// A draw of one good, by name: the distribution and its scale, written `.{ .poisson = 3.0 }`.
pub const ItemDraw = struct { name: []const u8, draw: dist.Dist };

/// The act a building's completion ends.
pub const Milestone = enum { act_one };

/// An axial position on the research board.
pub const Coord = struct { q: i32, r: i32 };

/// Where a technology stands on the board.
pub const TechState = enum { locked, available, researched };

// ============================ The catalog ===============================================

/// Each file as parsed.
pub const GoodsDescriptor = []const Good;
pub const RecipeDescriptor = []const Recipe;
pub const TechDescriptor = []const Technology;

pub const Error = error{ OutOfMemory, Invalid };

/// Which file a load failed on, and why, in words.
pub const Diagnostics = struct {
    file: File = .goods,
    buf: [768]u8 = undefined,
    len: usize = 0,

    /// Why, without the file's path.
    pub fn message(self: *const Diagnostics) []const u8 {
        return self.buf[0..self.len];
    }

    fn print(self: *Diagnostics, comptime fmt: []const u8, args: anytype) void {
        var w = std.Io.Writer.fixed(&self.buf);
        w.print(fmt, args) catch {};
        self.len = w.buffered().len;
    }

    /// The parser's errors as `line:col: error: msg` lines.
    fn parser(self: *Diagnostics, errors: []const std.zon.parse.Diagnostics.Error) void {
        var w = std.Io.Writer.fixed(&self.buf);
        for (errors) |e| {
            w.print("{d}:{d}: error: {s}\n", .{ e.loc.line + 1, e.loc.column + 1, e.msg }) catch break;
            for (e.notes) |n| w.print("{d}:{d}: note: {s}\n", .{ n.loc.line + 1, n.loc.column + 1, n.msg }) catch break;
        }
        self.len = w.buffered().len;
    }
};

/// The definitions of the three files. Owns their memory.
pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    goods: GoodsDescriptor = &.{},
    recipes: RecipeDescriptor = &.{},

    /// No definitions, over an arena that owns nothing: what a `Resources` holds before a load.
    pub const empty: Catalog = .{ .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator) };

    pub fn init(gpa: Allocator) Catalog {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
        self.* = undefined;
    }

    // Load the roster files as game resources: each takes its file's bytes. A file that does
    // not parse, or one that sets an attribute its definition lacks, is refused whole
    // (`error.Invalid`, with `diag` saying why) and the catalog keeps what it had.

    /// Every record is named for a tag and carries `Good` or `Building`, never both.
    pub fn load_goods(self: *Catalog, source: [:0]const u8, diag: ?*Diagnostics) Error!void {
        const goods = try self.parse(GoodsDescriptor, source, diag);
        for (goods) |good| {
            try named(good.name, diag);
            if (good.attr.good != good.attr.building) continue;
            if (diag) |d| d.print("'{s}' sets {s} of .attr.good and .attr.building: it sets one", .{ good.name, if (good.attr.good) "both" else "neither" });
            return error.Invalid;
        }
        self.goods = goods;
    }

    pub fn load_recipes(self: *Catalog, source: [:0]const u8, diag: ?*Diagnostics) Error!void {
        self.recipes = try self.parse(RecipeDescriptor, source, diag);
    }

    /// What one file says of another, read once every file is loaded: a generator lists
    /// recipes of `recipes.zon`. `diag` says which good and which id.
    pub fn check(self: *const Catalog, diag: ?*Diagnostics) Error!void {
        for (self.goods) |good| {
            const listed = good.attr.generator orelse continue;
            for (listed) |id| {
                if (find(Recipe, self.recipes, "id", id) != null) continue;
                if (diag) |d| d.print("'{s}' lists '{s}' in .attr.generator, which is no recipe", .{ good.name, id });
                return error.Invalid;
            }
        }
    }

    fn parse(self: *Catalog, comptime Descriptor: type, source: [:0]const u8, diag: ?*Diagnostics) Error!Descriptor {
        const a = self.arena.allocator();
        var zd: std.zon.parse.Diagnostics = undefined;
        return std.zon.parse.fromSlice(Descriptor, .{ .gpa = a, .arena = a, .source = source, .diagnostics = &zd }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => {
                if (diag) |d| d.parser(zd.errors);
                return error.Invalid;
            },
        };
    }
};

/// A good is named for a tag; a name no tag carries refuses its file.
fn named(name: []const u8, diag: ?*Diagnostics) Error!void {
    if (isTag(name)) return;
    if (diag) |d| d.print("'{s}' is no tag of src/sim/tags.zig", .{name});
    return error.Invalid;
}

fn isTag(name: []const u8) bool {
    for (@typeInfo(tag).@"struct".decl_names) |declared| {
        if (std.mem.eql(u8, declared, name)) return true;
    }
    return false;
}

// ============================ The files =================================================

pub const File = enum {
    goods,
    recipes,
    technologies,

    pub fn path(self: File) []const u8 {
        return switch (self) {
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

/// The files' bytes. `technologies` defaults to no records.
pub const Sources = struct {
    goods: [:0]const u8,
    recipes: [:0]const u8,
};

/// The copy compiled into the binary.
pub const shipped = Sources{
    .goods = @embedFile("goods.zon"),
    .recipes = @embedFile("recipes.zon"),
};

// The shipped files, checked against their templates when this compiles: a key no template has,
// or a value of the wrong kind, is a compile error at its line in the file.
comptime {
    const goods: GoodsDescriptor = @import("goods.zon");
    const recipes: RecipeDescriptor = @import("recipes.zon");
    _ = .{ goods, recipes };
}

/// The directory, relative to the working directory, whose files override the shipped ones.
pub const roster_dir = "assets/roster";

/// The most bytes one file may hold.
const max_file_bytes = 4 << 20;

/// The catalog of `src`, checked across its files (`Catalog.check`). On an error nothing is
/// kept, and `diag`, if given, names the file and says why.
pub fn load(gpa: Allocator, src: Sources, diag: ?*Diagnostics) Error!Catalog {
    var scratch = Diagnostics{};
    const d = diag orelse &scratch;
    d.len = 0;
    var cat = Catalog.init(gpa);
    errdefer cat.deinit();
    d.file = .goods;
    try cat.load_goods(src.goods, d);
    d.file = .recipes;
    try cat.load_recipes(src.recipes, d);
    d.file = .technologies;
    try cat.load_technologies(src.technologies, d);
    d.file = .goods;
    try cat.check(d);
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
                    d.print("cannot read: {s}", .{@errorName(err)});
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

// ============================ Finding ===================================================

/// The definition `GoodTag` names, a good's or a building's, or null when `goods.zon` has none.
pub fn find_good(cat: *const Catalog, comptime GoodTag: type) ?*const Good {
    return find(Good, cat.goods, "name", comptime nameOf(GoodTag));
}

/// The recipe with this id. It has no tag.
pub fn find_recipe(cat: *const Catalog, id: []const u8) ?*const Recipe {
    return find(Recipe, cat.recipes, "id", id);
}

/// The technology with this id. It has no tag.
pub fn find_technology(cat: *const Catalog, id: []const u8) ?*const Technology {
    return find(Technology, cat.tech, "id", id);
}

/// The definition of `list` whose `key` attribute reads `value`.
fn find(comptime Definition: type, list: []const Definition, comptime key: []const u8, value: []const u8) ?*const Definition {
    for (list) |*definition| {
        if (std.mem.eql(u8, @field(definition, key), value)) return definition;
    }
    return null;
}

/// The name a tag goes by in the files: `tag.FishingRod` is "FishingRod".
fn nameOf(comptime Tag: type) []const u8 {
    const full = @typeName(Tag);
    const dot = std.mem.lastIndexOfScalar(u8, full, '.') orelse return full;
    return full[dot + 1 ..];
}

// ============================ Spawning ==================================================

/// Spawn `amount` of the good or the building `GoodTag` names, owned by `owner`. Null when
/// `goods.zon` has no definition for it, and nothing is spawned.
pub fn spawn_good(w: *World, cat: *const Catalog, comptime GoodTag: type, owner: Entity, amount: f32) ?Entity {
    const good = find_good(cat, GoodTag) orelse return null;
    return spawn_roster(w, good, GoodTag, owner, amount);
}

/// An owned entity: the tag `T`, the `Owner`, and what `definition.attr` sets: a component per
/// value, a tag per flag, `Good` or `Building` among them. `Attr` names neither `T` nor `Owner`,
/// so nothing is added twice.
fn spawn_roster(w: *World, comptime T: type, owner: Entity, amount: f32) Entity {
    const e = w.spawn(.{ T, comp.Owner{ .holder = owner, .amount = amount } });
    inline for (@typeInfo(Attr).@"struct".field_names) |written| {
        const Target = Attached(written);
        const value = @field(definition.attr, written);
        if (@TypeOf(value) == bool) {
            if (value) w.add(e, Target{});
        } else if (value) |set| {
            w.add(e, lift(Target, set));
        }
    }
    return e;
}

/// The component a written value stands for: its `v`, or the component itself.
fn lift(comptime Component: type, value: anytype) Component {
    return if (@TypeOf(value) == Component) value else .{ .v = value };
}

// ============================ Tests =====================================================

const testing = std.testing;

/// The catalog over the shipped files.
fn loaded() !Catalog {
    var d = Diagnostics{};
    return load(testing.allocator, shipped, &d) catch |err| {
        std.debug.print("{s}: {s}\n", .{ d.file.path(), d.message() });
        return err;
    };
}

test "the shipped files load, and a definition is found by its tag or its id" {
    var cat = try loaded();
    defer cat.deinit();
    const rod = find_good(&cat, tag.FishingRod).?;
    try testing.expectEqual(@as(?f32, 0.02), rod.attr.wear);
    try testing.expect(!rod.attr.consumable);
    const berries = find_good(&cat, tag.Berries).?;
    try testing.expectEqual(@as(?f32, 0.2), berries.attr.food);
    try testing.expect(berries.attr.consumable);
    try testing.expect(berries.copy == null and berries.effects == null);
    try testing.expectEqualStrings("Cooked food feeds you further.", find_good(&cat, tag.Cookpot).?.copy.?);
    try testing.expect(find_good(&cat, tag.Cookpot).?.effects != null);
    for (cat.goods) |good| try testing.expect(good.attr.good != good.attr.building);
    try testing.expect(berries.attr.good);
    // A building sets `building` where a good sets `good`.
    const shelter = find_good(&cat, tag.Shelter).?;
    try testing.expect(shelter.attr.building);
    try testing.expectEqual(@as(?Milestone, .act_one), shelter.attr.milestone);
    try testing.expect(shelter.attr.generator == null);
    // The recipe that yields a building raises it, and holds its cost and its gates.
    const raise = find_recipe(&cat, "make_shelter").?;
    try testing.expectEqual(@as(f32, 120.0), raise.cost.biomass);
    try testing.expectEqualStrings("Firepit", raise.gates.all[0]);
    try testing.expectEqualStrings("Shelter", raise.output.items[0].name);
    try testing.expect(find_recipe(&cat, "make_shack") == null); // no recipe yields the Shack
    // A generator lists the recipes it runs.
    try testing.expectEqual(@as(usize, 5), find_good(&cat, tag.Shack).?.attr.generator.?.len);
    try testing.expectEqualStrings("Berries", find_recipe(&cat, "forage").?.output.items[0].name); // by hand
    try testing.expectEqualStrings("Corn", find_recipe(&cat, "make_flour").?.cost.items[0].name); // a generator's
    try testing.expectEqual(dist.Dist{ .poisson = 4.5 }, find_recipe(&cat, "go_fish").?.output.items[0].draw);
    try testing.expectEqual(TechState.available, find_technology(&cat, "spring_well").?.initial);
    try testing.expect(find_recipe(&cat, "no_such_recipe") == null);
}

test "an owned good is its tag, Good, its Owner and what its attr sets: a component per value, a tag per flag" {
    var cat = try loaded();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const holder = w.spawn(.{});
    const berries = spawn_good(&w, &cat, tag.Berries, holder, 3).?;
    try testing.expect(w.has(berries, tag.Berries));
    try testing.expect(w.has(berries, tag.Good));
    try testing.expect(!w.has(berries, tag.Building));
    try testing.expectEqual(comp.Owner{ .holder = holder, .amount = 3 }, w.get(berries, comp.Owner).?.*);
    try testing.expectEqual(@as(f32, 0.2), w.get(berries, comp.Food).?.v);
    try testing.expectEqual(@as(f32, 0.1), w.get(berries, comp.Decay).?.v);
    try testing.expect(w.has(berries, tag.Consumable));
    try testing.expect(!w.has(berries, comp.Wear)); // a value it does not set
    try testing.expect(!w.has(berries, comp.Biomass));
    const rod = spawn_good(&w, &cat, tag.FishingRod, holder, 1).?;
    try testing.expectEqual(@as(f32, 0.02), w.get(rod, comp.Wear).?.v);
    try testing.expect(!w.has(rod, comp.Food));
    try testing.expect(!w.has(rod, tag.Consumable));
}

test "an owned building is its tag, Building and its Owner, with its milestone and the recipes it runs" {
    var cat = try loaded();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const holder = w.spawn(.{});
    const shelter = spawn_good(&w, &cat, tag.Shelter, holder, 1).?;
    try testing.expect(w.has(shelter, tag.Shelter));
    try testing.expect(w.has(shelter, tag.Building));
    try testing.expect(!w.has(shelter, tag.Good));
    try testing.expectEqual(@as(f32, 1), w.get(shelter, comp.Owner).?.amount);
    try testing.expectEqual(Milestone.act_one, w.get(shelter, comp.Milestone).?.v);
    const cellar = spawn_good(&w, &cat, tag.RootCellar, holder, 1).?;
    try testing.expect(!w.has(cellar, comp.Milestone));
    try testing.expect(!w.has(cellar, comp.Generator));
    const shack = spawn_good(&w, &cat, tag.Shack, holder, 1).?;
    try testing.expectEqualStrings("make_sandals", w.get(shack, comp.Generator).?.v[0]);
    // A tag no file defines spawns nothing.
    var none = Catalog.init(testing.allocator);
    defer none.deinit();
    try testing.expect(spawn_good(&w, &none, tag.Shelter, holder, 1) == null);
}

test "a file is refused whole: a parse error, an attribute nothing is named for, a key left out, a name no tag carries, a generator's id that is no recipe" {
    var cat = Catalog.init(testing.allocator);
    defer cat.deinit();
    var d = Diagnostics{};
    try cat.load_goods(
        \\.{ .{ .name = "Berries", .attr = .{ .food = 0.2, .good = true }, .effects = null, .copy = null } }
    , &d);
    // No component and no tag is named for it, in `.attr` or beside it.
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{ .{ .name = "Berries", .attr = .{ .flavour = 3, .good = true }, .effects = null, .copy = null } }
    , &d));
    try testing.expect(std.mem.startsWith(u8, d.message(), "1:"));
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{ .{ .name = "Berries", .food = 0.2, .attr = .{ .good = true }, .effects = null, .copy = null } }
    , &d));
    // Every good writes the same four: one left out is a parse error.
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{ .{ .name = "Berries", .attr = .{ .good = true }, .effects = null } }
    , &d));
    try testing.expect(std.mem.startsWith(u8, d.message(), "1:"));
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{ .{ .name = "Berries", .effects = null, .copy = null } }
    , &d));
    // And carries `Good` or `Building`, never both.
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{ .{ .name = "Berries", .attr = .{ .food = 0.2 }, .effects = null, .copy = null } }
    , &d));
    try testing.expect(std.mem.indexOf(u8, d.message(), "neither") != null);
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{ .{ .name = "Shack", .attr = .{ .good = true, .building = true }, .effects = null, .copy = null } }
    , &d));
    try testing.expect(std.mem.indexOf(u8, d.message(), "both") != null);
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{ .{ .name = "Blueberries", .attr = .{ .good = true }, .effects = null, .copy = null } }
    , &d));
    try testing.expect(std.mem.indexOf(u8, d.message(), "Blueberries") != null);
    try testing.expectError(error.Invalid, cat.load_goods(".{ .{ .name = ", &d));
    // The catalog keeps the goods it had.
    try testing.expectEqual(@as(usize, 1), cat.goods.len);
    try testing.expectEqual(@as(?f32, 0.2), find_good(&cat, tag.Berries).?.attr.food);
    // A building writes the same four: its cost is its recipe's.
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{ .{ .name = "Shack", .attr = .{ .building = true }, .cost = .{ .energy = 1 }, .effects = null, .copy = null } }
    , &d));
    // A generator lists recipes: `check` reads the two files together.
    try cat.load_goods(
        \\.{ .{ .name = "Shack", .attr = .{ .building = true, .generator = .{"make_nothing"} }, .effects = null, .copy = null } }
    , &d);
    try testing.expectError(error.Invalid, cat.check(&d));
    try testing.expect(std.mem.indexOf(u8, d.message(), "make_nothing") != null);
    try cat.load_recipes(
        \\.{ .{ .id = "make_nothing", .name = "Make nothing" } }
    , &d);
    try cat.check(&d);
}

test "attr: a field is a component or a tag by its name" {
    try testing.expect(Attached("water_c") == comp.WaterC);
    try testing.expect(Attached("consumable") == tag.Consumable);
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const holder = w.spawn(.{});
    const good = Good{ .name = "Berries", .attr = .{ .food = 0.2, .good = true }, .effects = null, .copy = null };
    const e = spawn_roster(&w, &good, tag.Berries, holder, 2);
    try testing.expectEqual(comp.Owner{ .holder = holder, .amount = 2 }, w.get(e, comp.Owner).?.*);
    try testing.expectEqual(@as(f32, 0.2), w.get(e, comp.Food).?.v);
    try testing.expect(w.has(e, tag.Berries) and w.has(e, tag.Good) and !w.has(e, tag.Consumable));
}

test "the files' paths follow `File`, and every shipped file holds records" {
    var cat = try loaded();
    defer cat.deinit();
    try testing.expect(cat.goods.len > 0 and cat.recipes.len > 0 and cat.tech.len > 0);
    try testing.expectEqualStrings("assets/roster/recipes.zon", file_paths[1]);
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
        try testing.expect(find_recipe(&cat, "forage") != null); // the shipped recipes
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "recipes.zon", .data = ".{ .{ .di = \"make_spear\" } }" });
    var d = Diagnostics{};
    try testing.expectError(error.Invalid, loadDir(testing.allocator, testing.io, tmp.dir, &d));
    try testing.expectEqual(File.recipes, d.file);
    try testing.expect(std.mem.startsWith(u8, d.message(), "1:"));
}
