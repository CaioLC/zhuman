//! Component definitions.
//!
//! WARNING: only `pub const <Name> = ...;` type declarations that are
//! components may live in this file: a struct, or an enum (`Condition`).
//! The ECS world enumerates every public decl here at comptime and
//! generates one SparseSet per type. Any non-type decl (functions,
//! consts, imports of types you don't want registered) will fail
//! compilation.
const std = @import("std");
const Entity = @import("ecs").Entity;
const Id = @import("./kernel/text.zig").Id;

/// Vigor: life as a resource. Goes to zero and you're dead.
pub const Vigor = struct {
    v: f32 = 10,
    max: f32 = 10,
    /// Vigor drained per day while the body holds no food, at the normal ration: about 2.5 days
    /// from a full tank to death. The drain scales with `Metabolism.rate` (`systems/vigor.zig`),
    /// so a meager ration starves slower than this and a lavish one faster.
    starve_per_day: f32 = 4.0,
};

/// Points a good to an entity, with its ammount.
pub const Owner = struct {
    holder: Entity,
    amount: f32,
};

/// How tired a body is: rested, weary, spent. One vocabulary
/// for the condition word, the vigor chip's tone and the "you feel weak" log line. A derived
/// component: `systems/condition.zig` is its one writer, setting it to what the
/// body's vigor says against its two thresholds and writing
/// `ConditionChanged` when it moves. A run's player carries one from its spawn, and the system
/// gives one to a body that has none.
pub const Condition = enum {
    well,
    weary,
    spent,
};

/// The goods an agent holds: every entity whose `Owner.holder` it is and whose amount is above
/// zero, one per good. A derived component: `systems/holdings.zig` is its one writer, rebuilding it
/// at the start of every tick after it lands the deposits, so every system in a tick reads the same
/// list. An agent carries one from its spawn.
pub const Holdings = struct {
    /// More than the tags there are: an agent holds one entity per good.
    pub const capacity = 128;

    items: [capacity]Entity = undefined,
    len: u8 = 0,

    pub fn slice(self: *const Holdings) []const Entity {
        return self.items[0..self.len];
    }
};

/// How much food one unit of a stack counts for: its good's `food`.
/// Read as a stockpile, its total over a holder's goods (`holdings.total`), and spent in place by a payment (`systems/actions.zig`).
pub const Food = struct {
    v: f32,
};

/// How many materials one unit of a stack counts for: its good's `biomass`.
/// Read as a stockpile, its total over a holder's goods (`holdings.total`), and spent in place by a payment (`systems/actions.zig`).
pub const Biomass = struct {
    v: f32,
};

/// How much fiber one unit of a stack counts for: its good's `fiber`.
/// Read as a stockpile, its total over a holder's goods (`holdings.total`), and spent in place by a payment (`systems/actions.zig`).
pub const Fiber = struct {
    v: f32,
};

/// How much fuel one unit of a stack counts for: its good's `fuel`.
/// Read as a stockpile, its total over a holder's goods (`holdings.total`), and spent in place by a payment (`systems/actions.zig`).
pub const Fuel = struct {
    v: f32,
};

/// How much metal one unit of a stack counts for: its good's `metal`.
/// Read as a stockpile, its total over a holder's goods (`holdings.total`), and spent in place by a payment (`systems/actions.zig`).
pub const Metal = struct {
    v: f32,
};

/// How many minerals one unit of a stack counts for: its good's `minerals`.
/// Read as a stockpile, its total over a holder's goods (`holdings.total`), and spent in place by a payment (`systems/actions.zig`).
pub const Minerals = struct {
    v: f32,
};

/// How much coin one unit of a stack counts for: its good's `coin`.
/// Unread: no good sets `.coin`, so nothing writes it either.
pub const Coin = struct {
    v: f32,
};

/// The share of a held stack that decays per in-game day: its good's `decay`. The `decay` system
/// takes it (`systems/decay.zig`), and a payment and a body's eating spend the soonest-spoiling
/// good first by it.
pub const Decay = struct {
    v: f32,
};

/// What one use wears off a stack of a capital good: its good's `wear`.
/// Unread: a stack carries it from spawn and a save keeps it; DEFER-02 reads it.
pub const Wear = struct {
    v: f32,
};

/// The act an owned building's completion ended: its definition's `milestone`. The shelter
/// carries Act I's.
pub const Milestone = struct {
    v: Act,

    /// An act of the game, in order: what a building's completion ends, and what a definition or a
    /// recipe opens in (`roster.Catalog.derive`).
    pub const Act = enum { act_one, act_two, act_three };
};

pub const WaterC = struct { v: i32 };

/// The recipes an owned building runs on its own, by id: its definition's `generator`.
pub const Generator = struct {
    v: []const []const u8,

    /// The recipe the generator runs, by its place in `v`: the one attached in `run`, or its
    /// only one. Null for a generator that lists several and has none attached: it stands empty.
    pub fn running(self: *const Generator, run: GeneratorRun) ?u8 {
        if (run.attached) |slot| if (slot < self.v.len) return slot;
        return if (self.v.len == 1) 0 else null;
    }
};

