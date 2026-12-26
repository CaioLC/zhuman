//! `market_view` — each act's MARKET tab: an inventory of the goods the player holds, one row per
//! good held above zero, its tag as written and the amount held, in the catalog's order and
//! paged. A building is raised, never traded, so none is listed. A view, not a dialog: it reads
//! what is held (`inventory`, over `holdings.tally`) and writes nothing. A row is keyed by its
//! good's tag.

const std = @import("std");
const ha = @import("ha");
const uic = ha.ui_client;
const style = uic.style;
const Style = style.Style;
const El = uic.elements.El;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;
const Tag = ha.sim.ecs.Tag;
const roster = ha.sim.formats.roster;
const Catalog = roster.Catalog;
const MarketState = uic.UiState.MarketState;

const paginator_mod = @import("./paginator.zig");

const pad_x: f32 = 15;
const per_page: usize = 12;

/// One good the player holds: its tag, which keys its row, its name (the tag as written) and how
/// much of it is held.
pub const Held = struct { tag: Tag, name: []const u8, amount: f32 };

/// The goods `e` holds above zero, in the catalog's order; none when `e` is no agent.
pub fn inventory(a: std.mem.Allocator, cat: *const Catalog, world: *const World, e: Entity) ![]const Held {
    var list: std.ArrayList(Held) = .empty;
    const held = ha.sim.queries.holdings.tally(world, e) orelse return list.items;
    for (cat.goods) |*g| {
        if (g.tag(ha.sim.tag.Building)) continue;
        const t = roster.tag_of(g);
        if (!held.has(t)) continue;
        try list.append(a, .{ .tag = t, .name = g.name, .amount = held.amount.get(t) });
    }
    return list.items;
}

/// A whole number without decimals, else one decimal (`11.6`, `8`).
fn fmtNum(arena: std.mem.Allocator, n: f32) ![]const u8 {
    if (@abs(n - @round(n)) < 0.05) return arena.print("{d:.0}", .{n});
    return arena.print("{d:.1}", .{n});
}

fn hrule(parent: El, id: []const u8) !void {
    try parent.leaf(id, .{ .w = .{ .pct_of_parent = 1.0 }, .h = .{ .fixed = 1 } }, .{style.rule_fill});
}

/// A padded full-width band (15px side insets inside its `pct` border box). Returns the inner row.
fn band(parent: El, id: []const u8, up: f32, down: f32) !El {
    const b = try parent.box(id, .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children, .flow = .{ .dir = .row, .cross = .center },
    }, .{style.pad_each(up, pad_x, down, pad_x)});
    return b.box("inner", .{ .w = .grow, .h = .fit_children, .flow = .{ .dir = .row, .cross = .center }, .gap = 10 }, .{});
}

/// One good's row, keyed by the good's tag: its name, and the amount held on the right.
fn row(parent: El, h: Held) !void {
    const r = try parent.item("good", @intFromEnum(h.tag));
    r.set(.{
        .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children,
        .flow = .{ .dir = .row, .main = .space_between, .cross = .center }, .gap = 10,
    }, .{style.pad_each(7, pad_x, 7, pad_x)});
    try r.label("name", h.name, .{Style{ .font = 13, .ink = .fg }});
    try r.label("amount", try fmtNum(parent.ctx.arena, h.amount), .{Style{ .font = 13, .ink = .acc }});
}

/// Build the MARKET view filling `parent` (whose height must be definite): what `e` holds, the
/// page kept on `st`.
pub fn market_view(parent: El, world: *const World, e: Entity, id: []const u8, st: *MarketState) !void {
    const ctx = parent.ctx;
    const a = ctx.arena;
    const held = try inventory(a, &ctx.res.game.catalog, world, e);

    const view = try parent.box(id, .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .{ .pct_of_parent = 1.0 },
        .flow = .{ .dir = .column, .cross = .start },
    }, .{});

    const head = try band(view, "head", 11, 9);
    head.set(.{ .flow = .{ .dir = .row, .main = .space_between, .cross = .start }, .gap = 12 }, .{});
    const title = try head.box("title", .{ .w = .grow, .h = .fit_children, .flow = .{ .dir = .column, .cross = .start }, .gap = 2 }, .{});
    try title.label("h", "MARKET", .{ style.heading, style.ink(.fg) });
    try title.label("line", "What you hold.", .{Style{ .font = 11, .ink = .dim }});
    // `.market-sub` shares the heading's baseline: a 10px line set down to the 21px one.
    try head.label("sub", try a.print("{d} good{s}", .{ held.len, if (held.len == 1) "" else "s" }), .{ Style{ .font = 10, .tracking = 0.07, .ink = .dim }, style.pad_each(8, 0, 0, 0) });
    try hrule(view, "head_rule");

    const list = try view.box("list", .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .grow, .flow = .{ .dir = .column, .cross = .start },
    }, .{style.pad_each(3, 0, 8, 0)});
    const n_pages = paginator_mod.pages(held.len, per_page);
    if (st.page >= n_pages) st.page = @intCast(n_pages - 1);
    const start = @as(usize, st.page) * per_page;
    if (held.len == 0) try list.label("empty", "You hold nothing.", .{ style.note, style.pad_sym(pad_x, 16) });
    for (held[start..@min(held.len, start + per_page)]) |h| try row(list, h);

    try hrule(view, "foot_rule");
    const foot = try band(view, "foot", 8, 8);
    foot.set(.{ .flow = .{ .dir = .row, .main = .end, .cross = .center } }, .{});
    st.page = @intCast(try paginator_mod.paginator(foot, "pages", st.page, held.len, per_page));
}
