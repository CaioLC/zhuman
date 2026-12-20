//! The reads of the passerby's encounter and the Coin Merchant's visit (`market.zig`): a
//! trader's price levels and the roll that moves them, what the satchel holds and what the
//! passerby still takes, the board's prices and the quotes it posts, a quote's refusal against the
//! live encounter, and whether the merchant's cart is here. Each takes the state it reads as an
//! argument. The passerby and merchant systems advance the visits (`systems/passerby.zig`,
//! `systems/merchant.zig`), and `barter.resolve` revalidates a quote here before it moves the
//! goods.

const std = @import("std");
const market = @import("../market.zig");
const Config = @import("../formats/config.zig").Config;

const Ware = market.Ware;
const Encounter = market.Encounter;
const Flow = market.Flow;
const Bundle = market.Bundle;
const Quote = market.Quote;
const Refusal = market.Refusal;
const max_level = market.max_level;
const passerby_swing = market.passerby_swing;

// ============================ A trader's memory ================================
//
// A price level as the multiplier it puts on the board, and the roll that moves it against the
// lots traded in a visit. Shared by the passerby and the Coin Merchant, and blind to who traded.

/// The price multiplier at `level`: 0.6 at the floor, 1 on the board, 1.4 at the ceiling.
pub fn modifier(level: i8) f32 {
    return 1.0 + 0.1 * @as(f32, @floatFromInt(std.math.clamp(level, -max_level, max_level)));
}

/// A board amount at `level`, to the hundredth.
pub fn priced(base: f32, level: i8) f32 {
    return @round(base * modifier(level) * 100) / 100;
}

/// The chance a trader reprices a ware after `lots` of it moved in one visit: none for none,
/// rising with each lot and never certain.
pub fn noticed(cfg: *const Config, lots: u32) f32 {
    return 1.0 - std.math.pow(f32, 1.0 - cfg.notice_per_lot, @floatFromInt(lots));
}

/// A ware's level after a visit of `flow`. Two independent rolls. What the trader sells: lots
/// taken raise the level with chance `noticed`, none taken lower it with chance `Config.notice_idle`.
/// What the trader buys: lots brought lower it, none brought raise it, by the same chances. One
/// step a roll, clamped to `max_level`.
pub fn reprice(cfg: *const Config, level: i8, flow: Flow, rng: std.Random) i8 {
    var l: i8 = level;
    if (flow.sells) {
        if (flow.out > 0) {
            if (rng.float(f32) < noticed(cfg, flow.out)) l += 1;
        } else if (rng.float(f32) < cfg.notice_idle) l -= 1;
    }
    if (flow.buys) {
        if (flow.in > 0) {
            if (rng.float(f32) < noticed(cfg, flow.in)) l -= 1;
        } else if (rng.float(f32) < cfg.notice_idle) l += 1;
    }
    return std.math.clamp(l, -max_level, max_level);
}

// ============================ The passerby's encounter ============================

/// Whether a deal can be opened right now — only while the passerby is actually present.
/// The UI gates the TRADE action on this; tab visibility never enters into it.
pub fn dealable(enc: *const Encounter) bool {
    return enc.phase == .present;
}

/// The amount of `w` still in the satchel this visit.
pub fn stockOf(enc: *const Encounter, w: Ware) f32 {
    return enc.stock[@backingInt(w)];
}

/// Lots of `w` sold to the passerby this visit.
pub fn soldOf(enc: *const Encounter, w: Ware) u16 {
    return enc.sold[@backingInt(w)];
}

/// The price level of `w`: food's for food and materials, a tool's own, within
/// `passerby_swing`.
pub fn levelOf(enc: *const Encounter, w: Ware) i8 {
    return std.math.clamp(enc.level[@backingInt(if (w == .biomass) Ware.food else w)], -passerby_swing, passerby_swing);
}

/// The lots of `w` the passerby still takes this visit.
pub fn wantsLeft(enc: *const Encounter, w: Ware) u16 {
    return wanted(w) -| soldOf(enc, w);
}

/// Whether the satchel holds `n` of `w` (a hair of float slack, so a quote built from the
/// satchel's own amount is never refused by rounding).
pub fn holds(enc: *const Encounter, w: Ware, n: f32) bool {
    return stockOf(enc, w) + 1e-4 >= n;
}

// ============================ A quote against the encounter ======================

