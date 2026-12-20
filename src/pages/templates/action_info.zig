//! Shared read-side helpers over a verb's terms — what a run costs (`costText`), the good its
//! yield names (the one it yields most, by mean), the yield a tile writes, and the icon for its
//! distribution shape. Used by the action presentations (`action_tile`, the generator tile and
//! the recipe dialog) so they never drift on the pick. A good is named by its tag as written
//! (`actions.goodName`): the files give no other name.

const std = @import("std");
const ha = @import("ha");
const roster = ha.sim.formats.roster;
const dist = ha.sim.kernel.dist;
const Verb = ha.sim.queries.effects.Verb;

const copy = @import("./copy.zig");
const fmt = @import("../fmt.zig");

/// What one run of `cost` pays, in the tile's metrics: the energy, then every stockpile it spends
/// by its letter, then every good by its name (`−2e −0.3fo`, `−2e −2 Corn`).
pub fn costText(buf: []u8, cost: *const roster.Cost) []const u8 {
    var wr = std.Io.Writer.fixed(buf);
    var ebuf: [8]u8 = undefined;
    wr.print("\u{2212}{s}e", .{fmt.fmt_amount(&ebuf, cost.energy)}) catch {};
    inline for (copy.cost_stockpiles) |field| {
        const n = @field(cost, field);
        if (n > 0) {
            var nbuf: [8]u8 = undefined;
            wr.print(" \u{2212}{s}{s}", .{ fmt.fmt_amount(&nbuf, n), copy.stockpile(field).letter }) catch {};
        }
    }
    for (cost.items) |it| {
        var nbuf: [8]u8 = undefined;
        wr.print(" \u{2212}{s} {s}", .{ fmt.fmt_amount(&nbuf, it.n), it.name }) catch {};
    }
    return wr.buffered();
}

/// The good a verb's terms yield the most of, by mean, its draw scaled by the verb's yield. Null
/// when it yields nothing.
pub const DominantGood = struct { band: dist.Stats, kind: dist.Kind, name: []const u8 };

pub fn dominantGood(verb: *const Verb) ?DominantGood {
    var best: ?DominantGood = null;
    for (verb.output.items) |it| {
        const d = it.draw.scaledBy(verb.yield);
        const band = dist.stats(d);
        if (best == null or band.mean > best.?.band.mean) best = .{ .band = band, .kind = d, .name = it.name };
    }
    return best;
}

/// What a tile writes for a verb's yield, and the shape its curve icon draws.
pub const Yield = struct {
    kind: dist.Kind = .fixed,
    text: []const u8,
};

/// What one run of `verb` draws, at `quality` (the labor quality a begin locks in; 1 for a
/// generator's collection): the p10–p90 band of the good it yields the most of, by name
/// (`+1 Sandals`, `+3–7 Flour`); else `+0`.
pub fn yieldOf(buf: []u8, verb: *const Verb, quality: f32) Yield {
    const g = dominantGood(verb) orelse return .{ .text = "+0" };
    return .{ .kind = g.kind, .text = bandText(buf, g.band, quality, g.name) };
}

/// `+lo–hi name` (or `+n name` where they meet) of a p10–p90 band at `quality`.
fn bandText(buf: []u8, b: dist.Stats, quality: f32, name: []const u8) []const u8 {
    const lo = @round(b.p10 * quality);
    const hi = @round(b.p90 * quality);
    return if (lo == hi)
        std.mem.print(buf, "+{d:.0} {s}", .{ hi, name }) catch "+?"
    else
        std.mem.print(buf, "+{d:.0}\u{2013}{d:.0} {s}", .{ lo, hi, name }) catch "+?";
}

/// The tiny curve icon for a distribution shape — a tile's one-glance risk profile.
pub fn kind_icon(kind: ha.sim.kernel.dist.Kind) []const u8 {
    return switch (kind) {
        .normal => ha.assets.svg.dist_normal,
        .poisson => ha.assets.svg.dist_poisson,
        .uniform => ha.assets.svg.dist_uniform,
        .exponential => ha.assets.svg.dist_exponential,
        .fixed => ha.assets.svg.dist_fixed,
    };
}

test "a tile writes a verb's goods by name at the quality given, and its cost by letter and name" {
    const testing = std.testing;
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const effects = ha.sim.queries.effects;
    var buf: [48]u8 = undefined;

    // Making sandals yields one pair, a fixed draw.
    const sandals = effects.terms(roster.find_recipe(&cat, "make_sandals").?, .temperate);
    const made = yieldOf(&buf, &sandals, 1);
    try testing.expectEqualStrings("+1 Sandals", made.text);
    try testing.expectEqual(dist.Kind.fixed, made.kind);

    // Quality scales the band, and a harsher run's yield the draw.
    const traps = effects.terms(roster.find_recipe(&cat, "check_traps").?, .temperate);
    try testing.expectEqualStrings("+0\u{2013}3 Meat", yieldOf(&buf, &traps, 1).text);
    try testing.expectEqualStrings("+0\u{2013}2 Meat", yieldOf(&buf, &traps, 0.5).text);
    try testing.expectEqualStrings("\u{2212}2e \u{2212}0.3fo", costText(&buf, &traps.cost));
    const flour = roster.find_recipe(&cat, "make_flour").?;
    try testing.expectEqualStrings("\u{2212}2e \u{2212}2 Corn", costText(&buf, &flour.cost));
}
