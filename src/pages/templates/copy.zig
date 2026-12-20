//! `copy` — the shelf's **prose leaves**: the one-line readouts and curtain lines a page
//! shows between its templates. Each names a role and takes its colors from the theme, so a
//! page says *what* a line is and never how it looks (`tools/boundary_check.sh` rejects a
//! styled or text node in a page). It also holds the words a page spells a stockpile with
//! (`stockpile`): the simulation has no type for one, only the fields of `roster.Cost`.

const std = @import("std");
const ha = @import("ha");

const roster = ha.sim.roster;
const uic = ha.ui_client;
const el = uic.elements;
const style = uic.style;
const El = el.El;

/// A stockpile's words: the two-letter unit after an amount (`12ma`, `+1–3fo`), the word in
/// running text (`materials`), the label on a heading (`Materials`) and the stock line's code
/// (`MA`).
pub const Stockpile = struct { letter: []const u8, word: []const u8, label: []const u8, abbrev: []const u8 };

/// Every stockpile's words, keyed by its `roster.Cost` field name, and coin's, which no cost
/// spends, by its own. The player reads `biomass` as materials everywhere.
pub const stockpiles = [_]struct { []const u8, Stockpile }{
    .{ "food", .{ .letter = "fo", .word = "food", .label = "Food", .abbrev = "FO" } },
    .{ "biomass", .{ .letter = "ma", .word = "materials", .label = "Materials", .abbrev = "MA" } },
    .{ "fiber", .{ .letter = "fi", .word = "fiber", .label = "Fiber", .abbrev = "FI" } },
    .{ "fuel", .{ .letter = "fu", .word = "fuel", .label = "Fuel", .abbrev = "FU" } },
    .{ "metal", .{ .letter = "me", .word = "metal", .label = "Metal", .abbrev = "ME" } },
    .{ "minerals", .{ .letter = "mi", .word = "minerals", .label = "Minerals", .abbrev = "MI" } },
    .{ "coin", .{ .letter = "co", .word = "coin", .label = "Coin", .abbrev = "CO" } },
};

/// The words of the stockpile named `name` (a `roster.Cost` field, or `coin`), or null.
pub fn stockpileNamed(name: []const u8) ?Stockpile {
    for (stockpiles) |s| if (std.mem.eql(u8, s[0], name)) return s[1];
    return null;
}

/// The words of the stockpile named `name`, which the table must hold.
pub fn stockpile(comptime name: []const u8) Stockpile {
    return comptime stockpileNamed(name) orelse @compileError("copy.stockpiles has no words for `" ++ name ++ "`");
}

/// The fields of `roster.Cost` that are stockpiles, in field order: every amount but the body's
/// `energy` and the clock's `hours` (the `items` are goods). Each has words in `stockpiles`.
pub const cost_stockpiles = blk: {
    const fields = @typeInfo(roster.Cost).@"struct".field_names;
    var out: [fields.len][]const u8 = undefined;
    var n: usize = 0;
    for (fields) |f| {
        if (@FieldType(roster.Cost, f) != f32 or std.mem.eql(u8, f, "energy") or std.mem.eql(u8, f, "hours")) continue;
        _ = stockpile(f);
        out[n] = f;
        n += 1;
    }
    const list = out[0..n].*;
    break :blk list;
};

/// What a list says when nothing matches: body size in the quiet `line2`.
pub fn empty_line(parent: El, id: []const u8, text: []const u8) !El {
    return (try parent.text(id, text)).with_style(.{ style.body, style.faint });
}

/// A curtain's one spoken line: h2 in the foreground.
pub fn headline(parent: El, id: []const u8, text: []const u8) !El {
    return (try parent.text(id, text)).with_style(.{ style.h2, style.ink(.fg) });
}

/// The prose measure of a curtain dialog, logical px: the width a `lede` wraps at so a note
/// reads as a paragraph instead of stretching a `fit_children` panel to one long line.
pub const prose_measure: f32 = 320;

/// The dim paragraph under a headline. With a `measure`, the prose wraps on word boundaries
/// at that logical width instead of stretching its panel to one long line.
pub fn lede(parent: El, id: []const u8, text: []const u8, measure: ?f32) !El {
    const node = if (measure) |w| try parent.text_fit(id, text, .{ .wrap = w }) else try parent.text(id, text);
    return node.with_style(.{ style.body, style.muted });
}

test "biomass reads as materials, and every stockpile a cost spends has words and a two-letter unit" {
    const testing = std.testing;
    try testing.expectEqualStrings("ma", stockpile("biomass").letter);
    try testing.expectEqualStrings("materials", stockpile("biomass").word);
    try testing.expectEqualStrings("Materials", stockpile("biomass").label);
    try testing.expectEqualStrings("MA", stockpile("biomass").abbrev);
    try testing.expectEqualStrings("co", stockpileNamed("coin").?.letter);
    try testing.expect(stockpileNamed("energy") == null and stockpileNamed("materials") == null);
    try testing.expectEqual(@as(usize, 6), cost_stockpiles.len);
    inline for (cost_stockpiles) |field| try testing.expectEqual(@as(usize, 2), stockpile(field).letter.len);
}
