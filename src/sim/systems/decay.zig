//! The decay system: a held good that carries `Decay` loses that share of itself per in-game
//! day, in proportion to how much there is, so a surplus cannot simply be banked forever and a
//! big store loses the most. It runs in every act's `update` set, so only while time passes:
//! after the clock, before `vigor`, so the day's rot claims its share before a body eats.

const std = @import("std");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const ecs = @import("../ecs.zig");
const res_mod = @import("../res.zig");
const holdings = @import("../queries/holdings.zig");
const roster = @import("../formats/roster.zig");
const World = ecs.World;

/// Take from every held good its `Decay` share of what there is of it, per in-game day. A good
/// that carries no `Decay` keeps.
pub fn decay(
    res: ecs.Res(.{res_mod.Time}),
    q: ecs.QueryMut(.{ comp.Owner, comp.Decay }),
) void {
    const time: *const res_mod.Time = res.get();
    const dt_days = time.dt / time.secs_per_day;
    var it = q.iter();
    while (it.next()) |entry| {
        const owner: *comp.Owner, const rate: *comp.Decay = entry;
        owner.amount = @max(0, owner.amount - owner.amount * rate.v * dt_days);
    }
}

// ============================ Tests ==========================================

test "decay takes each good's own share a day, of what there is of it, and leaves a good that carries none" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = res_mod.Resources{};
    res.catalog = roster.Catalog.init(std.testing.allocator);
    defer res.catalog.deinit();
    try res.catalog.load_goods(
        \\.{
        \\    .{ .name = "Corn", .attr = .{ .good = true, .food = 1.0, .decay = 0.1 }, .effects = null, .copy = null },
        \\    .{ .name = "Fish", .attr = .{ .good = true, .food = 1.0, .decay = 0.3 }, .effects = null, .copy = null },
        \\    .{ .name = "Wood", .attr = .{ .good = true, .biomass = 1.0 }, .effects = null, .copy = null },
        \\}
    , null);
    res.time.dt = res.time.secs_per_day / 1000; // a thousandth of a day
    const e = w.spawn(.{comp.Holdings{}});
    _ = roster.spawn_good(&w, &res.catalog, tag.Corn, e, 10);
    _ = roster.spawn_good(&w, &res.catalog, tag.Fish, e, 3);
    _ = roster.spawn_good(&w, &res.catalog, tag.Wood, e, 5);
    for (0..1000) |_| ecs.run(&w, &res, decay);
    // A day: corn keeps e^-0.1 of itself and fish e^-0.3 (compounding takes a hair less than the
    // flat share). Wood carries no decay and keeps.
    try std.testing.expectApproxEqAbs(10 * @exp(@as(f32, -0.1)), holdings.amount(&w, e, .Corn), 1e-2);
    try std.testing.expectApproxEqAbs(3 * @exp(@as(f32, -0.3)), holdings.amount(&w, e, .Fish), 1e-2);
    try std.testing.expectEqual(@as(f32, 5), holdings.amount(&w, e, .Wood));
}
