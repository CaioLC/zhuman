//! `actions_section` — the ACTIONS pane, the same template on every act: the heading with the
//! act's kind counts as two toggles, one search field, a toolbar with the hidden-tile summary
//! and the sort chips, and the held verbs then the held generators in two growing columns (one
//! at the compact breakpoint). A verb is an `action_tile`, a generator a `generator_tile`, and
//! both stand at the density's tile height (`action_tile.height`). Only
//! the content differs per act (`Shelf`: which verbs and generators, the subtitle, the density);
//! the behavior is one. A verb is a recipe the agent does by hand (`effects.held`: never one a
//! generator runs or one that raises a building); a generator is a building the agent holds whose
//! `Generator` lists recipes.
//!
//! **Sort chips.** `SORT DEFAULT · STATE · NAME · COST · TIME` (`cc.sort_chips`, the catalog
//! state's `sort`/`dir`): a chip pressed first sorts by its key in its natural direction, and
//! pressed again flips it. `DEFAULT` is the authored order, the verbs then the generators in
//! authored verb order, and descending its reverse; `STATE` ranks ready, then working or
//! accumulating, then short, then off, ready first; `NAME`, `COST` (the entry's energy) and
//! `TIME` (its hours) ascend. Equal keys fall back to the name, A to Z in either direction. A
//! blank query lists every entry, the ones that cannot run now dimmed; the shared `query` parser
//! answers `type:` with `verb` or `generator`, `in:`/`out:` from a verb's lines (a generator's
//! are its recipe's, per cycle: a good by its name or by a stockpile it counts toward, so
//! `out:food` and `out:berries` both find Forage), `state:` from the standing (a verb: ready, busy, short; a
//! generator: ready, accumulating, off, short, empty) and free text from the name (a
//! generator's and its recipe's). Each entry keeps the answer it was listed with: a verb's
//! (`views.labor`, `actions.Quote`: its terms and its standing) and a generator's
//! (`views.generator`, `generators.Quote`), null while it stands empty; a running generator's
//! lines are its recipe's terms (`effects.terms`). A pick on a generator's tile is the pane's
//! `Pane.pick`, for the page to open the recipe dialog.
//!
//! **Kind toggles.** The eyebrow `{n} VERBS · {m} GENERATORS` is two toggles: pressing one shows
//! that kind alone, pressing it again shows every kind. The kind lives in the catalog state's
//! `kind` (`Show`), beside the view's query.
//!
//! **Hidden tiles.** Every tile carries a `hide` corner at its top right; pressing it adds the
//! entry to the view's hidden set (`CatalogState.hidden`, by the entry's `id`: a verb by its
//! recipe's id, a generator by its building's tag) and it leaves the grid. A hidden generator keeps
//! running; it is only out of sight. The summary is one toggle, `{n} hidden out of {N} →`, `N`
//! every entry of the pane: pressed, it opens the hidden view (`show_hidden`), which lists only
//! the hidden entries, dashed and dim with an `unhide` corner, under `← {n} hidden out of {N} ·
//! unhide all`; pressed again, it returns. With nothing hidden it is inert and only counts, and
//! a hidden view whose set empties falls back to the full grid; `unhide all` empties the set
//! and returns to the full grid. The kind, the query and the sort apply in either view.

const std = @import("std");
const ha = @import("ha");

const comp = ha.sim.comp;
const actions = ha.sim.queries.actions;
const effects = ha.sim.queries.effects;
const generators = ha.sim.queries.generators;
const holdings = ha.sim.queries.holdings;
const roster = ha.sim.roster;
const res_mod = ha.sim.res;
const query = @import("../query.zig");
const views = @import("../views.zig");
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;
const Tag = ha.sim.ecs.Tag;
const Act = comp.Milestone.Act;

const uic = ha.ui_client;
const el = uic.elements;
const style = uic.style;
const Style = style.Style;
const El = el.El;
const CatalogState = uic.UiState.CatalogState;

const action_tile_mod = @import("./action_tile.zig");
const generator_tile = @import("./generator_tile.zig");
const scroll_view_mod = @import("./scroll_view.zig");
const cc = @import("./catalog_controls.zig");
const browser = @import("./browser.zig");
const copy = @import("./copy.zig");
const pascal = ha.sim.kernel.text.pascal;

const section_gap: f32 = 12;
const grid_gap: f32 = 10;
/// The compact catalog packs its tiles tighter (the prototype's `.act-two .action-grid`).
const compact_grid_gap: f32 = 6;

/// One act's ACTIONS content.
pub const Shelf = struct {
    act: Act,
    subtitle: []const u8,
    /// The tiles' type scale: Act II's long catalog lists its tiles compact.
    density: action_tile_mod.Density = .regular,

    /// Whether recipe `r` is one of this shelf's verbs by hand: no generator runs it, it raises
    /// no building, and it opens in this act (`roster.act_of_recipe`).
    pub fn holds(self: Shelf, cat: *const roster.Catalog, r: *const roster.Recipe) bool {
        return roster.generator_of(cat, r.id) == null and roster.raises(cat, r) == null and roster.act_of_recipe(cat, r) == self.act;
    }

    /// Whether the building `g` defines is one of this shelf's generators: one whose `Generator`
    /// lists recipes, of this act or an earlier one (the settlement keeps what the household
    /// built).
    pub fn holdsGenerator(self: Shelf, cat: *const roster.Catalog, g: *const roster.GoodDef) bool {
        return g.component(comp.Generator) != null and @intFromEnum(roster.act_of_good(cat, g)) <= @intFromEnum(self.act);
    }
};

/// The labor verbs the act authors.
pub fn authoredTotal(cat: *const roster.Catalog, shelf: Shelf) usize {
    var n: usize = 0;
    for (cat.recipes) |*r| n += @intFromBool(shelf.holds(cat, r));
    return n;
}

/// What an entry is: a verb or a generator.
pub const Kind = enum { verb, generator };

/// The kinds the pane shows, as `CatalogState.kind` holds it: 0 every kind, 1 the verbs alone,
/// 2 the generators alone.
pub const Show = enum(u8) {
    all = 0,
    verbs = 1,
    generators = 2,

    /// The state's `kind` read as a `Show`; an index it does not name is every kind.
    pub fn of(kind: u8) Show {
        return std.enums.fromInt(Show, kind) orelse .all;
    }

    fn admits(self: Show, kind: Kind) bool {
        return switch (self) {
            .all => true,
            .verbs => kind == .verb,
            .generators => kind == .generator,
        };
    }
};

/// What an entry is, with the answer it was listed with.
pub const Of = union(Kind) {
    /// A verb by hand: its recipe and what it answers (`views.labor`, `actions.Quote`).
    verb: struct { recipe: *const roster.Recipe, quote: actions.Quote },
    /// A generator the agent holds: its building's definition and the agent's entity of it, and
    /// where it stands (`views.generator`, `generators.Quote`), null while it runs no recipe.
    generator: struct { def: *const roster.GoodDef, building: Entity, quote: ?generators.Quote },
};

