/// The live Act-I page while the actor is alive: header and run context, the complete
/// Status rail and ACTIONS/BUILD/MARKET workspace, the event log (MARKET, a focus view, drops it), and
/// an optional overlay: the trade dialog, or a generator's recipe dialog. Both keep their state
/// on an always-built node, so a focus view that hides the strip loses nothing.
const std = @import("std");
// general lib ECS
const ha = @import("ha");
const ecs = ha.sim.ecs;
const comp = ha.sim.comp;
const tag = ha.sim.tag;
const actions = ha.sim.queries.actions;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;
// Ui Interface
const uic = ha.ui_client;
const Node = uic.Node;
// Game templates + helpers
const t = @import("./templates/root.zig");
const act_one_status = @import("./act_one/status.zig");
const views = @import("./views.zig");

pub const Options = struct {
    /// Open the work surface on this view (a fixture's first frame); null keeps the selection.
    initial_view: ?usize = null,
    /// Collapse the Status rail on this frame (a fixture's first frame); null leaves it.
    initial_collapsed: ?bool = null,
    /// Open the trade dialog on this frame if the passerby is dealable (a fixture's first frame).
    open_trade: bool = false,
    /// Open the recipe dialog of the generator whose building's tag reads this (`"FarmBed"`) on
    /// this frame (a fixture's first frame).
    open_recipes: ?[]const u8 = null,
    /// Seed the active view's search and sort, open the Shelter card, and pick the trade
    /// dialog's tab and lot (a fixture's first frame).
    initial_query: ?[]const u8 = null,
    initial_sort: ?uic.UiState.CatalogState = null,
    milestone_open: bool = false,
    trade_mode: ?usize = null,
};

