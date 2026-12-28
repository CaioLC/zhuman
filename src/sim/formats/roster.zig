//! `roster` — this maps goods and recipes into game data. All files are on `assets/roster/*.zon`,
//! and this is where they are found, read and loaded.
const std = @import("std");
const dist = @import("../kernel/dist.zig");
const text = @import("../kernel/text.zig");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const ecs = @import("../ecs.zig");

const Allocator = std.mem.Allocator;
const Act = comp.Milestone.Act;
const Entity = ecs.Entity;
const World = ecs.World;

/// Template for `goods.zon` objects, the goods and the buildings. The file writes `.attr` as
/// `.{ .key = value, ... }`, and a load reads it into `attr` (`Attribute`).
pub const GoodDef = struct {
    /// Its tag, by name (`FishingRod`, `RootCellar`).
    name: []const u8,
    /// What an owned unit carries, attached on spawn: a component per value, a tag per flag.
    attr: []const Attribute,
    /// What holding it does. Nothing reads it (CAT-04).
    effects: ?Effects,
    /// What holding it does, in the player's words.
    copy: ?[]const u8,

    /// The component `C` its `attr` sets, or null.
    pub fn component(self: *const GoodDef, comptime C: type) ?C {
        const key = comptime keyOf(C);
        for (self.attr) |a| if (a == key) return @field(a, @tagName(key));
        return null;
    }

    /// Whether its `attr` sets the tag `T`.
    pub fn tag(self: *const GoodDef, comptime T: type) bool {
        const key = comptime keyOf(T);
        for (self.attr) |a| if (a == key) return true;
        return false;
    }
};

// ============================ The attributes ============================================

/// What `.attr` can name: every component and every tag, under its snake-case name (`Food` is
/// `food`, `WaterC` is `water_c`). `Owner` is the spawn's, and no file sets it.
const writable = blk: {
    @setEvalBranchQuota(100_000);
    const comps = @typeInfo(comp).@"struct".decl_names;
    const tags = @typeInfo(tag).@"struct".decl_names;
    var names: [comps.len + tags.len][]const u8 = undefined;
    var types: [comps.len + tags.len]type = undefined;
    var payloads: [comps.len + tags.len]type = undefined;
    var n: usize = 0;
    for (comps) |name| {
        const T = @field(comp, name);
        if (T == comp.Owner) continue;
        names[n] = text.snake(name);
        types[n] = T;
        payloads[n] = T;
        n += 1;
    }
    for (tags) |name| {
        names[n] = text.snake(name);
        types[n] = @field(tag, name);
        payloads[n] = void;
        n += 1;
    }
    for (names[0..n], 0..) |a, i| for (names[i + 1 .. n]) |b| {
        if (std.mem.eql(u8, a, b)) @compileError("a component and a tag share the name `" ++ a ++ "` in .attr: rename one");
    };
    const out_names = names[0..n].*;
    const out_types = types[0..n].*;
    const out_payloads = payloads[0..n].*;
    break :blk .{ .names = out_names, .types = out_types, .payloads = out_payloads };
};

/// A key `.attr` may write.
pub const Key = @Enum(std.math.IntFittingRange(0, writable.names.len - 1), .exhaustive, &writable.names, &std.simd.iota(std.math.IntFittingRange(0, writable.names.len - 1), writable.names.len));

/// One attribute a definition sets: a component with its value, or a tag (`void`).
pub const Attribute = @Union(.auto, Key, &writable.names, &writable.payloads, &@splat(.{}));

/// The component or the tag `key` names.
fn Target(comptime key: Key) type {
    return writable.types[@backingInt(key)];
}

