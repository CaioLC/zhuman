//! `barter` — the passerby trade: the `Barter` handler and the **atomic** resolution it calls.
//!
//! The handler turns each `Barter` event into a `resolve` against the passerby. A refused trade
//! changes nothing and is answered by `Refused`; one that settles emits `Traded` from `resolve`.
//!
//! A trade either happens whole or not at all. On acceptance `resolve` revalidates the quote
//! against live state — the encounter revision (still the same passerby?), the passerby's stock,
//! the agent's affordability, and, for a sell, ownership of the good being given — and only then
//! moves **both** bundles: the give side leaves the agent, the receive side arrives, the
//! passerby's finite satchel decrements, and one `Traded` event is emitted. A failed
//! revalidation touches nothing and returns the `Refused.Reason`, so a stale, departed,
//! sold-out, or unaffordable trade rolls back by never having started.
//!
//! This module bridges the `market` contracts (the shapes in `market.zig`, the reads in
//! `queries/market.zig`) to the world: they stay UI- and world-free, and `barter` is the one
//! place that applies a `Quote` to an agent, its lines moving between the agent and the
//! passerby's satchel (`take`, `give`). The give side is paid from the agent's goods
//! (`ledger_sys.pay`): food and materials as stockpiles, across the goods that count toward them,
//! and a tool by its tag. A tool bought is owned through `capital.acquire`; food and materials
//! handed to the agent are the trade's stockpile side, which is unbuilt (CAT-04). What a trade
//! reads before it moves anything, a refusal's reason, the good a tool ware stands for and whether
//! a ware is offered, is `queries/barter.zig`.

