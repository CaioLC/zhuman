//! `sim.Resources`
const std = @import("std");
const comp = @import("./components.zig");
const logmod = @import("./log.zig");
const rostermod = @import("./roster.zig");
const Events = @import("./ecs.zig").Events;
const States = @import("./state.zig").States;

/// In-game hours to game-seconds (a day is 24h mapped onto `Config.secs_per_day`). Action
/// durations are authored in hours (`Requires.hours`), human-readable on the tiles, and ticked
/// in game-seconds (`Busy.remaining`).
pub fn hours_to_secs(h: f32, secs_per_day: f32) f32 {
    return h * secs_per_day / 24.0;
}

/// This frame's two timesteps, written by the host loop before systems run. `real_dt` drives
/// host concerns such as roster watching and UI motion; `dt` is real time multiplied by the
/// selected simulation speed, or zero while paused.
pub const Time = struct {
    real_dt: f32 = 0,
    dt: f32 = 0,
};

/// How hard the land is: the multipliers on what every verb and build costs and what every
/// verb yields. `effects.terms` and `effects.price` apply them, so every reader of a verb's
/// terms or a good's price (the systems, the quotes, the cards) sees the same scaled numbers.
/// The run's active difficulty is `Sim.difficulty`; `Requested.difficulty` is the one the
/// player has chosen, which becomes active when a run begins and at each day boundary.
pub const Difficulty = enum {
    abundant,
    temperate,
    harsh,
    barren,

    /// The multiplier on a verb's or a build's energy and resources. Hours are time, not a
    /// cost, and are never scaled.
    pub fn cost(self: Difficulty) f32 {
        return switch (self) {
            .abundant => 0.8,
            .temperate => 1.0,
            .harsh => 1.25,
            .barren => 1.5,
        };
    }

    /// The multiplier on a verb's yields: each draw's scale and its vigor restored.
    pub fn yield(self: Difficulty) f32 {
        return switch (self) {
            .abundant => 1.25,
            .temperate => 1.0,
            .harsh => 0.8,
            .barren => 0.65,
        };
    }

    /// What a cost is rounded to once it is scaled: the step its card prints. A verb's tile
    /// prints its costs to the tenth (`−1.7e −0.2ma`), a build's row prints whole units.
    pub const Step = enum { tenth, whole };

    /// An authored cost at this difficulty. Temperate returns it untouched. Otherwise the
    /// scaled amount is rounded to the nearest `step` (half away from zero), so the amount
    /// charged is the amount shown; a nonzero cost never rounds below one step.
    pub fn costOf(self: Difficulty, authored: f32, step: Step) f32 {
        if (self == .temperate or authored <= 0) return authored;
        const per: f32 = switch (step) {
            .tenth => 10,
            .whole => 1,
        };
        return @max(@round(authored * self.cost() * per) / per, 1 / per);
    }

    /// An authored yield at this difficulty: the draw's scale, unrounded (a draw is not a
    /// count). Temperate returns it untouched.
    pub fn yieldOf(self: Difficulty, authored: f32) f32 {
        if (self == .temperate) return authored;
        return authored * self.yield();
    }
};

/// What the player has asked of the simulation, written by the host each frame from its
/// settings before the tick. Nothing in the sim acts on it directly: `begin_run` and the day
/// boundary (`advance_clock`) copy it into the run.
pub const Requested = struct {
    /// The difficulty chosen in the settings panel: active from a new run's first breath, and
    /// in a run under way from the next day onward.
    difficulty: Difficulty = .temperate,
};

/// How tired an agent is: rested, weary (labor yields `Config.weary_yield`), spent. The band of
/// a vigor is its fraction against the two thresholds, `Config.condition(vigor.v / vigor.max)`.
/// One vocabulary for the condition word, the vigor chip's tone, the "you feel weak" log lines
/// and labor's yield step. Nothing remembers it: a crossing is the band before a change to the
/// vigor against the band after, taken where the vigor changes. `metabolize` reports its own as
/// `BandCrossed`; `actions.begin` and `capital.begin` carry theirs on `WorkBegun.weary`, because
/// the log words labor's toll ("You feel weak. Work will yield less.") apart from hunger ("You
/// feel weak with hunger.").
pub const Band = enum {
    alive,
    weary,
    spent,

    /// A band change: where the agent was and where it is now.
    pub const Crossing = struct { from: Band, to: Band };

    /// The crossing from `was` to `now`, or null when the band held.
    pub fn crossing(was: Band, now: Band) ?Crossing {
        if (was == now) return null;
        return .{ .from = was, .to = now };
    }

    /// Whether a crossing is the first step out of `alive`: what `WorkBegun.weary` says.
    pub fn wearied(c: ?Crossing) bool {
        const step = c orelse return false;
        return step.from == .alive and step.to != .alive;
    }
};

