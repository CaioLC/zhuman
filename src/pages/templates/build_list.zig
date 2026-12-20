//! `build_list` — the BUILD pane's searched, sorted table of the recipes that raise a building,
//! over the **live catalog**, shared by every act. Only the content differs between acts
//! (`Shelf`: which recipes are its rows, the subtitle, the milestone card's copy); the behavior
//! is one.
//!
//! It is built from the shared catalog surface: a `catalog_controls` search field and a
//! count-only summary driving `capital_row`s filtered by the one `query` parser. The axis
//! belongs to the player: type to search, or click a column header (RECIPE, COST, TIME, STATE)
//! to sort on it — again to flip the direction — with the arrow on the column in force.
//!
//! **What the list shows.** With no query the list shows the act's complete shelf, including
//! owned and unaffordable rows, which stay visible and disabled instead of disappearing. A shelf
//! with `gates_hide` (Act I's) lists a recipe only while every gate of its `gates` passes
//! (`capital.listed`), so a recipe whose gate fails is absent; without it (Act II's), gated rows
//! are listed disabled. Search only narrows that shelf. A **build in progress is
//! always visible and pinned to the top** (you need the way out). The summary reports the
//! shelf's authored total; the milestone remains outside it because it is the act goal rather
//! than an ordinary recipe.
//!
//! **Build lifecycle:** starting a ready/owned row writes `BeginBuild`, which the build handler
//! pays through `capital.begin`; the live `Busy` row renders its own progress/time and a cancel
//! corner that writes `CancelBuild` (`capital.cancel_build`, the refund path); completion is the
//! simulation's — no UI-local timers.
//!
//! **Milestone:** the building that ends the act (`comp.Milestone`) is not a row. It is a
//! `milestone_goal` pinned
//! below the list, **outside** the filter/sort, because it is how the act ends rather than an
//! item in it. Its stage and every requirement recompute from authoritative state each frame
//! (`milestoneStage`): raising it is a build like any recipe's, so while the actor builds it
//! the card reads `building` with the build's time left and progress, and while other work holds
//! the hands with everything on hand it reads `busy`.

const std = @import("std");
const ha = @import("ha");

const comp = ha.sim.comp;
const capital = ha.sim.queries.capital;
const effects = ha.sim.queries.effects;
const holdings = ha.sim.queries.holdings;
const roster = ha.sim.roster;
const ledger = ha.sim.queries.ledger;
const query = @import("../query.zig");
const views = @import("../views.zig");
const uic = ha.ui_client;
const el = uic.elements;
const style = uic.style;
const UiCtx = uic.UiCtx;
const El = el.El;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;
const Recipe = roster.Recipe;
const Act = comp.Milestone.Act;

const row_mod = @import("./capital_row.zig");
const capital_row = row_mod.capital_row;
const capital_header = row_mod.capital_header;
const Kind = row_mod.Kind;
const cc = @import("./catalog_controls.zig");
const milestone_mod = @import("./milestone_goal.zig");
const scroll_view_mod = @import("./scroll_view.zig");
const copy = @import("./copy.zig");
const held_whole = @import("../fmt.zig").held_whole;

const Direction = uic.UiState.CatalogState.Direction;

/// The milestone card's authored copy. The requirements and stage are computed from the
/// raising recipe's gates and price and live state; only the words are the act's.
pub const MilestoneCopy = struct {
    /// The act the building ends (`comp.Milestone`).
    which: Act,
    kicker: []const u8,
    copy: []const u8,
    /// The explanation after the order it holds: the card leads with the recipe's price in
    /// words (`Hold 240 materials`, `holdSentence`) and follows it with this.
    explanation: []const u8,
    /// The explanation's lead while the build is under way (`The Shelter is going up.`); the
    /// card follows it with the price's stockpiles and goods, paid (`Materials are paid.`).
    building: []const u8,
    /// The explanation while everything is on hand and the hands are on other work.
    waiting: []const u8,
    /// The CTA once the milestone can be built (`BUILD SHELTER`).
    action: []const u8,
    /// Open (or close) the card's details this frame; null leaves the player's choice.
    expand: ?bool = null,
};

/// One act's BUILD content: which recipes are its rows, the heading's subtitle, and the
/// milestone pinned below the list (null while the act authors none).
pub const Shelf = struct {
    act: Act,
    /// Whether a recipe whose gates fail is absent rather than listed disabled: Act I lists
    /// what its gates allow (`capital.listed`).
    gates_hide: bool = false,
    subtitle: []const u8,
    milestone: ?MilestoneCopy = null,
    /// A milestone the act composes itself rather than from a building's record (Act II's
    /// Exchange, whose condition is the population). Its CTA sets `raised`.
    goal: ?milestone_mod.Goal = null,
    raised: ?*bool = null,
    /// How the act splits the table's lane (`capital_row.Widths`); the default is Act I's.
    widths: row_mod.Widths = .{},
    /// Whether buildings the agent already owns from an earlier act stay on the shelf. Anything
    /// can be built again (a second unit is stock to sell, its effect does not compound), so Act
    /// II keeps the Act I buildings the settlement carried — unless the act authors its own
    /// recipe for the same building, which then stands for it.
    carry_owned: bool = false,

    /// Whether recipe `r` is one of this shelf's rows: it raises a building (`roster.raises`)
    /// that ends no act (the milestone is the goal, not a row), and it opens in this act
    /// (`roster.act_of_recipe`). Its gates are the agent's (`onShelf`).
    pub fn holds(self: Shelf, cat: *const roster.Catalog, r: *const Recipe) bool {
        const building = roster.raises(cat, r) orelse return false;
        return building.component(comp.Milestone) == null and roster.act_of_recipe(cat, r) == self.act;
    }
};

