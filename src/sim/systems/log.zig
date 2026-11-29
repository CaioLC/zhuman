//! The log system: the one reader that turns facts into `Log` lines. It reads every fact with
//! the `.log` cursor and words each with the rules' text helpers and the catalog. It reads the
//! fact types in the order the frame writes them (a transition's facts, then the handlers', then
//! the tick's in tick order), so one agent's lines land in the order they happened. A fact no
//! line describes (`GoodsChanged`, an upward `BandCrossed`, a beginning that does not weary,
//! `ActEnded`, whose curtain is the UI's) is read and passed over.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const actions = @import("../rules/actions.zig");
const capital = @import("../rules/capital.zig");
const res_mod = @import("../res.zig");
const roster = @import("../data/roster.zig");
const merchant = @import("./merchant.zig");
const run_sys = @import("./run.zig");

/// Run last in the frame, after every writer of a fact.
pub fn log(sim: *res_mod.Sim, cat: *const roster.Catalog, ev: *ecs.Events) void {
    var run_begun = ev.reader(events.RunBegun, .log);
    while (run_begun.next()) |_| sim.log.push(.dim, run_sys.opening_line);

    var begun = ev.reader(events.WorkBegun, .log);
    while (begun.next()) |f| switch (f.doing) {
        // Labor begins silently but for a toll that wearies: what it paid is said with what it
        // gathered, when it finishes. A build begins silently.
        .labor => if (f.weary) sim.log.push(.warn, "You feel weak. Work will yield less."),
        .build => {},
    };

    var cancelled = ev.reader(events.BuildCancelled, .log);
    while (cancelled.next()) |f| {
        var nbuf: [48]u8 = undefined;
        var buf: [96]u8 = undefined;
        const lines = f.refund.slice();
        sim.log.push(.warn, std.mem.print(&buf, "You gave up on the {s}. Salvaged {d:.0} {s}.", .{
            capital.lowerName(cat.goods[f.gi].name, &nbuf),
            f.refund.total(),
            if (lines.len > 0) actions.itemWordOf(cat, lines[0].item, f.act) else "units",
        }) catch "You gave up on the build.");
    }

    var collected = ev.reader(events.Collected, .log);
    while (collected.next()) |f| {
        var buf: [120]u8 = undefined;
        var wr = std.Io.Writer.fixed(&buf);
        wr.print("{s} cycle collected", .{cat.actions[f.ai].name}) catch {};
        if (f.receipt.len > 0 or f.vigor > 0) {
            wr.writeAll(": ") catch {};
            var wrote = false;
            for (f.receipt.slice()) |d| {
                if (wrote) wr.writeAll(", ") catch {};
                wr.print("{d:.1} {s}", .{ d.qty, actions.itemWordOf(cat, d.item, f.act) }) catch {};
                wrote = true;
            }
            if (f.vigor > 0) {
                if (wrote) wr.writeAll(", ") catch {};
                wr.print("+{d:.1} vigor", .{f.vigor}) catch {};
            }
        }
        wr.writeAll(".") catch {};
        sim.log.push(.good, wr.buffered());
    }

    var traded = ev.reader(events.Traded, .log);
    while (traded.next()) |f| {
        var buf: [96]u8 = undefined;
        switch (f.with) {
            .passerby => sim.log.push(.good, switch (f.direction) {
                // A tool bought is an acquisition: its own line, the good's `copy.built`.
                .buy => if (f.acquired) |gi| (if (gi < cat.goods.len and cat.goods[gi].copy.built.len > 0) cat.goods[gi].copy.built else "You trade with the passerby.") else "You trade with the passerby.",
                .sell => if (f.paid) |p| std.mem.print(&buf, "You sell to the passerby for {d:.1} {s}.", .{ p.qty, (if (p.item == .food) roster.Resource.food else roster.Resource.biomass).wordIn(f.act) }) catch "You sell." else "You sell to the passerby.",
            }),
            .merchant => {
                // `You trade for Water ×6.`, `You sell Food ×8, 3 lots.`
                var wr = std.Io.Writer.fixed(&buf);
                wr.writeAll(if (f.direction == .sell) "You sell " else "You trade for ") catch {};
                wr.writeAll(if (f.lot < merchant.lots.len) merchant.lots[f.lot].lot else "goods") catch {};
                if (f.lots > 1) wr.print(", {d} lots", .{f.lots}) catch {};
                wr.writeAll(".") catch {};
                sim.log.push(.good, wr.buffered());
            },
        }
    }

    var researched = ev.reader(events.Researched, .log);
    while (researched.next()) |f| {
        const tech = &cat.technologies[f.ti];
        var buf: [512]u8 = undefined;
        var wr = std.Io.Writer.fixed(&buf);
        wr.print("{s} researched. ", .{tech.name}) catch {};
        costText(&wr, tech);
        wr.writeAll(" paid.") catch {};
        var opened = false;
        for (cat.technologies, 0..) |t, i| {
            if (i >= @bitSizeOf(@TypeOf(f.newly)) or f.newly & (@as(u64, 1) << @intCast(i)) == 0) continue;
            wr.print("{s}{s}", .{ if (opened) ", " else " ", t.name }) catch {};
            opened = true;
        }
        if (opened) wr.writeAll(" now available.") catch {};
        sim.log.push(.good, wr.buffered());
        // What it opens in BUILD and ACTIONS takes effect now (`capital.techMet` and
        // `actions.verbOf` read the board); a tile is researched once, so this is said once.
        for (cat.goods) |g| if (g.requires.tech) |gt| if (std.mem.eql(u8, gt, tech.id)) {
            var gbuf: [128]u8 = undefined;
            sim.log.push(.normal, std.mem.print(&gbuf, "{s} can now be built.", .{g.name}) catch "A new recipe can now be built.");
        };
        for (cat.actions) |act| if (act.requires.tech) |at| if (std.mem.eql(u8, at, tech.id)) {
            var abuf: [128]u8 = undefined;
            sim.log.push(.normal, std.mem.print(&abuf, "{s} is now open.", .{act.name}) catch "A new verb is now open.");
        };
    }

    var exchange = ev.reader(events.ExchangeRaised, .log);
    while (exchange.next()) |_| sim.log.push(.good, "The Exchange stands. Passing merchants become a permanent market; Act III opens.");

    var neighbour = ev.reader(events.NeighbourSettled, .log);
    while (neighbour.next()) |_| sim.log.push(.good, "A neighbour takes your deal. Both sides settle.");

    var ran_out = ev.reader(events.FoodRanOut, .log);
    while (ran_out.next()) |_| sim.log.push(.warn, "Your food has run out.");

    var crossed = ev.reader(events.BandCrossed, .log);
    while (crossed.next()) |f| {
        // Only a fall reads as hunger; climbing back is silent.
        if (f.from == .alive and f.to != .alive) sim.log.push(.warn, "You feel weak with hunger.");
        if (f.from != .spent and f.to == .spent) sim.log.push(.danger, "You are starving.");
    }

    var done = ev.reader(events.WorkDone, .log);
    while (done.next()) |f| switch (f.doing) {
        .labor => {
            var buf: [192]u8 = undefined;
            sim.log.push(if (actions.landed(f.receipt) == 0) .dim else .normal, actions.workText(&buf, cat, f.payment, f.receipt, f.act));
        },
        .build => |gi| {
            const rec = &cat.goods[gi];
            const units: u32 = if (f.receipt.len > 0) @intFromFloat(f.receipt.slice()[0].qty) else 0;
            if (f.owned > units) {
                // A repeat build is stock, not a second effect: count it and say so.
                var nbuf: [48]u8 = undefined;
                var buf: [80]u8 = undefined;
                sim.log.push(.good, std.mem.print(&buf, "Another {s}. You have {d}.", .{ capital.lowerName(rec.name, &nbuf), f.owned }) catch "You made another.");
            } else {
                sim.log.push(.good, if (rec.copy.built.len > 0) rec.copy.built else "You built it.");
            }
        },
    };

    var lost = ev.reader(events.WorkLost, .log);
    while (lost.next()) |_| sim.log.push(.dim, "The work came to nothing.");

    var broke = ev.reader(events.GoodBroke, .log);
    while (broke.next()) |f| {
        var nbuf: [48]u8 = undefined;
        var buf: [64]u8 = undefined;
        sim.log.push(.warn, std.mem.print(&buf, "Your {s} broke.", .{capital.lowerName(cat.goods[f.gi].name, &nbuf)}) catch "Something of yours broke.");
    }

    var reach = ev.reader(events.RecipeInReach, .log);
    while (reach.next()) |f| {
        var nbuf: [48]u8 = undefined;
        var buf: [96]u8 = undefined;
        sim.log.push(.good, std.mem.print(&buf, "A new recipe is within reach: {s}.", .{capital.lowerName(cat.goods[f.gi].name, &nbuf)}) catch "A new recipe is within reach.");
    }

    var arrived = ev.reader(events.Arrived, .log);
    while (arrived.next()) |f| sim.log.push(.good, switch (f.who) {
        .passerby => "A passerby stops, and opens a satchel of odds and ends.",
        .merchant => "The merchant's cart is back, restocked from downriver.",
    });

    var departed = ev.reader(events.Departed, .log);
    while (departed.next()) |f| sim.log.push(.dim, switch (f.who) {
        .passerby => "The passerby shoulders the satchel and moves on.",
        .merchant => "The merchant packs the cart and takes the river road.",
    });

    var died = ev.reader(events.Died, .log);
    while (died.next()) |_| sim.log.push(.danger, "You perished, cold and starved.");

    // Read and passed over: no line describes them.
    var changed = ev.reader(events.GoodsChanged, .log);
    while (changed.next()) |_| {}
    var ended = ev.reader(events.ActEnded, .log);
    while (ended.next()) |_| {}
    var refused = ev.reader(events.Refused, .log);
    while (refused.next()) |_| {}
}

