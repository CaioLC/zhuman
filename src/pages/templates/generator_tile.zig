//! `generator_tile` — one generator the agent holds, as an action-like tile named for the
//! building and the recipe it runs, `Farm bed [Tend garden]`: the cycle's cost, duration and
//! yield, the underbar filling while it accumulates, and a mode corner in the lower right that
//! cycles the recipe on (accumulates and waits to be collected), auto (collects itself) and off
//! (paused, progress kept). A generator that lists several recipes and runs none reads
//! `Shack [EMPTY]`: its metrics line counts and names what it could make, and it has no underbar
//! and no mode corner.
//!
//! A click on the ready tile writes `CollectGenerator`; a click on the corner writes
//! `ToggleGenerator` and never collects. A click on the `[recipe]` slot of a generator with
//! several recipes, or anywhere on an empty one, asks for the recipe dialog (`Generated.pick`);
//! a generator with one recipe names it and offers no choice. Readiness and progress come from
//! the agent's `comp.Quotes`, cost and output from the recipe's running terms
//! (`capital.runningTerms`). The tile stands at verb height (`action_tile.height`). At the
//! compact density a state word (accumulating, off, ready — collect, needs vigor, needs input;
//! choose a recipe for an empty one) rides the name row after the slot; a regular tile has no
//! room for it, so its underbar, its mode corner and its lit body say it. In a catalog that
//! hides entries the tile carries the hide corner at its top right (`action_tile.Hide`), and a
//! hidden tile dims its mode corner with the rest.

const std = @import("std");
const ha = @import("ha");

const comp = ha.sim.comp;
const roster = ha.sim.data.roster;
const capital = ha.sim.rules.capital;
const Verb = ha.sim.rules.effects.Verb;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;

const uic = ha.ui_client;
const style = uic.style;
const Style = style.Style;
const El = uic.elements.El;

const action_tile = @import("./action_tile.zig");
const info = @import("./action_info.zig");
const fmt = @import("../fmt.zig");

/// What a collection pays: the energy, then every resource the recipe consumes, then every good
/// (`−2e −0.3fo`, `−2e −2 corn`).
pub fn cycleCost(cat: *const roster.Catalog, act: u8, buf: []u8, verb: *const Verb) []const u8 {
    var wr = std.Io.Writer.fixed(buf);
    var ebuf: [8]u8 = undefined;
    wr.print("\u{2212}{s}e", .{fmt.fmt_amount(&ebuf, verb.consumes.energy)}) catch {};
    for (std.enums.values(roster.Resource)) |r| {
        const n = verb.consumes.get(r);
        if (n <= 0) continue;
        var nbuf: [8]u8 = undefined;
        wr.print(" \u{2212}{s}{s}", .{ fmt.fmt_amount(&nbuf, n), info.letterOf(act, r) }) catch {};
    }
    for (verb.consumes.items) |it| {
        var nbuf: [8]u8 = undefined;
        var wbuf: [48]u8 = undefined;
        wr.print(" \u{2212}{s} {s}", .{ fmt.fmt_amount(&nbuf, it.n), info.goodWord(cat, it.id, &wbuf) }) catch {};
    }
    return wr.buffered();
}

fn stateWord(q: comp.Quotes.Generator) []const u8 {
    return switch (q.standing) {
        .charging => "accumulating",
        .off => "off",
        .ready => "ready — collect",
        .energy => "needs vigor",
        .short => "needs input",
    };
}

/// A generator tile and whether it asked for the recipe dialog this frame: its slot, or the
/// body of an empty one, was clicked.
pub const Generated = struct { tile: action_tile.Tile, pick: bool };

