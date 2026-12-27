//! The screens' state: which screen shows, the fade between two, the act curtain and the session
//! menu over the run, and each scene's clock. It is the UI's own. `Session` is the context's
//! (`ctx.inner.session`), so it lives as long as the context; the rest is pooled on the root of
//! the screen it belongs to (`rootState`), so it starts fresh when that screen appears and is
//! pruned when it leaves.

const std = @import("std");
const ui = @import("ui");
const cb = @import("./ctx_binding.zig");

/// Which top-level screen shows: the title screen before a run, the arrival scene between New
/// game and the run, the game, or the thank-you the demo ends on.
pub const Route = enum { title, arrival, game, thanks };

/// Where a fade leads: the screen change that happens in the dark.
pub const Transition = enum {
    /// The title's New game: to the arrival scene.
    arrival,
    /// The arrival's Begin: the run begins.
    run,
    /// The Act I curtain's Continue: into Act II.
    act_two,
    /// The Act I curtain's Continue in the demo: to the thank-you.
    thanks,
    /// The thank-you's Title: back to the title screen.
    title,
};

/// The fade between a scene and what comes next. The screen darkens (`out`), the change it
/// was leading to happens while it is dark, and the new screen comes up out of it (`in`).
/// `level` is the depth, 0 clear to 1 dark. Real time, not simulation time: it runs while
/// the world is paused.
pub const FadeState = struct {
    pub const Dir = enum { idle, out, in };
    /// Seconds to darken, to clear, and to clear after the curtain's cut to dark.
    pub const out_s: f32 = 0.4;
    pub const in_s: f32 = 0.7;
    pub const curtain_in_s: f32 = 1.2;

    level: f32 = 0,
    dir: Dir = .idle,
    /// Seconds the current `in` takes.
    clear_s: f32 = in_s,
    pending: ?Transition = null,

    /// Darken toward `next`. A fade already leading somewhere keeps its destination, so a
    /// second click changes nothing; one that was clearing turns around from where it is.
    pub fn to(self: *FadeState, next: Transition) void {
        if (self.pending != null) return;
        self.pending = next;
        self.dir = .out;
    }

    /// Cut to dark and clear over `seconds`: for a change that has already happened.
    pub fn dip(self: *FadeState, seconds: f32) void {
        self.* = .{ .level = 1, .dir = .in, .clear_s = seconds };
    }

    /// Advance by `dt` real seconds. Returns the transition to make now, on the frame the
    /// dark is whole; null otherwise. With `reduced_motion` there is no fade: a pending
    /// transition is returned at once and the screen stays clear.
    pub fn advance(self: *FadeState, dt: f32, reduced_motion: bool) ?Transition {
        if (reduced_motion) {
            const next = self.pending;
            self.* = .{};
            return next;
        }
        switch (self.dir) {
            .idle => {},
            .out => {
                self.level += @max(0, dt) / out_s;
                if (self.level >= 1) {
                    const next = self.pending;
                    self.* = .{ .level = 1, .dir = .in };
                    return next;
                }
            },
            .in => {
                self.level -= @max(0, dt) / self.clear_s;
                if (self.level <= 0) self.* = .{};
            },
        }
        return null;
    }
};

/// The Act I curtain, the UI's response to `ActEnded`. The page build hears the event with its
/// own cursor (`heard`) and opens it; opening pauses the simulation and remembers whether it
/// was already paused, so the world, which has already crossed into the next act, holds still
/// while the player reads. Dismissing (the last beat's Continue) restores the prior pause state,
/// and the next frame routes to the live act.
pub const CurtainState = struct {
    open: bool = false,
    restore_paused: bool = false,
    /// The `ActEnded` cursor: past the last event the build heard.
    heard: u64 = 0,

    /// Open and pause (`paused` is the simulation's, `Time.paused`), remembering the prior pause
    /// state. True when this call opened it; open already is a no-op.
    pub fn show(self: *CurtainState, paused: *bool) bool {
        if (self.open) return false;
        self.restore_paused = paused.*;
        self.open = true;
        paused.* = true;
        return true;
    }

    /// Close and restore the pause state `show` remembered.
    pub fn dismiss(self: *CurtainState, paused: *bool) void {
        self.open = false;
        paused.* = self.restore_paused;
    }

    /// Closed, as before a run, with the cursor kept so an event already heard is not heard again.
    pub fn reset(self: *CurtainState) void {
        self.* = .{ .heard = self.heard };
    }
};

