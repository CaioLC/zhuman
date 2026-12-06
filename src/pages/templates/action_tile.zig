//! `action_tile` template — the compact, grid-scale presentation of one action: the
//! name on top, `-2  ⌒  +1-3f` beneath, at 10–20-tiles-on-screen density. *Position* carries
//! meaning (the first slot is the price — unitless when it's energy, lettered otherwise:
//! Eat's `-1f`), the curve icon is the risk profile (see `action_info.kind_icon` — `fixed`'s
//! spike reads as "certain"), and the yield letter speaks the header resource bar's V/F/M
//! language. Chrome mirrors `button` — the whole tile dims when unaffordable, accents on
//! hover — so "which can I even afford" stays a one-glance scan across a grid. The
//! string-driven `tile` core draws the box; `action_tile` wraps it for the typed action
//! components (Requires/Yields), while one-off actions that don't fit that shape
//! (`eat_tile`) format their own strings and call `tile` directly.
//!
//! A tile of a catalog that hides entries carries a `hide` corner at its top right (`Hide`);
//! hidden, it wears a dashed line2 outline and dim inks, and its corner reads `unhide`.

const std = @import("std");
const ha = @import("ha");

const comp = ha.sim.comp;
const uic = ha.ui_client;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;
const el = uic.elements;
const style = uic.style;
const Style = style.Style;
const UiCtx = uic.UiCtx;
const El = el.El;

const info = @import("./action_info.zig");

/// Curve icon edge, in px — sized to ride beside body text.
const icon_px: f32 = 14;
/// The room a compact tile keeps right of its name-row state word, the width a top-right corner
/// control takes.
const compact_state_clear: f32 = 28;

/// The tile, its padded content column (`place` sizes it), the click on its body, the click on
/// its hide corner and the click on its recipe slot (each corner takes its own click, so the body
/// never sees it).
pub const Tile = struct { el: El, inner: El, clicked: bool, hide_clicked: bool = false, slot_clicked: bool = false };

/// A generator's recipe slot on the name row, `[Tend garden]` beside `Farm bed`: the recipe it
/// runs in brackets, at the metrics' size. `empty` reads `EMPTY` in warn for a generator that
/// runs none; `fixed` marks one with a single recipe, whose slot only names it. Any other slot is
/// a button named `name` that opens the generator's recipes (`Tile.slot_clicked`).
pub const Slot = struct {
    label: []const u8,
    /// The slot button's accessible name (`Shack runs Make sandals · choose a recipe`).
    name: []const u8 = "",
    empty: bool = false,
    fixed: bool = false,

    fn interactive(self: Slot) bool {
        return !self.empty and !self.fixed;
    }
};

/// JetBrains Mono's descent, 0.3em: how far a slot's text sits above its box's bottom. A box
/// reports no baseline, so in the name row's baseline line the slot box stands on the name's
/// baseline and is moved down by its own descent to put its text there.
const descent_em: f32 = 0.3;

/// The tile box's bottom inset, between its content and the outline's bottom line: the underbar
/// runs in it.
const bottom_inset: f32 = 1;

/// Whether a tile carries the hide corner and how it is dressed: `none` has no corner, `shown`
/// a `hide` corner on the tile's own look, `hidden` an `unhide` corner on the hidden look.
pub const Hide = enum { none, shown, hidden };

/// The tile's type scale. `regular` is Act I's grid (h3 name, body metrics, 76px); `compact`
/// is Act II's long catalog (body name, 10px metrics, 52px), so twenty verbs fit without
/// scrolling past the fold. Anatomy, chrome and states are shared.
pub const Density = enum { regular, compact };

/// A tile's outer height (border included) per density, a verb's and a generator's; `place`
/// sizes the box to it. Native boxes reserve the final logical pixel for the bottom inset,
/// hence 75 here for the prototype's 76px Act I minimum and 51 for its 52px Act II minimum.
pub fn height(density: Density) f32 {
    return switch (density) {
        .regular => 75,
        .compact => 51,
    };
}

