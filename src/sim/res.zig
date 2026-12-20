//! `sim.Resources`
const std = @import("std");
const comp = @import("./components.zig");
const logmod = @import("./log.zig");
const rostermod = @import("./roster.zig");
const Events = @import("./ecs.zig").Events;
const Tag = @import("./ecs.zig").Tag;
const market = @import("./market.zig");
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
    /// Eligibility transition memory: the buildings, by tag, whose prerequisite has been seen
    /// satisfied this run. The `systems.track_reach` tick adds a building the first time and logs
    /// "A new recipe is within reach" exactly once; because it is sim state (not UI), tab switches,
    /// filters, sorts and rebuilds never touch it, so the line cannot repeat. A tag outlasts a
    /// roster reload. Cleared by `reset`.
    reach_seen: std.EnumSet(Tag) = .empty,

    /// The Passerby encounter: the run's one Act I counterparty as a clock-driven state
    /// machine (absent/approaching/present/departed, a stable visit `id`, and a finite
    /// per-visit satchel). Ticked each frame by the passerby system (`passerby.tick`) off the
    /// sim clock (never a hardcoded day); the UI reads it. Cleared by `reset`.
    encounter: market.Encounter = .{},

    /// The Act II Coin Merchant's visits: present or away, a visit identity, the time left,
    /// and the lots sold this visit. Ticked by the `merchant` system in Act II and dealt with by
    /// `merchant_deal` (`systems/merchant.zig`); the merchant dialog and strip read it.
    merchant: market.merchant.Visit = .{},

    /// The Exchange: Act II's milestone, `standing` once it is raised (the settlement then
    /// reads as Act III). Raised by `systems/exchange.zig`. Cleared by `reset`.
    exchange: market.exchange.State = .{},

    /// The settlement's population: a stand-in number (`docs/roadmap.md`). The Exchange's unlock
    /// and the Act II header read it; a fixture sets it to reach every state of the Exchange card.
    population: f32 = 48,

    /// The difficulty this run's terms are computed at (`Difficulty`): set from
    /// `Requested.difficulty` by `begin_run` and at each day boundary by `advance_clock`, and
    /// kept by a save.
    difficulty: Difficulty = .temperate,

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
