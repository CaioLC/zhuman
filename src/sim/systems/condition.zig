//! The condition system: the one writer of `comp.Condition`. It sets each body's condition to
//! what its vigor says against the two thresholds declared here and writes `ConditionChanged` when it
//! moved. It runs after the handlers that spend vigor and again after `vigor`, so every
//! other reader takes the component rather than working the thresholds out again.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const res_mod = @import("../res.zig");

const World = ecs.World;
const Entity = ecs.Entity;

/// Vigor fraction at or below which a body is SPENT.
const spent_frac: f32 = 0.12;
/// Vigor fraction below which a body is WEARY.
const weary_frac: f32 = 0.35;

/// Which condition a vigor fraction falls in: the single definition of the two thresholds.
/// Every other reader takes the body's `comp.Condition`.
fn conditionOf(frac: f32) comp.Condition {
    if (frac <= spent_frac) return .spent;
    if (frac < weary_frac) return .weary;
    return .well;
}

/// Keep every body's `Condition` at what its vigor says, and write `ConditionChanged` for each
/// that moved. A body that carries none is given one at what its vigor says, and nothing is
/// said: that is where it stands, not a change.
pub fn condition(
    w: *World,
    q: ecs.QueryMut(.{ Entity, comp.Vigor, ecs.Maybe(comp.Condition) }),
    write_condition_changed: ecs.EventWriter(events.ConditionChanged),
) void {
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const vigor: *comp.Vigor, const held: ?*comp.Condition = entry;
        const now = conditionOf(vigor.v / vigor.max);
        // Adding mid-walk is sound here: the walk is over the `Vigor` storage, which an added
        // `Condition` does not touch.
        const was = held orelse {
            w.add(e, now);
            continue;
        };
        if (was.* == now) continue;
        _ = write_condition_changed.push(.{ .agent = e, .from = was.*, .to = now });
        was.* = now;
    }
}

// ============================ Tests ==========================================

const testing = std.testing;

test "condition follows the vigor across the two thresholds, and says each change once" {
    var w = try World.init(testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    const e = w.spawn(.{ comp.Vigor{ .v = 10, .max = 10 }, comp.Condition.well });
    var cursor: u64 = 0;
    const changed = res.events.readerAt(events.ConditionChanged, &cursor);

    ecs.run(&w, &res, condition);
    try testing.expectEqual(comp.Condition.well, w.get(e, comp.Condition).?.*);
    try testing.expect(changed.next() == null);

    w.get(e, comp.Vigor).?.v = 3.5; // exactly the WEARY threshold: not yet weary
    ecs.run(&w, &res, condition);
    try testing.expectEqual(comp.Condition.well, w.get(e, comp.Condition).?.*);

    w.get(e, comp.Vigor).?.v = 3.4; // below the WEARY 35%
    ecs.run(&w, &res, condition);
    ecs.run(&w, &res, condition); // it holds: said once
    try testing.expectEqual(comp.Condition.weary, w.get(e, comp.Condition).?.*);
    try testing.expectEqual(events.ConditionChanged{ .agent = e, .from = .well, .to = .weary }, changed.next().?);
    try testing.expect(changed.next() == null);

    w.get(e, comp.Vigor).?.v = 1.0; // below the SPENT 12%
    ecs.run(&w, &res, condition);
    try testing.expectEqual(events.ConditionChanged{ .agent = e, .from = .weary, .to = .spent }, changed.next().?);

    w.get(e, comp.Vigor).?.v = 10; // and back, in one step
    ecs.run(&w, &res, condition);
    try testing.expectEqual(events.ConditionChanged{ .agent = e, .from = .spent, .to = .well }, changed.next().?);
    try testing.expectEqual(comp.Condition.well, w.get(e, comp.Condition).?.*);
}

test "a body that carries no condition is given what its vigor says, and nothing is said" {
    var w = try World.init(testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    const weary = w.spawn(.{comp.Vigor{ .v = 3, .max = 10 }});
    const rested = w.spawn(.{comp.Vigor{ .v = 9, .max = 10 }});
    const no_body = w.spawn(.{comp.Holdings{}});

    ecs.run(&w, &res, condition);
    try testing.expectEqual(comp.Condition.weary, w.get(weary, comp.Condition).?.*);
    try testing.expectEqual(comp.Condition.well, w.get(rested, comp.Condition).?.*);
    try testing.expect(!w.has(no_body, comp.Condition));
    try testing.expectEqual(@as(usize, 0), res.events.len(events.ConditionChanged));
}