/// What generator `bi` could make, for an empty one's metrics line: its recipes' count, then
/// the good or resource each yields (`5 recipes · sandals, rope bag, leaf bed, spear, firepit`).
fn reachLine(cat: *const roster.Catalog, act: u8, bi: usize, buf: []u8) []const u8 {
    const b = &cat.buildings[bi];
    var wr = std.Io.Writer.fixed(buf);
    wr.print("{d} recipes", .{b.recipes.len}) catch {};
    var named: usize = 0;
    for (b.recipes) |id| {
        const ai = cat.actionIndex(id) orelse continue;
        const out = &cat.actions[ai].output;
        var wbuf: [48]u8 = undefined;
        const word = if (out.items.len > 0) info.goodWord(cat, out.items[0].id, &wbuf) else if (info.dominant(act, out)) |dom| dom.word else continue;
        wr.print("{s}{s}", .{ if (named == 0) " \u{00B7} " else ", ", word }) catch {};
        named += 1;
    }
    return wr.buffered();
}

/// Build the tile for generator `bi` the agent holds into `parent`, keyed by the building's id.
/// `act` picks the item letters of the cost and yield; `hide` the hide corner and the look.
/// Returns the tile (whose own `clicked` is false: the tile collects on its own) and whether it
/// asked for the recipe dialog. Null when `bi` is no generator or the agent does not hold it.
pub fn generatorTile(parent: El, world: *const World, e: Entity, act: u8, bi: u16, density: action_tile.Density, hide: action_tile.Hide) !?Generated {
    const ctx = parent.ctx;
    const cat = &ctx.res.game.catalog;
    const b = &cat.buildings[bi];
    if (!b.isGenerator()) return null;
    const holdings = ha.sim.rules.effects.holdingsOf(world, e) orelse return null;
    if (!holdings.hasBuilding(cat, bi)) return null;
    const none = comp.Generators{};
    const state = world.get(e, comp.Generators) orelse &none;
    const choosable = b.recipes.len > 1;

    // The recipe it runs, quoted on its running terms; an empty generator (or one whose recipe
    // cannot run) asks for a recipe instead.
    const running: ?struct { ai: u16, q: comp.Quotes.Generator, verb: Verb } = blk: {
        const ai = capital.attachedOf(cat, state, bi) orelse break :blk null;
        const quotes = world.get(e, comp.Quotes) orelse break :blk null;
        const q = quotes.generators[ai] orelse break :blk null;
        const verb = capital.runningTerms(world, e, cat, ctx.res.game.sim.difficulty, ai) orelse break :blk null;
        break :blk .{ .ai = ai, .q = q, .verb = verb };
    };

    const r = running orelse {
        var note_buf: [160]u8 = undefined;
        const tile = try action_tile.tile(parent, b.id, b.name, .{ .label = "EMPTY", .empty = true }, "choose a recipe", reachLine(cat, act, bi, &note_buf), "", null, "", true, null, density, hide);
        action_tile.place(tile, density);
        return .{ .tile = .{ .el = tile.el, .inner = tile.inner, .clicked = false, .hide_clicked = tile.hide_clicked }, .pick = tile.clicked };
    };

    const rec = &cat.actions[r.ai];
    var cost_buf: [64]u8 = undefined;
    var duration_buf: [12]u8 = undefined;
    var yield_buf: [48]u8 = undefined;
    const duration = std.mem.print(&duration_buf, "{d:.0}h", .{r.verb.consumes.hours}) catch "?";
    const yield = info.yieldOf(cat, act, &yield_buf, &r.verb, 1);
    const progress: ?f32 = if (r.q.standing == .charging) r.q.fraction() else null;
    const tile = try action_tile.tile(
        parent,
        b.id,
        b.name,
        .{
            .label = rec.name,
            .name = ctx.arena.print("{s} runs {s} \u{00B7} choose a recipe", .{ b.name, rec.name }) catch rec.name,
            .fixed = !choosable,
        },
        stateWord(r.q),
        cycleCost(cat, act, &cost_buf, &r.verb),
        duration,
        yield.kind,
        yield.text,
        r.q.ready(),
        progress,
        density,
        hide,
    );
    action_tile.place(tile, density);

    // Nested control, anchored out of flow in the lower-right corner so it never grows the tile.
    // Right/bottom padding mirror the tile's inner padding (12 x 6 regular, 8 x 5 compact, with
    // the box's 1px bottom inset), aligning the label with the content edge. Pointer hit testing
    // targets this topmost child, but its click (and Enter/Space on its focus) still bubbles to
    // the tile, which ran its lifecycle first; `toggleAndCollect` resolves the two in order.
    const toggle = try tile.el.box("toggle", .{
        .anchor = .bottom_right, .w = .fit_children, .h = .fit_children, .flow = .{ .dir = .row },
    }, .{if (density == .compact) style.pad_each(8, 8, 4, 5) else style.pad_each(12, 12, 5, 6)});
    const mode = toggleAndCollect(tile.el, toggle, world, e, r.ai, b.name);
    const size: Style = if (density == .compact) .{ .font = 10 } else style.small;
    try toggle.label("label", mode_labels.get(mode), .{ size, if (hide == .hidden) hidden_mode_ink else mode_inks.get(mode) });
    return .{ .tile = .{ .el = tile.el, .inner = tile.inner, .clicked = false, .hide_clicked = tile.hide_clicked }, .pick = tile.slot_clicked };
}

