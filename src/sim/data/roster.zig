//! `roster` — the **authored roster**: the labor verbs, the goods, the buildings and the
//! technologies as data, loaded from `assets/roster/actions.zon`, `assets/roster/goods.zon`,
//! `assets/roster/buildings.zon` and `assets/roster/technologies.zon` into one `Catalog`.
//!
//! The record grammar is the contract content is written against (the prose is in
//! `src/README.md`, "The authored roster"): one flat id space shared by the verbs, goods,
//! buildings and technologies, beside the `Resource` enum; every amount keyed by resource name
//! (`Requires`, `Output`, `Stock`); a record's gates naming technologies, goods, buildings and
//! verbs; a good's behavior one `GoodEffect`, a building's a list of `Effect`s from a fixed
//! vocabulary. Loading parses with `std.zon.parse` and then validates
//! every cross-reference and shape rule before the catalog is handed out, so a bad file is
//! refused whole — with a line and column, or a rule and the offending id — never half-applied.
//!
//! The sim runs on the catalog (`actions.zig`, `capital.zig`, `effects.zig`), and so do the
//! pages.

const std = @import("std");
// A relative import, not `ha`: `sim/res.zig` carries the catalog, and `test-ui` and `test-sim`
// compile it without the `ha` module.
const dist = @import("../kernel/dist.zig");

const Allocator = std.mem.Allocator;

// ============================ The grammar ===============================================

/// The ledger's columns — the fungible stocks an agent holds. In code, because each one is
/// structural (a stockline, a palette hue, a board wedge) and each has its own behavior
/// (food spoils, coin settles). A record's amounts are keyed by its tag name, so the spelling
/// here is part of the content contract.
pub const Resource = enum {
    food,
    biomass,
    fiber,
    fuel,
    metal,
    minerals,
    coin,

    // The shown names. They are the same in every act — the player reads `biomass` as
    // "materials" throughout — and take the act so a call site states which act it shows.

    /// The two-letter unit after an amount in a cost or yield (`12ma`, `+1–3fo`).
    pub fn letterIn(self: Resource, shown_act: u8) []const u8 {
        _ = shown_act;
        return switch (self) {
            .food => "fo",
            .biomass => "ma",
            .fiber => "fi",
            .fuel => "fu",
            .metal => "me",
            .minerals => "mi",
            .coin => "co",
        };
    }

    /// The lowercase word in running text.
    pub fn wordIn(self: Resource, shown_act: u8) []const u8 {
        _ = shown_act;
        if (self == .biomass) return "materials";
        return @tagName(self);
    }

    /// The capitalised name on a heading or label.
    pub fn labelIn(self: Resource, shown_act: u8) []const u8 {
        _ = shown_act;
        return switch (self) {
            .food => "Food",
            .biomass => "Materials",
            .fiber => "Fiber",
            .fuel => "Fuel",
            .metal => "Metal",
            .minerals => "Minerals",
            .coin => "Coin",
        };
    }

    /// The stock-line code.
    pub fn abbrevIn(self: Resource, shown_act: u8) []const u8 {
        _ = shown_act;
        return switch (self) {
            .food => "FO",
            .biomass => "MA",
            .fiber => "FI",
            .fuel => "FU",
            .metal => "ME",
            .minerals => "MI",
            .coin => "CO",
        };
    }
};

test "biomass is shown as materials in every act, and every resource has a two-letter unit" {
    try std.testing.expectEqualStrings("ma", Resource.biomass.letterIn(1));
    try std.testing.expectEqualStrings("materials", Resource.biomass.wordIn(1));
    try std.testing.expectEqualStrings("Materials", Resource.biomass.labelIn(1));
    try std.testing.expectEqualStrings("MA", Resource.biomass.abbrevIn(1));
    try std.testing.expectEqualStrings("fo", Resource.food.letterIn(1));
    try std.testing.expectEqualStrings("co", Resource.coin.letterIn(2));

    inline for (comptime std.enums.values(Resource)) |r| {
        try std.testing.expectEqual(@as(usize, 2), r.letterIn(1).len);
        try std.testing.expectEqualStrings(r.letterIn(1), r.letterIn(2));
        try std.testing.expectEqualStrings(r.wordIn(1), r.wordIn(2));
        try std.testing.expectEqualStrings(r.labelIn(1), r.labelIn(2));
        try std.testing.expectEqualStrings(r.abbrevIn(1), r.abbrevIn(2));
    }
}

test "materials is not a catalog resource id" {
    try std.testing.expect(Catalog.resource("materials") == null);
    try std.testing.expectEqual(Resource.biomass, Catalog.resource("biomass").?);
}

/// The caps the sim's bounded per-agent containers rely on (`stacks.Held`, `comp.Buildings`,
/// `comp.Research`, `comp.Quotes`); the validator holds the files to them. The verbs count the
/// buildings' recipes.
pub const max_actions = 64;
pub const max_goods = 128;
pub const max_buildings = 64;
pub const max_techs = 128;

/// Whether struct `T` carries exactly one field per `Resource` tag beside the `extra` fields,
/// so adding a resource fails to compile until every keyed shape follows.
fn keyedByResource(comptime T: type, comptime extra: []const []const u8) bool {
    const fields = @typeInfo(T).@"struct".field_names;
    const tags = @typeInfo(Resource).@"enum".field_names;
    if (fields.len != tags.len + extra.len) return false;
    for (tags) |t| {
        if (!@hasField(T, t)) return false;
    }
    for (extra) |x| {
        if (!@hasField(T, x)) return false;
    }
    return true;
}

/// An amount of each resource, keyed by name: a technology's research price. Absent is zero.
pub const Stock = struct {
    food: f32 = 0,
    biomass: f32 = 0,
    fiber: f32 = 0,
    fuel: f32 = 0,
    metal: f32 = 0,
    minerals: f32 = 0,
    coin: f32 = 0,

    pub fn get(self: *const Stock, r: Resource) f32 {
        return switch (r) {
            inline else => |t| @field(self, @tagName(t)),
        };
    }

    /// Whether every amount is zero.
    pub fn isEmpty(self: *const Stock) bool {
        for (std.enums.values(Resource)) |r| if (self.get(r) != 0) return false;
        return true;
    }

    comptime {
        std.debug.assert(keyedByResource(Stock, &.{}));
    }
};

/// An amount of one good, by id: what a cost spends of it.
pub const ItemAmount = struct {
    id: []const u8,
    n: f32,
};

/// A draw of one good, by id: what a yield deposits of it.
pub const ItemDraw = struct {
    id: []const u8,
    draw: Draw,
};

/// What a record spends: the body's energy (strictly below current vigor), the hours, an
/// amount of each resource, and an amount of named goods. For a labor verb it is paid at begin;
/// for a recipe a generator runs, at each collection, `hours` being the cycle; for a building it
/// is the construction cost.
pub const Consumes = struct {
    energy: f32 = 0,
    hours: f32 = 0,
    food: f32 = 0,
    biomass: f32 = 0,
    fiber: f32 = 0,
    fuel: f32 = 0,
    metal: f32 = 0,
    minerals: f32 = 0,
    coin: f32 = 0,
    items: []const ItemAmount = &.{},

    pub fn get(self: *const Consumes, r: Resource) f32 {
        return switch (r) {
            inline else => |t| @field(self, @tagName(t)),
        };
    }

    pub fn ptr(self: *Consumes, r: Resource) *f32 {
        return switch (r) {
            inline else => |t| &@field(self, @tagName(t)),
        };
    }

    /// Whether it spends nothing: no energy, hours, resource or good.
    pub fn isEmpty(self: *const Consumes) bool {
        if (self.energy != 0 or self.hours != 0 or self.items.len > 0) return false;
        for (std.enums.values(Resource)) |r| if (self.get(r) != 0) return false;
        return true;
    }

    comptime {
        std.debug.assert(keyedByResource(Consumes, &.{ "energy", "hours", "items" }));
    }
};

