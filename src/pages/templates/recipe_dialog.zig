//! `recipe_dialog` — the recipes a generator can run (`generator.html`'s dialog) on the shared
//! `dialog_frame`: the trade dialog's ledger in one column, a row per recipe the building lists.
//! A row carries the recipe's name over what the player holds of what it makes and that good's
//! line, the cost and cycle each collection pays, the yield, and where it stands: `● running`
//! with its progress. A click on a row runs that recipe and closes the dialog; on the one running
//! it only closes. A recipe whose own gates fail is listed, disabled, with what it needs. The
//! footer says that one recipe runs at a time and that switching starts the cycle again.
//!
//! The page keeps the dialog's state (`uic.UiState.RecipeState`) on an always-built owner and
//! opens it on a generator tile's pick (`actions_section.Pane.pick`), the generator named by its
//! building's tag (`RecipeState.bi` holds `@intFromEnum` of it); `recipe_overlay` builds it while
//! it is open, writes `GeneratorAttach` for a pick and closes it.

const std = @import("std");
const ha = @import("ha");

const comp = ha.sim.comp;
const roster = ha.sim.formats.roster;
const capital = ha.sim.queries.capital;
const effects = ha.sim.queries.effects;
const generators = ha.sim.queries.generators;
const holdings = ha.sim.queries.holdings;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;
const Tag = ha.sim.ecs.Tag;

const uic = ha.ui_client;
const style = uic.style;
const Style = style.Style;
const El = uic.elements.El;
const UiCtx = uic.UiCtx;
const RecipeState = uic.UiState.RecipeState;

const modal_mod = @import("./modal.zig");
const frame_mod = @import("./dialog_frame.zig");
const button_mod = @import("./button.zig");
const info = @import("./action_info.zig");
const fmt = @import("../fmt.zig");
const views = @import("../views.zig");

/// `.recipe-dialog`: 640px.
pub const width: f32 = 640;
const pad_x: f32 = frame_mod.pad_x;
const col_gap: f32 = 9;
const icon_px: f32 = 12;

/// `.ledger-head, .ledger-row { grid-template-columns: minmax(0, 1fr) 118px 104px 92px; gap: 9px }`.
const tracks = [_]uic.Track{
    .{ .basis = .{ .fr = 1 } },
    .{ .basis = .{ .px = 118 } },
    .{ .basis = .{ .px = 104 } },
    .{ .basis = .{ .px = 92 } },
};

const note = "One recipe runs at a time. Switching to another starts its cycle again.";

pub const Result = struct {
    /// The recipe a row's click chose this frame, by its place in the building's `Generator.v`.
    pick: ?u8 = null,
    /// The dialog closed this frame: a pick, ×, CLOSE or Escape.
    dismissed: bool = false,
    /// The dialog's own root, for the page to list after its shell.
    root: *uic.Node,
};

/// A ledger row's chrome: the panel fill under the pointer or focus, and a line2 rule round the
/// recipe running.
const row_look = Style{ .fill_ink = .bg, .outline_ink = .bg, .on = &.{
    .{ .when = .hover_focus, .fill_ink = .panel, .outline_ink = .panel },
    .{ .when = .selected, .outline_ink = .line2 },
} };

/// The recipe's name: fg, accent while hot; dim on a row whose gates fail.
const name_ink = Style{ .font = 13, .ink = .fg, .on = &.{.{ .when = .hot, .ink = .acc }} };

fn headRow(parent: El, set: *uic.TrackSet) !void {
    const row = try parent.box("head", .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children, .flow = .{ .dir = .row, .cross = .center },
        .in_tracks = set,
    }, .{style.pad_each(10, pad_x, 7, pad_x)});
    const s = style.eyebrow_dim;
    try row.label_fit("recipe", "RECIPE", .{ .cell_fill = .clip }, .{s});
    try row.label_fit("cycle", "EACH CYCLE", .{ .cell_fill = .clip }, .{s});
    try row.label_fit("yield", "YIELD", .{ .cell_fill = .clip }, .{s});
    const corner = try row.box("corner", .{ .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row, .main = .end } }, .{});
    try corner.label("t", "STANDS", .{s});
}