/// Whether quote `q` is takeable against a live encounter and the agent's stockpiles.
/// `food`/`biomass` are the agent's, each the total of the goods that count toward it
/// (`holdings.total`); a sell also needs the agent to own the good, which the caller checks
/// (`barter.resolve`). The satchel must hold everything the passerby is to hand over. Returns the
/// specific `Refusal`.
pub fn refusal(q: *const Quote, enc: *const Encounter, food: f32, biomass: f32) Refusal {
    if (!dealable(enc)) return .departed;
    if (q.rev != enc.id) return .stale;
    if (q.stock == 0) return .sold_out;
    for (q.receive.slice()) |l| if (!holds(enc, l.item, l.qty)) return .sold_out;
    // Affordability: the agent must hold every Food/Biomass line on the give side.
    if (q.give.qtyOf(.food) > food) return .unaffordable;
    if (q.give.qtyOf(.biomass) > biomass) return .unaffordable;
    return .none;
}

pub fn takeable(q: *const Quote, enc: *const Encounter, food: f32, biomass: f32) bool {
    return refusal(q, enc, food, biomass) == .none;
}

// ============================ The passerby's board ==========================
//
// The posted prices. Food and materials change hands at one rate: a food costs
// `Config.food_ask` materials to take and fetches `Config.food_bid` to give, both scaled by food's price level, so the two tabs quote the same
// exchange and a round trip loses a third at every level. A tool costs its food and materials
// scaled by its own level, and sells back for its materials alone at the same level.

/// The tool a lot waits on: the passerby offers the fishing net only to a holder of the fishing
/// rod, and the work gloves only to a holder of the hatchet. Null for every other ware.
pub fn prerequisite(w: Ware) ?Ware {
    return switch (w) {
        .fish_net => .fish_hook,
        .work_gloves => .whetstone,
        else => null,
    };
}

/// A tool's board price: the food and the materials a buy gives. Zero for food and materials.
pub fn tool_price(ware: Ware) struct { food: f32, biomass: f32 } {
    return switch (ware) {
        .food, .biomass => .{ .food = 0, .biomass = 0 },
        .fish_hook => .{ .food = 6, .biomass = 20 },
        .whetstone => .{ .food = 8, .biomass = 24 },
        .fish_net => .{ .food = 14, .biomass = 56 },
        .work_gloves => .{ .food = 10, .biomass = 36 },
        .cookpot => .{ .food = 20, .biomass = 80 },
    };
}

/// The lots of `ware` the passerby takes in one visit: as much food and materials as an actor
/// who lives by selling one of them brings, and one of each tool.
pub fn wanted(ware: Ware) u16 {
    return switch (ware) {
        .food => 60,
        .biomass => 12,
        else => 1,
    };
}

/// What the passerby pays for one sell lot of `ware` this visit: materials for a food or a
/// tool, food for a lot of 3 materials. Fixed for the visit.
pub fn sell_value(enc: *const Encounter, cfg: *const Config, ware: Ware) f32 {
    const level = levelOf(enc, ware);
    return switch (ware) {
        .food => priced(cfg.food_bid, level),
        // 3 materials at the rate a food costs to take.
        .biomass => @round(sell_lot(.biomass) / (cfg.food_ask * modifier(level)) * 100) / 100,
        else => priced(tool_price(ware).biomass, level),
    };
}

/// The units of `ware` one sell lot gives: 3 materials, otherwise one.
pub fn sell_lot(ware: Ware) f32 {
    return if (ware == .biomass) 3 else 1;
}

/// What a sell of `ware` is paid in: food for materials, materials for anything else.
pub fn paid_in(ware: Ware) Ware {
    return if (ware == .biomass) .food else .biomass;
}

/// The passerby's buy offer for `ware` this visit, its stock the whole lots the satchel holds.
pub fn buy_quote(enc: *const Encounter, cfg: *const Config, ware: Ware) Quote {
    var q = Quote{ .id = 1 + @as(u32, @backingInt(ware)), .rev = enc.id, .direction = .buy, .give = .{}, .receive = .{} };
    const level = levelOf(enc, ware);
    var per_lot: f32 = 1;
    switch (ware) {
        .food => q.give.add(.biomass, priced(cfg.food_ask, level)),
        .biomass => {
            // 2 materials at the rate a food fetches when given.
            per_lot = 2;
            q.give.add(.food, @round(per_lot / (cfg.food_bid * modifier(level)) * 100) / 100);
        },
        else => {
            const p = tool_price(ware);
            q.give.add(.food, priced(p.food, level));
            q.give.add(.biomass, priced(p.biomass, level));
        },
    }
    q.receive = Bundle.one(ware, per_lot);
    q.stock = @intFromFloat(@min(@floor((stockOf(enc, ware) + 1e-4) / per_lot), std.math.maxInt(u16)));
    return q;
}

