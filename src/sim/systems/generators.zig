//! Generators: an owned building whose `Generator` lists recipes runs one of them on its own,
//! beside whatever work occupies its holder's body. Its state is the generator's, not the
//! recipe's: one `GeneratorRun` on the building holds the recipe attached, the mode and the
//! cycle's progress.
//!
//! The handlers read `ToggleGenerator` (the next mode: on, auto, off, on), `AttachRecipe` (a
//! recipe of the building's list swaps in and the cycle starts again) and `CollectGenerator`
//! (a ready cycle is collected). `generators`, in the acts' `update` sets, matures every running
//! generator that is not `off` by the frame's `dt` and collects each `auto` one that is ready.
//! A refused intent changes nothing and is answered by `Refused`; a collection, the player's or
//! an `auto` one, takes the recipe's energy from the holder's vigor, starts the cycle again and
//! emits `Collected`; it pays none of the recipe's other cost and deposits none of its output
//! (`docs/branch_roadmap.md`, ACT1-21).
//!
//! `quote` is the one answer to where a generator stands; the generator view (`views.generator`)
//! reads it, and the collect handler asks it again at apply time.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const roster = @import("../roster.zig");
const res_mod = @import("../res.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Reason = events.Refused.Reason;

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

pub fn generators_toggle(
    w: *World,
    intents: ecs.EventReader(events.ToggleGenerator, .generators),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (intents.next()) |it| {
        if (toggle(w, it)) |reason| _ = refused.push(.{ .agent = it.agent, .intent = .toggle_generator, .reason = reason });
    }
}

/// Move the agent's generator to its next mode; every mode keeps the progress. `unavailable`,
/// changing nothing, for a building that is not the agent's generator or runs no recipe.
fn toggle(w: *World, it: events.ToggleGenerator) ?Reason {
    const gen = generatorOf(w, it.agent, it.building) orelse return .unavailable;
    const was: comp.GeneratorRun = if (w.get(it.building, comp.GeneratorRun)) |r| r.* else .{};
    _ = running(gen, was) orelse return .unavailable;
    const run = ensure(w, it.building);
    run.mode = run.mode.next();
    return null;
}

pub fn generators_attach(
    w: *World,
    intents: ecs.EventReader(events.AttachRecipe, .generators),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (intents.next()) |it| {
        if (attach(w, it)) |reason| _ = refused.push(.{ .agent = it.agent, .intent = .attach_recipe, .reason = reason });
    }
}

/// Attach the recipe at `it.slot` of the agent's generator. Another recipe than the one running
/// swaps in and starts the cycle again; the mode stays the generator's. The one already running
/// changes nothing. `unavailable`, changing nothing, for a building that is not the agent's
/// generator or a slot its list does not have.
fn attach(w: *World, it: events.AttachRecipe) ?Reason {
    const gen = generatorOf(w, it.agent, it.building) orelse return .unavailable;
    if (it.slot >= gen.v.len) return .unavailable;
    const was: comp.GeneratorRun = if (w.get(it.building, comp.GeneratorRun)) |r| r.* else .{};
    if (running(gen, was) == it.slot) return null;
    const run = ensure(w, it.building);
    run.attached = it.slot;
    run.progress = 0;
    return null;
}

pub fn generators_collect(
    w: *World,
    cat: *const roster.Catalog,
    cfg: *const res_mod.Config,
    sim: *const res_mod.Sim,
    intents: ecs.EventReader(events.CollectGenerator, .generators),
    collected: ecs.EventWriter(events.Collected),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (intents.next()) |it| {
        if (collectIntent(w, cat, cfg, sim.difficulty, it, collected)) |reason| {
            _ = refused.push(.{ .agent = it.agent, .intent = .collect_generator, .reason = reason });
        }
    }
}

/// The player's collection: refuses unless the cycle is ready, then collects it. It never
/// creates or inspects `Busy`, so collecting does not interrupt other work.
fn collectIntent(w: *World, cat: *const roster.Catalog, cfg: *const res_mod.Config, d: res_mod.Difficulty, it: events.CollectGenerator, collected: ecs.EventWriter(events.Collected)) ?Reason {
    _ = generatorOf(w, it.agent, it.building) orelse return .unavailable;
    const q = quote(w, cat, cfg, d, it.building) orelse return .unavailable;
    switch (q.standing) {
        .ready => {},
        .off => return .off,
        .charging => return .not_ready,
        .energy => return .energy,
    }
    collect(w, it.agent, it.building, q, collected);
    return null;
}

/// Accumulate every generator that runs a recipe and is not `off` toward its cycle by this
/// frame's `dt`, then collect each `auto` one that is ready, through the same path a player's
/// collection takes. An `auto` generator its holder cannot pay the energy for keeps its full
/// cycle and is collected on the first frame it can be. The collections run after the query,
/// since a collection writes beyond the iterated storages.
pub fn generators(
    w: *World,
    cat: *const roster.Catalog,
    cfg: *const res_mod.Config,
    sim: *const res_mod.Sim,
    time: *const res_mod.Time,
    collected: ecs.EventWriter(events.Collected),
) void {
    var due: [ecs.MAX_ENTITIES]Entity = undefined;
    var n: usize = 0;
    var q: ecs.Query(.{ Entity, comp.Generator, comp.GeneratorRun }) = .{ .world = w };
    var it = q.iter();
    while (it.next()) |entry| {
        const building: Entity, const gen: *comp.Generator, const run: *comp.GeneratorRun = entry;
        if (run.mode == .off) continue;
        const slot = running(gen, run.*) orelse continue;
        const recipe = roster.find_recipe(cat, gen.v[slot]) orelse continue;
        const total = res_mod.hours_to_secs(recipe.cost.hours, cfg.secs_per_day);
        run.progress = @min(total, run.progress + time.dt);
        if (run.mode == .auto and run.progress >= total) {
            due[n] = building;
            n += 1;
        }
    }
    for (due[0..n]) |building| {
        const gq = quote(w, cat, cfg, sim.difficulty, building) orelse continue;
        if (gq.ready()) collect(w, w.get(building, comp.Owner).?.holder, building, gq, collected);
    }
}

/// Collect one ready cycle, the one path for a player's and an `auto` collection: take the
/// recipe's energy from the holder's vigor, start the cycle again and emit `Collected`.
fn collect(w: *World, holder: Entity, building: Entity, q: Quote, collected: ecs.EventWriter(events.Collected)) void {
    std.debug.assert(q.ready());
    w.get(holder, comp.Vigor).?.v -= q.energy;
    ensure(w, building).progress = 0;
    _ = collected.push(.{ .agent = holder, .building = building, .slot = q.slot });
}

/// `building`'s `Generator` when it is one and `agent` holds it, else null.
fn generatorOf(w: *const World, agent: Entity, building: Entity) ?*const comp.Generator {
    if (building >= ecs.MAX_ENTITIES) return null;
    const owner = w.get(building, comp.Owner) orelse return null;
    if (owner.holder != agent) return null;
    return w.get(building, comp.Generator);
}

/// `building`'s `GeneratorRun`, added fresh when it has none.
fn ensure(w: *World, building: Entity) *comp.GeneratorRun {
    if (w.get(building, comp.GeneratorRun)) |run| return run;
    w.add(building, comp.GeneratorRun{});
    return w.get(building, comp.GeneratorRun).?;
}

// ============================ Tests ==========================================

const testing = std.testing;

/// The catalog the tests run against: a forage verb, a garden bed's one recipe and a shack's two.
const rig_recipes =
    \\.{
    \\    .{ .id = "tend_garden", .name = "Tend garden", .cost = .{ .energy = 2.0, .hours = 24.0 }, .gates = null, .output = .{} },
    \\    .{ .id = "make_sandals", .name = "Make sandals", .cost = .{ .energy = 1.0, .hours = 12.0 }, .gates = null, .output = .{} },
    \\    .{ .id = "make_rope_bag", .name = "Make rope bag", .cost = .{ .energy = 1.0, .hours = 6.0 }, .gates = null, .output = .{} },
    \\}
;

const Rig = struct {
    w: World,
    res: res_mod.Resources,
    agent: Entity = 0,
    /// A generator with one recipe, Tend garden.
    bed: Entity = 0,
    /// A generator with two recipes and none attached.
    shack: Entity = 0,
    /// Someone else's garden bed.
    theirs: Entity = 0,

    fn init(self: *Rig) !void {
        self.w = try World.init(testing.allocator);
        errdefer self.w.deinit();
        self.res = .{ .catalog = roster.Catalog.init(testing.allocator) };
        errdefer self.res.catalog.deinit();
        try self.res.catalog.load_recipes(rig_recipes, null);
        self.res.events.update();
        self.agent = self.w.spawn(.{comp.Vigor{ .v = 10, .max = 10 }});
        const other = self.w.spawn(.{comp.Vigor{ .v = 10, .max = 10 }});
        self.bed = self.w.spawn(.{ comp.Owner{ .holder = self.agent, .amount = 1 }, comp.Generator{ .v = &.{"tend_garden"} } });
        self.shack = self.w.spawn(.{ comp.Owner{ .holder = self.agent, .amount = 1 }, comp.Generator{ .v = &.{ "make_sandals", "make_rope_bag" } } });
        self.theirs = self.w.spawn(.{ comp.Owner{ .holder = other, .amount = 1 }, comp.Generator{ .v = &.{"tend_garden"} } });
    }

    fn deinit(self: *Rig) void {
        self.w.deinit();
        self.res.catalog.deinit();
    }

    /// The garden bed's cycle, in game-seconds.
    fn cycle(self: *const Rig) f32 {
        return res_mod.hours_to_secs(24.0, self.res.config.secs_per_day);
    }

    fn runOf(self: *Rig, building: Entity) *comp.GeneratorRun {
        return self.w.get(building, comp.GeneratorRun).?;
    }

    fn refusal(self: *Rig) ?events.Refused {
        var cursor: u64 = 0;
        return self.res.events.readerAt(events.Refused, &cursor).next();
    }

    fn toggle(self: *Rig, building: Entity) void {
        _ = self.res.events.writer(events.ToggleGenerator).push(.{ .agent = self.agent, .building = building });
        ecs.run(&self.w, &self.res, generators_toggle);
    }

    fn attachSlot(self: *Rig, building: Entity, slot: u8) void {
        _ = self.res.events.writer(events.AttachRecipe).push(.{ .agent = self.agent, .building = building, .slot = slot });
        ecs.run(&self.w, &self.res, generators_attach);
    }

    fn collectNow(self: *Rig, building: Entity) void {
        _ = self.res.events.writer(events.CollectGenerator).push(.{ .agent = self.agent, .building = building });
        ecs.run(&self.w, &self.res, generators_collect);
    }

    fn advance(self: *Rig, dt: f32) void {
        self.res.time.dt = dt;
        ecs.run(&self.w, &self.res, generators);
    }
};

test "a generator with one recipe runs it; one with several stands empty until one is attached" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const cat = &rig.res.catalog;
    const cfg = &rig.res.config;
    const bed = quote(&rig.w, cat, cfg, .temperate, rig.bed).?;
    try testing.expectEqualStrings("tend_garden", bed.recipe.id);
    try testing.expectEqual(Standing.off, bed.standing); // a fresh generator is off
    try testing.expectEqual(rig.cycle(), bed.total);
    try testing.expect(quote(&rig.w, cat, cfg, .temperate, rig.shack) == null);
    try testing.expect(!rig.w.has(rig.bed, comp.GeneratorRun)); // reading adds nothing
}

