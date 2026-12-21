//! The recipe dialog, headless through the replay rig with the real font (SDL_ttf needs no
//! window) and a software renderer over a surface for the yield icons, over a real world: an
//! agent whose shack runs Make rope bag, and who holds the wire snares. Synthetic clicks and keys go through the router onto the
//! rows' stamped geometry, found by their accessible names, and the next frame's handler stage
//! attaches what the dialog asked for.

const std = @import("std");
const ha = @import("ha");
const uic = ha.ui_client;
const style = uic.style;
const comp = ha.sim.comp;
const roster = ha.sim.formats.roster;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;
const Tag = ha.sim.ecs.Tag;
const holdings = ha.sim.queries.holdings;
const recipe_overlay = @import("./recipe_dialog.zig").recipe_overlay;

const testing = std.testing;

const RecipeFixture = struct {
    world: *World,
    e: Entity,
    /// The agent's shack.
    shack: Entity = 0,
    st: uic.UiState.RecipeState = .{},
    /// The dialog stood open after this frame's build.
    shown: bool = false,

    pub fn build(self: *RecipeFixture, ctx: *uic.UiCtx) anyerror!uic.Trees {
        const root = try recipe_overlay(ctx, self.world, self.e, &self.st);
        self.shown = root != null;
        // The next frame's handler stage, as the host runs it between builds.
        ctx.res.game.events.update();
        ha.sim.ecs.run(self.world, &ctx.res.game, ha.sim.systems.generators.generators_attach);
        const out = try ctx.arena.alloc(*uic.Node, if (root != null) 1 else 0);
        if (root) |r| out[0] = r;
        return out;
    }
};

const RecipeRig = struct {
    fonts: ha.font.Fonts,
    surface: ha.sdl.surface.Surface,
    renderer: ha.sdl.render.Renderer,
    res: ha.host.Resources,
    arena: std.heap.ArenaAllocator,
    ui: uic.UiCtx,
    driver: uic.FrameDriver,
    world: World,
    fx: RecipeFixture,

    fn setUp(self: *RecipeRig) !void {
        try ha.sdl.ttf.init();
        self.fonts = try ha.font.Fonts.init(testing.allocator, ha.assets.font, style.default_font);
        self.surface = try ha.sdl.surface.Surface.init(16, 16, .packed_argb_8_8_8_8);
        self.renderer = try ha.sdl.render.Renderer.initSoftwareRenderer(self.surface);
        self.res = uic.replay.headlessResources();
        self.res.platform.font = &self.fonts;
        self.res.platform.renderer = &self.renderer;
        self.res.game.catalog = try roster.load(testing.allocator, roster.shipped, null);
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        self.ui = uic.UiCtx.init(&self.res, testing.allocator, self.arena.allocator());
        self.driver = uic.FrameDriver.init(&self.ui, &self.arena, testing.io, .none);
        self.world = try World.init(testing.allocator);
        const cat = &self.res.game.catalog;
        const e = self.world.spawn(.{ comp.Vigor{ .v = 10, .max = 10 }, comp.Holdings{} });
        ha.sim.systems.stacks.set(&self.world, cat, e, .Shack, 1);
        ha.sim.systems.stacks.set(&self.world, cat, e, .WireSnares, 1);
        const shack = holdings.find(&self.world, e, .Shack).?;
        self.world.add(shack, comp.GeneratorRun{ .attached = slotOf(cat, "make_rope_bag") });
        self.fx = .{ .world = &self.world, .e = e, .shack = shack };
    }

    fn tearDown(self: *RecipeRig) void {
        self.world.deinit();
        self.ui.deinit();
        self.arena.deinit();
        self.res.game.catalog.deinit();
        self.renderer.deinit();
        self.surface.deinit();
        self.fonts.deinit();
        ha.sdl.ttf.quit();
    }

    /// Open the shack's dialog and run two frames, so the rows are stamped.
    fn open(self: *RecipeRig, r: *uic.Replay) !void {
        self.fx.st = .{ .open = true, .bi = @intFromEnum(Tag.Shack) };
        try r.idle(2);
    }

    fn node(self: *RecipeRig, name: []const u8) !uic.SemanticNode {
        for (self.res.semantics.snapshot()) |n| {
            if (std.mem.eql(u8, n.labelText(), name)) return n;
        }
        return error.NoSuchControl;
    }

    fn click(self: *RecipeRig, r: *uic.Replay, name: []const u8) !void {
        const box = self.ui.rectOf((try self.node(name)).key) orelse return error.NotStamped;
        const x = box.x + box.w / 2;
        const y = box.y + box.h / 2;
        try r.frame(&.{ .{ .pointer_press = .{ .x = x, .y = y } }, .{ .pointer_release = .{ .x = x, .y = y } } });
    }

    /// The id of the recipe the shack runs.
    fn attached(self: *RecipeRig) []const u8 {
        const slot = self.world.get(self.fx.shack, comp.GeneratorRun).?.attached.?;
        return self.world.get(self.fx.shack, comp.Generator).?.v[slot];
    }

    fn run(self: *RecipeRig) *comp.GeneratorRun {
        return self.world.get(self.fx.shack, comp.GeneratorRun).?;
    }
};

