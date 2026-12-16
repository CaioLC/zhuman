//! The Exchange: Act II's milestone, its price, the rule that unlocks it, and the handler for
//! `RaiseExchange`. Raising it pays the price from the ledger and stands it; the settlement then
//! reads as Act III. A refused raise changes nothing and is answered by `Refused`; one that
//! stands emits `ExchangeRaised`.

const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const ledger = @import("../queries/ledger.zig");
const ledger_sys = @import("./ledger.zig");
const roster = @import("../roster.zig");
const res_mod = @import("../res.zig");

const World = ecs.World;
const Reason = events.Refused.Reason;

/// The Exchange's price, the prototype's (`act-ii.html`).
pub const cost = [_]struct { roster.Resource, f32 }{ .{ .biomass, 80 }, .{ .minerals, 40 }, .{ .metal, 24 } };

/// The population the Exchange waits on: strictly more than this many people.
pub const people_needed: f32 = 500;

/// Where the Exchange stands: locked until its conditions are met, unfunded while an input is
/// short, ready to raise, then done.
pub const Lifecycle = enum { locked, unfunded, ready, done };

/// The Exchange's lifecycle: standing once raised; locked until the settlement is strictly
/// more than 500 people; then unfunded while any input is short.
pub fn lifecycle(standing: bool, people: f32, short_kinds: u32) Lifecycle {
    if (standing) return .done;
    if (!(people > people_needed)) return .locked;
    return if (short_kinds > 0) .unfunded else .ready;
}

/// How many of the price's inputs the agent holds too little of.
pub fn shortKinds(w: *const World, e: ecs.Entity) u32 {
    var n: u32 = 0;
    for (cost) |c| n += @intFromBool(ledger.balance(w, e, c[0]) < c[1]);
    return n;
}

pub fn raise_exchange(
    w: *World,
    sim: *res_mod.Sim,
    intents: ecs.EventReader(events.RaiseExchange, .exchange),
    raised: ecs.EventWriter(events.ExchangeRaised),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (intents.next()) |it| {
        const reason: ?Reason = switch (lifecycle(sim.exchange.standing, sim.population, shortKinds(w, it.agent))) {
            .done => .already_standing,
            .locked => .locked,
            .unfunded => .short,
            .ready => null,
        };
        if (reason) |r| {
            _ = refused.push(.{ .agent = it.agent, .intent = .raise_exchange, .reason = r });
            continue;
        }
        for (cost) |c| _ = ledger_sys.move(w, it.agent, c[0], -c[1]);
        sim.exchange.standing = true;
        _ = raised.push(.{ .agent = it.agent });
    }
}