/// Build the page. Returns its roots in draw order: the shell, then the open dialog's root (the
/// trade dialog's or the recipe dialog's), so the dialog covers the screen by construction.
pub fn ui_playgame(ctx: *uic.UiCtx, world: *const World, opts: Options) !uic.Trees {
    // `shell` supplies the same responsive terminal geometry used by the debug fixture's
    // `shell_content`;
    // the workspace owns the Status rail plus the market/activity and ACTIONS/BUILD surface.
    const page = try t.act_page(ctx, .{ .id = "play", .act = .act_one });
    const body = page.regions.body;
    // Header stock data is passed raw, then assembled with the run context by `header`.
    // An empty stock slice keeps only the right-pinned runline when no live actor remains.
    var overlay: ?*Node = null; // the trade dialog's own overlay root, when open
    var trade_ts: ?*uic.UiState.TradeState = null; // the trade dialog's open/mode/sel state
    var focus = false; // a focus view (MARKET) drops the log
    var header_stocks: [3]t.Stock = undefined;
    var header_stock_count: usize = 0;
    const q = ecs.ConstMaybeSingle(.{ Entity, comp.Vigor, ecs.With(tag.Player) }){ .world = world };
    if (q.get()) |a| {
        const e, const vigor = a;
        // The stockline is a row of StockTokens whose order/membership is this act's
        // descriptor. Act I lists Vigor/Food/Materials, each stockpile the total of the goods
        // that count toward it; each token shows a two-letter abbrev
        // (full label on hover/focus), tints danger on a low/zero value, and owns compact versus
        // detailed number formatting.
        const food = holdings.total(world, e, comp.Food);
        const materials = holdings.total(world, e, comp.Biomass);
        header_stocks = .{
            t.vigorStock("VI", vigor, views.condition(world, &ctx.res.game, e)),
            .{ .abbrev = t.stockpile("food").abbrev, .full = t.stockpile("food").label, .value = food, .verdict = uic.style.verdict.when(food <= 0, .low) },
            .{ .abbrev = t.stockpile("biomass").abbrev, .full = t.stockpile("biomass").label, .value = materials },
        };
        header_stock_count = header_stocks.len;

        // The trade dialog's state persists on an always-built node, surviving view switches (a
        // focus view hides the strip, never the dialog's state).
        const trade_owner = try body.box("trade_state", .{ .w = .{ .fixed = 0 }, .h = .{ .fixed = 0 } }, .{});
        const workspace = try t.act_one_workspace(body, world, e, "act_one_workspace", .{
            .status = try act_one_status.content(ctx, world, e),
            .initial_collapsed = opts.initial_collapsed,
            .surface = .{
                .market_available = market.dealable(&ctx.res.game.sim.encounter),
                .initial_view = opts.initial_view,
                .initial_query = opts.initial_query,
                .initial_sort = opts.initial_sort,
                .milestone_open = opts.milestone_open,
                .activity = try t.activityOf(ctx, world.get(e, comp.Busy), if (views.outlook(world, &ctx.res.game, e)) |o| o.pace else 1),
            },
        });

        // The nested surface returns the phase-aware Passerby strip control (none on a focus
        // view); encounter eligibility and modal state remain page responsibilities rather than
        // presentation concerns.
        focus = workspace.surface.focus;
        trade_ts = trade_owner.state(uic.UiState.TradeState);
        const strip_clicked = if (workspace.surface.market_action) |m| m.consume(.clicked) else false;
        if ((strip_clicked or opts.open_trade) and market.dealable(&ctx.res.game.sim.encounter)) {
            trade_ts.?.open = true;
        }
        if (opts.trade_mode) |mode| trade_ts.?.mode = mode;

        // The TradeDialog. Built last, as its own overlay root (drawn on top), only while
        // open. Offers are built from live `sim.market.Quote`s — buys from the passerby's satchel
        // wares, sells from the diminishing schedule for the player's surplus/goods — so BUY/SELL
        // tabs, stock, preview, and both `YOU GIVE` directions are authoritative, and a confirmed
        // offer is a `PasserbyTrade` event, which the handler resolves at the top of the next frame.
        overlay = try trade_overlay(ctx, world, e, trade_ts);

        // A generator tile's pick opens its recipe dialog, whose state shares the trade
        // dialog's owner. The two never stand together: each covers the page that opens the
        // other.
        const recipes = trade_owner.state(uic.UiState.RecipeState);
        if (workspace.surface.pick_recipe) |bi| recipes.* = .{ .open = true, .bi = bi };
        if (opts.open_recipes) |name| if (ha.sim.formats.roster.find_good_named(&ctx.res.game.catalog, name)) |g| if (g.tag(tag.Building)) {
            recipes.* = .{ .open = true, .bi = @intFromEnum(ha.sim.formats.roster.tag_of(g)) };
        };
        if (overlay == null) overlay = try t.recipe_overlay(ctx, world, e, recipes);
    }

    // The header (stocks left, run context right) and the log.
    return page.finish(.{
        .stocks = header_stocks[0..header_stock_count],
        // Every act shows this page; the runline names the one the run is in.
        .act_label = switch (ctx.res.game.states.current) {
            .act_two => "Act II",
            .act_three => "Act III",
            .title, .act_one, .game_over => "Act I",
        },
        .log = !focus,
        .overlay = overlay,
    });
}
const market = ha.sim.queries.market;
const barter = ha.sim.queries.barter;
const holdings = ha.sim.queries.holdings;
const Ware = ha.sim.market.Ware;

/// The passerby's wares in the order the dialog lists their balances (the AFTER rows, the
/// visit ledger): the two stockpiles, then the goods.
const ware_order = [_]Ware{ .food, .biomass, .fish_hook, .whetstone, .fish_net, .work_gloves, .cookpot };

/// The player's word for a ware (`food`, `materials`, `fishing rod`, `hatchet`).
fn wareKey(w: Ware) []const u8 {
    return switch (w) {
        .food => t.stockpile("food").word,
        .biomass => t.stockpile("biomass").word,
        .fish_hook => "fishing rod",
        .whetstone => "hatchet",
        .fish_net => "fishing net",
        .work_gloves => "work gloves",
        .cookpot => "cookpot",
    };
}

