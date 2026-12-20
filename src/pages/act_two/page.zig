//! `act_two/page` — the Act II **shared-shell instantiation** and the composition
//! root for the Act II catalogs.
//!
//! It fills the one shared `shell` with Act II's descriptors: the stockline VI, FO, MA, FI, FU,
//! ME, MI, CO in its compact form, a runline carrying `Act II` and the day,
//! and the surface's three-view nav — ACTIONS / BUILD / MARKET. MARKET is a focus view: the
//! Merchant and Activity strips and the event log step aside
//! there and the Status rail collapses, yet the strips' state is never lost because it lives in
//! the page, not the strips. The Status column (SETTLEMENT and PLAYER, the eating policy in it) rides the
//! shell rail; the event log rides the shell footer.
//!
//! The page reads the player. Its stocks fill the stockline, its work
//! the activity strip; the two browsers list the verbs it holds and the act's recipes from the
//! catalog, and write the labor and build events as Act I does. What no system models
//! (population, coin, production and demand) comes from `fixtures.zig`.
//!
//! Each catalog view owns a persistent `CatalogState`, search editor and scroll offset on an
//! always-built owner node, so switching views keeps each view's query, sort and position where
//! the player left them (the `tabs` persistence contract). The Coin Merchant dialog is the
//! page's own top-layer overlay root, listed after the shell.

const std = @import("std");
const ha = @import("ha");

const comp = ha.sim.comp;
const tag = ha.sim.tag;
const ecs = ha.sim.ecs;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;

const uic = ha.ui_client;
const el = uic.elements;
const Node = uic.Node;
const UiCtx = uic.UiCtx;
const El = el.El;

const t = @import("../templates/root.zig");
const fx = @import("./fixtures.zig");
const views = @import("../views.zig");
/// Act II's ACTIONS content — the same pane as Act I's: the settlement's verbs, then the
/// generators of both acts it owns (the settlement keeps what the household planted).
const actions_shelf = t.ActionsShelf{
    .act = .act_two,
    .subtitle = "Work available to you.",
    // Twenty-odd verbs: the compact tile keeps the catalog scannable above the fold.
    .density = .compact,
};
/// Act II's BUILD content — the same pane as Act I's: every one of the settlement's recipes.
/// Its milestone, the Exchange, is composed by the page (`exchangeGoal`) because its
/// condition is the population. Its orders run to three
/// materials (`36me 24fu 20mi`), so its COST lane is wide and WHAT CHANGES gives the width up.
const build_shelf = t.BuildShelf{
    .act = .act_two,
    .subtitle = "Recipes available to you.",
    .widths = .{ .cost = 112, .effect = 140 - t.build_scroll_gutter },
    // The Act I goods the settlement owns stay buildable: another unit is stock to sell.
    .carry_owned = true,
};
const a2_status = @import("./status.zig");
const coin_merchant = @import("./coin_merchant.zig").coin_merchant;

/// The surface's views, in tab order (the shared surface's).
pub const View = t.SurfaceView;
/// Each view keys its own rail, so each remembers its collapse.
const rail_ids = [_][]const u8{ "a2_rail_actions", "a2_rail_build", "a2_rail_market" };


/// What a caller may ask of the page beyond the world.
pub const Options = struct {
    /// The view to open on (a `View`'s index), applied on the frame it is set; the tabs own
    /// the selection on every other frame.
    initial_view: ?usize = null,
    /// Collapse the Status rail on this frame (a fixture's first frame); null leaves it.
    initial_collapsed: ?bool = null,
    /// Open the merchant dialog on this frame (a fixture's first frame).
    open_trade: bool = false,
    /// Open the Exchange card's details on this frame (a fixture's first frame).
    exchange_open: bool = false,
    /// Seed the active view's search and sort, and the merchant dialog's tab (a fixture's
    /// first frame).
    initial_query: ?[]const u8 = null,
    initial_sort: ?uic.UiState.CatalogState = null,
    trade_mode: ?usize = null,
};

