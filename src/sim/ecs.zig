//! This game's world, the engine's `World` over `components.zig` and `tags.zig`, and the
//! engine's system params bound to it and to `sim.Resources`, so a system
//! spells `Query(.{ comp.Vigor, With(tag.Player) })` and `run(world, &res, metabolize)`. The
//! engine itself is the package `ecs` (`src/ecs/README.md`). `Events` is the engine's event store
//! over `events.zig`, and `EventWriter(T)` / `EventReader(T, id)` are its system params.
//!
//! The plain word reads and the `Mut` form writes, so the form reached for first cannot write.
//! `Query`, `Single` and `MaybeSingle` are over `*const World` and yield `*const T`; `QueryMut`,
//! `SingleMut` and `MaybeSingleMut` are over `*World` and yield `*T`. `Res(.{ Time, Config })`
//! reads groups of `sim.Resources` and `ResMut(.{Time})` writes them: a system lists the groups
//! it reaches rather than taking the whole `*sim.Resources`, so it reaches the renderer, the
//! input or the view only by listing them, and none does (`tools/boundary_check.sh`, tier 8).

const engine = @import("ecs");
const Resources = @import("./res.zig").Resources;
const events = @import("./events.zig");

pub const Entity = engine.Entity;
pub const MAX_ENTITIES = engine.MAX_ENTITIES;
pub const SparseSet = engine.SparseSet;
pub const World = engine.World(@import("./components.zig"), @import("./tags.zig"));
/// Every tag of `tags.zig` by name: how data names a good or a building, the same across a roster
/// reload. `TagType` turns one back into its type.
pub const Tag = World.Tag;
pub const TagType = World.TagType;

pub const With = engine.With;
pub const Without = engine.Without;
pub const Maybe = engine.Maybe;
pub const getMany = engine.getMany;

pub fn Query(comptime params: anytype) type {
    return engine.Query(*const World, params);
}

pub fn Single(comptime params: anytype) type {
    return engine.Single(*const World, params);
}

pub fn MaybeSingle(comptime params: anytype) type {
    return engine.MaybeSingle(*const World, params);
}

pub fn QueryMut(comptime params: anytype) type {
    return engine.Query(*World, params);
}

pub fn SingleMut(comptime params: anytype) type {
    return engine.Single(*World, params);
}

pub fn MaybeSingleMut(comptime params: anytype) type {
    return engine.MaybeSingle(*World, params);
}

/// A system param reading the resource groups it lists: `res.get()` is a tuple of `*const T`.
pub const Res = engine.Res;
/// A system param writing the resource groups it lists: `res.get()` is a tuple of `*T`.
pub const ResMut = engine.ResMut;

/// The event store over `events.zig`, one stored cursor per `ReaderId`.
pub const Events = engine.Events(events, events.ReaderId);

/// A system param appending `T`.
pub fn EventWriter(comptime T: type) type {
    return Events.Writer(T);
}

/// A system param reading `T` with the cursor the store keeps for reader `id`.
pub fn EventReader(comptime T: type, comptime id: events.ReaderId) type {
    return Events.Reader(T, id);
}

pub fn run(world: *World, res: *Resources, comptime sys: anytype) void {
    engine.run(world, res, sys);
}
