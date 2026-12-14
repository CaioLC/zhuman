//! `roster` — this maps goods, recipes, technologies into game data. All files are on `assets/roster/*.zon`
const std = @import("std");
const dist = @import("./dist.zig");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const engine = @import("ecs");

const Allocator = std.mem.Allocator;
const Entity = engine.Entity;
const World = engine.World(comp, tag);

const Raw = std.zig.Zoir.Node.Index;

const components = @typeInfo(comp).@"struct".decl_names;
const tags = @typeInfo(tag).@"struct".decl_names;

/// How each component and each tag is written in `.attr`: its name in snake case.
const component_attrs = attrNames(components);
const tag_attrs = attrNames(tags);

/// What a definition attaches to the entity that owns it: a value per component it sets
/// (`.food = 0.2`) and a flag per tag (`.consumable = true`).
pub const Attr = blk: {
    const n = components.len + tags.len;
    var names: [n][:0]const u8 = undefined;
    var types: [n]type = undefined;
    var attrs: [n]std.lang.Type.Struct.FieldAttributes = undefined;
    for (components, component_attrs, 0..) |declared, written, i| {
        const absent: ?Value(@field(comp, declared)) = null;
        names[i] = written;
        types[i] = ?Value(@field(comp, declared));
        attrs[i] = .{ .default_value_ptr = &absent };
    }
    for (tag_attrs, components.len..) |written, i| {
        const unset = false;
        names[i] = written;
        types[i] = bool;
        attrs[i] = .{ .default_value_ptr = &unset };
    }
    break :blk @Struct(.auto, null, &names, &types, &attrs);
};

/// What a component is written as: its one field (`.food = 0.2` for `Food{ .v }`), or itself.
fn Value(comptime Component: type) type {
    const info = @typeInfo(Component).@"struct";
    return if (info.field_names.len == 1) info.field_types[0] else Component;
}

fn attrNames(comptime declared: []const [:0]const u8) [declared.len][:0]const u8 {
    @setEvalBranchQuota(100_000);
    var out: [declared.len][:0]const u8 = undefined;
    for (declared, &out) |name, *written| written.* = snake(name);
    return out;
}

/// `FoodQuality` as `food_quality`.
fn snake(comptime name: []const u8) [:0]const u8 {
    var buf: [name.len * 2]u8 = undefined;
    var n: usize = 0;
    for (name, 0..) |c, at| {
        if (std.ascii.isUpper(c) and at > 0) {
            buf[n] = '_';
            n += 1;
        }
        buf[n] = std.ascii.toLower(c);
        n += 1;
    }
    return std.fmt.comptimePrint("{s}", .{buf[0..n]});
}

/// Template for `goods.zon` objects, the goods and the buildings. Every one writes all four,
/// `null` for none.
pub const Good = struct {
    /// Its tag, by name (`FishingRod`, `RootCellar`).
    name: []const u8,
    /// The components and tags to attach on spawn: at least `.good = true`, or on a building
    /// `.building = true`. A building that sets `.generator` runs those recipes.
    attr: Attr,
    /// What holding it does. Nothing reads it (CAT-04).
    effects: ?Raw,
    /// What holding it does, in the player's words.
    copy: ?[]const u8,
};

/// A recipe of `recipes.zon`: what it spends, what gates it and what it yields. One a generator
/// lists is run by it; any other is labor, and the one that yields a building raises it.
pub const Recipe = struct {
    id: []const u8,
    name: []const u8,
    cost: Cost = .{},
    gates: Gates = .{},
    output: Output = .{},
};

/// A tile of the research board, as `technologies.zon` writes it.
pub const Technology = struct {
    id: []const u8,
    name: []const u8,
    /// The board label: a few capitals that fit inside a hex.
    short: []const u8 = "",
    coord: Coord,
    /// The research price.
    cost: Cost = .{},
    initial: TechState = .locked,
    /// What establishing it does, in the player's words.
    effect: []const u8 = "",
    /// What it opens, in the player's words.
    enables: []const u8 = "",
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
    food: ?Draw = null,
    biomass: ?Draw = null,
    fiber: ?Draw = null,
    fuel: ?Draw = null,
    metal: ?Draw = null,
    minerals: ?Draw = null,
    items: []const ItemDraw = &.{},
};

/// An amount of one good, by name.
pub const ItemAmount = struct { name: []const u8, n: f32 };

/// A draw of one good, by name.
pub const ItemDraw = struct { name: []const u8, draw: Draw };

/// One drawn amount: the distribution and its scale. Written `.{ .poisson = 3.0 }`.
pub const Draw = union(enum) {
    fixed: f32,
    normal: f32,
    poisson: f32,
    uniform: f32,
    exponential: f32,

    /// The draw as the distribution the sim samples.
    pub fn asDist(self: Draw) dist.Dist {
        return switch (self) {
            inline else => |scale, kind| .{ .kind = @field(dist.Kind, @tagName(kind)), .s = scale },
        };
    }
};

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

