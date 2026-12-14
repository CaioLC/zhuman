//! The roster reload: the listener of `RosterChanged`, which the host writes when its watch
//! (`kernel/reload.zig`) sees an `assets/roster/` file appear, change or go away. It re-reads the
//! directory, each file it holds overriding the shipped copy (`roster_files.loadData`). A load that
//! fails — a parse error, a broken reference, an unreadable file — keeps the catalog in place and
//! logs why, to the console in full and to the event log in one line; a load that succeeds says
//! so in the event log.
//!
//! A load that succeeds is swapped in. Everything kept by catalog index is carried to the new
//! indices by id: each agent's goods, buildings, generator progress/modes and research, the
//! work in progress, the reach seen-set and the Act I offers.
//! A record the new files no longer hold takes its count, its research state and any work on
//! it with it. Then every agent resettles its body and larder against the new records. The
//! reload opens every state's `handle` set, before any other system reads the catalog and before
//! the page build, so nothing still reads the old records when they are freed: the text caches,
//! the semantic snapshot and the event log copy their strings, and a node tree lives one frame.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../kernel/roster.zig");
const roster_files = @import("../kernel/roster_files.zig");
const capital = @import("../rules/capital.zig");
const nb = @import("../rules/neighbours.zig");
const ecs = @import("../ecs.zig");
const world = @import("../ecs.zig");
const events = @import("../events.zig");
const res_mod = @import("../res.zig");

const World = world.World;
const Entity = world.Entity;
const Resources = res_mod.Resources;
const Catalog = roster.Catalog;

/// Once a `RosterChanged` arrived, however many did: re-read `assets/roster/` (the shipped
/// files where it has none) and swap the result in, or keep the catalog and log why. Nothing
/// reloads without the host's I/O (`Resources.io`).
pub fn reload(w: *World, res: *Resources, changed: ecs.EventReader(events.RosterChanged, .reload)) void {
    var any = false;
    while (changed.next()) |_| any = true;
    if (!any) return;
    const io = res.io orelse return;
    var diag = roster_files.Diagnostics{};
    const next = roster_files.loadData(res.catalog.arena.child_allocator, io, &diag) catch |err| return refuse(res, err, &diag);
    swap(res, w, next);
    res.sim.log.push(.dim, "The roster reloaded from assets/roster/.");
}

/// `reload` from a given directory.
pub fn reloadDir(io: std.Io, res: *Resources, w: *World, dir: std.Io.Dir) void {
    var diag = roster_files.Diagnostics{};
    const next = roster_files.loadDir(res.catalog.arena.child_allocator, io, dir, &diag) catch |err| return refuse(res, err, &diag);
    swap(res, w, next);
    res.sim.log.push(.dim, "The roster reloaded from assets/roster/.");
}

fn refuse(res: *Resources, err: roster_files.Error, diag: *const roster_files.Diagnostics) void {
    switch (err) {
        error.OutOfMemory => std.log.warn("roster reload: out of memory", .{}),
        error.Invalid => std.log.warn("roster reload: {s}: {s}", .{ diag.file.path(), diag.message() }),
    }
    var buf: [96]u8 = undefined;
    const msg = std.mem.print(&buf, "The roster did not load ({s}); the old roster stays.", .{diag.file.path()}) catch
        "The roster did not load; the old roster stays.";
    res.sim.log.push(.danger, msg);
}

