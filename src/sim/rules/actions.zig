//! Actions: per-agent labor over the authored roster.
//!
//! A verb is a record in `assets/roster/actions.zon`, or a building's recipe in
//! `assets/roster/buildings.zon` (`roster.zig`). Whether an agent holds it, and on what terms, is
//! derived from the verbs it holds of its own (`comp.Verbs`), the goods it holds, the buildings
//! standing and its research (`effects.verb`, read from the world by `verbOf`); a verb's terms are
//! never stored on the agent.
//! `quote` is the one gate calculation: the `quotes` system writes its answer onto `comp.Quotes`
//! for the tile and a decider, and `begin` asks it again at apply time. Labor resolves in
//! two halves because it takes time:
//! `begin` gates, pays and starts the work; `finish` draws the yield at the quality locked at
//! begin and deposits it, dispatched by `systems.resolve_busy` when the timer runs out.
//!
//! The affordability gates are asymmetric on purpose: **energy is strict** (vigor may never
//! reach zero, so labor alone cannot kill), an item may be spent to exactly zero.

const std = @import("std");
const comp = @import("../components.zig");
const roster = @import("../data/roster.zig");
const effects = @import("./effects.zig");
const ledger = @import("./ledger.zig");
const migration = @import("../data/migration.zig");
const res_mod = @import("../res.zig");
const world = @import("../ecs.zig");
const events = @import("../events.zig");
const condition = @import("./condition.zig");

const Resources = res_mod.Resources;
const Difficulty = res_mod.Difficulty;
const World = world.World;
const Entity = world.Entity;
const Catalog = roster.Catalog;
const Reason = events.Refused.Reason;

// --- labor quality: two levels, one constant step ---
// An agent that isn't `.alive` yields `Config.weary_yield`; one that is yields full. A
// constant step, not a linear slide: it keeps the advertised band stable — the band only
// moves at a threshold crossing — and the crossing is the same one that flips the condition
// word to WEARY and tints the V chip warn, so the state is announced before the band changes.
// A linear slide was tried and rejected: constant band churn.

/// The current yield multiplier for an agent's condition — 1.0 while `.alive`, else
/// `Config.weary_yield`. It reads the derived `comp.Condition`, the same band the condition
/// word and the vigor chip read, so the three cannot drift apart.
pub fn yield_factor(cond: *const comp.Condition, cfg: res_mod.Config) f32 {
    return cfg.yield_of(cond.band);
}

/// Why a verb cannot begin right now, or `ready`: the standing `comp.Quotes` carries per verb.
pub const Standing = comp.Quotes.VerbStanding;

/// What one click would do: the verb's effective terms for this agent, the quality it would
/// lock, and whether it can begin now. One calculation for the tile, the gate and a decider.
pub const Quote = struct {
    verb: effects.Verb,
    standing: Standing,
    /// The first unpayable resource when `standing == .short`; null when what falls short is a
    /// good.
    short: ?roster.Resource = null,
    /// The yield multiplier a begin right now would lock.
    quality: f32,

    pub fn ready(self: Quote) bool {
        return self.standing == .ready;
    }
};

/// Verb `ai`'s effective terms for agent `e`, or null when the agent does not hold it: its own
/// (`comp.Verbs`), or every gate passing on its goods, buildings, verbs and research
/// (`effects.held`). Its goods and buildings modify it the same way in every case, and the run's difficulty `d` scales it
/// (`effects.terms`). An agent without `comp.Goods` holds none.
pub fn verbOf(w: *const World, e: Entity, cat: *const Catalog, ai: u16, d: Difficulty) ?effects.Verb {
    const h = effects.holdingsOf(w, e) orelse return null;
    return effects.verb(cat, h, ai, d);
}

/// Whether agent `e` holds verb `ai` (see `verbOf`).
pub fn holds(w: *const World, e: Entity, cat: *const Catalog, ai: u16) bool {
    const h = effects.holdingsOf(w, e) orelse return false;
    return effects.held(cat, h, ai);
}

