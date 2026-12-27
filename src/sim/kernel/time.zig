//! The simulation's time: this frame's two timesteps, the run's clock and the pace the player
//! set, and hours made game-seconds.

const std = @import("std");

/// In-game hours to game-seconds (a day is 24h mapped onto `Time.secs_per_day`). Action
/// durations are authored in hours (`Requires.hours`), human-readable on the tiles, and ticked
/// in game-seconds (`Busy.remaining`).
pub fn hours_to_secs(h: f32, secs_per_day: f32) f32 {
    return h * secs_per_day / 24.0;
}

/// This frame's two timesteps, set by the host loop before systems run (`begin`), the run's
/// clock, and the pace. `real_dt` drives host concerns such as roster watching and UI motion;
/// `dt` is real time multiplied by `speed`, or zero while `paused`.
pub const Time = struct {
    /// Game-seconds per in-game day: the tempo every per-day rate (metabolism, starvation,
    /// decay) is expressed against, and the day counter's divisor.
    secs_per_day: f32 = 20,
    real_dt: f32 = 0,
    dt: f32 = 0,
    /// Seconds of game time elapsed this run, advanced while the actor lives (`advance_clock`).
    /// It drives the day counter; a save keeps it, and a run begins at zero.
    elapsed: f32 = 0,
    /// The simulation's speed: 1, 2 or 3 times real time. It is the player's choice and not the
    /// run's, so a new run and a load keep it and a save does not hold it.
    speed: u8 = 1,
    /// The simulation holds still: the stepper's lowest position, and the hold the session menu
    /// and the act curtain put over the run while they are open.
    paused: bool = false,

    /// The header stepper's linear scale: pause, then 1×, 2×, 3×.
    pub const max_level: u8 = 3;

    /// Set this frame's two timesteps from the real time the frame took.
    pub fn begin(self: *Time, real_dt: f32) void {
        self.real_dt = real_dt;
        self.dt = real_dt * self.multiplier();
    }

    /// Only the 1×, 2× and 3× values are accepted; any other sets 1×.
    pub fn setSpeed(self: *Time, speed: u8) void {
        self.speed = switch (speed) {
            1, 2, 3 => speed,
            else => 1,
        };
    }

    /// Current stepper position: 0 while paused, otherwise the speed.
    pub fn level(self: Time) u8 {
        return if (self.paused) 0 else self.speed;
    }

    /// Move to a stepper position, clamped to pause..3×. Pausing leaves `speed` as it was;
    /// stepping up out of pause lands on 1×.
    pub fn setLevel(self: *Time, l: u8) void {
        const clamped = @min(l, max_level);
        if (clamped == 0) {
            self.paused = true;
        } else {
            self.paused = false;
            self.setSpeed(clamped);
        }
    }

    /// Step the stepper one position slower (`-1`) or faster (`+1`), clamped at the ends.
    pub fn step(self: *Time, delta: i8) void {
        const next = @as(i16, self.level()) + delta;
        self.setLevel(@intCast(std.math.clamp(next, 0, max_level)));
    }

    /// What real time is multiplied by to make simulation time: the speed, or zero while paused.
    pub fn multiplier(self: Time) f32 {
        return if (self.paused) 0 else @floatFromInt(self.speed);
    }
};

test "Time.begin makes dt real time at the speed, and zero while paused" {
    var t = Time{};
    t.begin(0.5);
    try std.testing.expectEqual(@as(f32, 0.5), t.real_dt);
    try std.testing.expectEqual(@as(f32, 0.5), t.dt);
    t.setSpeed(3);
    t.begin(0.5);
    try std.testing.expectEqual(@as(f32, 1.5), t.dt);
    t.paused = true;
    t.begin(0.5);
    try std.testing.expectEqual(@as(f32, 0.5), t.real_dt);
    try std.testing.expectEqual(@as(f32, 0), t.dt);
}

test "Time's stepper walks pause..3x and clamps at both ends" {
    var t = Time{};
    try std.testing.expectEqual(@as(u8, 1), t.level());
    t.step(-1);
    try std.testing.expect(t.paused);
    try std.testing.expectEqual(@as(u8, 0), t.level());
    try std.testing.expectEqual(@as(f32, 0), t.multiplier());
    t.step(-1); // already at pause
    try std.testing.expectEqual(@as(u8, 0), t.level());
    t.step(1);
    try std.testing.expectEqual(@as(u8, 1), t.level());
    try std.testing.expect(!t.paused);
    t.setLevel(3);
    t.step(1); // already at 3x
    try std.testing.expectEqual(@as(u8, 3), t.level());
    try std.testing.expectEqual(@as(f32, 3), t.multiplier());
}

test "Time's stepper, stepping up out of pause, lands on 1x" {
    var t = Time{ .speed = 3, .paused = true };
    t.step(1);
    try std.testing.expectEqual(@as(u8, 1), t.level());
}