/// One entry this frame, a held verb or a held generator: what it is (`Of`), its key and name,
/// its standing, what it sorts by, and its line items joined for `in:`/`out:`.
pub const Entry = struct {
    of: Of,
    /// The tile's key and the name the view's hidden set (`CatalogState.hidden`) holds it by:
    /// the verb's recipe id, or the generator building's tag as written.
    id: []const u8,
    /// What `NAME` sorts by: the verb's name, or the generator's.
    name: []const u8,
    /// What free text searches: the name, and after it the recipe a generator runs.
    hay_buf: [96]u8 = undefined,
    hay_len: usize = 0,
    /// The word `state:` answers with.
    state: []const u8,
    /// Whether it can run now: the verb can begin, the generator can be collected.
    ready: bool,
    /// Its place in the authored order, the `DEFAULT` sort.
    order: u16 = 0,
    /// The energy a begin or a collection costs, the `COST` sort.
    energy: f32 = 0,
    /// The verb's hours or the generator's cycle, the `TIME` sort.
    hours: f32 = 0,
    /// The `STATE` sort's rank: ready 3, working or accumulating 2, short 1, off 0.
    rank: u8 = 0,
    in_buf: [128]u8 = undefined,
    in_len: usize = 0,
    out_buf: [128]u8 = undefined,
    out_len: usize = 0,

    pub fn kind(self: *const Entry) Kind {
        return self.of;
    }
    fn ins(self: *const Entry) []const u8 {
        return self.in_buf[0..self.in_len];
    }
    fn outs(self: *const Entry) []const u8 {
        return self.out_buf[0..self.out_len];
    }
    fn hay(self: *const Entry) []const u8 {
        return if (self.hay_len > 0) self.hay_buf[0..self.hay_len] else self.name;
    }
};

/// The `STATE` sort's rank of a standing word, the prototype's `actionStateRank`: a busy verb is
/// working, ranked with an accumulating generator.
fn stateRank(state: []const u8) u8 {
    const ranks = [_]struct { []const u8, u8 }{ .{ "ready", 3 }, .{ "busy", 2 }, .{ "accumulating", 2 }, .{ "short", 1 } };
    for (ranks) |r| if (std.mem.eql(u8, r[0], state)) return r[1];
    return 0;
}

/// The word a verb's `state:` answers with. Energy and inputs both read as short.
fn verbState(s: actions.Standing) []const u8 {
    return switch (s) {
        .ready => "ready",
        .busy => "busy",
        .energy, .short => "short",
    };
}

/// The word a generator's `state:` answers with, in the prototype's words: a charging cycle is
/// accumulating, and vigor it cannot pay reads as short. One that runs no recipe is `empty`.
fn generatorState(q: generators.Quote) []const u8 {
    return switch (q.standing) {
        .ready => "ready",
        .charging => "accumulating",
        .off => "off",
        .energy => "short",
    };
}

/// The stockpiles a line names or counts toward, one bit per field of `copy.cost_stockpiles`.
const Groups = std.StaticBitSet(copy.cost_stockpiles.len);

/// The stockpiles the good named `name` counts toward: each whose component its definition sets
/// (`comp.Food` for food).
fn groupsOf(cat: *const roster.Catalog, name: []const u8) Groups {
    var gs: Groups = .empty;
    const g = roster.find_good_named(cat, name) orelse return gs;
    inline for (copy.cost_stockpiles, 0..) |field, i| {
        if (g.component(@field(comp, pascal(field)))) |per| {
            if (per.v > 0) gs.set(i);
        }
    }
    return gs;
}

/// What a verb spends, for `in:` (`joinLine`); returns the length written.
fn joinRequires(cat: *const roster.Catalog, out: []u8, cost: *const roster.Cost) usize {
    var groups: Groups = .empty;
    inline for (copy.cost_stockpiles, 0..) |field, i| {
        if (@field(cost, field) > 0) groups.set(i);
    }
    for (cost.items) |it| groups.setUnion(groupsOf(cat, it.name));
    return joinLine(out, groups, cost.items);
}

/// What a verb yields, for `out:` (`joinLine`); returns the length written.
fn joinOutput(cat: *const roster.Catalog, out: []u8, o: *const roster.Output) usize {
    var groups: Groups = .empty;
    for (o.items) |it| groups.setUnion(groupsOf(cat, it.name));
    return joinLine(out, groups, o.items);
}

/// One side of a verb's lines, space-separated into `out`: the stockpiles it moves and the ones
/// its goods count toward, each by its field and the word the player reads where they differ
/// (`biomass materials`), then each good by its name. So `out:food` finds a verb that yields
/// berries, and `out:berries` finds it too. Returns the length written; a line that overflows
/// `out` keeps the words that fit.
fn joinLine(out: []u8, groups: Groups, items: anytype) usize {
    var w = std.Io.Writer.fixed(out);
    inline for (copy.cost_stockpiles, 0..) |field, i| {
        if (groups.isSet(i)) {
            joinWord(&w, field) catch return w.buffered().len;
            const word = copy.stockpile(field).word;
            if (!std.mem.eql(u8, word, field)) joinWord(&w, word) catch return w.buffered().len;
        }
    }
    for (items) |it| joinWord(&w, it.name) catch break;
    return w.buffered().len;
}

fn joinWord(w: *std.Io.Writer, word: []const u8) !void {
    if (w.buffered().len > 0) try w.writeByte(' ');
    try w.writeAll(word);
}

/// The row-facing `query` contract.
const ActionRow = struct {
    e: *const Entry,
    pub fn text(self: ActionRow, f: query.Field) []const u8 {
        return switch (f) {
            .in => self.e.ins(),
            .out => self.e.outs(),
            .state => self.e.state,
            .type => @tagName(self.e.kind()),
            else => "",
        };
    }
    pub fn haystack(self: ActionRow) []const u8 {
        return self.e.hay();
    }
    pub fn inReach(self: ActionRow) bool {
        return self.e.ready;
    }
};