/// The quote for verb `ai`, or null when the agent does not hold it, has no body (no `Vigor`
/// or no `Condition`), or the verb is a generator, which is collected rather than begun
/// (`capital.generator_quote`).
pub fn quote(w: *const World, e: Entity, cat: *const Catalog, cfg: res_mod.Config, d: Difficulty, ai: u16) ?Quote {
    if (cat.actions[ai].generator) return null;
    const v = verbOf(w, e, cat, ai, d) orelse return null;
    const vigor = w.get(e, comp.Vigor) orelse return null;
    const cond = w.get(e, comp.Condition) orelse return null;
    var q = Quote{ .verb = v, .standing = .ready, .quality = yield_factor(cond, cfg) };
    if (w.has(e, comp.Busy)) {
        q.standing = .busy; // one body, one act
    } else if (v.consumes.energy >= vigor.v) {
        q.standing = .energy; // strict: spending vigor to exactly 0 is death
    } else if (ledger.short(w, e, &v.consumes, 1)) |r| {
        q.standing = .short;
        q.short = r;
    } else if (ledger.shortGood(w, e, cat, &v.consumes, 1) != null) {
        q.standing = .short;
    }
    return q;
}

/// The **begin** half: gate → pay → start the work. The yield resolves only at completion.
/// Quality is locked here: the band the tile advertised at the click is the band the draw
/// will use, even if the metabolism drains the body while working. What it paid is kept on the
/// `Busy` for the line the finish writes. Emits `WorkBegun` and returns null; when the quote is
/// not ready it changes nothing and returns why.
pub fn begin(w: *World, e: Entity, res: *Resources, ai: u16) ?Reason {
    const cat = &res.catalog;
    if (ai >= cat.actions.len) return .unavailable;
    const q = quote(w, e, cat, res.config, res.sim.difficulty, ai) orelse return .unavailable;
    if (!q.ready()) return refusal(q.standing);
    const vigor = w.get(e, comp.Vigor).?;

    // Pay the price upfront. The strict energy gate keeps vigor > 0, so labor alone can't
    // kill — running the body to death takes starving it of the refill. The band the toll
    // moves is labor's, carried on `WorkBegun.weary`, not the metabolism's (`rules/condition`).
    vigor.v -= q.verb.consumes.energy;
    const crossing = condition.refresh(&res.config, vigor, w.get(e, comp.Condition).?);
    ledger.pay(w, e, cat, &q.verb.consumes, 1);
    if (q.verb.consumes.items.len > 0) goodsMoved(w, e, res);

    const payment = comp.Busy.Payment{ .energy = q.verb.consumes.energy, .paid = ledger.receiptOf(cat, &q.verb.consumes, 1) };
    _ = res.events.writer(events.WorkBegun).push(.{
        .agent = e,
        .doing = .{ .labor = ai },
        .weary = condition.wearied(crossing),
        .energy = payment.energy,
        .paid = payment.paid,
        .act = migration.actOf(w, e),
    });

    const total = res_mod.hours_to_secs(q.verb.consumes.hours, res.config.secs_per_day);
    w.add(e, comp.Busy{ .doing = .{ .labor = ai }, .total = total, .remaining = total, .quality = q.quality, .payment = payment });

    res.sim.tutorial_done = true; // remember that this run has successfully begun an action
    return null;
}

/// The refusal a quote's standing gives; the names match.
fn refusal(s: Standing) Reason {
    return switch (s) {
        .ready => unreachable,
        inline else => |t| @field(Reason, @tagName(t)),
    };
}

/// After a verb paid or yielded goods: settle the body and larder on what the goods now do,
/// give the agent generator state if a good opened a generator, and emit `GoodsChanged`.
fn goodsMoved(w: *World, e: Entity, res: *Resources) void {
    const cat = &res.catalog;
    effects.apply(w, e, cat);
    if (!w.has(e, comp.Generators)) if (effects.holdingsOf(w, e)) |h| {
        if (effects.holdsGenerator(cat, h)) w.add(e, comp.Generators{});
    };
    _ = res.events.writer(events.GoodsChanged).push(.{ .agent = e });
}

