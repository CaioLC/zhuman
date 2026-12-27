//! The web addresses on the thank-you and in the title's credits, headless through the replay
//! rig: a click on an address (or Enter on it, focused) asks the host to open exactly that
//! address, once, by writing `UrlOpen`; a click elsewhere asks for nothing; the caption's address answers nothing
//! until it has typed out; and a click on the sky's address does not skip the scene. The rig
//! opens the real font (SDL_ttf needs no window) and builds the real thank-you page and title
//! screen; synthetic clicks go through the router onto the controls' stamped geometry, found by
//! their accessible names.

const std = @import("std");
const ha = @import("ha");
const uic = ha.ui_client;
const style = uic.style;
const thanks = @import("../thanks.zig");
const title_screen = @import("./title_screen.zig");

/// The thank-you's clock and the title's state, each on its screen's root.
fn sceneState(ui: *uic.UiCtx) *uic.UiState.SceneState {
    return uic.rootState(ui, thanks.root_id, uic.UiState.SceneState);
}
fn titleState(ui: *uic.UiCtx) *uic.UiState.TitleState {
    return uic.rootState(ui, title_id, uic.UiState.TitleState);
}
const title_id = "title";

const testing = std.testing;
const UrlOpen = ha.sim.events.UrlOpen;

const subscribe = "https://substack.com/@humanactiongame";
const disclosure = "https://0rwx.com/";

/// The thank-you page, or the title screen on its credits.
const Fixture = struct {
    title: bool = false,

    pub fn build(self: *Fixture, ctx: *uic.UiCtx) anyerror!uic.Trees {
        if (!self.title) return thanks.ui_thanks(ctx);
        const r = try title_screen.title_screen(ctx, title_id, .{
            .stocks = &.{}, .run = "", .strip_signal = "", .strip_copy = "", .work = &.{}, .rail = &.{}, .log = &.{},
        }, false);
        return uic.oneRoot(ctx.arena, r.root);
    }
};

const Rig = struct {
    fonts: ha.font.Fonts,
    res: ha.sim.Resources,
    arena: std.heap.ArenaAllocator,
    ui: uic.UiCtx,
    driver: uic.FrameDriver,
    fx: Fixture = .{},
    /// The rig's cursor on `UrlOpen`, and the last one it heard.
    urls_heard: u64 = 0,
    last: UrlOpen = .{},

    fn setUp(self: *Rig) !void {
        try ha.sdl.ttf.init();
        self.fonts = try ha.font.Fonts.init(testing.allocator, ha.assets.font, style.default_font);
        self.res = uic.replay.headlessResources();
        self.res.font = &self.fonts;
        self.arena = std.heap.ArenaAllocator.init(testing.allocator);
        self.ui = uic.UiCtx.init(&self.res, testing.allocator, self.arena.allocator());
        self.driver = uic.FrameDriver.init(&self.ui, &self.arena, testing.io, .none);
        self.fx = .{};
        self.urls_heard = 0;
        self.last = .{};
    }

    fn tearDown(self: *Rig) void {
        self.ui.deinit();
        self.arena.deinit();
        self.fonts.deinit();
        ha.sdl.ttf.quit();
    }

    /// The window at the prototype's size, then two frames, so the controls are stamped.
    fn open(self: *Rig, r: *uic.Replay) !void {
        _ = self;
        try r.frame(&.{.{ .resize = .{ .logical_w = 1000, .logical_h = 760 } }});
        try r.idle(2);
    }

    fn node(self: *Rig, name: []const u8) ?uic.SemanticNode {
        for (self.ui.inner.semantics.snapshot()) |n| if (std.mem.eql(u8, n.labelText(), name)) return n;
        return null;
    }

    fn rect(self: *Rig, name: []const u8) !uic.Rect {
        const n = self.node(name) orelse return error.NoSuchControl;
        return self.ui.rectOf(n.key) orelse error.NotStamped;
    }

    fn clickAt(_: *Rig, r: *uic.Replay, x: f32, y: f32) !void {
        try r.frame(&.{ .{ .pointer_press = .{ .x = x, .y = y } }, .{ .pointer_release = .{ .x = x, .y = y } } });
    }

    fn click(self: *Rig, r: *uic.Replay, name: []const u8) !void {
        const b = try self.rect(name);
        try self.clickAt(r, b.x + b.w / 2, b.y + b.h / 2);
    }

    /// The address asked for since the last look, heard as the host hears it, and two more
    /// frames that must not ask again.
    fn takeOnce(self: *Rig, r: *uic.Replay) !?[:0]const u8 {
        const got = try self.asked();
        try r.idle(2);
        try testing.expect(try self.asked() == null);
        return got;
    }

    /// The address of the one `UrlOpen` written since the last look, or null for none. More
    /// than one is a failure: an activation asks once.
    fn asked(self: *Rig) !?[:0]const u8 {
        const reader = self.res.events.readerAt(UrlOpen, &self.urls_heard);
        var n: usize = 0;
        while (reader.next()) |ev| : (n += 1) self.last = ev;
        try testing.expect(n <= 1);
        return if (n == 0) null else self.last.url();
    }
};

