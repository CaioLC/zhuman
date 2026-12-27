//! `tween` — the few functional transitions. A consumer keys a scalar tween by a stable `u64`
//! node or domain key and reads the interpolated value; `retarget` redirects a tween from its
//! current value. A key's tween is pooled UI state (`UiState.TweenState`): it advances by the
//! frame's real time the first time it is reached in a frame, and it is pruned a frame after
//! nothing reads it. Under reduced motion (`Resources.reduced_motion`) every start reports its
//! end value at once.

const std = @import("std");
const cb = @import("./ctx_binding.zig");
const UiCtx = cb.UiCtx;

/// Prototype functional-transition durations, in **seconds** (the CSS ms ÷ 1000), named so a
/// consumer cites the prototype token rather than a bare number. Not decorative — these are
/// the rail collapse, the stock token's read overlay, and the board state changes.
pub const rail_s: f32 = 0.120;
pub const stock_token_s: f32 = 0.120;
pub const board_s: f32 = 0.105; // the 100–110ms band, mid value

/// One scalar tween: a linear ramp from `from` to `to` over `duration` seconds, `elapsed`
/// tracking progress. A `duration <= 0` (or reduced motion) means "already at `to`". Plain
/// value type — copied freely, no allocation.
pub const Tween = struct {
    from: f32,
    to: f32,
    elapsed: f32 = 0,
    duration: f32,

    /// The interpolated value at the current `elapsed` — linear, clamped to `[0,1]` param.
    /// A non-positive duration reports `to` (instant).
    pub fn value(self: Tween) f32 {
        if (self.duration <= 0) return self.to;
        const t = std.math.clamp(self.elapsed / self.duration, 0, 1);
        return self.from + (self.to - self.from) * t;
    }

    /// Whether the ramp has reached its target.
    pub fn done(self: Tween) bool {
        return self.duration <= 0 or self.elapsed >= self.duration;
    }

    /// Advance by `dt` seconds (clamped at the duration so `value` lands exactly on `to`).
    pub fn advance(self: *Tween, dt: f32) void {
        self.elapsed = @min(self.elapsed + @max(0, dt), self.duration);
    }
};

/// One key's transition, pooled on that key. Until a tween is started on the key (`retarget`,
/// `from`) `value` reports the caller's fallback, so a control that never animated shows its
/// end state.
pub const State = struct {
    tween: Tween = .{ .from = 0, .to = 0, .duration = 0 },
    /// A tween has been started on this key.
    live: bool = false,
    /// The frame the tween was last advanced in, so it advances once a frame however often it
    /// is read.
    frame: u64 = 0,
};

/// The state keyed by `key`, acquired for this frame and advanced to it.
fn at(ctx: *UiCtx, key: u64) *State {
    const st = cb.stateAt(ctx, key, State);
    if (st.frame != ctx.frame) {
        if (st.live) st.tween.advance(ctx.res.time.real_dt);
        st.frame = ctx.frame;
    }
    return st;
}

fn settled(to: f32) Tween {
    return .{ .from = to, .to = to, .elapsed = 0, .duration = 0 };
}

/// Redirect (or start) the tween keyed by `key` toward `to` over `duration` seconds.
/// **Interrupt/reverse from the current value:** an existing tween restarts from whatever
/// it currently shows (a smooth reversal), and a new key starts at `to`: a control's first
/// appearance is its current state, not a transition. Under reduced motion the tween is set
/// **immediately to `to`** (snaps).
pub fn retarget(ctx: *UiCtx, key: u64, to: f32, duration: f32) void {
    const st = at(ctx, key);
    if (!st.live) {
        st.live = true;
        st.tween = settled(to);
        return;
    }
    const cur = st.tween.value();
    if (ctx.res.reduced_motion or duration <= 0) {
        st.tween = settled(to);
        return;
    }
    // Already heading to this target and still moving: keep going (no restart).
    if (st.tween.to == to and !st.tween.done()) return;
    st.tween = .{ .from = cur, .to = to, .elapsed = 0, .duration = duration };
}

/// Start the tween keyed by `key` explicitly from `start` toward `to` (e.g. seeding an initial
/// reveal). Reduced motion snaps to `to`.
pub fn from(ctx: *UiCtx, key: u64, start: f32, to: f32, duration: f32) void {
    const st = at(ctx, key);
    st.live = true;
    st.tween = if (ctx.res.reduced_motion or duration <= 0) settled(to) else .{ .from = start, .to = to, .elapsed = 0, .duration = duration };
}

/// The current value of the tween keyed by `key`, or `fallback` if none has been started on it
/// (never animated, released, or pruned since). The consumer passes the target value as the
/// fallback so an un-tweened control simply shows its end state. Reading keeps the key's state
/// for this frame.
pub fn value(ctx: *UiCtx, key: u64, fallback: f32) f32 {
    const st = at(ctx, key);
    return if (st.live) st.tween.value() else fallback;
}

/// Drop the tween keyed by `key`: `value` reports its fallback again. Idempotent.
pub fn release(ctx: *UiCtx, key: u64) void {
    at(ctx, key).live = false;
}

// ============================ Tests (deterministic, SDL-free) =========================

const testing = std.testing;