/// The mode corner's text per mode.
pub const mode_labels = std.EnumArray(comp.Generators.Mode, []const u8).init(.{
    .on = "\u{25CF} ON",
    .auto = "\u{25C9} AUTO",
    .off = "\u{25CB} OFF",
});

/// The mode corner's inks: ON good, AUTO fg, OFF dim at rest; accent while hot in every mode.
pub const mode_inks = std.EnumArray(comp.Generators.Mode, Style).init(.{
    .on = .{ .ink = .good, .on = &.{.{ .when = .hot, .ink = .acc }} },
    .auto = .{ .ink = .fg, .on = &.{.{ .when = .hot, .ink = .acc }} },
    .off = .{ .ink = .dim, .on = &.{.{ .when = .hot, .ink = .acc }} },
});

/// A hidden tile's mode corner: dim in every mode, accent while hot.
pub const hidden_mode_ink = Style{ .ink = .dim, .on = &.{.{ .when = .hot, .ink = .acc }} };

/// Resolve one generator tile's activations once the tile (`action_tile.tile`, built and
/// lifecycle-run before this child existed) and its mode corner `toggle` stand. A click on the
/// toggle, a pointer release or Enter/Space on its focus, is routed to the toggle and bubbles
/// to the tile, so:
///
/// - the toggle writes `ToggleGenerator` on the click and reads the mode that intent asks for
///   (`Mode.next`) before its lifecycle publishes, so the accessible name and the label (from
///   the returned mode) are current on the click frame, as `tabs` and `rail` do; the handler
///   applies it before the next build;
/// - the flip is gated by the same `enabled` the lifecycle receives, so a click the lifecycle
///   would consume as disabled can never flip it;
/// - the toggle then consumes its click, and the tile is re-queried after it, as
///   `capital_row` does: only a click on the tile body writes `CollectGenerator`.
///
/// The corner is a button named for the generator and its mode (`Farm bed generator · auto`):
/// a three-way cycle has no `checked` to publish. Returns the mode after this frame's activation.
fn toggleAndCollect(tile: El, toggle: El, world: *const World, e: Entity, ai: u16, display_name: []const u8) comp.Generators.Mode {
    const ctx = toggle.ctx;
    // A generator can always be paused or resumed. The flip and the lifecycle share this gate.
    const enabled = true;
    const flip = enabled and toggle.query().clicked;
    if (flip) _ = ctx.res.game.events.writer(ha.sim.events.ToggleGenerator).push(.{ .agent = e, .ai = ai });
    const was = world.get(e, comp.Generators).?.mode[ai];
    const mode = if (flip) was.next() else was;
    const q = toggle.control(.{
        .enabled = enabled,
        .name = ctx.arena.print("{s} generator \u{00B7} {s}", .{ display_name, @tagName(mode) }) catch display_name,
        .role = .button,
        .ring = false, // the mode label lifts to accent
    });
    // The flip read exactly the activation the lifecycle reports.
    std.debug.assert(q.clicked == flip);
    _ = toggle.consume(.clicked);
    // The tile's lifecycle gated its own click on readiness (a disabled tile consumed it);
    // read it again now that the toggle has taken its click.
    if (tile.query().clicked) _ = ctx.res.game.events.writer(ha.sim.events.CollectGenerator).push(.{ .agent = e, .ai = ai });
    return mode;
}

