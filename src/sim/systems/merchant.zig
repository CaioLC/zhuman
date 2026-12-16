//! The Act II Coin Merchant: its lots, the update system that runs its visits on the sim clock
//! (`tickMerchant`), and the handler for `MerchantDeal`. The visit, and the lots sold in
//! it, live on `Sim.merchant`; a deal revalidates against them and moves both sides here, in one
//! function. A refused deal changes nothing and is answered by `Refused`; one that settles emits
//! `Traded{ .with = .merchant }`.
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
const roster = @import("../roster.zig");
const res_mod = @import("../res.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Resources = res_mod.Resources;
const Reason = events.Refused.Reason;
const MerchantVisit = res_mod.market.MerchantVisit;
const MerchantSchedule = res_mod.market.MerchantSchedule;
const Event = res_mod.market.Event;

// —— The merchant's lots (a stand-in) ————————————————————————————————————————————————
// The merchant's finite lots, priced in the stub Coin and authored here in place of a stock and
// a valuation of the merchant's own (`docs/roadmap.md`). A term names a `Resource` or
// a good by catalog id; a lot is one unit of trade, scaled linearly by the lots taken. `stock`
// is the lots dealt per visit: what the merchant carries of a BUY lot, what it takes of a SELL
// lot. The coin side is the board's price, scaled by the lot's price level (`amount`).

pub const MerchantTerm = struct { item: []const u8, n: f32 };

pub const MerchantLot = struct {
    id: u32,
    sell: bool = false,
    lot: []const u8,
    /// A note on the lot itself. A BUY lot of a good shows the good's roster `effect` instead
    /// (`effectOf`), so it carries none here.
    effect: []const u8 = "",
    price: []const MerchantTerm,
    receive: []const MerchantTerm,
    stock: u32,
    consequence: []const u8 = "",
};

pub const lots = [_]MerchantLot{
    .{ .id = 1, .lot = "Fiber \u{00d7}6", .price = &.{.{ .item = "coin", .n = 5 }}, .receive = &.{.{ .item = "fiber", .n = 6 }}, .stock = 3 },
    .{ .id = 2, .lot = "Minerals \u{00d7}5", .price = &.{.{ .item = "coin", .n = 7 }}, .receive = &.{.{ .item = "minerals", .n = 5 }}, .stock = 2 },
    .{ .id = 3, .lot = "Fuel \u{00d7}4", .price = &.{.{ .item = "coin", .n = 8 }}, .receive = &.{.{ .item = "fuel", .n = 4 }}, .stock = 2 },
    .{ .id = 4, .lot = "Metal \u{00d7}3", .price = &.{.{ .item = "coin", .n = 12 }}, .receive = &.{.{ .item = "metal", .n = 3 }}, .stock = 2 },
    .{ .id = 5, .lot = "Food \u{00d7}10", .effect = "preserved, keeps well", .price = &.{.{ .item = "coin", .n = 8 }}, .receive = &.{.{ .item = "food", .n = 10 }}, .stock = 3 },
    .{ .id = 6, .lot = "Materials \u{00d7}15", .effect = "baled fibre", .price = &.{.{ .item = "coin", .n = 5 }}, .receive = &.{.{ .item = "biomass", .n = 15 }}, .stock = 4 },
    .{ .id = 7, .lot = "Brick \u{00d7}4", .price = &.{.{ .item = "coin", .n = 9 }}, .receive = &.{.{ .item = "brick", .n = 4 }}, .stock = 2 },
    .{ .id = 8, .lot = "Glass \u{00d7}1", .price = &.{.{ .item = "coin", .n = 22 }}, .receive = &.{.{ .item = "glass", .n = 1 }}, .stock = 1 },
    .{ .id = 9, .lot = "Pick axe \u{00d7}1", .price = &.{.{ .item = "coin", .n = 26 }}, .receive = &.{.{ .item = "pick_axe", .n = 1 }}, .stock = 2 },
    .{ .id = 10, .lot = "Fishing net \u{00d7}1", .price = &.{.{ .item = "coin", .n = 18 }}, .receive = &.{.{ .item = "fish_net", .n = 1 }}, .stock = 1, .consequence = "Fishing costs less and catches more." },
    .{ .id = 11, .lot = "Carpenter bench \u{00d7}1", .price = &.{.{ .item = "coin", .n = 60 }}, .receive = &.{.{ .item = "carpenter_bench", .n = 1 }}, .stock = 1 },
    .{ .id = 101, .sell = true, .lot = "Materials \u{00d7}6", .price = &.{.{ .item = "biomass", .n = 6 }}, .receive = &.{.{ .item = "coin", .n = 5 }}, .stock = 4 },
    .{ .id = 102, .sell = true, .lot = "Food \u{00d7}8", .price = &.{.{ .item = "food", .n = 8 }}, .receive = &.{.{ .item = "coin", .n = 4 }}, .stock = 4 },
    .{ .id = 103, .sell = true, .lot = "Fuel \u{00d7}4", .price = &.{.{ .item = "fuel", .n = 4 }}, .receive = &.{.{ .item = "coin", .n = 6 }}, .stock = 4 },
    .{ .id = 104, .sell = true, .lot = "Minerals \u{00d7}3", .price = &.{.{ .item = "minerals", .n = 3 }}, .receive = &.{.{ .item = "coin", .n = 4 }}, .stock = 4 },
    .{ .id = 105, .sell = true, .lot = "Metal \u{00d7}3", .price = &.{.{ .item = "metal", .n = 3 }}, .receive = &.{.{ .item = "coin", .n = 9 }}, .stock = 4 },
    .{ .id = 106, .sell = true, .lot = "Fiber \u{00d7}5", .effect = "spun this morning", .price = &.{.{ .item = "fiber", .n = 5 }}, .receive = &.{.{ .item = "coin", .n = 3 }}, .stock = 4 },
    .{ .id = 107, .sell = true, .lot = "Forge \u{00d7}1", .price = &.{.{ .item = "forge", .n = 1 }}, .receive = &.{.{ .item = "coin", .n = 30 }}, .stock = 1, .consequence = "A spare goes first; the forge you use keeps its verb." },
    .{ .id = 108, .sell = true, .lot = "Firepit \u{00d7}1", .price = &.{.{ .item = "firepit", .n = 1 }}, .receive = &.{.{ .item = "coin", .n = 7 }}, .stock = 2 },
};

comptime {
    // `Sim.merchant.taken` is sized in `res.zig`, which does not import this system.
    std.debug.assert(lots.len == res_mod.market.merchant_lot_count);
}

/// The item lot `i` deals in: what a BUY lot hands over, what a SELL lot takes.
fn itemOf(comptime i: usize) []const u8 {
    return if (lots[i].sell) lots[i].price[0].item else lots[i].receive[0].item;
}

/// For each lot, the first lot of its item: where the item's price level is kept, so a BUY lot
/// and the SELL lot of the same item move together and the spread between them holds.
pub const group_of: [lots.len]u8 = blk: {
    @setEvalBranchQuota(20_000);
    var g: [lots.len]u8 = undefined;
    for (0..lots.len) |i| {
        g[i] = i;
        for (0..i) |j| if (std.mem.eql(u8, itemOf(i), itemOf(j))) {
            g[i] = g[j];
            break;
        };
    }
    break :blk g;
};

/// Lot `i`'s price level this visit.
pub fn levelOf(visit: *const MerchantVisit, i: usize) i8 {
    return visit.level[group_of[i]];
}

/// What one of lot `i`'s terms moves this visit: a coin term at the lot's price level, any
/// other as authored.
pub fn amount(visit: *const MerchantVisit, i: usize, term: MerchantTerm) f32 {
    return if (std.mem.eql(u8, term.item, "coin")) market.priced(term.n, levelOf(visit, i)) else term.n;
}

/// The effect text lot `i` shows: a BUY lot of a good reads the good's roster `copy`, any
/// other lot its own note, which may be empty.
pub fn effectOf(cat: *const roster.Catalog, i: usize) []const u8 {
    const lot = &lots[i];
    if (!lot.sell) if (ledger.item(cat, lot.receive[0].item)) |item| switch (item) {
        .good => |gi| return cat.goods[gi].copy,
        .resource, .building => {},
    };
    return lot.effect;
}

/// Lot `i`'s stock left this visit.
pub fn stockLeft(visit: *const MerchantVisit, i: usize) ?u32 {
    return lots[i].stock -| visit.taken[i];
}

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

/// Advance the merchant's visit by `dt`; a departure and a return are facts. A departure is when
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
    intents: ecs.EventReader(events.MerchantDeal, .merchant),
    traded: ecs.EventWriter(events.Traded),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (intents.next()) |it| {
        if (deal(w, res, it)) |reason| {
            _ = refused.push(.{ .agent = it.agent, .intent = .merchant_deal, .reason = reason });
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