/// Whether the session menu is open over the run. Opening pauses the simulation and remembers
/// whether it was already paused; dismissing restores that prior state, while RESUME explicitly
/// unpauses. What the open menu shows is `MenuState`, on the dialog's own root.
pub const MenuOpen = struct {
    open: bool = false,
    restore_paused: bool = false,

    /// Open and pause (`paused` is the simulation's, `Time.paused`); open already is a no-op.
    pub fn show(self: *MenuOpen, paused: *bool) void {
        if (self.open) return;
        self.restore_paused = paused.*;
        self.open = true;
        paused.* = true;
    }

    pub fn dismiss(self: *MenuOpen, paused: *bool) void {
        self.open = false;
        paused.* = self.restore_paused;
    }

    pub fn resumeGame(self: *MenuOpen, paused: *bool) void {
        self.open = false;
        paused.* = false;
        self.restore_paused = false;
    }
};

/// The UI's cursors on the save handlers' events, each past the last one it heard. A slot click
/// in the session menu or the title's Continue writes `RunSave` or `RunLoad`, the tick carries it
/// out (`sim/systems/save.zig`), and the page build hears `RunSaveSuccess`, `RunLoadSuccess` and
/// their failures after it (`pages/root.zig`'s `hearSaves`).
pub const SavesHeard = struct {
    saved: u64 = 0,
    save_failed: u64 = 0,
    loaded: u64 = 0,
    load_failed: u64 = 0,
};

/// What decides which screen is built, read before any node of the frame exists: the route, the
/// fade, the curtain and the menu over the run, and the cursors on what the build hears.
pub const Session = struct {
    /// The top-level screen. A launch opens on the title; New game routes to the arrival
    /// scene, and its Begin to the game.
    route: Route = .title,
    /// The fade between a scene and what comes next; `build_ui` advances it and makes the
    /// change it leads to.
    fade: FadeState = .{},
    /// The act curtain over the live world, opened by the page build on `ActEnded`.
    curtain: CurtainState = .{},
    menu: MenuOpen = .{},
    saves_heard: SavesHeard = .{},
    /// The event-log lines already announced (`Log.pushed` when last read); null before the
    /// first page reads the log, which then announces only its newest line.
    log_heard: ?u64 = null,
};

/// The session menu's screens (`menu.html`). `overwrite` confirms a save over a filled slot.
pub const MenuScreen = enum { menu, save, load, settings, quit, overwrite };

/// What the open session menu shows, on the dialog's root: `screen` its sub-screen,
/// `overwrite_slot` the filled slot the overwrite screen asks about, and `flash` the one-shot
/// note a save or load leaves on the menu screen. The dialog clears it on the frame it closes, so
/// a menu that reopens at once opens on the menu screen.
pub const MenuState = struct {
    /// The note a save the run cannot take leaves on the menu.
    pub const cannot_save = "Cannot save now.";

    screen: MenuScreen = .menu,
    overwrite_slot: ?u8 = null,
    flash_buf: [40]u8 = @splat(0),
    flash_len: u8 = 0,

    pub fn init() MenuState {
        return .{};
    }

    /// The one-shot note, if a save or load left one.
    pub fn flash(self: *const MenuState) ?[]const u8 {
        return if (self.flash_len == 0) null else self.flash_buf[0..self.flash_len];
    }

    /// Leave a one-shot note for the menu screen (cut to the buffer).
    pub fn setFlash(self: *MenuState, text: []const u8) void {
        const n = @min(text.len, self.flash_buf.len);
        @memcpy(self.flash_buf[0..n], text[0..n]);
        self.flash_len = @intCast(n);
    }
};

/// The clock of a scene (the arrival, the curtain's shelter, the thank-you), on the scene's
/// root: the real time it has been showing. A scene is a pure function of it, so a pinned time
/// reproduces the frame.
pub const SceneState = struct {
    seconds: f32 = 0,
};

/// The title screen's own screens (`title.html`): the menu, the settings panel, the credits.
pub const TitleScreen = enum { menu, settings, credits };

