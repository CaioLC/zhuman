//! The ration handler: a `RationSet` event sets the agent's metabolism rate, clamped into the
//! band by `Metabolism.clamp`, the one place a rate is made legal. An agent with
//! no metabolism is passed over.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const res_mod = @import("../res.zig");

const World = ecs.World;

pub fn ration(
    q: ecs.QueryMut(.{comp.Metabolism}),
    ration_sets: ecs.EventReader(events.RationSet, .ration),
) void {
    while (ration_sets.next()) |it| {
        const met = q.get(it.agent) orelse continue;
        met.rate = comp.Metabolism.clamp(it.rate);
    }
}

// ============================ Tests ==========================================

const testing = std.testing;

test "ration passes over an agent with no metabolism" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    res.events.update();
    const e = w.spawn(.{comp.Vigor{}});
    _ = res.events.writer(events.RationSet).push(.{ .agent = e, .rate = 1.5 });
    ecs.run(&w, &res, ration);
    try testing.expect(!w.has(e, comp.Metabolism));
}

test "ration sets the rate, clamped into the band, once per event" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    res.events.update();
    const e = w.spawn(.{comp.Metabolism{}});
    _ = res.events.writer(events.RationSet).push(.{ .agent = e, .rate = 1.5 });
    ecs.run(&w, &res, ration);
    try testing.expectEqual(@as(f32, 1.5), w.get(e, comp.Metabolism).?.rate);
    _ = res.events.writer(events.RationSet).push(.{ .agent = e, .rate = comp.Metabolism.rate_max * 2 });
    ecs.run(&w, &res, ration);
    try testing.expectEqual(comp.Metabolism.rate_max, w.get(e, comp.Metabolism).?.rate);
    w.get(e, comp.Metabolism).?.rate = 1;
    ecs.run(&w, &res, ration); // nothing new to read
    try testing.expectEqual(@as(f32, 1), w.get(e, comp.Metabolism).?.rate);
}

test "Metabolism.clamp bounds a ration into its band, and a body begins at the bottom of it" {
    try std.testing.expect(comp.Metabolism.rate_min < 1.0 and 1.0 < comp.Metabolism.rate_max); // normal is inside
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), comp.Metabolism.clamp(1.0), 1e-6);
    try std.testing.expectApproxEqAbs(comp.Metabolism.rate_min, comp.Metabolism.clamp(comp.Metabolism.rate_min / 5), 1e-6); // clamps low
    try std.testing.expectApproxEqAbs(comp.Metabolism.rate_max, comp.Metabolism.clamp(comp.Metabolism.rate_max * 5), 1e-6); // clamps high
    try std.testing.expectApproxEqAbs(@as(f32, 1.3), comp.Metabolism.clamp(1.3), 1e-6); // in-band untouched
    try std.testing.expectEqual(comp.Metabolism.rate_min, (comp.Metabolism{}).rate); // a body begins at the meagerest
}