/// The place of recipe `id` in the shack's `Generator.v`.
fn slotOf(cat: *const roster.Catalog, id: []const u8) ?u8 {
    const gen = roster.find_good(cat, ha.sim.tag.Shack).?.component(comp.Generator).?;
    for (gen.v, 0..) |listed, i| if (std.mem.eql(u8, listed, id)) return @intCast(i);
    return null;
}

test "recipes: the dialog opens on the recipe running, one row per recipe the shack lists" {
    var rig: RecipeRig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(RecipeFixture, &rig.fx));
    try rig.open(&r);
    try testing.expect(rig.fx.shown);
    const cat = &rig.res.game.catalog;
    for (roster.find_good(cat, ha.sim.tag.Shack).?.component(comp.Generator).?.v) |id| _ = try rig.node(roster.find_recipe(cat, id).?.name);
    const running = try rig.node("Make rope bag");
    try testing.expect(running.state.selected);
    try testing.expectEqual(@as(?u64, running.key), rig.ui.focusedKey());
    try testing.expect(!(try rig.node("Make sandals")).state.selected);
}

test "recipes: a click on another recipe attaches it and closes; its cycle starts again in the generator's mode" {
    var rig: RecipeRig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    rig.run().progress = 7;
    rig.run().mode = .on;
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(RecipeFixture, &rig.fx));
    try rig.open(&r);

    try rig.click(&r, "Make sandals");
    try testing.expect(!rig.fx.st.open and !rig.fx.shown);
    try testing.expectEqualStrings("make_sandals", rig.attached());
    try testing.expectEqual(@as(f32, 0), rig.run().progress);
    try testing.expectEqual(comp.GeneratorRun.Mode.on, rig.run().mode);
}

test "recipes: a click on the recipe running, or Escape, closes without a change" {
    var rig: RecipeRig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(RecipeFixture, &rig.fx));
    try rig.open(&r);
    try rig.click(&r, "Make rope bag");
    try testing.expect(!rig.fx.st.open);
    try testing.expectEqual(@as(usize, 0), rig.res.game.events.len(ha.sim.events.GeneratorAttach));
    try testing.expectEqualStrings("make_rope_bag", rig.attached());

    try rig.open(&r);
    try r.frame(&.{.{ .key_press = .{ .key = .escape } }});
    try r.frame(&.{.{ .key_release = .{ .key = .escape } }});
    try testing.expect(!rig.fx.st.open);
    try testing.expectEqualStrings("make_rope_bag", rig.attached());
}

test "recipes: a generator with one recipe has no dialog" {
    var rig: RecipeRig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(RecipeFixture, &rig.fx));
    rig.fx.st = .{ .open = true, .bi = @intFromEnum(Tag.WireSnares) };
    try r.idle(1);
    try testing.expect(!rig.fx.st.open and !rig.fx.shown);
}