/// What a record needs and keeps: its gates. A gate entry is a good or a building id, satisfied
/// while the agent owns at least one unit (a building that costs nothing stands for everyone);
/// a verb id, satisfied while the agent holds that verb; or a technology id, satisfied once it
/// reads researched (`comp.Research`).
pub const Requires = struct {
    /// At least one of these ids is satisfied.
    any: []const []const u8 = &.{},
    /// Every one of these ids is satisfied.
    all: []const []const u8 = &.{},

    /// Whether the record carries any gate. A verb with none is everyone's.
    pub fn gated(self: *const Requires) bool {
        return self.any.len > 0 or self.all.len > 0;
    }

    /// Whether `id` is among the gates.
    pub fn names(self: *const Requires, id: []const u8) bool {
        for ([_][]const []const u8{ self.any, self.all }) |list| for (list) |g| {
            if (std.mem.eql(u8, g, id)) return true;
        };
        return false;
    }
};

/// What a record takes: what it spends and what it must hold.
pub const Input = struct {
    consumes: Consumes = .{},
    requires: Requires = .{},

    /// Whether it asks nothing at all: no cost and no gate.
    pub fn isEmpty(self: *const Input) bool {
        return self.consumes.isEmpty() and !self.requires.gated();
    }
};

/// One drawn amount: the distribution and its scale (`dist.Dist.s`). `fixed` is exact; the
/// other kinds draw, and the spread is the risk. Written `.{ .poisson = 3.0 }`.
pub const Draw = union(enum) {
    fixed: f32,
    normal: f32,
    poisson: f32,
    uniform: f32,
    exponential: f32,

    pub fn scale(self: Draw) f32 {
        return switch (self) {
            inline else => |s| s,
        };
    }

    pub fn scalePtr(self: *Draw) *f32 {
        return switch (self.*) {
            inline else => |*s| s,
        };
    }

    pub fn kind(self: Draw) dist.Kind {
        return switch (self) {
            inline else => |_, t| @field(dist.Kind, @tagName(t)),
        };
    }

    /// The draw as the distribution the sim samples.
    pub fn asDist(self: Draw) dist.Dist {
        return .{ .kind = self.kind(), .s = self.scale() };
    }
};

/// What a verb yields at completion, or a generator's recipe at each collection: a draw per resource,
/// keyed by name, a draw of named goods, and a direct vigor restoration.
pub const Output = struct {
    food: ?Draw = null,
    biomass: ?Draw = null,
    fiber: ?Draw = null,
    fuel: ?Draw = null,
    metal: ?Draw = null,
    minerals: ?Draw = null,
    coin: ?Draw = null,
    /// Direct vigor restoration at completion, clamped at the ceiling.
    vigor: f32 = 0,
    items: []const ItemDraw = &.{},

    pub fn get(self: *const Output, r: Resource) ?Draw {
        return switch (r) {
            inline else => |t| @field(self, @tagName(t)),
        };
    }

    pub fn ptr(self: *Output, r: Resource) *?Draw {
        return switch (r) {
            inline else => |t| &@field(self, @tagName(t)),
        };
    }

    comptime {
        std.debug.assert(keyedByResource(Output, &.{ "vigor", "items" }));
    }
};

/// What an effect tweaks on its target verb: the energy, the hours, one resource it consumes
/// or one it yields.
pub const Stat = union(enum) {
    energy,
    hours,
    input: Resource,
    output: Resource,
};

/// What a standing building does. A small fixed vocabulary; the sim is its interpreter, and a
/// new kind of effect is a code change while a new building is not.
pub const Effect = union(enum) {
    /// Multiply a stat on the target verb. A yield's scale moves; an absent one stays absent.
    scale: Tweak,
    /// Offset a stat on the target verb: an absent output is inserted as `fixed`, and an input
    /// adds to its resource's amount.
    add: Tweak,
    /// Raise the vigor ceiling by this much and fill what it adds; losing it only clamps.
    vigor_ceiling: f32,
    /// Raise the larder's quality by this many steps.
    food_quality: u8,
    /// Multiply the larder's spoilage rate.
    spoil_scale: f32,

    pub const Tweak = struct {
        target: []const u8,
        stat: Stat,
        by: f32,
    };
};

/// What a held good does: one target and the modifiers it applies there. The target is a verb,
/// written as its id (`.target = "forage"`), or one of the holder's own quantities, written as
/// an enum literal (`.target = .decays`). A modifier on a verb names the stat it moves; one on
/// a quantity moves that one number and names none.
pub const GoodEffect = struct {
    target: Target,
    mod: []const Mod,

    pub const Target = union(enum) {
        /// A verb, by id.
        verb: []const u8,
        /// How fast the holder's food spoils: the larder's spoilage rate.
        decays,
        /// The holder's vigor ceiling: a rise fills what it adds, a fall only clamps.
        vigor_ceiling,
    };

    /// The effect as the parser reads it: the target is the raw node, which `parseGoods`
    /// resolves while the tree is alive, because a string and an enum literal are two shapes
    /// one ZON field cannot take straight into a union.
    const Src = struct {
        target: std.zig.Zoir.Node.Index,
        mod: []const Mod,
    };
};

/// One modifier: `value` applied to a stat by `type`.
pub const Mod = struct {
    /// What it moves on a verb target; null on a quantity target.
    stat: ?ModStat = null,
    @"type": Op,
    value: f32,
};

/// What a modifier moves on a verb: its energy, its hours, or everything it yields — every
/// resource, its vigor and every good.
pub const ModStat = enum { energy, hours, output };

/// How a modifier applies its value: multiplies, or offsets.
pub const Op = enum { scale, add };

/// Standing conditions a building asks of its builder, read once at begin — as against its
/// resources, which are what the build spends.
pub const Unlock = struct {
    /// Absolute current vigor, not a fraction of the ceiling.
    vigor_abs: f32,
    /// Units in the larder.
    food: f32,
    /// How many building kinds already raised (`capital.buildingsOwned`).
    buildings: u32,
};

/// The act a building's completion ends. At most one building per value.
pub const Milestone = enum {
    act_one,

    /// The act that opens when this milestone's building is complete.
    pub fn next(self: Milestone) u8 {
        return switch (self) {
            .act_one => 2,
        };
    }
};

/// The act the research board opens in: a record a technology gates opens there.
pub const board_act: u8 = 2;

/// A verb. It has no act of its own: its gates place it (`Catalog.actionAct`). A recipe a
/// building lists among its `recipes` is that generator's (`Catalog.runBy`): it is never labor,
/// and once attached it accumulates `input.consumes.hours` without occupying `Busy`, and each
/// collection pays `input.consumes` and draws `output`.
pub const Action = struct {
    id: []const u8,
    name: []const u8,
    /// Resource domains the verb works in; the specialization model's key.
    sectors: []const []const u8 = &.{},
    input: Input = .{},
    output: Output = .{},
};

/// A good: an item an agent holds — raw, intermediate or finished. A verb's yield makes it, a
/// trade brings it. It has no act of its own: the verbs that make it place it
/// (`Catalog.goodAct`). Its resource fields say how much of each resource one unit counts for,
/// zero for none. A consumable decays while it is held; a capital good wears as it is used.
pub const Good = struct {
    id: []const u8,
    name: []const u8,
    food: f32 = 0,
    biomass: f32 = 0,
    fiber: f32 = 0,
    fuel: f32 = 0,
    metal: f32 = 0,
    minerals: f32 = 0,
    coin: f32 = 0,
    /// The rate a held consumable decays at; null for one that keeps. Nothing reads it yet.
    decay: ?f32 = null,
    /// What one use wears off a capital good; null for one that does not wear. Nothing reads
    /// it yet.
    wear: ?f32 = null,
    /// Words a surface shows beside the good (`Capital Good`).
    tags: []const []const u8 = &.{},
    sectors: []const []const u8 = &.{},
    effects: ?GoodEffect = null,
    /// What holding it does, in the player's words: its row, the market's line, and the log
    /// line when the first unit arrives. Empty for none.
    copy: []const u8 = "",

    /// How much of `r` one unit counts for.
    pub fn get(self: *const Good, r: Resource) f32 {
        return switch (r) {
            inline else => |t| @field(self, @tagName(t)),
        };
    }

    comptime {
        std.debug.assert(keyedByResource(Good, &.{ "id", "name", "decay", "wear", "tags", "sectors", "effects", "copy" }));
    }

    /// `Good` as the parser reads it: the same fields, with the effect's target left a node
    /// (`GoodEffect.Src`).
    const Src = blk: {
        const info = @typeInfo(Good).@"struct";
        var types = info.field_types[0..info.field_types.len].*;
        var attrs = info.field_attrs[0..info.field_attrs.len].*;
        for (info.field_names, 0..) |name, i| if (std.mem.eql(u8, name, "effects")) {
            types[i] = ?GoodEffect.Src;
            attrs[i] = .{ .default_value_ptr = &@as(?GoodEffect.Src, null) };
        };
        break :blk @Struct(.auto, null, info.field_names, &types, &attrs);
    };
};

