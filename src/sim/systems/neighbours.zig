//! `neighbours` — a stand-in Act II neighbour economy behind the MARKET view (`market.html`),
//! standing in for population, per-agent ledgers, valuation and trade evidence
//! (`docs/roadmap.md`), and the handlers that trade on it.
//!
//! `neighbour_deal` settles a `NeighbourDeal` with one neighbour on both sides in one function:
//! the neighbour's books and the agent's ledger and goods. It seeds the book on first use. A
//! refused deal changes nothing and is answered by `Refused`; one that settles emits
//! `NeighbourSettled`. In Act I, `post_offer` stands the lone actor's offers on the same book
//! (`Market.act_one`), each at most what the actor holds spare.
//!
//! The book (`Market`) is deterministic: `seed` builds the same neighbours every run from a
//! fixed LCG. Each neighbour has a trade (what it makes, what it buys), finite stocks it sells,
//! wants it buys, its own asking and bidding prices, and coin. The player posts sells and buys at
//! its own prices; `buyersFor`/`sellersFor` read how many neighbours would take a post. A
//! proposed deal is judged in the neighbour's own valuation (`verdict`), and an accepted one
//! settles both sides of the neighbour's books (`Market.settle`) and leaves evidence
//! (`evidence`); the player's side, the real ledger and goods, is `neighbour_deal`'s.
//!
//! Items are the six resources and six Act II goods, by catalog id.
//!
//! Before anyone else exists, the book holds the lone actor's Act I offers (`Offers`): no
//! neighbour reads them and there is no coin, so an offer is a quantity alone, keyed by what is
//! offered (`Holding`), since `items` holds no Act I good.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const ledger = @import("../queries/ledger.zig");
const ledger_sys = @import("./ledger.zig");
const capital = @import("../queries/capital.zig");
const capital_sys = @import("./capital.zig");
const stacks = @import("../queries/stacks.zig");
const stacks_sys = @import("./stacks.zig");
const res_mod = @import("../res.zig");
const roster = @import("../roster.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Resources = res_mod.Resources;
const Reason = events.Refused.Reason;

/// The neighbours the book is seeded with.
pub const people = 24;

/// What the settlement keeps back from trade, by item (`items`): a larder floor, a little
/// fiber, and some biomass to build with. A stand-in (`docs/roadmap.md`). What is held beyond
/// it is spare, which is what a neighbour's verdict weighs.
pub const reserve = blk: {
    var r: [item_count]f32 = @splat(0);
    r[0] = 6;
    r[1] = 2;
    r[5] = 10;
    break :blk r;
};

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

/// Stand each `PostOffer` on the book's Act I offers at most at the agent's spare, then hold
/// every standing offer to the player's spare as it is now, so a good sold to the passerby or
/// lost takes its offer down with it.
pub fn post_offer(
    w: *World,
    sim: *res_mod.Sim,
    cat: *const roster.Catalog,
    intents: ecs.EventReader(events.PostOffer, .neighbours),
    player: ecs.MaybeSingle(.{ Entity, comp.Granted, ecs.With(tag.Player) }),
) void {
    const offers = &sim.neighbours.act_one;
    while (intents.next()) |it| {
        if (it.item == .good and it.item.good >= cat.goods.len) continue;
        _ = offers.post(it.item, it.qty, spareOf(w, it.agent, it.item));
    }
    const p = player.get() orelse return;
    for (offers.qty[0..@min(offers.qty.len, 2 + cat.goods.len)], 0..) |q, k| {
        if (q == 0) continue;
        const h = Holding.ofKey(@intCast(k));
        _ = offers.post(h, q, spareOf(w, p[0], h));
    }
}

pub fn neighbour_deal(
    w: *World,
    res: *Resources,
    intents: ecs.EventReader(events.NeighbourDeal, .neighbours),
    settled: ecs.EventWriter(events.NeighbourSettled),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (intents.next()) |it| {
        if (deal(w, res, it)) |reason| {
            _ = refused.push(.{ .agent = it.agent, .intent = .neighbour_deal, .reason = reason });
        } else {
            _ = settled.push(.{ .agent = it.agent, .neighbour = it.neighbour });
        }
    }
}

/// Judge `it` in the neighbour's own valuation and against what the agent holds; on any failure
/// return the reason and change nothing, else settle both sides.
fn deal(w: *World, res: *Resources, it: events.NeighbourDeal) ?Reason {
    const m = &res.sim.neighbours;
    if (!m.seeded) m.seed(people);
    if (it.neighbour >= m.n) return .unavailable;
    var held: [item_count]f32 = undefined;
    var spare: [item_count]f32 = undefined;
    for (0..item_count) |i| {
        held[i] = heldItem(w, it.agent, &res.catalog, i);
        spare[i] = @max(0, held[i] - reserve[i]);
    }
    if (verdict(m.agents[it.neighbour], it.give, it.take, spare) != .accept) return .not_wanted;
    for (0..item_count) |i| if (@as(f32, @floatFromInt(it.give[i])) > held[i]) return .short;
    if (@as(f32, @floatFromInt(it.give[coin])) > ledger.balance(w, it.agent, .coin)) return .short;

    m.settle(it.neighbour, it.give, it.take);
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

pub const items = [_][]const u8{
    "food",         "fiber",      "fuel",         "metal",      "minerals",   "biomass",
    "brick",        "pottery",    "glass",        "work_clothes", "pick_axe",   "fish_net",
};
pub const item_count = items.len;
/// The first crafted item; below it are resources.
pub const first_crafted = 6;
/// Index of coin in a deal bundle (after the items).
pub const coin = item_count;
pub const bundle_len = item_count + 1;

/// What an item is worth to a typical neighbour, in coin.
pub const base = [item_count]u16{ 4, 3, 5, 11, 7, 4, 6, 7, 14, 8, 16, 18 };

pub const Trade = enum {
    forager,
    fisher,
    weaver,
    woodcutter,
    miner,
    smith,

    pub fn makes(self: Trade) usize {
        return switch (self) {
            .forager => 5,
            .fisher => 0,
            .weaver => 1,
            .woodcutter => 2,
            .miner => 4,
            .smith => 3,
        };
    }
    pub fn buys(self: Trade) []const usize {
        return switch (self) {
            .forager => &.{ 0, 1 },
            .fisher => &.{ 5, 2 },
            .weaver => &.{ 0, 5 },
            .woodcutter => &.{ 0, 5, 3 },
            .miner => &.{ 0, 1, 2 },
            .smith => &.{ 4, 2, 0 },
        };
    }
};

const first_names = [_][]const u8{ "Mira", "Tomas", "Odd", "Hesper", "Juno", "Caspar", "Rhea", "Bram", "Linnea", "Soren", "Vesna", "Edda", "Mikal", "Thora", "Ansel", "Petra", "Dagny", "Oren", "Sable", "Lior", "Nessa", "Garrick", "Ilva", "Roth" };
const last_names = [_][]const u8{ "Halt", "Vane", "Orrick", "Bray", "Sund", "Ferrow", "Kell", "Dace", "Mord", "Lahn", "Virek", "Ost", "Crale", "Benn", "Ryne", "Thall" };

pub const max_agents = 24;

pub const Agent = struct {
    first: u8 = 0,
    last: u8 = 0,
    trade: Trade = .forager,
    /// Units it offers, by item.
    sells: [item_count]u16 = @splat(0),
    /// Units it wants, by item.
    buys: [item_count]u16 = @splat(0),
    /// Its asking price for what it sells, and its bid for what it buys, by item.
    ask: [item_count]u16 = @splat(0),
    bid: [item_count]u16 = @splat(0),
    coin: u16 = 0,

    pub fn firstName(self: Agent) []const u8 {
        return first_names[self.first];
    }
    pub fn lastName(self: Agent) []const u8 {
        return last_names[self.last];
    }
    /// What it would pay for, or take for, one unit of `item`: its bid if it buys it, else its
    /// ask, else the base value.
    pub fn value(self: Agent, item: usize) u16 {
        if (self.bid[item] > 0) return self.bid[item];
        if (self.ask[item] > 0) return self.ask[item];
        return base[item];
    }
};

pub const Post = struct { qty: u16 = 0, price: u16 = 0 };
pub const Evidence = struct { item: u8, coin: u16 };

/// One thing the lone actor holds in Act I and may offer: one of its two stocks, or a good by
/// its catalog index.
pub const Holding = union(enum) {
    food,
    biomass,
    good: u16,

    /// The holding as one number, what `Offers` and a repeated row are keyed by: food 0,
    /// materials 1, a good its catalog index plus 2.
    pub fn key(self: Holding) u16 {
        return switch (self) {
            .food => 0,
            .biomass => 1,
            .good => |gi| 2 + gi,
        };
    }

    pub fn ofKey(k: u16) Holding {
        return switch (k) {
            0 => .food,
            1 => .biomass,
            else => .{ .good = k - 2 },
        };
    }

    /// What of `held` units of `h` the lone actor may offer: the larder and the stockpile are the
    /// body's and stay whole, and a good keeps the one unit whose effect is in use, so only a second
    /// pair of sandals or a second hatchet is spare (the Act I holdings' spare units read the same).
    pub fn spare(h: Holding, held: f32) f32 {
        return switch (h) {
            .food, .biomass => 0,
            .good => @max(0, held - 1),
        };
    }
};

/// The lone actor's offers in Act I, a quantity per holding (`Holding.key`). No price: there is
/// no coin in Act I. They do not carry into Act II: the curtain empties the book, and the Act II
/// market starts from its own seed.
pub const Offers = struct {
    pub const len = 2 + roster.max_goods;
    qty: [len]u16 = @splat(0),

    pub fn of(self: *const Offers, h: Holding) u16 {
        return self.qty[h.key()];
    }

    /// Offer `qty` of `h`, at most its whole spare units (`spareOf`). Returns what stands.
    pub fn post(self: *Offers, h: Holding, qty: u32, spare: f32) u16 {
        const cap: u32 = @intFromFloat(@floor(@max(0, spare)));
        const q: u16 = @intCast(@min(qty, cap, std.math.maxInt(u16)));
        self.qty[h.key()] = q;
        return q;
    }

    /// How many holdings are offered.
    pub fn count(self: *const Offers) u32 {
        var n: u32 = 0;
        for (self.qty) |q| n += @intFromBool(q > 0);
        return n;
    }

    /// How many units are offered, over every holding.
    pub fn units(self: *const Offers) u32 {
        var n: u32 = 0;
        for (self.qty) |q| n += q;
        return n;
    }
};

pub const Market = struct {
    agents: [max_agents]Agent = @splat(.{}),
    n: u8 = 0,
    sell_posts: [item_count]Post = @splat(.{}),
    buy_posts: [item_count]Post = @splat(.{}),
    /// The lone actor's Act I offers.
    act_one: Offers = .{},
    history: [64]Evidence = undefined,
    history_len: u8 = 0,
    seeded: bool = false,

    pub fn people(self: *const Market) []const Agent {
        return self.agents[0..self.n];
    }

    /// The lowest, highest and latest coin paid per unit of `item`, from trades that happened.
    pub fn evidence(self: *const Market, item: usize) ?struct { lo: u16, hi: u16, last: u16 } {
        var lo: u16 = std.math.maxInt(u16);
        var hi: u16 = 0;
        var last: ?u16 = null;
        for (self.history[0..self.history_len]) |h| {
            if (h.item != item) continue;
            lo = @min(lo, h.coin);
            hi = @max(hi, h.coin);
            last = h.coin;
        }
        const l = last orelse return null;
        return .{ .lo = lo, .hi = hi, .last = l };
    }

    fn record(self: *Market, item: usize, price: u16) void {
        if (self.history_len == self.history.len) {
            std.mem.copyForwards(Evidence, self.history[0 .. self.history.len - 1], self.history[1..]);
            self.history_len -= 1;
        }
        self.history[self.history_len] = .{ .item = @intCast(item), .coin = price };
        self.history_len += 1;
    }

    /// Neighbours whose bid would take a sell post of `item` at `price`.
    pub fn buyersFor(self: *const Market, item: usize, price: u16) u32 {
        var n: u32 = 0;
        for (self.people()) |a| n += @intFromBool(a.buys[item] > 0 and a.bid[item] >= price);
        return n;
    }

    /// Neighbours whose ask would fill a buy post of `item` at `price`.
    pub fn sellersFor(self: *const Market, item: usize, price: u16) u32 {
        var n: u32 = 0;
        for (self.people()) |a| n += @intFromBool(a.sells[item] > 0 and a.ask[item] <= price);
        return n;
    }

    /// Units of `item` neighbours offer, and how many offer it.
    pub fn offered(self: *const Market, item: usize) struct { units: u32, by: u32 } {
        var units: u32 = 0;
        var by: u32 = 0;
        for (self.people()) |a| if (a.sells[item] > 0) {
            units += a.sells[item];
            by += 1;
        };
        return .{ .units = units, .by = by };
    }

    /// Units of `item` neighbours want, and how many want it.
    pub fn wanted(self: *const Market, item: usize) struct { units: u32, by: u32 } {
        var units: u32 = 0;
        var by: u32 = 0;
        for (self.people()) |a| if (a.buys[item] > 0) {
            units += a.buys[item];
            by += 1;
        };
        return .{ .units = units, .by = by };
    }

    /// Every offer and want standing on the market: an offer is one neighbour selling one item,
    /// one item the player posts to sell or one holding the lone actor offers in Act I, a want
    /// one neighbour still wanting one item or one item the player posts to buy.
    pub fn standing(self: *const Market) struct { offers: u32, wants: u32 } {
        var offers: u32 = self.act_one.count();
        var wants: u32 = 0;
        for (self.people()) |a| for (0..item_count) |i| {
            offers += @intFromBool(a.sells[i] > 0);
            wants += @intFromBool(a.buys[i] > 0);
        };
        for (self.sell_posts, self.buy_posts) |s, b| {
            offers += @intFromBool(s.qty > 0);
            wants += @intFromBool(b.qty > 0);
        }
        return .{ .offers = offers, .wants = wants };
    }

    /// Settle an accepted deal on the neighbour's books: it takes `give` (the player's side),
    /// hands over `take`, and the trade leaves evidence per unit of what it sold.
    pub fn settle(self: *Market, agent: usize, give: [bundle_len]u16, take: [bundle_len]u16) void {
        const a = &self.agents[agent];
        for (0..item_count) |i| {
            a.buys[i] -|= give[i];
            a.sells[i] -|= take[i];
        }
        a.coin +|= give[coin];
        a.coin -|= take[coin];
        const paid = valueOf(a.*, give);
        for (0..item_count) |i| if (take[i] > 0) self.record(i, @intCast(@max(1, paid / take[i])));
    }

    /// Build the neighbours: `n` people, deterministic.
    pub fn seed(self: *Market, n: u8) void {
        var lcg: u32 = 20261019;
        const rnd = struct {
            fn next(s: *u32) f32 {
                s.* = s.* *% 1103515245 +% 12345;
                return @as(f32, @floatFromInt((s.* >> 8) & 0xffff)) / 65536.0;
            }
        }.next;
        self.* = .{};
        self.n = @min(n, max_agents);
        const trades = std.enums.values(Trade);
        for (self.agents[0..self.n], 0..) |*a, i| {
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
        for (self.agents[0..@min(self.n, 16)], 0..) |a, i| {
            if (i % 3 == 2) continue;
            const g = a.trade.makes();
            self.record(g, @max(1, @as(u16, @intFromFloat(@round(@as(f32, @floatFromInt(a.ask[g])) * (0.85 + rnd(&lcg) * 0.3))))));
        }
        self.seeded = true;
    }
};

/// What a bundle is worth to `a`, in coin: coin at face, items at the neighbour's own value.
pub fn valueOf(a: Agent, bundle: [bundle_len]u16) u32 {
    var total: u32 = bundle[coin];
    for (0..item_count) |i| total += @as(u32, bundle[i]) * a.value(i);
    return total;
}

pub const Verdict = union(enum) {
    /// Nothing on one side.
    idle,
    /// The neighbour buys none of what the player offers, and no coin is offered.
    refuse,
    accept,
    /// The neighbour would want about `more` more of `item`.
    counter: struct { item: usize, more: u32 },
};

/// Whether `a` wants any of what the player holds spare.
pub fn wantsAny(a: Agent, spare: [item_count]f32) bool {
    for (0..item_count) |i| if (a.buys[i] > 0 and spare[i] >= 1) return true;
    return false;
}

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
    try testing.expectEqual(@as(u16, 1), offers.of(.{ .good = hatchet }));
    try testing.expectEqual(@as(u16, 0), offers.of(.{ .good = sandals }));
    try testing.expectEqual(@as(u16, 0), offers.of(.food));
    try testing.expectEqual(@as(u32, 1), res.sim.neighbours.standing().offers);

    // The spare hatchet sold: the offer goes with it, with no intent.
    stacks_sys.set(&w, cat, e, hatchet, 1);
    res.events.update();
    res.events.update();
    ecs.run(&w, &res, post_offer);
    try testing.expectEqual(@as(u16, 0), offers.of(.{ .good = hatchet }));
    try testing.expectEqual(@as(u32, 0), res.sim.neighbours.standing().offers);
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
    try testing.expectEqual(@as(u16, 1), m.act_one.post(sandals, 3, Holding.spare(sandals, 2)));
    try testing.expectEqual(@as(u16, 0), m.act_one.post(.food, 2, Holding.spare(.food, 11.6)));
    try testing.expectEqual(@as(u16, 1), m.act_one.of(sandals));
    try testing.expectEqual(@as(u32, 1), m.act_one.count());
    try testing.expectEqual(@as(u32, 1), m.act_one.units());
    try testing.expectEqual(@as(u32, 1), m.standing().offers);
    try testing.expectEqual(@as(u32, 0), m.standing().wants);

    // Taken down, it stands no more.
    _ = m.act_one.post(sandals, 0, 1);
    try testing.expectEqual(@as(u32, 0), m.standing().offers);
}
