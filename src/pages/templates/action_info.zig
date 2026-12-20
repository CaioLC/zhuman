//! Shared read-side helpers over a verb's terms — what a run costs (`costText`), the good its
//! yield names (the one it yields most, by mean), the yield a tile writes, and the icon for its
//! distribution shape. Used by the action presentations (`action_tile`, the generator tile and
//! the recipe dialog) so they never drift on the pick. A good is named by its tag as written
//! (`actions.goodName`): the files give no other name.

const std = @import("std");
const ha = @import("ha");
const roster = ha.sim.roster;
const dist = ha.sim.kernel.dist;
const Verb = ha.sim.queries.effects.Verb;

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
pub fn dominant(output: *const roster.Output) ?Dominant {
    var best: ?Dominant = null;
    for (std.enums.values(roster.Resource)) |r| {
        const d = output.get(r) orelse continue;
        const band = ha.sim.kernel.dist.stats(d.asDist());
        if (best == null or band.mean > best.?.band.mean) {
            best = .{ .band = band, .kind = d.kind(), .letter = r.letter(), .word = r.word() };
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
    return ha.sim.kernel.text.lowerName(cat.goods[gi].name, buf);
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
pub fn yieldOf(cat: *const roster.Catalog, buf: []u8, verb: *const Verb, quality: f32) Yield {
    if (dominant(&verb.output)) |dom| return .{ .kind = dom.kind, .text = bandText(buf, dom.band, quality, dom.letter, "") };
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