/// A building: a structure an agent raises. It has no act of its own: its gates place it
/// (`Catalog.buildingAct`). Its `input` is the construction, and a build yields one unit; a
/// building whose `input` is empty costs nothing and stands for every agent from the start
/// (`stands`).
pub const Building = struct {
    id: []const u8,
    name: []const u8,
    sectors: []const []const u8 = &.{},
    input: Input = .{},
    effects: []const Effect = &.{},
    unlock: ?Unlock = null,
    /// How many humans it houses. Zero for everything but a shelter.
    capacity: u32 = 0,
    milestone: ?Milestone = null,
    /// What owning it does, in the player's words: its BUILD row, and the log line when it
    /// completes. Empty for none.
    copy: []const u8 = "",
    /// The recipes it can run, by id: a building that lists any is a generator. Once it is
    /// built the player attaches one, and the attached recipe runs on its own.
    recipes: []const []const u8 = &.{},

    /// Whether it is a generator: it lists recipes to run.
    pub fn isGenerator(self: *const Building) bool {
        return self.recipes.len > 0;
    }

    /// Whether it costs nothing, and so stands for every agent from the start without a build.
    pub fn stands(self: *const Building) bool {
        return self.input.isEmpty();
    }
};

/// `buildings.zon`: the buildings, and beside them the recipes — verbs in the `actions.zon`
/// grammar. A recipe a building lists among its `recipes` is that generator's and runs on its
/// own once attached; any other recipe is labor, at a building it names among its gates, or by
/// hand, everyone's, when it has no gate.
const BuildingsFile = struct {
    buildings: []const Building = &.{},
    recipes: []const Action = &.{},
};

/// An axial position on the research board. The ring and the pure/hybrid wedge derive from
/// it (`kernel/hex.zig`); ring 0 is the foundation and is never a record.
pub const Coord = struct {
    q: i32,
    r: i32,

    pub fn ring(self: Coord) u32 {
        return @max(@abs(self.q), @abs(self.r), @abs(self.q + self.r));
    }
};

/// Where a technology stands on the board: silent, offered, or established.
pub const TechState = enum { locked, available, researched };

/// A tile of the research board. Its id shares one space with the verbs and goods, whose
/// gates name it; a recipe and the technology that opens it may share a display name, never
/// an id. `cost` is the research price, keyed by resource; a tile established at the curtain
/// has none. `initial` is its state when the act opens; the board promotes and establishes
/// from there (`comp.Research`).
pub const Technology = struct {
    id: []const u8,
    name: []const u8,
    /// The board label: a few capitals that fit inside a hex (`WOOD`, `CISTRN`).
    short: []const u8 = "",
    coord: Coord,
    cost: Stock = .{},
    initial: TechState = .locked,
    /// What establishing it does, in the player's words.
    effect: []const u8 = "",
    /// What it opens — a recipe, a verb, a conversion. Empty when nothing distinct.
    enables: []const u8 = "",
};

// ============================ The catalog ===============================================

/// The loaded roster. Owns its records' memory; immutable once handed out.
pub const Catalog = struct {
    arena: std.heap.ArenaAllocator,
    /// Every verb: the records of `actions.zon`, then the recipes of `buildings.zon`.
    actions: []const Action,
    goods: []const Good,
    buildings: []const Building,
    technologies: []const Technology,
    /// The generator that runs each verb, by building index: the building listing it among its
    /// `recipes`, or null for a verb no generator runs.
    run_by: []const ?u16,
    /// The act each verb, good and building opens in, by catalog index, read off the gates at
    /// load (`deriveActs`).
    action_acts: []const u8,
    good_acts: []const u8,
    building_acts: []const u8,

    /// No records at all, over an arena that owns nothing — what a `Resources` holds before
    /// `load`, and what a UI test rig that never reads the roster gets for free.
    pub const empty: Catalog = .{
        .arena = std.heap.ArenaAllocator.init(std.heap.page_allocator),
        .actions = &.{},
        .goods = &.{},
        .buildings = &.{},
        .technologies = &.{},
        .run_by = &.{},
        .action_acts = &.{},
        .good_acts = &.{},
        .building_acts = &.{},
    };

    pub fn deinit(self: *Catalog) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// The generator that runs verb `ai`, by building index, or null.
    pub fn runBy(self: *const Catalog, ai: usize) ?u16 {
        return self.run_by[ai];
    }

    /// The act verb `ai` opens in.
    pub fn actionAct(self: *const Catalog, ai: usize) u8 {
        return self.action_acts[ai];
    }

    /// The act good `gi` opens in.
    pub fn goodAct(self: *const Catalog, gi: usize) u8 {
        return self.good_acts[gi];
    }

    /// The act building `bi` opens in.
    pub fn buildingAct(self: *const Catalog, bi: usize) u8 {
        return self.building_acts[bi];
    }

    pub fn action(self: *const Catalog, id: []const u8) ?*const Action {
        for (self.actions) |*a| if (std.mem.eql(u8, a.id, id)) return a;
        return null;
    }

    pub fn good(self: *const Catalog, id: []const u8) ?*const Good {
        for (self.goods) |*g| if (std.mem.eql(u8, g.id, id)) return g;
        return null;
    }

    pub fn building(self: *const Catalog, id: []const u8) ?*const Building {
        for (self.buildings) |*b| if (std.mem.eql(u8, b.id, id)) return b;
        return null;
    }

    /// The catalog index of an action — what a `Busy` and the sim's per-agent containers key
    /// on within one load. The id is the identity across loads.
    pub fn actionIndex(self: *const Catalog, id: []const u8) ?u16 {
        for (self.actions, 0..) |a, i| if (std.mem.eql(u8, a.id, id)) return @intCast(i);
        return null;
    }

    pub fn goodIndex(self: *const Catalog, id: []const u8) ?u16 {
        for (self.goods, 0..) |g, i| if (std.mem.eql(u8, g.id, id)) return @intCast(i);
        return null;
    }

    pub fn buildingIndex(self: *const Catalog, id: []const u8) ?u16 {
        for (self.buildings, 0..) |b, i| if (std.mem.eql(u8, b.id, id)) return @intCast(i);
        return null;
    }

    pub fn technology(self: *const Catalog, id: []const u8) ?*const Technology {
        for (self.technologies) |*t| if (std.mem.eql(u8, t.id, id)) return t;
        return null;
    }

    /// The catalog index of a technology — what `comp.Research` keys on within one load.
    pub fn techIndex(self: *const Catalog, id: []const u8) ?u16 {
        for (self.technologies, 0..) |t, i| if (std.mem.eql(u8, t.id, id)) return @intCast(i);
        return null;
    }

    /// The first technology among `r`'s gates, `all` before `any`, or null when it names none.
    pub fn gateTech(self: *const Catalog, r: *const Requires) ?*const Technology {
        for ([_][]const []const u8{ r.all, r.any }) |list| for (list) |id| {
            if (self.technology(id)) |t| return t;
        };
        return null;
    }

    /// The resource an id names, if it names one.
    pub fn resource(id: []const u8) ?Resource {
        return std.meta.stringToEnum(Resource, id);
    }
};

pub const File = enum {
    actions,
    goods,
    buildings,
    technologies,

    pub fn path(self: File) []const u8 {
        return switch (self) {
            .actions => "assets/roster/actions.zon",
            .goods => "assets/roster/goods.zon",
            .buildings => "assets/roster/buildings.zon",
            .technologies => "assets/roster/technologies.zon",
        };
    }
};

/// The files' bytes. `shipped` is the copy compiled into the binary. `buildings` and
/// `technologies` default to no records, so a rig over the actions and goods alone needs
/// nothing more.
pub const Sources = struct {
    actions: [:0]const u8,
    goods: [:0]const u8,
    buildings: [:0]const u8 = ".{}",
    technologies: [:0]const u8 = ".{}",
};