/// The key that names the component or the tag `T`.
fn keyOf(comptime T: type) Key {
    return @field(Key, text.snake(nameOf(T)));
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
    gates: ?Gates,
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

/// What a record needs and keeps. An entry is a good's or a building's name, or a recipe's id.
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

// ============================ The catalog ===============================================

/// The most goods the files can define: each is named for a tag of its own, so a good's index in
/// the catalog's goods is below this.
pub const max_goods = @typeInfo(tag).@"struct".decl_names.len;

/// Each file as parsed.
pub const GoodsDescriptor = []const GoodDef;
pub const RecipeDescriptor = []const Recipe;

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

/// Refuse the catalog: `diag`, if given, names `file` and says why.
fn refuse(diag: ?*Diagnostics, file: File, comptime fmt: []const u8, args: anytype) Error {
    if (diag) |d| {
        d.file = file;
        d.print(fmt, args);
    }
    return error.Invalid;
}

/// The definitions of the files, and what is worked out from them once they load. Owns their
/// memory.
pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    goods: GoodsDescriptor = &.{},
    recipes: RecipeDescriptor = &.{},
    /// The act each good and each recipe opens in, by its place in `goods` and `recipes`, worked
    /// out from the gates once every file is loaded (`derive`); empty until then.
    good_acts: []const Act = &.{},
    recipe_acts: []const Act = &.{},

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

    /// Every record writes `.name`, `.attr`, `.effects` and `.copy`, is named for a tag no other
    /// record is, and carries `Good` or `Building`, never both. Each key of its `.attr` names a component or a
    /// tag (`Key`), matched when the file loads: a component's value is parsed as the component,
    /// or as its `v` when that is its one field, and a tag is set with `true`.
    pub fn load_goods(self: *Catalog, source: [:0]const u8, diag: ?*Diagnostics) Error!void {
        const gpa = self.arena.child_allocator;
        var r = Reader{
            .tree = try std.zig.Ast.parse(gpa, source, .{ .mode = .zon }),
            .gpa = gpa,
            .arena = self.arena.allocator(),
            .diag = diag,
        };
        defer r.tree.deinit(gpa);
        if (r.tree.errors.len > 0) return r.syntaxError();
        var buf: [2]Reader.Node = undefined;
        const records = try r.list(r.tree.rootDecls()[0], &buf);
        const goods = try r.arena.alloc(GoodDef, records.len);
        for (records, goods, 0..) |node, *good, i| {
            good.* = try r.good(node);
            for (goods[0..i]) |earlier| if (std.mem.eql(u8, earlier.name, good.name))
                return r.fail(r.tree.firstToken(node), "'{s}' is defined twice", .{good.name});
        }
        self.goods = goods;
        self.good_acts = &.{};
        self.recipe_acts = &.{};
    }

    /// Every recipe's id fits `text.Id`, so an event or a component can carry it, and no other
    /// recipe has it, since `find_recipe` finds only the first.
    pub fn load_recipes(self: *Catalog, source: [:0]const u8, diag: ?*Diagnostics) Error!void {
        const recipes = try self.parse(RecipeDescriptor, source, diag);
        for (recipes, 0..) |r, i| {
            if (r.id.len > text.Id.capacity) {
                if (diag) |d| d.print("'{s}' is longer than an id may be: {d} characters", .{ r.id, text.Id.capacity });
                return error.Invalid;
            }
            for (recipes[0..i]) |earlier| if (std.mem.eql(u8, earlier.id, r.id)) {
                if (diag) |d| d.print("'{s}' is defined twice", .{r.id});
                return error.Invalid;
            };
        }
        self.recipes = recipes;
        self.good_acts = &.{};
        self.recipe_acts = &.{};
    }

    /// What one file says of another, read once every file is loaded: a generator lists recipes
    /// of `recipes.zon`; a recipe's cost and output name goods or buildings of `goods.zon`, and
    /// each of its gate entries one of those or a recipe; and no recipe's gates lead back to it,
    /// since `effects.held` follows an entry that names a recipe into that recipe's gates. `diag`
    /// names the file of the record that names it, the record and the name.
    pub fn check(self: *const Catalog, diag: ?*Diagnostics) Error!void {
        for (self.goods) |good| {
            const listed = good.component(comp.Generator) orelse continue;
            for (listed.v) |id| {
                if (find(Recipe, self.recipes, "id", id) != null) continue;
                return refuse(diag, .goods, "'{s}' lists '{s}' in .attr.generator, which is no recipe", .{ good.name, id });
            }
        }
        for (self.recipes) |r| {
            for (r.cost.items) |it| if (find_good_named(self, it.name) == null)
                return refuse(diag, .recipes, "'{s}' costs '{s}', which is no good or building of goods.zon", .{ r.id, it.name });
            for (r.output.items) |it| if (find_good_named(self, it.name) == null)
                return refuse(diag, .recipes, "'{s}' yields '{s}', which is no good or building of goods.zon", .{ r.id, it.name });
            const gates = r.gates orelse continue;
            for ([_][]const []const u8{ gates.any, gates.all }) |entries| for (entries) |id| {
                if (find_good_named(self, id) == null and find_recipe(self, id) == null)
                    return refuse(diag, .recipes, "'{s}' is gated on '{s}', which is no good or building of goods.zon and no recipe", .{ r.id, id });
            };
        }
        const marks = try self.arena.child_allocator.alloc(Mark, self.recipes.len);
        defer self.arena.child_allocator.free(marks);
        @memset(marks, .unvisited);
        for (0..self.recipes.len) |i| if (self.gateLoop(marks, i)) |at|
            return refuse(diag, .recipes, "'{s}' is gated on itself, through the recipes its gates name", .{self.recipes[at].id});
    }

    /// Where a walk through the recipes the gates name stands: not reached, on the path being
    /// walked, or walked to its end.
    const Mark = enum { unvisited, open, done };

    /// The recipe at which a walk from the recipe at `i`, through the recipes its gates name and
    /// theirs, comes back to one on its own path, or null when every such walk ends.
    fn gateLoop(self: *const Catalog, marks: []Mark, i: usize) ?usize {
        switch (marks[i]) {
            .done => return null,
            .open => return i,
            .unvisited => {},
        }
        marks[i] = .open;
        if (self.recipes[i].gates) |gates| for ([_][]const []const u8{ gates.any, gates.all }) |entries| for (entries) |id| {
            const next = find_recipe(self, id) orelse continue;
            if (self.gateLoop(marks, indexIn(Recipe, self.recipes, next).?)) |at| return at;
        };
        marks[i] = .done;
        return null;
    }

    /// Work out the act each good and each recipe opens in, once every file is loaded
    /// (`good_acts`, `recipe_acts`). A recipe opens where its gates do: `all` asks every entry, so
    /// the latest of theirs, and `any` asks one, so the earliest; a recipe a generator runs opens
    /// no earlier than its generator. A gate entry opens in its good's or its recipe's act, but a
    /// building that ends an act (`Milestone`) opens the act after it. A good, a building among
    /// them, opens with the earliest recipe that yields it, or in Act I when none does. A recipe
    /// with no gate is Act I's. Acts only rise, within a bounded set, so the passes settle.
    pub fn derive(self: *Catalog) Error!void {
        const a = self.arena.allocator();
        const good_acts = try a.alloc(Act, self.goods.len);
        const recipe_acts = try a.alloc(Act, self.recipes.len);
        @memset(good_acts, .act_one);
        @memset(recipe_acts, .act_one);
        self.good_acts = good_acts;
        self.recipe_acts = recipe_acts;
        var changed = true;
        while (changed) {
            changed = false;
            for (self.recipes, recipe_acts) |*r, *act| {
                var n: Act = if (r.gates) |g| self.gatesAct(g) else .act_one;
                if (generator_of(self, r.id)) |gen| n = laterAct(n, act_of_good(self, gen));
                if (n != act.*) {
                    act.* = n;
                    changed = true;
                }
            }
            for (self.goods, good_acts) |g, *act| {
                const n = self.madeAct(g.name);
                if (n != act.*) {
                    act.* = n;
                    changed = true;
                }
            }
        }
    }

    fn gatesAct(self: *const Catalog, g: Gates) Act {
        var act: Act = .act_one;
        for (g.all) |id| act = laterAct(act, self.entryAct(id));
        var earliest: ?Act = null;
        for (g.any) |id| {
            const at = self.entryAct(id);
            earliest = if (earliest) |e| earlierAct(e, at) else at;
        }
        if (earliest) |e| act = laterAct(act, e);
        return act;
    }

    fn entryAct(self: *const Catalog, id: []const u8) Act {
        if (find_good_named(self, id)) |g| {
            if (g.component(comp.Milestone)) |m| return actAfter(m.v);
            return act_of_good(self, g);
        }
        if (find_recipe(self, id)) |r| return act_of_recipe(self, r);
        return .act_one;
    }

    /// The earliest act among the recipes that yield the good named `name`; Act I when none does.
    fn madeAct(self: *const Catalog, name: []const u8) Act {
        var act: ?Act = null;
        for (self.recipes, self.recipe_acts) |r, at| for (r.output.items) |it| {
            if (std.mem.eql(u8, it.name, name)) act = if (act) |a| earlierAct(a, at) else at;
        };
        return act orelse .act_one;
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

/// Reads `goods.zon` from its syntax tree, so the keys of `.attr` are matched at run time. Each
/// value is parsed from its own text into the type its key names, and an error names the line
/// and column in the file.
const Reader = struct {
    tree: std.zig.Ast,
    gpa: Allocator,
    arena: Allocator,
    diag: ?*Diagnostics,

    const Node = std.zig.Ast.Node.Index;
    const Token = std.zig.Ast.TokenIndex;

    /// The keys a good writes, every one of them.
    const keys = [_][]const u8{ "name", "attr", "effects", "copy" };

    /// The records of the file: a list, `.{ .{ ... }, ... }`.
    fn list(r: *const Reader, node: Node, buf: *[2]Node) Error![]const Node {
        if (r.tree.fullArrayInit(buf, node)) |init| return init.ast.elements;
        if (r.tree.fullStructInit(buf, node)) |init| if (init.ast.fields.len == 0) return &.{};
        return r.fail(r.tree.firstToken(node), "the file is a list of goods: .{{ .{{ ... }}, ... }}", .{});
    }

    fn good(r: *const Reader, node: Node) Error!GoodDef {
        var buf: [2]Node = undefined;
        const init = r.tree.fullStructInit(&buf, node) orelse
            return r.fail(r.tree.firstToken(node), "a good is written .{{ .name = ..., .attr = ..., .effects = ..., .copy = ... }}", .{});
        var found: [keys.len]?Node = @splat(null);
        for (init.ast.fields) |field| {
            const key = r.keyOf(field);
            const written = r.tree.tokenSlice(key);
            const i = for (keys, 0..) |k, i| {
                if (std.mem.eql(u8, k, written)) break i;
            } else return r.fail(key, "a good has no .{s}: it writes .name, .attr, .effects and .copy", .{written});
            if (found[i] != null) return r.fail(key, "a good writes .{s} once", .{written});
            found[i] = field;
        }
        const name_node = found[0] orelse return r.fail(init.ast.lbrace, "a good leaves out .name", .{});
        const name = try r.value([]const u8, name_node);
        if (!isTag(name)) return r.fail(r.tree.firstToken(name_node), "'{s}' is no tag of src/sim/tags.zig", .{name});
        for (keys[1..], found[1..]) |k, f| if (f == null) return r.fail(init.ast.lbrace, "'{s}' leaves out .{s}", .{ name, k });
        const out = GoodDef{
            .name = name,
            .attr = try r.attributes(name, found[1].?),
            .effects = try r.value(?Effects, found[2].?),
            .copy = try r.value(?[]const u8, found[3].?),
        };
        if (out.tag(tag.Good) == out.tag(tag.Building)) return r.fail(init.ast.lbrace, "'{s}' sets {s} of .attr.good and .attr.building: it sets one", .{ name, if (out.tag(tag.Good)) "both" else "neither" });
        return out;
    }

    fn attributes(r: *const Reader, name: []const u8, node: Node) Error![]const Attribute {
        var buf: [2]Node = undefined;
        const init = r.tree.fullStructInit(&buf, node) orelse
            return r.fail(r.tree.firstToken(node), "'{s}' writes .attr as .{{ .key = value, ... }}", .{name});
        const out = try r.arena.alloc(Attribute, init.ast.fields.len);
        for (init.ast.fields, out, 0..) |field, *slot, i| {
            const at = r.keyOf(field);
            const written = r.tree.tokenSlice(at);
            const key = std.meta.stringToEnum(Key, written) orelse return r.fail(at, "'{s}' .attr.{s} is no component or tag", .{ name, written });
            for (out[0..i]) |earlier| if (earlier == key) return r.fail(at, "'{s}' sets .attr.{s} twice", .{ name, written });
            slot.* = try r.attribute(name, key, field);
        }
        return out;
    }

    /// The attribute `key` names, with the value `node` writes: `true` for a tag, the component
    /// or its `v` for a component.
    fn attribute(r: *const Reader, name: []const u8, key: Key, node: Node) Error!Attribute {
        switch (key) {
            inline else => |k| {
                const field = @tagName(k);
                const T = Target(k);
                if (@FieldType(Attribute, field) == void) {
                    if (!try r.value(bool, node)) return r.fail(r.tree.firstToken(node), "'{s}' .attr.{s} is a tag: it is set with true", .{ name, field });
                    return @unionInit(Attribute, field, {});
                }
                // A component that is one `v` is written as that value alone; any other, an enum
                // among them, as itself.
                const just_v = comptime just_v: {
                    if (@typeInfo(T) != .@"struct") break :just_v false;
                    const own = @typeInfo(T).@"struct".field_names;
                    break :just_v own.len == 1 and std.mem.eql(u8, own[0], "v");
                };
                if (just_v) return @unionInit(Attribute, field, .{ .v = try r.value(@FieldType(T, "v"), node) });
                return @unionInit(Attribute, field, try r.value(T, node));
            },
        }
    }

    /// The value `node` writes, parsed as `T` from its own text.
    fn value(r: *const Reader, comptime T: type, node: Node) Error!T {
        const first = r.tree.firstToken(node);
        const last = r.tree.lastToken(node);
        const start = r.tree.tokenStart(first);
        const end = r.tree.tokenStart(last) + r.tree.tokenSlice(last).len;
        const text_of = try r.arena.dupeSentinel(u8, r.tree.source[start..end], 0);
        var zd: std.zon.parse.Diagnostics = undefined;
        return std.zon.parse.fromSlice(T, .{ .gpa = r.gpa, .arena = r.arena, .source = text_of, .diagnostics = &zd }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.ParseZon => {
                // The errors are placed in the value's own text; move them to the file.
                if (r.diag) |d| {
                    const base = r.tree.tokenLocation(0, first);
                    var w = std.Io.Writer.fixed(&d.buf);
                    for (zd.errors) |e| {
                        const column = if (e.loc.line == 0) base.column + e.loc.column else e.loc.column;
                        w.print("{d}:{d}: error: {s}\n", .{ base.line + e.loc.line + 1, column + 1, e.msg }) catch break;
                    }
                    d.len = w.buffered().len;
                }
                return error.Invalid;
            },
        };
    }

    /// The key a field of a struct literal writes: the identifier before its `=`.
    fn keyOf(r: *const Reader, field: Node) Token {
        return r.tree.firstToken(field) - 2;
    }

    /// Refuse the file at `token`, saying why.
    fn fail(r: *const Reader, token: Token, comptime fmt: []const u8, args: anytype) Error {
        if (r.diag) |d| {
            const loc = r.tree.tokenLocation(0, token);
            var w = std.Io.Writer.fixed(&d.buf);
            w.print("{d}:{d}: error: " ++ fmt, .{ loc.line + 1, loc.column + 1 } ++ args) catch {};
            d.len = w.buffered().len;
        }
        return error.Invalid;
    }

    /// Refuse a file that does not parse, at its first error.
    fn syntaxError(r: *const Reader) Error {
        if (r.diag) |d| {
            const e = r.tree.errors[0];
            const loc = r.tree.tokenLocation(0, e.token);
            var w = std.Io.Writer.fixed(&d.buf);
            w.print("{d}:{d}: error: ", .{ loc.line + 1, loc.column + 1 }) catch {};
            r.tree.renderError(e, &w) catch {};
            d.len = w.buffered().len;
        }
        return error.Invalid;
    }
};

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

    pub fn path(self: File) []const u8 {
        return switch (self) {
            .goods => "assets/roster/goods.zon",
            .recipes => "assets/roster/recipes.zon",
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

/// The files' bytes.
pub const Sources = struct {
    goods: [:0]const u8,
    recipes: [:0]const u8,
};

/// The copy compiled into the binary.
pub const shipped = Sources{
    .goods = @embedFile("goods.zon"),
    .recipes = @embedFile("recipes.zon"),
};

// The shipped recipes, checked against their template when this compiles: a key it does not
// have, or a value of the wrong kind, is a compile error at its line in the file. The shipped
// goods are checked when they load, since the keys of `.attr` are matched then.
comptime {
    const recipes: RecipeDescriptor = @import("recipes.zon");
    _ = recipes;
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
    try cat.check(d);
    try cat.derive();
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
pub fn find_good(cat: *const Catalog, comptime GoodTag: type) ?*const GoodDef {
    return find(GoodDef, cat.goods, "name", comptime nameOf(GoodTag));
}

/// The definition named `name`, a good's or a building's, or null: how a gate or an item line,
/// which names it in text, finds it.
pub fn find_good_named(cat: *const Catalog, name: []const u8) ?*const GoodDef {
    return find(GoodDef, cat.goods, "name", name);
}

/// The recipe with this id. It has no tag.
pub fn find_recipe(cat: *const Catalog, id: []const u8) ?*const Recipe {
    return find(Recipe, cat.recipes, "id", id);
}

/// The tag `g` is named for. Every definition is named for a tag (`load_goods`).
pub fn tag_of(g: *const GoodDef) ecs.Tag {
    return std.meta.stringToEnum(ecs.Tag, g.name).?;
}

/// `r`'s id, as a component or an event carries it. Every id fits (`load_recipes`).
pub fn id_of(r: *const Recipe) text.Id {
    return text.Id.of(r.id).?;
}

/// The building that runs recipe `id`: the one whose `Generator` lists it, or null. A recipe a
/// generator runs is never done by hand.
pub fn generator_of(cat: *const Catalog, id: []const u8) ?*const GoodDef {
    for (cat.goods) |*g| {
        const gen = g.component(comp.Generator) orelse continue;
        for (gen.v) |listed| if (std.mem.eql(u8, listed, id)) return g;
    }
    return null;
}

/// The building `r` raises: the first good its output names that is a building, or null.
pub fn raises(cat: *const Catalog, r: *const Recipe) ?*const GoodDef {
    for (r.output.items) |it| {
        const g = find_good_named(cat, it.name) orelse continue;
        if (g.tag(tag.Building)) return g;
    }
    return null;
}

/// The recipe that raises the building named `name`, the first whose output names it, or null:
/// no recipe raises the Shack.
pub fn raised_by(cat: *const Catalog, name: []const u8) ?*const Recipe {
    for (cat.recipes) |*r| for (r.output.items) |it| {
        if (std.mem.eql(u8, it.name, name)) return r;
    };
    return null;
}

/// The act `g` opens in (`Catalog.derive`); Act I before the catalog is derived.
pub fn act_of_good(cat: *const Catalog, g: *const GoodDef) Act {
    const i = indexIn(GoodDef, cat.goods, g) orelse return .act_one;
    return if (i < cat.good_acts.len) cat.good_acts[i] else .act_one;
}

/// The act `r` opens in (`Catalog.derive`); Act I before the catalog is derived.
pub fn act_of_recipe(cat: *const Catalog, r: *const Recipe) Act {
    const i = indexIn(Recipe, cat.recipes, r) orelse return .act_one;
    return if (i < cat.recipe_acts.len) cat.recipe_acts[i] else .act_one;
}

/// The act after the one a building's completion ends; the last act has none after it.
fn actAfter(ended: Act) Act {
    return switch (ended) {
        .act_one => .act_two,
        .act_two, .act_three => .act_three,
    };
}

/// The later of two acts.
fn laterAct(a: Act, b: Act) Act {
    return if (@backingInt(a) >= @backingInt(b)) a else b;
}

/// The earlier of two acts.
fn earlierAct(a: Act, b: Act) Act {
    return if (@backingInt(a) <= @backingInt(b)) a else b;
}

/// The place of `item` in `list`, or null when it is not one of `list`'s.
fn indexIn(comptime T: type, list: []const T, item: *const T) ?usize {
    const base = @intFromPtr(list.ptr);
    const at = @intFromPtr(item);
    if (at < base) return null;
    const i = (at - base) / @sizeOf(T);
    return if (i < list.len) i else null;
}

/// The definition of `list` whose `key` attribute reads `value`.
fn find(comptime Definition: type, list: []const Definition, comptime key: []const u8, value: []const u8) ?*const Definition {
    for (list) |*definition| {
        if (std.mem.eql(u8, @field(definition, key), value)) return definition;
    }
    return null;
}

/// The name a tag goes by in the files: `tag.FishingRod` is "FishingRod".
fn nameOf(comptime T: type) []const u8 {
    const full = @typeName(T);
    const dot = std.mem.lastIndexOfScalar(u8, full, '.') orelse return full;
    return full[dot + 1 ..];
}

// ============================ Spawning ==================================================

/// Spawn `amount` of the good or the building `GoodTag` names, owned by `owner`: the tag, the
/// `Owner`, and what the definition whose `.name` is the tag's sets in its `attr`, a component per
/// value and a tag per flag, `Good` or `Building` among them. An attribute naming what the entity
/// already carries (its own tag) is not added twice. Null when `goods.zon` has no definition for
/// the tag, and nothing is spawned.
pub fn spawn_good(w: *World, cat: *const Catalog, comptime GoodTag: type, owner: Entity, amount: f32) ?Entity {
    const good = find_good(cat, GoodTag) orelse return null;
    const e = w.spawn(.{ GoodTag, comp.Owner{ .holder = owner, .amount = amount } });
    for (good.attr) |a| switch (a) {
        inline else => |value, key| {
            const Attached = Target(key);
            if (!w.has(e, Attached)) w.add(e, if (@TypeOf(value) == void) Attached{} else value);
        },
    };
    return e;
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
    try testing.expectEqual(@as(f32, 0.02), rod.component(comp.Wear).?.v);
    try testing.expect(!rod.tag(tag.Consumable));
    const berries = find_good(&cat, tag.Berries).?;
    try testing.expectEqual(@as(f32, 0.2), berries.component(comp.Food).?.v);
    try testing.expect(berries.tag(tag.Consumable));
    try testing.expect(berries.copy == null and berries.effects == null);
    try testing.expectEqualStrings("Cooked food feeds you further.", find_good(&cat, tag.Cookpot).?.copy.?);
    try testing.expect(find_good(&cat, tag.Cookpot).?.effects != null);
    for (cat.goods) |*good| try testing.expect(good.tag(tag.Good) != good.tag(tag.Building));
    try testing.expect(berries.tag(tag.Good));
    // A building sets `building` where a good sets `good`.
    const shelter = find_good(&cat, tag.Shelter).?;
    try testing.expect(shelter.tag(tag.Building));
    try testing.expectEqual(comp.Milestone.Act.act_one, shelter.component(comp.Milestone).?.v);
    try testing.expect(shelter.component(comp.Generator) == null);
    // The recipe that yields a building raises it, and holds its cost and its gates.
    const raise = find_recipe(&cat, "make_shelter").?;
    try testing.expectEqual(@as(f32, 120.0), raise.cost.biomass);
    try testing.expectEqualStrings("Firepit", raise.gates.?.all[0]);
    try testing.expectEqualStrings("Shelter", raise.output.items[0].name);
    try testing.expect(find_recipe(&cat, "make_shack") == null); // no recipe yields the Shack
    // A generator lists the recipes it runs.
    try testing.expectEqual(@as(usize, 5), find_good(&cat, tag.Shack).?.component(comp.Generator).?.v.len);
    try testing.expectEqualStrings("Berries", find_recipe(&cat, "forage").?.output.items[0].name); // by hand
    try testing.expectEqualStrings("Corn", find_recipe(&cat, "make_flour").?.cost.items[0].name); // a generator's
    try testing.expectEqual(dist.Dist{ .poisson = 4.5 }, find_recipe(&cat, "go_fish").?.output.items[0].draw);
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
    try testing.expectEqual(comp.Milestone.Act.act_one, w.get(shelter, comp.Milestone).?.v);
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
    try testing.expectEqualStrings("1:38: error: 'Berries' .attr.flavour is no component or tag", d.message());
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
    // A tag names one good.
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{
        \\    .{ .name = "Berries", .attr = .{ .good = true }, .effects = null, .copy = null },
        \\    .{ .name = "Berries", .attr = .{ .good = true }, .effects = null, .copy = null },
        \\}
    , &d));
    try testing.expectEqualStrings("3:5: error: 'Berries' is defined twice", d.message());
    try testing.expectError(error.Invalid, cat.load_goods(".{ .{ .name = ", &d));
    // The catalog keeps the goods it had.
    try testing.expectEqual(@as(usize, 1), cat.goods.len);
    try testing.expectEqual(@as(f32, 0.2), find_good(&cat, tag.Berries).?.component(comp.Food).?.v);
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
        \\.{ .{ .id = "make_nothing", .name = "Make nothing", .cost = .{}, .gates = null, .output = .{} } }
    , &d);
    try cat.check(&d);
}

test "attr: a key is a component or a tag by its snake-case name" {
    try testing.expect(Target(.water_c) == comp.WaterC);
    try testing.expect(Target(.consumable) == tag.Consumable);
    try testing.expectEqual(Key.fishing_rod, keyOf(tag.FishingRod));
    try testing.expect(std.meta.stringToEnum(Key, "owner") == null); // the spawn's, not a file's
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const holder = w.spawn(.{});
    var cat = Catalog.init(testing.allocator);
    defer cat.deinit();
    try cat.load_goods(
        \\.{ .{ .name = "Berries", .attr = .{ .food = 0.2, .good = true, .berries = true }, .effects = null, .copy = null } }
    , null);
    const e = spawn_good(&w, &cat, tag.Berries, holder, 2).?; // its own tag, named again, once
    try testing.expectEqual(comp.Owner{ .holder = holder, .amount = 2 }, w.get(e, comp.Owner).?.*);
    try testing.expectEqual(@as(f32, 0.2), w.get(e, comp.Food).?.v);
    try testing.expect(w.has(e, tag.Berries) and w.has(e, tag.Good) and !w.has(e, tag.Consumable));
}

test "attr: each value is parsed as its key's type, and a wrong one is refused at its place in the file" {
    var cat = Catalog.init(testing.allocator);
    defer cat.deinit();
    var d = Diagnostics{};
    try cat.load_goods(
        \\.{
        \\    .{ .name = "Shelter", .attr = .{ .building = true, .milestone = .act_one, .water_c = 2, .generator = .{ "a", "b" } }, .effects = null, .copy = null },
        \\    .{ .name = "Berries", .attr = .{ .good = true, .vigor = .{ .v = 3, .max = 4 } }, .effects = null, .copy = "Sweet." },
        \\}
    , &d);
    const shelter = &cat.goods[0];
    try testing.expectEqual(comp.Milestone.Act.act_one, shelter.component(comp.Milestone).?.v);
    try testing.expectEqual(@as(i32, 2), shelter.component(comp.WaterC).?.v);
    try testing.expectEqualStrings("b", shelter.component(comp.Generator).?.v[1]);
    // A component with fields of its own is written whole.
    try testing.expectEqual(comp.Vigor{ .v = 3, .max = 4 }, cat.goods[1].component(comp.Vigor).?);
    try testing.expectEqualStrings("Sweet.", cat.goods[1].copy.?);

    // A value of the wrong kind, on the second line.
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{
        \\    .{ .name = "Berries", .attr = .{ .good = true, .food = "a lot" }, .effects = null, .copy = null },
        \\}
    , &d));
    try testing.expectEqualStrings("2:60: error: expected type 'f32'\n", d.message());
    // A tag is set with true; a key is written once.
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{ .{ .name = "Berries", .attr = .{ .good = true, .consumable = false }, .effects = null, .copy = null } }
    , &d));
    try testing.expect(std.mem.indexOf(u8, d.message(), "is a tag: it is set with true") != null);
    try testing.expectError(error.Invalid, cat.load_goods(
        \\.{ .{ .name = "Berries", .attr = .{ .good = true, .food = 0.1, .food = 0.2 }, .effects = null, .copy = null } }
    , &d));
    // The catalog keeps what it had.
    try testing.expectEqual(@as(usize, 2), cat.goods.len);
}