/// Install `next` as the catalog, carrying every index-keyed state to it by id, resettling
/// every agent, and freeing the catalog it replaces.
pub fn swap(res: *Resources, w: *World, next: Catalog) void {
    var old = res.catalog;
    res.catalog = next;
    const cat = &res.catalog;

    // Goods: each stack follows its good's id, and a stack of a good the files drop is gone.
    {
        var gone: [world.MAX_ENTITIES]Entity = undefined;
        var n: usize = 0;
        var q: ecs.Query(.{ Entity, comp.Stack }) = .{ .world = w };
        var it = q.iter();
        while (it.next()) |entry| {
            const e: Entity, const s: *comp.Stack = entry;
            if (cat.goodIndex(old.goods[s.good].id)) |ni| s.good = ni else {
                gone[n] = e;
                n += 1;
            }
        }
        for (gone[0..n]) |e| w.despawn(e);
    }

    // Buildings: each count follows its id.
    {
        var q: ecs.Query(.{comp.Buildings}) = .{ .world = w };
        var it = q.iter();
        while (it.next()) |entry| {
            const buildings: *comp.Buildings = entry;
            const was = buildings.*;
            buildings.* = .{};
            for (old.buildings, 0..) |b, bi| {
                if (was.count[bi] == 0) continue;
                if (cat.buildingIndex(b.id)) |ni| buildings.count[ni] = was.count[bi];
            }
        }
    }

    // Generator progress and modes follow the recipe's id, whether or not it runs; an
    // attachment follows its generator's id and its recipe's, while the new files still have the
    // generator run that recipe.
    {
        var q: ecs.Query(.{comp.Generators}) = .{ .world = w };
        var it = q.iter();
        while (it.next()) |entry| {
            const generators: *comp.Generators = entry;
            const was = generators.*;
            generators.* = .{};
            for (old.actions, 0..) |a, ai| {
                if (cat.actionIndex(a.id)) |ni| {
                    generators.progress[ni] = was.progress[ai];
                    generators.mode[ni] = was.mode[ai];
                }
            }
            for (old.buildings, 0..) |b, bi| {
                const ai = was.attached[bi] orelse continue;
                const nbi = cat.buildingIndex(b.id) orelse continue;
                const ni = cat.actionIndex(old.actions[ai].id) orelse continue;
                if (cat.runBy(ni) == nbi) generators.attached[nbi] = ni;
            }
        }
    }

    // Research: each tile's state follows its id; a tile new to the files opens at its entry
    // state.
    {
        var q: ecs.Query(.{comp.Research}) = .{ .world = w };
        var it = q.iter();
        while (it.next()) |entry| {
            const research: *comp.Research = entry;
            const was = research.*;
            research.* = comp.Research.entry(cat);
            for (old.technologies, 0..) |t, ti| {
                if (cat.techIndex(t.id)) |ni| research.state[ni] = was.state[ti];
            }
        }
    }

    // Work in progress: the verb or building follows its id; work on a record that is gone stops.
    {
        var gone: [world.MAX_ENTITIES]Entity = undefined;
        var n: usize = 0;
        var q: ecs.Query(.{ Entity, comp.Busy }) = .{ .world = w };
        var it = q.iter();
        while (it.next()) |entry| {
            const e: Entity, const busy: *comp.Busy = entry;
            const moved: ?comp.Busy.Doing = switch (busy.doing) {
                .labor => |ai| if (cat.actionIndex(old.actions[ai].id)) |ni| .{ .labor = ni } else null,
                .build => |bi| if (cat.buildingIndex(old.buildings[bi].id)) |ni| .{ .build = ni } else null,
            };
            if (moved) |d| busy.doing = d else {
                gone[n] = e;
                n += 1;
            }
        }
        for (gone[0..n]) |e| {
            w.remove(e, comp.Busy);
            res.sim.log.push(.warn, "The work in progress is gone from the roster.");
        }
    }

    // The reach seen-set follows its ids.
    {
        var seen: [roster.max_buildings]bool = @splat(false);
        for (old.buildings, 0..) |b, bi| {
            if (!res.sim.reach_seen[bi]) continue;
            if (cat.buildingIndex(b.id)) |ni| seen[ni] = true;
        }
        res.sim.reach_seen = seen;
    }

    // The Act I offers follow their good's id; an offer of a good the files drop is gone.
    {
        const offers = &res.sim.neighbours.act_one;
        var moved: @TypeOf(offers.qty) = @splat(0);
        moved[0] = offers.qty[0];
        moved[1] = offers.qty[1];
        for (old.goods, 0..) |g, gi| {
            const q = offers.qty[(@as(nb.Holding, .{ .good = @intCast(gi) })).key()];
            if (q == 0) continue;
            if (cat.goodIndex(g.id)) |ni| moved[(@as(nb.Holding, .{ .good = ni })).key()] = q;
        }
        offers.qty = moved;
    }

    // Every agent's body and larder against the new records.
    {
        var q: ecs.Query(.{ Entity, comp.Granted }) = .{ .world = w };
        var it = q.iter();
        while (it.next()) |entry| capital.settle(w, entry[0], cat);
    }

    old.deinit();
}

// ============================ Tests =====================================================

const testing = std.testing;