const std = @import("std");
const comp = @import("../components.zig");
const market = @import("../queries/market.zig");
const ledger = @import("../queries/ledger.zig");
const holdings = @import("../queries/holdings.zig");
const ledger_sys = @import("./ledger.zig");
const capital_sys = @import("./capital.zig");
// The reads of `queries/barter.zig`, named one by one, since the module's own name is this file's
// `barter` system.
const reasonOf = @import("../queries/barter.zig").reasonOf;
const goodOf = @import("../queries/barter.zig").goodOf;
const offered = @import("../queries/barter.zig").offered;
const res_mod = @import("../res.zig");
const market_mod = @import("../market.zig");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const roster = @import("../roster.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Tag = ecs.Tag;
const Resources = res_mod.Resources;
const Ware = market_mod.Ware;
const Quote = market_mod.Quote;
const Bundle = market_mod.Bundle;
const Encounter = market_mod.Encounter;
const Reason = events.Refused.Reason;

pub fn barter(
    w: *World,
    res: *Resources,
    barters: ecs.EventReader(events.Barter, .barter),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (barters.next()) |it| {
        if (resolve(w, it.agent, res, &it.quote, it.lots)) |reason| {
            _ = refused.push(.{ .agent = it.agent, .event = .barter, .reason = reason });
        }
    }
}

/// What the give side of `q` costs the agent: its food and materials as stockpiles, and each tool
/// as an item line in `lines`, by its good's tag name.
fn giveCost(q: *const Quote, lines: *[market_mod.bundle_cap]roster.ItemAmount) roster.Cost {
    var c = roster.Cost{};
    var n: usize = 0;
    for (q.give.slice()) |line| switch (line.item) {
        .food => c.food += line.qty,
        .biomass => c.biomass += line.qty,
        .fish_hook, .whetstone, .fish_net, .work_gloves, .cookpot => {
            lines[n] = .{ .name = @tagName(goodOf(line.item).?), .n = line.qty };
            n += 1;
        },
    };
    c.items = lines[0..n];
    return c;
}

/// Take `n` of `w` from the satchel (what the passerby hands over). Saturates at 0 — the
/// caller revalidates stock first, so this is the mechanical decrement.
fn take(enc: *Encounter, w: Ware, n: f32) void {
    const i = @backingInt(w);
    enc.stock[i] = @max(0, enc.stock[i] - n);
}

/// Add `n` of `w` to the satchel (what the passerby takes — it now carries it).
fn give(enc: *Encounter, w: Ware, n: f32) void {
    enc.stock[@backingInt(w)] += n;
}

/// Resolve `lots` of quote `q` on agent `e`, atomically: every line of both bundles scaled
/// linearly by `lots`. Revalidates everything first; on any failure returns the reason and
/// mutates nothing. On success: pays the give side from the agent's goods into the passerby's
/// satchel, credits the receive side out of it, counts the lots on the passerby's own tallies
/// (`bought`, `sold`: what it remembers the visit by), tallies the visit, and emits `Traded`
/// with the materials moved and, for a sell, what the passerby paid.
pub fn resolve(w: *World, e: Entity, res: *Resources, base: *const Quote, lots: u16) ?Reason {
    const enc = &res.sim.encounter;
    const cat = &res.catalog;
    if (lots == 0) return .sold_out;
    const scaled = base.times(lots);
    const q = &scaled;
    var lines: [market_mod.bundle_cap]roster.ItemAmount = undefined;
    const cost = giveCost(q, &lines);

    // --- revalidate (all-or-nothing gate) ---------------------------------------------------
    if (reasonOf(market.refusal(q, enc, holdings.total(w, e, comp.Food), holdings.total(w, e, comp.Biomass)))) |r| return r;
    if (base.stock < lots) return .sold_out;
    // The passerby takes only so many lots of a ware in one visit.
    if (q.direction == .sell and q.give.len > 0 and market.wantsLeft(enc, q.give.lines[0].item) < lots) return .sold_out;
    if (ledger.shortGood(w, e, cat, &cost, 1) != null) return .not_owned; // the agent lacks the good to give
    // A lot with a prerequisite is the holder's of that tool only.
    for (q.receive.slice()) |line| if (!offered(w, e, cat, line.item)) return .not_owned;
    // `market.refusal` has confirmed the satchel holds everything the passerby hands over.

    // --- apply (both bundles move, or neither — we are past every gate now) ------------------
    var biomass_moved: f32 = 0;
    var acquired: ?Tag = null;
    for (q.give.slice()) |line| enc.visit[@backingInt(line.item)] -= line.qty;
    for (q.receive.slice()) |line| enc.visit[@backingInt(line.item)] += line.qty;

    // Give side leaves the agent: its food and materials across the goods that count toward
    // them, its tools by tag.
    const paid = ledger_sys.pay(w, e, cat, &cost, 1);
    if (ledger.hasGood(&paid)) capital_sys.goodsMoved(w, e, res);
    for (q.give.slice()) |line| {
        if (line.item == .biomass) biomass_moved += line.qty;
        give(enc, line.item, line.qty); // the passerby now carries it
    }

    // Receive side arrives to the agent.
    for (q.receive.slice()) |line| {
        switch (line.item) {
            // The trade's stockpile side is unbuilt (ACT2-02: the market rework).
            .food => w.get(e, comp.InventoryFood).?.v += line.qty,
            .biomass => {
                // The trade's stockpile side is unbuilt (ACT2-02: the market rework).
                w.get(e, comp.InventoryBiomass).?.v += line.qty;
                biomass_moved += line.qty;
            },
            .fish_hook, .whetstone, .fish_net, .work_gloves, .cookpot => {
                // Buying a good: own it (a repeat is stock, the same rule a build follows).
                const t = goodOf(line.item).?;
                capital_sys.acquire(w, e, res, t, @intFromFloat(@ceil(line.qty)));
                acquired = t;
            },
        }
        take(enc, line.item, line.qty); // out of the finite satchel
    }
    // The passerby's tally of the visit, whoever traded: the lots of the ware each way.
    switch (q.direction) {
        .sell => if (q.give.len > 0) {
            enc.sold[@backingInt(q.give.lines[0].item)] +|= lots;
        },
        .buy => if (q.receive.len > 0) {
            enc.bought[@backingInt(q.receive.lines[0].item)] +|= lots;
        },
    }

    _ = res.events.writer(events.Traded).push(.{
        .agent = e,
        .with = .passerby,
        .direction = q.direction,
        .biomass_moved = biomass_moved,
        .acquired = acquired,
        .paid = if (q.direction == .sell and q.receive.len > 0) q.receive.lines[0] else null,
    });
    return null;
}

// ============================ Tests ==========================================

const testing = std.testing;
const capital = @import("../queries/capital.zig");
const effects = @import("../queries/effects.zig");
const stacks_sys = @import("./stacks.zig");

fn rig() !Resources {
    var res = Resources{ .catalog = try roster.load(testing.allocator, roster.shipped, null) };
    res.sim.encounter = .{ .phase = .present, .id = 1 };
    res.sim.encounter.stock = (market_mod.Schedule{}).satchel;
    res.events.update();
    return res;
}

/// An agent holding 6 food and 12 materials: 6 corn, a food each, and 12 wood, a material each.
fn trader(w: *World, cat: *const roster.Catalog) Entity {
    const e = w.spawn(.{ comp.Vigor{ .v = 10, .max = 10 }, comp.Holdings{} });
    stacks_sys.set(w, cat, e, .Corn, 6);
    stacks_sys.set(w, cat, e, .Wood, 12);
    return e;
}

/// The agent's food: the total of the goods that count toward it.
fn larder(w: *const World, e: Entity) f32 {
    return holdings.total(w, e, comp.Food);
}

/// The agent's materials: the total of the goods that count toward them.
fn materials(w: *const World, e: Entity) f32 {
    return holdings.total(w, e, comp.Biomass);
}

/// Food for two materials a lot, eight in stock, against the visit `rev`.
fn foodQuote(rev: u32) Quote {
    return .{ .id = 1, .rev = rev, .direction = .buy, .give = Bundle.one(.biomass, 2), .receive = Bundle.one(.food, 1), .stock = 8 };
}

test "barter refuses a stale quote without mutating and emits Refused" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const e = trader(&w, &res.catalog);
    _ = res.events.writer(events.Barter).push(.{ .agent = e, .quote = foodQuote(2), .lots = 1 });
    ecs.run(&w, &res, barter);
    try testing.expectEqual(@as(f32, 12), materials(&w, e));
    try testing.expectEqual(@as(f32, 6), larder(&w, e));
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Traded));
    var cursor: u64 = 0;
    try testing.expectEqual(events.Refused{ .agent = e, .event = .barter, .reason = .stale }, res.events.readerAt(events.Refused, &cursor).next().?);
}