/// Build the Act II page. Returns its roots in draw order: the shell, then the open dialog's
/// overlay root (the merchant dialog's or a generator's recipe dialog's).
pub fn ui_act_two(ctx: *UiCtx, world: *const World, opts: Options) !uic.Trees {
    const player = ecs.ConstMaybeSingle(.{ Entity, comp.Vigor, ecs.With(tag.Player) }){ .world = world };
    const agent: ?Entity = if (player.get()) |a| a[0] else null;

    // The shared act page with a shell rail (SETTLEMENT/PLAYER) and the log footer.
    const page = try t.act_page(ctx, .{ .id = "act2", .act = .act_two, .rail = true });
    const regions = page.regions;
    // --- header: VI..CO, then the runline (Act II, day) --------------------------------------
    // Vigor and the stocks are the player's. The population and the energy rate are the
    // rail's SETTLEMENT lines, not header items.
    var stocks: [2 + t.cost_stockpiles.len]t.Stock = undefined;
    var n: usize = 0;
    if (agent) |e| {
        const vigor = world.get(e, comp.Vigor).?;
        stocks[n] = t.vigorStock("VI", vigor, views.condition(world, &ctx.res.game, e));
        n += 1;
        // Every stockpile in `roster.Cost`'s order: materials follow food, the slot Act I's hold.
        inline for (t.cost_stockpiles) |field| {
            const amount = a2_status.held(world, e, field);
            stocks[n] = .{
                .abbrev = t.stockpile(field).abbrev,
                .full = t.stockpile(field).label,
                .value = amount,
                .verdict = uic.style.verdict.when(amount <= 0, .low),
            };
            n += 1;
        }
    }
    stocks[n] = .{
        .abbrev = t.stockpile("coin").abbrev,
        .full = t.stockpile("coin").label,
        .value = if (agent) |e| a2_status.held(world, e, "coin") else 0,
        .tone = .acc,
    };
    n += 1;

    // The merchant dialog's open/mode/selection persists on an always-built node, surviving
    // view switches (a focus view hides the strip, never the deal).
    const trade_owner = try regions.body.box("a2_trade_state", .{ .w = .{ .fixed = 0 }, .h = .{ .fixed = 0 } }, .{});

    // --- the body: the shared act surface, then the active view ----------------------------
    const s = try t.act_surface(regions.body, "a2_surface", .{
        .labels = &t.surface_view_labels,
        .nav_name = "Act II surfaces",
        .focus_views = &t.surface_focus_views,
        .market = if (ctx.res.game.sim.exchange.standing) .exchange else .merchant,
        .market_available = ctx.res.game.sim.exchange.standing or ha.sim.queries.market.merchantDealable(&ctx.res.game.sim.merchant),
        .activity = blk: {
            const pace: f32 = if (agent) |e| (if (views.outlook(world, &ctx.res.game, e)) |o| o.pace else 1) else 1;
            var act = try t.activityOf(ctx, if (agent) |e| world.get(e, comp.Busy) else null, pace);
            // In Act III the idle settlement reports its standing Exchange (`setActivity('idle',
            // 'Exchange standing', 'Act III open')`).
            if (act.state == .idle and ctx.res.game.states.in(.act_three)) {
                act.subject = "Exchange standing";
                act.metadata = "Act III open";
            }
            break :blk act;
        },
        .nav_gap = 8, // `.act-two .surface-nav`
        .initial_view = opts.initial_view,
        .initial_query = opts.initial_query,
        .initial_sort = opts.initial_sort,
    });
    if (s.market_action) |m| {
        if ((m.query().clicked or opts.open_trade) and (ctx.res.game.sim.exchange.standing or ha.sim.queries.market.merchantDealable(&ctx.res.game.sim.merchant)))
            trade_owner.state(uic.UiState.TradeState).open = true;
    }
    if (opts.trade_mode) |mode| trade_owner.state(uic.UiState.TradeState).mode = mode;

    // --- the rail: the Status column, collapsing with it ---------------------------------
    // Each view keys its own rail, so ACTIONS and BUILD remember their collapse separately; a
    // focus view collapses its rail on entry without touching those memories, and the player
    // may open it again while there.
    const vm = trade_owner.state(uic.UiState.ViewMemory);
    const entered = vm.last == null or vm.last.? != s.active;
    vm.last = s.active;
    if (regions.rail) |rail_region| {
        const r = try t.rail(rail_region, .{
            .id = rail_ids[@min(s.active, rail_ids.len - 1)],
            .label = "STATUS",
            // A fixture that opens the rail on its first frame (`initial_collapsed = false`)
            // overrides the entry collapse.
            .force_collapsed = s.focus and entered and opts.initial_collapsed != false,
            .initial_collapsed = opts.initial_collapsed,
        });
        if (r.body) |body| if (agent) |e| {
            _ = try t.status(body, world, e, "a2_status", try a2_status.content(ctx, world, e));
        };
    }

    // A generator tile's pick opens its recipe dialog, whose state shares the merchant dialog's
    // owner.
    const recipes = trade_owner.state(uic.UiState.RecipeState);
    if (agent) |e| switch (@as(View, @enumFromInt(s.active))) {
        // ACTIONS fills the view: its heading, search and toolbar stay put, only the tiles scroll.
        .actions => if ((try t.actions_section(s.view, world, e, "a2_actions", actions_shelf, s.catalog, s.owner, s.scroll)).pick) |bi| {
            recipes.* = .{ .open = true, .bi = bi };
        },
        // BUILD is the shared pane: it fills the view and scrolls only its table.
        .build => {
            var shelf = build_shelf;
            var raised = false;
            shelf.goal = try exchangeGoal(ctx, world, e);
            // The card opens its details once, the frame the raise is read back.
            var stood = false;
            const heard = ctx.res.game.events.readerAt(ha.sim.events.ExchangeRaised, &trade_owner.state(uic.UiState.ViewMemory).heard);
            while (heard.next()) |f| stood = stood or f.agent == e;
            if (opts.exchange_open or stood) shelf.goal.?.expand = true;
            shelf.raised = &raised;
            _ = try t.build_section(s.view, world, e, "a2_build", shelf, s.catalog, s.owner, s.scroll);
            if (raised) _ = ctx.res.game.events.writer(ha.sim.events.RaiseExchange).push(.{ .agent = e });
        },
        .market => try market(ctx, world, e, s),
    } else {
        _ = try t.empty_state(s.view, "a2_nobody", "No settlement", "There is no one here to act.");
    }

    // --- the Coin Merchant overlay (its own top-layer root) ---------------------------------
    const merchant_root: ?*Node = if (agent) |e| try coin_merchant(ctx, world, e, "a2_trade", trade_owner.state(uic.UiState.TradeState)) else null;
    // The two dialogs never stand together: each covers the page that opens the other.
    const recipe_root: ?*Node = if (merchant_root == null) (if (agent) |e| try t.recipe_overlay(ctx, world, e, recipes) else null) else null;

    return page.finish(.{
        .stocks = stocks[0..n],
        .compact_stocks = true,
        .act_label = if (ctx.res.game.states.in(.act_three)) "Act III" else "Act II",
        .log = !s.focus,
        .overlay = merchant_root orelse recipe_root,
    });
}