/// Every entry of the shelf for agent `e` at config `cfg` and difficulty `d` (the run's): the
/// verbs it holds, each with its answer (`actions.quote`), in authored order, then the generators
/// it holds in authored order, each with where it stands (`generators.quote`), on the terms of the
/// recipe it runs, or `empty` when it runs none. Pure over world and catalog.
pub fn held(world: *const World, e: Entity, cat: *const roster.Catalog, cfg: res_mod.Config, d: res_mod.Difficulty, shelf: Shelf, buf: []Entry) []Entry {
    var n: usize = 0;
    for (cat.recipes) |*r| {
        if (!shelf.holds(cat, r)) continue;
        if (n == buf.len) break;
        const q = actions.quote(world, e, cat, cfg, d, r) orelse continue;
        const state = verbState(q.standing);
        buf[n] = .{
            .of = .{ .verb = .{ .recipe = r, .quote = q } }, .id = r.id, .name = r.name, .state = state,
            .ready = q.ready(), .order = @intCast(n), .energy = q.verb.cost.energy, .hours = q.verb.cost.hours, .rank = stateRank(state),
        };
        buf[n].in_len = joinRequires(cat, &buf[n].in_buf, &q.verb.cost);
        buf[n].out_len = joinOutput(cat, &buf[n].out_buf, &q.verb.output);
        n += 1;
    }
    for (cat.goods) |*g| {
        if (!shelf.holdsGenerator(cat, g)) continue;
        const tag = roster.tag_of(g);
        const building = holdings.find(world, e, tag) orelse continue;
        if (generators.holderOf(world, building) != e) continue;
        if (n == buf.len) break;
        const q = generators.quote(world, cat, &cfg, d, building);
        buf[n] = .{
            .of = .{ .generator = .{ .def = g, .building = building, .quote = q } }, .id = g.name,
            .name = g.name, .state = "empty", .ready = false, .order = @intCast(n),
        };
        // The recipe it runs, on its terms; none leaves the entry empty.
        if (q) |gq| {
            const terms = effects.terms(gq.recipe, d);
            const state = generatorState(gq);
            // A generator answers to its name and to the recipe it runs.
            const hay = std.mem.print(&buf[n].hay_buf, "{s} {s}", .{ g.name, gq.recipe.name }) catch "";
            buf[n].hay_len = hay.len;
            buf[n].state = state;
            buf[n].ready = gq.ready();
            buf[n].energy = terms.cost.energy;
            buf[n].hours = terms.cost.hours;
            buf[n].rank = stateRank(state);
            buf[n].in_len = joinRequires(cat, &buf[n].in_buf, &terms.cost);
            buf[n].out_len = joinOutput(cat, &buf[n].out_buf, &terms.output);
        }
        n += 1;
    }
    return buf[0..n];
}

/// The name the view's hidden set holds an entry by, as `Entry.id` names it: `id` when it is a
/// recipe's id or a building's tag as written, else null.
pub fn keyOf(cat: *const roster.Catalog, id: []const u8) ?[]const u8 {
    if (roster.find_recipe(cat, id)) |r| return r.id;
    if (roster.find_good_named(cat, id)) |g| if (g.tag(ha.sim.tag.Building)) return g.name;
    return null;
}

/// Whether the view's hidden set holds `ent`.
pub fn isHidden(st: *const CatalogState, ent: *const Entry) bool {
    return st.hidden.isSet(ent.id);
}

/// How many of `list` the view hides.
pub fn hiddenCount(list: []const Entry, st: *const CatalogState) usize {
    var n: usize = 0;
    for (list) |*ent| n += @intFromBool(isHidden(st, ent));
    return n;
}

/// Hide `ent`, or unhide it when it is hidden; an entry the set cannot hold stays shown.
pub fn toggleHidden(st: *CatalogState, ent: *const Entry) void {
    st.hidden.toggle(ent.id);
}

/// Empty the hidden set and return to the full grid.
pub fn unhideAll(st: *CatalogState) void {
    st.hidden = .empty;
    st.show_hidden = false;
}

/// Keep the entries of the view in force, in place and in order: the hidden ones in the hidden
/// view, the rest otherwise. A hidden view with nothing hidden falls back to the full grid.
pub fn inView(list: []Entry, st: *CatalogState) []Entry {
    if (hiddenCount(list, st) == 0) st.show_hidden = false;
    var n: usize = 0;
    for (list) |ent| {
        if (isHidden(st, &ent) == st.show_hidden) {
            list[n] = ent;
            n += 1;
        }
    }
    return list[0..n];
}

/// Keep the entries of a kind `show` admits that `query_text` admits, in place and in order;
/// returns the kept prefix.
pub fn filter(list: []Entry, query_text: []const u8, show: Show) []Entry {
    if (query_text.len == 0 and show == .all) return list;
    const q = query.parse(query_text);
    var n: usize = 0;
    for (list) |ent| {
        if (show.admits(ent.kind()) and query.matches(&q, ActionRow{ .e = &ent })) {
            list[n] = ent;
            n += 1;
        }
    }
    return list[0..n];
}

/// The sort keys, in chip order; the index is `CatalogState.sort`.
pub const Sort = enum(usize) { default = 0, state = 1, name = 2, cost = 3, time = 4 };

/// The chips: each key's label and the direction it sorts in when first pressed.
pub const sort_keys = [_]cc.SortKey{
    .{ .label = "DEFAULT", .natural = .ascending },
    .{ .label = "STATE", .natural = .descending },
    .{ .label = "NAME", .natural = .ascending },
    .{ .label = "COST", .natural = .ascending },
    .{ .label = "TIME", .natural = .ascending },
};

/// Order `list` by `sort` in `dir`, stably; `none` is the key's natural direction. Equal keys
/// fall back to the name, A to Z in either direction (the prototype's `compareActionCells`).
pub fn sortEntries(list: []Entry, sort: Sort, dir: CatalogState.Direction) void {
    const Ctx = struct { sort: Sort, desc: bool };
    const Cmp = struct {
        fn less(c: Ctx, a: Entry, b: Entry) bool {
            if (c.sort == .name) return cc.lessThan(if (c.desc) .descending else .ascending, false, true, a.name, b.name);
            const x: f32, const y: f32 = switch (c.sort) {
                .default => .{ @floatFromInt(a.order), @floatFromInt(b.order) },
                .state => .{ @floatFromInt(a.rank), @floatFromInt(b.rank) },
                .cost => .{ a.energy, b.energy },
                .time => .{ a.hours, b.hours },
                .name => unreachable,
            };
            return cc.lessThan(.ascending, if (c.desc) y < x else x < y, x == y, a.name, b.name);
        }
    };
    const eff = if (dir != .none) dir else sort_keys[@intFromEnum(sort)].natural;
    std.sort.insertion(Entry, list, Ctx{ .sort = sort, .desc = eff == .descending }, Cmp.less);
}

/// A kind toggle's label: the eyebrow's dim at rest, fg while pressed, accent while hot.
pub const kind_toggle_ink = Style{ .ink = .dim, .on = &.{ .{ .when = .checked, .ink = .fg }, .{ .when = .hot, .ink = .acc } } };

