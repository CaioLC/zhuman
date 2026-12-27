const std = @import("std");

const ha = @import("ha");

const ui_client = ha.ui_client;
const sdl = ha.sdl;
const pages = @import("./pages/root.zig");
const Resources = ha.sim.Resources;
const settings = ha.sim.formats.settings;

// CONFIGS
const fps = 60;

fn modifiersFromSdl(mod: sdl.keycode.KeyModifier) ui_client.Modifiers {
    return .{
        .shift = mod.left_shift or mod.right_shift or mod.level5_shift,
        .control = mod.left_control or mod.right_control,
        .alt = mod.left_alt or mod.right_alt,
        .gui = mod.left_gui or mod.right_gui,
        .caps_lock = mod.caps_lock,
        .num_lock = mod.num_lock,
        .scroll_lock = mod.scroll_lock,
        .mode = mod.mode,
    };
}

fn mouseIdentity(id: ?sdl.mouse.Id) ui_client.PointerId {
    const value = id orelse return .{ .kind = .mouse, .id = null };
    const kind: ui_client.PointerKind = if (value.value == sdl.mouse.Id.touch.value)
        .touch
    else if (value.value == sdl.mouse.Id.pen.value)
        .pen
    else
        .mouse;
    return .{ .kind = kind, .id = @intCast(value.value) };
}

fn pointerButton(button: sdl.mouse.Button) ?ui_client.PointerButton {
    return switch (button) {
        .left => .primary,
        .middle => .middle,
        .right => .secondary,
        .x1 => .aux1,
        .x2 => .aux2,
        else => null,
    };
}

fn syncMouseButtons(input: *ui_client.Input, state: sdl.mouse.ButtonFlags) void {
    input.syncButtonHeld(.primary, state.left);
    input.syncButtonHeld(.middle, state.middle);
    input.syncButtonHeld(.secondary, state.right);
    input.syncButtonHeld(.aux1, state.side1);
    input.syncButtonHeld(.aux2, state.side2);
}

/// Scale an incoming SDL pointer coordinate (window/logical space) into the UI's **device-px**
/// layout space: the layout, hit geometry, and drag math live in device pixels
/// (window coordinates × pixel density), while SDL delivers mouse/finger coordinates in window
/// coordinates, so every coordinate is multiplied by the frame's `pointer_scale` at this one
/// seam before it reaches the input model or hit-testing. A UI scale changes the logical space,
/// not this factor. At DPI 1 this is identity.
fn pointerAt(app: *App, x: f32, y: f32) ui_client.InputPoint {
    const s = app.ui.inner.metrics.pointer_scale;
    const k = if (s > 0) s else 1;
    return .{ .x = x * k, .y = y * k };
}

fn routePointerPress(app: *App, kind: ui_client.PointerKind, id: ?u64, position: ui_client.InputPoint) void {
    // Right after a resize the stamped rects are the previous size's, so do not
    // begin an activation against them — a press this frame would target stale geometry.
    if (app.driver.router.geometry_stale) return;
    app.driver.router.pointerPress(kind, id, position);
}

fn routePointerMotion(app: *App, kind: ui_client.PointerKind, id: ?u64, position: ui_client.InputPoint) void {
    app.driver.router.pointerMotion(kind, id, position);
}

fn routePointerRelease(app: *App, kind: ui_client.PointerKind, id: ?u64, position: ui_client.InputPoint) void {
    app.driver.router.pointerRelease(kind, id, position);
}

fn cancelPointerGesture(app: *App) void {
    app.driver.router.cancelGesture();
}

// END CONFIGS

// ---- SDL platform seam for the router -------------------------------------------------
// The one routing policy (`ui_client/route.zig`) reaches the clipboard and the end of the
// platform text-input session through an injectable `route.Platform`. The desktop host binds
// SDL to it; a headless test binds `route.Platform.none` or an in-memory stub. The window is
// the only state the vtable needs, so it is the opaque `ctx`.

fn sdlClipboardRead(ctx: ?*anyopaque, buf: []u8) ?[]const u8 {
    _ = ctx;
    if (!sdl.clipboard.hasText()) return null;
    const clip = sdl.clipboard.getText() catch return null;
    defer sdl.free(clip);
    const n = @min(buf.len, clip.len);
    @memcpy(buf[0..n], clip[0..n]);
    return buf[0..n];
}

