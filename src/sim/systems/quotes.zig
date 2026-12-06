//! The `quotes` system: the one writer of `comp.Quotes`. For every agent it asks the gate rules
//! what each verb, recipe and generator would answer right now (`actions.quote`,
//! `capital.quote`, `capital.generator_quote`) and writes each standing into its slot, so the
//! ACTIONS tile (a verb or a generator), the BUILD row and a decider read the same answer. It runs
//! before `log` in each act's `handle` and `update` sets, after every writer of what a quote
//! reads (the ledger, the goods, the buildings, the busy body, the condition band), so an intent applied while
//! the run is paused shows in the tiles the next frame. Running it again on an unchanged world
//! changes nothing.
//!
//! The handlers do not read the component: `begin` and `collect_generator` ask the rule again at
//! apply time, and the rule is the authority; the component is the tile's answer.

const std = @import("std");
const ecs = @import("../ecs.zig");
const comp = @import("../components.zig");
const res_mod = @import("../res.zig");
const roster = @import("../data/roster.zig");
const actions = @import("../rules/actions.zig");
const capital = @import("../rules/capital.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Catalog = roster.Catalog;
const Quotes = comp.Quotes;

pub fn quotes(
    w: *World,
    cat: *const Catalog,
    cfg: *const res_mod.Config,
    sim: *const res_mod.Sim,
    q: ecs.Query(.{ Entity, comp.Quotes }),
) void {
    var it = q.iter();
    while (it.next()) |entry| fill(w, entry[0], cat, cfg.*, sim.difficulty, entry[1]);
}

/// Write every slot of agent `e`'s quotes at difficulty `d`: the verbs the catalog has, its
/// generator verbs, then its buildings; every slot past the catalog's records is null.
pub fn fill(w: *const World, e: Entity, cat: *const Catalog, cfg: res_mod.Config, d: res_mod.Difficulty, out: *Quotes) void {
    out.* = .{};
    for (0..cat.actions.len) |i| {
        const ai: u16 = @intCast(i);
        const vq = actions.quote(w, e, cat, cfg, d, ai) orelse continue;
        out.verbs[i] = .{
            .standing = vq.standing,
            .short = vq.short,
            .quality = vq.quality,
        };
    }
    for (0..cat.actions.len) |i| {
        const ai: u16 = @intCast(i);
        const gq = capital.generator_quote(w, e, cat, cfg, d, ai) orelse continue;
        out.generators[i] = .{
            .standing = gq.standing,
            .short = gq.short,
            .progress = gq.progress,
            .total = gq.total,
        };
    }
    for (0..cat.buildings.len) |i| {
        const bi: u16 = @intCast(i);
        if (capital.quote(w, e, cat, d, bi)) |bq| out.builds[i] = .{
            .standing = bq.standing,
            .short = bq.short,
            .count = bq.count,
            .reach = bq.reach,
        };
    }
}

// ============================ Tests ==========================================

const testing = std.testing;

fn rig() !res_mod.Resources {
    return .{ .catalog = try roster.load(testing.allocator, roster.shipped, null) };
}

test "quotes answers what the rules answer, slot by slot" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = w.spawn(.{
        comp.Vigor{ .v = 10, .max = 10 },
        comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0 },
        comp.InventoryBiomass{ .v = 0 },
        comp.Buildings{},
        comp.Generators{},
        comp.Granted{},
        comp.Condition{},
        comp.Quotes{},
    });
    const bed = cat.buildingIndex("wire_snares").?;
    const garden = cat.actionIndex("tend_garden").?;
    const fish = cat.actionIndex("fish").?;
    @import("../rules/stacks.zig").set(&w, cat, e, cat.goodIndex("spear").?, 1);
    @import("../rules/stacks.zig").set(&w, cat, e, cat.goodIndex("fish_rod").?, 1); // the rod opens Fish, whose bait is short
    w.get(e, comp.Buildings).?.count[cat.buildingIndex("farm_bed").?] = 1;

    ecs.run(&w, &res, quotes);
    const got = w.get(e, comp.Quotes).?;
    for (0..cat.actions.len) |i| {
        const want = actions.quote(&w, e, cat, res.config, .temperate, @intCast(i));
        try testing.expectEqual(want == null, got.verbs[i] == null);
        if (want) |v| {
            try testing.expectEqual(v.standing, got.verbs[i].?.standing);
            try testing.expectEqual(v.quality, got.verbs[i].?.quality);
        }
        try testing.expectEqual(capital.generator_quote(&w, e, cat, res.config, .temperate, @intCast(i)) == null, got.generators[i] == null);
    }
    for (0..cat.buildings.len) |i| {
        const want = capital.quote(&w, e, cat, .temperate, @intCast(i));
        try testing.expectEqual(want == null, got.builds[i] == null);
        if (want) |b| {
            try testing.expectEqual(b.standing, got.builds[i].?.standing);
            try testing.expectEqual(b.count, got.builds[i].?.count);
            try testing.expectEqual(b.reach, got.builds[i].?.reach);
        }
    }
    for (cat.actions.len..roster.max_actions) |i| try testing.expect(got.verbs[i] == null);

    // The short slot names the resource that is short.
    const fish_q = got.verbs[fish].?;
    try testing.expectEqual(Quotes.VerbStanding.short, fish_q.standing);
    try testing.expectEqual(roster.Resource.biomass, fish_q.short.?);
    const bed_q = got.builds[bed].?;
    try testing.expectEqual(Quotes.BuildStanding.short, bed_q.standing);
    try testing.expectEqual(roster.Resource.biomass, bed_q.short.?);
    try testing.expectEqual(Quotes.GeneratorStanding.charging, got.generators[garden].?.standing);
}

test "quotes is idempotent: a second run on an unchanged world writes the same answers" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const e = w.spawn(.{
        comp.Vigor{ .v = 10, .max = 10 },
        comp.InventoryFood{ .v = 3, .quality = 1, .spoils = 0 },
        comp.InventoryBiomass{ .v = 7 },
        comp.Buildings{},
        comp.Generators{},
        comp.Granted{},
        comp.Condition{},
        comp.Quotes{},
    });
    @import("../rules/stacks.zig").set(&w, &res.catalog, e, res.catalog.goodIndex("hatchet").?, 1);

    ecs.run(&w, &res, quotes);
    const once = w.get(e, comp.Quotes).?.*;
    ecs.run(&w, &res, quotes);
    try testing.expect(std.meta.eql(once, w.get(e, comp.Quotes).?.*));
}

test "Quotes stays small" {
    // The world holds every component's storage for its full `MAX_ENTITIES` capacity, so each
    // byte here is a kilobyte of world; the terms stay out of it (`actions.verbOf`).
    try testing.expect(@sizeOf(comp.Quotes) <= 6144);
}