test "barter settles once and emits Traded with the passerby" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const e = trader(&w, &res.catalog);
    _ = res.events.writer(events.Barter).push(.{ .agent = e, .quote = foodQuote(1), .lots = 3 });
    ecs.run(&w, &res, barter);
    ecs.run(&w, &res, barter); // the event is consumed once
    try testing.expectApproxEqAbs(@as(f32, 6), materials(&w, e), 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 9), larder(&w, e), 1e-5);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Refused));
    var cursor: u64 = 0;
    const r = res.events.readerAt(events.Traded, &cursor);
    const got = r.next().?;
    try testing.expectEqual(events.Who.passerby, got.with);
    try testing.expectEqual(market_mod.Direction.buy, got.direction);
    try testing.expectApproxEqAbs(@as(f32, 6), got.biomass_moved, 1e-5);
    try testing.expect(r.next() == null);
}

fn test_res() !Resources {
    var res: Resources = .{
        .sim = .{ .prng = std.Random.DefaultPrng.init(7) },
        .catalog = try roster.load(testing.allocator, roster.shipped, null),
    };
    // A present passerby with a stocked satchel.
    res.sim.encounter = .{ .phase = .present, .id = 1 };
    res.sim.encounter.stock = (market_mod.Schedule{}).satchel;
    return res;
}

fn held(w: *World, e: Entity, res: *Resources, verb: []const u8) bool {
    return effects.held(&res.catalog, &holdings.tally(w, e).?, roster.find_recipe(&res.catalog, verb).?);
}

test "a buy moves both bundles atomically and decrements the satchel" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = trader(&w, &res.catalog);

    // Buy a fishing rod for 2 food + 4 materials.
    var q = Quote{
        .id = 1,
        .rev = 1,
        .direction = .buy,
        .give = blk: {
            var g = Bundle{};
            g.add(.food, 2);
            g.add(.biomass, 4);
            break :blk g;
        },
        .receive = Bundle.one(.fish_hook, 1),
    };

    try testing.expect(!capital.owns(&w, e, &res.catalog, .FishingRod));
    try testing.expect(resolve(&w, e, &res, &q, 1) == null);
    // Give side left the agent.
    try testing.expectApproxEqAbs(@as(f32, 4), larder(&w, e), 1e-5); // 6-2
    try testing.expectApproxEqAbs(@as(f32, 8), materials(&w, e), 1e-5); // 12-4
    // Receive side arrived, and the fishing verb with it.
    try testing.expect(capital.owns(&w, e, &res.catalog, .FishingRod));
    try testing.expect(held(&w, e, &res, "go_fish"));
    // The satchel decremented.
    try testing.expectEqual(@as(f32, 0), market.stockOf(&res.sim.encounter, .fish_hook));
    try testing.expectEqual(@as(usize, 1), res.events.len(events.Traded)); // one event
}

