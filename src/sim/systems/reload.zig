//! The roster reload: the listener of `RosterChanged`, which the host writes when its watch
//! (`kernel/reload.zig`) sees an `assets/roster/` file appear, change or go away. It re-reads the
//! directory, each file it holds overriding the shipped copy (`roster.loadData`). A load that
//! fails — a parse error, a broken reference, an unreadable file — keeps the catalog in place,
//! logs why in full to the console and writes `RosterRefused`; a load that succeeds writes
//! `RosterReloaded`, and `ActionDropped` for each work in progress it stopped. The log system
//! words them, and it runs only in an act: on the title or game-over screen, which show no feed,
//! a reload says nothing.
//!
//! A load that succeeds is swapped in: what the catalog gave the world (each holding's `.attr`, a
//! `Generator.v`) is put back from the new catalog before the old is freed. The reload opens every
//! state's `handle` set, before any system reads the catalog and before the page build, because
//! nothing may still read the old records when they are freed.

const std = @import("std");
const comp = @import("../components.zig");
const tags = @import("../tags.zig");
const roster = @import("../formats/roster.zig");
const text = @import("../kernel/text.zig");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const res_mod = @import("../res.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Resources = res_mod.Resources;
const Catalog = res_mod.Catalog;
const GoodDef = roster.GoodDef;

/// Once a `RosterChanged` arrived, however many did: re-read `assets/roster/` (the shipped
/// files where it has none) and swap the result in, `RosterReloaded`, or keep the catalog,
/// `RosterRefused`. Nothing reloads without the host's I/O (`Disk.io`).
pub fn reload(
    w: *World,
    res: ecs.Res(.{res_mod.Disk}),
    res_mut: ecs.ResMut(.{Catalog}),
    changed: ecs.EventReader(events.RosterChanged, .reload),
    write_reloaded: ecs.EventWriter(events.RosterReloaded),
    write_refused: ecs.EventWriter(events.RosterRefused),
    write_dropped: ecs.EventWriter(events.ActionDropped),
) void {
    var any = false;
    while (changed.next()) |_| any = true;
    if (!any) return;
    const io = res.get().io orelse return;
    const cat: *Catalog = res_mut.get();
    var diag = roster.Diagnostics{};
    const next = roster.loadData(cat.arena.child_allocator, io, &diag) catch |err| return refuse(write_refused, err, &diag);
    swap(cat, w, next, write_dropped);
    _ = write_reloaded.push(.{});
}

/// `reload` from a given directory, writing to `store`.
fn reloadDir(io: std.Io, cat: *Catalog, w: *World, dir: std.Io.Dir, store: *ecs.Events) void {
    var diag = roster.Diagnostics{};
    const next = roster.loadDir(cat.arena.child_allocator, io, dir, &diag) catch |err| return refuse(store.writer(events.RosterRefused), err, &diag);
    swap(cat, w, next, store.writer(events.ActionDropped));
    _ = store.writer(events.RosterReloaded).push(.{});
}

/// Log why the load failed, in full to the console, and write `RosterRefused` with the file
/// refused, none when memory ran out.
fn refuse(write_refused: ecs.EventWriter(events.RosterRefused), err: roster.Error, diag: *const roster.Diagnostics) void {
    const file: ?roster.File = switch (err) {
        error.OutOfMemory => blk: {
            std.log.warn("roster reload: out of memory", .{});
            break :blk null;
        },
        error.Invalid => blk: {
            std.log.warn("roster reload: {s}: {s}", .{ diag.file.path(), diag.message() });
            break :blk diag.file;
        },
    };
    _ = write_refused.push(.{ .file = file });
}

/// Install `next` as the catalog `cat`, putting each holding's new definition back on it and
/// stopping work on a recipe `next` lacks (`ActionDropped`), and free the catalog it replaces.
fn swap(cat: *Catalog, w: *World, next: Catalog, write_dropped: ecs.EventWriter(events.ActionDropped)) void {
    var old = cat.*;
    cat.* = next;

    // Every holding against its new definition; one whose good is gone goes with it.
    {
        var held: [ecs.MAX_ENTITIES]Entity = undefined;
        var n: usize = 0;
        var q: ecs.Query(.{ Entity, comp.Owner }) = .{ .world = w };
        var it = q.iter();
        while (it.next()) |entry| {
            held[n] = entry[0];
            n += 1;
        }
        for (held[0..n]) |e| {
            const was = definitionOf(w, &old, e) orelse continue;
            if (roster.find_good_named(cat, was.name)) |now| putBack(w, e, was, now) else w.despawn(e);
        }
    }

    // Work in progress on a recipe the new files lack stops.
    {
        var gone: [ecs.MAX_ENTITIES]Entity = undefined;
        var n: usize = 0;
        var q: ecs.Query(.{ Entity, comp.Busy }) = .{ .world = w };
        var it = q.iter();
        while (it.next()) |entry| {
            const e: Entity, const busy: *const comp.Busy = entry;
            const id = switch (busy.doing) {
                .labor, .build => |*named| named,
            };
            if (roster.find_recipe(cat, id.slice()) == null) {
                gone[n] = e;
                n += 1;
            }
        }
        for (gone[0..n]) |e| {
            const doing = w.get(e, comp.Busy).?.doing; // copied out before the slot goes
            w.remove(e, comp.Busy);
            _ = write_dropped.push(.{ .entity = e, .doing = doing });
        }
    }

    old.deinit();
}

/// The definition of `cat` the holding `e` was spawned from: the one whose tag it carries, or
/// null.
fn definitionOf(w: *const World, cat: *const Catalog, e: Entity) ?*const GoodDef {
    for (cat.goods) |*g| {
        const carries = switch (roster.tag_of(g)) {
            inline else => |t| w.has(e, ecs.TagType(t)),
        };
        if (carries) return g;
    }
    return null;
}

/// The component or the tag the attribute `key` names.
fn Target(comptime key: roster.Key) type {
    @setEvalBranchQuota(10_000);
    const Payload = @FieldType(roster.Attribute, @tagName(key));
    return if (Payload == void) @field(tags, text.pascal(@tagName(key))) else Payload;
}

/// The tag the attribute `key` names, or null when it names a component.
fn tagNamed(comptime key: roster.Key) ?ecs.Tag {
    @setEvalBranchQuota(10_000);
    if (@FieldType(roster.Attribute, @tagName(key)) != void) return null;
    return @field(ecs.Tag, text.pascal(@tagName(key)));
}

/// Whether `def`'s `.attr` sets what `a` sets, whatever the value.
fn sets(def: *const GoodDef, a: roster.Attribute) bool {
    for (def.attr) |b| {
        if (std.meta.activeTag(b) == std.meta.activeTag(a)) return true;
    }
    return false;
}

/// The slot of recipe `id` in a generator's list, or null when it lists no such recipe.
fn slotOf(gen: *const comp.Generator, id: []const u8) ?u8 {
    for (gen.v, 0..) |listed, i| {
        if (std.mem.eql(u8, listed, id)) return std.math.cast(u8, i);
    }
    return null;
}

/// Put `now`'s `.attr` on holding `e` in place of `was`'s: what `was` sets and `now` does not
/// comes off, but for the holding's own tag; what `now` sets goes on, a value over the old one. A
/// generator's attached recipe keeps its id, and a building that runs nothing now keeps no run.
fn putBack(w: *World, e: Entity, was: *const GoodDef, now: *const GoodDef) void {
    // The attached recipe's id, read from the old list before it is replaced.
    var attached: ?[]const u8 = null;
    if (w.get(e, comp.GeneratorRun)) |run| if (run.attached) |slot| if (w.get(e, comp.Generator)) |gen| {
        if (slot < gen.v.len) attached = gen.v[slot];
    };

    const own = roster.tag_of(now);
    for (was.attr) |a| {
        if (sets(now, a)) continue;
        switch (a) {
            inline else => |_, key| {
                if (comptime tagNamed(key)) |k| if (k == own) continue;
                w.remove(e, Target(key));
            },
        }
    }
    for (now.attr) |a| switch (a) {
        inline else => |value, key| {
            const T = Target(key);
            if (@TypeOf(value) == void) {
                if (!w.has(e, T)) w.add(e, T{});
            } else if (w.get(e, T)) |c| {
                c.* = value;
            } else w.add(e, value);
        },
    };

    const run = w.get(e, comp.GeneratorRun) orelse return;
    const gen = w.get(e, comp.Generator) orelse return w.remove(e, comp.GeneratorRun);
    if (run.attached == null) return;
    run.attached = if (attached) |id| slotOf(gen, id) else null;
    if (run.attached == null) run.progress = 0;
}

// ============================ Tests =====================================================

const testing = std.testing;
const holdings = @import("../queries/holdings.zig");
const Id = text.Id;

const recipes_a =
    \\.{
    \\    .{ .id = "forage", .name = "Forage", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = null, .output = .{} },
    \\    .{ .id = "go_fish", .name = "Fish", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = null, .output = .{} },
    \\    .{ .id = "make_rod", .name = "Make rod", .cost = .{ .hours = 2.0 }, .gates = null, .output = .{} },
    \\    .{ .id = "make_net", .name = "Make net", .cost = .{ .hours = 2.0 }, .gates = null, .output = .{} },
    \\}
;
const goods_a =
    \\.{
    \\    .{ .name = "Berries", .attr = .{ .good = true, .consumable = true, .food = 0.2 }, .effects = null, .copy = null },
    \\    .{ .name = "FishingRod", .attr = .{ .good = true, .wear = 0.02 }, .effects = null, .copy = null },
    \\    .{ .name = "Shack", .attr = .{ .building = true, .generator = .{ "make_rod", "make_net" } }, .effects = null, .copy = null },
    \\}
;

/// The same roster reordered and retuned, with a recipe and a good added at the front: the berries
/// feed more, decay and are no longer consumable, the rod wears no more, and the Shack lists its
/// recipes in another order, with one more.
const recipes_b =
    \\.{
    \\    .{ .id = "hunt", .name = "Hunt", .cost = .{ .energy = 2.0, .hours = 2.0 }, .gates = null, .output = .{} },
    \\    .{ .id = "make_net", .name = "Make net", .cost = .{ .hours = 2.0 }, .gates = null, .output = .{} },
    \\    .{ .id = "go_fish", .name = "Fish", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = null, .output = .{} },
    \\    .{ .id = "make_rod", .name = "Make rod", .cost = .{ .hours = 2.0 }, .gates = null, .output = .{} },
    \\    .{ .id = "forage", .name = "Forage", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = null, .output = .{} },
    \\}
;
const goods_b =
    \\.{
    \\    .{ .name = "FishingNet", .attr = .{ .good = true }, .effects = null, .copy = null },
    \\    .{ .name = "Shack", .attr = .{ .building = true, .generator = .{ "hunt", "make_rod", "make_net" } }, .effects = null, .copy = null },
    \\    .{ .name = "FishingRod", .attr = .{ .good = true }, .effects = null, .copy = null },
    \\    .{ .name = "Berries", .attr = .{ .good = true, .food = 0.5, .decay = 0.1 }, .effects = null, .copy = null },
    \\}
;

fn rig(src: roster.Sources) !Resources {
    var res = Resources{ .catalog = try roster.load(testing.allocator, src, null) };
    res.events.update();
    return res;
}

/// How many events of `T` are live.
fn count(res: *const Resources, comptime T: type) usize {
    var cursor: u64 = 0;
    const r = res.events.readerAt(T, &cursor);
    var n: usize = 0;
    while (r.next()) |_| n += 1;
    return n;
}

/// The last live event of `T`, or null when there is none.
fn last(res: *const Resources, comptime T: type) ?T {
    var cursor: u64 = 0;
    const r = res.events.readerAt(T, &cursor);
    var out: ?T = null;
    while (r.next()) |ev| out = ev;
    return out;
}

/// An agent holding three berries, a rod and a Shack running `make_net`, at work fishing.
fn agent(w: *World, cat: *const Catalog) Entity {
    const e = w.spawn(.{ comp.Vigor{}, comp.Holdings{} });
    _ = roster.spawn_good(w, cat, tags.Berries, e, 3);
    _ = roster.spawn_good(w, cat, tags.FishingRod, e, 1);
    _ = roster.spawn_good(w, cat, tags.Shack, e, 1);
    w.add(holdings.find(w, e, .Shack).?, comp.GeneratorRun{ .attached = 1, .mode = .auto, .progress = 2 });
    w.add(e, comp.Busy{ .doing = .{ .labor = Id.of("go_fish").? }, .total = 1, .remaining = 1 });
    return e;
}

test "a swap puts each holding's new definition back in place, and keeps a generator's recipe, the work and the reach set" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig(.{ .recipes = recipes_a, .goods = goods_a });
    defer res.catalog.deinit();
    const e = agent(&w, &res.catalog);
    const berries = holdings.find(&w, e, .Berries).?;
    const rod = holdings.find(&w, e, .FishingRod).?;
    const shack = holdings.find(&w, e, .Shack).?;

    swap(&res.catalog, &w, try roster.load(testing.allocator, .{ .recipes = recipes_b, .goods = goods_b }, null), res.events.writer(events.ActionDropped));
    // The same entities, their amounts kept, each with what its new definition sets.
    try testing.expectEqual(berries, holdings.find(&w, e, .Berries).?);
    try testing.expectEqual(comp.Owner{ .holder = e, .amount = 3 }, w.get(berries, comp.Owner).?.*);
    try testing.expectEqual(@as(f32, 0.5), w.get(berries, comp.Food).?.v);
    try testing.expectEqual(@as(f32, 0.1), w.get(berries, comp.Decay).?.v);
    try testing.expect(!w.has(berries, tags.Consumable));
    try testing.expect(w.has(berries, tags.Berries) and w.has(berries, tags.Good));
    try testing.expect(!w.has(rod, comp.Wear));
    try testing.expect(w.has(rod, tags.FishingRod) and w.has(rod, tags.Good));
    // The Shack's list is the new catalog's, and its run follows `make_net` to its new slot.
    const gen = w.get(shack, comp.Generator).?;
    try testing.expectEqual(roster.find_good(&res.catalog, tags.Shack).?.component(comp.Generator).?.v.ptr, gen.v.ptr);
    try testing.expectEqual(comp.GeneratorRun{ .attached = 2, .mode = .auto, .progress = 2 }, w.get(shack, comp.GeneratorRun).?.*);
    try testing.expectEqualStrings("make_net", gen.v[2]);
    try testing.expect(w.get(e, comp.Busy).?.isLabor("go_fish"));
    try testing.expectEqual(@as(usize, 0), count(&res, events.ActionDropped));
}