pub const shipped = Sources{
    .actions = @embedFile("actions.zon"),
    .goods = @embedFile("goods.zon"),
    .buildings = @embedFile("buildings.zon"),
    .technologies = @embedFile("technologies.zon"),
};

/// The directory, relative to the working directory, whose files override the shipped copy
/// one by one — under `assets/`, where the game finds its other files.
pub const roster_dir = "assets/roster";

/// The most bytes one roster file may hold.
const max_file_bytes = 4 << 20;

/// Load the roster from `dir`: each file it holds replaces the shipped copy of that file, and
/// each file it lacks falls back to the shipped one. A file that exists but cannot be read
/// fails the load like a parse error, with the reason in `diag`. The bytes read are freed
/// before returning; the catalog owns copies of every string it keeps.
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
                if (diag) |d| d.set(file, null, "cannot read: {s}", .{@errorName(err)});
                return error.Invalid;
            },
        }
    }
    return load(gpa, src, diag);
}

/// Load from `roster_dir` when the working directory has one, else the shipped copy.
pub fn loadData(gpa: Allocator, io: std.Io, diag: ?*Diagnostics) Error!Catalog {
    var dir = std.Io.Dir.cwd().openDir(io, roster_dir, .{}) catch return load(gpa, shipped, diag);
    defer dir.close(io);
    return loadDir(gpa, io, dir, diag);
}

/// The shape and cross-reference rules a loaded roster must satisfy.
pub const Rule = enum {
    /// An id is empty or not `[a-z][a-z0-9_]*`.
    bad_id,
    /// An id is used twice across the verbs, goods, buildings and technologies, or collides
    /// with a resource name.
    duplicate_id,
    /// An effect names a verb that does not exist, or a good's target is neither a verb's id nor
    /// one of the holder's quantities.
    unknown_target,
    /// A gate entry names no good, building, verb or technology.
    unknown_gate,
    /// An item line names no good.
    unknown_item,
    /// A building's `recipes` name no verb, or a verb two generators both run.
    unknown_recipe,
    /// A sector is not a resource name.
    unknown_sector,
    /// A verb's gates lead back to itself through other verbs' gates.
    gate_cycle,
    /// Two buildings claim the same milestone.
    milestone_twice,
    /// A good's effect with no modifier, a modifier on a verb that names no stat, or one on a
    /// quantity that names one.
    bad_modifier,
    /// A negative amount, a non-positive item amount, draw scale, effect scale, decay or wear,
    /// a tile not established at the curtain with no research cost, or a generator's recipe
    /// with no cycle.
    bad_number,
    /// A technology sits on the foundation (ring 0) or shares a coordinate with another.
    bad_coord,
    /// More verbs than `max_actions`, goods than `max_goods`, buildings than `max_buildings` or
    /// technologies than `max_techs`.
    too_many,
};

/// Where a load failed: the file, the rule if validation refused it (null for a parse error),
/// and a human-readable message with the line and column or the offending ids.
pub const Diagnostics = struct {
    file: File = .actions,
    rule: ?Rule = null,
    buf: [768]u8 = undefined,
    len: usize = 0,

    pub fn message(self: *const Diagnostics) []const u8 {
        return self.buf[0..self.len];
    }

    fn set(self: *Diagnostics, file: File, rule: ?Rule, comptime fmt: []const u8, args: anytype) void {
        self.file = file;
        self.rule = rule;
        var w = std.Io.Writer.fixed(&self.buf);
        w.print("{s}: ", .{file.path()}) catch {};
        w.print(fmt, args) catch {};
        self.len = w.buffered().len;
    }
};

pub const Error = error{ OutOfMemory, Invalid };

/// Parse and validate the files. On `error.Invalid` nothing is allocated for the caller and
/// `diag`, if given, says why. The verbs are `actions.zon`'s, then `buildings.zon`'s recipes.
pub fn load(gpa: Allocator, src: Sources, diag: ?*Diagnostics) Error!Catalog {
    var arena = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const own_actions = try parseFile([]const Action, a, .actions, src.actions, diag);
    const goods = try parseGoods(a, src.goods, diag);
    const file = try parseFile(BuildingsFile, a, .buildings, src.buildings, diag);
    const buildings = file.buildings;
    const technologies = try parseFile([]const Technology, a, .technologies, src.technologies, diag);

    const actions = try a.alloc(Action, own_actions.len + file.recipes.len);
    @memcpy(actions[0..own_actions.len], own_actions);
    @memcpy(actions[own_actions.len..], file.recipes);

    var v = Validator{ .actions = actions, .own_actions = own_actions.len, .goods = goods, .buildings = buildings, .technologies = technologies, .diag = diag };
    try v.run();
    const run_by = try a.alloc(?u16, actions.len);
    @memset(run_by, null);
    for (buildings, 0..) |b, bi| for (b.recipes) |id| {
        for (actions, 0..) |rec, ai| if (eql(rec.id, id)) {
            run_by[ai] = @intCast(bi);
        };
    };
    const action_acts = try a.alloc(u8, actions.len);
    const good_acts = try a.alloc(u8, goods.len);
    const building_acts = try a.alloc(u8, buildings.len);
    deriveActs(.{ .actions = actions, .goods = goods, .buildings = buildings, .technologies = technologies, .run_by = run_by, .action_acts = action_acts, .good_acts = good_acts, .building_acts = building_acts });
    return .{
        .arena = arena,
        .actions = actions,
        .goods = goods,
        .buildings = buildings,
        .technologies = technologies,
        .run_by = run_by,
        .action_acts = action_acts,
        .good_acts = good_acts,
        .building_acts = building_acts,
    };
}

/// What `deriveActs` reads and fills.
const Acts = struct {
    actions: []const Action,
    goods: []const Good,
    buildings: []const Building,
    technologies: []const Technology,
    run_by: []const ?u16,
    action_acts: []u8,
    good_acts: []u8,
    building_acts: []u8,

    /// The act a gate naming `id` opens in.
    fn of(self: Acts, id: []const u8) u8 {
        for (self.technologies) |t| if (eql(t.id, id)) return board_act;
        for (self.buildings, 0..) |b, bi| if (eql(b.id, id)) {
            return if (b.milestone) |m| m.next() else self.building_acts[bi];
        };
        for (self.goods, 0..) |g, gi| if (eql(g.id, id)) return self.good_acts[gi];
        for (self.actions, 0..) |rec, ai| if (eql(rec.id, id)) return self.action_acts[ai];
        return 1;
    }

    fn gates(self: Acts, r: Requires) u8 {
        var act: u8 = 1;
        for (r.all) |id| act = @max(act, self.of(id));
        if (r.any.len > 0) {
            var earliest: u8 = std.math.maxInt(u8);
            for (r.any) |id| earliest = @min(earliest, self.of(id));
            act = @max(act, earliest);
        }
        return act;
    }

    /// The earliest act among the verbs that yield good `id`; 1 when nothing makes it.
    fn made(self: Acts, id: []const u8) u8 {
        var act: u8 = std.math.maxInt(u8);
        for (self.actions, 0..) |rec, ai| for (rec.output.items) |it| {
            if (eql(it.id, id)) act = @min(act, self.action_acts[ai]);
        };
        return if (act == std.math.maxInt(u8)) 1 else act;
    }
};

/// The act each verb, building and good opens in. A verb or a building opens where its gates
/// do: `all` asks every entry, so the latest of theirs; `any` asks one, so the earliest. A
/// technology opens on the board (`board_act`); a milestone building opens the act after the
/// one it ends; any other building, good or verb where its own act stands. A record with no
/// gate is Act I's. A good opens with the earliest verb that yields it, or in Act I when nothing
/// does. Acts only rise and are bounded by the last milestone's, so the passes settle.
fn deriveActs(t: Acts) void {
    @memset(t.action_acts, 1);
    @memset(t.good_acts, 1);
    @memset(t.building_acts, 1);
    var changed = true;
    while (changed) {
        changed = false;
        for (t.actions, t.action_acts, t.run_by) |rec, *act, by| {
            // A generator's recipe opens no earlier than the generator that runs it.
            const n = @max(t.gates(rec.input.requires), if (by) |bi| t.building_acts[bi] else 1);
            if (n != act.*) {
                act.* = n;
                changed = true;
            }
        }
        for (t.buildings, t.building_acts) |rec, *act| {
            const n = t.gates(rec.input.requires);
            if (n != act.*) {
                act.* = n;
                changed = true;
            }
        }
        for (t.goods, t.good_acts) |rec, *act| {
            const n = t.made(rec.id);
            if (n != act.*) {
                act.* = n;
                changed = true;
            }
        }
    }
}