test "a sell releases the good, credits materials, and passes it to the passerby" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = trader(&w, &res.catalog);
    // Own a hatchet to sell; its verb comes with it.
    capital_sys.acquire(&w, e, &res, .Hatchet, 1);
    try testing.expect(held(&w, e, &res, "chop_wood"));

    var q = Quote{
        .id = 1,
        .rev = 1,
        .direction = .sell,
        .give = Bundle.one(.whetstone, 1), // the hatchet
        .receive = Bundle.one(.biomass, 5),
    };

    try testing.expect(resolve(&w, e, &res, &q, 1) == null);
    var cursor: u64 = 0;
    const traded = res.events.readerAt(events.Traded, &cursor).next().?;
    try testing.expectEqual(events.Who.passerby, traded.with);
    try testing.expectEqual(market_mod.Direction.sell, traded.direction);
    try testing.expectApproxEqAbs(@as(f32, 5), traded.biomass_moved, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 17), materials(&w, e), 1e-5); // 12+5
    // The good left and its verb with it.
    try testing.expect(!capital.owns(&w, e, &res.catalog, .Hatchet));
    try testing.expect(!held(&w, e, &res, "chop_wood"));
    // The passerby now carries a whetstone, and the sale is the only event.
    try testing.expectEqual(@as(f32, 2), market.stockOf(&res.sim.encounter, .whetstone)); // 1 + 1
    try testing.expectEqual(@as(usize, 1), res.events.len(events.Traded));
}

test "every refusal path rolls back — nothing moves" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = trader(&w, &res.catalog);

    var q = Quote{
        .id = 1,
        .rev = 1,
        .direction = .buy,
        .give = blk: {
            var g = Bundle{};
            g.add(.biomass, 999); // more than the agent holds
            break :blk g;
        },
        .receive = Bundle.one(.fish_hook, 1),
    };

    // Unaffordable → nothing changes.
    const before_mat = materials(&w, e);
    try testing.expectEqual(Reason.unaffordable, resolve(&w, e, &res, &q, 1).?);
    try testing.expectEqual(before_mat, materials(&w, e));
    try testing.expect(!capital.owns(&w, e, &res.catalog, .FishingRod));
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Traded));

    // Affordable but stale (a different passerby now) → still nothing.
    q.give = Bundle.one(.biomass, 2);
    res.sim.encounter.id = 2;
    try testing.expectEqual(Reason.stale, resolve(&w, e, &res, &q, 1).?);
    try testing.expect(!capital.owns(&w, e, &res.catalog, .FishingRod));

    // Departed → nothing.
    res.sim.encounter.id = 1;
    res.sim.encounter.phase = .departed;
    try testing.expectEqual(Reason.departed, resolve(&w, e, &res, &q, 1).?);
    try testing.expect(!capital.owns(&w, e, &res.catalog, .FishingRod));
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Traded)); // never an event for a failed trade
}

test "selling a good you do not own is refused, not a panic" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = trader(&w, &res.catalog); // owns no hatchet

    var q = Quote{
        .id = 1,
        .rev = 1,
        .direction = .sell,
        .give = Bundle.one(.whetstone, 1),
        .receive = Bundle.one(.biomass, 5),
    };
    try testing.expectEqual(Reason.not_owned, resolve(&w, e, &res, &q, 1).?);
    try testing.expectApproxEqAbs(@as(f32, 12), materials(&w, e), 1e-5); // unchanged
}