/// What the player holds of the first good recipe `r` makes, and that good's own line:
/// `you hold 0 · Raises your vigor ceiling by one.`
fn subLine(a: std.mem.Allocator, world: *const World, e: Entity, cat: *const roster.Catalog, r: *const roster.Recipe) ![]const u8 {
    if (r.output.items.len == 0) return "";
    const g = roster.find_good_named(cat, r.output.items[0].name) orelse return "";
    var nbuf: [8]u8 = undefined;
    const have = fmt.fmt_amount(&nbuf, holdings.amount(world, e, roster.tag_of(g)));
    const line = g.copy orelse "";
    return if (line.len > 0) try a.print("you hold {s} \u{00B7} {s}", .{ have, line }) else try a.print("you hold {s}", .{have});
}

/// A recipe's corner: `● running`, with its progress once it has some, or nothing.
fn standing(a: std.mem.Allocator, running: bool, progress: f32) ![]const u8 {
    if (!running) return "";
    const pct = @floor(std.math.clamp(progress, 0, 1) * 100);
    return if (progress > 0 and progress < 1) try a.print("\u{25CF} running \u{00B7} {d:.0}%", .{pct}) else "\u{25CF} running";
}

/// One recipe row (`.ledger-row`), keyed by the recipe's id; `progress` is the generator's cycle
/// (0..1) when `running`. Returns its click and key.
fn recipeRow(parent: El, world: *const World, e: Entity, set: *uic.TrackSet, rec: *const roster.Recipe, running: bool, progress: f32) !struct { clicked: bool, key: u64 } {
    const ctx = parent.ctx;
    const a = ctx.arena;
    const cat = &ctx.res.game.catalog;
    const open = capital.gatesMet(world, e, cat, rec);
    const verb = effects.terms(rec, ctx.res.game.sim.difficulty);
    const corner_text = if (open) try standing(a, running, progress) else "locked";

    const row = try parent.box(rec.id, .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children, .flow = .{ .dir = .row, .cross = .center },
        .in_tracks = set,
    }, .{style.pad_each(6, pad_x, 6, pad_x)});
    const q = row.control(.{ .enabled = open, .name = rec.name, .role = .button, .selected = running, .value = corner_text, .ring = false });
    row.set(.{}, .{row_look});

    const item = try row.box("item", .{
        .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .column, .cross = .start }, .gap = 1,
    }, .{});
    try item.label_fit("name", rec.name, .{ .cell_fill = .ellipsis }, .{if (open) name_ink else Style{ .font = 13, .ink = .dim }});
    try item.label_fit("sub", try subLine(a, world, e, cat, rec), .{ .cell_fill = .ellipsis }, .{style.caption_faint});

    var cost_buf: [64]u8 = undefined;
    const cost = info.costText(&cost_buf, &verb.cost);
    try row.label_fit("cycle", try a.print("{s} \u{00B7} {d:.0}h", .{ cost, verb.cost.hours }), .{ .cell_fill = .clip }, .{Style{ .font = 12, .ink = if (open) .fg else .dim }});

    var yield_buf: [48]u8 = undefined;
    const yield = info.yieldOf(&yield_buf, &verb, 1);
    const cell = try row.box("yield", .{ .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row, .cross = .center }, .gap = 6 }, .{});
    (try cell.svg("kind", info.kind_icon(yield.kind), icon_px)).set(.{}, .{Style{ .tint_ink = .dim }});
    try cell.label("t", yield.text, .{Style{ .font = 12, .ink = if (open) .fg else .dim }});

    const corner = try row.box("corner", .{ .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row, .main = .end } }, .{});
    const corner_ink: Style = if (!open) .{ .font = 10, .ink = .danger } else if (running) .{ .font = 10, .ink = .good } else style.caption;
    try corner.label("t", corner_text, .{corner_ink});
    return .{ .clicked = open and q.clicked, .key = row.get().key };
}

/// The generator `def` defines, its building `building`, and the place in its `Generator.v` it
/// runs: what the dialog reads of it.
const Held = struct { def: *const roster.GoodDef, gen: comp.Generator, building: Entity, running: ?u8 };

/// The generator `st` names, when agent `e` holds it and it lists several recipes; else null.
fn heldOf(world: *const World, e: Entity, cat: *const roster.Catalog, st: *const RecipeState) ?Held {
    const t = std.enums.fromInt(Tag, st.bi) orelse return null;
    const def = roster.find_good_named(cat, @tagName(t)) orelse return null;
    const gen = def.component(comp.Generator) orelse return null;
    if (gen.v.len < 2) return null;
    const building = holdings.find(world, e, t) orelse return null;
    if (generators.holderOf(world, building) != e) return null;
    const run: comp.GeneratorRun = if (world.get(building, comp.GeneratorRun)) |r| r.* else .{};
    return .{ .def = def, .gen = gen, .building = building, .running = generators.running(&gen, run) };
}