/// `a` is the catalog's arena: it owns the parsed records and the parser's diagnostics, so
/// it doubles as the parser's scratch allocator and nothing needs freeing here.
fn parseFile(comptime T: type, a: Allocator, file: File, source: [:0]const u8, diag: ?*Diagnostics) Error!T {
    var zd: std.zon.parse.Diagnostics = undefined;
    return std.zon.parse.fromSlice(T, .{ .gpa = a, .arena = a, .source = source, .diagnostics = &zd }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            if (diag) |d| d.set(file, null, "{f}", .{ZonErrors{ .errors = zd.errors }});
            return error.Invalid;
        },
    };
}

/// `goods.zon` parsed, each effect's target resolved from its node: a string is a verb's id,
/// an enum literal one of `GoodEffect.Target`'s quantities. Whether a verb by that id exists
/// is the validator's question.
fn parseGoods(a: Allocator, source: [:0]const u8, diag: ?*Diagnostics) Error![]const Good {
    const ast = try std.zig.Ast.parse(a, source, .{ .mode = .zon });
    const zoir = try std.zig.ZonGen.generate(a, ast, .{});
    var zd: std.zon.parse.Diagnostics = undefined;
    const src = std.zon.parse.fromZoir([]const Good.Src, .{ .arena = a, .ast = &ast, .zoir = &zoir, .diagnostics = &zd }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => {
            if (diag) |d| d.set(.goods, null, "{f}", .{ZonErrors{ .errors = zd.errors }});
            return error.Invalid;
        },
    };
    const goods = try a.alloc(Good, src.len);
    for (src, goods) |s, *g| {
        inline for (@typeInfo(Good).@"struct".field_names) |name| {
            if (comptime !std.mem.eql(u8, name, "effects")) @field(g, name) = @field(s, name);
        }
        g.effects = if (s.effects) |fx| .{ .target = targetOf(&zoir, fx.target) orelse {
            if (diag) |d| d.set(.goods, .unknown_target, "{s} in '{s}': a verb's id or one of .decays, .vigor_ceiling", .{ @tagName(Rule.unknown_target), s.id });
            return error.Invalid;
        }, .mod = fx.mod } else null;
    }
    return goods;
}

/// The target node names: a string, a verb's id; an enum literal, the quantity of that name.
fn targetOf(zoir: *const std.zig.Zoir, node: std.zig.Zoir.Node.Index) ?GoodEffect.Target {
    switch (node.get(zoir)) {
        .string_literal => |id| return .{ .verb = id },
        .enum_literal => |lit| {
            const name = lit.get(zoir);
            const u = @typeInfo(GoodEffect.Target).@"union";
            inline for (u.field_names, u.field_types) |tag, T| {
                if (T == void and std.mem.eql(u8, tag, name)) return @unionInit(GoodEffect.Target, tag, {});
            }
            return null;
        },
        else => return null,
    }
}

/// The parser's errors as `line:col: error: msg` lines. `Diagnostics.set` already leads with
/// the file's path, so this omits the per-line path `std.zon.parse.Diagnostics.fmt` adds.
const ZonErrors = struct {
    errors: []const std.zon.parse.Diagnostics.Error,

    pub fn format(self: ZonErrors, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.errors) |e| {
            try w.print("{d}:{d}: error: {s}\n", .{ e.loc.line + 1, e.loc.column + 1, e.msg });
            for (e.notes) |n| try w.print("{d}:{d}: note: {s}\n", .{ n.loc.line + 1, n.loc.column + 1, n.msg });
        }
    }
};