test "web link: the thank-you's caption address opens once it has typed out, and only then" {
    var rig: Rig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(Fixture, &rig.fx));

    // Played out: the caption has typed itself out, and its address is a link.
    sceneState(&rig.ui).seconds = 40;
    try rig.open(&r);
    const at = try rig.rect(subscribe);

    // Back to while the address is still typing: no control, and a click where it will be
    // asks for nothing (and, being on the footer, skips nothing either).
    sceneState(&rig.ui).seconds = 16 + 1.4 + 2.5;
    try r.idle(2);
    try testing.expect(rig.node(subscribe) == null);
    try rig.clickAt(&r, at.x + at.w / 4, at.y + at.h / 2);
    try testing.expectEqual(@as(?[:0]const u8, null), try rig.takeOnce(&r));

    // Typed out: a click on it asks for exactly its address, once.
    sceneState(&rig.ui).seconds = 40;
    try r.idle(2);
    try rig.click(&r, subscribe);
    try testing.expectEqualStrings(subscribe, (try rig.takeOnce(&r)).?);

    // A click on the words before it asks for nothing.
    try rig.clickAt(&r, at.x - 40, at.y + at.h / 2);
    try testing.expectEqual(@as(?[:0]const u8, null), try rig.takeOnce(&r));
}

test "web link: the thank-you's sky address opens without skipping the scene; the sky elsewhere skips and opens nothing" {
    var rig: Rig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(Fixture, &rig.fx));

    // The disclosure has risen (at 10, for 1.2s); the caption has not begun.
    sceneState(&rig.ui).seconds = 11.5;
    try rig.open(&r);
    try rig.click(&r, disclosure);
    try testing.expectEqualStrings(disclosure, (try rig.takeOnce(&r)).?);
    try testing.expectEqual(@as(f32, 11.5), sceneState(&rig.ui).seconds);

    // The sky well above the address: the scene skips to its end, and nothing opens.
    const at = try rig.rect(disclosure);
    try rig.clickAt(&r, at.x + at.w / 2, at.y - 6 * at.h);
    try testing.expectEqual(@as(?[:0]const u8, null), try rig.takeOnce(&r));
    try testing.expect(sceneState(&rig.ui).seconds > 20);
}

test "web link: before the sky's address has risen it is no link" {
    var rig: Rig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(Fixture, &rig.fx));
    sceneState(&rig.ui).seconds = 10.5;
    try rig.open(&r);
    try testing.expect(rig.node(disclosure) == null);
}

test "web link: Enter on the focused address opens it" {
    var rig: Rig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(Fixture, &rig.fx));
    sceneState(&rig.ui).seconds = 40;
    try rig.open(&r);
    const key = rig.node(disclosure).?.key;
    var tabs: usize = 0;
    while (!rig.ui.isFocused(key) and tabs < 8) : (tabs += 1) {
        try r.frame(&.{.{ .key_press = .{ .key = .tab } }});
        try r.frame(&.{.{ .key_release = .{ .key = .tab } }});
    }
    try testing.expect(rig.ui.isFocused(key));
    try r.frame(&.{.{ .key_press = .{ .key = .return_key } }});
    try r.frame(&.{.{ .key_release = .{ .key = .return_key } }});
    try testing.expectEqualStrings(disclosure, (try rig.takeOnce(&r)).?);
}

test "web link: the title's credits open the disclosure's address, and the words beside it open nothing" {
    var rig: Rig = undefined;
    try rig.setUp();
    defer rig.tearDown();
    rig.fx.title = true;
    titleState(&rig.ui).screen = .credits;
    var r = uic.Replay.init(&rig.driver, uic.replay.hostOf(Fixture, &rig.fx));
    try rig.open(&r);
    try rig.click(&r, disclosure);
    try testing.expectEqualStrings(disclosure, (try rig.takeOnce(&r)).?);
    try testing.expectEqual(uic.screens.TitleScreen.credits, titleState(&rig.ui).screen);

    const at = try rig.rect(disclosure);
    try rig.clickAt(&r, at.x - 20, at.y + at.h / 2);
    try testing.expectEqual(@as(?[:0]const u8, null), try rig.takeOnce(&r));
}