/// Tuning knobs. Never written at runtime, and deliberately not part of `Sim`, so starting a
/// fresh run does not discard a setting the player chose. They are runtime fields rather than
/// consts scattered across `actions.zig`, `systems/tick.zig` and the templates.
pub const Config = struct {
    /// Game-seconds per in-game day: the tempo every per-day rate (metabolism, starvation,
    /// spoilage-as-displayed) is expressed against, and the day counter's divisor. It lives
    /// here (not `main.zig`) so library systems can convert per-day rates to per-`dt` amounts.
    secs_per_day: f32 = 20,

    // —— condition bands ——
    /// Vigor fraction at or below which an agent is SPENT.
    spent_frac: f32 = 0.12,
    /// Vigor fraction below which an agent is WEARY.
    weary_frac: f32 = 0.35,
    /// Yield multiplier once an agent is no longer `.alive`. A constant step, not a linear
    /// slide: a slide churned the bands and felt bad.
    weary_yield: f32 = 0.7,

    // —— metabolism ——
    /// Vigor drained per day once the larder is empty, at the normal ration: about 2.5 days
    /// from a full tank to death. The drain scales with `Metabolism.rate` (`tick.metabolize`),
    /// so a meager ration starves slower than this and a lavish one faster.
    starve_per_day: f32 = 4.0,
    /// Vigor regained per day at full speed, the limit the body approaches however much it
    /// eats (`regen`).
    regen_full_per_day: f32 = 10.0,
    /// The share of full speed the normal ration regains. It sets the curve: every further
    /// normal ration closes the same share of what is left, so returns to eating diminish.
    regen_at_normal: f32 = 0.8,
    /// The bounded metabolism-rate range and default. `Metabolism.rate` is a scalar multiplier
    /// the player sets continuously; the range and default are config (not UI words), and
    /// `clampMetabolism` is the one place a rate is made legal. Normal is `1.0`; ration and
    /// feast are points inside `[min, max]`. The top is a feast far beyond what a lone actor's
    /// labor can feed. The default, the ration a body begins at, is the meagerest: a run begins
    /// poor, and the normal ration is something to work up to.
    metabolism_rate_min: f32 = 0.5,
    metabolism_rate_max: f32 = 5.0,
    metabolism_rate_default: f32 = 0.5,

    // —— capital ——
    /// Share of a cancelled build's item lines that comes back (`ledger_sys.refund`). Flat, not
    /// prorated by how far the work got: the cost is paid in full at `capital.begin` and nothing
    /// draws it down over time, so a time-proportional refund would imply a consumption schedule
    /// the sim doesn't run. What it means is salvage. The stockpiles, the energy and the hours are
    /// gone: which goods paid a stockpile was the payment's choice, and nothing keeps which.
    cancel_refund: f32 = 0.5,

    /// Which band a vigor fraction falls in. The single definition of the two
    /// thresholds: the band of a vigor is `condition(vigor.v / vigor.max)`.
    pub fn condition(self: Config, frac: f32) Band {
        if (frac <= self.spent_frac) return .spent;
        if (frac < self.weary_frac) return .weary;
        return .alive;
    }

    /// Labor's yield multiplier for an agent in this condition.
    pub fn yield_of(self: Config, c: Band) f32 {
        return if (c == .alive) 1.0 else self.weary_yield;
    }

    /// Vigor regained per day while the larder feeds an agent eating at `rate` food of
    /// `quality`: `full × (1 − (1 − at_normal)^(rate × quality))`. Saturating, so each further
    /// unit of food restores less than the one before: at the shipped 0.8, half the normal
    /// ration regains 55% of full speed and twice it 96%. Quality multiplies how far the food
    /// goes; food of no quality restores nothing. `metabolize` applies it and `outlook`
    /// projects with it.
    pub fn regen(self: Config, rate: f32, quality: u8) f32 {
        const fed = self.clampMetabolism(rate) * @as(f32, @floatFromInt(quality));
        return self.regen_full_per_day * (1.0 - std.math.pow(f32, 1.0 - self.regen_at_normal, fed));
    }

    /// How fast a body works at `rate` food of `quality`, as a share of the pace the normal
    /// ration keeps: the recovery curve again (`regen`), so the ration that restores a body
    /// faster also moves its hands faster, by ever less. `1.0` at normal; a body eating the
    /// meagerest ration, an unfed one and one eating food of no quality all work at the slowest
    /// pace, the meagerest ration's. `resolve_busy` advances labor and builds by it and
    /// `outlook` publishes it; a generator's cycle is not the body's work and keeps its clock.
    pub fn pace(self: Config, rate: f32, quality: u8, fed: bool) f32 {
        const slowest = self.regen(self.metabolism_rate_min, 1);
        const now = if (fed) @max(self.regen(rate, quality), slowest) else slowest;
        return now / (self.regen_full_per_day * self.regen_at_normal);
    }

    /// Clamp a metabolism rate into the authoritative `[min, max]` band: the one place a rate
    /// is made legal, used on reset and by any UI that sets the rate.
    pub fn clampMetabolism(self: Config, rate: f32) f32 {
        return std.math.clamp(rate, self.metabolism_rate_min, self.metabolism_rate_max);
    }
};

