//! `act_two/status` — Act II's content for the shared `status` rail template.
//! SETTLEMENT holds the aggregates in one list: how many people against the housing, then what
//! the settlement produces and demands a day of energy and of every stock (`+14 / −8`; more
//! produced than demanded reads `better`, less `worse`, even `flat`), each stock followed by
//! the stockpile, floored to a whole number (`22`; `low` at zero). Energy is not held and
//! shows none. PLAYER is the
//! player's own condition, the same projection as Act I's (`pages/player.zig`).
//!
//! The stockpile is what the player holds (`held`), the same amounts as the header's stockline.
//! The population is `Sim.population`'s stand-in, and the housing and the production and demand
//! are stand-ins from `fixtures.zig`. Pure projection into the frame arena; no nodes.

const std = @import("std");
const ha = @import("ha");
const fx = @import("./fixtures.zig");

const comp = ha.sim.comp;
const holdings = ha.sim.queries.holdings;
const ledger = ha.sim.queries.ledger;
const pascal = ha.sim.kernel.text.pascal;
const uic = ha.ui_client;
const vd = uic.style.verdict;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;

const t = @import("../templates/root.zig");
const player = @import("../player.zig");
const views = @import("../views.zig");
const Line = t.StatusLine;

/// What agent `e` holds of the stockpile named `name` (a `roster.Cost` field, or `coin`): the
/// total of the goods that count toward it (`holdings.total`); 0 for a name that is neither.
pub fn held(world: *const World, e: Entity, name: []const u8) f32 {
    inline for (t.cost_stockpiles) |field| {
        if (std.mem.eql(u8, field, name)) return holdings.total(world, e, @field(comp, pascal(field)));
    }
    // A coin balance is unbuilt: coin is no good (CAT-04, the market rework).
    if (std.mem.eql(u8, name, "coin")) return ledger.balance(world, e, name);
    return 0;
}

/// Production against demand as the rail prints it: `+14 / −8`.
fn flowText(a: std.mem.Allocator, f: uic.FlowRecord) ![]const u8 {
    return a.print("+{d:.0} / \u{2212}{d:.0}", .{ f.produced, f.demanded });
}

/// The settlement's aggregates, its stockpile what agent `e` holds.
fn settlement(ctx: *uic.UiCtx, world: *const World, e: Entity) !t.StatusSettlement {
    const a = ctx.arena;
    const people = ctx.res.game.sim.population;
    const lines = try a.alloc(Line, 1 + fx.flows.len);
    lines[0] = .{
        .key = "population",
        .label = "Population",
        .value = try a.print("{d:.0}/{d:.0}", .{ people, fx.capacityOf(people) }),
        .tone = .fg,
    };
    // Both sides of every flow; the net is what the value's color says.
    for (fx.flows, lines[1..]) |f, *l| {
        l.* = .{
            .key = f.key,
            .label = f.label,
            .value = try flowText(a, f),
            .verdict = vd.marginDelta(f.net(), .higher),
            .stock = "",
        };
        // What is held, floored so it never shows more than there is.
        if (f.resource) |r| {
            const have = held(world, e, r);
            l.stock = try std.fmt.allocPrint(a, "{d:.0}", .{@as(f64, @floatFromInt(@import("../fmt.zig").held_whole(have)))});
            l.stock_verdict = vd.when(have <= 0, .low);
        }
    }
    return .{ .lines = lines };
}

/// Project agent `e` and its settlement into the rail's content for this frame.
pub fn content(ctx: *uic.UiCtx, world: *const World, e: Entity) !t.StatusContent {
    return .{ .settlement = try settlement(ctx, world, e), .player = try player.project(ctx.arena, views.outlook(world, &ctx.res.game, e)) };
}
