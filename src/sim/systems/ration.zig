//! The ration handler: a `RationSet` event sets the agent's metabolism rate, clamped into the
//! configured band by `Config.clampMetabolism`, the one place a rate is made legal. An agent with
//! no metabolism is passed over.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const res_mod = @import("../res.zig");

const World = ecs.World;

pub fn ration(
    q: ecs.QueryMut(.{comp.Metabolism}),
    res: ecs.Res(.{res_mod.Config}),
    ration_sets: ecs.EventReader(events.RationSet, .ration),
) void {
    const cfg: *const res_mod.Config = res.get();
    while (ration_sets.next()) |it| {
        const met = q.get(it.agent) orelse continue;
        met.rate = cfg.clampMetabolism(it.rate);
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
    _ = res.events.writer(events.RationSet).push(.{ .agent = e, .rate = res.config.metabolism_rate_max * 2 });
    ecs.run(&w, &res, ration);
    try testing.expectEqual(res.config.metabolism_rate_max, w.get(e, comp.Metabolism).?.rate);
    w.get(e, comp.Metabolism).?.rate = 1;
    ecs.run(&w, &res, ration); // nothing new to read
    try testing.expectEqual(@as(f32, 1), w.get(e, comp.Metabolism).?.rate);
}