/// The title screen's state, on the title's root. `attract_s` is the real time the title has
/// been showing; the canned attract loop behind the menu is a pure function of it, so a fixture
/// that pins it gets the same frame every launch.
pub const TitleState = struct {
    screen: TitleScreen = .menu,
    attract_s: f32 = 0,

    pub fn init() TitleState {
        return .{};
    }
};

test "FadeState darkens, hands over its transition once in the dark, and clears" {
    var f = FadeState{};
    try std.testing.expectEqual(@as(?Transition, null), f.advance(1, false));
    f.to(.run);
    // A second request while leaving does not change where it leads.
    f.to(.title);
    try std.testing.expectEqual(@as(?Transition, null), f.advance(FadeState.out_s * 0.5, false));
    try std.testing.expect(f.level > 0.4 and f.level < 0.6);
    try std.testing.expectEqual(@as(?Transition, .run), f.advance(FadeState.out_s, false));
    try std.testing.expectEqual(@as(f32, 1), f.level);
    try std.testing.expectEqual(FadeState.Dir.in, f.dir);
    // It is handed over once.
    try std.testing.expectEqual(@as(?Transition, null), f.advance(FadeState.in_s * 0.5, false));
    try std.testing.expect(f.level > 0.4 and f.level < 0.6);
    try std.testing.expectEqual(@as(?Transition, null), f.advance(FadeState.in_s, false));
    try std.testing.expectEqual(FadeState{}, f);
}

test "FadeState: a fade that was clearing turns around from where it is" {
    var f = FadeState{};
    f.dip(FadeState.curtain_in_s);
    try std.testing.expectEqual(@as(f32, 1), f.level);
    _ = f.advance(FadeState.curtain_in_s * 0.75, false);
    const level = f.level;
    f.to(.act_two);
    try std.testing.expectEqual(level, f.level);
    try std.testing.expectEqual(FadeState.Dir.out, f.dir);
}

test "FadeState: under reduced motion the transition is immediate and nothing darkens" {
    var f = FadeState{};
    f.to(.arrival);
    try std.testing.expectEqual(@as(?Transition, .arrival), f.advance(0.016, true));
    try std.testing.expectEqual(FadeState{}, f);
    f.dip(1);
    try std.testing.expectEqual(@as(?Transition, null), f.advance(0.016, true));
    try std.testing.expectEqual(@as(f32, 0), f.level);
}

test "the menu and the curtain pause on opening and put the pause back as they found it" {
    var paused = false;
    var menu = MenuOpen{};
    menu.show(&paused);
    try std.testing.expect(menu.open and paused);
    menu.show(&paused); // open already
    menu.dismiss(&paused);
    try std.testing.expect(!menu.open and !paused);

    // Over a run the player had paused, dismissing leaves it paused; RESUME unpauses.
    paused = true;
    menu.show(&paused);
    menu.dismiss(&paused);
    try std.testing.expect(paused);
    menu.show(&paused);
    menu.resumeGame(&paused);
    try std.testing.expect(!menu.open and !paused);

    var curtain = CurtainState{ .heard = 4 };
    try std.testing.expect(curtain.show(&paused));
    try std.testing.expect(!curtain.show(&paused));
    try std.testing.expect(paused);
    curtain.dismiss(&paused);
    try std.testing.expect(!curtain.open and !paused);
    _ = curtain.show(&paused);
    curtain.reset();
    try std.testing.expectEqual(CurtainState{ .heard = 4 }, curtain);
}

test "a root's state persists while acquired and starts fresh after a frame without; the session is the context's" {
    var res: cb.Resources = .{};
    var u = cb.UiCtx.init(&res, std.testing.allocator, undefined);
    defer u.deinit();
    try std.testing.expectEqual(Route.title, u.inner.session.route);

    u.beginFrame();
    u.inner.session.route = .game;
    cb.rootState(&u, "thanks", SceneState).seconds = 3;
    u.endFrame();

    u.beginFrame();
    try std.testing.expectEqual(@as(f32, 3), cb.rootState(&u, "thanks", SceneState).seconds);
    u.endFrame();

    // A frame that does not acquire the scene's state prunes it; the session is untouched.
    u.beginFrame();
    u.endFrame();

    u.beginFrame();
    try std.testing.expectEqual(Route.game, u.inner.session.route);
    try std.testing.expectEqual(@as(f32, 0), cb.rootState(&u, "thanks", SceneState).seconds);
    u.endFrame();
}
