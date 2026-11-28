//! `build_list` — the BUILD pane's searched, sorted recipe table over the **live catalog**,
//! shared by every act. Only the content differs between acts (`Shelf`: which records are
//! recipes, the subtitle, the milestone card's copy); the behavior is one.
//!
//! It is built from the shared catalog surface: a `catalog_controls` search field and a
//! count-only summary driving `capital_row`s filtered by the one `query` parser. The axis
//! belongs to the player: type to search, or click a column header (RECIPE, COST, TIME, STATE)
//! to sort on it — again to flip the direction — with the arrow on the column in force.
//!
//! **What the list shows.** With no query the list shows the act's complete shelf, including
//! owned and unaffordable rows, which stay visible and disabled instead of disappearing. A shelf
//! with `gates_hide` (Act I's) lists a recipe only while every gate of its `requires` passes
//! (`capital.listed`), so a recipe whose gate fails is absent; without it (Act II's), gated and
//! research-gated rows are listed disabled. Search only narrows that shelf. A **build in progress is
//! always visible and pinned to the top** (you need the way out). The summary reports the
//! shelf's authored total; the milestone remains outside it because it is the act goal rather
//! than an ordinary recipe.
//!
//! **Build lifecycle:** starting a ready/owned row writes `BeginBuild`, which the build handler
//! pays through `capital.begin`; the live `Busy` row renders its own progress/time and a cancel
//! corner that writes `CancelBuild` (`capital.cancel_build`, the refund path); completion is the
//! simulation's — no UI-local timers.
//!
//! **Milestone:** the act's milestone good is not a row. It is a `milestone_goal` pinned
//! below the list, **outside** the filter/sort, because it is how the act ends rather than an
//! item in it. Its lifecycle and every requirement recompute from authoritative state each frame
//! (`milestoneLifecycle`): raising it is a build like any recipe's, so while the actor builds it
//! the card reads `building` with the build's time left and progress, and while other work holds
//! the hands with everything on hand it reads `busy`.

const std = @import("std");
const ha = @import("ha");

const comp = ha.sim.comp;
const capital = ha.sim.rules.capital;
const roster = ha.sim.data.roster;
const ledger = ha.sim.rules.ledger;
const query = @import("../query.zig");
const uic = ha.ui_client;
const el = uic.elements;
const style = uic.style;
const UiCtx = uic.UiCtx;
const El = el.El;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;

const row_mod = @import("./capital_row.zig");
const capital_row = row_mod.capital_row;
const capital_header = row_mod.capital_header;
const Kind = row_mod.Kind;
const cc = @import("./catalog_controls.zig");
const milestone_mod = @import("./milestone_goal.zig");
const scroll_view_mod = @import("./scroll_view.zig");
const held_whole = @import("../fmt.zig").held_whole;

const Direction = uic.UiState.CatalogState.Direction;

/// The milestone card's authored copy. The requirements and lifecycle are computed from the
/// record's `unlock` and live state; only the words are the act's.
pub const MilestoneCopy = struct {
    which: roster.Milestone,
    kicker: []const u8,
    copy: []const u8,
    /// The explanation after the order it holds: the card leads with the record's price in the
    /// act's words (`Hold 240 materials`, `holdSentence`) and follows it with this.
    explanation: []const u8,
    /// The explanation's lead while the build is under way (`The Shelter is going up.`); the
    /// card follows it with the price's resources, paid (`Materials are paid.`).
    building: []const u8,
    /// The explanation while everything is on hand and the hands are on other work.
    waiting: []const u8,
    /// The CTA once the milestone can be built (`BUILD SHELTER`).
    action: []const u8,
    /// Open (or close) the card's details this frame; null leaves the player's choice.
    expand: ?bool = null,
};

/// One act's BUILD content: which records are its recipes, the heading's subtitle, and the
/// milestone pinned below the list (null while the act authors none).
pub const Shelf = struct {
    act: u8,
    /// Whether a recipe whose gates fail is absent rather than listed disabled: Act I lists
    /// what its gates allow (`capital.listed`).
    gates_hide: bool = false,
    subtitle: []const u8,
    milestone: ?MilestoneCopy = null,
    /// A milestone the act composes itself rather than from a good's record (Act II's
    /// Exchange, whose conditions are research and population). Its CTA sets `raised`.
    goal: ?milestone_mod.Goal = null,
    raised: ?*bool = null,
    /// How the act splits the table's lane (`capital_row.Widths`); the default is Act I's.
    widths: row_mod.Widths = .{},
    /// Whether goods the agent already owns from an earlier act stay on the shelf. Anything can
    /// be built again (a second unit is stock to sell, its effect does not compound), so Act II
    /// keeps the Act I goods the settlement carried — unless the act authors its own recipe of
    /// the same name, which then stands for it.
    carry_owned: bool = false,

    /// Whether a record is one of this shelf's recipes: buildable, of this act, and not a
    /// milestone (which is the goal, not a row). Its gates are the agent's (`onShelf`).
    pub fn holds(self: Shelf, g: *const roster.Good) bool {
        return g.buildable and g.milestone == null and g.act == self.act;
    }
};