test "Tween: linear interpolation over the duration, clamped at the ends" {
    var t = Tween{ .from = 0, .to = 100, .duration = 0.1 };
    try testing.expectEqual(@as(f32, 0), t.value());
    t.advance(0.05); // half
    try testing.expectApproxEqAbs(@as(f32, 50), t.value(), 1e-4);
    t.advance(0.05); // full
    try testing.expectApproxEqAbs(@as(f32, 100), t.value(), 1e-4);
    try testing.expect(t.done());
    // Advancing past the end clamps at `to`.
    t.advance(1.0);
    try testing.expectApproxEqAbs(@as(f32, 100), t.value(), 1e-4);
}

test "Tween: a non-positive duration is instant at `to`" {
    const t = Tween{ .from = 0, .to = 42, .duration = 0 };
    try testing.expectEqual(@as(f32, 42), t.value());
    try testing.expect(t.done());
}

/// End the frame and begin the next, `dt` real seconds later.
fn next(u: *UiCtx, dt: f32) void {
    u.endFrame();
    u.res.time.real_dt = dt;
    u.beginFrame();
}

test "tween: retarget starts a new key at its target and reverses from current on interrupt" {
    var res: cb.Resources = .{};
    var u = UiCtx.init(&res, testing.allocator, undefined);
    defer u.deinit();
    u.beginFrame();
    // New key: nothing to animate from, so it sits at the target (a first reveal has no source).
    retarget(&u, 1, 100, 0.1);
    try testing.expectApproxEqAbs(@as(f32, 100), value(&u, 1, 0), 1e-4);
    // Interrupt toward 0: it reverses from the CURRENT value (100).
    retarget(&u, 1, 0, 0.1);
    try testing.expectApproxEqAbs(@as(f32, 100), value(&u, 1, 0), 1e-4); // starts at current
    next(&u, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 50), value(&u, 1, 0), 1e-4); // halfway back
    // Read again in the same frame: it does not advance twice.
    try testing.expectApproxEqAbs(@as(f32, 50), value(&u, 1, 0), 1e-4);
    // Interrupt again toward 100 mid-flight: reverses smoothly from 50, no jump.
    retarget(&u, 1, 100, 0.1);
    try testing.expectApproxEqAbs(@as(f32, 50), value(&u, 1, 0), 1e-4);
    next(&u, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 75), value(&u, 1, 0), 1e-4);
}

test "tween: a repeated retarget to the same in-flight target does not restart" {
    var res: cb.Resources = .{};
    var u = UiCtx.init(&res, testing.allocator, undefined);
    defer u.deinit();
    u.beginFrame();
    from(&u, 1, 0, 100, 0.1);
    next(&u, 0.05); // at 50, heading to 100
    retarget(&u, 1, 100, 0.1); // same target, still in flight → keep going
    try testing.expectApproxEqAbs(@as(f32, 50), value(&u, 1, 0), 1e-4); // not reset
    next(&u, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 100), value(&u, 1, 0), 1e-4);
}

test "tween: reduced motion snaps to the target immediately" {
    var res: cb.Resources = .{ .reduced_motion = true };
    var u = UiCtx.init(&res, testing.allocator, undefined);
    defer u.deinit();
    u.beginFrame();
    from(&u, 1, 0, 100, 0.1);
    try testing.expectApproxEqAbs(@as(f32, 100), value(&u, 1, 0), 1e-4); // no ramp
    retarget(&u, 1, 0, 0.1);
    try testing.expectApproxEqAbs(@as(f32, 0), value(&u, 1, 0), 1e-4); // snaps to new target
}

test "tween: value falls back for an unknown key; keys animate independently" {
    var res: cb.Resources = .{};
    var u = UiCtx.init(&res, testing.allocator, undefined);
    defer u.deinit();
    u.beginFrame();
    try testing.expectApproxEqAbs(@as(f32, 7), value(&u, 999, 7), 1e-4); // unknown → fallback
    from(&u, 10, 0, 30, 0.1);
    from(&u, 20, 0, 60, 0.1);
    next(&u, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 15), value(&u, 10, 0), 1e-4);
    try testing.expectApproxEqAbs(@as(f32, 30), value(&u, 20, 0), 1e-4);
    release(&u, 10);
    try testing.expectApproxEqAbs(@as(f32, 5), value(&u, 10, 5), 1e-4); // released → fallback
}

test "tween: a key nothing reads for a frame is forgotten" {
    var res: cb.Resources = .{};
    var u = UiCtx.init(&res, testing.allocator, undefined);
    defer u.deinit();
    u.beginFrame();
    from(&u, 1, 0, 100, 0.1);
    next(&u, 0.05);
    try testing.expectApproxEqAbs(@as(f32, 50), value(&u, 1, 0), 1e-4);
    // A frame in which its node is not built, then one in which it is again.
    next(&u, 0.01);
    next(&u, 0.01);
    try testing.expectApproxEqAbs(@as(f32, 7), value(&u, 1, 7), 1e-4);
}

test "tween: prototype durations are the CSS ms in seconds" {
    try testing.expectApproxEqAbs(@as(f32, 0.120), rail_s, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.120), stock_token_s, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 0.105), board_s, 1e-6);
}