/// The content's top padding per density: where the name line starts below the tile's top edge,
/// the same for a verb and a generator. The native inset includes the outline pixel.
pub fn nameTop(density: Density) f32 {
    return switch (density) {
        .regular => 10,
        .compact => 7,
    };
}

/// What a tile is showing: an action you can take now, one you cannot afford, or the one the
/// body is performing. Running wins over affordability: a running tile paints the same whether
/// or not its price is still payable.
pub const TileState = enum { ready, unaffordable, running };

/// The tile's state from its two facts (pure).
pub fn tileState(can: bool, running: bool) TileState {
    if (running) return .running;
    return if (can) .ready else .unaffordable;
}

/// The inks of one tile state: the box outline, the name, the optional state word, the metrics
/// (`−2e · 4h`), the curve icon's tint and the payoff.
pub const TileLook = struct { outline: Style, name: Style, state: Style, metric: Style, icon: Style, yield: Style };

/// Every tile state's inks. A ready tile's resting outline uses dim, matching the palette role
/// behind the prototype's `--dim`, and lifts to accent while hot; an unaffordable tile pushes its
/// outline back to the darker line2 while flattening every content ink onto dim. A running tile
/// keeps the ready resting border and content chrome and lights its state word. Only a ready tile
/// is an enabled control, and its name and outline lift to accent while hot.
pub const tile_looks = std.EnumArray(TileState, TileLook).init(.{
    .ready = .{
        .outline = .{ .outline_ink = .dim, .on = &.{.{ .when = .hot, .outline_ink = .acc }} },
        .name = .{ .ink = .fg, .on = &.{.{ .when = .hot, .ink = .acc }} },
        .state = .{ .ink = .dim },
        .metric = .{ .ink = .dim },
        .icon = .{ .tint_ink = .dim },
        .yield = .{ .ink = .fg },
    },
    .unaffordable = .{
        .outline = .{ .outline_ink = .line2 },
        .name = .{ .ink = .dim },
        .state = .{ .ink = .dim },
        .metric = .{ .ink = .dim },
        .icon = .{ .tint_ink = .dim },
        .yield = .{ .ink = .dim },
    },
    .running = .{
        .outline = .{ .outline_ink = .dim },
        .name = .{ .ink = .fg },
        .state = .{ .ink = .acc },
        .metric = .{ .ink = .dim },
        .icon = .{ .tint_ink = .dim },
        .yield = .{ .ink = .fg },
    },
});

/// A hidden tile's look over its state's: a dashed line2 outline and every ink dim, the name
/// keeping its hot rule, so the tile still reads as the control it is.
pub fn hiddenLook(look: TileLook) TileLook {
    return .{
        .outline = .{ .outline_ink = .line2, .outline_style = .dashed },
        .name = .{ .ink = .dim, .on = look.name.on },
        .state = .{ .ink = .dim },
        .metric = .{ .ink = .dim },
        .icon = .{ .tint_ink = .dim },
        .yield = .{ .ink = .dim },
    };
}

/// The hide corner's ink: line2 on a shown tile, dim on a hidden one, accent while hot.
pub fn hideInk(hide: Hide) Style {
    return .{ .ink = if (hide == .hidden) .dim else .line2, .on = &.{.{ .when = .hot, .ink = .acc }} };
}

/// An enabled action is an ordinary focus target. A running tile (an inert progress readout)
/// stays a target only while it owns focus; moving away removes it from traversal on the next
/// frame.
fn focusRegistrationEnabled(enabled: bool, running: bool, focused: bool) bool {
    return enabled or (running and focused);
}

