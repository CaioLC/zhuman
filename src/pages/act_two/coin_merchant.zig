//! `act_two/coin_merchant` — the Act II **Coin Merchant** on the shared trade dialog.
//!
//! The lots are the merchant's records (`sim.market.merchant.lots`) priced in the stand-in Coin
//! at this visit's price levels, with the stock left this visit from `Sim.merchant`; the balances
//! are what the settlement holds: each stockpile the total of the goods that count toward it, and
//! each good by its tag. A settlement is a `MerchantDeal` event: the handler revalidates it and
//! moves both sides, and the dialog reads the `Traded` event back to flash the slip and keep the
//! visit's tally, which is display state on the page's `TradeState`.

const std = @import("std");
const ha = @import("ha");

const roster = ha.sim.roster;
const actions = ha.sim.queries.actions;
const holdings = ha.sim.queries.holdings;
const merchant = ha.sim.queries.merchant;
const market = ha.sim.queries.market;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;
const Tag = ha.sim.ecs.Tag;
const uic = ha.ui_client;
const Node = uic.Node;
const UiCtx = uic.UiCtx;
const TradeState = uic.UiState.TradeState;

const fx = @import("./fixtures.zig");
const a2_status = @import("./status.zig");
const t = @import("../templates/root.zig");

/// The stockpiles the merchant's balances list, in order, by name (a `roster.Cost` field, or
/// coin); goods the lots name follow.
const stocks = [_][]const u8{ "coin", "food", "fiber", "fuel", "metal", "minerals", "biomass" };

/// A term's item resolved against the catalog: a stockpile, or a good by its tag (a building
/// among them), with the player's word for it.
const Resolved = struct {
    /// The term's name: a stockpile's (`biomass`, `coin`) or a tag as written.
    name: []const u8,
    /// The good's tag; null for a stockpile.
    good: ?Tag,
    /// Whether the good is a building, which is raised, never traded.
    building: bool = false,
    key: []const u8,
};

/// The term named `name`: a stockpile by its words (`materials`), a good by its tag as written
/// (`actions.goodName`); null when it names neither.
fn resolve(cat: *const roster.Catalog, name: []const u8) ?Resolved {
    if (t.stockpileNamed(name)) |s| return .{ .name = name, .good = null, .key = s.word };
    const g = roster.find_good_named(cat, name) orelse return null;
    const tag = roster.tag_of(g);
    return .{ .name = name, .good = tag, .building = g.tag(ha.sim.tag.Building), .key = actions.goodName(tag) };
}

/// What agent `e` holds of `r`: a stockpile's total (`a2_status.held`), a good's amount.
fn heldOf(world: *const World, e: Entity, r: Resolved) f32 {
    if (r.good) |tag| return holdings.amount(world, e, tag);
    return a2_status.held(world, e, r.name);
}

/// Lot `li`'s terms as the dialog's, at this visit's amounts (`merchant.amount`).
fn termsOf(arena: std.mem.Allocator, cat: *const roster.Catalog, visit: *const ha.sim.market.merchant.Visit, li: usize, terms: []const ha.sim.roster.ItemAmount) ![]t.TradeTerm {
    var out: std.ArrayList(t.TradeTerm) = .empty;
    for (terms) |term| {
        const r = resolve(cat, term.name) orelse continue;
        try out.append(arena, .{ .key = r.key, .n = merchant.amount(visit, li, term), .stock = r.good == null });
    }
    return out.items;
}

/// The balances' keys in order: the stockpiles, then every good a lot names that is no building,
/// once each. Fixed by the records, so the visit's tally indexes them whether or not the dialog is
/// open.
fn balanceKeys(arena: std.mem.Allocator, cat: *const roster.Catalog) ![]const Resolved {
    var keys: std.ArrayList(Resolved) = .empty;
    for (stocks) |name| try keys.append(arena, resolve(cat, name).?);
    for (ha.sim.market.merchant.lots) |lot| for ([_][]const ha.sim.roster.ItemAmount{ lot.price, lot.receive }) |side| for (side) |term| {
        const r = resolve(cat, term.name) orelse continue;
        if (r.good == null or r.building) continue;
        var seen = false;
        for (keys.items) |k| seen = seen or std.mem.eql(u8, k.key, r.key);
        if (seen) continue;
        try keys.append(arena, r);
    };
    return keys.items;
}