const Validator = struct {
    /// Every verb, `actions.zon`'s first: the first `own_actions` are that file's, the rest
    /// `buildings.zon`'s recipes.
    actions: []const Action,
    own_actions: usize,
    goods: []const Good,
    buildings: []const Building,
    technologies: []const Technology,
    diag: ?*Diagnostics,

    fn fail(self: *Validator, file: File, rule: Rule, id: []const u8, subject: []const u8) Error {
        if (self.diag) |d| d.set(file, rule, "{s} in '{s}': '{s}'", .{ @tagName(rule), id, subject });
        return error.Invalid;
    }

    /// The file verb `ai` was authored in.
    fn fileOf(self: *const Validator, ai: usize) File {
        return if (ai < self.own_actions) .actions else .buildings;
    }

    fn run(self: *Validator) Error!void {
        try self.checkCapacity();
        try self.ids();
        for (self.actions, 0..) |a, ai| try self.checkAction(a, self.fileOf(ai));
        for (self.goods) |g| try self.checkGood(g);
        var claimed: [@typeInfo(Milestone).@"enum".field_names.len]bool = @splat(false);
        for (self.buildings, 0..) |b, bi| try self.checkBuilding(b, bi, &claimed);
        for (self.technologies, 0..) |t, ti| try self.checkTech(t, ti);
        var state: [max_actions]u8 = @splat(0);
        for (self.actions, 0..) |a, ai| {
            if (self.cyclic(ai, &state)) return self.fail(self.fileOf(ai), .gate_cycle, a.id, "its own gate");
        }
    }

    /// The caps the sim's bounded containers rely on.
    fn checkCapacity(self: *Validator) Error!void {
        if (self.actions.len > max_actions) return self.fail(self.fileOf(max_actions), .too_many, self.actions[max_actions].id, "actions");
        if (self.goods.len > max_goods) return self.fail(.goods, .too_many, self.goods[max_goods].id, "goods");
        if (self.buildings.len > max_buildings) return self.fail(.buildings, .too_many, self.buildings[max_buildings].id, "buildings");
        if (self.technologies.len > max_techs) return self.fail(.technologies, .too_many, self.technologies[max_techs].id, "technologies");
    }

    /// One id space across the verbs, goods, buildings and technologies, since a gate names
    /// any of them.
    fn ids(self: *Validator) Error!void {
        for (self.actions, 0..) |a, i| {
            const file = self.fileOf(i);
            try self.checkId(file, a.id);
            if (Catalog.resource(a.id) != null) return self.fail(file, .duplicate_id, a.id, "a resource");
            for (self.actions[0..i]) |o| if (eql(a.id, o.id)) return self.fail(file, .duplicate_id, a.id, o.id);
        }
        for (self.goods, 0..) |g, i| {
            try self.checkId(.goods, g.id);
            if (Catalog.resource(g.id) != null) return self.fail(.goods, .duplicate_id, g.id, "a resource");
            for (self.goods[0..i]) |o| if (eql(g.id, o.id)) return self.fail(.goods, .duplicate_id, g.id, o.id);
            for (self.actions) |a| if (eql(g.id, a.id)) return self.fail(.goods, .duplicate_id, g.id, "an action");
        }
        for (self.buildings, 0..) |b, i| {
            try self.checkId(.buildings, b.id);
            if (Catalog.resource(b.id) != null) return self.fail(.buildings, .duplicate_id, b.id, "a resource");
            for (self.buildings[0..i]) |o| if (eql(b.id, o.id)) return self.fail(.buildings, .duplicate_id, b.id, o.id);
            for (self.actions) |a| if (eql(b.id, a.id)) return self.fail(.buildings, .duplicate_id, b.id, "an action");
            for (self.goods) |g| if (eql(b.id, g.id)) return self.fail(.buildings, .duplicate_id, b.id, "a good");
        }
        for (self.technologies, 0..) |t, i| {
            try self.checkId(.technologies, t.id);
            if (Catalog.resource(t.id) != null) return self.fail(.technologies, .duplicate_id, t.id, "a resource");
            for (self.technologies[0..i]) |o| if (eql(t.id, o.id)) return self.fail(.technologies, .duplicate_id, t.id, o.id);
            for (self.actions) |a| if (eql(t.id, a.id)) return self.fail(.technologies, .duplicate_id, t.id, "an action");
            for (self.goods) |g| if (eql(t.id, g.id)) return self.fail(.technologies, .duplicate_id, t.id, "a good");
            for (self.buildings) |b| if (eql(t.id, b.id)) return self.fail(.technologies, .duplicate_id, t.id, "a building");
        }
    }

    fn checkId(self: *Validator, file: File, id: []const u8) Error!void {
        if (id.len == 0 or !std.ascii.isLower(id[0])) return self.fail(file, .bad_id, id, "must start with a lowercase letter");
        for (id) |c| {
            if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_')) return self.fail(file, .bad_id, id, "only [a-z0-9_]");
        }
    }

    /// A record's input: no negative amount, every item line naming a good with a positive
    /// amount, and every gate naming a good, a building, a verb or a technology.
    fn checkInput(self: *Validator, file: File, id: []const u8, in: Input) Error!void {
        const c = in.consumes;
        if (c.energy < 0 or c.hours < 0) return self.fail(file, .bad_number, id, "a negative price");
        for (std.enums.values(Resource)) |res| {
            if (c.get(res) < 0) return self.fail(file, .bad_number, id, @tagName(res));
        }
        for (c.items) |it| {
            if (self.findGood(it.id) == null) return self.fail(file, .unknown_item, id, it.id);
            if (it.n <= 0) return self.fail(file, .bad_number, id, it.id);
        }
        for ([_][]const []const u8{ in.requires.any, in.requires.all }) |list| for (list) |gate| {
            if (self.findAction(gate) == null and self.findGood(gate) == null and self.findBuilding(gate) == null and self.findTech(gate) == null) {
                return self.fail(file, .unknown_gate, id, gate);
            }
        };
    }

    fn checkAction(self: *Validator, a: Action, file: File) Error!void {
        try self.checkInput(file, a.id, a.input);
        for (std.enums.values(Resource)) |res| {
            const d = a.output.get(res) orelse continue;
            if (d.scale() <= 0) return self.fail(file, .bad_number, a.id, @tagName(res));
        }
        for (a.output.items) |it| {
            if (self.findGood(it.id) == null) return self.fail(file, .unknown_item, a.id, it.id);
            if (it.draw.scale() <= 0) return self.fail(file, .bad_number, a.id, it.id);
        }
        if (a.output.vigor < 0) return self.fail(file, .bad_number, a.id, "a negative vigor");
        for (a.sectors) |s| if (Catalog.resource(s) == null) return self.fail(file, .unknown_sector, a.id, s);
    }

    fn checkGood(self: *Validator, g: Good) Error!void {
        for (std.enums.values(Resource)) |res| {
            if (g.get(res) < 0) return self.fail(.goods, .bad_number, g.id, @tagName(res));
        }
        if (g.decay) |d| if (d <= 0) return self.fail(.goods, .bad_number, g.id, "decay must be positive");
        if (g.wear) |d| if (d <= 0) return self.fail(.goods, .bad_number, g.id, "wear must be positive");
        for (g.sectors) |s| if (Catalog.resource(s) == null) return self.fail(.goods, .unknown_sector, g.id, s);
        const fx = g.effects orelse return;
        if (fx.mod.len == 0) return self.fail(.goods, .bad_modifier, g.id, "no modifier");
        const on_verb = switch (fx.target) {
            .verb => |id| blk: {
                if (self.findAction(id) == null) return self.fail(.goods, .unknown_target, g.id, id);
                break :blk true;
            },
            else => false,
        };
        for (fx.mod) |m| {
            if ((m.stat != null) != on_verb) return self.fail(.goods, .bad_modifier, g.id, if (on_verb) "a verb's modifier names its stat" else "a quantity's modifier names no stat");
            if (m.@"type" == .scale and m.value <= 0) return self.fail(.goods, .bad_number, g.id, "a scale must be positive");
        }
    }

    fn checkBuilding(self: *Validator, b: Building, bi: usize, claimed: []bool) Error!void {
        try self.checkInput(.buildings, b.id, b.input);
        // A generator's recipes: verbs that exist, each run by one generator, each with a cycle.
        for (b.recipes) |id| {
            const rec = self.findAction(id) orelse return self.fail(.buildings, .unknown_recipe, b.id, id);
            for (self.buildings[0..bi]) |o| for (o.recipes) |other| {
                if (eql(other, id)) return self.fail(.buildings, .unknown_recipe, b.id, id);
            };
            if (rec.input.consumes.hours <= 0) return self.fail(.buildings, .bad_number, b.id, "a generator's recipe with no cycle");
        }
        for (b.sectors) |s| if (Catalog.resource(s) == null) return self.fail(.buildings, .unknown_sector, b.id, s);
        for (b.effects) |e| try self.checkEffect(.buildings, b.id, e);
        if (b.milestone) |m| {
            const i = @backingInt(m);
            if (claimed[i]) return self.fail(.buildings, .milestone_twice, b.id, @tagName(m));
            claimed[i] = true;
        }
    }

    fn checkEffect(self: *Validator, file: File, id: []const u8, e: Effect) Error!void {
        switch (e) {
            .scale, .add => |tw| {
                if (self.findAction(tw.target) == null) return self.fail(file, .unknown_target, id, tw.target);
                if (e == .scale and tw.by <= 0) return self.fail(file, .bad_number, id, "a scale must be positive");
            },
            .vigor_ceiling => |v| if (v <= 0) return self.fail(file, .bad_number, id, "vigor_ceiling must be positive"),
            .food_quality => {},
            .spoil_scale => |s| if (s <= 0) return self.fail(file, .bad_number, id, "spoil_scale must be positive"),
        }
    }

    /// A tile: off the foundation and on a coordinate of its own, priced in non-negative
    /// amounts — a positive price unless it opens established. Its id is checked with the
    /// others (`ids`).
    fn checkTech(self: *Validator, t: Technology, ti: usize) Error!void {
        for (self.technologies[0..ti]) |o| {
            if (o.coord.q == t.coord.q and o.coord.r == t.coord.r) return self.fail(.technologies, .bad_coord, t.id, o.id);
        }
        if (t.coord.ring() == 0) return self.fail(.technologies, .bad_coord, t.id, "the foundation");
        for (std.enums.values(Resource)) |res| {
            if (t.cost.get(res) < 0) return self.fail(.technologies, .bad_number, t.id, @tagName(res));
        }
        if (t.initial != .researched and t.cost.isEmpty()) return self.fail(.technologies, .bad_number, t.id, "no research cost");
    }

    /// Whether the gates reachable from verb `ai` through the verbs they name come back to a
    /// verb on the path. `state` marks each verb unvisited (0), on the path (1) or done (2).
    fn cyclic(self: *Validator, ai: usize, state: *[max_actions]u8) bool {
        if (state[ai] == 1) return true;
        if (state[ai] == 2) return false;
        state[ai] = 1;
        const r = self.actions[ai].input.requires;
        for ([_][]const []const u8{ r.any, r.all }) |list| for (list) |gate| {
            const next = self.actionIndex(gate) orelse continue;
            if (self.cyclic(next, state)) return true;
        };
        state[ai] = 2;
        return false;
    }

    fn findTech(self: *Validator, id: []const u8) ?*const Technology {
        for (self.technologies) |*t| if (eql(t.id, id)) return t;
        return null;
    }

    fn findAction(self: *Validator, id: []const u8) ?*const Action {
        for (self.actions) |*a| if (eql(a.id, id)) return a;
        return null;
    }

    fn actionIndex(self: *Validator, id: []const u8) ?usize {
        for (self.actions, 0..) |a, i| if (eql(a.id, id)) return i;
        return null;
    }

    fn findGood(self: *Validator, id: []const u8) ?*const Good {
        for (self.goods) |*g| if (eql(g.id, id)) return g;
        return null;
    }

    fn findBuilding(self: *Validator, id: []const u8) ?*const Building {
        for (self.buildings) |*b| if (eql(b.id, id)) return b;
        return null;
    }
};

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

// ============================ Tests =====================================================

const testing = std.testing;

fn loadShipped() !Catalog {
    var d = Diagnostics{};
    return load(testing.allocator, shipped, &d) catch |err| {
        std.debug.print("{s}\n", .{d.message()});
        return err;
    };
}

