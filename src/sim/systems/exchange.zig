//! The Exchange: Act II's milestone, and the handler for `RaiseExchange`. Its price and the
//! population it waits on are `market.zig`'s `exchange`, and where it stands is read in
//! `queries/exchange.zig`. Raising it pays the price from the agent's goods (`ledger_sys.pay`) and
//! stands it; the settlement then reads as Act III. A refused raise changes nothing and is answered by `Refused`; one that
//! stands emits `ExchangeRaised`.

const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const exchange = @import("../queries/exchange.zig");
const ledger_sys = @import("./ledger.zig");
const res_mod = @import("../res.zig");
const market_mod = @import("../market.zig");
const roster = @import("../formats/roster.zig");

const World = ecs.World;
const Reason = events.Refused.Reason;
const cost = market_mod.exchange.cost;

pub fn raise_exchange(
    w: *World,
    sim: *res_mod.Sim,
    cat: *const roster.Catalog,
    raise_exchanges: ecs.EventReader(events.RaiseExchange, .exchange),
    raised: ecs.EventWriter(events.ExchangeRaised),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (raise_exchanges.next()) |it| {
        const reason: ?Reason = switch (exchange.lifecycle(sim.exchange.standing, sim.population, exchange.shortKinds(w, it.agent))) {
            .done => .already_standing,
            .locked => .locked,
            .unfunded => .short,
            .ready => null,
        };
        if (reason) |r| {
            _ = refused.push(.{ .agent = it.agent, .event = .raise_exchange, .reason = r });
            continue;
        }
        _ = ledger_sys.pay(w, it.agent, cat, &cost, 1);
        sim.exchange.standing = true;
        _ = raised.push(.{ .agent = it.agent });
    }
}