/// This shelf's recipes. This is the **authored total** the summary reports against.
pub fn authoredTotal(cat: *const roster.Catalog, shelf: Shelf) usize {
    var n: usize = 0;
    for (cat.recipes) |*r| n += @intFromBool(shelf.holds(cat, r));
    return n;
}

/// Whether the act authors a recipe that raises the building named `name` (an earlier act's
/// recipe for it is then shadowed rather than listed twice).
fn authorsName(cat: *const roster.Catalog, shelf: Shelf, name: []const u8) bool {
    for (cat.recipes) |*r| if (shelf.holds(cat, r) and std.mem.eql(u8, roster.raises(cat, r).?.name, name)) return true;
    return false;
}

/// Whether recipe `r` is on agent `e`'s shelf: one of the act's (with `gates_hide`, one whose
/// gates pass), or — with `carry_owned` — an earlier act's whose building the agent owns and the
/// act does not shadow.
pub fn onShelf(world: *const World, e: Entity, cat: *const roster.Catalog, shelf: Shelf, r: *const Recipe) bool {
    if (shelf.holds(cat, r)) return !shelf.gates_hide or capital.listed(world, e, cat, r, shelf.act);
    const building = roster.raises(cat, r) orelse return false;
    if (!shelf.carry_owned or building.component(comp.Milestone) != null) return false;
    if (@intFromEnum(roster.act_of_recipe(cat, r)) >= @intFromEnum(shelf.act)) return false;
    return capital.buildingCount(world, e, roster.tag_of(building)) > 0 and !authorsName(cat, shelf, building.name);
}

/// The shelf's total for agent `e`: the authored recipes plus the carried ones whose building it
/// owns — the heading's count and the summary's denominator.
pub fn shelfTotal(world: *const World, e: Entity, cat: *const roster.Catalog, shelf: Shelf) usize {
    var n: usize = 0;
    for (cat.recipes) |*r| n += @intFromBool(onShelf(world, e, cat, shelf, r));
    return n;
}

/// The first of the shelf's recipes whose build order would elide in the act's COST lane, or
/// null when every one fits — what each act's own test holds its `widths` to.
pub fn costOverflow(cat: *const roster.Catalog, shelf: Shelf) ?*const Recipe {
    for (cat.recipes) |*r| {
        if (shelf.holds(cat, r) and !shelf.widths.costFits(row_mod.orderChars(r))) return r;
    }
    return null;
}

/// The sort keys, one per sortable column: STATE sorts by the row's state, COST by the order's
/// units, TIME by hours, RECIPE by name. STATE is the default (index 0), so the blank list opens
/// on what you can build now, nearest first.
pub const Sort = enum(usize) { state = 0, inputs = 1, time = 2, name = 3 };
const sort_count = @typeInfo(Sort).@"enum".field_names.len;

/// How near a state is to "build it now" — the STATE sort's groups, highest first when
/// descending: ready, then in reach (ordered by reach inside the group), owned, blocked on a
/// prerequisite, and locked behind conditions. A build in progress is pinned
/// above every group regardless.
fn stateRank(kind: Kind) u8 {
    return switch (kind) {
        .building => 6,
        .ready => 5,
        .busy => 4,
        .reach => 3,
        .owned => 2,
        .blocked => 1,
        .locked => 0,
    };
}

/// The direction a column sorts in when first clicked: nearest first for STATE, otherwise
/// cheapest/quickest/A–Z.
fn naturalDir(s: Sort) Direction {
    return if (s == .state) .descending else .ascending;
}

/// One classified recipe for this frame: what raising its building answers (`views.build`,
/// `capital.Quote`: the recipe, the building, the price at the run's difficulty, the units held,
/// the standing and the reach), its display `kind`, the inputs/hours it sorts by, and the words it
/// answers `query` fields with. Everything is a record string or a live number — no allocation.
pub const Entry = struct {
    q: capital.Quote,
    kind: Kind,
    inputs: f32,
    hours: f32,
    name: []const u8,
    type_word: []const u8,
    state_word: []const u8,
    /// The stockpiles and goods the build spends, and the building's line, space-separated, for
    /// `in:`/`out:`.
    in_buf: [64]u8 = undefined,
    in_len: usize = 0,
    out_buf: [64]u8 = undefined,
    out_len: usize = 0,
};

/// The row-facing `query` contract: `type`/`state`/`in`/`out` fields (and `is:` folds over
/// state and type), free text over the name, and the `state:in-reach` fact.
const RecipeRow = struct {
    e: *const Entry,
    pub fn text(self: RecipeRow, f: query.Field) []const u8 {
        return switch (f) {
            .type => self.e.type_word,
            .state => self.e.state_word,
            .in => self.e.in_buf[0..self.e.in_len],
            .out => self.e.out_buf[0..self.e.out_len],
            else => "",
        };
    }
    pub fn haystack(self: RecipeRow) []const u8 {
        return self.e.name;
    }
    pub fn inReach(self: RecipeRow) bool {
        return self.e.kind == .ready or self.e.q.reach >= 0.5;
    }
};

/// The state word a recipe answers `state:` / `is:` with — the same word the row's color says.
fn stateWord(kind: Kind) []const u8 {
    return switch (kind) {
        .ready => "ready",
        .busy => "busy",
        .reach => "reach",
        .building => "building",
        .blocked => "blocked",
        .locked => "locked",
        .owned => "owned",
    };
}

/// What a build spends, space-separated into `out`: each stockpile by its field and the word the
/// player reads where they differ (`biomass materials`), then each good by its name; returns the
/// length written.
fn joinPrice(out: []u8, price: *const roster.Cost) usize {
    var w = std.Io.Writer.fixed(out);
    inline for (copy.cost_stockpiles) |field| {
        if (@field(price, field) > 0) {
            joinWord(&w, field) catch return w.buffered().len;
            const word = copy.stockpile(field).word;
            if (!std.mem.eql(u8, word, field)) joinWord(&w, word) catch return w.buffered().len;
        }
    }
    for (price.items) |it| joinWord(&w, it.name) catch break;
    return w.buffered().len;
}

