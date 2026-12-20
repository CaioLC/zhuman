//! `act_one_surface` — Act I's content on the shared `act_surface`: the ACTIONS / BUILD views
//! under the passerby and activity strips, and MARKET, a focus view as Act II's is (the strips
//! step aside there). The surface owns the tabs, strips and per-view state; this file only says
//! what Act I's three views are.
//!
//! MARKET is `market_view`: an inventory of the goods the lone actor holds.

const std = @import("std");
const ha = @import("ha");
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;

const uic = ha.ui_client;
const el = uic.elements;
const El = el.El;

const surface_mod = @import("./act_surface.zig");
const scroll_view_mod = @import("./scroll_view.zig");
const market_strip_mod = @import("./market_strip.zig");
const actions_section_mod = @import("./actions_section.zig");
const build_section_mod = @import("./build_section.zig");
const market_view_mod = @import("./market_view.zig");

const comp = ha.sim.comp;

const View = surface_mod.View;

/// Act I's ACTIONS content: one body's verbs. Its eating policy rides the Status rail.
pub const actions_shelf = actions_section_mod.Shelf{
    .act = .act_one,
    .subtitle = "Work available to you.",
};

/// Act I's BUILD content: personal crafting — the recipes whose gates pass, so a gated recipe
/// (the chicken coop) appears once the good before it is owned — and the Shelter that ends the act.
pub const build_shelf = build_section_mod.Shelf{
    .act = .act_one,
    .gates_hide = true,
    .subtitle = "Recipes available to you.",
    .milestone = .{
        .which = .act_one,
        .kicker = "A PLACE FOR OTHERS",
        .copy = "a roof with room for four. you're not alone anymore.",
        // The card leads with the raising recipe's price (`Hold 120 materials`,
        // `build_list.holdSentence`); this names the goods its gates keep.
        .explanation = "with a firepit, a rope bag and a leaf bed of your own.",
        .building = "The Shelter is going up.",
        .waiting = "Everything is on hand; the Shelter waits for free hands.",
        .action = "BUILD SHELTER \u{2192}",
    },
};

pub const Activity = surface_mod.Activity;

pub const Options = struct {
    market: market_strip_mod.MarketKind = .passerby,
    market_available: bool = true,
    activity: Activity,
    /// Open on this view (a `View`'s index) instead of the remembered one — a fixture's first
    /// frame. Null keeps the tabs' own selection.
    initial_view: ?usize = null,
    /// Seed the view's search text and sort, and open the Shelter card (a fixture's first frame).
    initial_query: ?[]const u8 = null,
    initial_sort: ?uic.UiState.CatalogState = null,
    milestone_open: bool = false,
};

pub const Result = struct {
    el: El,
    active: usize,
    /// Whether the active view is a focus view (MARKET): no strips, no log, the rail collapsed
    /// on entry.
    focus: bool,
    /// The strip's trailing action, or null on a focus view.
    market_action: ?El,
    /// The generator, by its building's tag number (`RecipeState.bi`), whose ACTIONS tile asked
    /// for the recipe dialog this frame.
    pick_recipe: ?u16 = null,
};

/// Compose Act I's work surface. The returned market control is the strip's trailing action and
/// `pick_recipe` a generator tile's ask for its recipes; callers own eligibility and modal
/// lifecycle.
pub fn act_one_surface(parent: El, world: *const World, e: Entity, id: []const u8, opts: Options) !Result {
    const s = try surface_mod.act_surface(parent, id, .{
        .labels = &surface_mod.view_labels,
        .nav_name = "Act I surfaces",
        .focus_views = &surface_mod.focus_views,
        .market = opts.market,
        .market_available = opts.market_available,
        .activity = opts.activity,
        .initial_view = opts.initial_view,
        .initial_query = opts.initial_query,
        .initial_sort = opts.initial_sort,
    });

    // ACTIONS scrolls whole; BUILD keeps its heading, search and column header put and scrolls
    // only its table, so it takes the view directly.
    var pick: ?u16 = null;
    switch (@as(View, @enumFromInt(s.active))) {
        .actions => {
            const scroll = try scroll_view_mod.scroll_view(s.view, "scroll", .{ .height = 0, .framed = false, .name = "Available actions" }, s.scroll);
            pick = (try actions_section_mod.actions_section(scroll.content, world, e, "actions_section", actions_shelf, s.catalog, s.owner, null)).pick;
        },
        .build => {
            var shelf = build_shelf;
            if (opts.milestone_open) shelf.milestone.?.expand = true;
            _ = try build_section_mod.build_section(s.view, world, e, "buildsection", shelf, s.catalog, s.owner, s.scroll);
        },
        .market => try market(s, world, e),
    }
    return .{ .el = s.el, .active = s.active, .focus = s.focus, .market_action = s.market_action, .pick_recipe = pick };
}

/// MARKET: what the lone actor holds, its page kept on the surface's owner.
fn market(s: surface_mod.Result, world: *const World, e: Entity) !void {
    const ctx = s.view.ctx;
    // Stacked (≤760) the page scrolls as one, so the view gets a definite height of its own.
    const host = if (@import("./terminal.zig").stacked(ctx))
        try s.view.box("market_box", .{ .w = .{ .pct_of_parent = 1.0 }, .h = .{ .fixed = 640 } }, .{})
    else
        s.view;
    try market_view_mod.market_view(host, world, e, "market", s.owner.state(uic.UiState.MarketState));
}

test "Act I's BUILD widths fill the lane and hold every Act I build order unelided" {
    var cat = try ha.sim.roster.load(std.testing.allocator, ha.sim.roster.shipped, null);
    defer cat.deinit();
    try std.testing.expectEqual(@import("./capital_row.zig").lane_width, build_shelf.widths.laneTotal());
    try std.testing.expect(@import("./build_list.zig").costOverflow(&cat, build_shelf) == null);
}