/// One kind toggle, `text` in the eyebrow's type. A click presses `kind` into `st`, or releases
/// it back to every kind when it is already pressed. The state is read after the click, so the
/// label and the published `checked` are current on the click frame. The host has no
/// toggle-button role, so the two-state toggle publishes as a checkbox.
fn kindToggle(parent: El, id: []const u8, text: []const u8, name: []const u8, st: *CatalogState, kind: Show) !void {
    const b = try parent.box(id, .{ .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row } }, .{});
    const own: u8 = @intFromEnum(kind);
    if (b.query().clicked) st.kind = if (st.kind == own) @intFromEnum(Show.all) else own;
    const pressed = st.kind == own;
    _ = b.control(.{ .name = name, .role = .checkbox, .checked = pressed, .ring = false });
    try b.label("t", text, .{ style.eyebrow, kind_toggle_ink });
}

/// The summary's ink: dim at rest, fg while the hidden view is open, line2 while inert, accent
/// while hot.
pub const summary_ink = Style{ .ink = .dim, .on = &.{ .{ .when = .checked, .ink = .fg }, .{ .when = .disabled, .ink = .line2 }, .{ .when = .hot, .ink = .acc } } };

/// The summary, `{n} hidden out of {N} →`, as the hidden view's toggle: a click opens or closes
/// the view, and with nothing hidden it is disabled and only counts. The state is read after the
/// click, so the label is current on the click frame. The two-state toggle publishes as a
/// checkbox, as the kind toggles do.
fn hiddenToggle(parent: El, st: *CatalogState, hidden: usize, total: usize) !void {
    const b = try parent.box("hidden", .{ .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row } }, .{});
    const enabled = hidden > 0;
    if (enabled and b.query().clicked) st.show_hidden = !st.show_hidden;
    const open = enabled and st.show_hidden;
    var nbuf: [40]u8 = undefined;
    const name = std.mem.print(&nbuf, "{d} hidden out of {d}", .{ hidden, total }) catch "hidden";
    _ = b.control(.{ .enabled = enabled, .name = name, .role = .checkbox, .checked = open, .ring = false });
    var tbuf: [48]u8 = undefined;
    const text = if (!enabled) name else if (open)
        std.mem.print(&tbuf, "\u{2190} {s}", .{name}) catch name
    else
        std.mem.print(&tbuf, "{s} \u{2192}", .{name}) catch name;
    try b.label("t", text, .{ style.small, summary_ink });
}

/// `unhide all`, beside the summary in the hidden view: a text button in the summary's ink.
/// Returns its click.
fn unhideAllButton(parent: El) !bool {
    const b = try parent.box("unhide_all", .{ .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row } }, .{});
    const q = b.control(.{ .name = "Unhide all", .role = .button, .ring = false });
    try b.label("t", "unhide all", .{ style.small, summary_ink });
    return q.clicked;
}

/// The heading's eyebrow, `{n} VERBS · {m} GENERATORS`, into the heading's top row.
fn kindToggles(top: El, list: []const Entry, st: *CatalogState) !void {
    var verbs: usize = 0;
    for (list) |*ent| verbs += @intFromBool(ent.kind() == .verb);
    const row = try top.box("count", .{ .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row, .cross = .center } }, .{});
    var vbuf: [16]u8 = undefined;
    var gbuf: [24]u8 = undefined;
    const vtext = std.mem.print(&vbuf, "{d} VERBS", .{verbs}) catch "VERBS";
    const gtext = std.mem.print(&gbuf, "{d} GENERATORS", .{list.len - verbs}) catch "GENERATORS";
    try kindToggle(row, "verbs", vtext, "Show the verbs alone", st, .verbs);
    try row.label("sep", " \u{00B7} ", .{ style.eyebrow, style.muted });
    try kindToggle(row, "generators", gtext, "Show the generators alone", st, .generators);
}

/// The pane, and the generator whose tile asked for the recipe dialog this frame, by its
/// building's tag (`@intFromEnum`, as `RecipeState.bi` holds it).
pub const Pane = struct { el: El, pick: ?u16 = null };

/// Build the pane for agent `e`. A ready verb tile's click writes `BeginLabor` for its verb; a
/// generator tile collects and cycles its mode itself (`generator_tile`), and its pick is the
/// pane's `pick`. `catalog_state` and
/// `search_owner` keep the query and the kind on an always-built owner when given; without them
/// the pane's own node keeps the catalog state.
///
/// With `scroll` the pane fills its parent's height, which must be definite: the heading,
/// search and toolbar stay put and only the tiles scroll (Act II's long catalog). Without it
/// the pane is content-high and the caller scrolls it whole (Act I's short roster).
pub fn actions_section(parent: El, world: *const World, e: Entity, id: []const u8, shelf: Shelf, catalog_state: ?*CatalogState, search_owner: ?El, scroll: ?*uic.UiState.ScrollState) !Pane {
    const ctx = parent.ctx;
    const cat = &ctx.res.game.catalog;

    const section = try parent.box(id, .{
        .w = .{ .pct_of_parent = 1.0 },
        .h = if (scroll != null) @import("./terminal.zig").fill_h(ctx) else .fit_children,
        .flow = .{ .dir = .column, .cross = .start }, .gap = section_gap,
    }, .{});
    const st = catalog_state orelse section.state(CatalogState);

    // The pace the agent's body works at, worked out once for every tile; each entry keeps its
    // answer.
    const pace: f32 = if (views.outlook(world, &ctx.res.game, e)) |o| o.pace else 1;
    // The heading counts each kind the actor holds — the same set the summary counts against.
    const buf = try ctx.arena.alloc(Entry, cat.recipes.len + cat.goods.len);
    const all = held(world, e, cat, ctx.res.game.config, ctx.res.game.sim.difficulty, shelf, buf);
    const heading = try browser.browser_heading_bare(section, "heading", "ACTIONS", shelf.subtitle);
    try kindToggles(heading.top, all, st);

    const controls = try cc.catalog_controls(section, "actions_ctl", cc.actions_placeholder, st, search_owner);

    // The toolbar: the summary toggle (and `unhide all` in the hidden view) on the left, the sort
    // chips on the right, on one baseline.
    const toolbar = try section.box("toolbar", .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children,
        .flow = .{ .dir = .row, .main = .space_between, .cross = .baseline }, .gap = 12,
    }, .{});
    const hidden_n = hiddenCount(all, st);
    if (hidden_n == 0) st.show_hidden = false;
    // Centered across: a box reports no baseline, so a baseline row would hang the separator's
    // descent below the two buttons and push the toolbar's line down.
    const summary = try toolbar.box("summary", .{ .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row, .cross = .center } }, .{});
    try hiddenToggle(summary, st, hidden_n, all.len);
    if (st.show_hidden) {
        try summary.label("sep", " \u{00B7} ", .{ style.small, style.muted });
        if (try unhideAllButton(summary)) unhideAll(st);
    }
    const sorted = try cc.sort_chips(toolbar, "sort", "Sort actions", &sort_keys, st);
    const total = all.len;
    const shown = filter(inView(all, st), controls.query_text, Show.of(st.kind));
    sortEntries(shown, @enumFromInt(sorted.sort), sorted.dir);
    const hide: action_tile_mod.Hide = if (st.show_hidden) .hidden else .shown;

    const compact = ctx.res.view.metrics.width_class.atMost(.w440);
    // The tiles' host: the pane itself, or a scroll viewport filling the height left under
    // the toolbar.
    const host = if (scroll) |sc| blk: {
        const area = try section.box("results", .{ .w = .{ .pct_of_parent = 1.0 }, .h = @import("./terminal.zig").grow_h(ctx) }, .{});
        const sv = try scroll_view_mod.scroll_view(area, "scroll", .{ .height = 0, .framed = false, .name = "Available actions; scroll for more" }, sc);
        break :blk sv.content;
    } else section;
    const grid = try browser.tile_lanes(host, "grid", compact, if (shelf.density == .compact) compact_grid_gap else grid_gap);
    if (shown.len == 0) {
        const msg = if (total == 0)
            "No action is open yet. Build one."
        else if (st.show_hidden)
            "Nothing hidden matches that search."
        else
            "Nothing matches that search.";
        _ = try copy.empty_line(grid.grid, "empty", msg);
    }
    var pick: ?u16 = null;
    // Keyed by the verb's recipe id or the generator's building tag, so focus follows it through
    // a re-sort or a query.
    for (shown, 0..) |*ent, pos| {
        const lane = grid.lanes[pos % 2];
        const tile: ?action_tile_mod.Tile = switch (ent.of) {
            .generator => |g| if (try generator_tile.generatorTile(lane, world, e, g.def, g.building, g.quote, shelf.density, hide)) |gt| blk: {
                if (gt.pick) pick = @intFromEnum(roster.tag_of(g.def));
                break :blk gt.tile;
            } else null,
            .verb => |v| blk: {
                const tl = try action_tile_mod.action_tile(lane, world, e, v.recipe, v.quote, pace, shelf.density, hide);
                if (tl.clicked) _ = ctx.res.game.events.writer(ha.sim.events.BeginLabor).push(.{ .agent = e, .recipe = roster.id_of(v.recipe) });
                break :blk tl;
            },
        };
        if (tile) |tl| {
            action_tile_mod.place(tl, shelf.density);
            if (tl.hide_clicked) toggleHidden(st, ent);
        }
    }
    return .{ .el = section, .pick = pick };
}