test "a good the new files drop goes, a recipe a generator no longer lists comes off it, and work on a recipe they lack stops" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig(.{ .recipes = recipes_a, .goods = goods_a });
    defer res.catalog.deinit();
    const e = agent(&w, &res.catalog);
    const shack = holdings.find(&w, e, .Shack).?;

    // The rod is gone from the new goods, `make_net` from the Shack's list and fishing from the
    // recipes.
    swap(&res.catalog, &w, try roster.load(testing.allocator, .{
        .recipes =
        \\.{
        \\    .{ .id = "forage", .name = "Forage", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = null, .output = .{} },
        \\    .{ .id = "make_rod", .name = "Make rod", .cost = .{ .hours = 2.0 }, .gates = null, .output = .{} },
        \\}
        ,
        .goods =
        \\.{
        \\    .{ .name = "Berries", .attr = .{ .good = true, .food = 0.2 }, .effects = null, .copy = null },
        \\    .{ .name = "Shack", .attr = .{ .building = true, .generator = .{"make_rod"} }, .effects = null, .copy = null },
        \\}
        ,
    }, null), res.events.writer(events.ActionDropped));
    try testing.expect(holdings.find(&w, e, .FishingRod) == null);
    try testing.expectEqual(@as(f32, 3), holdings.amount(&w, e, .Berries));
    try testing.expectEqual(comp.GeneratorRun{ .attached = null, .mode = .auto, .progress = 0 }, w.get(shack, comp.GeneratorRun).?.*);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectEqual(@as(usize, 1), count(&res, events.ActionDropped));
    const dropped = last(&res, events.ActionDropped).?;
    try testing.expectEqual(e, dropped.entity);
    try testing.expect(dropped.doing.labor.is("go_fish"));

    // A building that runs nothing now keeps no run.
    swap(&res.catalog, &w, try roster.load(testing.allocator, .{
        .recipes = recipes_a,
        .goods =
        \\.{ .{ .name = "Shack", .attr = .{ .building = true }, .effects = null, .copy = null } }
        ,
    }, null), res.events.writer(events.ActionDropped));
    try testing.expect(!w.has(shack, comp.Generator));
    try testing.expect(!w.has(shack, comp.GeneratorRun));
    try testing.expect(w.has(shack, tags.Shack) and w.has(shack, tags.Building));
}

