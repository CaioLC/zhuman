//! The research handler: `Research` intents establish a technology on the agent's board
//! (`rules/research.research`) and pay its cost from the ledger in the same function, so the
//! board and the ledger have one writer. A refused intent changes nothing and is answered by
//! `Refused`; one that establishes the tile emits `Researched` with the tiles it opened.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const board_rule = @import("../rules/research.zig");
const ledger = @import("../rules/ledger.zig");
const roster = @import("../kernel/roster.zig");

const World = ecs.World;
const Reason = events.Refused.Reason;

/// The resources a research cost names, read from the ledger as whole units.
const wedges = [_]roster.Resource{ .food, .fiber, .fuel, .metal, .minerals, .biomass };

/// The tiles `Researched.newly` can name, one bit each by catalog index.
const newly_bits = @bitSizeOf(@FieldType(events.Researched, "newly"));

pub fn research(
    w: *World,
    cat: *const roster.Catalog,
    intents: ecs.EventReader(events.Research, .research),
    done: ecs.EventWriter(events.Researched),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (intents.next()) |it| {
        var fact: events.Researched = .{ .agent = it.agent, .ti = it.ti };
        if (establish(w, cat, it, &fact.newly)) |reason| {
            _ = refused.push(.{ .agent = it.agent, .intent = .research, .reason = reason });
        } else {
            _ = done.push(fact);
        }
    }
}

/// Establish `it.ti` on the agent's board and pay for it, setting `newly` to the tiles that
/// became available; on any failure return the reason and change nothing.
fn establish(w: *World, cat: *const roster.Catalog, it: events.Research, newly: *u64) ?Reason {
    const board = w.get(it.agent, comp.Research) orelse return .no_board;
    if (it.ti >= cat.technologies.len) return .unavailable;

    var bal = board_rule.Balances{};
    for (wedges) |r| bal.set(r, @intFromFloat(@max(0, @floor(ledger.balance(w, it.agent, r)))));
    var before: u64 = 0;
    for (0..@min(cat.technologies.len, newly_bits)) |i| if (board.state[i] == .available) {
        before |= @as(u64, 1) << @intCast(i);
    };
    switch (board_rule.research(cat, board, it.ti, &bal)) {
        .not_available => return .unavailable,
        .unaffordable => return .unaffordable,
        .researched => {},
    }
    for (std.enums.values(roster.Resource)) |r| {
        const n = board_rule.costOf(&cat.technologies[it.ti], r);
        if (n > 0) _ = ledger.move(w, it.agent, r, -@as(f32, @floatFromInt(n)));
    }
    newly.* = 0;
    for (0..@min(cat.technologies.len, newly_bits)) |i| {
        const bit = @as(u64, 1) << @intCast(i);
        if (board.state[i] == .available and before & bit == 0) newly.* |= bit;
    }
    return null;
}