/// This shelf's recipes. This is the **authored total** the summary reports against.
pub fn authoredTotal(cat: *const roster.Catalog, shelf: Shelf) usize {
    var n: usize = 0;
    for (cat.goods) |*g| n += @intFromBool(shelf.holds(g));
    return n;
}

/// Whether the act authors a recipe named `name` (an earlier act's good of that name is then
/// shadowed by it rather than listed twice).
fn authorsName(cat: *const roster.Catalog, shelf: Shelf, name: []const u8) bool {
    for (cat.goods) |*g| if (shelf.holds(g) and std.mem.eql(u8, g.name, name)) return true;
    return false;
}

/// Whether good `gi` is on agent `e`'s shelf: one of the act's recipes (with `gates_hide`, one
/// whose gates pass), or — with `carry_owned` — a buildable earlier-act good the agent owns
/// that the act does not shadow.
pub fn onShelf(world: *const World, e: Entity, cat: *const roster.Catalog, shelf: Shelf, gi: usize) bool {
    const rec = &cat.goods[gi];
    if (shelf.holds(rec)) return !shelf.gates_hide or capital.listed(world, e, cat, @intCast(gi), shelf.act);
    if (!shelf.carry_owned or !rec.buildable or rec.milestone != null or rec.act >= shelf.act) return false;
    const goods = world.get(e, comp.Goods) orelse return false;
    return goods.count[gi] > 0 and !authorsName(cat, shelf, rec.name);
}

/// The shelf's total for agent `e`: the authored recipes plus the carried goods it owns —
/// the heading's count and the summary's denominator.
pub fn shelfTotal(world: *const World, e: Entity, cat: *const roster.Catalog, shelf: Shelf) usize {
    var n: usize = 0;
    for (cat.goods, 0..) |_, gi| n += @intFromBool(onShelf(world, e, cat, shelf, gi));
    return n;
}

