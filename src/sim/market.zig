//! `market` — the shapes of trade, held on `Sim` (`res.zig`) and read and written by the
//! passerby and barter systems and queries.
//!
//! The passerby as simulation state: the encounter held on `Sim`, the typed bundles and quotes a
//! trade moves, and the board's authored rates. The UI reads the encounter from here and never
//! infers it from a day, because the strip can be hidden while the passerby is still present. The
//! reads are `queries/market.zig`.

const std = @import("std");

// ============================ A trader's memory ================================
//
// What a trader carries from one visit to the next: a price level per ware, moved by chance
// against the lots traded in the visit that just ended (`queries.market.reprice`), and blind to
// who traded.

/// The bound of a price level either side of the board's price: four steps of a tenth.
pub const max_level: i8 = 4;
/// The bound of the passerby's levels, narrower than a trader's: two steps either side, so an
/// actor who lives by selling it one thing, visit after visit, still trades at four fifths of
/// the board's rate at worst.
pub const passerby_swing: i8 = 2;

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

/// What a visit's clock did in one tick (`passerby.tick`): the system that ticked it turns it
/// into a `PasserbyArrived` or `PasserbyDeparted` event.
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