test "several lots scale both bundles linearly, decrement stock by lots, and tally the visit" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = trader(&w, &res.catalog);

    // Buy food at 2 materials a lot, three lots.
    const q = Quote{
        .id = 1,
        .rev = 1,
        .direction = .buy,
        .give = Bundle.one(.biomass, 2),
        .receive = Bundle.one(.food, 1),
        .stock = 8,
    };
    try testing.expect(resolve(&w, e, &res, &q, 3) == null);
    try testing.expectApproxEqAbs(@as(f32, 6), materials(&w, e), 1e-5); // 12-6
    try testing.expectApproxEqAbs(@as(f32, 9), larder(&w, e), 1e-5); // 6+3
    try testing.expectApproxEqAbs(@as(f32, -6), res.sim.encounter.visit[@backingInt(Ware.biomass)], 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 3), res.sim.encounter.visit[@backingInt(Ware.food)], 1e-5);

    // More lots than the quote's stock is refused whole.
    var short_stock = q;
    short_stock.stock = 2;
    try testing.expectEqual(Reason.sold_out, resolve(&w, e, &res, &short_stock, 3).?);
    // More lots than the agent can pay for is refused whole.
    try testing.expectEqual(Reason.unaffordable, resolve(&w, e, &res, &q, 4).?);
    try testing.expectApproxEqAbs(@as(f32, 6), materials(&w, e), 1e-5);
}

test "a bulk buy takes its units from the satchel and the payment goes into it; an overdraw is refused" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = trader(&w, &res.catalog); // 6 food, 12 materials
    const enc = &res.sim.encounter;

    // Two food at the asking rate: the satchel's food falls by two, its materials rise by the payment.
    const full = (market_mod.Schedule{}).satchel;
    const food = market.buy_quote(enc, .food);
    try testing.expect(resolve(&w, e, &res, &food, 2) == null);
    try testing.expectApproxEqAbs(full[@backingInt(Ware.food)] - 2, market.stockOf(enc, .food), 1e-5);
    try testing.expectApproxEqAbs(full[@backingInt(Ware.biomass)] + 2 * market_mod.food_ask, market.stockOf(enc, .biomass), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 8), larder(&w, e), 1e-5);

    // A satchel with one food left refuses a quote for two, whole.
    enc.stock[@backingInt(Ware.food)] = 1;
    try testing.expectEqual(Reason.sold_out, resolve(&w, e, &res, &food, 2).?);
    try testing.expectApproxEqAbs(@as(f32, 8), larder(&w, e), 1e-5);
}

test "a sell is paid out of the satchel at the visit's price, up to what the passerby wants" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = trader(&w, &res.catalog); // 6 food, 12 materials
    const enc = &res.sim.encounter;

    const full = (market_mod.Schedule{}).satchel;
    const bid = market_mod.food_bid;
    const first = market.sell_quote(enc, .food);
    try testing.expect(resolve(&w, e, &res, &first, 1) == null);
    try testing.expectApproxEqAbs(12 + bid, materials(&w, e), 1e-5); // one food's worth
    try testing.expectApproxEqAbs(full[@backingInt(Ware.biomass)] - bid, market.stockOf(enc, .biomass), 1e-4); // paid out of the satchel
    try testing.expectApproxEqAbs(full[@backingInt(Ware.food)] + 1, market.stockOf(enc, .food), 1e-5); // it carries the food
    try testing.expectEqual(@as(u16, 1), market.soldOf(enc, .food));
    // The same quote again: the price has not moved, two lots at once settle.
    try testing.expect(resolve(&w, e, &res, &first, 2) == null);
    try testing.expectApproxEqAbs(12 + 3 * bid, materials(&w, e), 1e-5);
    try testing.expectEqual(@as(u16, 3), market.soldOf(enc, .food));
    // More than it still wants is refused whole, though the quote's own stock allowed it.
    stacks_sys.set(&w, &res.catalog, e, .Corn, 10);
    enc.sold[@backingInt(Ware.food)] = market.wanted(.food) - 3;
    try testing.expectEqual(Reason.sold_out, resolve(&w, e, &res, &first, 4).?);
    try testing.expectApproxEqAbs(@as(f32, 10), larder(&w, e), 1e-5);

    // A satchel that cannot pay refuses the sell.
    const second = market.sell_quote(enc, .food);
    enc.stock[@backingInt(Ware.biomass)] = bid / 2;
    try testing.expectEqual(Reason.sold_out, resolve(&w, e, &res, &second, 1).?);

    // A sell lot of materials is paid in food.
    const mats = market.sell_quote(enc, .biomass);
    try testing.expect(resolve(&w, e, &res, &mats, 1) == null);
    try testing.expectApproxEqAbs(10 + mats.receive.qtyOf(.food), larder(&w, e), 1e-5);
    var cursor: u64 = 0;
    const r = res.events.readerAt(events.Traded, &cursor);
    _ = r.next().?;
    _ = r.next().?;
    const paid = r.next().?.paid.?;
    try testing.expectEqual(Ware.food, paid.item);
    // A buy counts on the passerby's tally too.
    const rod = market.buy_quote(enc, .fish_hook);
    stacks_sys.set(&w, &res.catalog, e, .Corn, rod.give.qtyOf(.food));
    stacks_sys.set(&w, &res.catalog, e, .Wood, rod.give.qtyOf(.biomass));
    try testing.expect(resolve(&w, e, &res, &rod, 1) == null);
    try testing.expectEqual(@as(u16, 1), enc.bought[@backingInt(Ware.fish_hook)]);
}