// --- Tests: the toggle and the tile's collect, headless ---------------------------------------
// The headless replay rig has no font, so it cannot build the real tile's labels. The fixture
// stands in boxes for the tile and the toggle, runs the tile's lifecycle as `action_tile.tile`
// does (enabled while the generator is ready, before its toggle exists), then the real
// `toggleAndCollect` against a real world: synthetic pointer and keyboard input go through the
// router, hit testing and bubbling on stamped geometry.

const testing = std.testing;
const UiCtx = uic.UiCtx;
const Node = uic.Node;
const el = uic.elements;

const GenRig = struct {
    res: ha.res.Resources,
    arena: std.heap.ArenaAllocator,
    ui: UiCtx,
    driver: uic.FrameDriver,
    world: World,

    fn setUp(self: *GenRig) !void {
        self.res = uic.replay.headlessResources();
        self.res.game.catalog = try roster.load(testing.allocator, roster.shipped, null);
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        self.ui = UiCtx.init(&self.res, testing.allocator, self.arena.allocator());
        self.driver = uic.FrameDriver.init(&self.ui, &self.arena, testing.io, .none);
        self.world = try World.init(testing.allocator);
    }

    fn tearDown(self: *GenRig) void {
        self.world.deinit();
        self.ui.deinit();
        self.arena.deinit();
        self.res.game.catalog.deinit();
    }

    /// An agent owning one farm bed whose Tend garden is on and its cycle complete: ready to
    /// collect.
    fn gardener(self: *GenRig) GenFixture {
        const e = self.world.spawn(.{
            comp.Vigor{ .v = 10, .max = 10 },
            comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0 },
            comp.InventoryBiomass{ .v = 10 },
            comp.Buildings{},
            comp.Generators{},
            comp.Granted{},
            comp.Condition{},
            comp.Quotes{},
        });
        const cat = &self.res.game.catalog;
        const ai: u16 = cat.actionIndex("tend_garden").?;
        self.world.get(e, comp.Buildings).?.count[cat.buildingIndex("farm_bed").?] = 1;
        self.world.get(e, comp.Generators).?.progress[ai] = 1e9;
        self.world.get(e, comp.Generators).?.mode[ai] = .on;
        ha.sim.ecs.run(&self.world, &self.res.game, ha.sim.systems.quotes.quotes);
        return .{ .world = &self.world, .e = e, .ai = ai };
    }
};