fn joinWord(w: *std.Io.Writer, word: []const u8) !void {
    if (w.buffered().len > 0) try w.writeByte(' ');
    try w.writeAll(word);
}

/// The units a build spends, its stockpiles and its goods, for the COST sort.
fn orderTotal(price: *const roster.Cost) f32 {
    var n: f32 = 0;
    inline for (copy.cost_stockpiles) |field| n += @field(price, field);
    for (price.items) |it| n += it.n;
    return n;
}

fn kindOf(q: capital.Quote, building: bool) Kind {
    if (building) return .building;
    if (q.count > 0) return .owned;
    return switch (q.standing) {
        .needs => .blocked,
        .ready => .ready,
        // Hands taken by other work: `busy` when the order is otherwise on hand, so the row
        // says what actually stands in the way instead of a full reach meter.
        .busy => if (q.reach >= 1) .busy else .reach,
        .energy, .short => .reach,
    };
}

/// Classify the shelf for agent `e` and keep the rows `query_text` admits, into `buf`, each
/// answered at difficulty `d` (the run's, `Sim.difficulty`) as `capital.quote` answers. Pure over
/// world and catalog, so it is unit-testable. A build in progress is never filtered away.
pub fn collect(world: *const World, e: Entity, cat: *const roster.Catalog, d: ha.sim.res.Difficulty, shelf: Shelf, query_text: []const u8, buf: []Entry) []Entry {
    const q = query.parse(query_text);
    const blank = query_text.len == 0;
    const busy = world.get(e, comp.Busy);
    var n: usize = 0;
    for (cat.recipes) |*r| {
        if (!onShelf(world, e, cat, shelf, r)) continue;
        if (n == buf.len) break;
        const quote = capital.quote(world, e, cat, d, r) orelse continue;
        const kind = kindOf(quote, busy != null and busy.?.isBuild(r.id));
        var ent = Entry{
            .q = quote,
            .kind = kind,
            .inputs = orderTotal(&quote.price),
            .hours = quote.price.hours,
            .name = r.name,
            .type_word = row_mod.recipeType(cat, quote.building),
            .state_word = stateWord(kind),
        };
        ent.in_len = joinPrice(&ent.in_buf, &quote.price);
        // A build yields one of its building; `out:` reads the building's line.
        const line = quote.building.copy orelse "";
        const n_copy = @min(line.len, ent.out_buf.len);
        @memcpy(ent.out_buf[0..n_copy], line[0..n_copy]);
        ent.out_len = n_copy;
        // The blank view is the complete shelf and a query only narrows it.
        if (kind == .building or blank or query.matches(&q, RecipeRow{ .e = &ent })) {
            buf[n] = ent;
            n += 1;
        }
    }
    return buf[0..n];
}

/// Order the rows by `sort`/`dir` (never `none` here), the build in progress pinned on top
/// under every key and direction, equal keys broken by name.
pub fn sortEntries(entries: []Entry, sort: Sort, dir: Direction) void {
    const Ctx = struct { sort: Sort, dir: Direction };
    const Cmp = struct {
        fn less(c: Ctx, a: Entry, b: Entry) bool {
            if ((a.kind == .building) != (b.kind == .building)) return a.kind == .building;
            var pl = false; // primary-less (ascending semantics; `lessThan` applies the direction)
            var pe = true; // primary-equal
            switch (c.sort) {
                .state => {
                    // The state groups first; within the in-reach group, nearest first.
                    const ra = stateRank(a.kind);
                    const rb = stateRank(b.kind);
                    if (ra != rb) {
                        pl = ra < rb;
                        pe = false;
                    } else if (a.kind == .reach) {
                        pl = a.q.reach < b.q.reach;
                        pe = a.q.reach == b.q.reach;
                    }
                },
                .inputs => {
                    pl = a.inputs < b.inputs;
                    pe = a.inputs == b.inputs;
                },
                .time => {
                    pl = a.hours < b.hours;
                    pe = a.hours == b.hours;
                },
                .name => {}, // name is the tie-break itself
            }
            return cc.lessThan(c.dir, pl, pe, a.name, b.name);
        }
    };
    std.sort.insertion(Entry, entries, Ctx{ .sort = sort, .dir = dir }, Cmp.less);
}

