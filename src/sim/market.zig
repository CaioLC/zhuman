//! `market` — the shapes of trade, held on `Sim` (`res.zig`) and read and written by the
//! passerby, barter, merchant and Exchange systems and queries.
//!
//! The passerby and the Coin Merchant, as authoritative **simulation** state: the encounter and
//! the merchant's visit held on `Sim`, the typed bundles and quotes a trade moves, and the
//! board's authored rates.
//!
//! Act I's only counterparty is a passerby who wanders in, lingers a while with a finite
//! satchel, and leaves, and who comes only to an actor with a camp (`Schedule.camp_kinds`). The
//! encounter is a clock-driven **state machine** —
//! `absent → approaching → present → departed → absent` — living on `Sim` beside the run's other
//! non-component state (the log, the reach-set), and advanced by the passerby system
//! (`systems/passerby.zig`). The UI **reads** the encounter; it never infers it from a hardcoded
//! day, so hiding the strip (STRUCTURE, a tab switch) cannot change whether a passerby is here,
//! and the deal a player opens is the same encounter the strip reports.
//!
//! **Stable identity.** Each arrival bumps a monotonic `id`; a quote/offer captured mid-visit
//! carries that id, so a barter can tell "the passerby I was dealing with" from "a different one
//! who has since arrived" — the revision check `barter.resolve` revalidates against.
//!
//! **Finite inventory.** A visit refills a small satchel (per-ware amounts). Whatever the
//! passerby hands over comes out of it — the food, materials or tool a buy receives, and the
//! payment for a sell — and whatever the player hands over goes into it; a quote that would
//! overdraw it is refused, and it does not regenerate until the *next* arrival — scarcity is
//! per-encounter, not per-frame.
//!
//! **The spread.** The passerby values a food at `food_bid` materials when an agent gives food
//! and at `food_ask` when an agent takes it, so a round trip loses a third. The fishing net is
//! offered only to a holder of the fishing rod, and the work gloves only to a holder of the
//! hatchet (`queries.market.prerequisite`).
//!
//! **Memory.** Within a visit every price is fixed and every lot finite, in both directions: the
//! satchel bounds what the passerby hands over and `queries.market.wanted` bounds the lots of a
//! ware it takes. Between visits it remembers what moved. Each ware carries a price `level`
//! (`queries.market.modifier`, a tenth of the board's price a step, within `passerby_swing`
//! steps); when the passerby leaves, `passerby.remember` rolls each level against the lots
//! traded that visit (`queries.market.reprice`), so a ware that sold well is likely dearer on
//! the next visit and one that sat unsold likely cheaper, never certainly. The tallies count
//! lots whoever traded them; nothing here names the player. The Coin Merchant keeps the same
//! memory over its lots (`merchant.Visit`).
//!
//! The reads of this state, the board's prices and quotes and a quote's refusal among them, are
//! `queries/market.zig`; `barter.zig` resolves a quote atomically and `capital.zig` owns tool
//! supersession.

const std = @import("std");
const roster = @import("./formats/roster.zig");

// ============================ A trader's memory ================================
//
// What a trader carries from one visit to the next: a price level per ware, moved by chance
// against the lots traded in the visit that just ended (`queries.market.reprice`). Shared by
// the passerby and the Coin Merchant, and blind to who traded.

/// The bound of a price level either side of the board's price: four steps of a tenth.
pub const max_level: i8 = 4;
/// The bound of the passerby's levels, narrower than a trader's: two steps either side, so an
/// actor who lives by selling it one thing, visit after visit, still trades at four fifths of
/// the board's rate at worst.
pub const passerby_swing: i8 = 2;
/// The chance one traded lot is noticed; `queries.market.noticed` compounds it over a visit's
/// lots.
pub const notice_per_lot: f32 = 0.3;
/// The chance a ware that did not move at all is repriced.
pub const notice_idle: f32 = 0.3;

/// One ware's visit, from the trader's side: the lots it handed over (`out`) and took (`in`),
/// and whether it deals in that direction at all.
pub const Flow = struct { out: u32 = 0, in: u32 = 0, sells: bool = true, buys: bool = true };

// ============================ The passerby's encounter ============================

/// Where the passerby is in a visit. `absent` — no one here (the gap between visits, which
/// counts down only while the player has a camp: `Schedule.camp_kinds`);
/// `approaching` — seen coming, not yet dealable (the strip can foreshadow); `present` — here
/// with wares, the only phase a deal opens in; `departed` — just left (a beat before `absent`,
/// so the departure reads as an event rather than a silent disappearance).
pub const Phase = enum { absent, approaching, present, departed };