/// The bare tile — box, name, optional **state word**, `price · risk icon · payoff` row —
/// from pre-formatted strings. Reports the (affordability-gated) click; the caller
/// acts on it. A non-null `progress` marks the tile as *running*: fg chrome, inert, and a
/// bottom underbar filling left-to-right (0..1) — a discrete task completing once. `state` is
/// an optional short status word ("accumulating") that a compact tile writes beside the name
/// when nonempty; a regular tile writes none (its look, underbar and corners say it), so every
/// tile of a density stands at `height` with two lines;
/// `cost_txt` is the price segment (`−{energy}e {optional input costs}`) and `duration_txt`
/// the trailing duration, joined by a middot. `kind` selects the curve glyph and its shared
/// accessible label; a null `kind` makes the row `cost_txt` alone, a dim note that ellipsizes at
/// the tile's width (an empty generator's recipes). `slot` puts a generator's recipe beside the
/// name (`Slot`); its click is `slot_clicked`. `hide` adds the hide corner and the hidden look;
/// its click is `hide_clicked`. Neither corner's click is the body's.
pub fn tile(
    parent: El,
    id: []const u8,
    name: []const u8,
    slot: ?Slot,
    state: []const u8,
    cost_txt: []const u8,
    duration_txt: []const u8,
    kind: ?ha.sim.kernel.dist.Kind,
    yield_txt: []const u8,
    can: bool,
    progress: ?f32,
    density: Density,
    hide: Hide,
) !Tile {
    const ctx = parent.ctx;
    const running = progress != null;
    const compact = density == .compact;
    const name_role: Style = if (compact) style.body else style.h3;
    const metric_role: Style = if (compact) Style{ .font = 10 } else style.body;

    const box = try parent.div(id);
    // Affordability/running is authoritative here; the lifecycle publishes it. The tile's
    // accessible name is the action's own; its spoken value is the determinate progress
    // readout while running (from the same fraction the underbar fills to, so the bridge can
    // speak "62%"), else the risk profile's shared label (the curve glyph is not a
    // string, so "Forage" reads with its "normal" distribution).
    const enabled = !running and can;
    const was_focused = ctx.isFocused(box.get().key);
    var pbuf: [8]u8 = undefined;
    const value: []const u8 = if (progress) |p|
        std.mem.print(&pbuf, "{d:.0}%", .{std.math.clamp(p, 0, 1) * 100}) catch "?"
    else if (kind) |k|
        ha.sim.kernel.dist.kindLabel(k)
    else
        cost_txt;
    const q = box.control(.{
        .enabled = enabled,
        .name = name,
        .role = .tile,
        .focusable = focusRegistrationEnabled(enabled, running, was_focused),
        .value = value,
        .ring = false, // a large tile shows hover and focus on its name, not a second outline
    });
    // The look is the state's (`tile_looks`); the ready outline and name carry the hot/focus
    // lift, and the control publishes `disabled` on every other state.
    const state_look = tile_looks.get(tileState(can, running));
    const look = if (hide == .hidden) hiddenLook(state_look) else state_look;
    // The box carries only the outline and a 1px bottom inset; the content padding lives
    // on `inner` — so the underbar (anchored in the box's content box, which then spans
    // the full width) runs edge to edge, flush *above* the inward 1px border line.
    box.set(.{ .flow = .{ .dir = .column } }, .{ look.outline, style.pad_each(0, 0, bottom_inset, 0) });

    const inner = try box.box("inner", .{
        .flow = .{ .dir = .column, .cross = .start }, .gap = 2,
    }, .{if (compact) style.pad_each(nameTop(.compact), 8, 5, 8) else style.pad_each(nameTop(.regular), 12, 4, 12)});

    // An optional state word (e.g. "accumulating"), on a compact tile only and only when
    // nonempty: dim at the metrics' 10px on the name row, 8px right of the name, so it qualifies
    // the tile without competing with the name and the tile keeps its height. A regular tile has
    // no room for it beside a recipe slot and no line to spare under the name.
    // A recipe slot rides the name row, 7px right of the name (6px compact).
    const show_state = compact and state.len > 0;
    var slot_clicked = false;
    if (slot) |sl| {
        // The row spans the content column, so the slot can give way when the row is short.
        inner.set(.{ .w = .{ .pct_of_parent = 1.0 } }, .{});
        const head = try inner.box("head", .{ .w = .{ .pct_of_parent = 1.0 }, .flow = .{ .dir = .row }, .gap = if (compact) 6 else 7 }, .{});
        try head.label("name", name, .{ name_role, look.name });
        slot_clicked = try slotBox(head, sl, hide, tileState(can, running), metric_role);
        if (show_state) _ = (try head.text("state", state)).with_style(.{ metric_role, look.state }).with_margin(2, compact_state_clear);
    } else if (show_state) {
        const head = try inner.box("head", .{ .flow = .{ .dir = .row }, .gap = 8 }, .{});
        try head.label("name", name, .{ name_role, look.name });
        _ = (try head.text("state", state)).with_style(.{ metric_role, look.state }).with_margin(0, compact_state_clear);
    } else {
        try inner.label("name", name, .{ name_role, look.name });
    }

    // Info row: metrics `−{energy}e {input costs} · {duration}`, then the risk-shape glyph and
    // the expected payoff. Center-aligned across (the icon box has no baseline). With no
    // distribution it is one note at the tile's width, ellipsized.
    const row = try inner.box("info", .{ .flow = .{ .dir = .row, .cross = .center }, .gap = 6 }, .{});
    if (kind) |k| {
        try row.label("cost", cost_txt, .{ metric_role, look.metric });
        // The middot joins the price segment and the duration, so additional input costs
        // stay in the price segment *before* the middot.
        try row.label("mid", "\u{00B7}", .{ metric_role, look.metric });
        try row.label("dur", duration_txt, .{ metric_role, look.metric });

        // Recolor the icon raster's ink through the style fold's `tint` field rather
        // than poking `render_data.svg` — same last-fragment-wins path as every other look.
        (try row.svg("kind", info.kind_icon(k), if (compact) icon_px - 2 else icon_px)).set(.{}, .{look.icon});

        try row.label("yield", yield_txt, .{ metric_role, look.yield });
    } else {
        inner.set(.{ .w = .{ .pct_of_parent = 1.0 } }, .{});
        row.set(.{ .w = .{ .pct_of_parent = 1.0 } }, .{});
        try row.label_fit("note", cost_txt, .{ .cell_fill = .ellipsis }, .{ metric_role, look.metric });
    }

    // The underbar: full tile width × progress, a percentage of the box it is anchored in
    // (an out-of-flow child resolves against its parent's final size, so it never resizes
    // the tile and needs no prior-frame rect).
    if (progress) |p| {
        try box.leaf("bar", .{
            .anchor = .bottom_left, .w = .{ .pct_of_parent = std.math.clamp(p, 0, 1) }, .h = .{ .fixed = 3 },
        }, .{Style{ .fill_ink = .acc }});
    }

    const hide_clicked = if (hide == .none) false else try hideCorner(box, name, hide, density);
    // A corner's click bubbled to the tile's lifecycle, which ran first; read the tile's click
    // again now that the corners have taken their own (a disabled tile consumed it in its
    // lifecycle).
    const corners = hide != .none or (slot != null and slot.?.interactive());
    const body = if (corners) box.query().clicked else q.clicked;
    return .{ .el = box, .inner = inner, .clicked = !running and can and body, .hide_clicked = hide_clicked, .slot_clicked = slot_clicked };
}