/// Build the list. `catalog_state` and `search_owner` are the catalog state and the node holding the
/// search editor when the caller owns them (an always-built owner, so a hidden BUILD tab
/// keeps its query and sort); null lets the controls keep their own. `scroll` is the rows'
/// scroll offset on the same terms. `set` is the table's tracks for `shelf.widths` at this
/// width (`capital_row.tableTracks`). The list fills its parent's width and remaining height;
/// the table (header and rows) spans it less the scroll gutter.
pub fn build_list(parent: El, world: *const World, e: Entity, id: []const u8, shelf: Shelf, set: *uic.TrackSet, catalog_state: ?*uic.UiState.CatalogState, search_owner: ?El, scroll: ?*uic.UiState.ScrollState) !El {
    const ctx = parent.ctx;
    const cat = &ctx.res.game.catalog;

    // The header and the rows (in the scroll view's content) share one set of column tracks;
    // the list is their common ancestor.
    const outer = try parent.box(id, .{
        .w = .{ .pct_of_parent = 1.0 }, .h = @import("./terminal.zig").grow_h(ctx),
        .flow = .{ .dir = .column }, .gap = 6, .tracks = set,
    }, .{});

    // --- the controls bar: search only; the table's column headers sort -------------------
    const controls = try cc.catalog_controls(outer, "build_ctl", cc.recipes_placeholder, catalog_state, search_owner);
    const blank = controls.query_text.len == 0;

    const buf = try ctx.arena.alloc(Entry, cat.recipes.len);
    const entries = collect(world, e, cat, ctx.res.game.sim.difficulty, shelf, controls.query_text, buf);

    // --- summary + aligned, sortable table header ------------------------------------------
    // Built before sorting so a header click re-sorts this same frame.
    var sbuf: [40]u8 = undefined;
    const summary = std.mem.print(&sbuf, "{d} of {d} recipes shown", .{ entries.len, shelfTotal(world, e, cat, shelf) }) catch "?";
    try outer.label("summary", summary, .{ style.small, style.muted });

    // `CatalogState` opens with sort 0 (state) and dir `none`; `none` reads as the sort's
    // natural direction, so the blank list opens on STATE ↓ (nearest first).
    const st = controls.state;
    if (st.sort >= sort_count) st.sort = 0;
    const cur_sort: Sort = @fromBackingInt(@intCast(st.sort));
    const cur_dir: Direction = if (st.dir != .none) st.dir else naturalDir(cur_sort);
    // The column header stays put above the scrolling rows.
    const header = try capital_header(outer, "header", set, .{
        .keys = .{ @backingInt(Sort.name), @backingInt(Sort.inputs), @backingInt(Sort.time), null, @backingInt(Sort.state), null },
        .active = st.sort,
        .dir = if (cur_dir == .descending) .descending else .ascending,
    });
    var eff_sort = cur_sort;
    var eff_dir = cur_dir;
    if (header.clicked) |k| {
        const next = cc.nextSort(st.sort, cur_dir, k, naturalDir(@fromBackingInt(@intCast(k))));
        st.sort = next.sort;
        st.dir = next.dir;
        eff_sort = @fromBackingInt(@intCast(next.sort));
        eff_dir = next.dir;
    }
    sortEntries(entries, eff_sort, eff_dir);

    // --- the rows: the only part that scrolls ----------------------------------------------
    // The view takes what the controls, summary, header and milestone leave. It spans the
    // list less the gutter it keeps for its track, so it never covers a lane, appears only on
    // overflow, and never narrows the rows when it does; the rows span the view.
    const view = try outer.box("rows_view", .{ .w = .{ .pct_of_parent = 1.0 }, .h = @import("./terminal.zig").grow_h(ctx) }, .{});
    const sv = try scroll_view_mod.scroll_view(view, "scroll", .{
        .gutter = row_mod.scroll_gutter,
        .height = 0,
        .framed = false,
        .gap = 0,
        .name = "Buildable recipes; scroll for more",
    }, scroll);
    const rows = sv.content;

    if (entries.len == 0) {
        const msg = if (blank) "Nothing is within reach yet. Gather " ++ comptime copy.stockpile("biomass").word ++ "." else "No recipe matches your search.";
        try rows.label("empty", msg, .{ style.body, style.faint });
    }

    // The pace the body works at, worked out once for every row.
    const pace: f32 = if (views.outlook(world, &ctx.res.game, e)) |o| o.pace else 1;
    for (entries) |ent| {
        // Keyed by the recipe's id, not its sorted position, so a row's focus and state follow
        // the recipe through a re-sort or a filter change.
        const r = try capital_row(rows, world, e, set, ent.q, pace, ent.kind);
        // A ready/owned click writes `BeginBuild`; the cancel corner writes `CancelBuild`, the
        // refund path. The lifecycle is the simulation's.
        if (r.clicked_build) _ = ctx.res.game.events.writer(ha.sim.events.BeginBuild).push(.{ .agent = e, .recipe = roster.id_of(ent.q.recipe) });
        if (r.clicked_cancel) _ = ctx.res.game.events.writer(ha.sim.events.CancelBuild).push(.{ .agent = e });
    }

    // --- the milestone, pinned below and outside the filter ------------------------------
    if (shelf.milestone) |m| try milestone_goal(outer, world, e, "goal", m);
    if (shelf.goal) |g| {
        const m = try milestone_mod.milestone_goal(outer, "goal", g);
        if (m.clicked) if (shelf.raised) |r| {
            r.* = true;
        };
    }
    return outer;
}

/// The building that ends act `act` (`comp.Milestone`), or null when the catalog has none.
fn milestoneOf(cat: *const roster.Catalog, act: Act) ?*const roster.GoodDef {
    for (cat.goods) |*g| if (g.component(comp.Milestone)) |m| if (m.v == act) return g;
    return null;
}