/// A research cost as the log names it, in running text's words (`8 food · 6 materials`), or
/// that the tile is known from Act I.
fn costText(wr: *std.Io.Writer, tech: *const roster.Technology) void {
    if (tech.cost.isEmpty()) {
        wr.writeAll("known from Act I") catch {};
        return;
    }
    var first = true;
    for (std.enums.values(roster.Resource)) |r| {
        const n = tech.cost.get(r);
        if (n <= 0) continue;
        if (!first) wr.writeAll(" \u{00b7} ") catch {};
        first = false;
        wr.print("{} {s}", .{ @as(u32, @intFromFloat(@round(n))), r.wordIn(2) }) catch {};
    }
}

// ============================ Tests ==========================================

const testing = std.testing;
const Tone = @import("../log.zig").Tone;

const Rig = struct {
    res: res_mod.Resources,

    fn init() !Rig {
        var r = Rig{ .res = .{ .catalog = try roster.load(testing.allocator, roster.shipped, null) } };
        r.res.events.update();
        return r;
    }

    fn deinit(self: *Rig) void {
        self.res.catalog.deinit();
    }

    fn emit(self: *Rig, fact: anytype) void {
        _ = self.res.events.writer(@TypeOf(fact)).push(fact);
    }

    fn run(self: *Rig) !void {
        var w = try ecs.World.init(std.testing.allocator);
        defer w.deinit();
        ecs.run(&w, &self.res, log);
    }

    fn line(self: *const Rig, i: usize) []const u8 {
        return self.res.sim.log.get(i).text();
    }
};

