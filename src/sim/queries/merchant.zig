//! The reads of the Coin Merchant's lots against its visit (`market.zig`'s `merchant.lots` and
//! `merchant.Visit`): a lot's price level, what one of its terms moves at that level, the effect
//! text it shows and its stock left. The merchant dialog reads them, and `systems/merchant.zig`,
//! which runs the visits and settles a deal, asks them again at apply time.

const std = @import("std");
const market = @import("./market.zig");
const ledger = @import("./ledger.zig");
const roster = @import("../roster.zig");
const res_mod = @import("../res.zig");

const MerchantVisit = res_mod.market.MerchantVisit;
const MerchantTerm = res_mod.merchant.MerchantTerm;
const lots = res_mod.merchant.lots;
const group_of = res_mod.merchant.group_of;

/// Lot `i`'s price level this visit.
pub fn levelOf(visit: *const MerchantVisit, i: usize) i8 {
    return visit.level[group_of[i]];
}

/// What one of lot `i`'s terms moves this visit: a coin term at the lot's price level, any
/// other as authored.
pub fn amount(visit: *const MerchantVisit, i: usize, term: MerchantTerm) f32 {
    return if (std.mem.eql(u8, term.item, "coin")) market.priced(term.n, levelOf(visit, i)) else term.n;
}

/// The effect text lot `i` shows: a BUY lot of a good, by its tag's name, reads the good's roster
/// `copy`, which may be none; any other lot, a building's among them, its own note, which may be
/// empty.
pub fn effectOf(cat: *const roster.Catalog, i: usize) []const u8 {
    const lot = &lots[i];
    if (!lot.sell) if (ledger.item(cat, lot.receive[0].item)) |item| switch (item) {
        .good => |gi| return cat.goods[gi].copy,
        .resource, .building => {},
    };
    return lot.effect;
}

/// Lot `i`'s stock left this visit.
pub fn stockLeft(visit: *const MerchantVisit, i: usize) ?u32 {
    return lots[i].stock -| visit.taken[i];
}
