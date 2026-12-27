//! Generators: a building an agent holds whose `Generator` lists recipes runs one of them on its
//! own, beside whatever work occupies its holder's body. Its state is the generator's, not the
//! recipe's: one `GeneratorRun` on the building holds the attached recipe, the mode and the
//! cycle's progress. The handlers for `GeneratorToggle`, `GeneratorAttach` and `GeneratorCollect`
//! and the `generators` system that matures and auto-collects live here; reads are in
//! `queries/generators.zig`. A refused event changes nothing.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const roster = @import("../formats/roster.zig");
const res_mod = @import("../res.zig");
const hours_to_secs = @import("../kernel/time.zig").hours_to_secs;
// The reads of `queries/generators.zig`, named one by one, since the module's own name is this
// file's `generators` system.
const Standing = @import("../queries/generators.zig").Standing;
const Quote = @import("../queries/generators.zig").Quote;
const holderOf = @import("../queries/generators.zig").holderOf;
const running = @import("../queries/generators.zig").running;
const quote = @import("../queries/generators.zig").quote;

const World = ecs.World;
const Entity = ecs.Entity;

pub fn generators_toggle(
    w: *World,
    generator_toggles: ecs.EventReader(events.GeneratorToggle, .generators),
) void {
    while (generator_toggles.next()) |it| toggle(w, it);
}

/// Move the agent's generator to its next mode; every mode keeps the progress. Nothing changes
/// for a building that is not the agent's generator or runs no recipe.
fn toggle(w: *World, it: events.GeneratorToggle) void {
    const gen = generatorOf(w, it.agent, it.building) orelse return;
    const was: comp.GeneratorRun = if (w.get(it.building, comp.GeneratorRun)) |r| r.* else .{};
    _ = running(gen, was) orelse return;
    const run = ensure(w, it.building);
    run.mode = run.mode.next();
}

pub fn generators_attach(
    w: *World,
    generator_attaches: ecs.EventReader(events.GeneratorAttach, .generators),
) void {
    while (generator_attaches.next()) |it| attach(w, it);
}

/// Attach the recipe at `it.slot` of the agent's generator. Another recipe than the one running
/// swaps in and starts the cycle again; the mode stays the generator's. The one already running
/// changes nothing, and neither does a building that is not the agent's generator or a slot its
/// list does not have.
fn attach(w: *World, it: events.GeneratorAttach) void {
    const gen = generatorOf(w, it.agent, it.building) orelse return;
    if (it.slot >= gen.v.len) return;
    const was: comp.GeneratorRun = if (w.get(it.building, comp.GeneratorRun)) |r| r.* else .{};
    if (running(gen, was) == it.slot) return;
    const run = ensure(w, it.building);
    run.attached = it.slot;
    run.progress = 0;
}

pub fn generators_collect(
    w: *World,
    res: ecs.Res(.{ roster.Catalog, res_mod.Config, res_mod.Settings }),
    generator_collects: ecs.EventReader(events.GeneratorCollect, .generators),
    collected: ecs.EventWriter(events.GeneratorCollected),
) void {
    const cat: *const roster.Catalog, const cfg: *const res_mod.Config, const settings: *const res_mod.Settings = res.get();
    while (generator_collects.next()) |it| {
        // The player's collection: only a ready cycle of the agent's own generator is collected.
        // It never creates or inspects `Busy`, so collecting does not interrupt other work.
        _ = generatorOf(w, it.agent, it.building) orelse continue;
        const q = quote(w, cat, cfg, settings.difficulty, it.building) orelse continue;
        if (q.ready()) collect(w, it.agent, it.building, q, collected);
    }
}

