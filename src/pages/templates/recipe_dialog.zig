//! `recipe_dialog` — the recipes a generator can run (`generator.html`'s dialog) on the shared
//! `dialog_frame`: the trade dialog's ledger in one column, a row per recipe the building lists.
//! A row carries the recipe's name over what the player holds of what it makes and that good's
//! line, the cost and cycle each collection pays, the yield, and where it stands: `● running`
//! with its progress, or the progress a recipe switched away from keeps. A click on a row runs
//! that recipe and closes the dialog; on the one running it only closes. A recipe whose own gates
//! fail is listed, disabled, with what it needs. The footer says that one recipe runs at a time
//! and that the one switched from keeps its progress.
//!
//! The page keeps the dialog's state (`uic.UiState.RecipeState`) on an always-built owner and
//! opens it on a generator tile's pick (`actions_section.Pane.pick`); `recipe_overlay` builds it
//! while it is open, writes `AttachRecipe` for a pick and closes it.

const std = @import("std");
const ha = @import("ha");

const comp = ha.sim.comp;
const roster = ha.sim.data.roster;
const capital = ha.sim.rules.capital;
const effects = ha.sim.rules.effects;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;

const uic = ha.ui_client;
const style = uic.style;
const Style = style.Style;
const El = uic.elements.El;
const UiCtx = uic.UiCtx;
const RecipeState = uic.UiState.RecipeState;

const modal_mod = @import("./modal.zig");
const frame_mod = @import("./dialog_frame.zig");
const button_mod = @import("./button.zig");
const generator_tile = @import("./generator_tile.zig");
const info = @import("./action_info.zig");
const fmt = @import("../fmt.zig");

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

const note = "One recipe runs at a time. The one you switch from stops where it stands and keeps its progress.";

pub const Result = struct {
    /// The recipe a row's click chose this frame, by action index.
    pick: ?u16 = null,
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

/// What the player holds of what recipe `ai` makes, and that good's own line:
/// `you hold 0 · Raises your vigor ceiling by one.`
fn subLine(a: std.mem.Allocator, world: *const World, e: Entity, cat: *const roster.Catalog, act: u8, ai: u16) ![]const u8 {
    const out = &cat.actions[ai].output;
    var nbuf: [8]u8 = undefined;
    if (out.items.len > 0) {
        const gi = cat.goodIndex(out.items[0].id) orelse return "";
        const have = fmt.fmt_amount(&nbuf, ha.sim.rules.stacks.amount(world, e, gi));
        const copy = cat.goods[gi].copy;
        return if (copy.len > 0) try a.print("you hold {s} \u{00B7} {s}", .{ have, copy }) else try a.print("you hold {s}", .{have});
    }
    const dom = info.dominant(act, out) orelse return "";
    for (std.enums.values(roster.Resource)) |r| {
        if (out.get(r) == null or !std.mem.eql(u8, r.wordIn(act), dom.word)) continue;
        return try a.print("you hold {s} {s}", .{ fmt.fmt_amount(&nbuf, ha.sim.rules.ledger.balance(world, e, r)), dom.word });
    }
    return "";
}

/// A recipe's corner: `● running` (with its progress once it has some), the progress one not
/// running keeps, or nothing.
fn standing(a: std.mem.Allocator, running: bool, progress: f32) ![]const u8 {
    const pct = @floor(std.math.clamp(progress, 0, 1) * 100);
    if (running) return if (progress > 0 and progress < 1) try a.print("\u{25CF} running \u{00B7} {d:.0}%", .{pct}) else "\u{25CF} running";
    return if (progress > 0) try a.print("kept {d:.0}%", .{pct}) else "";
}

/// One recipe row (`.ledger-row`), keyed by the recipe's id. Returns its click and key.
fn recipeRow(parent: El, world: *const World, e: Entity, set: *uic.TrackSet, ai: u16, running: bool) !struct { clicked: bool, key: u64 } {
    const ctx = parent.ctx;
    const a = ctx.arena;
    const cat = &ctx.res.game.catalog;
    const act = ha.sim.data.migration.actOf(world, e);
    const rec = &cat.actions[ai];
    const h = effects.holdingsOf(world, e).?;
    const open = effects.gatesMet(cat, h, &rec.input.requires);
    const verb = effects.terms(cat, &h.goods, h.buildings, ai, ctx.res.game.sim.difficulty);
    const gens = world.get(e, comp.Generators);
    const total = ha.sim.res.hours_to_secs(verb.consumes.hours, ctx.res.game.config.secs_per_day);
    const progress: f32 = if (gens) |g| (if (total > 0) g.progress[ai] / total else 0) else 0;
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
    try item.label_fit("sub", try subLine(a, world, e, cat, act, ai), .{ .cell_fill = .ellipsis }, .{style.caption_faint});

    var cost_buf: [64]u8 = undefined;
    const cost = generator_tile.cycleCost(cat, act, &cost_buf, &verb);
    try row.label_fit("cycle", try a.print("{s} \u{00B7} {d:.0}h", .{ cost, verb.consumes.hours }), .{ .cell_fill = .clip }, .{Style{ .font = 12, .ink = if (open) .fg else .dim }});

    var yield_buf: [48]u8 = undefined;
    const yield = info.yieldOf(cat, act, &yield_buf, &verb, 1);
    const cell = try row.box("yield", .{ .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row, .cross = .center }, .gap = 6 }, .{});
    (try cell.svg("kind", info.kind_icon(yield.kind), icon_px)).set(.{}, .{Style{ .tint_ink = .dim }});
    try cell.label("t", yield.text, .{Style{ .font = 12, .ink = if (open) .fg else .dim }});

    const corner = try row.box("corner", .{ .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row, .main = .end } }, .{});
    const corner_ink: Style = if (!open) .{ .font = 10, .ink = .danger } else if (running) .{ .font = 10, .ink = .good } else style.caption;
    try corner.label("t", corner_text, .{corner_ink});
    return .{ .clicked = open and q.clicked, .key = row.get().key };
}

