//! The reads of the generators (`systems/generators.zig` holds their systems): what a generator
//! runs and where its cycle stands. `running` is the recipe a generator runs, and `quote` the one
//! answer to where it stands; the generator view (`views.generator`) reads it, and the collect
//! handler asks it again at apply time.

const ecs = @import("../ecs.zig");
const comp = @import("../components.zig");
const roster = @import("../roster.zig");
const res_mod = @import("../res.zig");

const World = ecs.World;
const Entity = ecs.Entity;

/// Where a generator's cycle stands, in precedence order: switched off, still charging, ready
/// but the holder's vigor would not survive the recipe's energy, or ready.
pub const Standing = enum { off, charging, energy, ready };

/// A generator as it stands for its holder right now.
pub const Quote = struct {
    /// The running recipe's place in the building's `Generator.v`.
    slot: u8,
    recipe: *const roster.Recipe,
    standing: Standing,
    /// Game-seconds accumulated toward the cycle, at most `total`.
    progress: f32,
    /// The cycle's length in game-seconds: the recipe's hours.
    total: f32,
    /// What a collection takes from the holder's vigor, at the run's difficulty.
    energy: f32,

    pub fn ready(self: Quote) bool {
        return self.standing == .ready;
    }
};

/// The recipe a generator runs, by its place in `gen.v`: the one attached, or its only one.
/// Null for a generator that lists several and has none attached: it stands empty.
pub fn running(gen: *const comp.Generator, run: comp.GeneratorRun) ?u8 {
    if (run.attached) |slot| if (slot < gen.v.len) return slot;
    return if (gen.v.len == 1) 0 else null;
}

/// Where generator `building` stands, or null when it is no generator, has no holder with a
/// body, runs no recipe, or names a recipe the catalog does not have. A generator without a
/// `GeneratorRun` reads as a fresh one: `off`, nothing attached, no progress.
pub fn quote(w: *const World, cat: *const roster.Catalog, cfg: *const res_mod.Config, d: res_mod.Difficulty, building: Entity) ?Quote {
    if (building >= ecs.MAX_ENTITIES) return null;
    const gen = w.get(building, comp.Generator) orelse return null;
    const owner = w.get(building, comp.Owner) orelse return null;
    const vigor = w.get(owner.holder, comp.Vigor) orelse return null;
    const run: comp.GeneratorRun = if (w.get(building, comp.GeneratorRun)) |r| r.* else .{};
    const slot = running(gen, run) orelse return null;
    const recipe = roster.find_recipe(cat, gen.v[slot]) orelse return null;
    const total = res_mod.hours_to_secs(recipe.cost.hours, cfg.secs_per_day);
    var q = Quote{
        .slot = slot,
        .recipe = recipe,
        .standing = .ready,
        .progress = @min(run.progress, total),
        .total = total,
        .energy = d.costOf(recipe.cost.energy, .tenth),
    };
    if (run.mode == .off) {
        q.standing = .off;
    } else if (q.progress < total) {
        q.standing = .charging;
    } else if (q.energy >= vigor.v) {
        q.standing = .energy;
    }
    return q;
}