// ============================ Tests =====================================================

const testing = std.testing;
const stacks_sys = ha.sim.systems.stacks;
const act_one_test = Shelf{ .act = .act_one, .subtitle = "" };

/// The most entries a test lists.
const max_entries = 256;

/// A lone actor with a stocked larder (berries) and materials (wood), holding the shack, which
/// the run grants, and the verbs with no gate.
fn actor(w: *World, cat: *const roster.Catalog) Entity {
    const e = w.spawn(.{ comp.Vigor{ .v = 15, .max = 15 }, comp.Metabolism{}, comp.Holdings{} });
    stacks_sys.set(w, cat, e, .Berries, 100); // 20 food
    stacks_sys.set(w, cat, e, .Wood, 30); // 30 materials
    stacks_sys.set(w, cat, e, .Shack, 1);
    return e;
}

/// Hold every good the act's verbs name in their gates, so the actor holds every verb.
fn equipAll(w: *World, e: Entity, cat: *const roster.Catalog) void {
    for (cat.recipes) |*r| {
        if (!act_one_test.holds(cat, r)) continue;
        const g = r.gates orelse continue;
        for ([_][]const []const u8{ g.all, g.any[0..@min(g.any.len, 1)] }) |list| for (list) |name| {
            if (std.meta.stringToEnum(Tag, name)) |t| stacks_sys.set(w, cat, e, t, 1);
        };
    }
}

/// The agent's entity of the building tagged `t`.
fn buildingOf(w: *World, e: Entity, t: Tag) Entity {
    return holdings.find(w, e, t).?;
}

/// The place of recipe `id` in the generator `t`'s `Generator.v`.
fn slotIn(cat: *const roster.Catalog, t: Tag, id: []const u8) u8 {
    const gen = roster.find_good_named(cat, @tagName(t)).?.component(comp.Generator).?;
    for (gen.v, 0..) |listed, i| if (std.mem.eql(u8, listed, id)) return @intCast(i);
    unreachable;
}

/// Act I's three generators, in catalog order: the shack running Make rope bag switched off, a
/// farm bed whose Tend garden is on and ready, and the snares on and accumulating.
fn ownGenerators(w: *World, e: Entity, cat: *const roster.Catalog) void {
    stacks_sys.set(w, cat, e, .FarmBed, 1);
    stacks_sys.set(w, cat, e, .WireSnares, 1);
    w.add(buildingOf(w, e, .Shack), comp.GeneratorRun{ .attached = slotIn(cat, .Shack, "make_rope_bag") });
    w.add(buildingOf(w, e, .FarmBed), comp.GeneratorRun{ .mode = .on, .progress = 1e9 });
    w.add(buildingOf(w, e, .WireSnares), comp.GeneratorRun{ .mode = .on });
}

/// Agent `e`'s entries at difficulty `d`.
fn heldAt(w: *const World, e: Entity, cat: *const roster.Catalog, d: res_mod.Difficulty, buf: []Entry) []Entry {
    return held(w, e, cat, .{}, d, act_one_test, buf);
}

/// How many of `list` are verbs.
fn verbCount(list: []const Entry) usize {
    var n: usize = 0;
    for (list) |*ent| n += @intFromBool(ent.kind() == .verb);
    return n;
}

/// The entries `query_text` admits of `show`, over a copy of `list`.
fn filtered(work: []Entry, list: []const Entry, query_text: []const u8, show: Show) []Entry {
    @memcpy(work[0..list.len], list);
    return filter(work[0..list.len], query_text, show);
}

test "an equipped actor lists every verb of the act in authored order" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat);
    equipAll(&w, e, &cat);
    var buf: [max_entries]Entry = undefined;
    const list = heldAt(&w, e, &cat, .temperate, &buf);
    const verbs = verbCount(list);
    try testing.expectEqual(authoredTotal(&cat, act_one_test), verbs);
    for (list[1..verbs], 0..) |ent, i| try testing.expect(@intFromPtr(ent.of.verb.recipe) > @intFromPtr(list[i].of.verb.recipe));
    // No verb is a generator's recipe or a building's.
    for (list[0..verbs]) |ent| {
        try testing.expect(roster.generator_of(&cat, ent.id) == null);
        try testing.expect(roster.raises(&cat, ent.of.verb.recipe) == null);
    }
    // The shack the actor holds is listed after the verbs.
    try testing.expectEqual(verbs + 1, list.len);
    try testing.expectEqualStrings("Shack", list[verbs].id);
}