/// The dialog for generator `bi`, which the agent holds and which lists several recipes. Opens
/// focused on the recipe running, else on the first.
pub fn recipe_dialog(ctx: *UiCtx, id: []const u8, world: *const World, e: Entity, bi: u16) !Result {
    const a = ctx.arena;
    const cat = &ctx.res.game.catalog;
    const b = &cat.buildings[bi];
    const none = comp.Generators{};
    const attached = capital.attachedOf(cat, world.get(e, comp.Generators) orelse &none, bi);

    var lower: [48]u8 = undefined;
    const frame = try frame_mod.dialog_frame(ctx, .{
        .id = id,
        .width = @min(width, ctx.res.view.metrics.terminal.w - 28),
        .kicker = try a.print("GENERATOR \u{00B7} {s} \u{00B7} {d} RECIPES", .{ try std.ascii.allocUpperString(a, b.name), b.recipes.len }),
        .title = try a.print("What should the {s} make?", .{capital.lowerName(b.name, &lower)}),
    });

    // The rows paint their own ground, so the ledger stands 1px inside the dialog's outline.
    const ledger = try frame.body.box("ledger", .{
        .w = .{ .pct_of_parent = 1.0 }, .h = .fit_children, .flow = .{ .dir = .column, .cross = .start },
    }, .{style.pad_each(0, 1, 8, 1)});
    const set = try uic.tracks(ctx, &tracks, col_gap);
    ledger.set(.{ .tracks = set }, .{});
    try headRow(ledger, set);

    var pick: ?u16 = null;
    var focus: ?u64 = null;
    var first: ?u64 = null;
    for (b.recipes) |rid| {
        const ai = cat.actionIndex(rid) orelse continue;
        const running = attached == ai;
        const r = try recipeRow(ledger, world, e, set, ai, running);
        if (first == null) first = r.key;
        if (running) focus = r.key;
        if (r.clicked) pick = ai;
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

/// The dialog while `st` is open: it builds over the page for the generator `st` names, writes
/// `AttachRecipe` for a recipe other than the one running, and closes on a pick, ×, CLOSE or
/// Escape. A generator the agent no longer holds, or one with nothing to choose, closes it.
/// Returns the dialog's root while it stays open, for the page to list after its shell.
pub fn recipe_overlay(ctx: *UiCtx, world: *const World, e: Entity, st: *RecipeState) !?*uic.Node {
    if (!st.open) return null;
    const cat = &ctx.res.game.catalog;
    const holds = st.bi < cat.buildings.len and cat.buildings[st.bi].recipes.len > 1 and
        if (effects.holdingsOf(world, e)) |h| h.hasBuilding(cat, st.bi) else false;
    if (!holds) {
        st.* = .{};
        return null;
    }
    const res = try recipe_dialog(ctx, "recipes", world, e, st.bi);
    if (res.pick) |ai| {
        const none = comp.Generators{};
        if (capital.attachedOf(cat, world.get(e, comp.Generators) orelse &none, st.bi) != ai)
            _ = ctx.res.game.events.writer(ha.sim.events.AttachRecipe).push(.{ .agent = e, .bi = st.bi, .ai = ai });
    }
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