/// A bundle as the dialog's terms.
fn termsOf(arena: std.mem.Allocator, b: *const ha.sim.market.Bundle) ![]t.TradeTerm {
    const out = try arena.alloc(t.TradeTerm, b.len);
    for (b.slice(), out) |line, *term| term.* = .{
        .key = wareKey(line.item),
        .n = line.qty,
        .stock = barter.goodOf(line.item) == null,
    };
    return out;
}

/// One lot the dialog shows and the quote that backs it.
const Backed = struct { lot: t.TradeLot, quote: ha.sim.market.Quote };

const Copy = struct { lot: []const u8, effect: []const u8 = "", consequence: []const u8 = "" };

/// A BUY lot's copy. A good's effect is its roster `copy` (`buyEffect`), so only a stockpile
/// carries one here.
fn buyCopy(ware: Ware) Copy {
    return switch (ware) {
        .food => .{ .lot = "Preserved food \u{00d7}1", .effect = "keeps well" },
        .biomass => .{ .lot = "Materials \u{00d7}2" },
        .fish_hook => .{ .lot = "Fishing rod \u{00d7}1", .consequence = "Fishing becomes available while you own it." },
        .whetstone => .{ .lot = "Hatchet \u{00d7}1", .consequence = "Split wood becomes available while you own it." },
        .fish_net => .{ .lot = "Fishing net \u{00d7}1", .consequence = "Fishing costs less and catches more." },
        .work_gloves => .{ .lot = "Work gloves \u{00d7}1", .consequence = "Splitting wood costs less while you own them." },
        .cookpot => .{ .lot = "Cookpot \u{00d7}1", .consequence = "Cooked food feeds you further while you own it." },
    };
}

/// A BUY lot's effect: a good's roster `copy`, a stockpile's own note.
fn buyEffect(cat: *const ha.sim.formats.roster.Catalog, ware: Ware) []const u8 {
    if (barter.goodOf(ware)) |good| if (ha.sim.formats.roster.find_good_named(cat, @tagName(good))) |g| if (g.copy) |c| if (c.len > 0) return c;
    return buyCopy(ware).effect;
}

/// A SELL lot's copy: no effect, and for a good what selling a spare leaves you.
fn sellCopy(ware: Ware) Copy {
    return switch (ware) {
        .food => .{ .lot = "Food \u{00d7}1" },
        .biomass => .{ .lot = "Materials \u{00d7}3" },
        .fish_hook => .{ .lot = "Fishing rod \u{00d7}1", .consequence = "A spare goes first; the rod you use keeps Fish open." },
        .whetstone => .{ .lot = "Hatchet \u{00d7}1", .consequence = "A spare goes first; the hatchet you use keeps granting Split wood." },
        .fish_net => .{ .lot = "Fishing net \u{00d7}1", .consequence = "A spare goes first; the net you use keeps fishing better." },
        .work_gloves => .{ .lot = "Work gloves \u{00d7}1", .consequence = "A spare goes first; the pair you wear keeps splitting cheaper." },
        .cookpot => .{ .lot = "Cookpot \u{00d7}1", .consequence = "A spare goes first; the pot you cook in keeps food feeding further." },
    };
}