/// The kinds of thing a passerby's satchel can hold in Act I: Food, generic Materials, and the
/// five goods it carries — the fishing rod (`fish_hook`) and hatchet (`whetstone`), the fishing
/// net, the work gloves and the cookpot. The amount per slot lives in `Encounter.stock`,
/// indexed by `@backingInt`; a ware appended here reads as zero from a save written before it.
pub const Ware = enum { food, biomass, fish_hook, whetstone, fish_net, work_gloves, cookpot };
pub const ware_count = @typeInfo(Ware).@"enum".field_names.len;

/// The authoritative encounter. Held on `Sim`; ticked once per frame from the clock.
pub const Encounter = struct {
    phase: Phase = .absent,
    /// Monotonic visit identity — bumped on each arrival so a captured quote can be revalidated
    /// against "still the same passerby". `0` means "no one has ever visited this run".
    id: u32 = 0,
    /// Seconds left in the current phase. Drives the deterministic transitions in
    /// `passerby.tick`.
    remaining: f32 = 0,
    /// The current visit's finite satchel — the amount of each `Ware` still available.
    /// Fractional, since a repriced lot pays fractions. Refilled on arrival, drawn down
    /// by what the passerby hands over and topped up by what it takes, never regenerated until
    /// the next arrival.
    stock: [ware_count]f32 = @splat(0),
    /// What this visit has moved, from the player's side — signed units of each `Ware` (paid
    /// out negative, received positive). The trade dialog's footer reads it; arrival clears it.
    visit: [ware_count]f32 = @splat(0),
    /// Lots of each `Ware` sold to the passerby this visit, by anyone, through its sell lot:
    /// counted against `queries.market.wanted` and read by `passerby.remember`. Arrival
    /// clears it.
    sold: [ware_count]u16 = @splat(0),
    /// Lots of each `Ware` bought from the passerby this visit, by anyone, through its buy lot.
    /// Read by `passerby.remember`; arrival clears it.
    bought: [ware_count]u16 = @splat(0),
    /// The price level of each `Ware`, carried from visit to visit
    /// (`queries.market.modifier`). Food's level is the one rate food and materials change
    /// hands at, so materials' own stays 0.
    level: [ware_count]i8 = @splat(0),
};

/// How long each phase lasts and what a fresh satchel holds. Authored constants (not a hardcoded
/// *day*): the encounter clock is its own thing, so a design tweak to visit cadence never touches
/// the day counter or any screen. Durations are in **in-game seconds** via `secs_per_day`.
pub const Schedule = struct {
    /// The camp a visit waits on: the buildable good kinds the player owns before the passerby
    /// sets out (absent → approaching). Nobody comes to trade with someone who has nothing.
    camp_kinds: u32 = 2,
    /// The quiet gap between visits (absent → approaching), counted only while the camp stands.
    gap_days: f32 = 2.0,
    /// The heads-up before wares are dealable (approaching → present).
    approach_days: f32 = 0.25,
    /// A generous two-day window to inspect and complete several exchanges.
    linger_days: f32 = 2.0,
    /// The brief beat after leaving before the gap resets (departed → absent).
    depart_days: f32 = 0.15,
    /// A fresh satchel, per `Ware` (indexed by `@backingInt`): food, materials and one of each
    /// tool. Finite, and sized to carry what an actor who makes only food or only materials
    /// needs of the other between two visits.
    satchel: [ware_count]f32 = blk: {
        var s: [ware_count]f32 = @splat(0);
        s[@backingInt(Ware.food)] = 30;
        s[@backingInt(Ware.biomass)] = 60;
        s[@backingInt(Ware.fish_hook)] = 1;
        s[@backingInt(Ware.whetstone)] = 1;
        s[@backingInt(Ware.fish_net)] = 1;
        s[@backingInt(Ware.work_gloves)] = 1;
        s[@backingInt(Ware.cookpot)] = 1;
        break :blk s;
    },
};

/// What a visit's clock did in one tick (`passerby.tick`, `merchant.tickMerchant`): the
/// system that ticked it turns it into an `Arrived` or `Departed` event.
pub const Event = enum { none, arrived, departed };

// ============================ Typed bundles & quotes ===========================
//
// One **transfer representation** for everything a trade moves — Food, generic Materials, and
// owned goods — so barter resolution has a single shape to validate and apply.

/// A thing a bundle can carry: Food, generic Materials, and the goods the passerby deals in
/// (which map to owned-good components on the player side). `Item = Ware`.
pub const Item = Ware;