const actions_a =
    \\.{
    \\    .{ .id = "forage", .name = "Forage", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
    \\    .{ .id = "fish", .name = "Fish", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
    \\}
;
/// The verbs of `actions_a` without Forage.
const actions_fish =
    \\.{ .{ .id = "fish", .name = "Fish", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } } }
;
const goods_a =
    \\.{
    \\    .{ .id = "rod", .name = "Rod", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
    \\    .{ .id = "bed", .name = "Bed", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } }, .effects = .{ .{ .vigor_ceiling = 2.0 } } },
    \\    .{ .id = "hut", .name = "Hut", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
    \\}
;
const techs_a =
    \\.{
    \\    .{ .id = "kilns", .name = "Kilns", .coord = .{ .q = 1, .r = 0 }, .cost = .{ .food = 1.0 }, .initial = .available },
    \\    .{ .id = "wells", .name = "Wells", .coord = .{ .q = 0, .r = 1 }, .cost = .{ .food = 1.0 }, .initial = .available },
    \\}
;

/// The same roster reordered, with a verb, a good and a tile added at the front.
const actions_b =
    \\.{
    \\    .{ .id = "hunt", .name = "Hunt", .input = .{ .consumes = .{ .energy = 2.0, .hours = 2.0 } } },
    \\    .{ .id = "fish", .name = "Fish", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
    \\    .{ .id = "forage", .name = "Forage", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
    \\}
;
const goods_b =
    \\.{
    \\    .{ .id = "net", .name = "Net", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
    \\    .{ .id = "hut", .name = "Hut", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
    \\    .{ .id = "bed", .name = "Bed", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } }, .effects = .{ .{ .vigor_ceiling = 2.0 } } },
    \\    .{ .id = "rod", .name = "Rod", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } },
    \\}
;
const techs_b =
    \\.{
    \\    .{ .id = "mills", .name = "Mills", .coord = .{ .q = -1, .r = 0 }, .cost = .{ .food = 1.0 }, .initial = .locked },
    \\    .{ .id = "wells", .name = "Wells", .coord = .{ .q = 0, .r = 1 }, .cost = .{ .food = 1.0 }, .initial = .available },
    \\    .{ .id = "kilns", .name = "Kilns", .coord = .{ .q = 1, .r = 0 }, .cost = .{ .food = 1.0 }, .initial = .available },
    \\}
;

fn rig(src: roster_files.Sources) !Resources {
    return .{ .catalog = try roster_files.load(testing.allocator, src, null) };
}

fn agent(w: *World) Entity {
    return w.spawn(.{ comp.Vigor{ .v = 10, .max = 10 }, comp.InventoryFood{}, comp.Buildings{}, comp.Granted{} });
}

test "a swap carries goods, generator state, research, work, the reach seen-set and the Act I offers to the new indices by id" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig(.{ .recipes = actions_a, .goods = goods_a, .technologies = techs_a });
    defer res.catalog.deinit();
    const e = agent(&w);
    const a = &res.catalog;
    @import("../rules/stacks.zig").set(&w, a, e, a.goodIndex("rod").?, 2);
    @import("../rules/stacks.zig").set(&w, a, e, a.goodIndex("bed").?, 1);
    capital.settle(&w, e, a);
    try testing.expectEqual(@as(f32, 12), w.get(e, comp.Vigor).?.max);
    var research = comp.Research.entry(a);
    research.state[a.techIndex("wells").?] = .researched;
    w.add(e, research);
    w.add(e, comp.Busy{ .doing = .{ .labor = a.actionIndex("fish").? }, .total = 1, .remaining = 1, .quality = 1 });
    var gens = comp.Generators{};
    gens.progress[a.actionIndex("fish").?] = 2.5;
    gens.mode[a.actionIndex("forage").?] = .auto;
    w.add(e, gens);
    res.sim.reach_seen[a.goodIndex("hut").?] = true;
    _ = res.sim.neighbours.act_one.post(.{ .good = a.goodIndex("rod").? }, 1, 1);

    swap(&res, &w, try roster_files.load(testing.allocator, .{ .recipes = actions_b, .goods = goods_b, .technologies = techs_b }, null));
    const b = &res.catalog;
    const goods = @import("../rules/stacks.zig").of(&w, e);
    try testing.expectEqual(@as(f32, 2), goods.amount[b.goodIndex("rod").?]);
    try testing.expectEqual(@as(f32, 1), goods.amount[b.goodIndex("bed").?]);
    try testing.expectEqual(@as(f32, 0), goods.amount[b.goodIndex("net").?]);
    try testing.expectEqual(@as(f32, 12), w.get(e, comp.Vigor).?.max); // the bed still counts once
    const r = w.get(e, comp.Research).?;
    try testing.expectEqual(roster.TechState.researched, r.state[b.techIndex("wells").?]);
    try testing.expectEqual(roster.TechState.available, r.state[b.techIndex("kilns").?]);
    try testing.expectEqual(roster.TechState.locked, r.state[b.techIndex("mills").?]); // new: entry state
    try testing.expect(w.get(e, comp.Busy).?.isLabor(b.actionIndex("fish").?));
    const carried = w.get(e, comp.Generators).?;
    try testing.expectEqual(@as(f32, 2.5), carried.progress[b.actionIndex("fish").?]); // index 1 there, 1 here
    try testing.expectEqual(comp.Generators.Mode.auto, carried.mode[b.actionIndex("forage").?]); // index 0 there, 2 here
    try testing.expectEqual(comp.Generators.Mode.off, carried.mode[0]);
    try testing.expect(res.sim.reach_seen[b.goodIndex("hut").?]);
    try testing.expect(!res.sim.reach_seen[b.goodIndex("net").?]);
    try testing.expectEqual(@as(u16, 1), res.sim.neighbours.act_one.of(.{ .good = b.goodIndex("rod").? })); // index 0 there, 3 here
    try testing.expectEqual(@as(u32, 1), res.sim.neighbours.act_one.count());
}

test "a record the new files drop takes its count and its work with it" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig(.{ .recipes = actions_a, .goods = goods_a, .technologies = techs_a });
    defer res.catalog.deinit();
    const e = agent(&w);
    const a = &res.catalog;
    @import("../rules/stacks.zig").set(&w, a, e, a.goodIndex("bed").?, 1);
    capital.settle(&w, e, a);
    w.add(e, comp.Busy{ .doing = .{ .build = a.goodIndex("bed").? }, .total = 1, .remaining = 1, .quality = 1 });

    // The bed is gone from the new goods, and Forage from the new verbs.
    swap(&res, &w, try roster_files.load(testing.allocator, .{ .recipes = actions_fish, .goods =
        \\.{ .{ .id = "rod", .name = "Rod", .input = .{ .consumes = .{ .energy = 1.0, .hours = 1.0 } } } }
    , .technologies = techs_a }, null));
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.max); // its ceiling went with it
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
}

