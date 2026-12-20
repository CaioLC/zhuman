//! Yield distributions — the risk profile of an action's payoff.
const std = @import("std");

pub const Kind = enum { normal, poisson, uniform, exponential, fixed };

/// The shared human-readable label for a distribution `Kind` — the accessible name a tile or
/// row speaks alongside its curve glyph, so the risk profile is not glyph-only. One
/// definition, used by every presentation, so the spoken word never drifts from the drawn icon.
pub fn kindLabel(kind: Kind) []const u8 {
    return switch (kind) {
        .normal => "normal",
        .poisson => "Poisson",
        .uniform => "uniform",
        .exponential => "exponential",
        .fixed => "fixed",
    };
}

test "kindLabel names every distribution kind" {
    try std.testing.expectEqualStrings("normal", kindLabel(.normal));
    try std.testing.expectEqualStrings("Poisson", kindLabel(.poisson));
    try std.testing.expectEqualStrings("uniform", kindLabel(.uniform));
    try std.testing.expectEqualStrings("exponential", kindLabel(.exponential));
    try std.testing.expectEqualStrings("fixed", kindLabel(.fixed));
}

/// A yield distribution and its scale, written `.{ .poisson = 3.0 }`: the mean for `normal` and
/// `poisson`, the knob that sets the range for `uniform` and `exponential`, the amount for
/// `fixed`. A normal's standard deviation is `0.3` of its scale. Its kind is its tag
/// (`@as(Kind, d)`).
pub const Dist = union(Kind) {
    normal: f32,
    poisson: f32,
    uniform: f32,
    exponential: f32,
    fixed: f32,

    /// The scale, whatever the kind.
    pub fn scale(self: Dist) f32 {
        return switch (self) {
            inline else => |s| s,
        };
    }

    /// This draw with its scale multiplied by `by`, its kind kept.
    pub fn scaledBy(self: Dist, by: f32) Dist {
        return switch (self) {
            inline else => |s, kind| @unionInit(Dist, @tagName(kind), s * by),
        };
    }
};

test "a scaled draw keeps its kind and multiplies its scale" {
    try std.testing.expectEqual(Dist{ .poisson = 2 }, (Dist{ .poisson = 4 }).scaledBy(0.5));
    try std.testing.expectEqual(Dist{ .fixed = 1 }, (Dist{ .fixed = 1 }).scaledBy(1));
}

/// Display summary: the p10–p90 band (10th–90th percentile) and the mean.
pub const Stats = struct { p10: f32, p90: f32, mean: f32 };

/// z-score for the 10th/90th percentile of a normal — used to band normal & poisson.
const z90: f32 = 1.2816;

fn scaleOf(d: Dist) f32 {
    return @max(0.2, d.scale());
}

fn normalSd(d: Dist) f32 {
    return @max(0.3, 0.3 * scaleOf(d));
}

/// The p10–p90 band + mean, for the action label. Pure.
pub fn stats(d: Dist) Stats {
    const s = scaleOf(d);
    return switch (d) {
        .normal => blk: {
            const sd = normalSd(d);
            break :blk .{ .p10 = @max(0, s - z90 * sd), .p90 = s + z90 * sd, .mean = s };
        },
        .poisson => blk: {
            const sd = @sqrt(s);
            break :blk .{ .p10 = @max(0, s - z90 * sd), .p90 = s + z90 * sd, .mean = s };
        },
        .uniform => blk: {
            const lo = @max(0, 0.25 * s);
            const hi = 1.6 * s;
            break :blk .{ .p10 = lo + 0.1 * (hi - lo), .p90 = lo + 0.9 * (hi - lo), .mean = (lo + hi) / 2 };
        },
        .exponential => blk: {
            const m = @max(0.5, s);
            // exponential quantile is -m·ln(1-p): p10 at p=0.1, p90 at p=0.9.
            break :blk .{ .p10 = -m * @log(0.9), .p90 = -m * @log(0.1), .mean = m };
        },
        // `.fixed` means fixed: no spread math, so no `scaleOf` floor — a fixed 0 is 0.
        // The floor would silently turn every "no yield on this side" (every action's
        // unused food/materials slot) into a phantom +0.2 per draw.
        .fixed => |amount| blk: {
            const v = @max(0, amount);
            break :blk .{ .p10 = v, .p90 = v, .mean = v };
        },
    };
}

/// Draw one yield sample (>= 0). `rng` is the sim's single source of chance.
pub fn sample(d: Dist, rng: std.Random) f32 {
    const s = scaleOf(d);
    return switch (d) {
        .normal => @max(0, gauss(rng) * normalSd(d) + s),
        .poisson => @floatFromInt(poisson(rng, s)),
        .uniform => blk: {
            const lo = @max(0, 0.25 * s);
            const hi = 1.6 * s;
            break :blk lo + rng.float(f32) * (hi - lo);
        },
        .exponential => blk: {
            const m = @max(0.5, s);
            break :blk -m * @log(1 - rng.float(f32));
        },
        .fixed => |amount| @max(0, amount), // no scaleOf floor — see `stats`
    };
}

/// Standard normal via Box–Muller (rejects 0 to keep `@log` finite).
fn gauss(rng: std.Random) f32 {
    var u: f32 = 0;
    var v: f32 = 0;
    while (u == 0) u = rng.float(f32);
    while (v == 0) v = rng.float(f32);
    return @sqrt(-2 * @log(u)) * @cos(2 * std.math.pi * v);
}

/// Knuth's sampler for a poisson with mean `lambda`.
fn poisson(rng: std.Random, lambda: f32) u32 {
    const l = @exp(-@max(0.2, lambda));
    var k: u32 = 0;
    var p: f32 = 1;
    while (true) {
        k += 1;
        p *= rng.float(f32);
        if (p <= l) break;
    }
    return k - 1;
}

test "stats bands p10 < mean < p90, all non-negative" {
    for ([_]Dist{
        .{ .normal = 4 },
        .{ .poisson = 6 },
        .{ .uniform = 5 },
        .{ .exponential = 6 },
    }) |d| {
        const st = stats(d);
        try std.testing.expect(st.p10 >= 0);
        try std.testing.expect(st.p10 < st.mean);
        try std.testing.expect(st.mean < st.p90);
    }
}

test "samples are non-negative across kinds" {
    var prng = std.Random.DefaultPrng.init(0xABCDEF);
    const rng = prng.random();
    for ([_]Dist{
        .{ .normal = 4 },
        .{ .poisson = 6 },
        .{ .uniform = 5 },
        .{ .exponential = 6 },
    }) |d| {
        var i: usize = 0;
        while (i < 2000) : (i += 1) try std.testing.expect(sample(d, rng) >= 0);
    }
}

test "fixed zero is zero — no scaleOf floor sneaking in a phantom yield" {
    var prng = std.Random.DefaultPrng.init(3);
    const d = Dist{ .fixed = 0 };
    try std.testing.expectEqual(@as(f32, 0), sample(d, prng.random()));
    const st = stats(d);
    try std.testing.expectEqual(@as(f32, 0), st.p10);
    try std.testing.expectEqual(@as(f32, 0), st.p90);
    try std.testing.expectEqual(@as(f32, 0), st.mean);
}

test "poisson sample mean converges to lambda" {
    var prng = std.Random.DefaultPrng.init(1);
    const rng = prng.random();
    const d = Dist{ .poisson = 6 };
    var sum: f64 = 0;
    const n = 50000;
    var i: usize = 0;
    while (i < n) : (i += 1) sum += sample(d, rng);
    try std.testing.expect(@abs(sum / @as(f64, n) - 6) < 0.15);
}