test "WorkBegun: labor's weariness warning and no other line; nothing for a build" {
    var rig = try Rig.init();
    defer rig.deinit();
    const forage = rig.res.catalog.actionIndex("forage").?;
    var paid = @import("../rules/ledger.zig").Receipt{};
    paid.add(.{ .resource = .biomass }, 1);
    rig.emit(events.WorkBegun{ .agent = 0, .doing = .{ .labor = forage }, .weary = true, .energy = 4, .paid = paid, .act = 1 });
    rig.emit(events.WorkBegun{ .agent = 0, .doing = .{ .labor = forage }, .energy = 4, .paid = paid, .act = 1 });
    rig.emit(events.WorkBegun{ .agent = 0, .doing = .{ .build = 0 }, .weary = true, .energy = 2 });
    try rig.run();
    try testing.expectEqual(@as(usize, 1), rig.res.sim.log.count);
    try testing.expectEqualStrings("You feel weak. Work will yield less.", rig.line(0));
    try testing.expectEqual(@import("../log.zig").Tone.warn, rig.res.sim.log.get(0).tone);
    try rig.run(); // each fact is worded once
    try testing.expectEqual(@as(usize, 1), rig.res.sim.log.count);
}

fn expectLine(rig: *const Rig, i: usize, tone: Tone, text: []const u8) !void {
    try testing.expectEqualStrings(text, rig.line(i));
    try testing.expectEqual(tone, rig.res.sim.log.get(i).tone);
}