const exchange = ha.sim.queries.exchange;
const held_whole = @import("../fmt.zig").held_whole;

/// The settlement's population: a stand-in (`docs/roadmap.md`).
fn population(ctx: *UiCtx) f32 {
    return ctx.res.game.sim.population;
}

/// The Exchange card: locked until the population passes 500, unfunded until the biomass,
/// minerals and metal are held, ready, then standing. A held amount prints floored to a whole
/// (`held_whole`), as the Shelter card's do.
fn exchangeGoal(ctx: *UiCtx, world: *const World, e: Entity) !t.MilestoneGoal {
    const a = ctx.arena;
    const standing = ctx.res.game.sim.exchange.standing;
    const people = population(ctx);
    const people_met = people > ha.sim.market.exchange.people_needed;
    var short_kinds: u32 = 0;
    var short: std.ArrayList(u8) = .empty;
    var reqs: std.ArrayList(t.MilestoneRequirement) = .empty;
    try reqs.append(a, .{ .label = "POPULATION", .value = try a.print("{}/501", .{@as(u32, @intFromFloat(people))}), .met = people_met or standing });
    // Each stockpile the price spends, the total of the goods that count toward it.
    const cost = ha.sim.market.exchange.cost;
    inline for (exchange_lines) |field| {
        const need = @field(cost, field);
        if (need > 0) {
            const have = a2_status.held(world, e, field);
            const word = t.stockpile(field).word;
            if (have < need) {
                short_kinds += 1;
                if (short.items.len > 0) try short.appendSlice(a, " \u{00b7} ");
                try short.appendSlice(a, try a.print("{} {s}", .{ @as(u32, @intFromFloat(need - @floor(have))), word }));
            }
            try reqs.append(a, .{
                .label = try std.ascii.allocUpperString(a, word),
                .value = if (standing) try a.print("{} paid", .{@as(u32, @intFromFloat(need))}) else try a.print("{}/{}", .{ held_whole(have), @as(u32, @intFromFloat(need)) }),
                .met = standing or have >= need,
            });
        }
    }
    // The Exchange stands the frame its raise is read (`raise_exchange`), with no build in
    // between, so its lifecycle is the card's stages without `busy` or `building`.
    const ex = exchange.lifecycle(standing, people, short_kinds);
    const state: t.MilestoneStage = switch (ex) {
        inline else => |l| @field(t.MilestoneStage, @tagName(l)),
    };
    const people_n: u32 = @intFromFloat(people);
    return .{
        .state = state,
        .title = "Exchange",
        .readiness = switch (ex) {
            .locked => "locked \u{00b7} 1 condition",
            .unfunded => "inputs short",
            .ready => "ready to build",
            .done => "standing \u{00b7} ACT III",
        },
        .summary = switch (ex) {
            .locked => try a.print("population {}/501", .{people_n}),
            .unfunded => try a.print("inputs short \u{00b7} {} kind{s}", .{ short_kinds, if (short_kinds == 1) "" else "s" }),
            .ready => try a.print("population {} \u{00b7} inputs ready", .{people_n}),
            .done => "permanent market \u{00b7} Act III",
        },
        .kicker = "ENDS ACT II \u{00b7} A PERMANENT MARKET",
        .cost = try costLine(a),
        .copy = if (standing)
            "The Exchange gives trade a permanent place. Passing lots become posted offers and the settlement enters Act III."
        else
            "Build a standing trading floor. Once it opens, passing lots give way to a permanent market and Act III begins.",
        .requirements = reqs.items,
        .explanation = switch (ex) {
            .locked => try a.print("Grow the population beyond 500 \u{00b7} {}/501.", .{people_n}),
            .unfunded => try a.print("needs {s}", .{short.items}),
            .ready => try a.print("population {} \u{00b7} all inputs held", .{people_n}),
            .done => "opened \u{00b7} permanent market",
        },
        .action = switch (ex) {
            .locked => "LOCKED",
            .unfunded => "NEEDS INPUTS",
            .ready => "BUILD EXCHANGE \u{2192}",
            .done => "ACT III OPEN",
        },
    };
}