/// The first of the shelf's recipes whose build order would elide in the act's COST lane, or
/// null when every one fits — what each act's own test holds its `widths` to.
pub fn costOverflow(cat: *const roster.Catalog, shelf: Shelf) ?*const roster.Good {
    for (cat.goods) |*g| {
        if (shelf.holds(g) and !shelf.widths.costFits(row_mod.orderChars(shelf.act, g))) return g;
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
/// prerequisite or research, and locked behind conditions. A build in progress is pinned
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

/// One classified recipe for this frame: its catalog index and record, its standing from the
/// agent's `comp.Quotes`, its display `kind`, the inputs/hours it sorts by, and the words it
/// answers `query` fields with. Everything is a record string or a live number — no allocation.
pub const Entry = struct {
    gi: u16,
    rec: *const roster.Good,
    /// The build cost at the run's difficulty (`effects.price`): what the row prints and COST
    /// sorts by.
    price: roster.Requires,
    q: comp.Quotes.Build,
    kind: Kind,
    inputs: f32,
    hours: f32,
    name: []const u8,
    type_word: []const u8,
    state_word: []const u8,
    /// The resources the build spends and the effect it yields, space-separated, for
    /// `in:`/`out:`.
    in_buf: [64]u8 = undefined,
    in_len: usize = 0,
    out_buf: [64]u8 = undefined,
    out_len: usize = 0,
    /// The name of the technology the recipe waits on, "" when none.
    tech: []const u8,
};

/// The row-facing `query` contract: `type`/`state`/`tech` fields (and `is:` folds over state
/// and type), free text over the name, and the `state:in-reach` fact.
const RecipeRow = struct {
    e: *const Entry,
    pub fn text(self: RecipeRow, f: query.Field) []const u8 {
        return switch (f) {
            .type => self.e.type_word,
            .state => self.e.state_word,
            .in => self.e.in_buf[0..self.e.in_len],
            .out => self.e.out_buf[0..self.e.out_len],
            .tech => self.e.tech,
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

/// The resources a build spends, by name and space-separated, into `out`; returns the length
/// written.
fn joinResources(out: []u8, req: *const roster.Requires) usize {
    var w = std.Io.Writer.fixed(out);
    for (std.enums.values(roster.Resource)) |r| {
        if (req.get(r) <= 0) continue;
        if (w.buffered().len > 0) w.writeByte(' ') catch break;
        w.writeAll(@tagName(r)) catch break;
    }
    return w.buffered().len;
}

/// The units a build spends, for the COST sort.
fn orderTotal(price: *const roster.Requires) f32 {
    var n: f32 = 0;
    for (std.enums.values(roster.Resource)) |r| n += price.get(r);
    return n;
}

fn kindOf(q: comp.Quotes.Build, building: bool) Kind {
    if (building) return .building;
    if (q.count > 0) return .owned;
    return switch (q.standing) {
        .tech, .needs => .blocked,
        .unlock => .locked,
        .ready => .ready,
        // Hands taken by other work: `busy` when the order is otherwise on hand, so the row
        // says what actually stands in the way instead of a full reach meter.
        .busy => if (q.reach >= 1) .busy else .reach,
        .energy, .short => .reach,
    };
}

/// Classify the shelf for agent `e` and keep the rows `query_text` admits, into `buf`, each
/// priced at difficulty `d` (the run's, `Sim.difficulty`). Pure over world + catalog, so it is
/// unit-testable. A build in progress is never filtered away.
pub fn collect(world: *const World, e: Entity, cat: *const roster.Catalog, d: ha.sim.res.Difficulty, shelf: Shelf, query_text: []const u8, buf: []Entry) []Entry {
    const q = query.parse(query_text);
    const blank = query_text.len == 0;
    const busy = world.get(e, comp.Busy);
    const quotes = world.get(e, comp.Quotes) orelse return buf[0..0];
    var n: usize = 0;
    for (cat.goods, 0..) |*rec, i| {
        if (!onShelf(world, e, cat, shelf, i)) continue;
        if (n == buf.len) break;
        const gi: u16 = @intCast(i);
        const quote = quotes.builds[gi] orelse continue;
        const kind = kindOf(quote, busy != null and busy.?.isBuild(gi));
        const price = ha.sim.rules.effects.price(cat, gi, d);
        var ent = Entry{
            .gi = gi,
            .rec = rec,
            .price = price,
            .q = quote,
            .kind = kind,
            .inputs = orderTotal(&price),
            .hours = rec.requires.hours,
            .name = rec.name,
            .type_word = row_mod.recipeType(cat, rec),
            .state_word = stateWord(kind),
            .tech = if (rec.requires.tech) |t| (if (cat.technology(t)) |tr| tr.name else t) else "",
        };
        ent.in_len = joinResources(&ent.in_buf, &price);
        // A build yields one of itself; `out:` reads its effect copy.
        const n_copy = @min(rec.copy.effect.len, ent.out_buf.len);
        @memcpy(ent.out_buf[0..n_copy], rec.copy.effect[0..n_copy]);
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

    var buf: [roster.max_goods]Entry = undefined;
    const entries = collect(world, e, cat, ctx.res.game.sim.difficulty, shelf, controls.query_text, &buf);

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
        const msg = if (blank) try ctx.arena.print("Nothing is within reach yet. Gather {s}.", .{roster.Resource.biomass.wordIn(ha.sim.data.migration.actOf(world, e))}) else "No recipe matches your search.";
        try rows.label("empty", msg, .{ style.body, style.faint });
    }

    for (entries) |ent| {
        // Keyed by the recipe's id, not its sorted position, so a row's focus and state follow
        // the recipe through a re-sort or a filter change.
        const r = try capital_row(rows, world, e, set, ent.rec, &ent.price, ent.q, ent.kind);
        // A ready/owned click writes `BeginBuild`; the cancel corner writes `CancelBuild`, the
        // refund path. The lifecycle is the simulation's.
        if (r.clicked_build) _ = ctx.res.game.events.writer(ha.sim.events.BeginBuild).push(.{ .agent = e, .gi = ent.gi });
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

/// The act's milestone good as a `milestone_goal` — outside the recipe filtering/sorting
/// because it is the act's ending, not an item in it. Its lifecycle and requirements
/// recompute live from the record's `unlock`; `words` is the act's copy.
pub fn milestone_goal(parent: El, world: *const World, e: Entity, id: []const u8, words: MilestoneCopy) !void {
    const ctx = parent.ctx;
    const cat = &ctx.res.game.catalog;
    if (capital.ownsMilestone(world, e, cat, words.which)) return; // owning it raises the curtain — the act is over
    var found: ?u16 = null;
    for (cat.goods, 0..) |g, i| {
        if (g.milestone == words.which) found = @intCast(i);
    }
    const gi = found orelse return;
    const quotes = world.get(e, comp.Quotes) orelse return;
    const quote = quotes.builds[gi] orelse return;
    const rec = &cat.goods[gi];
    const priced = ha.sim.rules.effects.price(cat, gi, ctx.res.game.sim.difficulty);
    const price = &priced;
    const u = rec.unlock orelse return;
    const act = ha.sim.data.migration.actOf(world, e);
    const vigor = world.get(e, comp.Vigor).?;
    const food = ledger.balance(world, e, .food);
    const kinds = capital.goodsOwned(world, e, cat);

    // Lifecycle from authoritative state: the quote's standing, whether the work in progress is
    // this build, and whether the order and energy are on hand — the reads the quote makes
    // after its `busy` check, which a `busy` standing does not report.
    const busy = world.get(e, comp.Busy);
    const raising: ?*const comp.Busy = if (busy) |b| (if (b.isBuild(gi)) b else null) else null;
    const on_hand = price.energy < vigor.v and ledger.short(world, e, price, 1) == null;
    const state = milestoneLifecycle(quote.standing, raising != null, on_hand);
    // While it is going up every requirement reads met and the order reads paid: the build
    // read its conditions at begin and paid its order then.
    const settled = state == .building;

    // The pace the body works at: the days a build takes and has left are its hours at it.
    const pace: f32 = (if (world.get(e, comp.Outlook)) |o| o.pace else 1);
    var cbuf: [48]u8 = undefined;
    const cost_txt = costText(&cbuf, price, act, pace);

    // The compact bar and expanded requirement row read the same authoritative checks. Values
    // are separate strings so the shared card can color each met/unmet output. A held amount
    // prints floored to a whole (`held_whole`), so a counter never reads its target before the
    // real comparison is met.
    const vigor_met = vigor.v >= u.vigor_abs;
    const food_met = food >= u.food;
    const recipes_met = kinds >= u.goods;
    var compact_buf: [32]u8 = undefined;
    var vigor_buf: [24]u8 = undefined;
    var food_buf: [24]u8 = undefined;
    var recipes_buf: [16]u8 = undefined;
    const resources = @typeInfo(roster.Resource).@"enum".field_names.len;
    var order_bufs: [resources][24]u8 = undefined;
    var order_labels: [resources][24]u8 = undefined;
    const max_gates = 4;
    var gate_labels: [max_gates][24]u8 = undefined;
    var requirements: [3 + max_gates + resources]milestone_mod.Requirement = undefined;
    var nreq: usize = 0;
    requirements[nreq] = .{ .label = "VIGOR", .value = std.mem.print(&vigor_buf, "{d}/{d:.0}", .{ held_whole(vigor.v), u.vigor_abs }) catch "?", .met = settled or vigor_met };
    nreq += 1;
    requirements[nreq] = .{ .label = "FOOD", .value = std.mem.print(&food_buf, "{d}/{d:.0}", .{ held_whole(food), u.food }) catch "?", .met = settled or food_met };
    nreq += 1;
    requirements[nreq] = .{ .label = "GOODS", .value = std.mem.print(&recipes_buf, "{d}/{d}", .{ kinds, u.goods }) catch "?", .met = settled or recipes_met };
    nreq += 1;
    // Each good or verb its gate names, owned or still needed.
    var gates_unmet: u32 = 0;
    for (price.all[0..@min(price.all.len, max_gates)], 0..) |gid, i| {
        const name = if (cat.good(gid)) |g| g.name else if (cat.action(gid)) |a| a.name else gid;
        const met = if (cat.goodIndex(gid) != null) capital.owns(world, e, cat, gid) else verbHeld(world, e, cat, gid);
        gates_unmet += @intFromBool(!met);
        const label = std.ascii.upperString(&gate_labels[i], name[0..@min(name.len, gate_labels[i].len)]);
        requirements[nreq] = .{ .label = label, .value = if (met) "owned" else "needed", .met = settled or met };
        nreq += 1;
    }
    var compact: []const u8 = "";
    var li: usize = 0;
    for (std.enums.values(roster.Resource)) |r| {
        const n = price.get(r);
        if (n <= 0) continue;
        const have = ledger.balance(world, e, r);
        const word = r.wordIn(act);
        const label = std.ascii.upperString(&order_labels[li], word[0..@min(word.len, order_labels[li].len)]);
        const value = if (settled)
            std.mem.print(&order_bufs[li], "{d:.0} paid", .{n}) catch "?"
        else
            std.mem.print(&order_bufs[li], "{d}/{d:.0}", .{ held_whole(have), n }) catch "?";
        requirements[nreq] = .{ .label = label, .value = value, .met = settled or have >= n };
        nreq += 1;
        if (li == 0) compact = std.mem.print(&compact_buf, "{s} {d}/{d:.0}", .{ word, held_whole(have), n }) catch word;
        li += 1;
    }
    // Raising, the bar reads the build's progress and time left, as the activity strip does.
    const spd = ctx.res.game.config.secs_per_day;
    const progress: ?f32 = if (raising) |b| (if (b.total > 0) 1.0 - b.remaining / b.total else 1.0) else null;
    if (progress) |p| compact = std.mem.print(&compact_buf, "{d:.0}%", .{std.math.clamp(p, 0, 1) * 100}) catch "";
    // Locked names the first good its gate still needs (`needs a rope bag`), else counts the
    // standing conditions still unmet (`locked · 1 condition`), as the Exchange card does.
    const unmet: u32 = @as(u32, @intFromBool(!vigor_met)) + @intFromBool(!food_met) + @intFromBool(!recipes_met) + gates_unmet;
    var ready_buf: [64]u8 = undefined;
    var lower_buf: [48]u8 = undefined;
    const gate = if (quote.standing == .needs) capital.firstUnmetGate(world, e, cat, gi) else null;
    const readiness = switch (state) {
        .locked => if (gate) |gid| needsPhrase(&ready_buf, &lower_buf, cat, gid) else std.mem.print(&ready_buf, "locked \u{00B7} {d} condition{s}", .{ unmet, if (unmet == 1) "" else "s" }) catch "locked",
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
        .building => paidSentence(&explain_buf, words.building, price, act),
        else => holdSentence(&explain_buf, price, act, words.explanation),
    };

    const m = try milestone_mod.milestone_goal(parent, id, .{
        .state = state,
        .title = rec.name,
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
    if (m.clicked) _ = ctx.res.game.events.writer(ha.sim.events.BeginBuild).push(.{ .agent = e, .gi = gi });
}

/// The milestone card's lifecycle from the build quote's `standing`, whether the actor's work
/// in progress is this build (`raising`), and whether the order and energy are on hand.
/// A raise under way is `building` whatever the standing reads: the build read its conditions
/// at begin and does not again, so a body that dips mid-build does not lock the card. Past the
/// locked standings, a `busy` standing (checked before energy and the order) is `busy` with
/// everything on hand and `unfunded` with something short.
pub fn milestoneLifecycle(standing: comp.Quotes.BuildStanding, raising: bool, on_hand: bool) milestone_mod.Lifecycle {
    if (raising) return .building;
    return switch (standing) {
        .tech, .needs, .unlock => .locked,
        .busy => if (on_hand) .busy else .unfunded,
        .energy, .short => .unfunded,
        .ready => .ready,
    };
}

/// The milestone's cost line, `240ma 8e · 6.0d`: the order of `price` in act `act`'s codes, the
/// energy, and the days its hours take at `pace`.
pub fn costText(buf: []u8, price: *const roster.Requires, act: u8, pace: f32) []const u8 {
    var cw = std.Io.Writer.fixed(buf);
    for (std.enums.values(roster.Resource)) |r| {
        const n = price.get(r);
        if (n > 0) cw.print("{d:.0}{s} ", .{ n, @import("./action_info.zig").letterOf(act, r) }) catch {};
    }
    cw.print("{d:.0}e \u{00B7} {d:.1}d", .{ price.energy, price.hours / 24.0 / pace }) catch {};
    return cw.buffered();
}

/// `Hold 240 materials with a settled body…` — the order of `price` in act `act`'s words, each
/// with its amount, joined, then `rest`; the numbers are the record's, so the sentence cannot
/// drift from the price.
pub fn holdSentence(buf: []u8, price: *const roster.Requires, act: u8, rest: []const u8) []const u8 {
    var n: usize = 0;
    for (std.enums.values(roster.Resource)) |r| n += @intFromBool(price.get(r) > 0);
    var w = std.Io.Writer.fixed(buf);
    w.writeAll("Hold") catch return rest;
    var i: usize = 0;
    for (std.enums.values(roster.Resource)) |r| {
        const amount = price.get(r);
        if (amount <= 0) continue;
        const sep = if (i == 0) " " else if (i + 1 == n) " and " else ", ";
        w.print("{s}{d:.0} {s}", .{ sep, amount, r.wordIn(act) }) catch return rest;
        i += 1;
    }
    if (rest.len > 0) w.print(" {s}", .{rest}) catch return rest;
    return w.buffered();
}

/// `The Shelter is going up. Materials are paid.` — `lead`, then the resources of `price` in
/// act `act`'s words, joined and capitalised, paid.
fn paidSentence(buf: []u8, lead: []const u8, price: *const roster.Requires, act: u8) []const u8 {
    var words: [@typeInfo(roster.Resource).@"enum".field_names.len][]const u8 = undefined;
    var n: usize = 0;
    for (std.enums.values(roster.Resource)) |r| {
        if (price.get(r) <= 0) continue;
        words[n] = r.wordIn(act);
        n += 1;
    }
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

/// `needs a rope bag` — the gate entry `id` a milestone still waits on, in a sentence: a good
/// with its article, a verb by its name.
fn needsPhrase(buf: []u8, lower_buf: *[48]u8, cat: *const roster.Catalog, id: []const u8) []const u8 {
    if (cat.good(id)) |g| {
        const name = capital.lowerName(g.name, lower_buf);
        const article = if (name.len > 0 and std.mem.indexOfScalar(u8, "aeiou", name[0]) != null) "an" else "a";
        return std.mem.print(buf, "needs {s} {s}", .{ article, name }) catch "locked";
    }
    const name = if (cat.action(id)) |a| a.name else id;
    return std.mem.print(buf, "needs {s}", .{name}) catch "locked";
}

/// Whether the agent holds verb `id`, as a gate reads it.
fn verbHeld(world: *const World, e: Entity, cat: *const roster.Catalog, id: []const u8) bool {
    const effects = ha.sim.rules.effects;
    const ai = cat.actionIndex(id) orelse return false;
    const h = effects.holdingsOf(world, e) orelse return false;
    return effects.held(cat, h, ai);
}

// ============================ Tests =====================================================

const testing = std.testing;

const act_one_test = Shelf{ .act = 1, .gates_hide = true, .subtitle = "" };
const act_two_test = Shelf{ .act = 2, .subtitle = "" };

test "the milestone card names the good its gate still needs" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    var buf: [64]u8 = undefined;
    var lower: [48]u8 = undefined;
    try testing.expectEqualStrings("needs a rope bag", needsPhrase(&buf, &lower, &cat, "rope_bag"));
    try testing.expectEqualStrings("needs Split wood", needsPhrase(&buf, &lower, &cat, "chop_wood"));
}

test "the milestone lifecycle maps every standing, the raise under way and what is on hand" {
    const S = comp.Quotes.BuildStanding;
    const L = milestone_mod.Lifecycle;
    const Row = struct { S, L, L };
    // standing, then the card with the inputs on hand and with something short, hands not on
    // this build.
    const want = [_]Row{
        .{ .ready, .ready, .ready },
        .{ .tech, .locked, .locked },
        .{ .needs, .locked, .locked },
        .{ .unlock, .locked, .locked },
        .{ .busy, .busy, .unfunded },
        .{ .energy, .unfunded, .unfunded },
        .{ .short, .unfunded, .unfunded },
    };
    try testing.expectEqual(std.enums.values(S).len, want.len);
    for (want) |w| {
        try testing.expectEqual(w[1], milestoneLifecycle(w[0], false, true));
        try testing.expectEqual(w[2], milestoneLifecycle(w[0], false, false));
        // The raise under way is building whatever the quote reads.
        try testing.expectEqual(L.building, milestoneLifecycle(w[0], true, true));
        try testing.expectEqual(L.building, milestoneLifecycle(w[0], true, false));
    }
}

test "a raise under way names the price's resources paid, in the act's words" {
    var buf: [160]u8 = undefined;
    const shelter: roster.Requires = .{ .energy = 8, .hours = 144, .biomass = 120 };
    try testing.expectEqualStrings("The Shelter is going up. Materials are paid.", paidSentence(&buf, "The Shelter is going up.", &shelter, 1));
    const three: roster.Requires = .{ .energy = 8, .hours = 1, .biomass = 80, .minerals = 40, .metal = 24 };
    const got = paidSentence(&buf, "The Exchange is going up.", &three, 2);
    try testing.expect(std.mem.startsWith(u8, got, "The Exchange is going up. "));
    try testing.expect(std.mem.endsWith(u8, got, " are paid."));
    try testing.expect(std.mem.indexOf(u8, got, ", ") != null and std.mem.indexOf(u8, got, " and ") != null);
}

test "the explanation holds the price's order, in the act's words, then the authored rest" {
    var buf: [160]u8 = undefined;
    const shelter: roster.Requires = .{ .energy = 8, .hours = 144, .biomass = 240 };
    try testing.expectEqualStrings("Hold 240 materials with a settled body.", holdSentence(&buf, &shelter, 1, "with a settled body."));
    const three: roster.Requires = .{ .energy = 8, .hours = 1, .biomass = 80, .minerals = 40, .metal = 24 };
    const got = holdSentence(&buf, &three, 2, "now.");
    try testing.expect(std.mem.startsWith(u8, got, "Hold 80 "));
    try testing.expect(std.mem.endsWith(u8, got, " now."));
    try testing.expect(std.mem.indexOf(u8, got, ", ") != null and std.mem.indexOf(u8, got, " and ") != null);
    try testing.expectEqualStrings("240ma 8e \u{00B7} 6.0d", costText(&buf, &shelter, 1, 1));
}

test "the shipped Shelter's explanation reads its record's order" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const rec = &cat.goods[cat.goodIndex("shelter").?];
    var buf: [160]u8 = undefined;
    var want: [32]u8 = undefined;
    const lead = try std.fmt.bufPrint(&want, "Hold {d:.0} materials ", .{rec.requires.biomass});
    const rest = @import("./act_one_surface.zig").build_shelf.milestone.?.explanation;
    const got = holdSentence(&buf, &rec.requires, 1, rest);
    try testing.expect(std.mem.startsWith(u8, got, lead));
    try testing.expect(std.mem.endsWith(u8, got, rest));
}

test "the authored total counts this shelf's recipes only" {
    var cat = try roster.load(testing.allocator, .{
        .actions =
        \\.{ .{ .id = "forage", .name = "Forage", .requires = .{ .energy = 1.0, .hours = 1.0 } } }
        ,
        .goods =
        \\.{
        \\    .{ .id = "rod", .name = "Rod", .tier = .crude, .requires = .{ .energy = 1.0, .hours = 1.0 } },
        \\    .{ .id = "hut", .name = "Hut", .tier = .crude, .requires = .{ .energy = 1.0, .hours = 1.0 }, .milestone = .act_one },
        \\    .{ .id = "net", .name = "Net", .buildable = false },
        \\    .{ .id = "kiln", .name = "Kiln", .act = 2, .tier = .crude, .requires = .{ .energy = 1.0, .hours = 1.0 } },
        \\}
        ,
    }, null);
    defer cat.deinit();
    try testing.expectEqual(@as(usize, 1), authoredTotal(&cat, act_one_test));
    try testing.expectEqual(@as(usize, 1), authoredTotal(&cat, act_two_test));
}

/// An agent carried across the curtain, holding the given stocks of biomass and minerals.
fn settler(w: *World, cat: *const roster.Catalog, biomass: f32, minerals: f32) Entity {
    const e = w.spawn(.{
        comp.Vigor{ .v = 15, .max = 15 },
        comp.InventoryFood{ .v = 20, .quality = 1, .spoils = 0 },
        comp.InventoryBiomass{ .v = biomass },
        comp.Goods{},
        comp.Granted{},
        comp.Condition{},
        comp.Quotes{},
    });
    _ = ha.sim.data.migration.migrate_to_act_two(w, e, cat);
    _ = ha.sim.rules.ledger.move(w, e, .minerals, minerals);
    requote(w, e, cat);
    return e;
}

/// Write the agent's quotes, as the `quotes` system does each frame.
fn requote(w: *World, e: Entity, cat: *const roster.Catalog) void {
    ha.sim.systems.quotes.fill(w, e, cat, .{}, .temperate, w.get(e, comp.Quotes).?);
}

test "Act II: the blank shelf is every authored recipe, research-gated rows included" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = settler(&w, &cat, 0, 0);
    try testing.expectEqual(@as(usize, 50), authoredTotal(&cat, act_two_test));
    var buf: [roster.max_goods]Entry = undefined;
    const list = collect(&w, e, &cat, .temperate, act_two_test, "", &buf);
    try testing.expectEqual(@as(usize, 50), list.len);
}

test "Act II carries owned Act I goods onto its shelf, unless it authors a recipe of that name" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = settler(&w, &cat, 0, 0);
    const carrying = Shelf{ .act = 2, .subtitle = "", .carry_owned = true };
    const goods = w.get(e, comp.Goods).?;
    goods.count[cat.goodIndex("leaf_bed").?] = 1; // no Act II recipe of that name
    goods.count[cat.goodIndex("garden_bed").?] = 1; // shadowed by Act II's Garden bed
    requote(&w, e, &cat);
    try testing.expect(onShelf(&w, e, &cat, carrying, cat.goodIndex("leaf_bed").?));
    try testing.expect(!onShelf(&w, e, &cat, carrying, cat.goodIndex("garden_bed").?));
    try testing.expect(!onShelf(&w, e, &cat, act_two_test, cat.goodIndex("leaf_bed").?));
    try testing.expectEqual(authoredTotal(&cat, carrying) + 1, shelfTotal(&w, e, &cat, carrying));
    var buf: [roster.max_goods]Entry = undefined;
    const list = collect(&w, e, &cat, .temperate, carrying, "", &buf);
    var found: ?Kind = null;
    for (list) |ent| if (std.mem.eql(u8, ent.name, "Leaf bed")) {
        found = ent.kind;
    };
    try testing.expectEqual(@as(?Kind, .owned), found);
}

test "Act II: tech: finds recipes by technology; a build in progress pins first under every sort" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = settler(&w, &cat, 40, 40);
    var buf: [roster.max_goods]Entry = undefined;
    const loom = collect(&w, e, &cat, .temperate, act_two_test, "tech:loom", &buf);
    try testing.expect(loom.len > 0);
    for (loom) |ent| try testing.expectEqualStrings("loom_ropewalk", ent.rec.requires.tech.?);

    // Establish the loom and begin the ropewalk: it is pinned above everything.
    w.get(e, comp.Research).?.state[cat.techIndex("loom_ropewalk").?] = .researched;
    const ropewalk = cat.goodIndex("ropewalk").?;
    const total = ha.sim.hours_to_secs(cat.goods[ropewalk].requires.hours, 20);
    w.add(e, comp.Busy{ .doing = .{ .build = ropewalk }, .total = total, .remaining = total, .quality = 1 });
    requote(&w, e, &cat);
    for ([_]Sort{ .state, .inputs, .time, .name }) |s| {
        for ([_]Direction{ .ascending, .descending }) |d| {
            const list = collect(&w, e, &cat, .temperate, act_two_test, "", &buf);
            sortEntries(list, s, d);
            try testing.expectEqual(Kind.building, list[0].kind);
        }
    }
}

test "sortEntries: STATE groups by state (ready, reach, owned, blocked, locked) in either direction" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = settler(&w, &cat, 14, 0);
    // Own a firepit and a spring well, so the shelf carries owned rows beside ready, in-reach
    // and research-gated ones: the STATE sort must group them, not interleave by reach.
    w.get(e, comp.Goods).?.count[cat.goodIndex("firepit").?] = 1;
    w.get(e, comp.Goods).?.count[cat.goodIndex("spring_well").?] = 1;
    requote(&w, e, &cat);
    var buf: [roster.max_goods]Entry = undefined;
    const list = collect(&w, e, &cat, .temperate, act_two_test, "", &buf);

    var seen: [6]bool = @splat(false);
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
    const e = settler(&w, &cat, 10, 0);
    var buf: [roster.max_goods]Entry = undefined;
    const list = collect(&w, e, &cat, .temperate, act_two_test, "", &buf);
    sortEntries(list, .name, .ascending);
    for (list[1..], 0..) |ent, i| try testing.expect(std.ascii.lessThanIgnoreCase(list[i].name, ent.name) or std.ascii.eqlIgnoreCase(list[i].name, ent.name));
}

test "Act I: the shelf lists the recipes whose gates pass; a gated one appears with the good before it" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const e = ha.sim.systems.run.spawn_player(&w, &cat);
    requote(&w, e, &cat);
    var buf: [roster.max_goods]Entry = undefined;
    // A fresh body: the crude recipes without a gate; the chicken coop, which gates on the
    // garden bed, is absent.
    const fresh = collect(&w, e, &cat, .temperate, act_one_test, "", &buf);
    try testing.expectEqual(shelfTotal(&w, e, &cat, act_one_test), fresh.len);
    for (fresh) |ent| try testing.expectEqual(roster.Tier.crude, ent.rec.tier.?);
    const coop = cat.goodIndex("chicken_coop").?;
    try testing.expect(!onShelf(&w, e, &cat, act_one_test, coop));

    // Own a garden bed: the coop is listed (short, so dimmed), and the shelf grows by one.
    w.get(e, comp.Goods).?.count[cat.goodIndex("garden_bed").?] = 1;
    requote(&w, e, &cat);
    try testing.expect(onShelf(&w, e, &cat, act_one_test, coop));
    const after = collect(&w, e, &cat, .temperate, act_one_test, "", &buf);
    try testing.expectEqual(fresh.len + 1, after.len);
    var kind: ?Kind = null;
    for (after) |ent| if (ent.gi == coop) {
        kind = ent.kind;
    };
    try testing.expectEqual(@as(?Kind, .reach), kind);
}