test "WorkDone with no payment recorded, labor begun in an older save, names only what landed" {
    var rig = try Rig.init();
    defer rig.deinit();
    const forage = rig.res.catalog.actionIndex("forage").?;
    var r = @import("../rules/ledger.zig").Receipt{};
    r.add(.{ .resource = .food }, 3);
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = forage }, .receipt = r, .act = 1 });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = forage }, .act = 1 });
    try rig.run();
    try testing.expectEqual(@as(usize, 2), rig.res.sim.log.count);
    try expectLine(&rig, 1, .normal, "You gathered 3 food.");
    try expectLine(&rig, 0, .dim, "You gathered nothing.");
}

test "the body's facts: food ran out, a fall in band, death; a climb is silent" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.FoodRanOut{ .agent = 0 });
    rig.emit(events.BandCrossed{ .agent = 0, .from = .alive, .to = .spent });
    rig.emit(events.BandCrossed{ .agent = 0, .from = .spent, .to = .alive });
    rig.emit(events.BandCrossed{ .agent = 0, .from = .weary, .to = .spent });
    rig.emit(events.Died{ .agent = 0 });
    try rig.run();
    try testing.expectEqual(@as(usize, 5), rig.res.sim.log.count);
    try expectLine(&rig, 4, .warn, "Your food has run out.");
    try expectLine(&rig, 3, .warn, "You feel weak with hunger.");
    try expectLine(&rig, 2, .danger, "You are starving.");
    try expectLine(&rig, 1, .danger, "You are starving.");
    try expectLine(&rig, 0, .danger, "You perished, cold and starved.");
}

test "WorkDone: labor's one line, a miss, a first build, a repeat build; WorkLost" {
    var rig = try Rig.init();
    defer rig.deinit();
    const cat = &rig.res.catalog;
    const ledger = @import("../rules/ledger.zig");
    const forage = cat.actionIndex("forage").?;
    const spear = cat.goodIndex("spear").?;
    const sandals = cat.goodIndex("sandals").?;
    var r = ledger.Receipt{};
    r.add(.{ .resource = .food }, 2.6);
    r.add(.{ .resource = .biomass }, 1.5);
    var bait = ledger.Receipt{};
    bait.add(.{ .resource = .biomass }, 1);
    var one = ledger.Receipt{};
    one.add(.{ .good = spear }, 1);
    var pair = ledger.Receipt{};
    pair.add(.{ .good = sandals }, 1);
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = forage }, .receipt = r, .payment = .{ .energy = 1.7, .paid = bait }, .act = 1 });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = forage }, .payment = .{ .energy = 1.7 }, .act = 1 });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .build = spear }, .receipt = one, .owned = 1 });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .build = sandals }, .receipt = pair, .owned = 2 });
    rig.emit(events.WorkLost{ .agent = 0, .doing = .{ .labor = forage } });
    try rig.run();
    try testing.expectEqual(@as(usize, 5), rig.res.sim.log.count);
    try expectLine(&rig, 4, .normal, "You spent 1.7e 1ma and gathered 3 food and 2 materials.");
    try expectLine(&rig, 3, .dim, "You spent 1.7e and gathered nothing.");
    try expectLine(&rig, 2, .good, cat.goods[spear].copy.built);
    try expectLine(&rig, 1, .good, "Another sandals. You have 2.");
    try expectLine(&rig, 0, .dim, "The work came to nothing.");
}

