//! The build handlers: `BeginBuild` events become `capital.begin` calls, by the raising recipe's
//! id, and `CancelBuild` events `capital.cancel_build` calls. A refused event changes nothing and
//! is answered by `Refused`; one that applies emits `WorkBegun` or `BuildCancelled` from
//! `capital`.

const std = @import("std");
const testing = std.testing;

const comp = @import("../components.zig");
const ecs = @import("../ecs.zig");
const World = ecs.World;
const events = @import("../events.zig");
const Id = @import("../kernel/text.zig").Id;
const holdings = @import("../queries/holdings.zig");
const Resources = @import("../res.zig").Resources;
const roster = @import("../formats/roster.zig");
const capital = @import("./capital.zig");
const stacks_sys = @import("./stacks.zig");

pub fn build(
    w: *World,
    res: *Resources,
    begin_builds: ecs.EventReader(events.BeginBuild, .build),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (begin_builds.next()) |it| {
        if (capital.begin(w, it.agent, res, it.recipe.slice())) |reason| {
            _ = refused.push(.{ .agent = it.agent, .event = .begin_build, .reason = reason });
        }
    }
}

pub fn cancel(
    w: *World,
    res: *Resources,
    cancel_builds: ecs.EventReader(events.CancelBuild, .build),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (cancel_builds.next()) |it| {
        if (capital.cancel_build(w, it.agent, res)) |reason| {
            _ = refused.push(.{ .agent = it.agent, .event = .cancel_build, .reason = reason });
        }
    }
}

// ============================ Tests ==========================================

fn rig() !Resources {
    var res = Resources{ .catalog = try roster.load(testing.allocator, roster.shipped, null) };
    res.events.update();
    return res;
}

/// An agent with `materials` of wood.
fn agent(w: *World, res: *Resources, materials: f32) ecs.Entity {
    const e = w.spawn(.{ comp.Vigor{ .v = 10, .max = 10 }, comp.Holdings{} });
    if (materials > 0) stacks_sys.put(w, &res.catalog, e, .Wood, materials);
    return e;
}

/// The one live event of `T`, or null when there is none.
fn only(res: *Resources, comptime T: type) ?T {
    var cursor: u64 = 0;
    const r = res.events.readerAt(T, &cursor);
    const first = r.next() orelse return null;
    std.debug.assert(r.next() == null);
    return first;
}

const snares = Id.of("make_wire_snares").?;

test "build refuses without mutating and emits Refused" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const e = agent(&w, &res, 1); // short of the build order
    _ = res.events.writer(events.BeginBuild).push(.{ .agent = e, .recipe = snares });
    ecs.run(&w, &res, build);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectEqual(@as(f32, 1), holdings.amount(&w, e, .Wood));
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v);
    try testing.expectEqual(events.Refused{ .agent = e, .event = .begin_build, .reason = .short }, only(&res, events.Refused).?);
    try testing.expect(only(&res, events.WorkBegun) == null);
}

test "build begins the work and emits WorkBegun; cancel frees the body and emits BuildCancelled" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const order = roster.find_recipe(&res.catalog, snares.slice()).?.cost.biomass;
    const e = agent(&w, &res, order);
    _ = res.events.writer(events.BeginBuild).push(.{ .agent = e, .recipe = snares });
    ecs.run(&w, &res, build);
    try testing.expect(w.get(e, comp.Busy).?.isBuild(snares.slice()));
    const begun = only(&res, events.WorkBegun).?;
    try testing.expect(begun.doing.build.is(snares.slice()));
    try testing.expectEqual(order, begun.paid.total());

    _ = res.events.writer(events.CancelBuild).push(.{ .agent = e });
    ecs.run(&w, &res, cancel);
    try testing.expect(!w.has(e, comp.Busy));
    const back = only(&res, events.BuildCancelled).?;
    try testing.expect(back.recipe.is(snares.slice()));
    try testing.expectEqual(@as(usize, 0), back.refund.slice().len); // its cost names no goods to salvage
    try testing.expect(only(&res, events.Refused) == null);
}

test "cancel refuses on an idle body without mutating and emits Refused" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const e = agent(&w, &res, 5);
    _ = res.events.writer(events.CancelBuild).push(.{ .agent = e });
    ecs.run(&w, &res, cancel);
    try testing.expectEqual(@as(f32, 5), holdings.amount(&w, e, .Wood));
    try testing.expectEqual(events.Refused{ .agent = e, .event = .cancel_build, .reason = .nothing_to_cancel }, only(&res, events.Refused).?);
    try testing.expect(only(&res, events.BuildCancelled) == null);
}
