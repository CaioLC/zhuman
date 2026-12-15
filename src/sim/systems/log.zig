//! The log system: the one reader that turns facts into `Log` lines. It reads every fact with
//! the `.log` cursor and words each with the rules' text helpers and the catalog. It reads the
//! fact types in the order the frame writes them (a transition's facts, then the handlers', then
//! the tick's in tick order), so one agent's lines land in the order they happened. A fact no
//! line describes (`GoodsChanged`, an upward `BandCrossed`, a beginning that does not weary,
//! `ActEnded`, whose curtain is the UI's) is read and passed over.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const actions = @import("../rules/actions.zig");
const capital = @import("../rules/capital.zig");
const res_mod = @import("../res.zig");
const roster = @import("../roster.zig");
const merchant = @import("./merchant.zig");
const run_sys = @import("./run.zig");

/// Run last in the frame, after every writer of a fact. The world is read for the recipe a
/// collected generator ran.
pub fn log(w: *const ecs.World, sim: *res_mod.Sim, cat: *const roster.Catalog, ev: *ecs.Events) void {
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
            capital.lowerName(cat.buildings[f.bi].name, &nbuf),
            f.refund.total(),
            if (lines.len > 0) actions.itemWordOf(cat, lines[0].item) else "units",
        }) catch "You gave up on the build.");
    }

    var collected = ev.reader(events.Collected, .log);
    while (collected.next()) |f| {
        const name = recipeName(w, cat, f.building, f.slot) orelse "A generator's";
        var buf: [120]u8 = undefined;
        sim.log.push(.good, std.mem.print(&buf, "{s} cycle collected.", .{name}) catch "A generator's cycle collected.");
    }

    var traded = ev.reader(events.Traded, .log);
    while (traded.next()) |f| {
        var buf: [96]u8 = undefined;
        switch (f.with) {
            .passerby => sim.log.push(.good, switch (f.direction) {
                // A tool bought is an acquisition: its own line, the good's `copy`.
                .buy => if (f.acquired) |gi| (if (gi < cat.goods.len and cat.goods[gi].copy.len > 0) cat.goods[gi].copy else "You trade with the passerby.") else "You trade with the passerby.",
                .sell => if (f.paid) |p| std.mem.print(&buf, "You sell to the passerby for {d:.1} {s}.", .{ p.qty, (if (p.item == .food) roster.Resource.food else roster.Resource.biomass).word() }) catch "You sell." else "You sell to the passerby.",
            }),
            .merchant => {
                // `You trade for Fiber ×6.`, `You sell Food ×8, 3 lots.`
                var wr = std.Io.Writer.fixed(&buf);
                wr.writeAll(if (f.direction == .sell) "You sell " else "You trade for ") catch {};
                wr.writeAll(if (f.lot < merchant.lots.len) merchant.lots[f.lot].lot else "goods") catch {};
                if (f.lots > 1) wr.print(", {d} lots", .{f.lots}) catch {};
                wr.writeAll(".") catch {};
                sim.log.push(.good, wr.buffered());
            },
        }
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
            sim.log.push(if (actions.landed(f.receipt) == 0) .dim else .normal, actions.workText(&buf, cat, f.payment, f.receipt));
            // The first unit of a good says what it is for, in the good's own words.
            if (f.first_good) |gi| if (cat.goods[gi].copy.len > 0) sim.log.push(.good, cat.goods[gi].copy);
        },
        .build => |bi| {
            const rec = &cat.buildings[bi];
            const units: u32 = if (f.receipt.len > 0) @intFromFloat(f.receipt.slice()[0].qty) else 0;
            if (f.owned > units) {
                // A repeat build is stock, not a second effect: count it and say so.
                var nbuf: [48]u8 = undefined;
                var buf: [80]u8 = undefined;
                sim.log.push(.good, std.mem.print(&buf, "Another {s}. You have {d}.", .{ capital.lowerName(rec.name, &nbuf), f.owned }) catch "You made another.");
            } else {
                // The building by name, then what it does.
                var buf: [@import("../log.zig").max_len]u8 = undefined;
                sim.log.push(.good, if (rec.copy.len > 0)
                    std.mem.print(&buf, "{s} built. {s}", .{ rec.name, rec.copy }) catch rec.copy
                else
                    std.mem.print(&buf, "{s} built.", .{rec.name}) catch "You built it.");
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
        sim.log.push(.good, std.mem.print(&buf, "A new building is within reach: {s}.", .{capital.lowerName(cat.buildings[f.bi].name, &nbuf)}) catch "A new building is within reach.");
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

/// The name of the recipe at `slot` of generator `building`, or null when the building or the
/// recipe is gone.
fn recipeName(w: *const ecs.World, cat: *const roster.Catalog, building: ecs.Entity, slot: u8) ?[]const u8 {
    if (building >= ecs.MAX_ENTITIES) return null;
    const gen = w.get(building, comp.Generator) orelse return null;
    if (slot >= gen.v.len) return null;
    const recipe = roster.find_recipe(cat, gen.v[slot]) orelse return null;
    return recipe.name;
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
    rig.emit(events.WorkBegun{ .agent = 0, .doing = .{ .labor = forage }, .weary = true, .energy = 4, .paid = paid });
    rig.emit(events.WorkBegun{ .agent = 0, .doing = .{ .labor = forage }, .energy = 4, .paid = paid });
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
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = forage }, .receipt = r });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = forage } });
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
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = forage }, .receipt = r, .payment = .{ .energy = 1.7, .paid = bait } });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = forage }, .payment = .{ .energy = 1.7 } });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .build = spear }, .receipt = one, .owned = 1 });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .build = sandals }, .receipt = pair, .owned = 2 });
    rig.emit(events.WorkLost{ .agent = 0, .doing = .{ .labor = forage } });
    try rig.run();
    try testing.expectEqual(@as(usize, 5), rig.res.sim.log.count);
    try expectLine(&rig, 4, .normal, "You spent 1.7e 1ma and gathered 3 food and 2 materials.");
    try expectLine(&rig, 3, .dim, "You spent 1.7e and gathered nothing.");
    try expectLine(&rig, 2, .good, cat.goods[spear].copy);
    try expectLine(&rig, 1, .good, "Another sandals. You have 2.");
    try expectLine(&rig, 0, .dim, "The work came to nothing.");
}