test "toggle moves the generator through on, auto, off, and refuses one it cannot run" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    for ([_]comp.GeneratorRun.Mode{ .on, .auto, .off, .on }) |want| {
        rig.toggle(rig.bed);
        try testing.expectEqual(want, rig.runOf(rig.bed).mode);
    }
    try testing.expect(rig.refusal() == null);

    rig.toggle(rig.shack); // two recipes, none attached
    try testing.expectEqual(events.Refused{ .agent = rig.agent, .intent = .toggle_generator, .reason = .unavailable }, rig.refusal().?);
    try testing.expect(!rig.w.has(rig.shack, comp.GeneratorRun));
}

test "a generator the agent does not hold refuses every intent and changes nothing" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.toggle(rig.theirs);
    rig.attachSlot(rig.theirs, 0);
    rig.collectNow(rig.theirs);
    try testing.expect(!rig.w.has(rig.theirs, comp.GeneratorRun));
    try testing.expectEqual(@as(usize, 3), rig.res.events.len(events.Refused));
    rig.toggle(rig.agent); // an agent is no generator
    try testing.expectEqual(@as(usize, 4), rig.res.events.len(events.Refused));
}

test "attaching another recipe swaps it in and starts the cycle again; the mode stays" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const cat = &rig.res.catalog;
    rig.attachSlot(rig.shack, 1);
    try testing.expectEqualStrings("make_rope_bag", quote(&rig.w, cat, &rig.res.config, .temperate, rig.shack).?.recipe.id);
    rig.toggle(rig.shack);
    rig.advance(1);
    try testing.expectEqual(@as(f32, 1), rig.runOf(rig.shack).progress);

    rig.attachSlot(rig.shack, 1); // the one running: nothing changes
    try testing.expectEqual(@as(f32, 1), rig.runOf(rig.shack).progress);
    rig.attachSlot(rig.shack, 0); // a swap
    try testing.expectEqual(@as(?u8, 0), rig.runOf(rig.shack).attached);
    try testing.expectEqual(@as(f32, 0), rig.runOf(rig.shack).progress);
    try testing.expectEqual(comp.GeneratorRun.Mode.on, rig.runOf(rig.shack).mode);

    rig.attachSlot(rig.shack, 2); // past the list
    try testing.expectEqual(Reason.unavailable, rig.refusal().?.reason);
    try testing.expectEqual(@as(?u8, 0), rig.runOf(rig.shack).attached);
}

