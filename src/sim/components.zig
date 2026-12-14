//! Component definitions.
//!
//! WARNING: only `pub const <Name> = struct { ... };` type declarations
//! may live in this file. The ECS world enumerates every public decl
//! here at comptime and generates one SparseSet per type. Any non-type
//! decl (functions, consts, imports of types you don't want registered)
//! will fail compilation.
const roster = @import("./kernel/roster.zig");
const ledger = @import("./rules/ledger.zig");
const Entity = @import("ecs").Entity;

/// Vigor: life as a resource. Goes to zero and you're dead.
pub const Vigor = struct {
    v: f32 = 10,
    max: f32 = 10,
};

/// Points a good to an entity, with its ammount.
pub const Owner = struct {
    holder: Entity,
    amount: f32,
};

/// How much food one unit of a stack counts for: its good's `food`.
/// Unread: a stack carries it from spawn and a save keeps it; ACT1-21 reads it.
pub const Food = struct {
    v: f32,
};

/// How many materials one unit of a stack counts for: its good's `biomass`.
/// Unread: a stack carries it from spawn and a save keeps it; ACT1-21 reads it.
pub const Biomass = struct {
    v: f32,
};

/// How much fiber one unit of a stack counts for: its good's `fiber`.
/// Unread: a stack carries it from spawn and a save keeps it; ACT1-21 reads it.
pub const Fiber = struct {
    v: f32,
};

/// How much fuel one unit of a stack counts for: its good's `fuel`.
/// Unread: a stack carries it from spawn and a save keeps it; ACT1-21 reads it.
pub const Fuel = struct {
    v: f32,
};

/// How much metal one unit of a stack counts for: its good's `metal`.
/// Unread: a stack carries it from spawn and a save keeps it; ACT1-21 reads it.
pub const Metal = struct {
    v: f32,
};

/// How many minerals one unit of a stack counts for: its good's `minerals`.
/// Unread: a stack carries it from spawn and a save keeps it; ACT1-21 reads it.
pub const Minerals = struct {
    v: f32,
};

/// How much coin one unit of a stack counts for: its good's `coin`.
/// Unread: no good sets `.coin`, so nothing writes it either.
pub const Coin = struct {
    v: f32,
};

/// The rate a stack of a consumable decays at while held: its good's `decay`.
/// Unread: a stack carries it from spawn and a save keeps it; DEFER-02 reads it.
pub const Decay = struct {
    rate: f32,
};

/// What one use wears off a stack of a capital good: its good's `wear`.
/// Unread: a stack carries it from spawn and a save keeps it; DEFER-02 reads it.
pub const Wear = struct {
    per_use: f32,
};

/// The act an owned building's completion ended: its definition's `milestone`. The shelter
/// carries Act I's.
pub const Milestone = struct {
    ends: roster.Milestone,
};

pub const WaterC = struct { v: i32 };

/// The recipes an owned building runs on its own, by id: its definition's `generator`.
pub const Generator = struct {
    recipes: []const []const u8,
};

/// Passive progress and mode for the agent's generator recipes, keyed by catalog action index.
/// `mode` defaults to `off`: a recipe accumulates only once the player switches it on. `off`
/// preserves `progress` and consumes nothing, and so does a recipe that is not running.
pub const Generators = struct {
    /// What a generator does with its time (`capital.run_generators`): `on` accumulates and
    /// waits for the player to collect; `auto` accumulates and collects itself whenever the
    /// collection is payable; `off` is paused.
    pub const Mode = enum {
        on,
        auto,
        off,

        /// The mode one toggle moves to: on, auto, off, then on again.
        pub fn next(self: Mode) Mode {
            return switch (self) {
                .on => .auto,
                .auto => .off,
                .off => .on,
            };
        }
    };

    /// The recipe the player attached to each generator, by building index: a verb index, or
    /// null for none. A generator that lists one recipe runs it without one attached; one that
    /// lists several stands empty until the player attaches one (`capital.attachedOf`). Only
    /// the attached recipe runs.
    attached: [roster.max_buildings]?u16 = @splat(null),
    /// Each generator recipe's cycle and mode, by verb index: a recipe is run by one generator,
    /// so its index names that generator's run of it.
    progress: [roster.max_actions]f32 = @splat(0),
    mode: [roster.max_actions]Mode = @splat(.off),
};

/// Where each technology of the authored roster stands for this agent, by catalog index
/// (`roster.zig`). Seeded at the curtain from every record's `initial`; the research board
/// promotes and establishes from there. A recipe that names a `tech` is offered only once
/// it reads `researched` here (`capital.quote`).
pub const Research = struct {
    state: [roster.max_techs]roster.TechState = @splat(.locked),

    /// The board as the act opens: every tile at its authored initial state.
    pub fn entry(cat: *const roster.Catalog) Research {
        var r = Research{};
        for (cat.technologies, 0..) |t, i| r.state[i] = t.initial;
        return r;
    }
};

/// The one act in progress: an agent holds at most one (one body, one act at a time;
/// `actions.begin` refuses while it exists). Costs are paid at start; the yield
/// resolves at *completion* (`systems.resolve_busy` dispatches on `doing`). `quality` is
/// locked at the click — the band the tile advertised is the band the draw uses, even if
/// the metabolism drains the body mid-work. Death mid-task loses the work: the component
/// despawns with the agent, paid and undelivered.
pub const Busy = struct {
    /// The act that occupies the body: a labor verb or a building going up, by its index in the
    /// authored roster (`roster.Catalog`). `systems.resolve_busy` dispatches on the tag.
    pub const Doing = union(enum) {
        labor: u16,
        build: u16,
    };
    doing: Doing,
    /// Total work and what's left of it, in game-seconds at the normal ration's pace (see
    /// `res.hours_to_secs`); `resolve_busy` works it off at the body's pace.
    total: f32,
    remaining: f32,
    /// Labor quality locked at begin (see `actions.yield_factor`).
    quality: f32,
    /// What labor paid at begin, which the finish line names (`actions.workText`); null for a
    /// build, and for labor begun in a save written before it was recorded.
    payment: ?Payment = null,

    /// The energy and the amounts a labor verb paid to begin.
    pub const Payment = struct {
        energy: f32 = 0,
        paid: ledger.Receipt = .{},
    };

    pub fn isLabor(self: Busy, ai: u16) bool {
        return switch (self.doing) {
            .labor => |i| i == ai,
            .build => false,
        };
    }

    pub fn isBuild(self: Busy, gi: u16) bool {
        return switch (self.doing) {
            .build => |i| i == gi,
            .labor => false,
        };
    }
};

/// The continuous eating policy: an agent consumes its own larder every tick, regardless of
/// action (see `systems.metabolize`); what the player controls is the rate. `rate` is a
/// scalar multiplier bounded by the `Config`'s band, `1.0` at normal: it scales `base_rate`
/// continuously (ration = stretch the larder and stay weak, feast = restore fast and burn the
/// stock). `base_rate` is food/day at `rate = 1.0`. The `Config` owns the range/default and the
/// clamp (`Config.clampMetabolism`); this stores the persisted agent-local choice, which
/// begins at the meagerest ration.
pub const Metabolism = struct {
    rate: f32 = 0.5,
    base_rate: f32 = 6.0,
};