/// The **finish** half: draw each yield at the quality locked at begin (the spread *is* the
/// risk — no separate success roll), deposit, restore the verb's `vigor` up to the ceiling,
/// and emit `WorkDone` with the receipt and the `payment` made at begin. A good that lands
/// settles what it does (`goodsMoved`). A verb lost mid-task (the tool was sold while fishing)
/// finishes as nothing, `WorkLost`, rather than a crash.
pub fn finish(w: *World, e: Entity, res: *Resources, ai: u16, quality: f32, payment: ?comp.Busy.Payment) void {
    const cat = &res.catalog;
    const v = verbOf(w, e, cat, ai, res.sim.difficulty) orelse {
        _ = res.events.writer(events.WorkLost).push(.{ .agent = e, .doing = .{ .labor = ai } });
        return;
    };
    const receipt = ledger.draw(w, e, cat, &v.output, res.random(), quality, 1);
    if (ledger.hasGood(&receipt)) goodsMoved(w, e, res);
    // The count now held of the first good that landed, which tells the log a first unit.
    var owned: u32 = 0;
    for (receipt.slice()) |d| if (d.item == .good and d.qty > 0) {
        owned = @intFromFloat(ledger.heldItem(w, e, d.item));
        break;
    };
    if (v.output.vigor > 0) if (w.get(e, comp.Vigor)) |vigor| {
        vigor.v = @max(vigor.v, @min(vigor.v + v.output.vigor, vigor.max));
    };
    _ = res.events.writer(events.WorkDone).push(.{
        .agent = e,
        .doing = .{ .labor = ai },
        .receipt = receipt,
        .payment = payment,
        .owned = owned,
        .act = migration.actOf(w, e),
    });
}

/// The good a labor receipt brought for the first time — its first good line, when the count
/// now `owned` is all that line delivered — or null.
pub fn firstGood(r: ledger.Receipt, owned: u32) ?u16 {
    for (r.slice()) |d| switch (d.item) {
        .good => |gi| return if (d.qty > 0 and @as(f32, @floatFromInt(owned)) == d.qty) gi else null,
        else => {},
    };
    return null;
}

/// What the activity strip says the body is doing: the verb's or the building's name.
pub fn doing_label(cat: *const Catalog, d: comp.Busy.Doing) []const u8 {
    return switch (d) {
        .labor => |ai| cat.actions[ai].name,
        .build => |bi| cat.buildings[bi].name,
    };
}

/// Whether a `Busy` is a building going up (vs a labor verb) — the activity strip picks the
/// `.building` glyph for a build, `.working` for labor.
pub fn is_build(d: comp.Busy.Doing) bool {
    return d == .build;
}

// --- the labor line ---------------------------------------------------------------------

/// The display word for an item in a sentence: a resource's word, a good's or a building's
/// name.
pub fn itemWordOf(cat: *const Catalog, it: ledger.Item, act: u8) []const u8 {
    return switch (it) {
        .resource => |r| r.wordIn(act),
        .good => |gi| cat.goods[gi].name,
        .building => |bi| cat.buildings[bi].name,
    };
}

/// The one line labor writes when it finishes: what it paid to begin, then what landed.
/// "You spent 1.7e 1ma and gathered 3 food and 2 materials." The energy reads to a tenth, each
/// amount paid as `1ma` (a fraction to a tenth, `0.2ma`; a good as `1 rope`); what landed is
/// rounded the way the HUD displays it, and a rounded-to-zero draw reads as the miss it felt
/// like ("and gathered nothing.").
/// With no `payment` recorded (labor begun in an older save) the line names only what landed:
/// "You gathered 3 food."
pub fn workText(buf: []u8, cat: *const Catalog, payment: ?comp.Busy.Payment, r: ledger.Receipt, act: u8) []const u8 {
    var wr = std.Io.Writer.fixed(buf);
    if (payment) |p| {
        wr.print("You spent {d:.1}e", .{p.energy}) catch {};
        for (p.paid.slice()) |l| switch (l.item) {
            .resource => |res| if (l.qty == @round(l.qty))
                wr.print(" {d:.0}{s}", .{ l.qty, res.letterIn(act) }) catch {}
            else
                wr.print(" {d:.1}{s}", .{ l.qty, res.letterIn(act) }) catch {},
            .good, .building => wr.print(" {d:.0} {s}", .{ l.qty, itemWordOf(cat, l.item, act) }) catch {},
        };
        wr.writeAll(" and gathered ") catch {};
    } else wr.writeAll("You gathered ") catch {};

    const n = landed(r);
    if (n == 0) wr.writeAll("nothing") catch {};
    var i: usize = 0;
    for (r.slice()) |d| {
        const amt = @round(d.qty);
        if (amt <= 0) continue;
        if (i > 0) wr.writeAll(if (i + 1 == n) " and " else ", ") catch {};
        wr.print("{d:.0} {s}", .{ amt, itemWordOf(cat, d.item, act) }) catch {};
        i += 1;
    }
    wr.writeAll(".") catch {};
    return wr.buffered();
}

