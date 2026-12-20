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
const tags = @import("../tags.zig");
const market = @import("../queries/market.zig");
const ledger = @import("../queries/ledger.zig");
const holdings = @import("../queries/holdings.zig");
const ledger_sys = @import("./ledger.zig");
const capital = @import("./capital.zig");
const res_mod = @import("../res.zig");
const market_mod = @import("../market.zig");
const roster = @import("../roster.zig");
// The reads of `queries/merchant.zig`, named one by one, since the module's own name is this
// file's `merchant` system.
const amount = @import("../queries/merchant.zig").amount;
const stockLeft = @import("../queries/merchant.zig").stockLeft;

const World = ecs.World;
const Entity = ecs.Entity;
const Tag = ecs.Tag;
const Resources = res_mod.Resources;
const Reason = events.Refused.Reason;
const Visit = market_mod.merchant.Visit;
const Schedule = market_mod.merchant.Schedule;
const Event = market_mod.Event;
const lots = market_mod.merchant.lots;
const group_of = market_mod.merchant.group_of;

/// The visit is over: roll each item's price level against the lots dealt of it. What agents
/// took of its BUY lots is the flow out, what they brought to its SELL lots the flow in.
pub fn remember(visit: *Visit, rng: std.Random) void {
    for (0..lots.len) |g| {
        if (group_of[g] != g) continue;
        var flow = market_mod.Flow{ .sells = false, .buys = false };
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
fn tickMerchant(v: *Visit, dt: f32, sched: Schedule, spd: f32) Event {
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
    const cat = &res.catalog;
    const scale: f32 = @floatFromInt(it.lots);
    var lines: [max_terms]roster.ItemAmount = undefined;
    const price = costOf(cat, &res.sim.merchant, it.lot, rec.price, &lines);
    if (ledger.shortGood(w, it.agent, cat, &price, scale) != null) return .not_owned;
    if (ledger.short(w, it.agent, cat, &price, scale)) return .unaffordable;
    for (rec.price) |term| switch (kindOf(cat, term.name) orelse continue) {
        .building => |t| if (holdings.amount(w, it.agent, t) < term.n * scale) return .unaffordable,
        // The trade's coin side is unbuilt (ACT2-02: the market rework).
        .coin => if (ledger.balance(w, it.agent, term.name) < amount(&res.sim.merchant, it.lot, term) * scale) return .unaffordable,
        .stockpile, .good => {},
    };

    const paid = ledger_sys.pay(w, it.agent, cat, &price, scale);
    if (ledger.hasGood(&paid)) capital.goodsMoved(w, it.agent, res);
    for (rec.price) |term| switch (kindOf(cat, term.name) orelse continue) {
        // The trade's coin side is unbuilt (ACT2-02: the market rework).
        .coin => _ = ledger_sys.move(w, it.agent, term.name, -amount(&res.sim.merchant, it.lot, term) * scale),
        .stockpile, .good, .building => {},
    };
    receive(w, it.agent, res, it.lot, rec.receive, scale);
    res.sim.merchant.taken[it.lot] +|= @intCast(@min(it.lots, std.math.maxInt(u16)));
    return null;
}

/// Hand agent `e` the receive side of lot `li` at `scale` lots: a good it owns from then on
/// (`capital.acquire`); a building moves nothing.
fn receive(w: *World, e: Entity, res: *Resources, li: usize, terms: []const roster.ItemAmount, scale: f32) void {
    for (terms) |term| {
        const n = amount(&res.sim.merchant, li, term) * scale;
        switch (kindOf(&res.catalog, term.name) orelse continue) {
            .good => |t| capital.acquire(w, e, res, t, @intFromFloat(@round(n))),
            .building => {},
            // The trade's stockpile side is unbuilt (ACT2-02: the market rework).
            .stockpile, .coin => _ = ledger_sys.move(w, e, term.name, n),
        }
    }
}

/// What a lot's term names: a stockpile (a field of `roster.Cost`), a good or a building by its
/// tag, or coin, which is no good.
const Kind = union(enum) { stockpile, good: Tag, building: Tag, coin };

/// What the term named `name` is, or null when it names nothing the catalog or `roster.Cost` has.
fn kindOf(cat: *const roster.Catalog, name: []const u8) ?Kind {
    if (std.mem.eql(u8, name, "coin")) return .coin;
    if (roster.find_good_named(cat, name)) |g| {
        const t = roster.tag_of(g);
        return if (g.tag(tags.Building)) .{ .building = t } else .{ .good = t };
    }
    inline for (stockpiles) |field| if (std.mem.eql(u8, field, name)) return .stockpile;
    return null;
}

/// The stockpiles a term may name: the fields of `roster.Cost` that are an amount, less the body's
/// energy and the clock's hours.
const stockpiles = blk: {
    const all = @typeInfo(roster.Cost).@"struct".field_names;
    var out: [all.len][]const u8 = undefined;
    var n: usize = 0;
    for (all) |field| {
        if (@FieldType(roster.Cost, field) != f32 or std.mem.eql(u8, field, "energy") or std.mem.eql(u8, field, "hours")) continue;
        out[n] = field;
        n += 1;
    }
    const fixed = out[0..n].*;
    break :blk fixed;
};

/// The most terms one side of a lot names.
const max_terms = blk: {
    var m: usize = 0;
    for (lots) |lot| m = @max(m, lot.price.len, lot.receive.len);
    break :blk m;
};

/// What a payment takes of `terms`, lot `li`'s price side at one lot: each stockpile, and each good
/// as an item line in `lines`. Coin and a building are no part of it.
fn costOf(cat: *const roster.Catalog, visit: *const Visit, li: usize, terms: []const roster.ItemAmount, lines: *[max_terms]roster.ItemAmount) roster.Cost {
    var c = roster.Cost{};
    var n: usize = 0;
    for (terms) |term| switch (kindOf(cat, term.name) orelse continue) {
        .stockpile => inline for (stockpiles) |field| {
            if (std.mem.eql(u8, field, term.name)) @field(c, field) += amount(visit, li, term);
        },
        .good => {
            lines[n] = .{ .name = term.name, .n = amount(visit, li, term) };
            n += 1;
        },
        .building, .coin => {},
    };
    c.items = lines[0..n];
    return c;
}
