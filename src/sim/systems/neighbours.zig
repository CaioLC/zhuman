//! `neighbours` — the handlers that trade on the neighbour book (`res.zig`'s `neighbours`, held
//! on `Sim.neighbours`), and the writes that change it.
//!
//! `neighbour_deal` settles a `NeighbourDeal` with one neighbour on both sides in one function:
//! the neighbour's books and the agent's ledger and goods. A refused deal changes nothing and is
//! answered by `Refused`; one that settles emits `NeighbourSettled`. `set_post` sets one of the
//! player's Act II posts, an offer at most what the agent holds spare (`postItem`). In Act I,
//! `post_offer` stands the lone actor's offers on the same book (`Market.act_one`), each at most
//! what the actor holds spare (`post`).
//!
//! The book is deterministic: `seed` builds the same neighbours every run from a fixed LCG. A
//! proposed deal is judged in the neighbour's own valuation (`neighbours.verdict`), and an
//! accepted one settles both sides of the neighbour's books (`settle`) and leaves evidence
//! (`record`); the player's side, the real ledger and goods, is `neighbour_deal`'s. What reads
//! the book, how many neighbours would take a post among it, is `queries/neighbours.zig`.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const ledger = @import("../queries/ledger.zig");
const ledger_sys = @import("./ledger.zig");
const capital_sys = @import("./capital.zig");
const stacks_sys = @import("./stacks.zig");
const neighbours = @import("../queries/neighbours.zig");
const res_mod = @import("../res.zig");
const roster = @import("../roster.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Resources = res_mod.Resources;
const Reason = events.Refused.Reason;
const Market = res_mod.neighbours.Market;
const Offers = res_mod.neighbours.Offers;
const Holding = res_mod.neighbours.Holding;
const Trade = res_mod.neighbours.Trade;
const Evidence = res_mod.neighbours.Evidence;
const Post = res_mod.neighbours.Post;
const Side = res_mod.neighbours.Side;
const post_max = res_mod.neighbours.post_max;
const people = res_mod.neighbours.people;
const reserve = res_mod.neighbours.reserve;
const items = res_mod.neighbours.items;
const item_count = res_mod.neighbours.item_count;
const first_crafted = res_mod.neighbours.first_crafted;
const coin = res_mod.neighbours.coin;
const bundle_len = res_mod.neighbours.bundle_len;
const base = res_mod.neighbours.base;
const max_agents = res_mod.neighbours.max_agents;
const first_names = res_mod.neighbours.first_names;
const last_names = res_mod.neighbours.last_names;

/// Stand each `PostOffer` on the book's Act I offers at most at the agent's spare, then hold
/// every standing offer to the player's spare as it is now, so a good sold to the passerby or
/// lost takes its offer down with it.
pub fn post_offer(
    w: *World,
    sim: *res_mod.Sim,
    cat: *const roster.Catalog,
    post_offers: ecs.EventReader(events.PostOffer, .neighbours),
    player: ecs.MaybeSingle(.{ Entity, comp.Granted, ecs.With(tag.Player) }),
) void {
    const offers = &sim.neighbours.act_one;
    while (post_offers.next()) |it| {
        if (it.item == .good and it.item.good >= cat.goods.len) continue;
        _ = post(offers, it.item, it.qty, neighbours.spareOf(w, it.agent, it.item));
    }
    const p = player.get() orelse return;
    for (offers.qty[0..@min(offers.qty.len, 2 + cat.goods.len)], 0..) |q, k| {
        if (q == 0) continue;
        const h = Holding.ofKey(@intCast(k));
        _ = post(offers, h, q, neighbours.spareOf(w, p[0], h));
    }
}

pub fn neighbour_deal(
    w: *World,
    res: *Resources,
    neighbour_deals: ecs.EventReader(events.NeighbourDeal, .neighbours),
    settled: ecs.EventWriter(events.NeighbourSettled),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (neighbour_deals.next()) |it| {
        if (deal(w, res, it)) |reason| {
            _ = refused.push(.{ .agent = it.agent, .event = .neighbour_deal, .reason = reason });
        } else {
            _ = settled.push(.{ .agent = it.agent, .neighbour = it.neighbour });
        }
    }
}

/// Set each `SetPost` on the player's posts (`postItem`), an offer at most the agent's spare: what
/// it holds of the item beyond `reserve`, as the neighbours weigh it. An unseeded book is seeded
/// first, as `neighbour_deal` seeds it, so a later seed does not take the post down.
pub fn set_post(
    w: *const World,
    sim: *res_mod.Sim,
    cat: *const roster.Catalog,
    set_posts: ecs.EventReader(events.SetPost, .neighbours),
) void {
    const m = &sim.neighbours;
    while (set_posts.next()) |it| {
        if (it.item >= item_count) continue;
        if (!m.seeded) seed(m, people);
        const spare = @max(0, neighbours.heldItem(w, it.agent, cat, it.item) - reserve[it.item]);
        _ = postItem(m, it.side, it.item, it.qty, it.price, spare);
    }
}

/// Judge `it` in the neighbour's own valuation and against what the agent holds; on any failure
/// return the reason and change nothing, else settle both sides.
fn deal(w: *World, res: *Resources, it: events.NeighbourDeal) ?Reason {
    const m = &res.sim.neighbours;
    if (!m.seeded) seed(m, people);
    if (it.neighbour >= m.n) return .unavailable;
    var held: [item_count]f32 = undefined;
    var spare: [item_count]f32 = undefined;
    for (0..item_count) |i| {
        held[i] = neighbours.heldItem(w, it.agent, &res.catalog, i);
        spare[i] = @max(0, held[i] - reserve[i]);
    }
    if (neighbours.verdict(m.agents[it.neighbour], it.give, it.take, spare) != .accept) return .not_wanted;
    for (0..item_count) |i| if (@as(f32, @floatFromInt(it.give[i])) > held[i]) return .short;
    if (@as(f32, @floatFromInt(it.give[coin])) > ledger.balance(w, it.agent, .coin)) return .short;

    settle(m, it.neighbour, it.give, it.take);
    for (0..item_count) |i| {
        if (it.give[i] > 0) moveItem(w, it.agent, res, i, -@as(f32, @floatFromInt(it.give[i])));
        if (it.take[i] > 0) moveItem(w, it.agent, res, i, @floatFromInt(it.take[i]));
    }
    _ = ledger_sys.move(w, it.agent, .coin, @as(f32, @floatFromInt(it.take[coin])) - @as(f32, @floatFromInt(it.give[coin])));
    return null;
}

/// Move `n` of item `i` into (or, negative, out of) the agent's holdings: a resource on the
/// ledger, a good through `capital`, so its effect lands or leaves once.
fn moveItem(w: *World, e: Entity, res: *Resources, i: usize, n: f32) void {
    const item = ledger.item(&res.catalog, items[i]) orelse return;
    switch (item) {
        .resource => |r| _ = ledger_sys.move(w, e, r, n),
        .good => |gi| {
            const units: u32 = @intFromFloat(@abs(n));
            if (n > 0) capital_sys.acquire(w, e, res, gi, units) else _ = capital_sys.release(w, e, res, gi, units);
        },
        // A building is raised, never traded.
        .building => {},
    }
}

// —— The book's writes —————————————————————————————————————————————————————————————————

/// Offer `qty` of `h` on the Act I offers, at most its whole spare units (`neighbours.spareOf`).
/// Returns what stands.
pub fn post(offers: *Offers, h: Holding, qty: u32, spare: f32) u16 {
    const cap: u32 = @intFromFloat(@floor(@max(0, spare)));
    const q: u16 = @intCast(@min(qty, cap, std.math.maxInt(u16)));
    offers.qty[h.key()] = q;
    return q;
}

/// Set the player's post on `side` of item `i` to `qty` units at `price` coin: an offer's units at
/// most its whole `spare` units, a want's at most `post_max` (`spare` is not read), and the price
/// within `[1, post_max]`. Returns what stands.
pub fn postItem(m: *Market, side: Side, i: usize, qty: u32, price: u32, spare: f32) Post {
    const cap: u32 = switch (side) {
        .sell => @intFromFloat(@floor(@max(0, spare))),
        .buy => post_max,
    };
    const stands: Post = .{
        .qty = @intCast(@min(qty, cap, std.math.maxInt(u16))),
        .price = @intCast(std.math.clamp(price, 1, post_max)),
    };
    switch (side) {
        .sell => m.sell_posts[i] = stands,
        .buy => m.buy_posts[i] = stands,
    }
    return stands;
}

/// Settle an accepted deal on the neighbour's books: it takes `give` (the player's side),
/// hands over `take`, and the trade leaves evidence per unit of what it sold.
fn settle(m: *Market, agent: usize, give: [bundle_len]u16, take: [bundle_len]u16) void {
    const a = &m.agents[agent];
    for (0..item_count) |i| {
        a.buys[i] -|= give[i];
        a.sells[i] -|= take[i];
    }
    a.coin +|= give[coin];
    a.coin -|= take[coin];
    const paid = neighbours.valueOf(a.*, give);
    for (0..item_count) |i| if (take[i] > 0) record(m, i, @intCast(@max(1, paid / take[i])));
}

fn record(m: *Market, item: usize, price: u16) void {
    if (m.history_len == m.history.len) {
        std.mem.copyForwards(Evidence, m.history[0 .. m.history.len - 1], m.history[1..]);
        m.history_len -= 1;
    }
    m.history[m.history_len] = .{ .item = @intCast(item), .coin = price };
    m.history_len += 1;
}

/// Build the neighbours: `n` people, deterministic. The curtain seeds the book as it empties it
/// (`curtain.cross_curtain`), a load seeds an unseeded book when the run it loads is past the
/// curtain (`save.apply`), `neighbour_deal` seeds an unseeded book before it judges a deal, and
/// `set_post` before it sets a post.
pub fn seed(m: *Market, n: u8) void {
    var lcg: u32 = 20261019;
    const rnd = struct {
        fn next(s: *u32) f32 {
            s.* = s.* *% 1103515245 +% 12345;
            return @as(f32, @floatFromInt((s.* >> 8) & 0xffff)) / 65536.0;
        }
    }.next;
    m.* = .{};
    m.n = @min(n, max_agents);
    const trades = std.enums.values(Trade);
    for (m.agents[0..m.n], 0..) |*a, i| {
        const trade = trades[i % trades.len];
        a.* = .{ .first = @intCast(i % first_names.len), .last = @intCast((i * 7 + i / first_names.len) % last_names.len), .trade = trade };
        const makes = trade.makes();
        a.sells[makes] = 4 + @as(u16, @intFromFloat(rnd(&lcg) * 14));
        if (rnd(&lcg) < 0.5) {
            const g = first_crafted + @as(usize, @intFromFloat(rnd(&lcg) * (item_count - first_crafted)));
            a.sells[g] += 1 + @as(u16, @intFromFloat(rnd(&lcg) * 5));
        }
        for (trade.buys()) |b| a.buys[b] = 2 + @as(u16, @intFromFloat(rnd(&lcg) * 8));
        if (rnd(&lcg) < 0.5) {
            const g = first_crafted + @as(usize, @intFromFloat(rnd(&lcg) * (item_count - first_crafted)));
            if (a.sells[g] == 0) a.buys[g] = 1 + @as(u16, @intFromFloat(rnd(&lcg) * 4));
        }
        for (0..item_count) |it| {
            const b: f32 = @floatFromInt(base[it]);
            if (a.sells[it] > 0) a.ask[it] = @max(1, @as(u16, @intFromFloat(@round(b * (0.75 + rnd(&lcg) * 0.6)))));
            if (a.buys[it] > 0) a.bid[it] = @max(1, @as(u16, @intFromFloat(@round(b * (0.8 + rnd(&lcg) * 0.6)))));
        }
        a.coin = 10 + @as(u16, @intFromFloat(rnd(&lcg) * 40));
    }
    // A little evidence: some of the first neighbours have already sold what they make.
    for (m.agents[0..@min(m.n, 16)], 0..) |a, i| {
        if (i % 3 == 2) continue;
        const g = a.trade.makes();
        record(m, g, @max(1, @as(u16, @intFromFloat(@round(@as(f32, @floatFromInt(a.ask[g])) * (0.85 + rnd(&lcg) * 0.3))))));
    }
    m.seeded = true;
}

// ============================ Tests ==========================================

const testing = std.testing;

fn rig() !Resources {
    var res = Resources{ .catalog = try roster.load(testing.allocator, roster.shipped, null) };
    res.events.update();
    return res;
}

test "post_offer stands an Act I offer at most at the spare, and takes it down when the spare goes" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = @import("./run.zig").spawn_player(&w);
    const hatchet = cat.goodIndex("hatchet").?;
    const sandals = cat.goodIndex("sandals").?;
    stacks_sys.set(&w, cat, e, hatchet, 2);
    stacks_sys.set(&w, cat, e, sandals, 1);
    w.get(e, comp.InventoryFood).?.v = 12;

    // Three hatchets asked, one spare: one stands. The only pair of sandals and the larder are
    // not spare: nothing stands.
    _ = res.events.writer(events.PostOffer).push(.{ .agent = e, .item = .{ .good = hatchet }, .qty = 3 });
    _ = res.events.writer(events.PostOffer).push(.{ .agent = e, .item = .{ .good = sandals }, .qty = 1 });
    _ = res.events.writer(events.PostOffer).push(.{ .agent = e, .item = .food, .qty = 4 });
    ecs.run(&w, &res, post_offer);
    const offers = &res.sim.neighbours.act_one;
    try testing.expectEqual(@as(u16, 1), neighbours.offerOf(offers, .{ .good = hatchet }));
    try testing.expectEqual(@as(u16, 0), neighbours.offerOf(offers, .{ .good = sandals }));
    try testing.expectEqual(@as(u16, 0), neighbours.offerOf(offers, .food));
    try testing.expectEqual(@as(u32, 1), neighbours.standing(&res.sim.neighbours).offers);

    // The spare hatchet sold: the offer goes with it, with no event.
    stacks_sys.set(&w, cat, e, hatchet, 1);
    res.events.update();
    res.events.update();
    ecs.run(&w, &res, post_offer);
    try testing.expectEqual(@as(u16, 0), neighbours.offerOf(offers, .{ .good = hatchet }));
    try testing.expectEqual(@as(u32, 0), neighbours.standing(&res.sim.neighbours).offers);
}