/// Accumulate every generator an agent holds that runs a recipe and is not `off` toward its
/// cycle by this frame's `dt`, then collect each `auto` one that is ready, through the same path
/// a player's collection takes. An `auto` generator its holder cannot pay the energy for keeps its
/// full cycle and is collected on the first frame it can be. The collections run after the query,
/// since a collection writes beyond the iterated storages.
pub fn generators(
    w: *World,
    res: ecs.Res(.{ roster.Catalog, res_mod.Config, res_mod.Settings, res_mod.Time }),
    collected: ecs.EventWriter(events.GeneratorCollected),
    q: ecs.QueryMut(.{ Entity, comp.Generator, comp.GeneratorRun }),
) void {
    const cat: *const roster.Catalog, const cfg: *const res_mod.Config, const settings: *const res_mod.Settings, const time: *const res_mod.Time = res.get();
    var due: [ecs.MAX_ENTITIES]Entity = undefined;
    var n: usize = 0;
    var it = q.iter();
    while (it.next()) |entry| {
        const building: Entity, const gen: *comp.Generator, const run: *comp.GeneratorRun = entry;
        if (run.mode == .off or holderOf(w, building) == null) continue;
        const slot = running(gen, run.*) orelse continue;
        const recipe = roster.find_recipe(cat, gen.v[slot]) orelse continue;
        const total = hours_to_secs(recipe.cost.hours, cfg.secs_per_day);
        run.progress = @min(total, run.progress + time.dt);
        if (run.mode == .auto and run.progress >= total) {
            due[n] = building;
            n += 1;
        }
    }
    for (due[0..n]) |building| {
        const gq = quote(w, cat, cfg, settings.difficulty, building) orelse continue;
        if (gq.ready()) collect(w, holderOf(w, building).?, building, gq, collected);
    }
}

/// Collect one ready cycle, the one path for a player's and an `auto` collection: take the
/// recipe's energy from the holder's vigor, start the cycle again and emit `GeneratorCollected`.
fn collect(w: *World, holder: Entity, building: Entity, q: Quote, collected: ecs.EventWriter(events.GeneratorCollected)) void {
    std.debug.assert(q.ready());
    w.get(holder, comp.Vigor).?.v -= q.energy;
    ensure(w, building).progress = 0;
    _ = collected.push(.{ .agent = holder, .building = building, .slot = q.slot });
}

/// `building`'s `Generator` when it is one and `agent` holds it (`holderOf`), else null.
fn generatorOf(w: *const World, agent: Entity, building: Entity) ?*const comp.Generator {
    const holder = holderOf(w, building) orelse return null;
    if (holder != agent) return null;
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
const tags = @import("../tags.zig");

/// The shipped catalog, two agents and three buildings spawned from it.
const Rig = struct {
    w: World,
    res: res_mod.Resources,
    agent: Entity = 0,
    /// The agent's farm bed: a generator with one recipe, Tend garden.
    bed: Entity = 0,
    /// The agent's shack: a generator with five recipes and none attached.
    shack: Entity = 0,
    /// Someone else's farm bed.
    theirs: Entity = 0,

    fn init(self: *Rig) !void {
        self.w = try World.init(testing.allocator);
        errdefer self.w.deinit();
        self.res = .{ .catalog = try roster.load(testing.allocator, roster.shipped, null) };
        errdefer self.res.catalog.deinit();
        self.res.events.update();
        const cat = &self.res.catalog;
        self.agent = self.w.spawn(.{ comp.Holdings{}, comp.Vigor{ .v = 10, .max = 10 } });
        const other = self.w.spawn(.{ comp.Holdings{}, comp.Vigor{ .v = 10, .max = 10 } });
        self.bed = roster.spawn_good(&self.w, cat, tags.FarmBed, self.agent, 1).?;
        self.shack = roster.spawn_good(&self.w, cat, tags.Shack, self.agent, 1).?;
        self.theirs = roster.spawn_good(&self.w, cat, tags.FarmBed, other, 1).?;
    }

    fn deinit(self: *Rig) void {
        self.w.deinit();
        self.res.catalog.deinit();
    }

    /// Tend garden, the farm bed's recipe.
    fn garden(self: *const Rig) *const roster.Recipe {
        return roster.find_recipe(&self.res.catalog, "tend_garden").?;
    }

    /// The farm bed's cycle, in game-seconds.
    fn cycle(self: *const Rig) f32 {
        return hours_to_secs(self.garden().cost.hours, self.res.config.secs_per_day);
    }

    fn runOf(self: *Rig, building: Entity) *comp.GeneratorRun {
        return self.w.get(building, comp.GeneratorRun).?;
    }

    fn toggle(self: *Rig, building: Entity) void {
        _ = self.res.events.writer(events.GeneratorToggle).push(.{ .agent = self.agent, .building = building });
        ecs.run(&self.w, &self.res, generators_toggle);
    }

    fn attachSlot(self: *Rig, building: Entity, slot: u8) void {
        _ = self.res.events.writer(events.GeneratorAttach).push(.{ .agent = self.agent, .building = building, .slot = slot });
        ecs.run(&self.w, &self.res, generators_attach);
    }

    fn collectNow(self: *Rig, building: Entity) void {
        _ = self.res.events.writer(events.GeneratorCollect).push(.{ .agent = self.agent, .building = building });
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

    rig.toggle(rig.shack); // five recipes, none attached
    try testing.expect(!rig.w.has(rig.shack, comp.GeneratorRun));
}

test "a generator the agent does not hold refuses every event and changes nothing" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.toggle(rig.theirs);
    rig.attachSlot(rig.theirs, 0);
    rig.collectNow(rig.theirs);
    try testing.expect(!rig.w.has(rig.theirs, comp.GeneratorRun));
    try testing.expectEqual(@as(usize, 0), rig.res.events.len(events.GeneratorCollected));
    rig.toggle(rig.agent); // an agent is no generator
    try testing.expect(!rig.w.has(rig.agent, comp.GeneratorRun));
}

test "a generator spent to zero, or held by no agent, is no one's: it stands nowhere and the update passes it by" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    const cat = &rig.res.catalog;
    rig.toggle(rig.bed); // on
    rig.w.get(rig.bed, comp.Owner).?.amount = 0;
    try testing.expect(holderOf(&rig.w, rig.bed) == null);
    try testing.expect(quote(&rig.w, cat, &rig.res.config, .temperate, rig.bed) == null);
    rig.advance(1);
    try testing.expectEqual(@as(f32, 0), rig.runOf(rig.bed).progress);
    rig.toggle(rig.bed); // no one's: the mode stays
    try testing.expectEqual(comp.GeneratorRun.Mode.on, rig.runOf(rig.bed).mode);

    const body = rig.w.spawn(.{comp.Vigor{}}); // a body without `Holdings` is no agent
    const stray = roster.spawn_good(&rig.w, cat, tags.FarmBed, body, 1).?;
    try testing.expect(holderOf(&rig.w, stray) == null);
    try testing.expectEqual(rig.agent, holderOf(&rig.w, rig.shack).?);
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

    rig.attachSlot(rig.shack, @intCast(rig.w.get(rig.shack, comp.Generator).?.v.len)); // past the list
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
    try testing.expectEqual(@as(usize, 0), rig.res.events.len(events.GeneratorCollected)); // `on` waits

    rig.toggle(rig.bed);
    rig.toggle(rig.bed); // off
    rig.runOf(rig.bed).progress = 5;
    rig.advance(10);
    try testing.expectEqual(@as(f32, 5), rig.runOf(rig.bed).progress);
}