test "a cancelled build names its salvage; a collected cycle names its recipe" {
    var rig = try Rig.init();
    defer rig.deinit();
    const cat = &rig.res.catalog;
    const ledger = @import("../rules/ledger.zig");
    var refund = ledger.Receipt{};
    refund.add(.{ .resource = .biomass }, 5);
    rig.emit(events.BuildCancelled{ .agent = 0, .bi = cat.buildingIndex("wire_snares").?, .refund = refund });
    rig.emit(events.BuildCancelled{ .agent = 0, .bi = cat.buildingIndex("wire_snares").? });
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    const bed = w.spawn(.{ comp.Owner{ .holder = 0, .amount = 1 }, comp.Generator{ .v = &.{"tend_garden"} } });
    rig.emit(events.Collected{ .agent = 0, .building = bed, .slot = 0 });
    rig.emit(events.Collected{ .agent = 0, .building = bed + 1, .slot = 0 }); // gone
    ecs.run(&w, &rig.res, log);
    try testing.expectEqual(@as(usize, 4), rig.res.sim.log.count);
    try expectLine(&rig, 3, .warn, "You gave up on the leaf bed. Salvaged 5 materials.");
    try expectLine(&rig, 2, .warn, "You gave up on the leaf bed. Salvaged 0 units.");
    try expectLine(&rig, 1, .good, "Tend garden cycle collected.");
    try expectLine(&rig, 0, .good, "A generator's cycle collected.");
}

test "the passerby's arrival and departure; Refused says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.Arrived{ .who = .passerby });
    rig.emit(events.Departed{ .who = .passerby });
    rig.emit(events.Refused{ .agent = 0, .intent = .begin_build, .reason = .busy });
    try rig.run();
    try testing.expectEqual(@as(usize, 2), rig.res.sim.log.count);
    try expectLine(&rig, 1, .good, "A passerby stops, and opens a satchel of odds and ends.");
    try expectLine(&rig, 0, .dim, "The passerby shoulders the satchel and moves on.");
}

test "Traded with the passerby: a buy, and a sell naming the materials paid" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.Traded{ .agent = 0, .with = .passerby, .direction = .buy, .biomass_moved = 4 });
    rig.emit(events.Traded{ .agent = 0, .with = .passerby, .direction = .sell, .biomass_moved = 5, .paid = .{ .item = .biomass, .qty = 5 } });
    const cookpot = rig.res.catalog.goodIndex("cookpot").?;
    rig.emit(events.Traded{ .agent = 0, .with = .passerby, .direction = .buy, .acquired = cookpot });
    try rig.run();
    try testing.expectEqual(@as(usize, 3), rig.res.sim.log.count);
    try expectLine(&rig, 2, .good, "You trade with the passerby.");
    try expectLine(&rig, 0, .good, rig.res.catalog.goods[cookpot].copy);
    try expectLine(&rig, 1, .good, "You sell to the passerby for 5.0 materials.");
}

test "a broken good, a building in reach; GoodsChanged says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    const cat = &rig.res.catalog;
    rig.emit(events.GoodBroke{ .agent = 0, .gi = cat.goodIndex("sandals").? });
    rig.emit(events.RecipeInReach{ .agent = 0, .bi = cat.buildingIndex("coop").? });
    rig.emit(events.GoodsChanged{ .agent = 0 });
    try rig.run();
    try testing.expectEqual(@as(usize, 2), rig.res.sim.log.count);
    try expectLine(&rig, 1, .warn, "Your sandals broke.");
    try expectLine(&rig, 0, .good, "A new building is within reach: chicken coop.");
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