/// The passerby's offer for `ware` sold to it this visit, at the visit's fixed price. Its stock
/// is the lots it still wants that its satchel can pay for.
pub fn sell_quote(enc: *const Encounter, cfg: *const Config, ware: Ware) Quote {
    const pay = sell_value(enc, cfg, ware);
    const in = paid_in(ware);
    const payable: f32 = @min(@floor((stockOf(enc, in) + 1e-4) / pay), std.math.maxInt(u16));
    return .{
        .id = 101 + @as(u32, @backingInt(ware)),
        .rev = enc.id,
        .direction = .sell,
        .give = Bundle.one(ware, sell_lot(ware)),
        .receive = Bundle.one(in, pay),
        .stock = @min(wantsLeft(enc, ware), @as(u16, @intFromFloat(payable))),
    };
}

// ============================ The Act II merchant's visits =========================

/// Whether the Coin Merchant's cart is here to deal with.
pub fn merchantDealable(v: *const market.merchant.Visit) bool {
    return v.present;
}

// ============================ Tests =====================================================

const testing = std.testing;
const tuning: Config = .{};
const Schedule = market.Schedule;
const Direction = market.Direction;

test "dealability is present-only and independent of any day/tab" {
    var enc = Encounter{};
    try testing.expect(!dealable(&enc)); // absent
    enc.phase = .approaching;
    try testing.expect(!dealable(&enc));
    enc.phase = .present;
    try testing.expect(dealable(&enc));
    enc.phase = .departed;
    try testing.expect(!dealable(&enc));
}

test "quote refusal distinguishes departed, stale, sold-out, unaffordable, and takeable" {
    var enc = Encounter{ .phase = .present, .id = 3 };
    enc.stock[@backingInt(Ware.biomass)] = 10;
    enc.stock[@backingInt(Ware.fish_hook)] = 1;

    // A buy: give 2 food + 4 materials, receive a fish hook, captured at the live revision.
    var q = Quote{
        .id = 1,
        .rev = 3,
        .direction = .buy,
        .give = blk: {
            var g = Bundle{};
            g.add(.food, 2);
            g.add(.biomass, 4);
            break :blk g;
        },
        .receive = Bundle.one(.fish_hook, 1),
        .stock = 1,
    };

    // Enough holdings, live encounter, in stock ⇒ takeable.
    try testing.expect(takeable(&q, &enc, 5, 10));
    // Short on materials ⇒ unaffordable.
    try testing.expectEqual(Refusal.unaffordable, refusal(&q, &enc, 5, 3));
    // Short on food ⇒ unaffordable.
    try testing.expectEqual(Refusal.unaffordable, refusal(&q, &enc, 1, 10));
    // Sold out ⇒ sold_out (checked before affordability passes).
    q.stock = 0;
    try testing.expectEqual(Refusal.sold_out, refusal(&q, &enc, 5, 10));
    q.stock = 1;
    // The satchel no longer holds the rod ⇒ sold_out.
    enc.stock[@backingInt(Ware.fish_hook)] = 0;
    try testing.expectEqual(Refusal.sold_out, refusal(&q, &enc, 5, 10));
    enc.stock[@backingInt(Ware.fish_hook)] = 1;
    // A different passerby now (id moved) ⇒ stale.
    enc.id = 4;
    try testing.expectEqual(Refusal.stale, refusal(&q, &enc, 5, 10));
    // Not present at all ⇒ departed (takes precedence over everything).
    enc.phase = .departed;
    try testing.expectEqual(Refusal.departed, refusal(&q, &enc, 5, 10));
    // Every refusal has player-readable copy.
    try testing.expect(Refusal.unaffordable.reason().len > 0);
    try testing.expectEqualStrings("", Refusal.none.reason());
}

test "a sell is fixed for the visit and bounded by what the passerby wants" {
    var enc = Encounter{ .phase = .present, .id = 3, .stock = (Schedule{}).satchel };
    const q = sell_quote(&enc, &tuning, .food);
    try testing.expectEqual(Direction.sell, q.direction);
    try testing.expectEqual(@as(u32, 3), q.rev);
    try testing.expectApproxEqAbs(tuning.food_bid, q.receive.qtyOf(.biomass), 1e-5);
    try testing.expectEqual(wanted(.food), q.stock);
    try testing.expect(takeable(&q, &enc, 1, 0));
    // Lots sold this visit leave the price alone and take from what is wanted.
    enc.sold[@backingInt(Ware.food)] = 2;
    const again = sell_quote(&enc, &tuning, .food);
    try testing.expectApproxEqAbs(tuning.food_bid, again.receive.qtyOf(.biomass), 1e-5);
    try testing.expectEqual(wanted(.food) - 2, again.stock);
    try testing.expect(takeable(&q, &enc, 1, 0)); // the earlier quote still stands
    enc.sold[@backingInt(Ware.food)] = wanted(.food);
    try testing.expectEqual(@as(u16, 0), sell_quote(&enc, &tuning, .food).stock);
    // A tool is wanted once.
    try testing.expectEqual(@as(u16, 1), sell_quote(&enc, &tuning, .whetstone).stock);
}

