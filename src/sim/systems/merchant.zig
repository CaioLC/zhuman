//! The Act II Coin Merchant: the update system that runs its visits on the sim clock
//! (`tickMerchant`), and the handler for `MerchantDeal`. Its lots are `market.zig`'s
//! `merchant.lots`, and what a lot reads against the visit (its price level, its amounts, its
//! stock left) is `queries/merchant.zig`. The visit, and the lots sold in it, live on
//! `Sim.merchant`; a deal revalidates against them and moves both sides here, in one function. A
//! refused deal changes nothing and is answered by `Refused`; one that settles emits
//! `Traded{ .with = .merchant }`.
//!
//! A lot's term names a stockpile (`food`, `biomass` …, a field of `roster.Cost`), a good or a
//! building by its tag's name, or coin, which is neither (`Kind`). What the agent gives is paid
//! from its goods (`ledger_sys.pay`): a stockpile across the goods that count toward it, a good by
//! its tag. A good it receives it owns (`capital.acquire`). Coin, and a stockpile handed to the
//! agent, are the trade's stockpile side, which is unbuilt (CAT-04). A building is raised, never
//! traded: a lot that names one checks the agent holds it and moves nothing of it.
//!
//! Within a visit every lot is finite and its coin price fixed. The merchant remembers the visit
//! when the cart leaves (`remember`): the lots of one item share a price level, rolled against
//! the lots dealt of it, whoever the agent was (`market.reprice`).

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const market = @import("../queries/market.zig");
const ledger = @import("../queries/ledger.zig");
const ledger_sys = @import("./ledger.zig");
const capital = @import("./capital.zig");
const res_mod = @import("../res.zig");
// The reads of `queries/merchant.zig`, named one by one, since the module's own name is this
// file's `merchant` system.
const amount = @import("../queries/merchant.zig").amount;
const stockLeft = @import("../queries/merchant.zig").stockLeft;

const World = ecs.World;
const Entity = ecs.Entity;
const Resources = res_mod.Resources;
const Reason = events.Refused.Reason;
const MerchantVisit = res_mod.market.MerchantVisit;
const MerchantSchedule = res_mod.market.MerchantSchedule;
const Event = res_mod.market.Event;
const MerchantTerm = res_mod.merchant.MerchantTerm;
const lots = res_mod.merchant.lots;
const group_of = res_mod.merchant.group_of;

/// The visit is over: roll each item's price level against the lots dealt of it. What agents
/// took of its BUY lots is the flow out, what they brought to its SELL lots the flow in.
pub fn remember(visit: *MerchantVisit, rng: std.Random) void {
    for (0..lots.len) |g| {
        if (group_of[g] != g) continue;
        var flow = res_mod.market.Flow{ .sells = false, .buys = false };
        for (lots, 0..) |lot, i| {
            if (group_of[i] != g) continue;
            if (lot.sell) {
                flow.buys = true;
                flow.in += visit.taken[i];
            } else {
                flow.sells = true;
                flow.out += visit.taken[i];
            }
        }
        visit.level[g] = market.reprice(visit.level[g], flow, rng);
    }
}

// —— The visits ————————————————————————————————————————————————————————————————————————

/// Advance the merchant by `dt` seconds; a departure and a return are its `Event`s.
fn tickMerchant(v: *MerchantVisit, dt: f32, sched: MerchantSchedule, spd: f32) Event {
    if (v.remaining < 0) v.remaining = sched.stay_days * spd;
    v.remaining -= dt;
    if (v.remaining > 0) return .none;
    if (v.present) {
        v.present = false;
        v.remaining = sched.away_days * spd;
        return .departed;
    }
    v.present = true;
    v.id += 1;
    v.remaining = sched.stay_days * spd;
    return .arrived;
}

/// Advance the merchant's visit by `dt`; a departure and a return are events. A departure is when
/// the merchant takes stock of the visit (`remember`); a return is a new visit with its lots
/// restocked.
pub fn merchant(
    sim: *res_mod.Sim,
    time: *const res_mod.Time,
    cfg: *const res_mod.Config,
    arrived: ecs.EventWriter(events.Arrived),
    departed: ecs.EventWriter(events.Departed),
) void {
    switch (tickMerchant(&sim.merchant, time.dt, .{}, cfg.secs_per_day)) {
        .none => {},
        .arrived => {
            sim.merchant.taken = @splat(0);
            _ = arrived.push(.{ .who = .merchant });
        },
        .departed => {
            remember(&sim.merchant, sim.prng.random());
            _ = departed.push(.{ .who = .merchant });
        },
    }
}

// —— The deal ——————————————————————————————————————————————————————————————————————————

pub fn merchant_deal(
    w: *World,
    res: *Resources,
    merchant_deals: ecs.EventReader(events.MerchantDeal, .merchant),
    traded: ecs.EventWriter(events.Traded),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (merchant_deals.next()) |it| {
        if (deal(w, res, it)) |reason| {
            _ = refused.push(.{ .agent = it.agent, .event = .merchant_deal, .reason = reason });
        } else {
            _ = traded.push(.{
                .agent = it.agent,
                .with = .merchant,
                .direction = if (lots[it.lot].sell) .sell else .buy,
                .lot = it.lot,
                .lots = it.lots,
            });
        }
    }
}

/// Revalidate `it` against the visit and the agent's holdings; on any failure return the reason
/// and change nothing, else move both sides and mark the lots taken.
fn deal(w: *World, res: *Resources, it: events.MerchantDeal) ?Reason {
    // A standing Exchange never leaves; the cart does.
    if (!res.sim.exchange.standing and !market.merchantDealable(&res.sim.merchant)) return .departed;
    if (it.lot >= lots.len) return .unavailable;
    if (it.lots == 0) return .sold_out;
    const rec = &lots[it.lot];
    if (stockLeft(&res.sim.merchant, it.lot)) |left| if (left < it.lots) return .sold_out;
    const scale: f32 = @floatFromInt(it.lots);
    for (rec.price) |term| {
        const item = ledger.item(&res.catalog, term.item) orelse continue;
        if (ledger.heldItem(w, it.agent, item) < amount(&res.sim.merchant, it.lot, term) * scale) {
            return if (item == .good) .not_owned else .unaffordable;
        }
    }
    moveSide(w, it.agent, res, it.lot, rec.price, scale, -1);
    moveSide(w, it.agent, res, it.lot, rec.receive, scale, 1);
    res.sim.merchant.taken[it.lot] +|= @intCast(@min(it.lots, std.math.maxInt(u16)));
    return null;
}

/// Move one side of a deal of lot `li` at `scale` lots: `sign` −1 pays out, +1 receives.
/// Resources move on the ledger; goods through `capital`, so an effect lands or leaves once.
fn moveSide(w: *World, e: Entity, res: *Resources, li: usize, terms: []const MerchantTerm, scale: f32, sign: f32) void {
    for (terms) |term| {
        const item = ledger.item(&res.catalog, term.item) orelse continue;
        const n = amount(&res.sim.merchant, li, term) * scale;
        switch (item) {
            .resource => |r| _ = ledger_sys.move(w, e, r, sign * n),
            .good => |gi| {
                const units: u32 = @intFromFloat(@round(n));
                if (sign > 0) capital.acquire(w, e, res, gi, units) else _ = capital.release(w, e, res, gi, units);
            },
            // A building is raised, never traded.
            .building => {},
        }
    }
}