test "the list is the verbs, then the held generators" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat);
    equipAll(&w, e, &cat);
    ownGenerators(&w, e, &cat);
    var buf: [max_entries]Entry = undefined;
    const list = heldAt(&w, e, &cat, .temperate, &buf);
    const verbs = authoredTotal(&cat, act_one_test);
    try testing.expectEqual(verbs + 3, list.len);
    for (list[0..verbs]) |*ent| try testing.expectEqual(Kind.verb, ent.kind());
    // One entry per generator building, keyed by its tag.
    const want = [_][]const u8{ "Shack", "FarmBed", "WireSnares" };
    for (list[verbs..], want) |*ent, id| {
        try testing.expectEqual(Kind.generator, ent.kind());
        try testing.expectEqualStrings(id, ent.id);
        try testing.expectEqualStrings(id, ent.of.generator.def.name);
    }
    // The snares sort by their own name and search by the recipe they run as well.
    try testing.expectEqualStrings("WireSnares", list[verbs + 2].name);
    var work: [max_entries]Entry = undefined;
    const found = filtered(&work, list, "traps", .all);
    try testing.expectEqual(@as(usize, 1), found.len);
    try testing.expectEqualStrings("WireSnares", found[0].id);
}

test "a generator with several recipes is listed empty until one is attached" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat);
    var buf: [max_entries]Entry = undefined;
    var work: [max_entries]Entry = undefined;
    const bare = heldAt(&w, e, &cat, .temperate, &buf);
    const shack = bare[verbCount(bare)];
    try testing.expectEqualStrings("Shack", shack.id);
    try testing.expectEqualStrings("empty", shack.state);
    try testing.expect(!shack.ready);
    try testing.expectEqual(@as(usize, 1), filtered(&work, bare, "state:empty", .all).len);
    try testing.expectEqual(@as(usize, 0), filtered(&work, bare, "sandals", .all).len);

    // Attached, it runs the recipe, off until switched on, and answers to the recipe's name.
    w.add(buildingOf(&w, e, .Shack), comp.GeneratorRun{ .attached = slotIn(&cat, .Shack, "make_sandals") });
    const attached = heldAt(&w, e, &cat, .temperate, &buf);
    try testing.expectEqualStrings("off", attached[verbCount(attached)].state);
    try testing.expectEqual(@as(usize, 1), filtered(&work, attached, "make sandals", .all).len);
}

test "type: and the catalog state's kind keep one kind" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat);
    equipAll(&w, e, &cat);
    ownGenerators(&w, e, &cat);
    var buf: [max_entries]Entry = undefined;
    const list = heldAt(&w, e, &cat, .temperate, &buf);
    const verbs = authoredTotal(&cat, act_one_test);
    var work: [max_entries]Entry = undefined;

    const by_type = filtered(&work, list, "type:generator", .all);
    try testing.expectEqual(@as(usize, 3), by_type.len);
    for (by_type) |*ent| try testing.expectEqual(Kind.generator, ent.kind());
    try testing.expectEqual(verbs, verbCount(list));
    try testing.expectEqual(verbs, filtered(&work, list, "type:verb", .all).len);
    try testing.expectEqual(verbs, filtered(&work, list, "-type:generator", .all).len);

    // The pressed toggle's index in `CatalogState.kind`; 0, or an index it does not name, is
    // every kind.
    var st: CatalogState = .{};
    try testing.expectEqual(list.len, filtered(&work, list, "", Show.of(st.kind)).len);
    st.kind = @intFromEnum(Show.generators);
    const gens = filtered(&work, list, "", Show.of(st.kind));
    try testing.expectEqual(@as(usize, 3), gens.len);
    for (gens) |*ent| try testing.expectEqual(Kind.generator, ent.kind());
    st.kind = @intFromEnum(Show.verbs);
    try testing.expectEqual(verbs, filtered(&work, list, "", Show.of(st.kind)).len);
    // The kind and the query both hold: no verb is a generator.
    try testing.expectEqual(@as(usize, 0), filtered(&work, list, "type:generator", Show.of(st.kind)).len);
    try testing.expectEqual(Show.all, Show.of(9));
}

test "a generator answers in: and out: from its cycle's lines, state: from its standing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat);
    equipAll(&w, e, &cat);
    ownGenerators(&w, e, &cat);
    var buf: [max_entries]Entry = undefined;
    const list = heldAt(&w, e, &cat, .temperate, &buf);
    var work: [max_entries]Entry = undefined;

    // The rope bag and the garden eat biomass and the snares' round eats food; the garden and the
    // snares yield food (corn and meat).
    try testing.expectEqual(@as(usize, 2), filtered(&work, list, "type:generator in:biomass", .all).len);
    try testing.expectEqual(@as(usize, 1), filtered(&work, list, "type:generator in:biomass out:food", .all).len);
    const baited = filtered(&work, list, "type:generator in:food out:food", .all);
    try testing.expectEqual(@as(usize, 1), baited.len);
    try testing.expectEqualStrings("WireSnares", baited[0].id);

    const ready = filtered(&work, list, "type:generator state:ready", .all);
    try testing.expectEqual(@as(usize, 1), ready.len);
    try testing.expectEqualStrings("FarmBed", ready[0].id);
    const off = filtered(&work, list, "state:off", .all);
    try testing.expectEqual(@as(usize, 1), off.len);
    try testing.expectEqualStrings("Shack", off[0].id);
    const accumulating = filtered(&work, list, "state:accumulating", .all);
    try testing.expectEqual(@as(usize, 1), accumulating.len);
    try testing.expectEqualStrings("WireSnares", accumulating[0].id);
    // `is:` reads the type as well as the state.
    try testing.expectEqual(@as(usize, 3), filtered(&work, list, "is:generator", .all).len);
}

test "in: and out: match the verb's lines; state: its standing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat);
    equipAll(&w, e, &cat);
    var buf: [max_entries]Entry = undefined;
    const list = heldAt(&w, e, &cat, .temperate, &buf);
    const n = list.len;
    var work: [max_entries]Entry = undefined;

    const mats = filtered(&work, list, "out:biomass", .all);
    try testing.expect(mats.len > 0 and mats.len < n);
    for (mats) |ent| try testing.expect(std.mem.find(u8, ent.outs(), "biomass") != null);

    const baited = filtered(&work, list, "in:biomass", .all);
    try testing.expect(baited.len > 0);
    for (baited) |ent| try testing.expect(std.mem.find(u8, ent.ins(), "biomass") != null);

    // With no materials on hand, nothing that spends them can begin.
    stacks_sys.set(&w, &cat, e, .Wood, 0);
    var none: [max_entries]Entry = undefined;
    const empty = heldAt(&w, e, &cat, .temperate, &none);
    try testing.expectEqual(@as(usize, 0), filtered(&work, empty, "in:biomass state:ready", .all).len);
}