fn sdlClipboardWrite(ctx: ?*anyopaque, text: [:0]const u8) bool {
    _ = ctx;
    sdl.clipboard.setText(text) catch return false;
    return true;
}

fn sdlStopTextInput(ctx: ?*anyopaque) void {
    const window: *sdl.video.Window = @ptrCast(@alignCast(ctx.?));
    sdl.keyboard.stopTextInput(window.*) catch {};
}

const sdl_platform_vtable: ui_client.RoutePlatform.VTable = .{
    .clipboard_read = sdlClipboardRead,
    .clipboard_write = sdlClipboardWrite,
    .stop_text_input = sdlStopTextInput,
};

fn sdlPlatform(window: *sdl.video.Window) ui_client.RoutePlatform {
    return .{ .ctx = window, .vtable = &sdl_platform_vtable };
}

const App = struct {
    /// The process's I/O, allocator and environment, from `main`'s `std.process.Init`, which
    /// owns them for the life of the program.
    io: std.Io,
    gpa: std.mem.Allocator,
    environ: *const std.process.Environ.Map,
    window: sdl.video.Window,
    renderer: sdl.render.Renderer,
    frame_capper: sdl.extras.FramerateCapper(f32),
    font: ha.font.Fonts,
    resources: Resources,
    world: ha.sim.ecs.World,
    frame_arena: std.heap.ArenaAllocator,
    ui: ui_client.UiCtx,
    /// The host frame driver — owns the one routing policy (`route.Router`) and runs the
    /// per-frame UI phase sequence (`frame.Driver.step`). Bound to `&ui`/`&frame_arena` in
    /// `setup`, after those fields have stable addresses.
    driver: ui_client.FrameDriver = undefined,
    platform_cursors: ui_client.PlatformCursors,
    /// Development frame capture (`HA_UI_PROFILE`): five-pass timings paired with per-pool /
    /// interaction / node state counts over one shared report window. Fed by the frame
    /// `sample` hook; a no-op unless the env switch is set and info logging is compiled in.
    ui_capture: ui_client.FrameCapture = .{},
    /// The once-only trigger for the development layout dump (`HA_LAYOUT_DUMP`).
    layout_dump: ui_client.layout_dump.Trigger = .{},
    /// Set once the renderer refuses the brightness lift's blend mode, so the warning logs once.
    brightness_refused: bool = false,
    /// The `assets/roster/` files' modification times; a change is reported to the simulation
    /// as `RosterChanged`, and the roster reloads in the next tick.
    roster_watch: ha.sim.kernel.reload.Watch(&ha.sim.formats.roster.file_paths) = .{},
    /// The per-user preference folder (`SDL_GetPrefPath`), which holds the saves and the
    /// settings file; null when there is none.
    pref_dir: ?std.Io.Dir = null,
    /// The settings file and when to write it (`settings.Store`); `setup` copies what it read
    /// into `resources.settings`.
    settings_file: settings.Store = .{},
    /// The game should close: the window's close button sets it, and so does an `AppQuit` the
    /// loop hears. The loop ends on it.
    quit: bool = false,
    /// The loop's cursors on what the build asks of the app (`hearApp`): past the last `UrlOpen`
    /// and the last `AppQuit` it heard.
    urls_heard: u64 = 0,
    quits_heard: u64 = 0,
    /// The developer harnesses the environment asks for, read once in `init`; `setup` copies
    /// them into `resources.dev`.
    dev: ha.sim.res.Dev = .{},
    /// The saved window mode is fullscreen and not yet entered. It is entered after the first
    /// frame is presented, the way the settings panel enters it, because a window made
    /// fullscreen before it has presented leaves the screen frozen for seconds on Windows
    /// while the game runs on.
    fullscreen_at_launch: bool = false,

    fn init(process: std.process.Init) !App {
        try sdl.init(.{ .video = true, .events = true });
        try sdl.ttf.init();
        // The settings are read before the window exists, so it opens at their size and mode.
        const pref_dir = openPrefDir(process.io);
        const dev = ha.sim.res.Dev.fromEnv(process.environ_map);
        const settings_store = openSettings(process.io, process.gpa, dev, pref_dir);
        const loaded = settings_store.written;
        // Sized to the BUILD panel, the tallest screen: five shelves of tiles, wide enough
        // from Act II's three-digit prices that they wrap two to a row.
        // Resizable; the columns do not reflow (docs/roadmap.md, Act I). Created hidden, grown
        // to the UI scale the settings hold, then shown, so the first frame is already at it.
        // A saved fullscreen is entered after the first frame (`fullscreen_at_launch`).
        const window, const renderer = try sdl.render.Renderer.initWithWindow(
            "Human Action",
            990,
            902,
            .{ .resizable = true, .hidden = true },
        );
        pages.growWindow(window, loaded.ui_scale.factor());
        window.show() catch {};
        var frame_capper = sdl.extras.FramerateCapper(f32){ .mode = .{ .unlimited = {} } };
        renderer.setVSync(.{ .on_each_num_refresh = 1 }) catch {
            frame_capper.mode = .{ .limited = fps };
        };
        // Configure the draw blend mode explicitly. SDL defaults to `.none`
        // (source replaces destination, ignoring alpha); `.blend` makes translucent fills,
        // rings, scrims, and dimming alpha-composite. The render walk re-asserts this per
        // tree so it survives a device reset, but set it here so the initial clear and any
        // pre-walk draw share the same known baseline.
        renderer.setDrawBlendMode(.blend) catch {};
        return .{
            .io = process.io,
            .gpa = process.gpa,
            .environ = process.environ_map,
            .window = window,
            .renderer = renderer,
            .frame_capper = frame_capper,
            .font = undefined,
            .resources = undefined,
            .world = undefined,
            .frame_arena = undefined,
            .ui = undefined,
            .platform_cursors = ui_client.PlatformCursors.init(pages.palette.theme),
            .pref_dir = pref_dir,
            .settings_file = settings_store,
            .dev = dev,
            .fullscreen_at_launch = loaded.window == .fullscreen,
        };
    }

    /// Open SDL's per-user preference folder for the game, which holds the saves and the
    /// settings file. A failure says why once and returns null: the game runs without saving,
    /// and the settings hold for the session.
    fn openPrefDir(io: std.Io) ?std.Io.Dir {
        const path = sdl.filesystem.getPrefPath("", "human_action") catch |err| {
            std.log.warn("saves and settings are not kept: no preference path ({s})", .{@errorName(err)});
            return null;
        };
        defer sdl.free(path);
        return std.Io.Dir.openDirAbsolute(io, path, .{}) catch |err| {
            std.log.warn("saves and settings are not kept: {s} did not open ({s})", .{ path, @errorName(err) });
            return null;
        };
    }

    /// Read the settings file from the preference folder. Under a developer harness
    /// (`HA_FIXTURE`, `HA_DEBUG_PAGE`) the player's file is neither read nor written: the
    /// harness renders at the defaults, and what it sets is not the player's choice.
    fn openSettings(io: std.Io, gpa: std.mem.Allocator, dev: ha.sim.res.Dev, pref_dir: ?std.Io.Dir) settings.Store {
        if (dev.harness()) return .{};
        const dir = pref_dir orelse return .{};
        return .init(dir, settings.read(io, dir, gpa));
    }

    fn setup(self: *App) !void {
        const allocator = self.gpa;
        self.font = try ha.font.Fonts.init(allocator, ha.assets.font, ui_client.style.default_font);
        // A broken `assets/roster/` file does not stop the game: it starts on the shipped copy
        // and says why.
        const roster = ha.sim.formats.roster;
        var diag = roster.Diagnostics{};
        var catalog = roster.loadData(allocator, self.io, &diag) catch |err| blk: {
            if (err == error.OutOfMemory) return err;
            std.log.err("{s} did not load, starting on the shipped roster: {s}", .{ diag.file.path(), diag.message() });
            break :blk try roster.load(allocator, roster.shipped, null);
        };
        errdefer catalog.deinit();
        var seed: u64 = undefined;
        self.io.random(std.mem.asBytes(&seed));
        self.resources = .{
            .random = .{ .prng = std.Random.DefaultPrng.init(seed) },
            .catalog = catalog,
            .disk = .{ .io = self.io },
            .settings = self.settings_file.written,
            .font = &self.font,
            .renderer = &self.renderer,
            .window = self.window,
            .icons = try ha.assets.texture(self.renderer, ha.assets.icons),
            .demo = @import("build_options").demo,
            .dev = self.dev,
            .environ = self.environ,
            // The reduced-motion policy is resolved once here: on only when `HA_REDUCED_MOTION`
            // asks for it.
            .reduced_motion = ui_client.resolveMotionFromEnv(self.environ).reduced_motion,
        };
        // The world is empty until a `RunBegin` (the title's New game) or a load begins a run.
        self.world = try ha.sim.ecs.World.init(allocator);
        self.openSaves();

        self.frame_arena = std.heap.ArenaAllocator.init(allocator);
        self.ui = ui_client.UiCtx.init(&self.resources, allocator, self.frame_arena.allocator());
        // Bind the frame driver to this app's now-stable `ui`/`frame_arena`, with SDL bound to
        // the one routing policy's platform seam (clipboard + text-input stop). The SDL loop
        // routes each pointer event through `driver.router` as it arrives, and runs the rest of
        // the per-frame lifecycle through `driver.step` (via host callbacks below).
        self.driver = ui_client.FrameDriver.init(&self.ui, &self.frame_arena, self.io, sdlPlatform(&self.window));
    }

    /// Point the simulation's saves at the preference folder; the tick lists its slots
    /// (`sim/systems/save.zig`'s `list_slots`). With no folder `disk.saves_dir` stays null; the
    /// game runs without saving.
    fn openSaves(self: *App) void {
        self.resources.disk.saves_dir = self.pref_dir orelse return;
    }

    fn deinit(self: *App) void {
        if (self.pref_dir) |d| d.close(self.io);
        self.ui.deinit();
        self.frame_arena.deinit();
        self.world.deinit();
        self.resources.icons.deinit();
        self.resources.catalog.deinit();
        self.font.deinit();
        self.platform_cursors.deinit();
        self.renderer.deinit();
        self.window.deinit();
        sdl.ttf.quit();
        sdl.quit(.{ .video = true, .events = true });
    }
};