/// A catalog over `goods` and `recipes`, checked and derived as `load` does.
fn inline_catalog(goods: [:0]const u8, recipes: [:0]const u8) !Catalog {
    var cat = Catalog.init(testing.allocator);
    errdefer cat.deinit();
    var d = Diagnostics{};
    cat.load_goods(goods, &d) catch |err| {
        std.debug.print("goods: {s}\n", .{d.message()});
        return err;
    };
    cat.load_recipes(recipes, &d) catch |err| {
        std.debug.print("recipes: {s}\n", .{d.message()});
        return err;
    };
    try cat.check(&d);
    try cat.derive();
    return cat;
}

test "a recipe opens where its gates do, a good with the earliest recipe that makes it, and past a milestone the next act" {
    var cat = try inline_catalog(
        \\.{
        \\    .{ .name = "Shelter", .attr = .{ .building = true, .milestone = .act_one }, .effects = null, .copy = null },
        \\    .{ .name = "Firepit", .attr = .{ .building = true }, .effects = null, .copy = null },
        \\    .{ .name = "FarmBed", .attr = .{ .building = true, .generator = .{"tend_garden"} }, .effects = null, .copy = null },
        \\    .{ .name = "Berries", .attr = .{ .good = true }, .effects = null, .copy = null },
        \\    .{ .name = "FishingRod", .attr = .{ .good = true }, .effects = null, .copy = null },
        \\    .{ .name = "Fish", .attr = .{ .good = true }, .effects = null, .copy = null },
        \\    .{ .name = "Corn", .attr = .{ .good = true }, .effects = null, .copy = null },
        \\    .{ .name = "Shack", .attr = .{ .building = true }, .effects = null, .copy = null },
        \\}
    ,
        \\.{
        \\    .{ .id = "forage", .name = "Forage", .cost = .{}, .gates = null, .output = .{ .items = .{.{ .name = "Berries", .draw = .{ .fixed = 1 } }} } },
        \\    .{ .id = "make_firepit", .name = "Build firepit", .cost = .{}, .gates = null, .output = .{ .items = .{.{ .name = "Firepit", .draw = .{ .fixed = 1 } }} } },
        \\    .{ .id = "make_shelter", .name = "Build shelter", .cost = .{}, .gates = .{ .all = .{"Firepit"} }, .output = .{ .items = .{.{ .name = "Shelter", .draw = .{ .fixed = 1 } }} } },
        \\    .{ .id = "make_rod", .name = "Make rod", .cost = .{}, .gates = .{ .all = .{"Shelter"} }, .output = .{ .items = .{.{ .name = "FishingRod", .draw = .{ .fixed = 1 } }} } },
        \\    .{ .id = "go_fish", .name = "Fish", .cost = .{}, .gates = .{ .any = .{ "FishingRod", "Firepit" } }, .output = .{ .items = .{.{ .name = "Fish", .draw = .{ .fixed = 1 } }} } },
        \\    .{ .id = "fish_well", .name = "Fish well", .cost = .{}, .gates = .{ .all = .{ "FishingRod", "Firepit" } }, .output = .{} },
        \\    .{ .id = "after_fishing", .name = "After fishing", .cost = .{}, .gates = .{ .all = .{"fish_well"} }, .output = .{} },
        \\    .{ .id = "make_farm_bed", .name = "Build farm bed", .cost = .{}, .gates = .{ .all = .{"Shelter"} }, .output = .{ .items = .{.{ .name = "FarmBed", .draw = .{ .fixed = 1 } }} } },
        \\    .{ .id = "tend_garden", .name = "Tend garden", .cost = .{}, .gates = null, .output = .{ .items = .{.{ .name = "Corn", .draw = .{ .fixed = 1 } }} } },
        \\}
    );
    defer cat.deinit();
    const act = struct {
        fn recipe(c: *const Catalog, id: []const u8) Act {
            return act_of_recipe(c, find_recipe(c, id).?);
        }
        fn good(c: *const Catalog, name: []const u8) Act {
            return act_of_good(c, find_good_named(c, name).?);
        }
    };
    try testing.expectEqual(Act.act_one, act.recipe(&cat, "forage")); // no gate
    try testing.expectEqual(Act.act_one, act.recipe(&cat, "make_shelter")); // gated in Act I
    try testing.expectEqual(Act.act_one, act.good(&cat, "Shelter")); // raised in Act I
    try testing.expectEqual(Act.act_two, act.recipe(&cat, "make_rod")); // past the milestone
    try testing.expectEqual(Act.act_two, act.good(&cat, "FishingRod")); // made in Act II
    try testing.expectEqual(Act.act_one, act.recipe(&cat, "go_fish")); // `any`: the earliest
    try testing.expectEqual(Act.act_one, act.good(&cat, "Fish"));
    try testing.expectEqual(Act.act_two, act.recipe(&cat, "fish_well")); // `all`: the latest
    try testing.expectEqual(Act.act_two, act.recipe(&cat, "after_fishing")); // through a recipe's id
    try testing.expectEqual(Act.act_two, act.recipe(&cat, "tend_garden")); // its generator's act
    try testing.expectEqual(Act.act_two, act.good(&cat, "Corn"));
    try testing.expectEqual(Act.act_one, act.good(&cat, "Shack")); // nothing makes it

    // Before a catalog is derived, everything is Act I's.
    var raw = Catalog.init(testing.allocator);
    defer raw.deinit();
    try raw.load_recipes(
        \\.{ .{ .id = "make_rod", .name = "Make rod", .cost = .{}, .gates = .{ .all = .{"Shelter"} }, .output = .{} } }
    , null);
    try testing.expectEqual(Act.act_one, act_of_recipe(&raw, &raw.recipes[0]));
}