/// The run: everything the simulation writes that isn't a component. `reset` starts a fresh
/// one, clearing every field here, which is the point of the grouping.
pub const Sim = struct {
    /// Seconds of game time elapsed this run, advanced while the actor lives (see
    /// `advance_clock`). Drives the day counter.
    elapsed: f32 = 0,
    /// Newest-first event feed shown in the HUD log panel; one feed for the run.
    log: logmod.Log = .{},
    /// The player has successfully begun at least one action this run. Set by
    /// `actions.begin_labor`; run-progression memory.
    tutorial_done: bool = false,
    /// The simulation's one source of chance: every uncertain outcome is rolled against this,
    /// so every actor draws uncertainty from the same stream. Reached through
    /// `Resources.random()`.
    prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0),
    /// Eligibility transition memory: one bit per building, by its index in the catalog's goods, recording
    /// whether the building's prerequisite has been seen satisfied this run. The `systems.track_reach`
    /// tick flips a bit false to true and logs "A new recipe is within reach" exactly once;
    /// because it is sim state (not UI), tab switches, filters, sorts and rebuilds never touch
    /// it, so the line cannot repeat. Cleared by `reset`.
    reach_seen: [rostermod.max_goods]bool = @splat(false),

    /// The Passerby encounter: the run's one Act I counterparty as a clock-driven state
    /// machine (absent/approaching/present/departed, a stable visit `id`, and a finite
    /// per-visit satchel). Ticked each frame by the passerby system (`passerby.tick`) off the
    /// sim clock (never a hardcoded day); the UI reads it. Cleared by `reset`.
    encounter: market.Encounter = .{},

    /// The Act II Coin Merchant's visits: present or away, a visit identity, the time left,
    /// and the lots sold this visit. Ticked by the `merchant` system in Act II and dealt with by
    /// `merchant_deal` (`systems/merchant.zig`); the merchant dialog and strip read it.
    merchant: market.MerchantVisit = .{},

    /// The neighbours, a stand-in: Act II's MARKET view reads and trades with this
    /// deterministic stand-in for the population and market model (`docs/roadmap.md`), and in
    /// Act I it holds the lone actor's offers (`Market.act_one`), which the curtain drops.
    /// Seeded by `systems/neighbours.zig`'s `seed`; cleared by `reset`.
    neighbours: neighbours.Market = .{},

    /// The Exchange: Act II's milestone, `standing` once it is raised (the settlement then
    /// reads as Act III). Raised by `systems/exchange.zig`. Cleared by `reset`.
    exchange: Exchange = .{},

    /// The settlement's population: a stand-in number (`docs/roadmap.md`). The Exchange's unlock
    /// and the Act II header read it; a fixture sets it to reach every state of the Exchange card.
    population: f32 = 48,

    /// The difficulty this run's terms are computed at (`Difficulty`): set from
    /// `Requested.difficulty` by `begin_run` and at each day boundary by `advance_clock`, and
    /// kept by a save.
    difficulty: Difficulty = .temperate,

    pub const Exchange = struct {
        standing: bool = false,
    };

    /// Begin a fresh run. The prng is carried over on purpose: rewinding it would make every
    /// run replay the first one's luck.
    pub fn reset(self: *Sim) void {
        self.* = .{ .prng = self.prng };
    }
};

/// The opening line every run begins with; the log words `RunBegun` as it.
pub const opening_line = "You wake alone. Cold. Hungry.";

/// Global data available to all game systems and UI
pub const Resources = struct {
    sim: Sim = .{},
    config: Config = .{},
    time: Time = .{},
    requested: Requested = .{},
    catalog: rostermod.Catalog = rostermod.Catalog.empty,
    /// The events (`events.zig`). Written through `events.writer(T)` or an
    /// `EventWriter(T)` param, read by the handler and log systems with their stored cursors;
    /// `update()` opens each frame.
    events: Events = .{},
    /// The run's state (`state.zig`): requested by the transition systems through `set`,
    /// applied by `schedule.tick`, read by the UI. Begins on the title.
    states: States = .{},
    /// The host's I/O, through which the `reload` system re-reads the roster's files and the save
    /// handlers write and read the saves; null in a rig built by hand, where nothing reloads or
    /// saves.
    io: ?std.Io = null,
    /// The saves folder, which holds the files of `saves`; the host opens it at launch. Null when
    /// the host has none, and in a rig built by hand: nothing saves.
    saves_dir: ?std.Io.Dir = null,
    /// The allocator a save or a load works in, the host's, set at launch; null in a rig built by
    /// hand, where nothing saves.
    gpa: ?std.mem.Allocator = null,

    /// A `std.Random` over `sim.prng`: call `.float(f32)`, `.boolean()`, etc. on it.
    pub fn random(self: *Resources) std.Random {
        return self.sim.prng.random();
    }
};

