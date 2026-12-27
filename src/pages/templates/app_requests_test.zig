//! What the UI asks of the app, headless through the replay rig: the title's Quit asks the game
//! to close by writing `AppQuit`, once. The rig opens the real font (SDL_ttf needs no window)
//! and builds the real title page; the synthetic click goes through the router onto the
//! control's stamped geometry, found by its accessible name.

const std = @import("std");
const ha = @import("ha");
const uic = ha.ui_client;
const style = uic.style;
const title = @import("../title.zig");

const testing = std.testing;
const AppQuit = ha.sim.events.AppQuit;

/// The title page over an empty world.
const Fixture = struct {
    world: *const ha.sim.ecs.World,

    pub fn build(self: *Fixture, ctx: *uic.UiCtx) anyerror!uic.Trees {
        return title.ui_title(ctx, self.world);
    }
};

const Rig = struct {
    fonts: ha.font.Fonts,
    res: ha.sim.Resources,
    world: ha.sim.ecs.World,
    arena: std.heap.ArenaAllocator,
    ui: uic.UiCtx,
    driver: uic.FrameDriver,
    fx: Fixture,

    fn setUp(self: *Rig) !void {
        try ha.sdl.ttf.init();
        self.fonts = try ha.font.Fonts.init(testing.allocator, ha.assets.font, style.default_font);
        self.res = uic.replay.headlessResources();
        self.res.font = &self.fonts;
        self.world = try ha.sim.ecs.World.init(testing.allocator);
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        self.ui = uic.UiCtx.init(&self.res, testing.allocator, self.arena.allocator());
        self.driver = uic.FrameDriver.init(&self.ui, &self.arena, testing.io, .none);
        self.fx = .{ .world = &self.world };
    }

    fn tearDown(self: *Rig) void {
        self.ui.deinit();
        self.arena.deinit();
        self.world.deinit();
        self.fonts.deinit();
        ha.sdl.ttf.quit();
    }

    /// Click the centre of the control named `name`.
    fn click(self: *Rig, r: *uic.Replay, name: []const u8) !void {
        const node = for (self.ui.inner.semantics.snapshot()) |n| {
            if (std.mem.eql(u8, n.labelText(), name)) break n;
        } else return error.NoSuchControl;
        const box = self.ui.rectOf(node.key) orelse return error.NotStamped;
        const x = box.x + box.w / 2;
        const y = box.y + box.h / 2;
        try r.frame(&.{ .{ .pointer_press = .{ .x = x, .y = y } }, .{ .pointer_release = .{ .x = x, .y = y } } });
    }

    /// How many `AppQuit` the build has written.
    fn quits(self: *const Rig) usize {
        var cursor: u64 = 0;
        const reader = self.res.events.readerAt(AppQuit, &cursor);
        var n: usize = 0;
        while (reader.next()) |_| n += 1;
        return n;
    }
};

test "title: Quit asks the game to close, once" {
    var rig: Rig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(Fixture, &rig.fx));
    try r.frame(&.{.{ .resize = .{ .logical_w = 1000, .logical_h = 760 } }});
    try r.idle(2);
    try testing.expectEqual(@as(usize, 0), rig.quits());
    try rig.click(&r, "Quit");
    try testing.expectEqual(@as(usize, 1), rig.quits());
    try r.idle(2);
    try testing.expectEqual(@as(usize, 1), rig.quits());
}