/// One line of a transfer: a quantity of an `Item`. `qty` is `f32` because Food is fractional;
/// whole-unit tools use integral values.
pub const Line = struct { item: Item, qty: f32 };

/// The maximum lines a bundle holds — a single Act I trade never moves more than a couple of
/// item kinds, so this is generous and keeps the bundle allocation-free.
pub const bundle_cap = 4;

/// A **typed bundle**: a fixed-capacity set of `Line`s. Both sides of a quote are bundles, so
/// "give Food+Materials, receive a fish hook" and "give a whetstone, receive Materials" are the
/// same shape. Allocation-free and copyable.
pub const Bundle = struct {
    lines: [bundle_cap]Line = undefined,
    len: usize = 0,

    pub fn add(self: *Bundle, item: Item, qty: f32) void {
        if (self.len < bundle_cap) {
            self.lines[self.len] = .{ .item = item, .qty = qty };
            self.len += 1;
        }
    }

    pub fn slice(self: *const Bundle) []const Line {
        return self.lines[0..self.len];
    }

    /// The quantity of `item` in this bundle (0 if absent) — used by affordability/apply.
    pub fn qtyOf(self: *const Bundle, item: Item) f32 {
        var total: f32 = 0;
        for (self.slice()) |l| if (l.item == item) {
            total += l.qty;
        };
        return total;
    }

    /// A one-item bundle — the common case (a whole tool, or a lump of one resource).
    pub fn one(item: Item, qty: f32) Bundle {
        var b = Bundle{};
        b.add(item, qty);
        return b;
    }
};

/// Which way a quote runs, from the agent's point of view. `buy` — the agent **gives** Food/
/// Materials and **receives** a ware; `sell` — the agent **gives** a ware and **receives**
/// Food or Materials. One enum both the dialog tabs and the resolver read.
pub const Direction = enum { buy, sell };

/// Why a quote cannot be taken right now — a player-readable reason, not a silent disable. `none`
/// means it is takeable. `stale`/`departed` are the encounter-revision failures
/// `barter.resolve` revalidates; `sold_out`/`unaffordable` are the stock/holdings failures.
pub const Refusal = enum {
    none,
    unaffordable,
    sold_out,
    stale,
    departed,

    pub fn reason(self: Refusal) []const u8 {
        return switch (self) {
            .none => "",
            .unaffordable => "You can't cover that.",
            .sold_out => "Sold out.",
            .stale => "That offer has changed.",
            .departed => "The passerby has gone.",
        };
    }
};

/// A **quote**: one concrete offer the player can weigh, with everything barter needs to revalidate
/// and everything the dialog needs to render. Captured against a specific encounter visit (`rev` =
/// the encounter `id` at capture) so barter can tell a live quote from one whose passerby has left
/// or been replaced. `id` is a stable per-catalog offer identity (which line of the passerby's
/// board this is). Its amounts are the board's at the visit's price levels, fixed until the
/// passerby leaves.
pub const Quote = struct {
    id: u32,
    rev: u32,
    direction: Direction,
    give: Bundle,
    receive: Bundle,
    /// Lots of this offer still available this visit: a buy, what the satchel holds of it; a
    /// sell, what the passerby still wants of the ware and its satchel can pay for. 0 ⇒ sold out.
    stock: u16 = 1,

    /// The same quote taken `lots` times over: every line scaled linearly. Stock counts lots.
    pub fn times(self: *const Quote, lots: u16) Quote {
        var q = self.*;
        const k: f32 = @floatFromInt(lots);
        for (q.give.lines[0..q.give.len]) |*l| l.qty *= k;
        for (q.receive.lines[0..q.receive.len]) |*l| l.qty *= k;
        return q;
    }
};

// ============================ The passerby's board ==========================
//
// The board's two food rates. The quotes the board posts from them are `queries/market.zig`'s.

/// Materials a food costs to take, at level 0. The two rates sit either side of what bare hands
/// make of an hour (about a material for a food), so an actor good at one of the two gains by
/// trading for the other.
pub const food_ask: f32 = 1.2;
/// Materials a food fetches when given, at level 0.
pub const food_bid: f32 = 0.8;

// ============================ The Act II merchant's visits =========================
//