/// Why a file was refused, in words.
pub const Diagnostics = struct {
    buf: [768]u8 = undefined,
    len: usize = 0,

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
    tech: TechDescriptor = &.{},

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

    pub fn load_technologies(self: *Catalog, source: [:0]const u8, diag: ?*Diagnostics) Error!void {
        self.tech = try self.parse(TechDescriptor, source, diag);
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
/// value, a tag per flag, `Good` or `Building` among them. What the spawn itself adds is not
/// added twice, so an `.attr` that names it changes nothing.
fn spawn_roster(w: *World, definition: *const Good, comptime T: type, owner: Entity, amount: f32) Entity {
    @setEvalBranchQuota(10_000);
    const e = w.spawn(.{ T, comp.Owner{ .holder = owner, .amount = amount } });
    inline for (components, component_attrs) |declared, written| {
        const Component = @field(comp, declared);
        if (@field(definition.attr, written)) |value| {
            if (!w.has(e, Component)) w.add(e, lift(Component, value));
        }
    }
    inline for (tags, tag_attrs) |declared, written| {
        const Tag = @field(tag, declared);
        if (@field(definition.attr, written) and !w.has(e, Tag)) w.add(e, Tag{});
    }
    return e;
}

/// The component a written value stands for (`Value`).
fn lift(comptime Component: type, value: Value(Component)) Component {
    const info = @typeInfo(Component).@"struct";
    if (info.field_names.len == 1) {
        var component: Component = undefined;
        @field(component, info.field_names[0]) = value;
        return component;
    } else {
        return value;
    }
}

// ============================ Tests =====================================================

const testing = std.testing;

/// The catalog over the shipped files.
fn shipped() !Catalog {
    var cat = Catalog.init(testing.allocator);
    errdefer cat.deinit();
    var d = Diagnostics{};
    errdefer std.debug.print("{s}\n", .{d.message()});
    try cat.load_goods(@embedFile("goods.zon"), &d);
    try cat.load_recipes(@embedFile("recipes.zon"), &d);
    try cat.load_technologies(@embedFile("technologies.zon"), &d);
    try cat.check(&d);
    return cat;
}

test "the shipped files load, and a definition is found by its tag or its id" {
    var cat = try shipped();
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
    try testing.expectEqual(dist.Kind.poisson, find_recipe(&cat, "go_fish").?.output.items[0].draw.asDist().kind);
    try testing.expectEqual(TechState.available, find_technology(&cat, "spring_well").?.initial);
    try testing.expect(find_recipe(&cat, "no_such_recipe") == null);
}

test "an owned good is its tag, Good, its Owner and what its attr sets: a component per value, a tag per flag" {
    var cat = try shipped();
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
    try testing.expectEqual(@as(f32, 0.1), w.get(berries, comp.Decay).?.rate);
    try testing.expect(w.has(berries, tag.Consumable));
    try testing.expect(!w.has(berries, comp.Wear)); // a value it does not set
    try testing.expect(!w.has(berries, comp.Biomass));
    const rod = spawn_good(&w, &cat, tag.FishingRod, holder, 1).?;
    try testing.expectEqual(@as(f32, 0.02), w.get(rod, comp.Wear).?.per_use);
    try testing.expect(!w.has(rod, comp.Food));
    try testing.expect(!w.has(rod, tag.Consumable));
}

test "an owned building is its tag, Building and its Owner, with its milestone and the recipes it runs" {
    var cat = try shipped();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const holder = w.spawn(.{});
    const shelter = spawn_good(&w, &cat, tag.Shelter, holder, 1).?;
    try testing.expect(w.has(shelter, tag.Shelter));
    try testing.expect(w.has(shelter, tag.Building));
    try testing.expect(!w.has(shelter, tag.Good));
    try testing.expectEqual(@as(f32, 1), w.get(shelter, comp.Owner).?.amount);
    try testing.expectEqual(Milestone.act_one, w.get(shelter, comp.Milestone).?.ends);
    const cellar = spawn_good(&w, &cat, tag.RootCellar, holder, 1).?;
    try testing.expect(!w.has(cellar, comp.Milestone));
    try testing.expect(!w.has(cellar, comp.Generator));
    const shack = spawn_good(&w, &cat, tag.Shack, holder, 1).?;
    try testing.expectEqualStrings("make_sandals", w.get(shack, comp.Generator).?.recipes[0]);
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

test "attr has a value per component and a flag per tag, each written in snake case" {
    try testing.expectEqualStrings("food", comptime snake("Food"));
    try testing.expectEqualStrings("food_quality", comptime snake("FoodQuality"));
    const none = Attr{};
    try testing.expectEqual(@as(?f32, null), none.food); // a one-field component is its field
    try testing.expectEqual(@as(?comp.Vigor, null), none.vigor); // any other is itself
    try testing.expect(!none.consumable and !none.fishing_rod);
    // What the spawn itself adds is not added twice.
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const holder = w.spawn(.{});
    const good = Good{ .name = "Berries", .attr = .{ .berries = true, .good = true, .owner = .{ .holder = 9, .amount = 9 } }, .effects = null, .copy = null };
    const e = spawn_roster(&w, &good, tag.Berries, holder, 2);
    try testing.expectEqual(comp.Owner{ .holder = holder, .amount = 2 }, w.get(e, comp.Owner).?.*);
    try testing.expectEqual(@as(u32, 1), w.storageOf(tag.Berries).len);
    try testing.expectEqual(@as(u32, 1), w.storageOf(tag.Good).len);
}