test "a tool with a prerequisite is its holder's: the net is refused to an agent without the rod" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = trader(&w, &res.catalog);
    const net = market.buy_quote(&res.sim.encounter, .fish_net);
    // What the net costs, and a little over.
    stacks_sys.set(&w, &res.catalog, e, .Corn, net.give.qtyOf(.food) + 3);
    stacks_sys.set(&w, &res.catalog, e, .Wood, net.give.qtyOf(.biomass) + 12);
    try testing.expect(!offered(&w, e, &res.catalog, .fish_net));
    try testing.expectEqual(Reason.not_owned, resolve(&w, e, &res, &net, 1).?);
    try testing.expect(!capital.owns(&w, e, &res.catalog, .FishingNet));

    capital_sys.acquire(&w, e, &res, .FishingRod, 1);
    try testing.expect(offered(&w, e, &res.catalog, .fish_net));
    try testing.expect(resolve(&w, e, &res, &net, 1) == null);
    try testing.expect(capital.owns(&w, e, &res.catalog, .FishingNet));
    try testing.expectApproxEqAbs(@as(f32, 3), larder(&w, e), 1e-5); // the little over
    try testing.expectApproxEqAbs(@as(f32, 12), materials(&w, e), 1e-5);
}

test "the cookpot is anyone's to buy; the work gloves are the hatchet holder's" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = trader(&w, &res.catalog);
    const pot = market.buy_quote(&res.sim.encounter, .cookpot);
    const gloves = market.buy_quote(&res.sim.encounter, .work_gloves);
    // What the two cost together.
    stacks_sys.set(&w, &res.catalog, e, .Corn, pot.give.qtyOf(.food) + gloves.give.qtyOf(.food));
    stacks_sys.set(&w, &res.catalog, e, .Wood, pot.give.qtyOf(.biomass) + gloves.give.qtyOf(.biomass));

    try testing.expect(offered(&w, e, &res.catalog, .cookpot));
    try testing.expect(resolve(&w, e, &res, &pot, 1) == null);
    try testing.expect(capital.owns(&w, e, &res.catalog, .Cookpot));
    try testing.expectApproxEqAbs(gloves.give.qtyOf(.food), larder(&w, e), 1e-5); // the gloves' price is left
    try testing.expectApproxEqAbs(gloves.give.qtyOf(.biomass), materials(&w, e), 1e-5);

    try testing.expect(!offered(&w, e, &res.catalog, .work_gloves));
    try testing.expectEqual(Reason.not_owned, resolve(&w, e, &res, &gloves, 1).?);
    capital_sys.acquire(&w, e, &res, .Hatchet, 1);
    try testing.expect(resolve(&w, e, &res, &gloves, 1) == null);
    try testing.expect(capital.owns(&w, e, &res.catalog, .WorkGloves));
}

test "take saturates at zero and give adds to the satchel" {
    var enc = Encounter{};
    enc.stock[@backingInt(Ware.food)] = 3;
    take(&enc, .food, 5); // more than held
    try testing.expectEqual(@as(f32, 0), market.stockOf(&enc, .food));
    give(&enc, .food, 4);
    try testing.expectEqual(@as(f32, 4), market.stockOf(&enc, .food));
}