test "the update matures a running generator up to its cycle, and an off one keeps its progress" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.toggle(rig.bed);
    rig.advance(rig.cycle() / 2);
    try testing.expectEqual(Standing.charging, quote(&rig.w, &rig.res.catalog, &rig.res.config, .temperate, rig.bed).?.standing);
    rig.advance(rig.cycle());
    try testing.expectEqual(rig.cycle(), rig.runOf(rig.bed).progress); // capped at the cycle
    try testing.expectEqual(@as(usize, 0), rig.res.events.len(events.Collected)); // `on` waits

    rig.toggle(rig.bed);
    rig.toggle(rig.bed); // off
    rig.runOf(rig.bed).progress = 5;
    rig.advance(10);
    try testing.expectEqual(@as(f32, 5), rig.runOf(rig.bed).progress);
}

test "collect takes the energy, starts the cycle again and emits Collected; refusals change nothing" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.collectNow(rig.bed); // off
    try testing.expectEqual(Reason.off, rig.refusal().?.reason);
    rig.toggle(rig.bed);
    rig.advance(1);
    rig.collectNow(rig.bed); // charging
    try testing.expectEqual(@as(usize, 2), rig.res.events.len(events.Refused));
    try testing.expectEqual(@as(f32, 1), rig.runOf(rig.bed).progress);

    rig.advance(rig.cycle());
    rig.collectNow(rig.bed);
    try testing.expectEqual(@as(f32, 8), rig.w.get(rig.agent, comp.Vigor).?.v); // 2e paid
    try testing.expectEqual(@as(f32, 0), rig.runOf(rig.bed).progress);
    var cursor: u64 = 0;
    try testing.expectEqual(events.Collected{ .agent = rig.agent, .building = rig.bed, .slot = 0 }, rig.res.events.readerAt(events.Collected, &cursor).next().?);
}

test "an auto generator collects itself when ready, and waits while its holder cannot pay the energy" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.toggle(rig.bed);
    rig.toggle(rig.bed); // auto
    rig.w.get(rig.agent, comp.Vigor).?.v = 2; // the energy would take vigor to zero
    rig.advance(rig.cycle());
    try testing.expectEqual(@as(usize, 0), rig.res.events.len(events.Collected));
    try testing.expectEqual(Standing.energy, quote(&rig.w, &rig.res.catalog, &rig.res.config, .temperate, rig.bed).?.standing);

    rig.w.get(rig.agent, comp.Vigor).?.v = 10;
    rig.advance(0);
    try testing.expectEqual(@as(usize, 1), rig.res.events.len(events.Collected));
    try testing.expectEqual(@as(f32, 0), rig.runOf(rig.bed).progress);
    try testing.expectEqual(comp.GeneratorRun.Mode.auto, rig.runOf(rig.bed).mode);
}