test "a recipe's generator, the building a recipe raises and the recipe that raises it" {
    var cat = try loaded();
    defer cat.deinit();
    try testing.expectEqualStrings("FarmBed", generator_of(&cat, "tend_garden").?.name);
    try testing.expectEqualStrings("Shack", generator_of(&cat, "make_sandals").?.name);
    try testing.expect(generator_of(&cat, "forage") == null); // by hand
    try testing.expectEqualStrings("Shelter", raises(&cat, find_recipe(&cat, "make_shelter").?).?.name);
    try testing.expect(raises(&cat, find_recipe(&cat, "forage").?) == null); // berries are no building
    try testing.expectEqualStrings("make_root_cellar", raised_by(&cat, "RootCellar").?.id);
    try testing.expect(raised_by(&cat, "Shack") == null);
    try testing.expectEqual(ecs.Tag.FishingRod, tag_of(find_good_named(&cat, "FishingRod").?));
    try testing.expect(id_of(find_recipe(&cat, "go_fish").?).is("go_fish"));
}

test "a recipe's id longer than an id may be is refused" {
    var cat = Catalog.init(testing.allocator);
    defer cat.deinit();
    var d = Diagnostics{};
    try testing.expectError(error.Invalid, cat.load_recipes(
        \\.{ .{ .id = "make_a_very_long_name_past_the_cap", .name = "Long", .cost = .{}, .gates = null, .output = .{} } }
    , &d));
    try testing.expect(std.mem.indexOf(u8, d.message(), "make_a_very_long_name_past_the_cap") != null);
}

