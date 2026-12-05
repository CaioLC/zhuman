//! `migration`: the versioned Act I to II curtain migration. The one place that carries an
//! agent across the act boundary, and the one writer of the Act II balance and research-state
//! components. It is content, not engine: it composes existing ECS operations
//! (`World.add`/`get`/`has`/`remove`) over the components in `components.zig`, the same way
//! `capital.zig` composes build steps.
//!
//! The curtain rules:
//!
//!  1. **Food and Biomass carry unchanged.** Both balances exist in Act I; only Biomass's
//!     display name changes from Materials to Biomass once the stamp is applied.
//!  2. **Open the remaining Act II stocks at zero.** Fiber, Fuel, Metal, and Minerals are added
//!     only when absent, so the first Act II yield has somewhere to land.
//!  3. **Goods/counts/effects are preserved.** Migration touches none of them.
//!  4. **Seed research.** Foraging/Woodcutting begin Researched and the other authored initial
//!     states are copied into one `Research` component when absent.
//!  5. **Run exactly once.** A versioned `Migrated` stamp makes the operation idempotent and is
//!     also the authority used by `actOf` for act-aware display names.
//!
//! Population, capacity and market initialization are not done here: they belong to the Act II
//! population system (which reuses the shelter record's `capacity`) and the market `Encounter`
//! state, so the migration neither invents a second ceiling nor a second market grammar. It
//! owns the balance/research transition and exposes one seam, `population_seeded`, which
//! expresses the "exactly once" guarantee at the version boundary (`docs/roadmap.md`).

const comp = @import("../components.zig");
const capital = @import("../rules/capital.zig");
const roster = @import("./roster.zig");
const effects = @import("../rules/effects.zig");
const world = @import("../ecs.zig");

const World = world.World;
const Entity = world.Entity;

/// The current migration schema version. It is bumped whenever the migration gains a step, so
/// an agent stamped at an older version is carried forward by `migrate_to_act_two` without
/// re-running the steps it already has.
pub const current_version: u32 = 1;

/// The Act II stocks besides Biomass, opened empty at the curtain.
const act_two_stocks = .{ comp.InventoryFiber, comp.InventoryFuel, comp.InventoryMetal, comp.InventoryMinerals };

/// The stand-in Coin purse the curtain opens (`comp.InventoryCoin`).
pub const curtain_coin: f32 = 20;

/// Whether `e` has crossed the curtain: the presence of the `Migrated` stamp.
pub fn is_migrated(w: *const World, e: Entity) bool {
    return w.has(e, comp.Migrated);
}

/// The act whose names should be shown for `e`: the migration stamp lifts the Biomass cover.
pub fn actOf(w: *const World, e: Entity) u8 {
    return if (w.has(e, comp.Migrated)) 2 else 1;
}

/// Carry `e` from Act I to Act II. Idempotent: if the agent carries a `Migrated` stamp at
/// `current_version`, this returns at once having changed nothing, so calling it twice (or on
/// an Act II agent) is safe. On the first call it:
///
///  - carries the existing `InventoryBiomass` balance unchanged (or adds it empty if missing);
///  - opens the other Act II stocks (fiber, fuel, metal, minerals) at zero;
///  - leaves `InventoryFood`, the goods' stacks and `comp.Buildings` untouched, so every good and
///    building, its amount, and what it opens crosses unchanged;
///  - seeds the Act II research board as a single `comp.Research`, seeded by `Research.entry(cat)`
///    from every tile's authored `initial` state (Foraging/Woodcutting Researched, the other four
///    ring-1 tiles Available, the rest Locked) if not already present;
///  - stamps `Migrated{ .version = current_version }`.
///
/// Returns whether it performed the migration (`true` on the first call, `false` when it no-ops).
pub fn migrate_to_act_two(w: *World, e: Entity, cat: *const roster.Catalog) bool {
    // Idempotence gate: already carried to the current version ⇒ nothing owed.
    if (w.get(e, comp.Migrated)) |stamp| {
        if (stamp.version >= current_version) return false;
        // An older stamp is brought forward to current without touching the carried balance;
        // a step authored for a later schema would run here.
        stamp.version = current_version;
        return true;
    }

    // Biomass is an Act I stock. Carry its balance unchanged, adding an empty stock only for an
    // agent that lacks it.
    if (!w.has(e, comp.InventoryBiomass)) w.add(e, comp.InventoryBiomass{});
    // The other Act II stocks open at zero, so the first yield of fiber or metal lands.
    inline for (act_two_stocks) |Stock| {
        if (!w.has(e, Stock)) w.add(e, Stock{});
    }
    // The stand-in Coin purse opens with a little to spend (`docs/roadmap.md`).
    if (!w.has(e, comp.InventoryCoin)) w.add(e, comp.InventoryCoin{ .v = curtain_coin });

    // 4. Goods/counts/effects: nothing to do, because the amounts live on the stacks and
    // `comp.Buildings`, and what they open derives from them. The test asserts the no-op
    // explicitly.

    // 5. Seed the Act II research board. One `comp.Research` carries every tile's state by
    // catalog index, seeded from each tile's authored `initial` (Foraging/Woodcutting
    // Researched, the other four ring-1 tiles Available, the rest Locked; see
    // `assets/roster/technologies.zon`). The `has` guard keeps a re-seed from clobbering a board
    // already written.
    if (!w.has(e, comp.Research)) w.add(e, comp.Research.entry(cat));

    // 6. Stamp the version: the idempotence marker and the save-version boundary.
    w.add(e, comp.Migrated{ .version = current_version });
    return true;
}

/// Whether the one-time Act II population/capacity/market initialization has been accounted
/// for `e`. The shelter built in Act I carries the capacity (its record's `capacity`, summed by
/// `capital.capacity`, the single ceiling); "seeded" means the agent has crossed the curtain,
/// so that initialization is accounted exactly once. It is the one seam for the
/// population/market init, so the "exactly once" guarantee is testable at the version boundary.
pub fn population_seeded(w: *const World, e: Entity) bool {
    return is_migrated(w, e);
}