/// The stockpiles the Exchange's price spends, in the prototype's order (`act-ii.html`:
/// materials, minerals, metal). A stockpile the price spends that this leaves out fails the build.
const exchange_lines = blk: {
    const order = [_][]const u8{ "biomass", "minerals", "metal" };
    for (t.cost_stockpiles) |field| if (@field(ha.sim.market.exchange.cost, field) > 0) {
        for (order) |o| {
            if (std.mem.eql(u8, o, field)) break;
        } else @compileError("the Exchange's price spends " ++ field ++ ", which exchange_lines leaves out");
    };
    break :blk order;
};

/// The Exchange's cost line, `80ma 40mi 24me · 18d`: the order in the act's two-letter codes,
/// as the Shelter card prints its own, then the days.
fn costLine(a: std.mem.Allocator) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    inline for (exchange_lines) |field| {
        const n = @field(ha.sim.market.exchange.cost, field);
        if (n > 0) try out.appendSlice(a, try a.print("{}{s} ", .{ @as(u32, @intFromFloat(n)), t.stockpile(field).letter }));
    }
    try out.appendSlice(a, "\u{00b7} 18d");
    return out.items;
}

/// MARKET: what the settlement holds, its page kept on the surface's owner.
fn market(ctx: *UiCtx, world: *const World, e: Entity, s: t.ActSurface) !void {
    // Stacked (≤760) the page scrolls as one, so the view gets a definite height of its own.
    const host = if (t.stacked(ctx)) blk: {
        const box = try s.view.box("a2_market_box", .{ .w = .{ .pct_of_parent = 1.0 }, .h = .{ .fixed = 640 } }, .{});
        break :blk box;
    } else s.view;
    try t.market_view(host, world, e, "a2_market", s.owner.state(uic.UiState.MarketState));
}