/// How many of a receipt's lines the labor line names: those that round to a whole unit. None
/// is the miss the line words as "gathered nothing".
pub fn landed(r: ledger.Receipt) usize {
    var n: usize = 0;
    for (r.slice()) |d| if (@round(d.qty) > 0) {
        n += 1;
    };
    return n;
}

// ============================ Tests ==========================================

const testing = std.testing;

/// The simulation's resources with the shipped catalog. The prng is seeded fixed so a test's
/// draws are reproducible. The caller deinits the catalog.
fn test_res() !Resources {
    return .{
        .sim = .{ .prng = std.Random.DefaultPrng.init(42) },
        .catalog = try roster.load(testing.allocator, roster.shipped, null),
    };
}

/// Word the facts the rules emitted, as the frame's log system does.
fn logged(w: *World, res: *Resources) void {
    world.run(w, res, @import("../systems/log.zig").log);
}

/// An agent holding Forage of its own.
fn spawn_agent(w: *World, cat: *const Catalog, vigor: f32, materials: f32) Entity {
    const e = w.spawn(.{
        comp.Verbs.of(cat, &.{"forage"}),
        comp.Vigor{ .v = vigor, .max = 10 },
        comp.InventoryFood{ .v = 0, .quality = 1, .spoils = 0 },
        comp.InventoryBiomass{ .v = materials },
        comp.Goods{},
        comp.Buildings{},
        comp.Granted{},
        comp.Condition{},
    });
    settle_condition(w, e);
    return e;
}

/// Bring the agent's band up to date with a vigor a test set by hand, as the `condition`
/// system does each frame.
fn settle_condition(w: *World, e: Entity) void {
    _ = condition.refresh(&res_mod.Config{}, w.get(e, comp.Vigor).?, w.get(e, comp.Condition).?);
}

test "begin pays upfront and starts the work silently; finish deposits and logs the one line" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    // 0 materials on purpose: a zero-input action must act at stock 0.
    const e = spawn_agent(&w, &res.catalog, 10, 0);
    const forage = res.catalog.actionIndex("forage").?;

    try testing.expect(begin(&w, e, &res, forage) == null);
    logged(&w, &res);

    // Paid and busy — but nothing delivered yet.
    try testing.expectApproxEqAbs(@as(f32, 8.3), w.get(e, comp.Vigor).?.v, 1e-5); // 10 − 1.7 energy
    const b = w.get(e, comp.Busy).?;
    try testing.expect(b.isLabor(forage));
    try testing.expectEqual(res_mod.hours_to_secs(4, res.config.secs_per_day), b.total); // Forage's 4h
    try testing.expectEqual(@as(f32, 1.0), b.quality); // locked at full strength
    try testing.expectEqual(@as(f32, 0), w.get(e, comp.InventoryFood).?.v); // no deposit
    try testing.expectEqual(@as(usize, 0), res.sim.log.count); // the line waits for the finish
    try testing.expectApproxEqAbs(@as(f32, 1.7), b.payment.?.energy, 1e-5); // what it paid, kept for that line
    try testing.expectEqual(@as(usize, 0), b.payment.?.paid.len);
    try testing.expect(res.sim.tutorial_done); // a successful begin sets run-progression memory

    // A second begin while busy must refuse, leaving no trace.
    try testing.expectEqual(Reason.busy, begin(&w, e, &res, forage).?);
    try testing.expectApproxEqAbs(@as(f32, 8.3), w.get(e, comp.Vigor).?.v, 1e-5); // unpaid

    finish(&w, e, &res, forage, b.quality, b.payment);
    logged(&w, &res);
    try testing.expect(w.get(e, comp.InventoryFood).?.v >= 0); // yield deposited (≥ 0 draw)
    try testing.expectEqual(@as(usize, 1), res.sim.log.count); // the payment and the yield, one line
    try testing.expect(std.mem.startsWith(u8, res.sim.log.get(0).text(), "You spent 1.7e and gathered "));
}