/// A 300x75 Act I tile at the origin with its toggle in the lower-right 60x27 corner.
const GenFixture = struct {
    world: *World,
    e: Entity,
    ai: u16,
    tile_key: u64 = 0,
    toggle_key: u64 = 0,
    /// The mode `toggleAndCollect` returned, the one the corner's label reads.
    shown: comp.Generators.Mode = .on,
    /// The click the tile's own lifecycle reported (before its toggle was built).
    tile_lifecycle_click: bool = false,
    /// The tile's click once the toggle resolved, the one that decides a collect.
    tile_collect_click: bool = false,
    /// Whether the tile carries a hide corner in its top-right 60x20, built before the toggle
    /// as `action_tile.tile` builds it.
    with_hide: bool = false,
    hide_key: u64 = 0,
    /// The hide corner's click, as `action_tile.hideControl` reports it.
    hide_click: bool = false,

    fn place(parent: El, id: []const u8, x: f32, y: f32, w: f32, h: f32) !El {
        return (try parent.div(id))
            .with_layout(.top_left)
            .with_offset(x, y)
            .with_size(.{ .fixed = w }, .{ .fixed = h });
    }

    pub fn build(self: *GenFixture, ctx: *UiCtx) anyerror!uic.Trees {
        const root = try el.root(ctx, "root");
        const tile = try place(root, "tile", 0, 0, 300, 75);
        const ready = self.world.get(self.e, comp.Quotes).?.generators[self.ai].?.ready();
        self.tile_lifecycle_click = tile.control(.{ .enabled = ready, .name = "Garden bed", .role = .tile }).clicked;
        if (self.with_hide) {
            const corner = try place(tile, "hide", 240, 0, 60, 20);
            self.hide_click = action_tile.hideControl(corner, "Garden bed", .shown);
            self.hide_key = corner.get().key;
        }
        const toggle = try place(tile, "toggle", 240, 48, 60, 27);
        self.shown = toggleAndCollect(tile, toggle, self.world, self.e, self.ai, "Garden bed");
        self.tile_collect_click = tile.query().clicked;
        self.tile_key = tile.get().key;
        self.toggle_key = toggle.get().key;
        // The next frame's handler stage, as the host runs it between builds, so a test reads
        // the world the next build sees.
        ctx.res.game.events.update();
        ha.sim.ecs.run(self.world, &ctx.res.game, ha.sim.systems.generators.generators_toggle);
        ha.sim.ecs.run(self.world, &ctx.res.game, ha.sim.systems.generators.generators_collect);
        ha.sim.ecs.run(self.world, &ctx.res.game, ha.sim.systems.quotes.quotes);
        const out = try ctx.arena.alloc(*Node, 1);
        out[0] = root.get();
        return out;
    }

    fn mode(self: *const GenFixture) comp.Generators.Mode {
        return self.world.get(self.e, comp.Generators).?.mode[self.ai];
    }

    /// A collect restarts the cycle; an uncollected bed keeps its full progress.
    fn collected(self: *const GenFixture) bool {
        return self.world.get(self.e, comp.Generators).?.progress[self.ai] == 0;
    }
};

fn genClick(r: *uic.Replay, x: f32, y: f32) !void {
    try r.frame(&.{ .{ .pointer_press = .{ .x = x, .y = y } }, .{ .pointer_release = .{ .x = x, .y = y } } });
}

test "generator: a pointer click on the toggle toggles once and does not collect" {
    var rig: GenRig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var fx = rig.gardener();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(GenFixture, &fx));
    try r.idle(1);

    try genClick(&r, 270, 73);
    try testing.expect(fx.mode() == .auto and fx.shown == .auto);
    // The click reached the ready tile's lifecycle by bubbling; the toggle took it back first.
    try testing.expect(fx.tile_lifecycle_click);
    try testing.expect(!fx.tile_collect_click);
    try testing.expect(!fx.collected());
    try testing.expectEqual(@as(?u64, fx.toggle_key), rig.ui.focusedKey());

    // The next click turns it off, the one after back on (a full cycle is ready again); none
    // collects.
    try genClick(&r, 270, 73);
    try testing.expect(fx.mode() == .off and fx.shown == .off);
    try genClick(&r, 270, 73);
    try testing.expect(fx.mode() == .on and fx.shown == .on);
    try testing.expect(!fx.collected());
    try r.idle(1);
    try testing.expect(fx.mode() == .on and !fx.collected()); // exactly once per click
}