test "the shipped files load and validate" {
    var cat = try loadShipped();
    defer cat.deinit();
    try testing.expect(cat.actions.len > 0);
    try testing.expect(cat.goods.len > 0);
    try testing.expect(cat.actionIndex("forage") != null);
    try testing.expect(cat.buildingIndex("shelter") != null);
}

test "a record's demands and yields read by resource" {
    var cat = try loadShipped();
    defer cat.deinit();
    const traps = cat.action("check_traps").?;
    try testing.expectEqual(cat.buildingIndex("wire_snares").?, cat.runBy(cat.actionIndex("check_traps").?).?); // the snares run it
    try testing.expect(cat.runBy(cat.actionIndex("forage").?) == null);
    try testing.expectEqual(@as(f32, 0.3), traps.input.consumes.get(.food));
    try testing.expectEqual(@as(f32, 0), traps.input.consumes.get(.biomass));
    try testing.expectEqual(dist.Kind.exponential, traps.output.get(.food).?.kind());
    try testing.expectEqual(@as(f32, 1.5), traps.output.get(.food).?.scale());
    try testing.expect(traps.output.get(.biomass) == null);
    try testing.expectEqualStrings("wire_snares", traps.input.requires.all[0]); // its building, among its gates
    try testing.expectEqual(@as(f32, 120.0), cat.building("shelter").?.input.consumes.biomass);
    try testing.expectEqualStrings("rope_bag", cat.building("shelter").?.input.requires.all[0]);
}

test "a record's act is read off its gates" {
    var cat = try loadShipped();
    defer cat.deinit();
    const act = struct {
        fn verb(c: *const Catalog, id: []const u8) u8 {
            return c.actionAct(c.actionIndex(id).?);
        }
        fn good(c: *const Catalog, id: []const u8) u8 {
            return c.goodAct(c.goodIndex(id).?);
        }
        fn building(c: *const Catalog, id: []const u8) u8 {
            return c.buildingAct(c.buildingIndex(id).?);
        }
    };
    try testing.expectEqual(@as(u8, 1), act.verb(&cat, "forage")); // no gate
    try testing.expectEqual(@as(u8, 1), act.verb(&cat, "go_fish")); // an Act I tool
    try testing.expectEqual(@as(u8, 2), act.verb(&cat, "quarry_stone")); // a technology
    try testing.expectEqual(@as(u8, 1), act.verb(&cat, "burn_charcoal")); // the firepit the shack makes
    try testing.expectEqual(@as(u8, 1), act.building(&cat, "shelter")); // the milestone is Act I's own
    try testing.expectEqual(@as(u8, 2), act.building(&cat, "tool_shop")); // a technology
    try testing.expectEqual(@as(u8, 1), act.good(&cat, "firepit")); // made at the shack
    try testing.expectEqual(@as(u8, 1), act.good(&cat, "spear")); // made by hand
    try testing.expectEqual(@as(u8, 2), act.good(&cat, "glass")); // made behind a technology
}

test "an act takes the latest of all and the earliest of any" {
    var cat = try load(testing.allocator, .{
        .actions =
        \\.{
        \\    .{ .id = "fish", .name = "Fish", .input = .{ .requires = .{ .any = .{ "rod", "weir" } } } },
        \\    .{ .id = "smoke", .name = "Smoke", .input = .{ .requires = .{ .all = .{ "rod", "weir" } } } },
        \\}
        ,
        .goods =
        \\.{ .{ .id = "rod", .name = "Rod" } }
        ,
        .buildings =
        \\.{ .buildings = .{
        \\    .{ .id = "hut", .name = "Hut", .input = .{ .consumes = .{ .hours = 1.0 } }, .milestone = .act_one },
        \\    .{ .id = "weir", .name = "Weir", .input = .{ .requires = .{ .all = .{"hut"} } } },
        \\} }
        ,
    }, null);
    defer cat.deinit();
    try testing.expectEqual(@as(u8, 1), cat.actionAct(cat.actionIndex("fish").?));
    try testing.expectEqual(@as(u8, 2), cat.actionAct(cat.actionIndex("smoke").?));
    try testing.expectEqual(@as(u8, 2), cat.buildingAct(cat.buildingIndex("weir").?));
}

// —— the validator bites ————————————————————————————————————————————————————————————————

const ok_actions =
    \\.{
    \\    .{ .id = "forage", .name = "Forage", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
    \\    .{ .id = "fish", .name = "Fish", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
    \\}
;

const ok_goods =
    \\.{
    \\    .{ .id = "rod", .name = "Rod", .food = 1.0 },
    \\}
;

const ok_buildings =
    \\.{ .buildings = .{
    \\    .{ .id = "hut", .name = "Hut", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0, .biomass = 1.0 } } },
    \\} }
;

fn expectRuleIn(src: Sources, rule: Rule) !void {
    var d = Diagnostics{};
    if (load(testing.allocator, src, &d)) |*cat| {
        var c = cat.*;
        c.deinit();
        return error.ExpectedInvalid;
    } else |err| {
        try testing.expectEqual(Error.Invalid, err);
        try testing.expectEqual(rule, d.rule.?);
        try testing.expect(d.len > 0);
    }
}

fn expectRule(actions_src: [:0]const u8, goods_src: [:0]const u8, rule: Rule) !void {
    return expectRuleIn(.{ .actions = actions_src, .goods = goods_src }, rule);
}

fn expectBuildingRule(buildings_src: [:0]const u8, rule: Rule) !void {
    return expectRuleIn(.{ .actions = ok_actions, .goods = ok_goods, .buildings = buildings_src }, rule);
}

test "the minimal fixture is valid" {
    var cat = try load(testing.allocator, .{ .actions = ok_actions, .goods = ok_goods, .buildings = ok_buildings }, null);
    defer cat.deinit();
}

test "a parse error names the file, the line and the column" {
    var d = Diagnostics{};
    const bad =
        \\.{
        \\    .{ .id = "forage", .nmae = "Forage", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
        \\}
    ;
    try testing.expectError(error.Invalid, load(testing.allocator, .{ .actions = bad, .goods = ok_goods }, &d));
    try testing.expectEqual(File.actions, d.file);
    try testing.expect(d.rule == null);
    try testing.expect(std.mem.startsWith(u8, d.message(), "assets/roster/actions.zon: 2:"));
    // A resource the enum does not name is a parse error too: the fields are the contract.
    try testing.expectError(error.Invalid, load(testing.allocator, .{ .actions =
        \\.{ .{ .id = "forage", .name = "Forage", .input = .{ .consumes = .{ .energy = 1.0, .berries = 1.0 } } } }
    , .goods = ok_goods }, &d));
    try testing.expect(d.rule == null);
    // So is an amount among the gates, or a gate among the costs.
    try testing.expectError(error.Invalid, load(testing.allocator, .{ .actions =
        \\.{ .{ .id = "forage", .name = "Forage", .input = .{ .requires = .{ .biomass = 1.0 } } } }
    , .goods = ok_goods }, &d));
    try testing.expectError(error.Invalid, load(testing.allocator, .{ .actions =
        \\.{ .{ .id = "forage", .name = "Forage", .input = .{ .consumes = .{ .all = .{"rod"} } } } }
    , .goods = ok_goods }, &d));
    // And a building's field on a good: a good is never built.
    try testing.expectError(error.Invalid, load(testing.allocator, .{ .actions = ok_actions, .goods =
        \\.{ .{ .id = "rod", .name = "Rod" } }
    }, &d));
    try testing.expectEqual(File.goods, d.file);
}

test "ids are plain, unique across verbs, goods, buildings and technologies, and never a resource name" {
    try expectRule(
        \\.{ .{ .id = "Forage", .name = "Forage", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } } }
    , ok_goods, .bad_id);
    try expectRule(
        \\.{ .{ .id = "food", .name = "Food", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } } }
    , ok_goods, .duplicate_id);
    try expectRule(ok_actions,
        \\.{ .{ .id = "fish", .name = "Fish" } }
    , .duplicate_id);
    try expectBuildingRule(
        \\.{ .buildings = .{ .{ .id = "rod", .name = "Rod" } } }
    , .duplicate_id);
    // A recipe is a verb, in the one space with the others.
    try expectBuildingRule(
        \\.{ .recipes = .{ .{ .id = "forage", .name = "Forage" } } }
    , .duplicate_id);
    var d = Diagnostics{};
    try testing.expectError(error.Invalid, load(testing.allocator, .{ .actions = ok_actions, .goods = ok_goods, .technologies =
        \\.{ .{ .id = "rod", .name = "Rod", .coord = .{ .q = 1, .r = 0 }, .initial = .researched } }
    }, &d));
    try testing.expectEqual(Rule.duplicate_id, d.rule.?);
}