/// How an owned building that carries `Generator` runs: the recipe attached, the mode and the
/// cycle's progress, one of each, so the state belongs to the generator and not to a recipe.
/// A generator without one is `off`, with nothing attached and no progress; the first toggle or
/// attach adds it (`systems/generators.zig`).
pub const GeneratorRun = struct {
    /// What the generator does with its time: `on` accumulates and waits for the player to
    /// collect; `auto` accumulates and collects itself whenever it can; `off` is paused and keeps
    /// its progress.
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

    /// The recipe the player attached, by its place in the building's `Generator.v`, or null
    /// for none. A generator that lists one recipe runs it without one attached; one that lists
    /// several stands empty until the player attaches one. Attaching another recipe swaps it in
    /// and starts the cycle again.
    attached: ?u8 = null,
    mode: Mode = .off,
    /// Game-seconds accumulated toward the running recipe's cycle.
    progress: f32 = 0,
};

/// The one act in progress: an agent holds at most one (one body, one act at a time;
/// `actions.begin` refuses while it exists). Costs are paid at start, and `ActionBegun` says what
/// was paid; the yield resolves at *completion* (`actions.resolve_busy` dispatches on `doing`).
/// Death mid-task loses the work: the component despawns with the agent, paid and undelivered.
pub const Busy = struct {
    /// The act that occupies the body: a labor verb or a building going up, by its recipe's id,
    /// held inline so it outlasts a roster reload. `actions.resolve_busy` dispatches on the tag.
    pub const Doing = union(enum) {
        labor: Id,
        build: Id,
    };
    doing: Doing,
    /// Total work and what's left of it, in game-seconds at the normal ration's pace (see
    /// `kernel/time.zig`'s `hours_to_secs`); `resolve_busy` works it off at the body's pace.
    total: f32,
    remaining: f32,

    /// Whether the body is at labor on recipe `id`.
    pub fn isLabor(self: Busy, id: []const u8) bool {
        return switch (self.doing) {
            .labor => |r| r.is(id),
            .build => false,
        };
    }

    /// Whether the body is raising a building with recipe `id`.
    pub fn isBuild(self: Busy, id: []const u8) bool {
        return switch (self.doing) {
            .build => |r| r.is(id),
            .labor => false,
        };
    }
};

/// The continuous eating policy: an agent eats the food it holds every tick, regardless of
/// action (see `systems/vigor.zig`); what the player controls is the rate. `rate` is a
/// scalar multiplier kept in the band `[rate_min, rate_max]` (`clamp`), `1.0` at normal: it
/// scales `base_rate` continuously (ration = stretch the food and stay weak, feast = restore
/// fast and burn the stock). `base_rate` is food/day at `rate = 1.0`. This stores the persisted
/// agent-local choice, which begins at the meagerest ration; the band and what a ration does to
/// a body (`regen`, `pace`) are declared here too, the same for every body.
pub const Metabolism = struct {
    rate: f32 = 0.5,
    base_rate: f32 = 6.0,

    /// The band a ration is kept in. Normal is `1.0`; ration and feast are points inside it, and
    /// the top is a feast far beyond what a lone actor's labor can feed. A body begins at the
    /// bottom (`rate`'s default): a run begins poor, and the normal ration is something to work
    /// up to.
    pub const rate_min: f32 = 0.5;
    pub const rate_max: f32 = 5.0;
    /// Vigor regained per day at full speed, the limit the body approaches however much it
    /// eats (`regen`).
    pub const regen_full_per_day: f32 = 10.0;
    /// The share of full speed the normal ration regains. It sets the curve: every further
    /// normal ration closes the same share of what is left, so returns to eating diminish.
    pub const regen_at_normal: f32 = 0.8;

    /// Clamp a ration into `[rate_min, rate_max]`: the one place a rate is made legal, used by
    /// the `ration` system and by any reader that projects with a rate.
    pub fn clamp(rate: f32) f32 {
        return std.math.clamp(rate, rate_min, rate_max);
    }

    /// Vigor regained per day while the food it holds feeds an agent eating at `rate`:
    /// `full × (1 − (1 − at_normal)^rate)`. Saturating, so each further unit of food restores
    /// less than the one before: at the shipped 0.8, half the normal ration regains 55% of full
    /// speed and twice it 96%. The `vigor` system applies it and the pages' `outlook` projects
    /// with it.
    pub fn regen(rate: f32) f32 {
        return regen_full_per_day * (1.0 - std.math.pow(f32, 1.0 - regen_at_normal, clamp(rate)));
    }

    /// How fast a body works at `rate`, as a share of the pace the normal ration keeps: the
    /// recovery curve again (`regen`), so the ration that restores a body faster also moves its
    /// hands faster, by ever less. `1.0` at normal; a body eating the meagerest ration and an
    /// unfed one both work at the slowest pace, the meagerest ration's. `resolve_busy` advances
    /// labor and builds by it and `outlook` publishes it; a generator's cycle is not the body's
    /// work and keeps its clock.
    pub fn pace(rate: f32, fed: bool) f32 {
        const slowest = regen(rate_min);
        const now = if (fed) @max(regen(rate), slowest) else slowest;
        return now / (regen_full_per_day * regen_at_normal);
    }
};