/// Expect the load of `goods` and `recipes` refused, naming `recipes.zon` and saying `message`.
fn expectRefused(goods: [:0]const u8, recipes: [:0]const u8, message: []const u8) !void {
    var d = Diagnostics{};
    try testing.expectError(error.Invalid, load(testing.allocator, .{ .goods = goods, .recipes = recipes }, &d));
    try testing.expectEqual(File.recipes, d.file);
    try testing.expectEqualStrings(message, d.message());
}

test "the load refuses a name no file defines, a recipe defined twice and gates that lead back to their recipe" {
    const goods =
        \\.{
        \\    .{ .name = "Berries", .attr = .{ .good = true }, .effects = null, .copy = null },
        \\    .{ .name = "Firepit", .attr = .{ .building = true }, .effects = null, .copy = null },
        \\}
    ;
    try expectRefused(goods,
        \\.{ .{ .id = "cook", .name = "Cook", .cost = .{ .items = .{.{ .name = "Bery", .n = 1 }} }, .gates = null, .output = .{} } }
    , "'cook' costs 'Bery', which is no good or building of goods.zon");
    try expectRefused(goods,
        \\.{ .{ .id = "forage", .name = "Forage", .cost = .{}, .gates = null, .output = .{ .items = .{.{ .name = "Bery", .draw = .{ .fixed = 1 } }} } } }
    , "'forage' yields 'Bery', which is no good or building of goods.zon");
    try expectRefused(goods,
        \\.{ .{ .id = "cook", .name = "Cook", .cost = .{}, .gates = .{ .any = .{ "Firepit", "Firepot" } }, .output = .{} } }
    , "'cook' is gated on 'Firepot', which is no good or building of goods.zon and no recipe");
    try expectRefused(goods,
        \\.{
        \\    .{ .id = "forage", .name = "Forage", .cost = .{}, .gates = null, .output = .{} },
        \\    .{ .id = "forage", .name = "Forage more", .cost = .{}, .gates = null, .output = .{} },
        \\}
    , "'forage' is defined twice");
    try expectRefused(goods,
        \\.{ .{ .id = "cook", .name = "Cook", .cost = .{}, .gates = .{ .all = .{"cook"} }, .output = .{} } }
    , "'cook' is gated on itself, through the recipes its gates name");
    try expectRefused(goods,
        \\.{
        \\    .{ .id = "a", .name = "A", .cost = .{}, .gates = .{ .all = .{"b"} }, .output = .{} },
        \\    .{ .id = "b", .name = "B", .cost = .{}, .gates = .{ .any = .{ "Firepit", "c" } }, .output = .{} },
        \\    .{ .id = "c", .name = "C", .cost = .{}, .gates = .{ .all = .{"a"} }, .output = .{} },
        \\}
    , "'a' is gated on itself, through the recipes its gates name");

    // Two recipes gated on one, and one of them on the other: no walk comes back, so it loads.
    var cat = try load(testing.allocator, .{ .goods = goods, .recipes =
        \\.{
        \\    .{ .id = "light", .name = "Light", .cost = .{}, .gates = .{ .all = .{"Firepit"} }, .output = .{} },
        \\    .{ .id = "cook", .name = "Cook", .cost = .{}, .gates = .{ .all = .{"light"} }, .output = .{} },
        \\    .{ .id = "feast", .name = "Feast", .cost = .{}, .gates = .{ .all = .{ "cook", "light" } }, .output = .{} },
        \\}
    }, null);
    defer cat.deinit();
    try testing.expectEqual(@as(usize, 3), cat.recipes.len);
}