/// The passerby and the Coin Merchant, as authoritative **simulation** state: the encounter and
/// the merchant's visit held on `Sim`, the typed bundles and quotes a trade moves, and the
/// board's authored rates.
///
/// Act I's only counterparty is a passerby who wanders in, lingers a while with a finite
/// satchel, and leaves, and who comes only to an actor with a camp (`Schedule.camp_kinds`). The
/// encounter is a clock-driven **state machine** —
/// `absent → approaching → present → departed → absent` — living on `Sim` beside the run's other
/// non-component state (the log, the reach-set), and advanced by the passerby system
/// (`systems/passerby.zig`). The UI **reads** the encounter; it never infers it from a hardcoded
/// day, so hiding the strip (STRUCTURE, a tab switch) cannot change whether a passerby is here,
/// and the deal a player opens is the same encounter the strip reports.
///
/// **Stable identity.** Each arrival bumps a monotonic `id`; a quote/offer captured mid-visit
/// carries that id, so a barter can tell "the passerby I was dealing with" from "a different one
/// who has since arrived" — the revision check `barter.resolve` revalidates against.
///
/// **Finite inventory.** A visit refills a small satchel (per-ware amounts). Whatever the
/// passerby hands over comes out of it — the food, materials or tool a buy receives, and the
/// payment for a sell — and whatever the player hands over goes into it; a quote that would
/// overdraw it is refused, and it does not regenerate until the *next* arrival — scarcity is
/// per-encounter, not per-frame.
///
/// **The spread.** The passerby values a food at `food_bid` materials when an agent gives food
/// and at `food_ask` when an agent takes it, so a round trip loses a third. The fishing net is
/// offered only to a holder of the fishing rod, and the work gloves only to a holder of the
/// hatchet (`queries.market.prerequisite`).
///
/// **Memory.** Within a visit every price is fixed and every lot finite, in both directions: the
/// satchel bounds what the passerby hands over and `queries.market.wanted` bounds the lots of a
/// ware it takes. Between visits it remembers what moved. Each ware carries a price `level`
/// (`queries.market.modifier`, a tenth of the board's price a step, within `passerby_swing`
/// steps); when the passerby leaves, `passerby.remember` rolls each level against the lots
/// traded that visit (`queries.market.reprice`), so a ware that sold well is likely dearer on
/// the next visit and one that sat unsold likely cheaper, never certainly. The tallies count
/// lots whoever traded them; nothing here names the player. The Coin Merchant keeps the same
/// memory over its lots (`MerchantVisit`).
///
/// The reads of this state, the board's prices and quotes and a quote's refusal among them, are
/// `queries/market.zig`; `barter.zig` resolves a quote atomically and `capital.zig` owns tool
/// supersession.
pub const market = struct {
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
    // The Coin Merchant stays a few days, packs up, and comes back after a short absence with fresh
    // stock. A smaller clock than the passerby's: two phases, a visit identity that bumps on each
    // return (so a lot sold out last visit is restocked), and an `Event` at each edge. It keeps the
    // passerby's memory: a price level per lot, rolled when the cart leaves against the lots dealt
    // that visit. Ticked off the
    // sim clock in Act II only, by the `merchant` system (`systems/merchant.zig`), and read by the
    // dialog and the strip; its lots are the `merchant` namespace below.

    /// How many lots the merchant deals in (`merchant.lots`): the length of a visit's per-lot
    /// arrays.
    pub const merchant_lot_count = merchant.lots.len;

    pub const MerchantVisit = struct {
        present: bool = true,
        /// Bumps on every return.
        id: u32 = 1,
        /// Seconds left in the current phase; negative until the first tick seeds the stay.
        remaining: f32 = -1,
        /// Lots dealt this visit, by lot index and by anyone; a lot's stock left is its record's
        /// stock less this. The `merchant` system clears it when a new visit begins.
        taken: [merchant_lot_count]u16 = @splat(0),
        /// The price level of each lot's coin side, carried from visit to visit
        /// (`queries.market.modifier`). The lots of one item share a level, kept at the first of
        /// them (`merchant.group_of`).
        level: [merchant_lot_count]i8 = @splat(0),
    };

    pub const MerchantSchedule = struct {
        stay_days: f32 = 3.0,
        away_days: f32 = 1.5,
    };
};