test "quote: not held, then short, ready, energy, weary quality, busy" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, &res.catalog, 10, 0);
    const fish = cat.actionIndex("fish").?;
    w.get(e, comp.Goods).?.count[cat.goodIndex("fish_rod").?] = 1;
    const q = quote(&w, e, cat, res.config, .temperate, fish).?;
    try testing.expectEqual(Standing.short, q.standing);
    try testing.expectEqual(roster.Resource.biomass, q.short.?);
    try testing.expectEqual(@as(f32, 1.0), q.quality);

    w.get(e, comp.InventoryBiomass).?.v = 0.2; // exactly the bait — spendable to 0
    try testing.expect(quote(&w, e, cat, res.config, .temperate, fish).?.ready());
    w.get(e, comp.Vigor).?.v = 3.0; // exactly the price — strict gate refuses
    try testing.expectEqual(Standing.energy, quote(&w, e, cat, res.config, .temperate, fish).?.standing);
    w.get(e, comp.Vigor).?.v = 3.4; // 34%: weary, so the quality drops a step
    settle_condition(&w, e);
    try testing.expectEqual(res.config.weary_yield, quote(&w, e, cat, res.config, .temperate, fish).?.quality);
    w.add(e, comp.Busy{ .doing = .{ .labor = fish }, .total = 1, .remaining = 1, .quality = 1 });
    try testing.expectEqual(Standing.busy, quote(&w, e, cat, res.config, .temperate, fish).?.standing);
}

test "yield_factor: two stable levels split at the WEARY threshold" {
    const cfg = res_mod.Config{};
    var v = comp.Vigor{ .v = 10, .max = 10 };
    var c = comp.Condition{};
    _ = condition.refresh(&cfg, &v, &c);
    try testing.expectEqual(@as(f32, 1.0), yield_factor(&c, cfg));
    v.v = 3.5; // exactly the threshold — not yet weak (strictly below crosses)
    _ = condition.refresh(&cfg, &v, &c);
    try testing.expectEqual(@as(f32, 1.0), yield_factor(&c, cfg));
    v.v = 3.4;
    _ = condition.refresh(&cfg, &v, &c);
    try testing.expectEqual(cfg.weary_yield, yield_factor(&c, cfg));
    c.band = .spent;
    try testing.expectEqual(cfg.weary_yield, yield_factor(&c, cfg));
}

test "begin warns once when its own toll crosses into weakness, and locks pre-pay quality" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res.catalog, 4, 0); // 40% — paying 1.7 lands at 23%, across the WEARY line
    const forage = res.catalog.actionIndex("forage").?;

    _ = begin(&w, e, &res, forage);
    logged(&w, &res);
    try testing.expectApproxEqAbs(@as(f32, 2.3), w.get(e, comp.Vigor).?.v, 1e-5); // 4 − 1.7
    try testing.expectEqual(@as(usize, 1), res.sim.log.count); // the weakness warning, and no payment line
    try testing.expectEqualStrings("You feel weak. Work will yield less.", res.sim.log.get(0).text());
    // Quality was judged before paying: 40% was not weak, so the locked factor is 1.0.
    try testing.expectEqual(@as(f32, 1.0), w.get(e, comp.Busy).?.quality);
}

test "begin refuses when energy would hit zero, leaving no trace" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res.catalog, 1.7, 0); // exactly the price — strict gate must refuse
    const forage = res.catalog.actionIndex("forage").?;

    try testing.expectEqual(Reason.energy, begin(&w, e, &res, forage).?);
    logged(&w, &res);

    try testing.expectApproxEqAbs(@as(f32, 1.7), w.get(e, comp.Vigor).?.v, 1e-5); // unpaid
    try testing.expect(!w.has(e, comp.Busy)); // no work started
    try testing.expectEqual(@as(usize, 0), res.sim.log.count); // no lines
    try testing.expect(!res.sim.tutorial_done); // a refused action records no progress
}