/// The recipe slot's inks: the brackets dim and the recipe fg, `EMPTY` warn. A fixed slot dims
/// its recipe and pushes the brackets back to line2; a tile that cannot act (an `off` or short
/// generator) dims its recipe with its name; a slot the player chooses from lifts to accent while
/// hot; a hidden tile's slot is dim throughout.
pub fn slotInks(sl: Slot, look_state: TileState, hide: Hide) struct { bracket: Style, label: Style } {
    if (hide == .hidden) return .{ .bracket = .{ .ink = .dim }, .label = .{ .ink = .dim } };
    if (sl.empty) return .{ .bracket = .{ .ink = .dim }, .label = .{ .ink = .warn } };
    if (sl.fixed) return .{ .bracket = .{ .ink = .line2 }, .label = .{ .ink = .dim } };
    const hot: []const style.Rule = &.{.{ .when = .hot, .ink = .acc }};
    return .{
        .bracket = .{ .ink = .dim, .on = hot },
        .label = .{ .ink = if (look_state == .unaffordable) .dim else .fg, .on = hot },
    };
}

/// The slot on the name row `head`: `[`, the recipe and `]` in a box set on the name's baseline.
/// The box takes the row's room up to its text's own width, so on a short row (a compact tile
/// whose state word rides the name row) only the recipe gives way, ellipsized inside brackets
/// that stay. A slot the player chooses from is a button that consumes its click, so the tile
/// re-queried after it sees only a click on its body. Returns its click.
fn slotBox(head: El, sl: Slot, hide: Hide, look_state: TileState, role: Style) !bool {
    const ctx = head.ctx;
    const px = role.font orelse style.body.font.?;
    // Its own width as drawn, with a pixel of slack.
    const text = ctx.arena.print("[{s}]", .{sl.label}) catch sl.label;
    const natural = (uic.labelWidth(ctx, text, px, role.tracking orelse 0) orelse @as(f32, @floatFromInt(text.len)) * px * 0.6) + 1;
    const box = try head.box("slot", .{
        .w = .grow, .max = .{ .w = natural }, .h = .fit_children, .flow = .{ .dir = .row },
        .offset = .{ .x = 0, .y = px * descent_em },
    }, .{});
    var clicked = false;
    if (sl.interactive()) {
        clicked = box.control(.{ .name = sl.name, .role = .button, .ring = false }).clicked;
        _ = box.consume(.clicked);
    }
    const inks = slotInks(sl, look_state, hide);
    try box.label("open", "[", .{ role, inks.bracket });
    (try box.text_fit("recipe", sl.label, .{ .cell_fill = .ellipsis })).set(.{ .w = .grow }, .{ role, inks.label });
    try box.label("close", "]", .{ role, inks.bracket });
    return clicked;
}