/// The Coin Merchant's lots, a stand-in: finite, priced in the stub Coin and authored here in
/// place of a stock and a valuation of the merchant's own (`docs/roadmap.md`). A term names a
/// `Resource` or a good by catalog id; a lot is one unit of trade, scaled linearly by the lots
/// taken. `stock` is the lots dealt per visit: what the merchant carries of a BUY lot, what it
/// takes of a SELL lot. The coin side is the board's price, scaled by the lot's price level
/// (`queries.merchant.amount`). The visit they are dealt in is `market.MerchantVisit`; the reads
/// of a lot against it are `queries/merchant.zig`, and `systems/merchant.zig` runs the visits and
/// settles a deal.
pub const merchant = struct {
    pub const MerchantTerm = struct { item: []const u8, n: f32 };

    pub const MerchantLot = struct {
        id: u32,
        sell: bool = false,
        lot: []const u8,
        /// A note on the lot itself. A BUY lot of a good shows the good's roster `effect` instead
        /// (`queries.merchant.effectOf`), so it carries none here.
        effect: []const u8 = "",
        price: []const MerchantTerm,
        receive: []const MerchantTerm,
        stock: u32,
        consequence: []const u8 = "",
    };

    pub const lots = [_]MerchantLot{
        .{ .id = 1, .lot = "Fiber \u{00d7}6", .price = &.{.{ .item = "coin", .n = 5 }}, .receive = &.{.{ .item = "fiber", .n = 6 }}, .stock = 3 },
        .{ .id = 2, .lot = "Minerals \u{00d7}5", .price = &.{.{ .item = "coin", .n = 7 }}, .receive = &.{.{ .item = "minerals", .n = 5 }}, .stock = 2 },
        .{ .id = 3, .lot = "Fuel \u{00d7}4", .price = &.{.{ .item = "coin", .n = 8 }}, .receive = &.{.{ .item = "fuel", .n = 4 }}, .stock = 2 },
        .{ .id = 4, .lot = "Metal \u{00d7}3", .price = &.{.{ .item = "coin", .n = 12 }}, .receive = &.{.{ .item = "metal", .n = 3 }}, .stock = 2 },
        .{ .id = 5, .lot = "Food \u{00d7}10", .effect = "preserved, keeps well", .price = &.{.{ .item = "coin", .n = 8 }}, .receive = &.{.{ .item = "food", .n = 10 }}, .stock = 3 },
        .{ .id = 6, .lot = "Materials \u{00d7}15", .effect = "baled fibre", .price = &.{.{ .item = "coin", .n = 5 }}, .receive = &.{.{ .item = "biomass", .n = 15 }}, .stock = 4 },
        .{ .id = 7, .lot = "Brick \u{00d7}4", .price = &.{.{ .item = "coin", .n = 9 }}, .receive = &.{.{ .item = "brick", .n = 4 }}, .stock = 2 },
        .{ .id = 8, .lot = "Glass \u{00d7}1", .price = &.{.{ .item = "coin", .n = 22 }}, .receive = &.{.{ .item = "glass", .n = 1 }}, .stock = 1 },
        .{ .id = 9, .lot = "Pick axe \u{00d7}1", .price = &.{.{ .item = "coin", .n = 26 }}, .receive = &.{.{ .item = "pick_axe", .n = 1 }}, .stock = 2 },
        .{ .id = 10, .lot = "Fishing net \u{00d7}1", .price = &.{.{ .item = "coin", .n = 18 }}, .receive = &.{.{ .item = "fish_net", .n = 1 }}, .stock = 1, .consequence = "Fishing costs less and catches more." },
        .{ .id = 11, .lot = "Carpenter bench \u{00d7}1", .price = &.{.{ .item = "coin", .n = 60 }}, .receive = &.{.{ .item = "carpenter_bench", .n = 1 }}, .stock = 1 },
        .{ .id = 101, .sell = true, .lot = "Materials \u{00d7}6", .price = &.{.{ .item = "biomass", .n = 6 }}, .receive = &.{.{ .item = "coin", .n = 5 }}, .stock = 4 },
        .{ .id = 102, .sell = true, .lot = "Food \u{00d7}8", .price = &.{.{ .item = "food", .n = 8 }}, .receive = &.{.{ .item = "coin", .n = 4 }}, .stock = 4 },
        .{ .id = 103, .sell = true, .lot = "Fuel \u{00d7}4", .price = &.{.{ .item = "fuel", .n = 4 }}, .receive = &.{.{ .item = "coin", .n = 6 }}, .stock = 4 },
        .{ .id = 104, .sell = true, .lot = "Minerals \u{00d7}3", .price = &.{.{ .item = "minerals", .n = 3 }}, .receive = &.{.{ .item = "coin", .n = 4 }}, .stock = 4 },
        .{ .id = 105, .sell = true, .lot = "Metal \u{00d7}3", .price = &.{.{ .item = "metal", .n = 3 }}, .receive = &.{.{ .item = "coin", .n = 9 }}, .stock = 4 },
        .{ .id = 106, .sell = true, .lot = "Fiber \u{00d7}5", .effect = "spun this morning", .price = &.{.{ .item = "fiber", .n = 5 }}, .receive = &.{.{ .item = "coin", .n = 3 }}, .stock = 4 },
        .{ .id = 107, .sell = true, .lot = "Forge \u{00d7}1", .price = &.{.{ .item = "forge", .n = 1 }}, .receive = &.{.{ .item = "coin", .n = 30 }}, .stock = 1, .consequence = "A spare goes first; the forge you use keeps its verb." },
        .{ .id = 108, .sell = true, .lot = "Firepit \u{00d7}1", .price = &.{.{ .item = "firepit", .n = 1 }}, .receive = &.{.{ .item = "coin", .n = 7 }}, .stock = 2 },
    };

    /// The item lot `i` deals in: what a BUY lot hands over, what a SELL lot takes.
    fn itemOf(comptime i: usize) []const u8 {
        return if (lots[i].sell) lots[i].price[0].item else lots[i].receive[0].item;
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
/// `Sim.exchange`; where it stands is read in `queries/exchange.zig`, and `systems/exchange.zig`
/// raises it.
pub const exchange = struct {
    /// The Exchange's price, the prototype's (`act-ii.html`).
    pub const cost = [_]struct { rostermod.Resource, f32 }{ .{ .biomass, 80 }, .{ .minerals, 40 }, .{ .metal, 24 } };

    /// The population the Exchange waits on: strictly more than this many people.
    pub const people_needed: f32 = 500;
};

/// The neighbours: a stand-in Act II neighbour economy behind the MARKET view (`market.html`),
/// standing in for population, per-agent ledgers, valuation and trade evidence
/// (`docs/roadmap.md`). The book (`Market`) is held on `Sim.neighbours`.
///
/// Each neighbour has a trade (what it makes, what it buys), finite stocks it sells, wants it
/// buys, its own asking and bidding prices, and coin. The player posts sells and buys at its own
/// prices. Items are the six resources and six Act II goods, by catalog id.
///
/// Before anyone else exists, the book holds the lone actor's Act I offers (`Offers`): no
/// neighbour reads them and there is no coin, so an offer is a quantity alone, keyed by what is
/// offered (`Holding`), since `items` holds no Act I good.
///
/// The reads of the book, a neighbour's valuation and its verdict on a deal among them, are
/// `queries/neighbours.zig`; `systems/neighbours.zig` seeds the book, settles a deal on it and
/// stands the Act I offers.
pub const neighbours = struct {
    /// The neighbours the book is seeded with.
    pub const people = 24;

    /// What the settlement keeps back from trade, by item (`items`): a larder floor, a little
    /// fiber, and some biomass to build with. A stand-in (`docs/roadmap.md`). What is held beyond
    /// it is spare, which is what a neighbour's verdict weighs.
    pub const reserve = blk: {
        var r: [item_count]f32 = @splat(0);
        r[0] = 6;
        r[1] = 2;
        r[5] = 10;
        break :blk r;
    };

    pub const items = [_][]const u8{
        "food",         "fiber",      "fuel",         "metal",      "minerals",   "biomass",
        "brick",        "pottery",    "glass",        "work_clothes", "pick_axe",   "fish_net",
    };
    pub const item_count = items.len;
    /// The first crafted item; below it are resources.
    pub const first_crafted = 6;
    /// Index of coin in a deal bundle (after the items).
    pub const coin = item_count;
    pub const bundle_len = item_count + 1;

    /// What an item is worth to a typical neighbour, in coin.
    pub const base = [item_count]u16{ 4, 3, 5, 11, 7, 4, 6, 7, 14, 8, 16, 18 };

    pub const Trade = enum {
        forager,
        fisher,
        weaver,
        woodcutter,
        miner,
        smith,

        pub fn makes(self: Trade) usize {
            return switch (self) {
                .forager => 5,
                .fisher => 0,
                .weaver => 1,
                .woodcutter => 2,
                .miner => 4,
                .smith => 3,
            };
        }
        pub fn buys(self: Trade) []const usize {
            return switch (self) {
                .forager => &.{ 0, 1 },
                .fisher => &.{ 5, 2 },
                .weaver => &.{ 0, 5 },
                .woodcutter => &.{ 0, 5, 3 },
                .miner => &.{ 0, 1, 2 },
                .smith => &.{ 4, 2, 0 },
            };
        }
    };

    pub const first_names = [_][]const u8{ "Mira", "Tomas", "Odd", "Hesper", "Juno", "Caspar", "Rhea", "Bram", "Linnea", "Soren", "Vesna", "Edda", "Mikal", "Thora", "Ansel", "Petra", "Dagny", "Oren", "Sable", "Lior", "Nessa", "Garrick", "Ilva", "Roth" };
    pub const last_names = [_][]const u8{ "Halt", "Vane", "Orrick", "Bray", "Sund", "Ferrow", "Kell", "Dace", "Mord", "Lahn", "Virek", "Ost", "Crale", "Benn", "Ryne", "Thall" };

    pub const max_agents = 24;

    pub const Agent = struct {
        first: u8 = 0,
        last: u8 = 0,
        trade: Trade = .forager,
        /// Units it offers, by item.
        sells: [item_count]u16 = @splat(0),
        /// Units it wants, by item.
        buys: [item_count]u16 = @splat(0),
        /// Its asking price for what it sells, and its bid for what it buys, by item.
        ask: [item_count]u16 = @splat(0),
        bid: [item_count]u16 = @splat(0),
        coin: u16 = 0,

        pub fn firstName(self: Agent) []const u8 {
            return first_names[self.first];
        }
        pub fn lastName(self: Agent) []const u8 {
            return last_names[self.last];
        }
        /// What it would pay for, or take for, one unit of `item`: its bid if it buys it, else its
        /// ask, else the base value.
        pub fn value(self: Agent, item: usize) u16 {
            if (self.bid[item] > 0) return self.bid[item];
            if (self.ask[item] > 0) return self.ask[item];
            return base[item];
        }
    };

    /// One of the player's posts on an item: the units it offers or wants, and its price in coin
    /// each. A price of 0 names none yet; the post reads at the item's `base` value.
    pub const Post = struct { qty: u16 = 0, price: u16 = 0 };
    /// Which of the player's posts: an offer to sell (`Market.sell_posts`) or a want to buy
    /// (`Market.buy_posts`).
    pub const Side = enum { sell, buy };
    /// The most a post names: the units a want asks for, and the price of either side, which is
    /// at least 1. An offer's units are held to the spare instead.
    pub const post_max = 99;
    pub const Evidence = struct { item: u8, coin: u16 };

    /// One thing the lone actor holds in Act I and may offer: one of its two stocks, or a good by
    /// its catalog index.
    pub const Holding = union(enum) {
        food,
        biomass,
        good: u16,

        /// The holding as one number, what `Offers` and a repeated row are keyed by: food 0,
        /// materials 1, a good its catalog index plus 2.
        pub fn key(self: Holding) u16 {
            return switch (self) {
                .food => 0,
                .biomass => 1,
                .good => |gi| 2 + gi,
            };
        }

        pub fn ofKey(k: u16) Holding {
            return switch (k) {
                0 => .food,
                1 => .biomass,
                else => .{ .good = k - 2 },
            };
        }

        /// What of `held` units of `h` the lone actor may offer: the larder and the stockpile are the
        /// body's and stay whole, and a good keeps the one unit whose effect is in use, so only a second
        /// pair of sandals or a second hatchet is spare (the Act I holdings' spare units read the same).
        pub fn spare(h: Holding, held: f32) f32 {
            return switch (h) {
                .food, .biomass => 0,
                .good => @max(0, held - 1),
            };
        }
    };

    /// The lone actor's offers in Act I, a quantity per holding (`Holding.key`). No price: there is
    /// no coin in Act I. They do not carry into Act II: the curtain empties the book and seeds the
    /// Act II market.
    pub const Offers = struct {
        pub const len = 2 + rostermod.max_goods;
        qty: [len]u16 = @splat(0),
    };

    pub const Market = struct {
        agents: [max_agents]Agent = @splat(.{}),
        n: u8 = 0,
        sell_posts: [item_count]Post = @splat(.{}),
        buy_posts: [item_count]Post = @splat(.{}),
        /// The lone actor's Act I offers.
        act_one: Offers = .{},
        history: [64]Evidence = undefined,
        history_len: u8 = 0,
        seeded: bool = false,
    };

};

/// The save slots: `slot_count` files in the saves folder (`Resources.saves_dir`), one run each,
/// as `save_file.zig` writes it. `systems/save.zig` writes and reads them (`SaveRun`, `LoadRun`);
/// the host lists what each holds.
pub const saves = struct {
    pub const slot_count = 3;

    const files = [slot_count][]const u8{ "slot1.zon", "slot2.zon", "slot3.zon" };

    /// The file of slot `i` in the saves folder.
    pub fn slotFile(i: usize) []const u8 {
        return files[i];
    }
};

test "a band is the vigor fraction against the two thresholds, and a crossing a change of band" {
    const cfg = Config{};
    var vigor = comp.Vigor{ .v = 10, .max = 10 };
    const rested = cfg.condition(vigor.v / vigor.max);
    try std.testing.expectEqual(Band.alive, rested);
    try std.testing.expect(Band.crossing(rested, rested) == null);
    vigor.v = 3.4; // below the WEARY 35%
    const weary = cfg.condition(vigor.v / vigor.max);
    try std.testing.expectEqual(Band.Crossing{ .from = .alive, .to = .weary }, Band.crossing(rested, weary).?);
    vigor.v = 1.0; // below the SPENT 12%
    const spent = cfg.condition(vigor.v / vigor.max);
    try std.testing.expectEqual(Band.Crossing{ .from = .weary, .to = .spent }, Band.crossing(weary, spent).?);
    try std.testing.expectEqual(Band.Crossing{ .from = .spent, .to = .alive }, Band.crossing(spent, rested).?);
}

test "wearied is a fall out of alive, and nothing else" {
    try std.testing.expect(Band.wearied(.{ .from = .alive, .to = .weary }));
    try std.testing.expect(Band.wearied(.{ .from = .alive, .to = .spent }));
    try std.testing.expect(!Band.wearied(.{ .from = .weary, .to = .spent }));
    try std.testing.expect(!Band.wearied(.{ .from = .weary, .to = .alive }));
    try std.testing.expect(!Band.wearied(null));
}

test "Config.clampMetabolism bounds the rate into [min, max]" {
    const cfg = Config{};
    try std.testing.expect(cfg.metabolism_rate_min < 1.0 and 1.0 < cfg.metabolism_rate_max); // normal is inside
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cfg.clampMetabolism(1.0), 1e-6);
    try std.testing.expectApproxEqAbs(cfg.metabolism_rate_min, cfg.clampMetabolism(cfg.metabolism_rate_min / 5), 1e-6); // clamps low
    try std.testing.expectApproxEqAbs(cfg.metabolism_rate_max, cfg.clampMetabolism(cfg.metabolism_rate_max * 5), 1e-6); // clamps high
    try std.testing.expectApproxEqAbs(@as(f32, 1.3), cfg.clampMetabolism(1.3), 1e-6); // in-band untouched
    try std.testing.expectEqual(cfg.metabolism_rate_default, (comp.Metabolism{}).rate); // default matches component
    try std.testing.expectEqual(cfg.metabolism_rate_min, cfg.metabolism_rate_default); // a body begins at the meagerest
}

test "Config.regen saturates: the normal ration regains its share of full speed and each further ration less" {
    const cfg = Config{};
    const full = cfg.regen_full_per_day;
    const left = 1.0 - cfg.regen_at_normal; // the share of full speed the normal ration leaves
    try std.testing.expectApproxEqAbs(cfg.regen_at_normal * full, cfg.regen(1.0, 1), 1e-4);
    try std.testing.expectApproxEqAbs((1.0 - @sqrt(left)) * full, cfg.regen(0.5, 1), 1e-4);
    try std.testing.expectApproxEqAbs((1.0 - left * left) * full, cfg.regen(2.0, 1), 1e-4);
    // Decreasing marginal returns: the second half-ration adds less than the first, and the
    // top of the band is short of full speed by a hair.
    try std.testing.expect(cfg.regen(1.0, 1) - cfg.regen(0.5, 1) < cfg.regen(0.5, 1));
    try std.testing.expect(cfg.regen(cfg.metabolism_rate_max, 1) < full);
    try std.testing.expect(cfg.regen(cfg.metabolism_rate_max, 1) > 0.99 * full);
    // Quality multiplies how far the food goes; none restores nothing.
    try std.testing.expectApproxEqAbs(cfg.regen(1.0, 1), cfg.regen(0.5, 2), 1e-4);
    try std.testing.expectEqual(@as(f32, 0), cfg.regen(1.0, 0));
}

test "Config.pace: the normal ration keeps the pace, a meager or unfed body the slowest, a feast a little more" {
    const cfg = Config{};
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cfg.pace(1.0, 1, true), 1e-5);
    const slowest = cfg.pace(cfg.metabolism_rate_min, 1, true);
    try std.testing.expect(slowest < 1.0 and slowest > 0);
    try std.testing.expectEqual(slowest, cfg.pace(1.0, 1, false)); // unfed
    try std.testing.expectEqual(slowest, cfg.pace(1.0, 0, true)); // food of no quality
    try std.testing.expectEqual(slowest, cfg.pace(0.01, 1, true)); // below the band
    // More food, more pace, by ever less, and never past what full speed is of normal.
    const feast = cfg.pace(2.0, 1, true);
    const top = cfg.pace(cfg.metabolism_rate_max, 1, true);
    try std.testing.expect(feast > 1.0 and top > feast);
    try std.testing.expect(feast - 1.0 < 1.0 - slowest);
    try std.testing.expect(top < 1.0 / cfg.regen_at_normal);
}

test "bundle carries typed lines and reports quantities" {
    var b = market.Bundle{};
    b.add(.food, 2.5);
    b.add(.biomass, 6);
    try std.testing.expectEqual(@as(usize, 2), b.len);
    try std.testing.expectApproxEqAbs(@as(f32, 2.5), b.qtyOf(.food), 1e-6);
    try std.testing.expectApproxEqAbs(@as(f32, 6), b.qtyOf(.biomass), 1e-6);
    try std.testing.expectEqual(@as(f32, 0), b.qtyOf(.fish_hook)); // absent ⇒ 0
    // The one-item convenience form.
    const w = market.Bundle.one(.whetstone, 1);
    try std.testing.expectEqual(@as(f32, 1), w.qtyOf(.whetstone));
}