/// The building that ends the act as a `milestone_goal` — outside the recipe filtering/sorting
/// because it is the act's ending, not an item in it. Its stage and requirements recompute live
/// from what raising it answers (`views.build`): the raising recipe's gates, then each line of its
/// price; `words` is the act's copy.
pub fn milestone_goal(parent: El, world: *const World, e: Entity, id: []const u8, words: MilestoneCopy) !void {
    const ctx = parent.ctx;
    const cat = &ctx.res.game.catalog;
    if (capital.ownsMilestone(world, e, cat, words.which)) return; // owning it raises the curtain — the act is over
    const def = milestoneOf(cat, words.which) orelse return;
    const recipe = roster.raised_by(cat, def.name) orelse return;
    const quote = views.build(world, &ctx.res.game, e, recipe) orelse return;
    const price = &quote.price;
    const vigor = world.get(e, comp.Vigor).?;

    // The stage from authoritative state: the quote's standing, whether the work in progress is
    // this build, and whether the order and energy are on hand — the reads the quote makes
    // after its `busy` check, which a `busy` standing does not report.
    const busy = world.get(e, comp.Busy);
    const raising: ?*const comp.Busy = if (busy) |b| (if (b.isBuild(recipe.id)) b else null) else null;
    const on_hand = price.energy < vigor.v and ledger.affords(world, e, cat, price, 1);
    const state = milestoneStage(quote.standing, raising != null, on_hand);
    // While it is going up every requirement reads met and the order reads paid: the build
    // read its conditions at begin and paid its order then.
    const settled = state == .building;

    // The pace the body works at: the days a build takes and has left are its hours at it.
    const pace: f32 = (if (views.outlook(world, &ctx.res.game, e)) |o| o.pace else 1);
    var cbuf: [64]u8 = undefined;
    const cost_txt = costText(&cbuf, price, pace);

    // The compact bar and expanded requirement row read the same authoritative checks. Values
    // are separate strings so the shared card can color each met/unmet output. A held amount
    // prints floored to a whole (`held_whole`), so a counter never reads its target before the
    // real comparison is met.
    const max_gates = 4;
    const max_items = 4;
    const max_lines = copy.cost_stockpiles.len + max_items;
    var compact_buf: [48]u8 = undefined;
    var gate_labels: [max_gates][24]u8 = undefined;
    var line_labels: [max_lines][24]u8 = undefined;
    var line_values: [max_lines][24]u8 = undefined;
    var requirements: [max_gates + max_lines]milestone_mod.Requirement = undefined;
    var nreq: usize = 0;
    // Each entry of the recipe's `all` gate, a good or building owned or a verb held, or still
    // needed (`effects.gatePasses`).
    var gates_unmet: u32 = 0;
    const tally = holdings.tally(world, e);
    const gates: []const []const u8 = if (recipe.gates) |g| g.all else &.{};
    for (gates[0..@min(gates.len, max_gates)], 0..) |gid, i| {
        const name = if (roster.find_recipe(cat, gid)) |r| r.name else gid;
        const met = if (tally) |*h| effects.gatePasses(cat, h, gid) else false;
        gates_unmet += @intFromBool(!met);
        const label = std.ascii.upperString(&gate_labels[i], name[0..@min(name.len, gate_labels[i].len)]);
        requirements[nreq] = .{ .label = label, .value = if (met) "owned" else "needed", .met = settled or met };
        nreq += 1;
    }
    // Each line of the price: a stockpile (the total of the goods that count toward it,
    // `holdings.total`), then a good. The bar reads the first.
    var compact: []const u8 = "";
    var li: usize = 0;
    inline for (copy.cost_stockpiles) |field| {
        const n = @field(price, field);
        if (n > 0) {
            const have = holdings.total(world, e, @field(comp, ha.sim.kernel.text.pascal(field)));
            const word = copy.stockpile(field).word;
            requirements[nreq] = priceLine(&line_labels[li], &line_values[li], word, have, n, settled);
            if (li == 0) compact = std.mem.print(&compact_buf, "{s} {d}/{d:.0}", .{ word, held_whole(have), n }) catch word;
            nreq += 1;
            li += 1;
        }
    }
    for (price.items[0..@min(price.items.len, max_items)]) |it| {
        const have: f32 = if (std.meta.stringToEnum(ha.sim.ecs.Tag, it.name)) |t| holdings.amount(world, e, t) else 0;
        requirements[nreq] = priceLine(&line_labels[li], &line_values[li], it.name, have, it.n, settled);
        if (li == 0) compact = std.mem.print(&compact_buf, "{s} {d}/{d:.0}", .{ it.name, held_whole(have), it.n }) catch it.name;
        nreq += 1;
        li += 1;
    }
    // Raising, the bar reads the build's progress and time left, as the activity strip does.
    const spd = ctx.res.game.config.secs_per_day;
    const progress: ?f32 = if (raising) |b| (if (b.total > 0) 1.0 - b.remaining / b.total else 1.0) else null;
    if (progress) |p| compact = std.mem.print(&compact_buf, "{d:.0}%", .{std.math.clamp(p, 0, 1) * 100}) catch "";
    // Locked names the first entry its gate still needs (`needs a RopeBag`), else counts the
    // gate entries still unmet (`locked · 1 condition`), as the Exchange card does.
    var ready_buf: [64]u8 = undefined;
    const gate = if (quote.standing == .needs) capital.firstUnmetGate(world, e, cat, recipe) else null;
    const readiness = switch (state) {
        .locked => if (gate) |gid| needsPhrase(&ready_buf, cat, gid) else std.mem.print(&ready_buf, "locked \u{00B7} {d} condition{s}", .{ gates_unmet, if (gates_unmet == 1) "" else "s" }) catch "locked",
        .unfunded => "inputs short",
        .busy => "hands busy",
        .ready => "ready to build",
        .building => std.mem.print(&ready_buf, "building \u{00B7} {d:.1}d left", .{raising.?.remaining / spd / pace}) catch "building",
        .done => unreachable,
    };
    // The CTA names the state it waits on (the Exchange card's `LOCKED`), then the act's verb;
    // a raise under way shows the activity strip's building glyph.
    const action = switch (state) {
        .locked => "LOCKED",
        .unfunded => "NEEDS INPUTS",
        .busy => "HANDS BUSY",
        .ready => words.action,
        .building => "\u{25A0} BUILDING",
        .done => unreachable,
    };
    var explain_buf: [160]u8 = undefined;
    const explanation = switch (state) {
        .busy => words.waiting,
        .building => paidSentence(&explain_buf, words.building, price),
        else => holdSentence(&explain_buf, price, words.explanation),
    };

    const m = try milestone_mod.milestone_goal(parent, id, .{
        .state = state,
        .title = def.name,
        .summary = compact,
        .readiness = readiness,
        .kicker = words.kicker,
        .cost = cost_txt,
        .copy = words.copy,
        .requirements = requirements[0..nreq],
        .explanation = explanation,
        .action = action,
        .progress = progress,
        .expand = words.expand,
    });
    // Raising the milestone is the same begin lifecycle; the transition itself happens when
    // the build completes in the simulation (no UI-local shortcut).
    if (m.clicked) _ = ctx.res.game.events.writer(ha.sim.events.BeginBuild).push(.{ .agent = e, .recipe = roster.id_of(recipe) });
}