/// Size a built tile into a grid cell: the box fills the parent's width and stands its
/// density's `height`, a verb's and a generator's alike, and its content starts at the top
/// padding (`nameTop`), the height the content leaves falling below it. The underbar, the hide
/// corner and a generator's mode corner are anchored to the box, so they ride its real edges.
pub fn place(t: Tile, density: Density) void {
    const h = height(density);
    t.el.set(.{
        .w = .{ .pct_of_parent = 1.0 }, .h = .{ .fixed = h },
        .flow = .{ .dir = .column },
    }, .{});
    t.inner.set(.{
        .h = .{ .fixed = h - bottom_inset },
        .flow = .{ .dir = .column, .main = .start, .cross = .start },
    }, .{});
}

/// The hide corner, a button anchored out of flow at the tile's top right, so it never grows
/// the tile: `hide`, or `unhide` on a hidden tile, named `Hide <name>` / `Unhide <name>`, 10px.
/// Its padding sets it on the prototype's corner (7px down and 10px in on a regular tile, 5px
/// and 8px on a compact one) and widens its hit area. It consumes its click, so the tile body
/// never acts on it; returns the click.
fn hideCorner(box: El, name: []const u8, hide: Hide, density: Density) !bool {
    const corner = try box.box("hide", .{
        .anchor = .top_right, .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row },
    }, .{if (density == .compact) style.pad_each(5, 8, 3, 6) else style.pad_each(7, 10, 3, 6)});
    const clicked = hideControl(corner, name, hide);
    try corner.label("t", if (hide == .hidden) "unhide" else "hide", .{ Style{ .font = 10 }, hideInk(hide) });
    return clicked;
}

/// The hide corner's control on `corner`, a child of the tile built after the tile's lifecycle:
/// a button named `Hide <name>` or `Unhide <name>` that consumes its click, so a tile re-queried
/// after it sees only a click on its body. Returns the click.
pub fn hideControl(corner: El, name: []const u8, hide: Hide) bool {
    const ctx = corner.ctx;
    const q = corner.control(.{
        .name = ctx.arena.print("{s} {s}", .{ if (hide == .hidden) "Unhide" else "Hide", name }) catch name,
        .role = .button,
        .ring = false, // the label lifts to accent
    });
    _ = corner.consume(.clicked);
    return q.clicked;
}