test "in: and out: find a good by its name and by the stockpile it counts toward" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat);
    equipAll(&w, e, &cat);
    var buf: [max_entries]Entry = undefined;
    const list = heldAt(&w, e, &cat, .temperate, &buf);
    var work: [max_entries]Entry = undefined;

    // Forage yields berries, which count as food; Split wood yields wood, which counts as
    // materials, the word the player reads for biomass.
    const finds = [_]struct { []const u8, []const u8 }{
        .{ "out:berries", "forage" },   .{ "out:food", "forage" },       .{ "out:Berries", "forage" },
        .{ "out:wood", "chop_wood" },   .{ "out:biomass", "chop_wood" }, .{ "out:materials", "chop_wood" },
    };
    for (finds) |f| {
        const hits = filtered(&work, list, f[0], .all);
        for (hits) |ent| {
            if (std.mem.eql(u8, ent.id, f[1])) break;
        } else return error.TestUnexpectedResult;
    }
    for (filtered(&work, list, "out:berries", .all)) |ent| try testing.expect(std.mem.find(u8, ent.outs(), "Berries") != null);

    // A good spent reads the same way: making flour eats corn, which counts as food.
    var line: [128]u8 = undefined;
    const flour = roster.find_recipe(&cat, "make_flour").?;
    try testing.expectEqualStrings("food Corn", line[0..joinRequires(&cat, &line, &flour.cost)]);
}

test "actions tiles keep their height and top inset by density" {
    // Act I mirrors `.act-one .action-tile { min-height: 76px; padding-top: 9px; }`;
    // native geometry reserves one logical pixel for the outline/bottom inset. Act II stays at
    // its established compact 52px outer size and 6px CSS top padding.
    try testing.expectEqual(@as(f32, 75), action_tile_mod.height(.regular));
    try testing.expectEqual(@as(f32, 10), action_tile_mod.nameTop(.regular));
    try testing.expectEqual(@as(f32, 51), action_tile_mod.height(.compact));
    try testing.expectEqual(@as(f32, 7), action_tile_mod.nameTop(.compact));
}

/// A recipe no catalog holds, for the entries the sort tests make up.
const no_recipe = roster.Recipe{ .id = "", .name = "", .cost = .{}, .gates = null, .output = .{} };

/// An entry with only what the sort reads: its name, its authored place and its keys.
fn sortable(name: []const u8, order: u16, rank: u8, energy: f32, hours: f32) Entry {
    const quote = actions.Quote{ .verb = .{ .cost = .{}, .output = .{} }, .standing = .ready, .quality = 1 };
    return .{ .of = .{ .verb = .{ .recipe = &no_recipe, .quote = quote } }, .id = name, .name = name, .state = "", .ready = false, .order = order, .energy = energy, .hours = hours, .rank = rank };
}

/// The names of `list` in order, joined by spaces, into `buf`.
fn names(buf: []u8, list: []const Entry) []const u8 {
    var w = std.Io.Writer.fixed(buf);
    for (list, 0..) |ent, i| {
        if (i > 0) w.writeByte(' ') catch break;
        w.writeAll(ent.name) catch break;
    }
    return w.buffered();
}

/// Five entries sorted by `sort` in `dir`, as their names.
fn sortedNames(buf: []u8, sort: Sort, dir: CatalogState.Direction) []const u8 {
    // Authored order: Forage, Chop, Rest, then the generators Snares and Bed. Chop and Forage
    // tie on state and cost, Rest and Bed on time.
    var list = [_]Entry{
        sortable("Forage", 0, 3, 2, 4),
        sortable("Chop", 1, 3, 2, 6),
        sortable("Rest", 2, 1, 0, 8),
        sortable("Snares", 3, 2, 1, 24),
        sortable("Bed", 4, 0, 3, 8),
    };
    sortEntries(&list, sort, dir);
    return names(buf, &list);
}

test "each sort key orders the entries in its natural direction, equal keys by name" {
    var b: [64]u8 = undefined;
    // `none` is the key's natural direction.
    try testing.expectEqualStrings("Forage Chop Rest Snares Bed", sortedNames(&b, .default, .none));
    try testing.expectEqualStrings("Forage Chop Rest Snares Bed", sortedNames(&b, .default, .ascending));
    try testing.expectEqualStrings("Chop Forage Snares Rest Bed", sortedNames(&b, .state, .none));
    try testing.expectEqualStrings("Bed Chop Forage Rest Snares", sortedNames(&b, .name, .none));
    try testing.expectEqualStrings("Rest Snares Chop Forage Bed", sortedNames(&b, .cost, .none));
    try testing.expectEqualStrings("Forage Chop Bed Rest Snares", sortedNames(&b, .time, .none));
}

test "the flip reverses each key, and equal keys still read by name" {
    var b: [64]u8 = undefined;
    // `DEFAULT` descending is the authored order reversed.
    try testing.expectEqualStrings("Bed Snares Rest Chop Forage", sortedNames(&b, .default, .descending));
    try testing.expectEqualStrings("Bed Rest Snares Chop Forage", sortedNames(&b, .state, .ascending));
    try testing.expectEqualStrings("Snares Rest Forage Chop Bed", sortedNames(&b, .name, .descending));
    try testing.expectEqualStrings("Bed Chop Forage Snares Rest", sortedNames(&b, .cost, .descending));
    try testing.expectEqualStrings("Snares Bed Rest Chop Forage", sortedNames(&b, .time, .descending));
}

test "a chip pressed first takes its natural direction; pressed again it flips" {
    var st: CatalogState = .{};
    const press = struct {
        fn f(s: *CatalogState, key: Sort) void {
            const cur: CatalogState.Direction = if (s.dir != .none) s.dir else sort_keys[s.sort].natural;
            const next = cc.nextSort(s.sort, cur, @intFromEnum(key), sort_keys[@intFromEnum(key)].natural);
            s.sort = next.sort;
            s.dir = next.dir;
        }
    }.f;
    // A fresh state is `DEFAULT` ascending; pressing it flips to the reverse authored order.
    press(&st, .default);
    try testing.expectEqual(CatalogState.Direction.descending, st.dir);
    press(&st, .state);
    try testing.expectEqual(@as(usize, @intFromEnum(Sort.state)), st.sort);
    try testing.expectEqual(CatalogState.Direction.descending, st.dir);
    press(&st, .state);
    try testing.expectEqual(CatalogState.Direction.ascending, st.dir);
    press(&st, .cost);
    try testing.expectEqual(CatalogState.Direction.ascending, st.dir);
    press(&st, .default);
    try testing.expectEqual(@as(usize, 0), st.sort);
    try testing.expectEqual(CatalogState.Direction.ascending, st.dir);
}