/// One price line of the milestone card: its `word` upper-cased, and `have/n`, or `n paid` once
/// `settled`.
fn priceLine(label_buf: *[24]u8, value_buf: *[24]u8, word: []const u8, have: f32, n: f32, settled: bool) milestone_mod.Requirement {
    const label = std.ascii.upperString(label_buf, word[0..@min(word.len, label_buf.len)]);
    const value = if (settled)
        std.mem.print(value_buf, "{d:.0} paid", .{n}) catch "?"
    else
        std.mem.print(value_buf, "{d}/{d:.0}", .{ held_whole(have), n }) catch "?";
    return .{ .label = label, .value = value, .met = settled or have >= n };
}

/// The milestone card's stage from the build quote's `standing`, whether the actor's work
/// in progress is this build (`raising`), and whether the order and energy are on hand.
/// A raise under way is `building` whatever the standing reads: the build read its conditions
/// at begin and does not again, so a body that dips mid-build does not lock the card. Past the
/// locked standings, a `busy` standing (checked before energy and the order) is `busy` with
/// everything on hand and `unfunded` with something short.
pub fn milestoneStage(standing: capital.Standing, raising: bool, on_hand: bool) milestone_mod.Stage {
    if (raising) return .building;
    return switch (standing) {
        .needs => .locked,
        .busy => if (on_hand) .busy else .unfunded,
        .energy, .short => .unfunded,
        .ready => .ready,
    };
}

/// The milestone's cost line, `240ma 8e · 6.0d`: the order of `price` in its letters (a good by
/// its name), the energy, and the days its hours take at `pace`.
pub fn costText(buf: []u8, price: *const roster.Cost, pace: f32) []const u8 {
    var cw = std.Io.Writer.fixed(buf);
    inline for (copy.cost_stockpiles) |field| {
        const n = @field(price, field);
        if (n > 0) cw.print("{d:.0}{s} ", .{ n, copy.stockpile(field).letter }) catch {};
    }
    for (price.items) |it| cw.print("{d:.0} {s} ", .{ it.n, it.name }) catch {};
    cw.print("{d:.0}e \u{00B7} {d:.1}d", .{ price.energy, price.hours / 24.0 / pace }) catch {};
    return cw.buffered();
}

/// The order of `price` in words, its amounts beside them: each stockpile it spends
/// (`240 materials`), then each good (`2 Corn`). Returns how many it wrote into `out`.
fn orderWords(price: *const roster.Cost, out: [][]const u8, amounts: []f32) usize {
    var n: usize = 0;
    inline for (copy.cost_stockpiles) |field| {
        const amount = @field(price, field);
        if (amount > 0 and n < out.len) {
            out[n] = copy.stockpile(field).word;
            amounts[n] = amount;
            n += 1;
        }
    }
    for (price.items) |it| if (n < out.len) {
        out[n] = it.name;
        amounts[n] = it.n;
        n += 1;
    };
    return n;
}

/// `Hold 240 materials with a settled body…` — the order of `price` in words, each with its
/// amount, joined, then `rest`; the numbers are the price's, so the sentence cannot drift from
/// the price.
pub fn holdSentence(buf: []u8, price: *const roster.Cost, rest: []const u8) []const u8 {
    var words: [16][]const u8 = undefined;
    var amounts: [16]f32 = undefined;
    const n = orderWords(price, &words, &amounts);
    var w = std.Io.Writer.fixed(buf);
    w.writeAll("Hold") catch return rest;
    for (words[0..n], amounts[0..n], 0..) |word, amount, i| {
        const sep = if (i == 0) " " else if (i + 1 == n) " and " else ", ";
        w.print("{s}{d:.0} {s}", .{ sep, amount, word }) catch return rest;
    }
    if (rest.len > 0) w.print(" {s}", .{rest}) catch return rest;
    return w.buffered();
}

/// `The Shelter is going up. Materials are paid.` — `lead`, then the order of `price` in words,
/// joined and capitalised, paid.
fn paidSentence(buf: []u8, lead: []const u8, price: *const roster.Cost) []const u8 {
    var words: [16][]const u8 = undefined;
    var amounts: [16]f32 = undefined;
    const n = orderWords(price, &words, &amounts);
    if (n == 0) return lead;
    var w = std.Io.Writer.fixed(buf);
    w.print("{s} ", .{lead}) catch return lead;
    for (words[0..n], 0..) |word, i| {
        const sep = if (i == 0) "" else if (i + 1 == n) " and " else ", ";
        w.writeAll(sep) catch return lead;
        if (i == 0 and word.len > 0) {
            w.writeByte(std.ascii.toUpper(word[0])) catch return lead;
            w.writeAll(word[1..]) catch return lead;
        } else w.writeAll(word) catch return lead;
    }
    w.writeAll(" are paid.") catch return lead;
    return w.buffered();
}

/// `needs a RopeBag` — the gate entry `id` a milestone still waits on, in a sentence: a good or
/// a building by its tag as written, with its article, a verb by its name.
fn needsPhrase(buf: []u8, cat: *const roster.Catalog, id: []const u8) []const u8 {
    if (roster.find_good_named(cat, id)) |g| {
        const article = if (g.name.len > 0 and std.mem.indexOfScalar(u8, "aeiouAEIOU", g.name[0]) != null) "an" else "a";
        return std.mem.print(buf, "needs {s} {s}", .{ article, g.name }) catch "locked";
    }
    const name = if (roster.find_recipe(cat, id)) |r| r.name else id;
    return std.mem.print(buf, "needs {s}", .{name}) catch "locked";
}

