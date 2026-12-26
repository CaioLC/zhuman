/// The live Act-I page while the actor is alive: header and run context, the complete
/// Status rail and ACTIONS/BUILD/MARKET workspace, the event log (MARKET, a focus view, drops it), and
/// an optional overlay: a generator's recipe dialog, whose state lives on an always-built node so a
/// view switch loses nothing.
// general lib ECS
const ha = @import("ha");
const ecs = ha.sim.ecs;
const comp = ha.sim.comp;
const tag = ha.sim.tag;
const holdings = ha.sim.queries.holdings;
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
    /// Open the recipe dialog of the generator whose building's tag reads this (`"FarmBed"`) on
    /// this frame (a fixture's first frame).
    open_recipes: ?[]const u8 = null,
    /// Seed the active view's search and sort, and open the Shelter card (a fixture's first frame).
    initial_query: ?[]const u8 = null,
    initial_sort: ?uic.UiState.CatalogState = null,
    milestone_open: bool = false,
};

/// Build the page. Returns its roots in draw order: the shell, then the recipe dialog's root when
/// open, so the dialog covers the screen by construction.
pub fn ui_playgame(ctx: *uic.UiCtx, world: *const World, opts: Options) !uic.Trees {
    // `shell` supplies the same responsive terminal geometry used by the debug fixture's
    // `shell_content`;
    // the workspace owns the Status rail plus the activity strip and ACTIONS/BUILD surface.
    const page = try t.act_page(ctx, .{ .id = "play", .act = .act_one });
    const body = page.regions.body;
    // Header stock data is passed raw, then assembled with the run context by `header`.
    // An empty stock slice keeps only the right-pinned runline when no live actor remains.
    var overlay: ?*Node = null; // the recipe dialog's own overlay root, when open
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

        // The recipe dialog's state persists on an always-built node, surviving view switches.
        const dialog_owner = try body.box("dialog_state", .{ .w = .{ .fixed = 0 }, .h = .{ .fixed = 0 } }, .{});
        const workspace = try t.act_one_workspace(body, world, e, "act_one_workspace", .{
            .status = try act_one_status.content(ctx, world, e),
            .initial_collapsed = opts.initial_collapsed,
            .surface = .{
                .initial_view = opts.initial_view,
                .initial_query = opts.initial_query,
                .initial_sort = opts.initial_sort,
                .milestone_open = opts.milestone_open,
                .activity = try t.activityOf(ctx, world.get(e, comp.Busy), if (views.outlook(world, &ctx.res.game, e)) |o| o.pace else 1),
            },
        });

        focus = workspace.surface.focus;

        // A generator tile's pick opens its recipe dialog, built last as its own overlay root
        // (drawn on top) while open.
        const recipes = dialog_owner.state(uic.UiState.RecipeState);
        if (workspace.surface.pick_recipe) |bi| recipes.* = .{ .open = true, .bi = bi };
        if (opts.open_recipes) |name| if (ha.sim.formats.roster.find_good_named(&ctx.res.game.catalog, name)) |g| if (g.tag(tag.Building)) {
            recipes.* = .{ .open = true, .bi = @intFromEnum(ha.sim.formats.roster.tag_of(g)) };
        };
        overlay = try t.recipe_overlay(ctx, world, e, recipes);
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
