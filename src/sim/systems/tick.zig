//! The tick systems that are neither a component's own system nor an event's handler: the clock
//! and the reaping of the dead. Each runs in every act's `update` set, so only while time passes.

const std = @import("std");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const ecs = @import("../ecs.zig");
const res_mod = @import("../res.zig");
const holdings = @import("../queries/holdings.zig");
const roster = @import("../formats/roster.zig");
const events = @import("../events.zig");
const Resources = res_mod.Resources;
const World = ecs.World;
const Entity = ecs.Entity;
const Query = ecs.Query;
const ResMut = ecs.ResMut;
const With = ecs.With;
const EventWriter = ecs.EventWriter;

/// Advance the run clock while the actor lives. Driven by the player's presence — with no
/// player (dead) the clock freezes, so the game-over screen shows the day you died. With one
/// player this bumps `elapsed` once for the frame it finds one.
pub fn advance_clock(
    res_mut: ResMut(.{ res_mod.Time, res_mod.Log }),
    q: Query(.{ comp.Vigor, With(tag.Player) }),
) void {
    const time: *res_mod.Time, const log: *res_mod.Log = res_mut.get();
    var it = q.iter();
    if (it.next() != null) time.elapsed += time.dt;
    log.now = time.elapsed; // lines pushed this frame carry the current game time
}

/// Tag any actor whose `Vigor` has drained to zero as `Dead` — vigor `0` is death — and emit
/// `Died`. Guards on `has` so it tags once. Starvation (the `vigor` system on an empty larder) is what
/// drains vigor to zero in practice; labor can't (its energy gate is strict).
pub fn mark_dead(
    w: *World,
    died: EventWriter(events.Died),
    q: Query(.{ Entity, comp.Vigor }),
) void {
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const vigor: *const comp.Vigor = entry;
        if (vigor.v <= 0 and !w.has(e, tag.Dead)) {
            w.add(e, tag.Dead{});
            _ = died.push(.{ .agent = e });
        }
    }
}

/// Reap every entity tagged `Dead`, and the goods each held. Collects ids first, then despawns:
/// `despawn` swap-removes from the storages these queries walk, so mutating mid-walk would
/// shuffle a dense array and skip entities. Once the actor is gone, the UI (which queries it with
/// `MaybeSingle`) shows the "start over" screen.
pub fn despawn_dead(
    w: *World,
    dead: Query(.{ Entity, tag.Dead }),
    goods: Query(.{ Entity, comp.Owner }),
) void {
    var gone: [ecs.MAX_ENTITIES]Entity = undefined;
    var n: usize = 0;
    var it = dead.iter();
    while (it.next()) |entry| {
        gone[n] = entry[0]; // entry = .{ Entity, *Dead }; we only need the id
        n += 1;
    }
    var held = goods.iter();
    while (held.next()) |entry| {
        const e: Entity, const owner: *const comp.Owner = entry;
        if (n < gone.len and w.has(owner.holder, tag.Dead)) {
            gone[n] = e;
            n += 1;
        }
    }
    for (gone[0..n]) |e| w.despawn(e);
}

// ============================ Tests ==========================================

/// The simulation's resources with `time.dt` set; every other field is its default.
fn test_res(dt: f32) Resources {
    return .{ .time = .{ .dt = dt } };
}

/// A catalog of two foods, a food a unit each, and a material.
fn larder() !roster.Catalog {
    var cat = roster.Catalog.init(std.testing.allocator);
    errdefer cat.deinit();
    try cat.load_goods(
        \\.{
        \\    .{ .name = "Corn", .attr = .{ .good = true, .food = 1.0 }, .effects = null, .copy = null },
        \\    .{ .name = "Fish", .attr = .{ .good = true, .food = 1.0 }, .effects = null, .copy = null },
        \\    .{ .name = "Wood", .attr = .{ .good = true, .biomass = 1.0 }, .effects = null, .copy = null },
        \\}
    , null);
    return cat;
}

/// An agent at `vigor` on `met`, holding `food` corn (`larder`'s, a food each).
fn body(w: *World, cat: *const roster.Catalog, vigor: comp.Vigor, met: comp.Metabolism, food: f32) Entity {
    const e = w.spawn(.{ vigor, met, comp.Holdings{} });
    if (food > 0) _ = roster.spawn_good(w, cat, tag.Corn, e, food);
    return e;
}

test "mark_dead tags a body at vigor zero once, and despawn_dead reaps it with the goods it held" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = test_res(0);
    res.catalog = try larder();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const dying = body(&w, cat, .{ .v = 0, .max = 10 }, .{}, 3);
    const wood = roster.spawn_good(&w, cat, tag.Wood, dying, 2).?;
    const living = body(&w, cat, .{ .v = 4, .max = 10 }, .{}, 5);

    ecs.run(&w, &res, mark_dead);
    ecs.run(&w, &res, mark_dead); // already tagged: said once
    try std.testing.expect(w.has(dying, tag.Dead) and !w.has(living, tag.Dead));
    try std.testing.expectEqual(@as(usize, 1), res.events.len(events.Died));

    ecs.run(&w, &res, despawn_dead);
    try std.testing.expect(!w.has(dying, comp.Vigor));
    try std.testing.expect(!w.has(wood, comp.Owner)); // what it held went with it
    try std.testing.expect(holdings.find(&w, dying, .Corn) == null);
    try std.testing.expectEqual(@as(f32, 5), holdings.amount(&w, living, .Corn)); // another's goods stay
}