// ============================ Tests =====================================================

const testing = std.testing;
const stacks_sys = ha.sim.systems.stacks;

const act_one_test = Shelf{ .act = .act_one, .gates_hide = true, .subtitle = "" };

test "the milestone card names the good its gate still needs" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("needs a RopeBag", needsPhrase(&buf, &cat, "RopeBag"));
    try testing.expectEqualStrings("needs an IronOre", needsPhrase(&buf, &cat, "IronOre"));
    try testing.expectEqualStrings("needs Split wood", needsPhrase(&buf, &cat, "chop_wood"));
}

test "the milestone stage maps every standing, the raise under way and what is on hand" {
    const S = capital.Standing;
    const L = milestone_mod.Stage;
    const Row = struct { S, L, L };
    // standing, then the card with the inputs on hand and with something short, hands not on
    // this build.
    const want = [_]Row{
        .{ .ready, .ready, .ready },
        .{ .needs, .locked, .locked },
        .{ .busy, .busy, .unfunded },
        .{ .energy, .unfunded, .unfunded },
        .{ .short, .unfunded, .unfunded },
    };
    try testing.expectEqual(std.enums.values(S).len, want.len);
    for (want) |w| {
        try testing.expectEqual(w[1], milestoneStage(w[0], false, true));
        try testing.expectEqual(w[2], milestoneStage(w[0], false, false));
        // The raise under way is building whatever the quote reads.
        try testing.expectEqual(L.building, milestoneStage(w[0], true, true));
        try testing.expectEqual(L.building, milestoneStage(w[0], true, false));
    }
}

test "a raise under way names the price's stockpiles and goods paid" {
    var buf: [160]u8 = undefined;
    const shelter: roster.Cost = .{ .energy = 8, .hours = 144, .biomass = 120 };
    try testing.expectEqualStrings("The Shelter is going up. Materials are paid.", paidSentence(&buf, "The Shelter is going up.", &shelter));
    const two: roster.Cost = .{ .energy = 8, .hours = 1, .food = 2, .biomass = 80 };
    try testing.expectEqualStrings("The Cellar is going up. Food and materials are paid.", paidSentence(&buf, "The Cellar is going up.", &two));
    const with_goods: roster.Cost = .{ .energy = 8, .hours = 1, .biomass = 80, .items = &.{.{ .name = "Rope", .n = 2 }} };
    try testing.expectEqualStrings("The Cellar is going up. Materials and Rope are paid.", paidSentence(&buf, "The Cellar is going up.", &with_goods));
}

test "the explanation holds the price's order, then the authored rest" {
    var buf: [160]u8 = undefined;
    const shelter: roster.Cost = .{ .energy = 8, .hours = 144, .biomass = 240 };
    try testing.expectEqualStrings("Hold 240 materials with a settled body.", holdSentence(&buf, &shelter, "with a settled body."));
    const two: roster.Cost = .{ .energy = 8, .hours = 1, .food = 2, .biomass = 80 };
    try testing.expectEqualStrings("Hold 2 food and 80 materials now.", holdSentence(&buf, &two, "now."));
    try testing.expectEqualStrings("240ma 8e \u{00B7} 6.0d", costText(&buf, &shelter, 1));
    const with_goods: roster.Cost = .{ .energy = 8, .hours = 24, .biomass = 10, .items = &.{.{ .name = "Rope", .n = 2 }} };
    try testing.expectEqualStrings("Hold 10 materials and 2 Rope now.", holdSentence(&buf, &with_goods, "now."));
    try testing.expectEqualStrings("10ma 2 Rope 8e \u{00B7} 1.0d", costText(&buf, &with_goods, 1));
}

test "the shipped Shelter's explanation reads its recipe's order" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const rec = roster.find_recipe(&cat, "make_shelter").?;
    var buf: [160]u8 = undefined;
    var want: [32]u8 = undefined;
    const lead = try std.fmt.bufPrint(&want, "Hold {d:.0} materials ", .{rec.cost.biomass});
    const rest = @import("./act_one_surface.zig").build_shelf.milestone.?.explanation;
    const got = holdSentence(&buf, &rec.cost, rest);
    try testing.expect(std.mem.startsWith(u8, got, lead));
    try testing.expect(std.mem.endsWith(u8, got, rest));
}

test "the authored total counts the act's recipes that raise a building, never the milestone's" {
    var cat = try roster.load(testing.allocator, .{
        .goods =
        \\.{
        \\    .{ .name = "FishingRod", .attr = .{ .good = true }, .effects = null, .copy = null },
        \\    .{ .name = "Shelter", .attr = .{ .building = true, .milestone = .act_one }, .effects = null, .copy = null },
        \\    .{ .name = "Firepit", .attr = .{ .building = true }, .effects = null, .copy = null },
        \\    .{ .name = "Kiln", .attr = .{ .building = true }, .effects = null, .copy = null },
        \\}
        ,
        .recipes =
        \\.{
        \\    .{ .id = "forage", .name = "Forage", .cost = .{ .energy = 1.0, .hours = 1.0 }, .gates = null, .output = .{} },
        \\    .{ .id = "make_rod", .name = "Make rod", .cost = .{}, .gates = null, .output = .{ .items = .{.{ .name = "FishingRod", .draw = .{ .fixed = 1 } }} } },
        \\    .{ .id = "make_shelter", .name = "Build shelter", .cost = .{}, .gates = null, .output = .{ .items = .{.{ .name = "Shelter", .draw = .{ .fixed = 1 } }} } },
        \\    .{ .id = "make_firepit", .name = "Build firepit", .cost = .{}, .gates = null, .output = .{ .items = .{.{ .name = "Firepit", .draw = .{ .fixed = 1 } }} } },
        \\    .{ .id = "make_kiln", .name = "Build kiln", .cost = .{}, .gates = .{ .all = .{"Shelter"} }, .output = .{ .items = .{.{ .name = "Kiln", .draw = .{ .fixed = 1 } }} } },
        \\}
        ,
    }, null);
    defer cat.deinit();
    try testing.expectEqual(@as(usize, 1), authoredTotal(&cat, act_one_test)); // the firepit
    try testing.expectEqual(@as(usize, 1), authoredTotal(&cat, .{ .act = .act_two, .subtitle = "" })); // the kiln, past the shelter
}

