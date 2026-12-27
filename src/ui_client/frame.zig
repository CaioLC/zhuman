//! The host frame driver — the per-frame UI phase sequence as one function that the SDL
//! loop and the headless tests both call.
//!
//! Per-event pointer routing and the simulation tick are not here; both run before `step`.
//! Headless means no `present`: trees are built, laid out and stamped, but nothing paints.

const std = @import("std");
const ui = @import("ui");
const cb = @import("ctx_binding.zig");
const cursor = @import("cursor.zig");
const draw = @import("draw.zig");
const measure = @import("measure.zig");
const route = @import("route.zig");
const a11y = @import("a11y.zig");
const semantics = @import("semantics.zig");
const TextAnnounce = @import("../sim/events.zig").TextAnnounce;
const tree = @import("tree.zig");

pub const UiCtx = cb.UiCtx;
pub const Trees = tree.Trees;
pub const Sample = ui.FrameProfileSample;

/// What the host supplies to one frame. `build` is mandatory; the rest are the desktop
/// loop's platform glue and stay null in a headless run.
pub const Host = struct {
    user: *anyopaque,
    /// Build this frame's root trees into `ui.arena`.
    build: *const fn (user: *anyopaque, ui_ctx: *UiCtx) anyerror!Trees,
    /// Apply the cursor the build requested, right after the build.
    apply_cursor: ?*const fn (user: *anyopaque, kind: cursor.Kind) void = null,
    /// Clear and present around the draw walk. Null skips drawing entirely.
    present: ?Present = null,
    /// Receives each frame's five-pass timing sample together with the context and the
    /// trees it measured, after drawing and before presenting; the host aggregates and
    /// reports as it sees fit.
    sample: ?*const fn (user: *anyopaque, sample: Sample, ui_ctx: *UiCtx, trees: Trees) void = null,
};

pub const Present = struct {
    /// Clear the render target before the trees paint.
    clear: *const fn (user: *anyopaque) anyerror!void,
    /// Present the painted frame.
    show: *const fn (user: *anyopaque) anyerror!void,
};

pub const Driver = struct {
    ui: *UiCtx,
    /// The frame arena behind `ui.arena`; reset once per frame before the build.
    arena: *std.heap.ArenaAllocator,
    router: route.Router,
    /// The host's I/O; its monotonic clock times the five passes.
    io: std.Io,
    /// The accessibility bridge: after each frame it takes the semantic snapshot the build
    /// published and the announcements queued for it, and hands them to its platform provider.
    /// The default provider is the inert `NoopProvider`: there is no Windows UIA screen-reader
    /// tree (`zig-sdl3` 0.2.3 exposes no `WM_GETOBJECT` hook), and the bridge's capability
    /// report says so. A host with a real provider sets this field after `init`.
    a11y: a11y.Bridge = a11y.Bridge.init(a11y.NoopProvider.instance()),
    /// The bridge's inbox: the polite queue the heard `TextAnnounce` events go into, which
    /// drops a line identical to the last and refuses one past its capacity.
    announcements: semantics.AnnouncementChannel = .{},
    /// The driver's cursor on `TextAnnounce`: past the last one it heard.
    announces_heard: u64 = 0,

    pub fn init(ui_ctx: *UiCtx, arena: *std.heap.ArenaAllocator, io: std.Io, platform: route.Platform) Driver {
        return .{ .ui = ui_ctx, .arena = arena, .io = io, .router = route.Router.init(ui_ctx, platform) };
    }

    /// The engine's profiling clock over `io`'s monotonic (`awake`) clock.
    fn awakeClock(self: *const Driver) ui.FrameClock {
        return .{ .ctx = &self.io, .nowFn = ioNow };
    }

    fn ioNow(ctx: *const anyopaque) u64 {
        const io: *const std.Io = @ptrCast(@alignCast(ctx));
        return @intCast(std.Io.Timestamp.now(io.*, .awake).toNanoseconds());
    }

    /// Run one frame. The caller has already reset the input model's edges, recorded this
    /// frame's events, and routed each pointer event through `router`.
    pub fn step(self: *Driver, host: Host) !void {
        const u = self.ui;
        const res = u.res;

        // Event stage, frame-level: visual-state republish, keyboard commands, text, hover.
        self.router.routeFrame(&res.input);

        // Begin: open the frame and every per-build registry; last frame's tree dies here.
        u.beginFrame();
        res.cursor.beginFrame();
        u.inner.commands.beginBuild();
        u.inner.semantics.beginBuild();
        _ = self.arena.reset(.retain_capacity);

        // Build.
        const trees = try host.build(host.user, u);
        if (host.apply_cursor) |apply| apply(host.user, res.cursor.requested);

        // Layout: the solver's internal passes, profiled per independent root, with the text
        // measurer at the width/height boundary (a `.fill` leaf wraps at its solved width);
        // then stamp every root as one aggregate pass — geometry plus paint order for the next
        // event stage. The engine's plain `set_global_pos` entry remains clock- and callback-free.
        var sample: Sample = .{};
        const clock = self.awakeClock();
        const measurer = measure.TextMeasurer{ .ui = u };
        for (trees) |t| {
            const layout_sample = try t.set_global_pos_measured_profiled(u.arena, clock, measurer);
            sample.add(layout_sample);
        }
        const stamp_start = clock.now();
        for (trees) |t| ui.stamp_rects(u, t);
        sample.stamping = clock.now() -| stamp_start;
        // Geometry is re-stamped at the current size: the resize guard may lift.
        self.router.geometryStamped();
        self.router.scale = u.inner.metrics.dpi_scale;

        // Draw: trees in list order, so later ones (overlays) land on top.
        if (host.present) |present| {
            try present.clear(host.user);
            const draw_start = clock.now();
            for (trees) |t| draw.draw_tree(u, t);
            sample.drawing = clock.now() -| draw_start;
        }
        if (host.sample) |emit| emit(host.user, sample, u, trees);
        if (host.present) |present| try present.show(host.user);

        // End: prune pools and slots, repair focus/capture, clear transient flags, then
        // publish the command and semantic registries, hear what the build asked the screen
        // reader to say, and let the accessibility bridge consume the just-published snapshot.
        u.endFrame();
        u.inner.commands.endBuild();
        u.inner.semantics.endBuild();
        self.hearAnnouncements();
        self.a11y.poll(
            u.inner.semantics.snapshot(),
            u.inner.semantics.snapshotOverflow(),
            u.inner.semantics.snapshotFieldRefused(),
            &self.announcements,
        );
    }

    /// Queue the `TextAnnounce` events written since the last look for the bridge, in order.
    pub fn hearAnnouncements(self: *Driver) void {
        var heard = self.ui.res.events.readerAt(TextAnnounce, &self.announces_heard);
        while (heard.next()) |ev| _ = self.announcements.announce(ev.slice());
    }
};