test "generator: a pointer click on the tile body collects and does not toggle" {
    var rig: GenRig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var fx = rig.gardener();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(GenFixture, &fx));
    try r.idle(1);

    try genClick(&r, 50, 30);
    try testing.expect(fx.tile_collect_click);
    try testing.expect(fx.collected());
    try testing.expect(fx.mode() == .on and fx.shown == .on);
    try testing.expect(rig.world.get(fx.e, comp.InventoryFood).?.v > 0);
}

test "generator: a click on the hide corner neither collects nor toggles" {
    var rig: GenRig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var fx = rig.gardener();
    fx.with_hide = true;
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(GenFixture, &fx));
    try r.idle(1);

    try genClick(&r, 270, 10);
    try testing.expect(fx.hide_click);
    // The click bubbled to the ready tile's lifecycle; the corner took it back first.
    try testing.expect(fx.tile_lifecycle_click and !fx.tile_collect_click);
    try testing.expect(!fx.collected());
    try testing.expect(fx.mode() == .on and fx.shown == .on);
    try testing.expectEqual(@as(?u64, fx.hide_key), rig.ui.focusedKey());
    const n = rig.res.semantics.find(fx.hide_key).?;
    try testing.expectEqual(uic.SemanticRole.button, n.role);
    try testing.expectEqualStrings("Hide Garden bed", n.label.slice());

    // The body still collects.
    try genClick(&r, 50, 30);
    try testing.expect(!fx.hide_click and fx.collected());
}

test "generator: Tab to the toggle and Enter toggles it and does not collect" {
    var rig: GenRig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var fx = rig.gardener();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(GenFixture, &fx));
    try r.idle(1);

    // The ready tile is the first stop, the toggle the second.
    try r.frame(&.{.{ .key_press = .{ .key = .tab } }});
    try testing.expectEqual(@as(?u64, fx.tile_key), rig.ui.focusedKey());
    try r.frame(&.{.{ .key_press = .{ .key = .tab } }});
    try testing.expectEqual(@as(?u64, fx.toggle_key), rig.ui.focusedKey());

    try r.frame(&.{.{ .key_press = .{ .key = .return_key } }});
    try testing.expect(fx.mode() == .auto and fx.shown == .auto);
    try testing.expect(fx.tile_lifecycle_click and !fx.tile_collect_click);
    try testing.expect(!fx.collected());
    try testing.expectEqual(@as(?u64, fx.toggle_key), rig.ui.focusedKey());

    // Space as well: off, still uncollected, focus kept.
    try r.frame(&.{.{ .key_press = .{ .key = .space } }});
    try testing.expect(fx.mode() == .off and fx.shown == .off and !fx.collected());
    try testing.expectEqual(@as(?u64, fx.toggle_key), rig.ui.focusedKey());
}

test "generator: the published name carries the mode the label shows on the toggle frame" {
    var rig: GenRig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var fx = rig.gardener();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(GenFixture, &fx));
    try r.idle(1);
    {
        const n = rig.res.semantics.find(fx.toggle_key).?;
        try testing.expect(fx.shown == .on);
        try testing.expectEqual(uic.SemanticRole.button, n.role);
        try testing.expectEqualStrings("Garden bed generator \u{00B7} on", n.label.slice());
    }

    // The label reads `fx.shown`; the snapshot published on the same frame agrees with it, and
    // a three-way cycle publishes no `checked`.
    const want = [_]struct { comp.Generators.Mode, []const u8 }{
        .{ .auto, "Garden bed generator \u{00B7} auto" },
        .{ .off, "Garden bed generator \u{00B7} off" },
        .{ .on, "Garden bed generator \u{00B7} on" },
    };
    for (want) |w| {
        try genClick(&r, 270, 73);
        const n = rig.res.semantics.find(fx.toggle_key).?;
        try testing.expect(fx.shown == w[0]);
        try testing.expectEqualStrings(w[1], n.label.slice());
        try testing.expect(!n.state.checked and !rig.ui.interactionOf(fx.toggle_key).checked);
    }
}