test "set_post writes the player's post, an offer held to the spare and the price within its range" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try rig();
    defer res.catalog.deinit();
    const e = @import("./run.zig").spawn_player(&w);
    // Nine food, six of it kept back (`reserve`): three spare.
    _ = ledger_sys.move(&w, e, .food, 9 - ledger.balance(&w, e, .food));

    // Five offered, three stand; a want stands as asked.
    _ = res.events.writer(events.SetPost).push(.{ .agent = e, .side = .sell, .item = 0, .qty = 5, .price = 6 });
    _ = res.events.writer(events.SetPost).push(.{ .agent = e, .side = .buy, .item = 3, .qty = 4, .price = 12 });
    ecs.run(&w, &res, set_post);
    const m = &res.sim.neighbours;
    try testing.expectEqual(Post{ .qty = 3, .price = 6 }, m.sell_posts[0]);
    try testing.expectEqual(Post{ .qty = 4, .price = 12 }, m.buy_posts[3]);

    // Down to the reserve, nothing is spare and the offer stands at none. A price outside the
    // range is brought into it, and a want past `post_max` is held to it.
    _ = ledger_sys.move(&w, e, .food, -3);
    res.events.update();
    _ = res.events.writer(events.SetPost).push(.{ .agent = e, .side = .sell, .item = 0, .qty = 2, .price = 0 });
    _ = res.events.writer(events.SetPost).push(.{ .agent = e, .side = .buy, .item = 3, .qty = 500, .price = 500 });
    ecs.run(&w, &res, set_post);
    try testing.expectEqual(Post{ .qty = 0, .price = 1 }, m.sell_posts[0]);
    try testing.expectEqual(Post{ .qty = post_max, .price = post_max }, m.buy_posts[3]);
}