/// The Coin Merchant's lots, a stand-in: finite, priced in the stub Coin and authored here in
/// place of a stock and a valuation of the merchant's own (`docs/roadmap.md`). A term (`roster.ItemAmount`) names a
/// stockpile or a good; a lot is one unit of trade, scaled linearly by the lots
/// taken. `stock` is the lots dealt per visit: what the merchant carries of a BUY lot, what it
/// takes of a SELL lot. The coin side is the board's price, scaled by the lot's price level
/// (`queries.merchant.amount`). The visit they are dealt in is `Visit`; the reads
/// of a lot against it are `queries/merchant.zig`, and `systems/merchant.zig` runs the visits and
/// settles a deal.
pub const merchant = struct {
    // The Coin Merchant stays a few days, packs up, and comes back after a short absence with fresh
    // stock. A smaller clock than the passerby's: two phases, a visit identity that bumps on each
    // return (so a lot sold out last visit is restocked), and an `Event` at each edge. It keeps the
    // passerby's memory: a price level per lot, rolled when the cart leaves against the lots dealt
    // that visit. Ticked off the
    // sim clock in Act II only, by the `merchant` system (`systems/merchant.zig`), and read by the
    // dialog and the strip; its lots are `lots` below.

    /// How many lots the merchant deals in (`lots`): the length of a visit's per-lot arrays.
    pub const lot_count = lots.len;

    pub const Visit = struct {
        present: bool = true,
        /// Bumps on every return.
        id: u32 = 1,
        /// Seconds left in the current phase; negative until the first tick seeds the stay.
        remaining: f32 = -1,
        /// Lots dealt this visit, by lot index and by anyone; a lot's stock left is its record's
        /// stock less this. The `merchant` system clears it when a new visit begins.
        taken: [lot_count]u16 = @splat(0),
        /// The price level of each lot's coin side, carried from visit to visit
        /// (`queries.market.modifier`). The lots of one item share a level, kept at the first of
        /// them (`group_of`).
        level: [lot_count]i8 = @splat(0),
    };

    pub const Schedule = struct {
        stay_days: f32 = 3.0,
        away_days: f32 = 1.5,
    };

    pub const Lot = struct {
        id: u32,
        sell: bool = false,
        lot: []const u8,
        /// A note on the lot itself. A BUY lot of a good shows the good's roster `effect` instead
        /// (`queries.merchant.effectOf`), so it carries none here.
        effect: []const u8 = "",
        price: []const roster.ItemAmount,
        receive: []const roster.ItemAmount,
        stock: u32,
        consequence: []const u8 = "",
    };

    pub const lots = [_]Lot{
        .{ .id = 1, .lot = "Fiber \u{00d7}6", .price = &.{.{ .name = "coin", .n = 5 }}, .receive = &.{.{ .name = "fiber", .n = 6 }}, .stock = 3 },
        .{ .id = 2, .lot = "Minerals \u{00d7}5", .price = &.{.{ .name = "coin", .n = 7 }}, .receive = &.{.{ .name = "minerals", .n = 5 }}, .stock = 2 },
        .{ .id = 3, .lot = "Fuel \u{00d7}4", .price = &.{.{ .name = "coin", .n = 8 }}, .receive = &.{.{ .name = "fuel", .n = 4 }}, .stock = 2 },
        .{ .id = 4, .lot = "Metal \u{00d7}3", .price = &.{.{ .name = "coin", .n = 12 }}, .receive = &.{.{ .name = "metal", .n = 3 }}, .stock = 2 },
        .{ .id = 5, .lot = "Food \u{00d7}10", .effect = "preserved, keeps well", .price = &.{.{ .name = "coin", .n = 8 }}, .receive = &.{.{ .name = "food", .n = 10 }}, .stock = 3 },
        .{ .id = 6, .lot = "Materials \u{00d7}15", .effect = "baled fibre", .price = &.{.{ .name = "coin", .n = 5 }}, .receive = &.{.{ .name = "biomass", .n = 15 }}, .stock = 4 },
        .{ .id = 7, .lot = "Brick \u{00d7}4", .price = &.{.{ .name = "coin", .n = 9 }}, .receive = &.{.{ .name = "Brick", .n = 4 }}, .stock = 2 },
        .{ .id = 8, .lot = "Glass \u{00d7}1", .price = &.{.{ .name = "coin", .n = 22 }}, .receive = &.{.{ .name = "Glass", .n = 1 }}, .stock = 1 },
        .{ .id = 9, .lot = "Pick axe \u{00d7}1", .price = &.{.{ .name = "coin", .n = 26 }}, .receive = &.{.{ .name = "PickAxe", .n = 1 }}, .stock = 2 },
        .{ .id = 10, .lot = "Fishing net \u{00d7}1", .price = &.{.{ .name = "coin", .n = 18 }}, .receive = &.{.{ .name = "FishingNet", .n = 1 }}, .stock = 1, .consequence = "Fishing costs less and catches more." },
        .{ .id = 11, .lot = "Carpenter bench \u{00d7}1", .price = &.{.{ .name = "coin", .n = 60 }}, .receive = &.{.{ .name = "CarpenterBench", .n = 1 }}, .stock = 1 },
        .{ .id = 101, .sell = true, .lot = "Materials \u{00d7}6", .price = &.{.{ .name = "biomass", .n = 6 }}, .receive = &.{.{ .name = "coin", .n = 5 }}, .stock = 4 },
        .{ .id = 102, .sell = true, .lot = "Food \u{00d7}8", .price = &.{.{ .name = "food", .n = 8 }}, .receive = &.{.{ .name = "coin", .n = 4 }}, .stock = 4 },
        .{ .id = 103, .sell = true, .lot = "Fuel \u{00d7}4", .price = &.{.{ .name = "fuel", .n = 4 }}, .receive = &.{.{ .name = "coin", .n = 6 }}, .stock = 4 },
        .{ .id = 104, .sell = true, .lot = "Minerals \u{00d7}3", .price = &.{.{ .name = "minerals", .n = 3 }}, .receive = &.{.{ .name = "coin", .n = 4 }}, .stock = 4 },
        .{ .id = 105, .sell = true, .lot = "Metal \u{00d7}3", .price = &.{.{ .name = "metal", .n = 3 }}, .receive = &.{.{ .name = "coin", .n = 9 }}, .stock = 4 },
        .{ .id = 106, .sell = true, .lot = "Fiber \u{00d7}5", .effect = "spun this morning", .price = &.{.{ .name = "fiber", .n = 5 }}, .receive = &.{.{ .name = "coin", .n = 3 }}, .stock = 4 },
        .{ .id = 107, .sell = true, .lot = "Forge \u{00d7}1", .price = &.{.{ .name = "Forge", .n = 1 }}, .receive = &.{.{ .name = "coin", .n = 30 }}, .stock = 1, .consequence = "A spare goes first; the forge you use keeps its verb." },
        .{ .id = 108, .sell = true, .lot = "Firepit \u{00d7}1", .price = &.{.{ .name = "Firepit", .n = 1 }}, .receive = &.{.{ .name = "coin", .n = 7 }}, .stock = 2 },
    };

    /// The item lot `i` deals in: what a BUY lot hands over, what a SELL lot takes.
    fn itemOf(comptime i: usize) []const u8 {
        return if (lots[i].sell) lots[i].price[0].name else lots[i].receive[0].name;
    }

    /// For each lot, the first lot of its item: where the item's price level is kept, so a BUY lot
    /// and the SELL lot of the same item move together and the spread between them holds.
    pub const group_of: [lots.len]u8 = blk: {
        @setEvalBranchQuota(20_000);
        var g: [lots.len]u8 = undefined;
        for (0..lots.len) |i| {
            g[i] = i;
            for (0..i) |j| if (std.mem.eql(u8, itemOf(i), itemOf(j))) {
                g[i] = g[j];
                break;
            };
        }
        break :blk g;
    };
};