test "collect takes the energy, starts the cycle again and emits GeneratorCollected; refusals change nothing" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.collectNow(rig.bed); // off
    rig.toggle(rig.bed);
    rig.advance(1);
    rig.collectNow(rig.bed); // charging
    try testing.expectEqual(@as(usize, 0), rig.res.events.len(events.GeneratorCollected));
    try testing.expectEqual(@as(f32, 10), rig.w.get(rig.agent, comp.Vigor).?.v); // nothing paid
    try testing.expectEqual(@as(f32, 1), rig.runOf(rig.bed).progress);

    rig.advance(rig.cycle());
    rig.collectNow(rig.bed);
    try testing.expectEqual(10 - rig.garden().cost.energy, rig.w.get(rig.agent, comp.Vigor).?.v); // the energy paid
    try testing.expectEqual(@as(f32, 0), rig.runOf(rig.bed).progress);
    var cursor: u64 = 0;
    try testing.expectEqual(events.GeneratorCollected{ .agent = rig.agent, .building = rig.bed, .slot = 0 }, rig.res.events.readerAt(events.GeneratorCollected, &cursor).next().?);
}

test "an auto generator collects itself when ready, and waits while its holder cannot pay the energy" {
    var rig: Rig = undefined;
    try rig.init();
    defer rig.deinit();
    rig.toggle(rig.bed);
    rig.toggle(rig.bed); // auto
    rig.w.get(rig.agent, comp.Vigor).?.v = rig.garden().cost.energy; // the energy would take vigor to zero
    rig.advance(rig.cycle());
    try testing.expectEqual(@as(usize, 0), rig.res.events.len(events.GeneratorCollected));
    try testing.expectEqual(Standing.energy, quote(&rig.w, &rig.res.catalog, &rig.res.config, .temperate, rig.bed).?.standing);

    rig.w.get(rig.agent, comp.Vigor).?.v = 10;
    rig.advance(0);
    try testing.expectEqual(@as(usize, 1), rig.res.events.len(events.GeneratorCollected));
    try testing.expectEqual(@as(f32, 0), rig.runOf(rig.bed).progress);
    try testing.expectEqual(comp.GeneratorRun.Mode.auto, rig.runOf(rig.bed).mode);
}