pub fn main(process: std.process.Init) !void {
    var app = try App.init(process);
    defer app.deinit();
    try app.setup();

    while (!app.quit) {
        // Event Stage
        const input = &app.resources.input;
        input.beginFrame();
        while (sdl.events.poll()) |event| {
            switch (event) {
                .quit, .terminating => app.quit = true,
                .key_down, .key_up => |key| if (key.key) |kc| {
                    const action: ui_client.KeyAction = if (!key.down)
                        .release
                    else if (key.repeat)
                        .repeat
                    else
                        .press;
                    input.recordKey(kc, action, modifiersFromSdl(key.mod));
                },
                .text_input => |text| input.appendText(text.text),
                .mouse_motion => |motion| {
                    const pointer = mouseIdentity(motion.id);
                    const mpos = pointerAt(&app, motion.x, motion.y);
                    const mdelta = pointerAt(&app, motion.x_rel, motion.y_rel);
                    input.recordMotion(
                        pointer.kind,
                        pointer.id,
                        mpos,
                        mdelta,
                    );
                    syncMouseButtons(input, motion.state);
                    if (pointer.kind != .touch) {
                        routePointerMotion(&app, pointer.kind, pointer.id, mpos);
                    }
                },
                .mouse_button_down, .mouse_button_up => |button| if (pointerButton(button.button)) |mapped| {
                    const pointer = mouseIdentity(button.id);
                    const position = pointerAt(&app, button.x, button.y);
                    input.recordButton(
                        pointer.kind,
                        pointer.id,
                        mapped,
                        button.down,
                        button.clicks,
                        position,
                    );
                    if (mapped == .primary and pointer.kind != .touch) {
                        if (button.down)
                            routePointerPress(&app, pointer.kind, pointer.id, position)
                        else
                            routePointerRelease(&app, pointer.kind, pointer.id, position);
                    }
                },
                .mouse_wheel => |wheel| {
                    const pointer = mouseIdentity(wheel.id);
                    const wpos = pointerAt(&app, wheel.x, wheel.y);
                    input.recordWheel(
                        pointer.kind,
                        pointer.id,
                        wpos,
                        .{ .x = wheel.scroll_x, .y = wheel.scroll_y }, // scroll amount, not a coordinate
                    );
                    app.driver.router.wheel(wpos);
                },
                .finger_down, .finger_up, .finger_motion => |finger| {
                    // Finger coordinates are normalized 0..1; map to the **device-px** viewport
                    // so touch lands in the same space as the layout/hit geometry.
                    const width: f32 = app.ui.inner.metrics.px_w;
                    const height: f32 = app.ui.inner.metrics.px_h;
                    const id: u64 = @intCast(finger.finger_id.value);
                    const position = ui_client.InputPoint{ .x = finger.x * width, .y = finger.y * height };
                    switch (event) {
                        .finger_down => {
                            input.recordButton(.touch, id, .primary, true, 1, position);
                            routePointerPress(&app, .touch, id, position);
                        },
                        .finger_up => {
                            input.recordButton(.touch, id, .primary, false, 1, position);
                            routePointerRelease(&app, .touch, id, position);
                        },
                        .finger_motion => {
                            input.recordMotion(
                                .touch,
                                id,
                                position,
                                .{ .x = finger.dx * width, .y = finger.dy * height },
                            );
                            routePointerMotion(&app, .touch, id, position);
                        },
                        else => unreachable,
                    }
                },
                .finger_canceled => {
                    input.cancel();
                    cancelPointerGesture(&app);
                },
                .window_focus_gained => input.setWindowFocus(true),
                .window_focus_lost, .did_enter_background => {
                    input.setWindowFocus(false);
                    // Cancels the in-flight gesture AND ends the platform text-input session
                    // through the router's bound SDL platform seam.
                    app.driver.router.windowFocusLost();
                },
                // A render targets/device reset or loss invalidates every uploaded
                // GPU texture (D3D/GPU device-lost). Bump the renderer generation so the
                // text-texture cache misses and *abandons* (never double-frees) the now-dead
                // handles, re-rasterizing under the new generation on the next draw. CPU-side
                // ttf glyph caches (`font.zig`) are unaffected — only the uploaded textures die.
                .render_targets_reset, .render_device_reset, .render_device_lost => {
                    app.resources.renderer_generation +|= 1;
                },
                // The window resized. This frame's stamped rects are still the
                // previous size's, so mark geometry stale — pointer activation is suppressed
                // (a click can't land on the ghost of a moved control) until the frame
                // rebuilds and re-stamps at the new size, when the flag is cleared. Any
                // in-flight gesture is cancelled so it can't complete against stale geometry.
                .window_resized, .window_pixel_size_changed => {
                    app.driver.router.geometryChanged();
                },
                else => {},
            }
        }

        // The per-event routing (pointer edges) ran as events arrived, above. The rest of
        // the event stage — visual-state republish, keyboard commands, text, hover — is the
        // frame driver's first phase (`Router.routeFrame` inside `driver.step`), run against
        // the PREVIOUS frame's stamped geometry. The simulation below runs between the two and
        // mutates nothing the step reads.

        // Update Stage
        // 1. this frame's timesteps. Host time always advances; simulation time takes the
        // speed, zero while paused (the menu, the curtain, the stepper).
        const real_dt = app.frame_capper.delay();
        app.resources.time.begin(real_dt);
        // 2. a changed `assets/roster/` file is reported as `RosterChanged`, and the tick's first
        // system reloads the roster (`sim/systems/reload.zig`). The startup load read the files,
        // so the watch's first look only records them.
        if (app.roster_watch.poll(app.io, real_dt)) _ = app.resources.events.writer(ha.sim.events.RosterChanged).push(.{});
        // What the last build asked of the app, heard before the tick, which may drop it: an
        // address a link asked for opens in the system's browser, and Quit ends the loop.
        hearApp(&app);
        if (app.quit) break;
        // 3. the simulation: the schedule's one tick (`sim/schedule.zig`). It opens the frame's
        // events, carries out a save or a load the last build asked for and lists the save slots,
        // applies a pending transition, runs the state's handlers, and its update set while
        // simulation time passes,
        // so the events the last build wrote are in the world this frame's build reads. What a
        // save or a load left, the build hears first (`pages/root.zig`'s `hearSaves`).
        ha.sim.schedule.tick(&app.world, &app.resources);

        // UI + Render Stage: the canonical per-frame UI lifecycle, run by the frame driver.
        // The host callbacks wrap page build, the cursor apply, the clear/present around the
        // draw walk, and the five-pass + state sample. Everything else — route, begin, layout,
        // stamp, draw, endFrame, registry/a11y publication — is the driver's fixed sequence.
        var host_ctx = FrameHost{ .app = &app };
        try app.driver.step(host_ctx.host());
        if (app.fullscreen_at_launch) {
            app.fullscreen_at_launch = false;
            if (app.resources.settings.window == .fullscreen) app.window.setFullscreen(true) catch {};
        }
        // A settings change is written once it has held still (`settings.Store`).
        app.settings_file.update(app.io, app.gpa, app.resources.settings, real_dt);
    }
    // A change still settling is written before the game closes.
    app.settings_file.flush(app.io, app.gpa, app.resources.settings);
}