/// The Exchange's authored terms: its price and the population it waits on. Whether it stands is
/// `State`, held on `Sim.exchange`; where it stands is read in `queries/exchange.zig`, and `systems/exchange.zig`
/// raises it.
pub const exchange = struct {
    /// Whether the Exchange stands: raised once, after which the settlement reads as Act III. Held
    /// on `Sim`.
    pub const State = struct {
        standing: bool = false,
    };

    /// The Exchange's price, the prototype's (`act-ii.html`).
    pub const cost = roster.Cost{ .biomass = 80, .minerals = 40, .metal = 24 };

    /// The population the Exchange waits on: strictly more than this many people.
    pub const people_needed: f32 = 500;
};

// ============================ Tests =====================================================

test "bundle carries typed lines and reports quantities" {
    var b = Bundle{};
    b.add(.food, 2.5);
    b.add(.biomass, 6);
    try std.testing.expectEqual(@as(usize, 2), b.len);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), b.qtyOf(.food), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 6), b.qtyOf(.biomass), 1e-6);
    try std.testing.expectEqual(@as(f32, 0), b.qtyOf(.fish_hook)); // absent ⇒ 0
    // The one-item convenience form.
    const w = Bundle.one(.whetstone, 1);
    try std.testing.expectEqual(@as(f32, 1), w.qtyOf(.whetstone));
}
