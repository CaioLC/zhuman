//! The reads of the neighbour book (`res.zig`'s `neighbours`, held on `Sim.neighbours`): what an
//! agent holds of an item or an Act I holding and what of it is spare; the neighbours the book
//! holds, the evidence of trades that happened, how many neighbours would take a post, what they
//! offer and want, and the market's standing; the lone actor's Act I offers; and what a bundle is
//! worth to a neighbour and its verdict on a proposed deal. Each takes the book, or the part of
//! it, it reads. The MARKET view reads them, and `systems/neighbours.zig`, which seeds the book,
//! settles a deal on it, sets the player's posts and stands the Act I offers, judges a deal here
//! before it settles it and weighs a post against what the agent holds.

const std = @import("std");
const ecs = @import("../ecs.zig");
const roster = @import("../roster.zig");
const ledger = @import("./ledger.zig");
const capital = @import("./capital.zig");
const stacks = @import("./stacks.zig");
const neighbours = @import("../res.zig").neighbours;

const World = ecs.World;
const Entity = ecs.Entity;
const Agent = neighbours.Agent;
const Holding = neighbours.Holding;
const Offers = neighbours.Offers;
const Market = neighbours.Market;
const items = neighbours.items;
const item_count = neighbours.item_count;
const coin = neighbours.coin;
const bundle_len = neighbours.bundle_len;

// ============================ What an agent holds ================================

/// How much of item `i` (`items`) the agent holds.
pub fn heldItem(w: *const World, e: Entity, cat: *const roster.Catalog, i: usize) f32 {
    const item = ledger.item(cat, items[i]) orelse return 0;
    return switch (item) {
        .resource => |r| ledger.balance(w, e, r),
        .good => |gi| stacks.amount(w, e, gi),
        .building => |bi| @floatFromInt(capital.buildingCount(w, e, bi)),
    };
}

/// How much of holding `h` (`Holding`) the agent holds: a stock on the ledger, a good as its
/// count.
pub fn heldOf(w: *const World, e: Entity, h: Holding) f32 {
    return switch (h) {
        .food => ledger.balance(w, e, .food),
        .biomass => ledger.balance(w, e, .biomass),
        .good => |gi| stacks.amount(w, e, gi),
    };
}

/// The units of `h` the agent may offer (`Holding.spare` over what it holds).
pub fn spareOf(w: *const World, e: Entity, h: Holding) f32 {
    return h.spare(heldOf(w, e, h));
}

// ============================ The book ================================

/// The neighbours the book holds.
pub fn peopleOf(m: *const Market) []const Agent {
    return m.agents[0..m.n];
}

/// The lowest, highest and latest coin paid per unit of `item`, from trades that happened.
pub fn evidence(m: *const Market, item: usize) ?struct { lo: u16, hi: u16, last: u16 } {
    var lo: u16 = std.math.maxInt(u16);
    var hi: u16 = 0;
    var last: ?u16 = null;
    for (m.history[0..m.history_len]) |h| {
        if (h.item != item) continue;
        lo = @min(lo, h.coin);
        hi = @max(hi, h.coin);
        last = h.coin;
    }
    const l = last orelse return null;
    return .{ .lo = lo, .hi = hi, .last = l };
}

/// Neighbours whose bid would take a sell post of `item` at `price`.
pub fn buyersFor(m: *const Market, item: usize, price: u16) u32 {
    var n: u32 = 0;
    for (peopleOf(m)) |a| n += @intFromBool(a.buys[item] > 0 and a.bid[item] >= price);
    return n;
}

/// Neighbours whose ask would fill a buy post of `item` at `price`.
pub fn sellersFor(m: *const Market, item: usize, price: u16) u32 {
    var n: u32 = 0;
    for (peopleOf(m)) |a| n += @intFromBool(a.sells[item] > 0 and a.ask[item] <= price);
    return n;
}