/// A tile for one verb of the roster: formats price/band from the verb's terms
/// (`actions.verbOf`) and its standing and quality from the agent's `comp.Quotes`, and reports
/// the affordability-gated click. Returns the tile and its activation (null if the agent
/// doesn't hold the verb); the caller places it and calls the simulation — a template never
/// takes a domain operation as a parameter.
pub fn action_tile(
    parent: El,
    world: *const World,
    e: Entity,
    ai: u16,
    id: []const u8,
    density: Density,
    hide: Hide,
) !?Tile {
    const ctx = parent.ctx;
    const cat = &ctx.res.game.catalog;
    const act = ha.sim.data.migration.actOf(world, e);
    const quotes = world.get(e, comp.Quotes) orelse return null;
    const q = quotes.verbs[ai] orelse return null;
    const verb = ha.sim.rules.actions.verbOf(world, e, cat, ai, ctx.res.game.sim.difficulty) orelse return null;
    const rec = cat.actions[ai];
    // One body, one act: any work in progress disables every tile; the one being
    // performed shows the underbar instead of dimming.
    const busy = world.get(e, comp.Busy);
    const running = busy != null and busy.?.isLabor(ai);
    const progress: ?f32 = if (running) 1.0 - busy.?.remaining / busy.?.total else null;
    // The same gates `begin` applies: strict energy, payable inputs, a free body.
    const can = q.ready();

    // Price segment: `−{energy}e` then every resource it spends (e.g. Hunt's `−1m`), all
    // *before* the middot; the duration is the trailing segment after it. Amounts use
    // `fmt_amount` (one decimal only when fractional), so Forage reads `−1.7e` while
    // Scavenge reads `−2e` (metric style).
    const fmt = @import("../fmt.zig");
    var cbuf: [40]u8 = undefined;
    var cw = std.Io.Writer.fixed(&cbuf);
    {
        var ebuf: [8]u8 = undefined;
        cw.print("\u{2212}{s}e", .{fmt.fmt_amount(&ebuf, verb.consumes.energy)}) catch {};
    }
    for (std.enums.values(ha.sim.data.roster.Resource)) |r| {
        const n = verb.consumes.get(r);
        if (n <= 0) continue;
        var nbuf: [8]u8 = undefined;
        cw.print(" \u{2212}{s}{s}", .{ fmt.fmt_amount(&nbuf, n), info.letterOf(act, r) }) catch {};
    }
    const cost_txt = cw.buffered();
    var dbuf: [12]u8 = undefined;
    // The hours it takes now: the authored hours at the pace the body's ration keeps.
    const pace: f32 = (if (world.get(e, comp.Outlook)) |o| o.pace else 1);
    const duration_txt = std.mem.print(&dbuf, "{d:.0}h", .{verb.consumes.hours / pace}) catch "?";

    // The tile keeps one two-line anatomy: name, then metrics. Running state shows in the
    // ActivityStrip and the progress underbar, affordability in the disabled chrome; a
    // transient status row is not inserted because it would change the tile height when an
    // action starts.
    const state_txt: []const u8 = "";

    // Band scaled by the same two-level factor `begin` locks in (weak = ×0.7 below the
    // WEARY threshold) — the promise is exactly what a click right now would pay.
    var ybuf: [16]u8 = undefined;
    var kind: ha.sim.kernel.dist.Kind = .fixed;
    var yield_txt: []const u8 = "+0";
    if (info.dominant(act, &verb.output)) |dom| {
        kind = dom.kind;
        const lo = @round(dom.band.p10 * q.quality);
        const hi = @round(dom.band.p90 * q.quality);
        yield_txt = if (lo == hi)
            std.mem.print(&ybuf, "+{d:.0}{s}", .{ hi, dom.letter }) catch "?"
        else
            std.mem.print(&ybuf, "+{d:.0}\u{2013}{d:.0}{s}", .{ lo, hi, dom.letter }) catch "?";
    }

    return try tile(parent, id, rec.name, null, state_txt, cost_txt, duration_txt, kind, yield_txt, can, progress, density, hide);
}

test "running action retains existing focus without becoming a new tab stop" {
    try std.testing.expect(focusRegistrationEnabled(true, false, false));
    try std.testing.expect(focusRegistrationEnabled(false, true, true));
    try std.testing.expect(!focusRegistrationEnabled(false, true, false));
    try std.testing.expect(!focusRegistrationEnabled(false, false, true));
}