test "an Act I offer is keyed by its holding, capped at the spare and counted in the market's standing" {
    var m: Market = .{};
    const sandals: Holding = .{ .good = 7 };
    try testing.expectEqual(sandals, Holding.ofKey(sandals.key()));
    try testing.expectEqual(Holding.biomass, Holding.ofKey((@as(Holding, .biomass)).key()));

    // The stocks are the body's: nothing of them is spare. A good keeps one unit.
    try testing.expectEqual(@as(f32, 0), Holding.spare(.food, 11.6));
    try testing.expectEqual(@as(f32, 0), Holding.spare(.biomass, 31));
    try testing.expectEqual(@as(f32, 1), Holding.spare(sandals, 2));
    try testing.expectEqual(@as(f32, 0), Holding.spare(sandals, 1));
    try testing.expectEqual(@as(f32, 0), Holding.spare(sandals, 0));

    // An offer stands at most at the spare.
    try testing.expectEqual(@as(u16, 1), post(&m.act_one, sandals, 3, Holding.spare(sandals, 2)));
    try testing.expectEqual(@as(u16, 0), post(&m.act_one, .food, 2, Holding.spare(.food, 11.6)));
    try testing.expectEqual(@as(u16, 1), neighbours.offerOf(&m.act_one, sandals));
    try testing.expectEqual(@as(u32, 1), neighbours.offerCount(&m.act_one));
    try testing.expectEqual(@as(u32, 1), neighbours.offerUnits(&m.act_one));
    try testing.expectEqual(@as(u32, 1), neighbours.standing(&m).offers);
    try testing.expectEqual(@as(u32, 0), neighbours.standing(&m).wants);

    // Taken down, it stands no more.
    _ = post(&m.act_one, sandals, 0, 1);
    try testing.expectEqual(@as(u32, 0), neighbours.standing(&m).offers);
}