/// The dialog for generator `held`, which the agent holds and which lists several recipes. Opens
/// focused on the recipe running, else on the first.
fn recipe_dialog_of(ctx: *UiCtx, id: []const u8, world: *const World, e: Entity, held: Held) !Result {
    const a = ctx.arena;
    const cat = &ctx.res.game.catalog;
    const progress: f32 = if (views.generator(world, &ctx.res.game, held.building)) |q| views.cycleFraction(q) else 0;

    const frame = try frame_mod.dialog_frame(ctx, .{
        .id = id,
        .width = @min(width, ctx.res.view.metrics.terminal.w - 28),
        .kicker = try a.print("GENERATOR \u{00B7} {s} \u{00B7} {d} RECIPES", .{ try std.ascii.allocUpperString(a, held.def.name), held.gen.v.len }),
        .title = try a.print("What should the {s} make?", .{held.def.name}),
    });

    // The rows paint their own ground, so the ledger stands 1px inside the dialog's outline.
    const ledger = try frame.body.box("ledger", .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children, .flow = .{ .dir = .column, .cross = .start },
    }, .{style.pad_each(0, 1, 8, 1)});
    const set = try uic.tracks(ctx, &tracks, col_gap);
    ledger.set(.{ .tracks = set }, .{});
    try headRow(ledger, set);

    var pick: ?u8 = null;
    var focus: ?u64 = null;
    var first: ?u64 = null;
    for (held.gen.v, 0..) |rid, i| {
        const rec = roster.find_recipe(cat, rid) orelse continue;
        const slot: u8 = @intCast(i);
        const running = held.running == slot;
        const r = try recipeRow(ledger, world, e, set, rec, running, if (running) progress else 0);
        if (first == null) first = r.key;
        if (running) focus = r.key;
        if (r.clicked) pick = slot;
    }

    try frame_mod.dialog_note(frame.footer, "note", note, 360);
    const close = try button_mod.button_variant(frame.footer, "close", "CLOSE", true, .secondary);
    const owned = frame.close_clicked or close.consume(.clicked) or pick != null;
    return .{
        .pick = pick,
        .dismissed = modal_mod.dismissed(ctx, frame.modal, owned, focus orelse first),
        .root = frame.modal.root,
    };
}

/// The dialog for the generator `st` names, which agent `e` holds and which lists several
/// recipes; null when it does not stand so. Opens focused on the recipe running, else on the
/// first.
pub fn recipe_dialog(ctx: *UiCtx, id: []const u8, world: *const World, e: Entity, st: *const RecipeState) !?Result {
    const held = heldOf(world, e, &ctx.res.game.catalog, st) orelse return null;
    return try recipe_dialog_of(ctx, id, world, e, held);
}

/// The dialog while `st` is open: it builds over the page for the generator `st` names, writes
/// `GeneratorAttach` for a recipe other than the one running, and closes on a pick, ×, CLOSE or
/// Escape. A generator the agent no longer holds, or one with nothing to choose, closes it.
/// Returns the dialog's root while it stays open, for the page to list after its shell.
pub fn recipe_overlay(ctx: *UiCtx, world: *const World, e: Entity, st: *RecipeState) !?*uic.Node {
    if (!st.open) return null;
    const held = heldOf(world, e, &ctx.res.game.catalog, st) orelse {
        st.* = .{};
        return null;
    };
    const res = try recipe_dialog_of(ctx, "recipes", world, e, held);
    if (res.pick) |slot| if (held.running != slot) {
        _ = ctx.res.game.events.writer(ha.sim.events.GeneratorAttach).push(.{ .agent = e, .building = held.building, .slot = slot });
    };
    if (res.dismissed) st.* = .{};
    return if (st.open) res.root else null;
}

test "the ledger's tracks fill the dialog's width" {
    var auto_max: [4]f32 = undefined;
    var widths: [4]f32 = undefined;
    var set: uic.TrackSet = .{ .tracks = &tracks, .col_gap = col_gap, .auto_max = &auto_max, .widths = &widths };
    @memset(set.auto_max, 0);
    const inner = width - 2 * pad_x;
    set.solve(inner);
    try std.testing.expect(widths[0] > 0);
    try std.testing.expectApproxEqAbs(inner, widths[0] + widths[1] + widths[2] + widths[3] + 3 * col_gap, 1e-3);
}
