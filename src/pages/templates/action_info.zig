//! Shared read-side helpers over a verb's yields — which one dominates (by mean), its display
//! band, the yield a tile writes, and the icon for its distribution shape. Used by the action
//! presentations (`action_tile`, the generator tile and the recipe dialog) so they never drift
//! on the pick.

const std = @import("std");
const ha = @import("ha");
const roster = ha.sim.data.roster;
const dist = ha.sim.kernel.dist;
const Verb = ha.sim.rules.effects.Verb;

pub const Dominant = struct {
    band: ha.sim.kernel.dist.Stats,
    kind: ha.sim.kernel.dist.Kind,
    /// The resource's two-letter unit (`fo`, `ma`).
    letter: []const u8,
    /// "food"/"materials" — the teaching card's spelled-out form.
    word: []const u8,
};

/// The dominant yield of a verb's effective terms, by mean — the one a compact presentation
/// shows. Null when the verb draws nothing at completion.
pub fn dominant(act: u8, output: *const roster.Output) ?Dominant {
    var best: ?Dominant = null;
    for (std.enums.values(roster.Resource)) |r| {
        const d = output.get(r) orelse continue;
        const band = ha.sim.kernel.dist.stats(d.asDist());
        if (best == null or band.mean > best.?.band.mean) {
            best = .{ .band = band, .kind = d.kind(), .letter = r.letterIn(act), .word = r.wordIn(act) };
        }
    }
    return best;
}

/// The good a verb's terms yield the most of, by mean, its draw moved by the goods the agent
/// holds (`Verb.items`). Null when it yields no good.
pub const DominantGood = struct { band: dist.Stats, kind: dist.Kind, id: []const u8 };

pub fn dominantGood(verb: *const Verb) ?DominantGood {
    var best: ?DominantGood = null;
    for (verb.output.items) |it| {
        const d = verb.items.of(it.draw);
        const band = dist.stats(d.asDist());
        if (best == null or band.mean > best.?.band.mean) best = .{ .band = band, .kind = d.kind(), .id = it.id };
    }
    return best;
}

/// A good's name in a sentence (`rope bag`), or its id when the roster has no such good.
pub fn goodWord(cat: *const roster.Catalog, id: []const u8, buf: *[48]u8) []const u8 {
    const gi = cat.goodIndex(id) orelse return id;
    return ha.sim.rules.capital.lowerName(cat.goods[gi].name, buf);
}

/// What a tile writes for a verb's yield, and the shape its curve icon draws.
pub const Yield = struct {
    kind: dist.Kind = .fixed,
    text: []const u8,
};

/// What one run of `verb` draws, at `quality` (the labor quality a begin locks in; 1 for a
/// generator's collection): the dominant resource's p10–p90 band with its letter (`+1–2fo`);
/// else the good it yields the most of, by name (`+1 sandals`, `+3–7 flour`); else the vigor it
/// restores (`+1.5v`); else `+0`.
pub fn yieldOf(cat: *const roster.Catalog, act: u8, buf: []u8, verb: *const Verb, quality: f32) Yield {
    if (dominant(act, &verb.output)) |dom| return .{ .kind = dom.kind, .text = bandText(buf, dom.band, quality, dom.letter, "") };
    if (dominantGood(verb)) |g| {
        var wbuf: [48]u8 = undefined;
        return .{ .kind = g.kind, .text = bandText(buf, g.band, quality, "", goodWord(cat, g.id, &wbuf)) };
    }
    if (verb.output.vigor > 0) return .{ .text = std.mem.print(buf, "+{d:.1}v", .{verb.output.vigor}) catch "+?v" };
    return .{ .text = "+0" };
}

/// `+lo–hi` (or `+n` where they meet) of a p10–p90 band at `quality`, then a resource's letter
/// or a good's word.
fn bandText(buf: []u8, b: dist.Stats, quality: f32, letter: []const u8, word: []const u8) []const u8 {
    const lo = @round(b.p10 * quality);
    const hi = @round(b.p90 * quality);
    const sep: []const u8 = if (word.len > 0) " " else "";
    return if (lo == hi)
        std.mem.print(buf, "+{d:.0}{s}{s}{s}", .{ hi, letter, sep, word }) catch "+?"
    else
        std.mem.print(buf, "+{d:.0}\u{2013}{d:.0}{s}{s}{s}", .{ lo, hi, letter, sep, word }) catch "+?";
}

/// The letter an amount of resource `r` is written with.
pub fn letterOf(act: u8, r: roster.Resource) []const u8 {
    return r.letterIn(act);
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

test "a tile writes a verb's goods by name, a resource by its letter, at the quality given" {
    const testing = std.testing;
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    const goods = ha.sim.rules.stacks.Held{};
    var buf: [48]u8 = undefined;

    // Making sandals yields one pair, a fixed draw.
    const sandals = ha.sim.rules.effects.terms(&cat, &goods, null, cat.actionIndex("make_sandals").?, .temperate);
    const made = yieldOf(&cat, 1, &buf, &sandals, 1);
    try testing.expectEqualStrings("+1 sandals", made.text);
    try testing.expectEqual(dist.Kind.fixed, made.kind);

    // A resource keeps its letter, and quality scales the band.
    const traps = ha.sim.rules.effects.terms(&cat, &goods, null, cat.actionIndex("check_traps").?, .temperate);
    try testing.expectEqualStrings("+0\u{2013}3fo", yieldOf(&cat, 1, &buf, &traps, 1).text);
    try testing.expectEqualStrings("+0\u{2013}2fo", yieldOf(&cat, 1, &buf, &traps, 0.5).text);
}