test "a price level scales the board and keeps the spread; a trader's bounds at 0.6 and 1.4, the passerby's inside them" {
    try testing.expectApproxEqAbs(@as(f32, 0.6), modifier(-max_level), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.4), modifier(max_level), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1.4), modifier(100), 1e-6);
    try testing.expect(passerby_swing < max_level);
    var enc = Encounter{ .phase = .present, .id = 1, .stock = (Schedule{}).satchel };
    // A level beyond the passerby's swing prices as the swing's edge.
    enc.level[@backingInt(Ware.food)] = max_level;
    try testing.expectEqual(passerby_swing, levelOf(&enc, .food));
    try testing.expectApproxEqAbs(priced(tuning.food_ask, passerby_swing), buy_quote(&enc, &tuning, .food).give.qtyOf(.biomass), 1e-6);
    const board = tool_price(.whetstone);
    var level: i8 = -passerby_swing;
    while (level <= passerby_swing) : (level += 1) {
        enc.level[@backingInt(Ware.food)] = level;
        enc.level[@backingInt(Ware.whetstone)] = level;
        // Food for materials is one rate from either tab, and a round trip loses a third.
        const take = buy_quote(&enc, &tuning, .food).give.qtyOf(.biomass); // materials a food costs
        const fetch = sell_quote(&enc, &tuning, .food).receive.qtyOf(.biomass); // materials a food fetches
        try testing.expectApproxEqAbs(@as(f32, 2.0 / 3.0), fetch / take, 1e-2);
        const mats = buy_quote(&enc, &tuning, .biomass);
        try testing.expectApproxEqAbs(fetch, mats.receive.qtyOf(.biomass) / mats.give.qtyOf(.food), 5e-2);
        const food = sell_quote(&enc, &tuning, .biomass);
        try testing.expectApproxEqAbs(take, food.give.qtyOf(.biomass) / food.receive.qtyOf(.food), 5e-2);
        // A tool sells back for less than it costs.
        const hatchet = buy_quote(&enc, &tuning, .whetstone);
        try testing.expectApproxEqAbs(board.biomass * modifier(level), hatchet.give.qtyOf(.biomass), 1e-2);
        try testing.expectApproxEqAbs(board.food * modifier(level), hatchet.give.qtyOf(.food), 1e-2);
        try testing.expectApproxEqAbs(hatchet.give.qtyOf(.biomass), sell_value(&enc, &tuning, .whetstone), 1e-4);
    }
}

test "reprice: trades make a move likely, never certain; an unmoved ware drifts the other way" {
    var prng = std.Random.DefaultPrng.init(11);
    const rng = prng.random();
    try testing.expectEqual(@as(f32, 0), noticed(&tuning, 0));
    try testing.expectApproxEqAbs(tuning.notice_per_lot, noticed(&tuning, 1), 1e-6);
    try testing.expect(noticed(&tuning, 3) > noticed(&tuning, 2) and noticed(&tuning, 40) < 1.0001);

    const trials = 4000;
    var up_one: u32 = 0;
    var up_five: u32 = 0;
    var down_idle: u32 = 0;
    var down_glut: u32 = 0;
    var up_unsupplied: u32 = 0;
    for (0..trials) |_| {
        // One-directional flows, so a single roll decides.
        if (reprice(&tuning, 0, .{ .out = 1, .buys = false }, rng) == 1) up_one += 1;
        if (reprice(&tuning, 0, .{ .out = 5, .buys = false }, rng) == 1) up_five += 1;
        if (reprice(&tuning, 0, .{ .buys = false }, rng) == -1) down_idle += 1;
        if (reprice(&tuning, 0, .{ .in = 5, .sells = false }, rng) == -1) down_glut += 1;
        if (reprice(&tuning, 0, .{ .sells = false }, rng) == 1) up_unsupplied += 1;
    }
    const n: f32 = trials;
    try testing.expectApproxEqAbs(noticed(&tuning, 1), @as(f32, @floatFromInt(up_one)) / n, 0.04);
    try testing.expectApproxEqAbs(noticed(&tuning, 5), @as(f32, @floatFromInt(up_five)) / n, 0.04);
    try testing.expectApproxEqAbs(tuning.notice_idle, @as(f32, @floatFromInt(down_idle)) / n, 0.04);
    try testing.expectApproxEqAbs(noticed(&tuning, 5), @as(f32, @floatFromInt(down_glut)) / n, 0.04);
    try testing.expectApproxEqAbs(tuning.notice_idle, @as(f32, @floatFromInt(up_unsupplied)) / n, 0.04);
    // The bounds hold.
    for (0..50) |_| {
        try testing.expectEqual(max_level, reprice(&tuning, max_level, .{ .out = 99, .buys = false }, rng));
        try testing.expectEqual(-max_level, reprice(&tuning, -max_level, .{ .in = 99, .sells = false }, rng));
    }
}