test "a cancelled build names its salvage; a collected cycle lists its yield and vigor" {
    var rig = try Rig.init();
    defer rig.deinit();
    const cat = &rig.res.catalog;
    const ledger = @import("../rules/ledger.zig");
    var refund = ledger.Receipt{};
    refund.add(.{ .resource = .biomass }, 5);
    var crop = ledger.Receipt{};
    crop.add(.{ .resource = .food }, 2);
    rig.emit(events.BuildCancelled{ .agent = 0, .gi = cat.goodIndex("spear").?, .refund = refund, .act = 1 });
    rig.emit(events.BuildCancelled{ .agent = 0, .gi = cat.goodIndex("spear").? });
    rig.emit(events.Collected{ .agent = 0, .ai = cat.actionIndex("tend_garden").?, .receipt = crop, .vigor = 0.5 });
    rig.emit(events.Collected{ .agent = 0, .ai = cat.actionIndex("tend_garden").? });
    try rig.run();
    try testing.expectEqual(@as(usize, 4), rig.res.sim.log.count);
    try expectLine(&rig, 3, .warn, "You gave up on the spear. Salvaged 5 materials.");
    try expectLine(&rig, 2, .warn, "You gave up on the spear. Salvaged 0 units.");
    try expectLine(&rig, 1, .good, "Tend garden cycle collected: 2.0 food, +0.5 vigor.");
    try expectLine(&rig, 0, .good, "Tend garden cycle collected.");
}

test "arrivals and departures of the passerby and the merchant; Refused says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.Arrived{ .who = .passerby });
    rig.emit(events.Arrived{ .who = .merchant });
    rig.emit(events.Departed{ .who = .passerby });
    rig.emit(events.Departed{ .who = .merchant });
    rig.emit(events.Refused{ .agent = 0, .intent = .begin_build, .reason = .busy });
    try rig.run();
    try testing.expectEqual(@as(usize, 4), rig.res.sim.log.count);
    try expectLine(&rig, 3, .good, "A passerby stops, and opens a satchel of odds and ends.");
    try expectLine(&rig, 2, .good, "The merchant's cart is back, restocked from downriver.");
    try expectLine(&rig, 1, .dim, "The passerby shoulders the satchel and moves on.");
    try expectLine(&rig, 0, .dim, "The merchant packs the cart and takes the river road.");
}

test "Traded with the passerby: a buy, and a sell naming the materials paid in the act's word" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.Traded{ .agent = 0, .with = .passerby, .direction = .buy, .biomass_moved = 4 });
    rig.emit(events.Traded{ .agent = 0, .with = .passerby, .direction = .sell, .biomass_moved = 5, .paid = .{ .item = .biomass, .qty = 5 }, .act = 1 });
    const hatchet = rig.res.catalog.goodIndex("hatchet").?;
    rig.emit(events.Traded{ .agent = 0, .with = .passerby, .direction = .buy, .acquired = hatchet });
    try rig.run();
    try testing.expectEqual(@as(usize, 3), rig.res.sim.log.count);
    try expectLine(&rig, 2, .good, "You trade with the passerby.");
    try expectLine(&rig, 0, .good, rig.res.catalog.goods[hatchet].copy.built);
    try expectLine(&rig, 1, .good, "You sell to the passerby for 5.0 materials.");
}

test "Traded with the merchant names the lot, its direction and a count past one" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.Traded{ .agent = 0, .with = .merchant, .direction = .buy, .lot = 0, .lots = 1 });
    rig.emit(events.Traded{ .agent = 0, .with = .merchant, .direction = .buy, .lot = 4, .lots = 3 });
    const food_sell: u32 = for (merchant.lots, 0..) |l, i| {
        if (l.id == 102) break @intCast(i);
    } else unreachable;
    rig.emit(events.Traded{ .agent = 0, .with = .merchant, .direction = .sell, .lot = food_sell, .lots = 1 });
    rig.emit(events.Traded{ .agent = 0, .with = .merchant, .direction = .sell, .lot = food_sell, .lots = 2 });
    try rig.run();
    try testing.expectEqual(@as(usize, 4), rig.res.sim.log.count);
    try expectLine(&rig, 3, .good, "You trade for Water \u{00d7}6.");
    try expectLine(&rig, 2, .good, "You trade for Food \u{00d7}10, 3 lots.");
    try expectLine(&rig, 1, .good, "You sell Food \u{00d7}8.");
    try expectLine(&rig, 0, .good, "You sell Food \u{00d7}8, 2 lots.");
}