test "a bad file keeps the catalog and says which file it refused" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig(.{ .recipes = recipes_a, .goods = goods_a });
    defer res.catalog.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "goods.zon", .data = ".{ .{ .id = \"Rod\" } }" });

    reloadDir(testing.io, &res.catalog, &w, tmp.dir, &res.events);
    try testing.expectEqual(@as(usize, 3), res.catalog.goods.len); // the old roster stays
    try testing.expectEqual(@as(usize, 1), count(&res, events.RosterRefused));
    try testing.expectEqual(@as(?roster.File, .goods), last(&res, events.RosterRefused).?.file);
    try testing.expectEqual(@as(usize, 0), count(&res, events.RosterReloaded));
}

test "a directory overrides the files it holds and falls back for the rest" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig(.{ .recipes = recipes_a, .goods = goods_a });
    defer res.catalog.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Only the goods file is overridden: the shipped goods with the Shack's words changed, since
    // the shipped recipes name the shipped goods. The recipes are the shipped ones.
    const goods = try std.mem.replaceOwned(u8, testing.allocator, roster.shipped.goods, "A roof of sorts, and a bench to make things on.", "A roof.");
    defer testing.allocator.free(goods);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "goods.zon", .data = goods });
    reloadDir(testing.io, &res.catalog, &w, tmp.dir, &res.events);
    try testing.expectEqualStrings("A roof.", roster.find_good(&res.catalog, tags.Shack).?.copy.?);
    try testing.expect(roster.find_recipe(&res.catalog, "chop_wood") != null); // from the shipped recipes
    try testing.expectEqual(@as(usize, 1), count(&res, events.RosterReloaded));
}

test "RosterChanged reloads the roster once however many arrived, and without one nothing reloads" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = Resources{ .catalog = try roster.load(testing.allocator, roster.shipped, null), .disk = .{ .io = testing.io } };
    defer res.catalog.deinit();
    res.events.update();
    ecs.run(&w, &res, reload);
    try testing.expectEqual(@as(usize, 0), count(&res, events.RosterReloaded)); // no change, no reload
    _ = res.events.writer(events.RosterChanged).push(.{});
    _ = res.events.writer(events.RosterChanged).push(.{});
    ecs.run(&w, &res, reload);
    try testing.expectEqual(@as(usize, 1), count(&res, events.RosterReloaded));
    ecs.run(&w, &res, reload); // each change is read once
    try testing.expectEqual(@as(usize, 1), count(&res, events.RosterReloaded));
}