test "tileState: running wins over affordability" {
    try std.testing.expectEqual(TileState.ready, tileState(true, false));
    try std.testing.expectEqual(TileState.unaffordable, tileState(false, false));
    try std.testing.expectEqual(TileState.running, tileState(true, true));
    try std.testing.expectEqual(TileState.running, tileState(false, true));
}

test "tile_looks pins every state's inks" {
    const R = style.ThemeRole;
    const ready = tile_looks.get(.ready);
    try std.testing.expectEqual(R.dim, ready.outline.outline_ink.?); // ready rest
    try std.testing.expectEqual(@as(usize, 1), ready.outline.on.len);
    try std.testing.expectEqual(style.When.hot, ready.outline.on[0].when);
    try std.testing.expectEqual(R.acc, ready.outline.on[0].outline_ink.?); // ready hot
    try std.testing.expectEqual(R.line2, tile_looks.get(.unaffordable).outline.outline_ink.?);
    try std.testing.expectEqual(R.dim, tile_looks.get(.running).outline.outline_ink.?);

    const Row = struct { TileState, R, R, R, R, R, R };
    // resting outline, name, state word, metrics, icon, yield
    const want = [_]Row{
        .{ .ready, .dim, .fg, .dim, .dim, .dim, .fg },
        .{ .unaffordable, .line2, .dim, .dim, .dim, .dim, .dim },
        .{ .running, .dim, .fg, .acc, .dim, .dim, .fg },
    };
    for (want) |w| {
        const l = tile_looks.get(w[0]);
        try std.testing.expectEqual(w[1], l.outline.outline_ink.?);
        try std.testing.expectEqual(w[2], l.name.ink.?);
        try std.testing.expectEqual(w[3], l.state.ink.?);
        try std.testing.expectEqual(w[4], l.metric.ink.?);
        try std.testing.expectEqual(w[5], l.icon.tint_ink.?);
        try std.testing.expectEqual(w[6], l.yield.ink.?);
        // Only the ready name and outline carry rules: hot lifts both to accent.
        const name_rules = l.name.on;
        const outline_rules = l.outline.on;
        if (w[0] == .ready) {
            try std.testing.expectEqual(@as(usize, 1), name_rules.len);
            try std.testing.expectEqual(style.When.hot, name_rules[0].when);
            try std.testing.expectEqual(R.acc, name_rules[0].ink.?);
            try std.testing.expectEqual(@as(usize, 1), outline_rules.len);
            try std.testing.expectEqual(style.When.hot, outline_rules[0].when);
            try std.testing.expectEqual(R.acc, outline_rules[0].outline_ink.?);
        } else {
            try std.testing.expectEqual(@as(usize, 0), name_rules.len);
            try std.testing.expectEqual(@as(usize, 0), outline_rules.len);
        }
        inline for (.{ "state", "metric", "icon", "yield" }) |f| {
            try std.testing.expectEqual(@as(usize, 0), @field(l, f).on.len);
        }
        // Hidden, every state wears the dashed line2 outline and dim inks; the name keeps its
        // rules.
        const h = hiddenLook(l);
        try std.testing.expectEqual(R.line2, h.outline.outline_ink.?);
        try std.testing.expectEqual(style.dashed.outline_style.?, h.outline.outline_style.?);
        inline for (.{ "name", "state", "metric", "yield" }) |f| try std.testing.expectEqual(R.dim, @field(h, f).ink.?);
        try std.testing.expectEqual(R.dim, h.icon.tint_ink.?);
        try std.testing.expectEqual(name_rules.len, h.name.on.len);
    }
    // The hide corner: line2 shown, dim hidden, accent while hot.
    try std.testing.expectEqual(R.line2, hideInk(.shown).ink.?);
    try std.testing.expectEqual(R.dim, hideInk(.hidden).ink.?);
    try std.testing.expectEqual(R.acc, hideInk(.shown).on[0].ink.?);
}