test "a bad file keeps the catalog and logs why" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig(.{ .recipes = actions_a, .goods = goods_a, .technologies = techs_a });
    defer res.catalog.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "goods.zon", .data = ".{ .{ .id = \"Rod\" } }" });

    reloadDir(testing.io, &res, &w, tmp.dir);
    try testing.expectEqual(@as(usize, 3), res.catalog.goods.len); // the old roster stays
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    try testing.expect(std.mem.find(u8, res.sim.log.get(0).text(), "assets/roster/goods.zon") != null);
}

test "a directory overrides the files it holds and falls back for the rest" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig(.{ .recipes = actions_a, .goods = goods_a, .technologies = techs_a });
    defer res.catalog.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Only the goods file is overridden: the shipped goods with the spear renamed, since the
    // shipped verbs' gates name the shipped goods. The verbs and tiles are the shipped ones.
    const goods = try std.mem.replaceOwned(u8, testing.allocator, roster_files.shipped.goods, "\"Spear\"", "\"Long spear\"");
    defer testing.allocator.free(goods);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "goods.zon", .data = goods });
    reloadDir(testing.io, &res, &w, tmp.dir);
    try testing.expectEqualStrings("Long spear", res.catalog.good("spear").?.name);
    try testing.expect(res.catalog.action("chop_wood") != null); // from the shipped verbs
    try testing.expect(res.catalog.technologies.len > 0);
}

test "RosterChanged reloads the roster once however many arrived, and without one nothing reloads" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = Resources{ .catalog = try roster_files.load(testing.allocator, roster_files.shipped, null), .io = testing.io };
    defer res.catalog.deinit();
    res.events.update();
    ecs.run(&w, &res, reload);
    try testing.expectEqual(@as(usize, 0), res.sim.log.count); // no change, no reload
    _ = res.events.writer(events.RosterChanged).push(.{});
    _ = res.events.writer(events.RosterChanged).push(.{});
    ecs.run(&w, &res, reload);
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    try testing.expectEqualStrings("The roster reloaded from assets/roster/.", res.sim.log.get(0).text());
    ecs.run(&w, &res, reload); // each change is read once
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
}