/// Hear what the last build asked of the app, as its events, with the app's own cursors.
/// `UrlOpen` opens its address in the system's default browser; a failure is logged and the game
/// goes on. `AppQuit` ends the loop.
fn hearApp(app: *App) void {
    const events = ha.sim.events;
    const store = &app.resources.events;
    var urls = store.readerAt(events.UrlOpen, &app.urls_heard);
    while (urls.next()) |ev| {
        const url = ev.url();
        sdl.openURL(url) catch |err| std.log.err("could not open {s}: {s} ({s})", .{ url, @errorName(err), sdl.errors.get() orelse "no reason given" });
    }
    var quits = store.readerAt(events.AppQuit, &app.quits_heard);
    while (quits.next()) |_| app.quit = true;
}

// ---- Frame driver host: the SDL/game glue around `frame.Driver.step` ------------------
// `build` is the page build over the live world; `apply_cursor` the SDL cursor; `present`
// the themed clear + renderer present around the draw walk; `sample` the development frame
// capture that pairs the five-pass timings with state counts and logs on its window.

const FrameHost = struct {
    app: *App,

    fn host(self: *FrameHost) ui_client.FrameHost {
        return .{
            .user = self,
            .build = buildThunk,
            .apply_cursor = applyCursorThunk,
            .present = .{ .clear = clearThunk, .show = showThunk },
            .sample = sampleThunk,
        };
    }

    fn buildThunk(user: *anyopaque, ui_ctx: *ui_client.UiCtx) anyerror!ui_client.Trees {
        const self: *FrameHost = @ptrCast(@alignCast(user));
        return pages.build_ui(ui_ctx, &self.app.world);
    }

    fn applyCursorThunk(user: *anyopaque, kind: ui_client.CursorKind) void {
        const self: *FrameHost = @ptrCast(@alignCast(user));
        self.app.platform_cursors.apply(kind);
    }

    fn clearThunk(user: *anyopaque) anyerror!void {
        const self: *FrameHost = @ptrCast(@alignCast(user));
        // window — cleared to the theme's own background, not a fixed color
        const bg = self.app.ui.inner.theme.bg;
        try self.app.renderer.setDrawColor(.{ .r = bg.r, .g = bg.g, .b = bg.b, .a = 255 });
        try self.app.renderer.clear();
    }

    fn showThunk(user: *anyopaque) anyerror!void {
        const self: *FrameHost = @ptrCast(@alignCast(user));
        // BRIGHTNESS: one multiply of the finished frame, so a capture sees what the player does.
        ui_client.brightness.apply(self.app.renderer, self.app.resources.settings.brightnessFactor()) catch {
            if (!self.app.brightness_refused) {
                self.app.brightness_refused = true;
                std.log.warn("the {s} renderer refuses the brightness pass's blend mode; the frame shows as painted", .{self.app.renderer.getName() catch "current"});
            }
        };
        try self.app.renderer.present();
    }

    fn sampleThunk(user: *anyopaque, sample: ui_client.FrameProfileSample, ui_ctx: *ui_client.UiCtx, trees: ui_client.Trees) void {
        const self: *FrameHost = @ptrCast(@alignCast(user));
        // Development capture: the five-pass timings paired with per-pool / interaction /
        // node state counts over one shared window. A no-op unless `HA_UI_PROFILE` is set and
        // info logging is compiled in. `Report.log` emits the five-pass avg/max lines plus
        // the state lines.
        self.app.ui_capture.record(sample, ui_ctx, trees);
        if (self.app.ui_capture.takeIfReady(600)) |report| report.log();
        // Development node/layout dump (`HA_LAYOUT_DUMP=<path>`): once, on the configured frame.
        const dump = ui_client.layout_dump;
        if (self.app.environ.get(dump.env_path)) |path| {
            if (path.len > 0 and self.app.layout_dump.fire(dump.frameFrom(self.app.environ.get(dump.env_frame)))) {
                if (dump.writeFile(ui_ctx, trees, self.app.io, path)) {
                    std.log.info("layout dump written to {s}", .{path});
                } else |err| std.log.warn("layout dump to {s} failed: {s}", .{ path, @errorName(err) });
            }
        }
    }
};

// The pages are game content outside the `ha` library; the executable module is their test
// root, so this block is what pulls their test declarations into `zig build test`.
test {
    _ = pages;
}