test "a resource amount is paid at begin and named in the line the finish writes" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res.catalog, 10, 3);
    w.get(e, comp.Goods).?.count[res.catalog.goodIndex("fish_rod").?] = 1;
    const fish = res.catalog.actionIndex("fish").?;
    _ = begin(&w, e, &res, fish);
    logged(&w, &res);
    try testing.expectEqual(@as(f32, 2.8), w.get(e, comp.InventoryBiomass).?.v); // the bait
    try testing.expectEqual(@as(usize, 0), res.sim.log.count);
    const b = w.get(e, comp.Busy).?.*;
    finish(&w, e, &res, fish, b.quality, b.payment);
    logged(&w, &res);
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    try testing.expect(std.mem.startsWith(u8, res.sim.log.get(0).text(), "You spent 3.0e 0.2ma and gathered "));
}

test "a verb lost mid-task finishes as nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res.catalog, 10, 0);
    const fish = res.catalog.actionIndex("fish").?;
    // Never held the rod: the busy marker is stale, and finishing it must not crash.
    finish(&w, e, &res, fish, 1, null);
    logged(&w, &res);
    try testing.expectEqual(@as(usize, 1), res.sim.log.count);
    try testing.expectEqualStrings("The work came to nothing.", res.sim.log.get(0).text());
}

test "the labor line names what was paid, then what landed, in line order" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    var buf: [192]u8 = undefined;
    var paid = ledger.Receipt{};
    paid.add(.{ .resource = .biomass }, 1);
    const spent = comp.Busy.Payment{ .energy = 1.7, .paid = paid };
    var r = ledger.Receipt{};
    r.add(.{ .resource = .food }, 2.6);
    r.add(.{ .resource = .biomass }, 0.2); // rounds to nothing
    try testing.expectEqualStrings("You spent 1.7e 1ma and gathered 3 food.", workText(&buf, &cat, spent, r, 1));
    r.lines[1].qty = 1.5;
    try testing.expectEqualStrings("You spent 1.7e 1ma and gathered 3 food and 2 materials.", workText(&buf, &cat, spent, r, 1));
    try testing.expectEqualStrings("You spent 1.7e 1ma and gathered 3 food and 2 materials.", workText(&buf, &cat, spent, r, 2));
    try testing.expectEqual(@as(usize, 2), landed(r));
    r.add(.{ .resource = .fiber }, 4);
    try testing.expectEqualStrings("You spent 1.7e 1ma and gathered 3 food, 2 materials and 4 fiber.", workText(&buf, &cat, spent, r, 2));

    // A good paid reads by its name; energy alone reads as energy alone.
    var tool = ledger.Receipt{};
    tool.add(.{ .good = cat.goodIndex("spear").? }, 1);
    var want: [96]u8 = undefined;
    const with_good = try std.fmt.bufPrint(&want, "You spent 4.0e 1 {s} and gathered 3 food, 2 materials and 4 fiber.", .{cat.goods[cat.goodIndex("spear").?].name});
    try testing.expectEqualStrings(with_good, workText(&buf, &cat, .{ .energy = 4, .paid = tool }, r, 2));

    r.len = 0;
    try testing.expectEqualStrings("You spent 1.7e and gathered nothing.", workText(&buf, &cat, .{ .energy = 1.7 }, r, 1));
    try testing.expectEqual(@as(usize, 0), landed(r));
}

test "with no payment recorded, the labor line names only what landed" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    var buf: [192]u8 = undefined;
    var r = ledger.Receipt{};
    r.add(.{ .resource = .food }, 2.6);
    try testing.expectEqualStrings("You gathered 3 food.", workText(&buf, &cat, null, r, 1));
    r.len = 0;
    try testing.expectEqualStrings("You gathered nothing.", workText(&buf, &cat, null, r, 1));
}
