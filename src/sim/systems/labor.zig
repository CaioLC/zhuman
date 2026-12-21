//! The action handlers. `labor` begins the work an `ActionBegin` names: a build when its recipe
//! raises a building (`capital.begin`), labor otherwise (`actions.begin`). `cancel` abandons the
//! work in progress on an `ActionCancelRequest` (`actions.cancel`). A refused event changes
//! nothing and is answered by `Refused`; one that applies emits `WorkBegun` or
//! `ActionCancelConfirmed` from the operation.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const roster = @import("../formats/roster.zig");
const actions = @import("./actions.zig");
const capital = @import("./capital.zig");
const Resources = @import("../res.zig").Resources;

const World = ecs.World;

pub fn labor(
    w: *World,
    res: *Resources,
    action_begins: ecs.EventReader(events.ActionBegin, .labor),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (action_begins.next()) |it| {
        const id = it.recipe.slice();
        const build = if (roster.find_recipe(&res.catalog, id)) |r| roster.raises(&res.catalog, r) != null else false;
        const reason = (if (build) capital.begin(w, it.agent, res, id) else actions.begin(w, it.agent, res, id)) orelse continue;
        _ = refused.push(.{ .agent = it.agent, .event = if (build) .begin_build else .begin_labor, .reason = reason });
    }
}

pub fn cancel(
    w: *World,
    res: *Resources,
    action_cancel_requests: ecs.EventReader(events.ActionCancelRequest, .labor),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (action_cancel_requests.next()) |it| {
        if (actions.cancel(w, it.agent, res)) |reason| _ = refused.push(.{ .agent = it.agent, .event = .cancel_build, .reason = reason });
    }
}

// ============================ Tests ==========================================

const testing = std.testing;
const comp = @import("../components.zig");
const holdings = @import("../queries/holdings.zig");
const stacks_sys = @import("./stacks.zig");
const Id = @import("../kernel/text.zig").Id;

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

test "labor refuses a begin the body cannot pay, and one naming no recipe, without mutating" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const e = w.spawn(.{ comp.Vigor{ .v = 1.7, .max = 10 }, comp.Holdings{} });
    _ = res.events.writer(events.ActionBegin).push(.{ .agent = e, .recipe = Id.of("forage").? });
    _ = res.events.writer(events.ActionBegin).push(.{ .agent = e, .recipe = Id.of("no_such_recipe").? });
    ecs.run(&w, &res, labor);

    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectApproxEqAbs(@as(f32, 1.7), w.get(e, comp.Vigor).?.v, 1e-6);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.WorkBegun));
}

test "labor begins the work once and emits WorkBegun" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const e = w.spawn(.{ comp.Vigor{ .v = 10, .max = 10 }, comp.Holdings{} });
    _ = res.events.writer(events.ActionBegin).push(.{ .agent = e, .recipe = Id.of("forage").? });
    ecs.run(&w, &res, labor);
    ecs.run(&w, &res, labor); // the event is consumed once

    try testing.expect(w.get(e, comp.Busy).?.isLabor("forage"));
    const begun = only(&res, events.WorkBegun).?;
    try testing.expectEqual(e, begun.agent);
    try testing.expect(begun.doing.labor.is("forage"));
}

test "labor refuses a build the agent is short of, without mutating" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const e = agent(&w, &res, 1); // short of the build order
    _ = res.events.writer(events.ActionBegin).push(.{ .agent = e, .recipe = snares });
    ecs.run(&w, &res, labor);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectEqual(@as(f32, 1), holdings.amount(&w, e, .Wood));
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v);
    try testing.expect(only(&res, events.WorkBegun) == null);
}

test "labor begins a build for a recipe that raises a building; cancel frees the body and emits ActionCancelConfirmed" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const order = roster.find_recipe(&res.catalog, snares.slice()).?.cost.biomass;
    const e = agent(&w, &res, order);
    _ = res.events.writer(events.ActionBegin).push(.{ .agent = e, .recipe = snares });
    ecs.run(&w, &res, labor);
    try testing.expect(w.get(e, comp.Busy).?.isBuild(snares.slice()));
    const begun = only(&res, events.WorkBegun).?;
    try testing.expect(begun.doing.build.is(snares.slice()));
    try testing.expectEqual(order, begun.paid.total());

    _ = res.events.writer(events.ActionCancelRequest).push(.{ .agent = e });
    ecs.run(&w, &res, cancel);
    try testing.expect(!w.has(e, comp.Busy));
    const back = only(&res, events.ActionCancelConfirmed).?;
    try testing.expect(back.recipe.is(snares.slice()));
    try testing.expectEqual(@as(usize, 0), back.refund.slice().len); // its cost names no goods to salvage
}

test "cancel refuses on an idle body without mutating" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const e = agent(&w, &res, 5);
    _ = res.events.writer(events.ActionCancelRequest).push(.{ .agent = e });
    ecs.run(&w, &res, cancel);
    try testing.expectEqual(@as(f32, 5), holdings.amount(&w, e, .Wood));
    try testing.expect(only(&res, events.ActionCancelConfirmed) == null);
}