/// A body with `biomass` materials in wood, its stockpile's goods.
fn actor(w: *World, cat: *const roster.Catalog, biomass: f32) Entity {
    const e = w.spawn(.{ comp.Vigor{}, comp.Metabolism{}, comp.Holdings{} });
    stacks_sys.set(w, cat, e, .Wood, biomass / roster.find_good(cat, ha.sim.tag.Wood).?.component(comp.Biomass).?.v);
    return e;
}

test "sortEntries: STATE groups by state (ready, reach, owned, blocked) in either direction" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat, 14);
    // Own the snares, and list the gated buildings too, so the shelf carries owned rows beside
    // ready, in-reach and gated ones: the STATE sort must group them, not interleave by reach.
    stacks_sys.set(&w, &cat, e, .WireSnares, 1);
    const every = Shelf{ .act = .act_one, .subtitle = "" };
    const buf = try testing.allocator.alloc(Entry, cat.recipes.len);
    defer testing.allocator.free(buf);
    const list = collect(&w, e, &cat, .temperate, every, "", buf);

    var seen: [7]bool = @splat(false);
    for (list) |ent| seen[stateRank(ent.kind)] = true;
    try testing.expect(seen[stateRank(.owned)] and seen[stateRank(.blocked)]);
    try testing.expect(seen[stateRank(.ready)] or seen[stateRank(.reach)]);

    sortEntries(list, .state, .descending);
    for (list[1..], 0..) |ent, i| {
        const prev = list[i];
        try testing.expect(stateRank(ent.kind) <= stateRank(prev.kind));
        // Inside the in-reach group, nearest first.
        if (ent.kind == .reach and prev.kind == .reach) try testing.expect(ent.q.reach <= prev.q.reach);
    }
    try testing.expect(list[0].kind != .owned and list[0].kind != .blocked);

    sortEntries(list, .state, .ascending);
    for (list[1..], 0..) |ent, i| try testing.expect(stateRank(ent.kind) >= stateRank(list[i].kind));
}

test "sortEntries: name ascending is A–Z" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat, 10);
    const buf = try testing.allocator.alloc(Entry, cat.recipes.len);
    defer testing.allocator.free(buf);
    const list = collect(&w, e, &cat, .temperate, Shelf{ .act = .act_one, .subtitle = "" }, "", buf);
    sortEntries(list, .name, .ascending);
    for (list[1..], 0..) |ent, i| try testing.expect(std.ascii.lessThanIgnoreCase(list[i].name, ent.name) or std.ascii.eqlIgnoreCase(list[i].name, ent.name));
}

test "Act I: the shelf lists the recipes whose gates pass; a gated one appears with the good before it" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat, 0);
    const buf = try testing.allocator.alloc(Entry, cat.recipes.len);
    defer testing.allocator.free(buf);
    // A fresh body: the recipes without a gate; the root cellar, which gates on the shovel, is
    // absent.
    const fresh = collect(&w, e, &cat, .temperate, act_one_test, "", buf);
    try testing.expectEqual(shelfTotal(&w, e, &cat, act_one_test), fresh.len);
    const cellar = roster.find_recipe(&cat, "make_root_cellar").?;
    try testing.expect(!onShelf(&w, e, &cat, act_one_test, cellar));
    for (fresh) |ent| try testing.expect(roster.raises(&cat, ent.q.recipe) != null); // every row raises a building

    // Hold a shovel: the cellar is listed (short, so dimmed), and the shelf grows by one.
    stacks_sys.set(&w, &cat, e, .Shovel, 1);
    try testing.expect(onShelf(&w, e, &cat, act_one_test, cellar));
    const after = collect(&w, e, &cat, .temperate, act_one_test, "", buf);
    try testing.expectEqual(fresh.len + 1, after.len);
    var kind: ?Kind = null;
    for (after) |ent| if (ent.q.recipe == cellar) {
        kind = ent.kind;
    };
    try testing.expectEqual(@as(?Kind, .reach), kind);
}

test "a build's in: reads its stockpiles by field and word, and out: its building's line" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = actor(&w, &cat, 0);
    const buf = try testing.allocator.alloc(Entry, cat.recipes.len);
    defer testing.allocator.free(buf);
    const every = Shelf{ .act = .act_one, .subtitle = "" };
    const all = collect(&w, e, &cat, .temperate, every, "", buf).len;
    const mats = collect(&w, e, &cat, .temperate, every, "in:materials", buf).len;
    try testing.expect(mats > 0 and mats == collect(&w, e, &cat, .temperate, every, "in:biomass", buf).len and mats <= all);
    const cellar = collect(&w, e, &cat, .temperate, every, "out:\"twice as long\"", buf);
    try testing.expectEqual(@as(usize, 1), cellar.len);
    try testing.expectEqualStrings("make_root_cellar", cellar[0].q.recipe.id);
}