test "the board's spread: a food costs food_ask materials and fetches food_bid, so a round trip loses a third" {
    const satchel = (Schedule{}).satchel;
    const enc = Encounter{ .phase = .present, .id = 1, .stock = satchel };
    const buy_food = buy_quote(&enc, &tuning, .food);
    try testing.expectApproxEqAbs(tuning.food_ask, buy_food.give.qtyOf(.biomass), 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 1), buy_food.receive.qtyOf(.food), 1e-6);
    try testing.expectEqual(@as(u16, @intFromFloat(satchel[@backingInt(Ware.food)])), buy_food.stock); // the satchel's food, a unit a lot
    const buy_mat = buy_quote(&enc, &tuning, .biomass);
    try testing.expectApproxEqAbs(2 / tuning.food_bid, buy_mat.give.qtyOf(.food), 1e-2);
    try testing.expectApproxEqAbs(@as(f32, 2), buy_mat.receive.qtyOf(.biomass), 1e-6);
    try testing.expectEqual(@as(u16, @intFromFloat(satchel[@backingInt(Ware.biomass)] / 2)), buy_mat.stock); // the satchel's materials, two a lot
    const sell_mat = sell_quote(&enc, &tuning, .biomass);
    try testing.expectApproxEqAbs(@as(f32, 3), sell_mat.give.qtyOf(.biomass), 1e-6);
    try testing.expectApproxEqAbs(3 / tuning.food_ask, sell_mat.receive.qtyOf(.food), 1e-2);
    // What a food fetches when given, against what it costs to take.
    try testing.expectApproxEqAbs(@as(f32, 2.0 / 3.0), tuning.food_bid / tuning.food_ask, 1e-6);
    try testing.expectApproxEqAbs(tuning.food_bid, sell_quote(&enc, &tuning, .food).receive.qtyOf(.biomass), 1e-6);
    // The tools' prices.
    try testing.expectApproxEqAbs(tool_price(.fish_net).biomass, buy_quote(&enc, &tuning, .fish_net).give.qtyOf(.biomass), 1e-6);
    try testing.expectApproxEqAbs(tool_price(.whetstone).food, buy_quote(&enc, &tuning, .whetstone).give.qtyOf(.food), 1e-6);
    try testing.expectApproxEqAbs(tool_price(.work_gloves).biomass, buy_quote(&enc, &tuning, .work_gloves).give.qtyOf(.biomass), 1e-6);
    try testing.expectApproxEqAbs(tool_price(.cookpot).biomass, buy_quote(&enc, &tuning, .cookpot).give.qtyOf(.biomass), 1e-6);
    // The net costs more than the rod it follows.
    try testing.expect(tool_price(.fish_net).biomass > tool_price(.fish_hook).biomass);
    try testing.expectEqual(@as(u16, 1), buy_quote(&enc, &tuning, .cookpot).stock);
    try testing.expectEqual(@as(?Ware, .fish_hook), prerequisite(.fish_net));
    try testing.expectEqual(@as(?Ware, .whetstone), prerequisite(.work_gloves));
    try testing.expectEqual(@as(?Ware, null), prerequisite(.whetstone));
    try testing.expectEqual(@as(?Ware, null), prerequisite(.cookpot));
    // A good sells for the materials half of its price.
    try testing.expectApproxEqAbs(tool_price(.cookpot).biomass, sell_value(&enc, &tuning, .cookpot), 1e-6);
}

test "a sell the satchel cannot pay for is out of stock" {
    var enc = Encounter{ .phase = .present, .id = 1 };
    enc.stock[@backingInt(Ware.biomass)] = tuning.food_bid / 2; // less than a food fetches
    const q = sell_quote(&enc, &tuning, .food);
    try testing.expectEqual(@as(u16, 0), q.stock);
    try testing.expectEqual(Refusal.sold_out, refusal(&q, &enc, 5, 0));
}