test "the files' paths follow `File`, and every shipped file holds records" {
    var cat = try loaded();
    defer cat.deinit();
    try testing.expect(cat.goods.len > 0 and cat.recipes.len > 0);
    try testing.expectEqualStrings("assets/roster/recipes.zon", file_paths[1]);
}

test "a directory overrides the files it holds and falls back for the rest; a broken file is named" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const retuned = try std.mem.replaceOwned(u8, testing.allocator, shipped.goods, "Cooked food feeds you further.", "Retuned.");
    defer testing.allocator.free(retuned);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "goods.zon", .data = retuned });
    {
        var cat = try loadDir(testing.allocator, testing.io, tmp.dir, null);
        defer cat.deinit();
        try testing.expectEqualStrings("Retuned.", find_good(&cat, tag.Cookpot).?.copy.?); // the directory's goods
        try testing.expect(find_recipe(&cat, "forage") != null); // the shipped recipes
    }
    // Goods that leave out what the shipped recipes name: the recipes are refused against them.
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "goods.zon", .data = ".{ .{ .name = \"Berries\", .attr = .{ .food = 9.0, .good = true }, .effects = null, .copy = null } }" });
    var d = Diagnostics{};
    try testing.expectError(error.Invalid, loadDir(testing.allocator, testing.io, tmp.dir, &d));
    try testing.expectEqual(File.recipes, d.file);
    try testing.expect(std.mem.indexOf(u8, d.message(), "which is no good or building of goods.zon") != null);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "recipes.zon", .data = ".{ .{ .di = \"make_spear\" } }" });
    try testing.expectError(error.Invalid, loadDir(testing.allocator, testing.io, tmp.dir, &d));
    try testing.expectEqual(File.recipes, d.file);
    try testing.expect(std.mem.startsWith(u8, d.message(), "1:"));
}