test "Researched: the research with its cost and what it opened, then each recipe and verb it enables" {
    var rig = try Rig.init();
    defer rig.deinit();
    const cat = &rig.res.catalog;
    // A tile that some recipe or verb names, and two tiles it opened.
    const ti: u16 = blk: for (cat.technologies, 0..) |t, i| {
        if (t.cost.isEmpty()) continue;
        for (cat.goods) |g| if (g.requires.tech) |gt| if (std.mem.eql(u8, gt, t.id)) break :blk @intCast(i);
        for (cat.actions) |a| if (a.requires.tech) |at| if (std.mem.eql(u8, at, t.id)) break :blk @intCast(i);
    } else unreachable;
    const tech = cat.technologies[ti];
    rig.emit(events.Researched{ .agent = 0, .ti = ti, .newly = 0b11 });
    try rig.run();

    var cost: [256]u8 = undefined;
    var cw = std.Io.Writer.fixed(&cost);
    costText(&cw, &tech);
    var want: [512]u8 = undefined;
    const first = try std.fmt.bufPrint(&want, "{s} researched. {s} paid. {s}, {s} now available.", .{ tech.name, cw.buffered(), cat.technologies[0].name, cat.technologies[1].name });
    var enabled: usize = 0;
    for (cat.goods) |g| if (g.requires.tech) |gt| if (std.mem.eql(u8, gt, tech.id)) {
        enabled += 1;
    };
    for (cat.actions) |a| if (a.requires.tech) |at| if (std.mem.eql(u8, at, tech.id)) {
        enabled += 1;
    };
    try testing.expect(enabled > 0);
    try testing.expectEqual(1 + enabled, rig.res.sim.log.count);
    try expectLine(&rig, enabled, .good, first);
    var buf: [8]roster.Resource = undefined;
    try testing.expect(std.mem.indexOf(u8, first, " \u{00b7} ") != null or @import("../rules/research.zig").costResources(&tech, buf[0..7]).len == 1);
    const last = rig.line(0);
    try testing.expect(std.mem.endsWith(u8, last, " can now be built.") or std.mem.endsWith(u8, last, " is now open."));
    try testing.expectEqual(Tone.normal, rig.res.sim.log.get(0).tone);
}

test "a research cost reads in whole units and lowercase words, or as known from Act I" {
    var buf: [128]u8 = undefined;
    var wr = std.Io.Writer.fixed(&buf);
    const two = roster.Technology{ .id = "t", .name = "T", .short = "T", .coord = .{ .q = 1, .r = 0 }, .cost = .{ .food = 8, .biomass = 5.6 } };
    costText(&wr, &two);
    try testing.expectEqualStrings("8 food \u{00b7} 6 materials", wr.buffered());
    var cbuf: [32]u8 = undefined;
    var cw = std.Io.Writer.fixed(&cbuf);
    const carried = roster.Technology{ .id = "c", .name = "C", .short = "C", .coord = .{ .q = 1, .r = 0 } };
    costText(&cw, &carried);
    try testing.expectEqualStrings("known from Act I", cw.buffered());
}

test "ExchangeRaised: the Exchange stands" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.ExchangeRaised{ .agent = 0 });
    try rig.run();
    try testing.expectEqual(@as(usize, 1), rig.res.sim.log.count);
    try expectLine(&rig, 0, .good, "The Exchange stands. Passing merchants become a permanent market; Act III opens.");
}

test "NeighbourSettled: both sides settle" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.NeighbourSettled{ .agent = 0, .neighbour = 3 });
    try rig.run();
    try testing.expectEqual(@as(usize, 1), rig.res.sim.log.count);
    try expectLine(&rig, 0, .good, "A neighbour takes your deal. Both sides settle.");
}

test "a broken good, a recipe in reach; GoodsChanged says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    const cat = &rig.res.catalog;
    rig.emit(events.GoodBroke{ .agent = 0, .gi = cat.goodIndex("sandals").? });
    rig.emit(events.RecipeInReach{ .agent = 0, .gi = cat.goodIndex("chicken_coop").? });
    rig.emit(events.GoodsChanged{ .agent = 0 });
    try rig.run();
    try testing.expectEqual(@as(usize, 2), rig.res.sim.log.count);
    try expectLine(&rig, 1, .warn, "Your sandals broke.");
    try expectLine(&rig, 0, .good, "A new recipe is within reach: chicken coop.");
}

test "RunBegun: the opening line, dim; ActEnded says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.RunBegun{});
    rig.emit(events.ActEnded{ .act = .act_one });
    try rig.run();
    try testing.expectEqual(@as(usize, 1), rig.res.sim.log.count);
    try expectLine(&rig, 0, .dim, "You wake alone. Cold. Hungry.");
}