/// Build the trade dialog overlay when open: the passerby's satchel as BUY lots and the
/// player's stocks and tools as SELL lots, each backed by a live `sim.market.Quote`; a settlement
/// writes a `PasserbyTrade` event with its lot count. Returns the dialog's overlay root (or null
/// when closed).
fn trade_overlay(ctx: *uic.UiCtx, world: *const World, e: Entity, ts_opt: ?*uic.UiState.TradeState) !?*Node {
    const ts = ts_opt orelse return null;
    if (!ts.open) return null;
    const a = ctx.arena;
    const enc = &ctx.res.game.sim.encounter;
    const cat = &ctx.res.game.catalog;

    // Balances, in the dialog's order: a stockpile the total of the goods that count toward it,
    // a good its amount.
    var balances: [ware_order.len]t.TradeBalance = undefined;
    for (ware_order, &balances) |ware, *b| {
        const held: f32 = switch (ware) {
            .food => holdings.total(world, e, comp.Food),
            .biomass => holdings.total(world, e, comp.Biomass),
            else => holdings.amount(world, e, barter.goodOf(ware).?),
        };
        b.* = .{ .key = wareKey(ware), .held = held };
    }

    var backed: std.ArrayList(Backed) = .empty;
    for (ware_order) |ware| {
        // A lot with a prerequisite (the fishing net, the work gloves) is offered only to the
        // holder of that tool: otherwise absent.
        if (!barter.offered(world, e, cat, ware)) continue;
        const q = market.buy_quote(enc, &ctx.res.game.config, ware);
        const c = buyCopy(ware);
        try backed.append(a, .{ .quote = q, .lot = .{
            .id = q.id,
            .mode = .buy,
            .lot = c.lot,
            .effect = buyEffect(cat, ware),
            .price = try termsOf(a, &q.give),
            .receive = try termsOf(a, &q.receive),
            .stock = q.stock,
            .consequence = c.consequence,
        } });
    }
    for (ware_order, &balances) |ware, b| {
        // A sell lot with a prerequisite shows only while its good is held.
        if (market.prerequisite(ware) != null and b.held <= 0) continue;
        const q = market.sell_quote(enc, &ctx.res.game.config, ware);
        const c = sellCopy(ware);
        try backed.append(a, .{ .quote = q, .lot = .{
            .id = q.id,
            .mode = .sell,
            .lot = c.lot,
            .effect = c.effect,
            .price = try termsOf(a, &q.give),
            .receive = try termsOf(a, &q.receive),
            .stock = q.stock,
            .consequence = c.consequence,
        } });
    }
    const lots = try a.alloc(t.TradeLot, backed.items.len);
    for (backed.items, lots) |b, *l| l.* = b.lot;

    const book = t.TradeBook{
        .lots = lots,
        .balances = &balances,
        .notation = .{ .abbrev = &.{
            .{ .key = t.stockpile("food").word, .letter = t.stockpile("food").letter },
            .{ .key = t.stockpile("biomass").word, .letter = t.stockpile("biomass").letter },
        } },
    };

    // What this visit has moved, from the encounter's own tally.
    var visit: [ware_order.len]t.TradeDelta = undefined;
    for (ware_order, &visit) |ware, *d| d.* = .{ .key = wareKey(ware), .n = enc.visit[@backingInt(ware)] };

    const days_left = enc.remaining / ctx.res.game.config.secs_per_day;
    const meta = try a.print("{d:.1} DAYS LEFT", .{days_left});
    const res = try t.trade_dialog(ctx, "trade", meta, book, &visit, ts);

    // A settlement is a `PasserbyTrade` event; the handler resolves it next frame, and the slip
    // flashes the new values once its `Traded` event is read here.
    if (res.settle) |s| {
        for (backed.items) |b| {
            if (b.quote.id != s.id) continue;
            _ = ctx.res.game.events.writer(ha.sim.events.PasserbyTrade).push(.{ .agent = e, .quote = b.quote, .lots = @intCast(@min(s.lots, std.math.maxInt(u16))) });
        }
    }
    const traded = ctx.res.game.events.readerAt(ha.sim.events.Traded, &ts.heard);
    while (traded.next()) |f| {
        if (f.with == .passerby and f.agent == e) ts.settled = true;
    }
    // Escape / × / LEAVE closes; so does the passerby leaving.
    if (res.dismissed or !market.dealable(enc)) ts.open = false;

    return if (ts.open) res.root else null;
}