test "the held entries carry their authored place, price and state rank" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat);
    equipAll(&w, e, &cat);
    ownGenerators(&w, e, &cat);
    var buf: [max_entries]Entry = undefined;
    const list = heldAt(&w, e, &cat, .temperate, &buf);
    for (list, 0..) |ent, i| try testing.expectEqual(@as(u16, @intCast(i)), ent.order);
    const verbs = authoredTotal(&cat, act_one_test);
    // The generators: the shack switched off, the ready bed, the snares accumulating.
    try testing.expectEqual(@as(u8, 0), list[verbs].rank);
    try testing.expectEqual(@as(u8, 3), list[verbs + 1].rank);
    try testing.expectEqual(@as(u8, 2), list[verbs + 2].rank);
    // A generator's price and time are its recipe's.
    const spec = roster.find_recipe(&cat, "check_traps").?.cost;
    try testing.expectEqual(spec.energy, list[verbs + 2].energy);
    try testing.expectEqual(spec.hours, list[verbs + 2].hours);
    // `STATE` puts a ready entry first and the shack that is off last.
    var work: [max_entries]Entry = undefined;
    @memcpy(work[0..list.len], list);
    sortEntries(work[0..list.len], .state, .none);
    try testing.expectEqual(@as(u8, 3), work[0].rank);
    try testing.expectEqualStrings("Shack", work[list.len - 1].id);
}

/// The view of `list` in force under `st`, filtered by `query_text` and its kind and sorted by
/// its sort, over a copy of `list`.
fn viewed(work: []Entry, list: []const Entry, st: *CatalogState, query_text: []const u8) []Entry {
    @memcpy(work[0..list.len], list);
    const shown = filter(inView(work[0..list.len], st), query_text, Show.of(st.kind));
    sortEntries(shown, @enumFromInt(st.sort), st.dir);
    return shown;
}

fn has(list: []const Entry, id: []const u8) bool {
    for (list) |ent| if (std.mem.eql(u8, ent.id, id)) return true;
    return false;
}

test "hiding moves an entry from the full grid to the hidden view; unhide all returns it" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat);
    equipAll(&w, e, &cat);
    ownGenerators(&w, e, &cat);
    var buf: [max_entries]Entry = undefined;
    const list = heldAt(&w, e, &cat, .temperate, &buf);
    const verbs = authoredTotal(&cat, act_one_test);
    var work: [max_entries]Entry = undefined;

    // Nothing hidden: the hidden view falls back to the full grid.
    var st: CatalogState = .{};
    st.show_hidden = true;
    try testing.expectEqual(list.len, viewed(&work, list, &st, "").len);
    try testing.expect(!st.show_hidden);

    // Hide the first verb and the first generator: both leave the grid and fill the hidden view.
    toggleHidden(&st, &list[0]);
    toggleHidden(&st, &list[verbs]);
    try testing.expectEqual(@as(usize, 2), hiddenCount(list, &st));
    const full = viewed(&work, list, &st, "");
    try testing.expectEqual(list.len - 2, full.len);
    try testing.expect(!has(full, list[0].id) and !has(full, list[verbs].id));
    st.show_hidden = true;
    const hidden = viewed(&work, list, &st, "");
    try testing.expectEqual(@as(usize, 2), hidden.len);
    try testing.expect(has(hidden, list[0].id) and has(hidden, list[verbs].id));

    // The set holds a verb by its recipe's id and a generator by its building's tag.
    try testing.expect(st.hidden.isSet(list[0].of.verb.recipe.id) and st.hidden.isSet("Shack"));
    try testing.expectEqualStrings(list[verbs].id, keyOf(&cat, "Shack").?);
    try testing.expectEqualStrings(list[0].id, keyOf(&cat, list[0].id).?);
    try testing.expect(keyOf(&cat, "Berries") == null and keyOf(&cat, "no_such_verb") == null);

    // Unhiding one keeps the view open on the other.
    toggleHidden(&st, &list[0]);
    try testing.expectEqual(@as(usize, 1), viewed(&work, list, &st, "").len);
    try testing.expect(st.show_hidden);

    // Unhide all empties the set and returns to the full grid.
    unhideAll(&st);
    try testing.expectEqual(@as(usize, 0), hiddenCount(list, &st));
    try testing.expect(!st.show_hidden);
    try testing.expectEqual(list.len, viewed(&work, list, &st, "").len);

    // Bitwise zero, as a pooled slot starts, is nothing hidden and the full grid.
    const zero = std.mem.zeroes(CatalogState);
    try testing.expectEqual(@as(usize, 0), hiddenCount(list, &zero));
    try testing.expect(!zero.show_hidden);
}

test "the kind, the query and the sort apply in the hidden view" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat);
    equipAll(&w, e, &cat);
    ownGenerators(&w, e, &cat);
    var buf: [max_entries]Entry = undefined;
    const list = heldAt(&w, e, &cat, .temperate, &buf);
    const verbs = authoredTotal(&cat, act_one_test);
    var work: [max_entries]Entry = undefined;

    // Hide two verbs and the three generators, then open the hidden view.
    var st: CatalogState = .{};
    for ([_]usize{ 0, 1, verbs, verbs + 1, verbs + 2 }) |i| toggleHidden(&st, &list[i]);
    st.show_hidden = true;
    try testing.expectEqual(@as(usize, 5), viewed(&work, list, &st, "").len);

    st.kind = @intFromEnum(Show.generators);
    try testing.expectEqual(@as(usize, 3), viewed(&work, list, &st, "").len);
    st.kind = @intFromEnum(Show.verbs);
    try testing.expectEqual(@as(usize, 2), viewed(&work, list, &st, "").len);
    st.kind = @intFromEnum(Show.all);

    const off = viewed(&work, list, &st, "state:off");
    try testing.expectEqual(@as(usize, 1), off.len);
    try testing.expectEqualStrings("Shack", off[0].id);

    // `NAME` orders the hidden entries A to Z; `DEFAULT` descending reverses the authored order.
    st.sort = @intFromEnum(Sort.name);
    st.dir = .ascending;
    const by_name = viewed(&work, list, &st, "");
    for (by_name[1..], 0..) |ent, i| try testing.expect(!std.ascii.lessThanIgnoreCase(ent.name, by_name[i].name));
    st.sort = @intFromEnum(Sort.default);
    st.dir = .descending;
    const reversed = viewed(&work, list, &st, "");
    for (reversed[1..], 0..) |ent, i| try testing.expect(ent.order < reversed[i].order);
}

test "the shelf lists every verb on its terms at the run's difficulty" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat);
    equipAll(&w, e, &cat);
    var buf: [max_entries]Entry = undefined;
    var hard: [max_entries]Entry = undefined;
    const authored = heldAt(&w, e, &cat, .temperate, &buf);
    const barren = heldAt(&w, e, &cat, .barren, &hard);
    try testing.expectEqual(authored.len, barren.len);
    for (authored, barren) |a, b| {
        try testing.expectEqualStrings(a.id, b.id);
        try testing.expectEqual(res_mod.Difficulty.barren.costOf(a.energy, .tenth), b.energy);
        try testing.expectEqual(a.hours, b.hours); // time is not a cost
    }
}
