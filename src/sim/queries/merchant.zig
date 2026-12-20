//! The reads of the Coin Merchant's lots against its visit (`market.zig`'s `merchant.lots` and
//! `merchant.Visit`): a lot's price level, what one of its terms moves at that level, the effect
//! text it shows and its stock left. The merchant dialog reads them, and `systems/merchant.zig`,
//! which runs the visits and settles a deal, asks them again at apply time.

const std = @import("std");
const market = @import("./market.zig");
const roster = @import("../formats/roster.zig");
const tags = @import("../tags.zig");
const market_mod = @import("../market.zig");

const Visit = market_mod.merchant.Visit;
const lots = market_mod.merchant.lots;
const group_of = market_mod.merchant.group_of;

/// Lot `i`'s price level this visit.
pub fn levelOf(visit: *const Visit, i: usize) i8 {
    return visit.level[group_of[i]];
}

/// What one of lot `i`'s terms moves this visit: a coin term at the lot's price level, any
/// other as authored.
pub fn amount(visit: *const Visit, i: usize, term: roster.ItemAmount) f32 {
    return if (std.mem.eql(u8, term.name, "coin")) market.priced(term.n, levelOf(visit, i)) else term.n;
}

/// The effect text lot `i` shows: a BUY lot of a good, by its tag's name, reads the good's roster
/// `copy`, which may be none; any other lot, a building's among them, its own note, which may be
/// empty.
pub fn effectOf(cat: *const roster.Catalog, i: usize) []const u8 {
    const lot = &lots[i];
    if (!lot.sell) if (roster.find_good_named(cat, lot.receive[0].name)) |g| {
        if (!g.tag(tags.Building)) return g.copy orelse "";
    };
    return lot.effect;
}

/// Lot `i`'s stock left this visit.
pub fn stockLeft(visit: *const Visit, i: usize) ?u32 {
    return lots[i].stock -| visit.taken[i];
}