/// Units of `item` neighbours offer, and how many offer it.
pub fn offered(m: *const Market, item: usize) struct { units: u32, by: u32 } {
    var units: u32 = 0;
    var by: u32 = 0;
    for (peopleOf(m)) |a| if (a.sells[item] > 0) {
        units += a.sells[item];
        by += 1;
    };
    return .{ .units = units, .by = by };
}

/// Units of `item` neighbours want, and how many want it.
pub fn wanted(m: *const Market, item: usize) struct { units: u32, by: u32 } {
    var units: u32 = 0;
    var by: u32 = 0;
    for (peopleOf(m)) |a| if (a.buys[item] > 0) {
        units += a.buys[item];
        by += 1;
    };
    return .{ .units = units, .by = by };
}

/// Every offer and want standing on the market: an offer is one neighbour selling one item,
/// one item the player posts to sell or one holding the lone actor offers in Act I, a want
/// one neighbour still wanting one item or one item the player posts to buy.
pub fn standing(m: *const Market) struct { offers: u32, wants: u32 } {
    var offers: u32 = offerCount(&m.act_one);
    var wants: u32 = 0;
    for (peopleOf(m)) |a| for (0..item_count) |i| {
        offers += @intFromBool(a.sells[i] > 0);
        wants += @intFromBool(a.buys[i] > 0);
    };
    for (m.sell_posts, m.buy_posts) |s, b| {
        offers += @intFromBool(s.qty > 0);
        wants += @intFromBool(b.qty > 0);
    }
    return .{ .offers = offers, .wants = wants };
}

// ============================ The Act I offers ================================

/// The units of `h` the lone actor offers.
pub fn offerOf(o: *const Offers, h: Holding) u16 {
    return o.qty[h.key()];
}

/// How many holdings are offered.
pub fn offerCount(o: *const Offers) u32 {
    var n: u32 = 0;
    for (o.qty) |q| n += @intFromBool(q > 0);
    return n;
}

/// How many units are offered, over every holding.
pub fn offerUnits(o: *const Offers) u32 {
    var n: u32 = 0;
    for (o.qty) |q| n += q;
    return n;
}

// ============================ A neighbour's valuation ================================

/// What a bundle is worth to `a`, in coin: coin at face, items at the neighbour's own value.
pub fn valueOf(a: Agent, bundle: [bundle_len]u16) u32 {
    var total: u32 = bundle[coin];
    for (0..item_count) |i| total += @as(u32, bundle[i]) * a.value(i);
    return total;
}

/// Whether `a` wants any of what the player holds spare.
pub fn wantsAny(a: Agent, spare: [item_count]f32) bool {
    for (0..item_count) |i| if (a.buys[i] > 0 and spare[i] >= 1) return true;
    return false;
}

/// A neighbour's answer to a proposed deal (`verdict`).
pub const Verdict = union(enum) {
    /// Nothing on one side.
    idle,
    /// The neighbour buys none of what the player offers, and no coin is offered.
    refuse,
    accept,
    /// The neighbour would want about `more` more of `item`.
    counter: struct { item: usize, more: u32 },
};

/// Judge a proposed deal in `a`'s own valuation: the player gives `give`, takes `take`.
pub fn verdict(a: Agent, give: [bundle_len]u16, take: [bundle_len]u16, spare: [item_count]f32) Verdict {
    var gives = false;
    var takes = false;
    for (give) |q| gives = gives or q > 0;
    for (take) |q| takes = takes or q > 0;
    if (!gives or !takes) return .idle;
    if (!wantsAny(a, spare) and give[coin] == 0) return .refuse;
    const gain = valueOf(a, give);
    const cost = valueOf(a, take);
    if (gain >= cost) return .accept;
    // Counter in the first item the player gives, else the first the neighbour buys.
    const item = blk: {
        for (0..item_count) |i| if (give[i] > 0) break :blk i;
        for (0..item_count) |i| if (a.buys[i] > 0) break :blk i;
        break :blk 0;
    };
    const per = @max(1, a.value(item));
    return .{ .counter = .{ .item = item, .more = (cost - gain + per - 1) / per } };
}
