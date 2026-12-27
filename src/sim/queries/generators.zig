//! The reads of the generators (`systems/generators.zig` holds their systems): who holds a
//! generator, what it runs and where its cycle stands. `holderOf` is the agent that holds one,
//! `running` the recipe it runs, and `quote` the one answer to where it stands; the generator's
//! tile reads it, and the collect handler asks it again at apply time.

const ecs = @import("../ecs.zig");
const comp = @import("../components.zig");
const roster = @import("../formats/roster.zig");
const effects = @import("./effects.zig");
const res_mod = @import("../res.zig");
const hours_to_secs = @import("../kernel/time.zig").hours_to_secs;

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

/// The agent that holds generator `building`, or null when it is no generator or no agent holds
/// it: its `Owner`'s holder, when that is an agent (`comp.Holdings`) and the amount is above zero
/// (`stacks.Tally.has`'s rule), since a building spent to zero stays its holder's entity.
pub fn holderOf(w: *const World, building: Entity) ?Entity {
    if (building >= ecs.MAX_ENTITIES or !w.has(building, comp.Generator)) return null;
    const owner = w.get(building, comp.Owner) orelse return null;
    if (owner.amount <= 0 or !w.has(owner.holder, comp.Holdings)) return null;
    return owner.holder;
}

/// The recipe a generator runs, by its place in `gen.v`: the one attached, or its only one.
/// Null for a generator that lists several and has none attached: it stands empty.
pub fn running(gen: *const comp.Generator, run: comp.GeneratorRun) ?u8 {
    if (run.attached) |slot| if (slot < gen.v.len) return slot;
    return if (gen.v.len == 1) 0 else null;
}

/// Where generator `building` stands, or null when no agent holds it (`holderOf`), its holder has
/// no body, it runs no recipe, or it names a recipe the catalog does not have. The cycle and the
/// energy are the recipe's terms at difficulty `d` (`effects.terms`). A generator without a
/// `GeneratorRun` reads as a fresh one: `off`, nothing attached, no progress.
pub fn quote(w: *const World, cat: *const roster.Catalog, cfg: *const res_mod.Config, d: res_mod.Difficulty, building: Entity) ?Quote {
    const holder = holderOf(w, building) orelse return null;
    const gen = w.get(building, comp.Generator).?;
    const vigor = w.get(holder, comp.Vigor) orelse return null;
    const run: comp.GeneratorRun = if (w.get(building, comp.GeneratorRun)) |r| r.* else .{};
    const slot = running(gen, run) orelse return null;
    const recipe = roster.find_recipe(cat, gen.v[slot]) orelse return null;
    const terms = effects.terms(recipe, d);
    const total = hours_to_secs(terms.cost.hours, cfg.secs_per_day);
    var q = Quote{
        .slot = slot,
        .recipe = recipe,
        .standing = .ready,
        .progress = @min(run.progress, total),
        .total = total,
        .energy = terms.cost.energy,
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