test "amounts are non-negative and yields positive" {
    try expectRule(
        \\.{ .{ .id = "forage", .name = "Forage", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0, .biomass = -1.0 } } } }
    , ok_goods, .bad_number);
    try expectRule(
        \\.{ .{ .id = "forage", .name = "Forage", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } },
        \\     .output = .{ .food = .{ .poisson = 0.0 } } } }
    , ok_goods, .bad_number);
    try expectRuleIn(.{ .actions = ok_actions, .goods = ok_goods, .buildings =
        \\.{ .buildings = .{ .{ .id = "snare", .name = "Snare", .recipes = .{"traps"} } },
        \\   .recipes = .{ .{ .id = "traps", .name = "Traps", .input = .{ .consumes = .{ .energy = 1.0, .hours = 0.0 } } } } }
    }, .bad_number);
    try expectRule(ok_actions,
        \\.{ .{ .id = "rod", .name = "Rod", .fuel = -1.0 } }
    , .bad_number);
}

test "an item line names a good, in a positive amount" {
    try expectRule(
        \\.{ .{ .id = "carve", .name = "Carve", .input = .{ .consumes = .{ .items = .{ .{ .id = "plank", .n = 1 } } } } } }
    , ok_goods, .unknown_item);
    try expectRule(
        \\.{ .{ .id = "carve", .name = "Carve", .output = .{ .items = .{ .{ .id = "plank", .draw = .{ .fixed = 1.0 } } } } } }
    , ok_goods, .unknown_item);
    try expectRule(
        \\.{ .{ .id = "carve", .name = "Carve", .input = .{ .consumes = .{ .items = .{ .{ .id = "rod", .n = 0 } } } } } }
    , ok_goods, .bad_number);
    var cat = try load(testing.allocator, .{ .actions =
        \\.{ .{ .id = "carve", .name = "Carve", .input = .{ .consumes = .{ .items = .{ .{ .id = "rod", .n = 2 } } } },
        \\     .output = .{ .items = .{ .{ .id = "rod", .draw = .{ .fixed = 1.0 } } } } } }
    , .goods = ok_goods }, null);
    cat.deinit();
}

test "a gate names a good, a building, a verb or a technology, and never loops" {
    try expectRule(
        \\.{ .{ .id = "fish", .name = "Fish", .input = .{ .requires = .{ .any = .{"row"} } } } }
    , ok_goods, .unknown_gate);
    try expectBuildingRule(
        \\.{ .buildings = .{ .{ .id = "gloves", .name = "Gloves", .input = .{ .requires = .{ .all = .{"swim"} } } } } }
    , .unknown_gate);
    var cat = try load(testing.allocator, .{
        .actions =
        \\.{ .{ .id = "fish", .name = "Fish", .input = .{ .requires = .{ .all = .{ "weirs", "hut" } } } } }
        ,
        .goods = ok_goods,
        .buildings = ok_buildings,
        .technologies =
        \\.{ .{ .id = "weirs", .name = "Weirs", .coord = .{ .q = 1, .r = 0 }, .cost = .{ .food = 1.0 } } }
        ,
    }, null);
    cat.deinit();
    try expectRule(
        \\.{
        \\    .{ .id = "fish", .name = "Fish", .input = .{ .requires = .{ .all = .{"row"} } } },
        \\    .{ .id = "row", .name = "Row", .input = .{ .requires = .{ .any = .{ "rod", "fish" } } } },
        \\}
    , ok_goods, .gate_cycle);
    try expectRule(
        \\.{ .{ .id = "fish", .name = "Fish", .input = .{ .requires = .{ .all = .{"fish"} } } } }
    , ok_goods, .gate_cycle);
}

test "effects point at verbs that exist" {
    try expectRule(ok_actions,
        \\.{ .{ .id = "gloves", .name = "Gloves",
        \\     .effects = .{ .target = "fsh", .mod = .{ .{ .stat = .energy, .type = .scale, .value = 0.5 } } } } }
    , .unknown_target);
    try expectRule(ok_actions,
        \\.{ .{ .id = "gloves", .name = "Gloves",
        \\     .effects = .{ .target = .sideways, .mod = .{ .{ .type = .scale, .value = 0.5 } } } } }
    , .unknown_target);
    try expectRule(ok_actions,
        \\.{ .{ .id = "gloves", .name = "Gloves",
        \\     .effects = .{ .target = "fish", .mod = .{ .{ .stat = .output, .type = .scale, .value = 0.0 } } } } }
    , .bad_number);
    try expectRule(ok_actions,
        \\.{ .{ .id = "gloves", .name = "Gloves",
        \\     .effects = .{ .target = "fish", .mod = .{ .{ .type = .scale, .value = 0.5 } } } } }
    , .bad_modifier);
    try expectRule(ok_actions,
        \\.{ .{ .id = "pot", .name = "Pot",
        \\     .effects = .{ .target = .decays, .mod = .{ .{ .stat = .energy, .type = .scale, .value = 0.5 } } } } }
    , .bad_modifier);
    try expectBuildingRule(
        \\.{ .buildings = .{ .{ .id = "bench", .name = "Bench", .input = .{ .consumes = .{ .hours = 1.0 } },
        \\     .effects = .{ .{ .scale = .{ .target = "fsh", .stat = .energy, .by = 0.5 } } } } } }
    , .unknown_target);
}

test "goods and buildings keep their shape" {
    try expectBuildingRule(
        \\.{ .buildings = .{
        \\    .{ .id = "hut", .name = "Hut", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } }, .milestone = .act_one },
        \\    .{ .id = "hall", .name = "Hall", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } }, .milestone = .act_one },
        \\} }
    , .milestone_twice);
    // A recipe sits beside the buildings and is a verb: with no gate it is made by hand, and
    // with its building among its gates it is that building's.
    var cat = try load(testing.allocator, .{ .actions = ok_actions, .goods = ok_goods, .buildings =
        \\.{ .buildings = .{
        \\    .{ .id = "hut", .name = "Hut", .input = .{ .consumes = .{ .hours = 1.0 } } },
        \\}, .recipes = .{
        \\    .{ .id = "whittle", .name = "Whittle", .output = .{ .items = .{ .{ .id = "rod", .draw = .{ .fixed = 1.0 } } } } },
        \\    .{ .id = "mend", .name = "Mend", .input = .{ .requires = .{ .all = .{"hut"} } } },
        \\} }
    }, null);
    defer cat.deinit();
    try testing.expect(!cat.action("whittle").?.input.requires.gated());
    try testing.expectEqualStrings("hut", cat.action("mend").?.input.requires.all[0]);
}

test "a roster over the verb cap is refused" {
    const many = comptime blk: {
        @setEvalBranchQuota(100_000);
        var s: []const u8 = ".{\n    .{ .id = \"fish\", .name = \"Fish\", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },\n";
        for (0..max_actions) |i| {
            s = s ++ std.fmt.comptimePrint("    .{{ .id = \"v{d}\", .name = \"V{d}\", .input = .{{ .consumes = .{{ .energy = 1.0, .hours = 1.0 }} }} }},\n", .{ i, i });
        }
        break :blk std.fmt.comptimePrint("{s}}}", .{s});
    };
    try expectRule(many, ok_goods, .too_many);
}

test "a coordinate's ring is its distance from the foundation" {
    try testing.expectEqual(@as(u32, 0), (Coord{ .q = 0, .r = 0 }).ring());
    try testing.expectEqual(@as(u32, 1), (Coord{ .q = 1, .r = -1 }).ring());
    try testing.expectEqual(@as(u32, 2), (Coord{ .q = -1, .r = -1 }).ring());
    try testing.expectEqual(@as(u32, 4), (Coord{ .q = 4, .r = -4 }).ring());
}