/// Add a settled trade of `lots` of lot `li` to the visit's tally, by balance.
fn tally(cat: *const roster.Catalog, visit: *const ha.sim.market.merchant.Visit, keys: []const Resolved, ts: *TradeState, li: usize, lots: u32) void {
    if (li >= ha.sim.market.merchant.lots.len) return;
    const rec = ha.sim.market.merchant.lots[li];
    const scale: f32 = @floatFromInt(lots);
    for ([_][]const ha.sim.roster.ItemAmount{ rec.price, rec.receive }, [_]f32{ -1, 1 }) |side, sign| for (side) |term| {
        const r = resolve(cat, term.name) orelse continue;
        for (keys, 0..) |k, bi| {
            if (bi >= ts.visit.len) break;
            if (std.mem.eql(u8, k.key, r.key)) ts.visit[bi] += sign * merchant.amount(visit, li, term) * scale;
        }
    };
}

/// Build the merchant dialog when `ts.open` and settle what it asks this frame. Returns the
/// overlay root (or null when closed).
pub fn coin_merchant(ctx: *UiCtx, world: *const World, e: Entity, id: []const u8, ts: *TradeState) !?*Node {
    const standing = ctx.res.game.sim.exchange.standing;
    const visit_now = &ctx.res.game.sim.merchant;
    const a = ctx.arena;
    const cat = &ctx.res.game.catalog;

    // The trades the handler settled since the last build: the slip flashes, the tally moves.
    const heard = ctx.res.game.events.readerAt(ha.sim.events.Traded, &ts.heard);
    while (heard.next()) |f| {
        if (f.with != .merchant or f.agent != e) continue;
        ts.settled = true;
        tally(cat, visit_now, try balanceKeys(a, cat), ts, f.lot, f.lots);
    }
    // The cart leaving closes the dialog and ends the visit's tally; a standing Exchange never
    // leaves.
    if (!standing and !market.merchantDealable(visit_now)) {
        ts.open = false;
        ts.visit = @splat(0);
    }
    if (!ts.open) return null;

    // Balances: the stockpiles, then every good a lot names, once each (`balanceKeys`).
    const keys = try balanceKeys(a, cat);
    const balances = try a.alloc(t.TradeBalance, keys.len);
    for (keys, balances) |k, *b| b.* = .{ .key = k.key, .held = heldOf(world, e, k) };

    const lots = try a.alloc(t.TradeLot, ha.sim.market.merchant.lots.len);
    for (ha.sim.market.merchant.lots, lots, 0..) |src, *dst, i| {
        dst.* = .{
            .id = src.id,
            .mode = if (src.sell) .sell else .buy,
            .lot = src.lot,
            .effect = merchant.effectOf(cat, i),
            .price = try termsOf(a, cat, visit_now, i, src.price),
            .receive = try termsOf(a, cat, visit_now, i, src.receive),
            .stock = merchant.stockLeft(visit_now, i),
            .consequence = src.consequence,
        };
    }
    const book = t.TradeBook{ .lots = lots, .balances = balances };

    const visit = try a.alloc(t.TradeDelta, @min(balances.len, ts.visit.len));
    for (visit, 0..) |*d, i| d.* = .{ .key = balances[i].key, .n = ts.visit[i] };

    // A standing Exchange speaks through the same dialog under its own identity; the
    // merchant's kicker counts down its stay.
    const meta = if (standing) fx.exchange_meta else try a.print("MARKET OPEN {d:.1} DAYS", .{fx.merchantDaysLeft(ctx.res)});
    const res = try t.trade_dialog(ctx, id, if (standing) .exchange else .merchant, meta, book, visit, ts);

    // A settlement is an event; the handler revalidates it against the visit and the ledger.
    if (res.settle) |s| for (ha.sim.market.merchant.lots, 0..) |src, i| {
        if (src.id != s.id) continue;
        _ = ctx.res.game.events.writer(ha.sim.events.MerchantDeal).push(.{ .agent = e, .lot = @intCast(i), .lots = s.lots });
    };

    // Escape / × / LEAVE closes.
    if (res.dismissed) ts.open = false;
    return if (ts.open) res.root else null;
}
