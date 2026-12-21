//! The log system: the one reader that turns events into `Log` lines. It reads the events that
//! say what happened with the `.log` cursor and words each with the text helpers
//! (`queries/actions.zig`) and the catalog: a good or a building by its tag's name
//! (`actions.goodName`), what one does by its definition's `copy`, and a build by the building
//! its recipe raises. It reads the event types in the order the frame writes them (a load's,
//! then a transition's, then the handlers', then the tick's in tick order), so one agent's lines
//! land in the order they happened. An event no line describes (`GoodsChanged`, an upward
//! `BandCrossed`, a build's beginning, `ActEnded`, whose curtain is the UI's, `RunSaveSuccess`,
//! whose note is the menu's) is read and passed over.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const actions = @import("../queries/actions.zig");
const res_mod = @import("../res.zig");
const roster = @import("../formats/roster.zig");
const merchant = @import("../market.zig").merchant;
const Id = @import("../kernel/text.zig").Id;

/// Run last in the frame, after every writer of an event it reads. The world is read for the
/// recipe a collected generator ran.
pub fn log(w: *const ecs.World, sim: *res_mod.Sim, cat: *const roster.Catalog, ev: *ecs.Events) void {
    // The slot loaded, then the records the roster no longer has.
    var loaded = ev.reader(events.RunLoadSuccess, .log);
    while (loaded.next()) |f| {
        var buf: [64]u8 = undefined;
        sim.log.push(.normal, std.mem.print(&buf, "Loaded slot {d}.", .{@as(u32, f.slot) + 1}) catch "Loaded.");
        if (f.dropped == 1) sim.log.push(.warn, "1 record in the save is gone from the roster.");
        if (f.dropped > 1) sim.log.push(.warn, std.mem.print(&buf, "{d} records in the save are gone from the roster.", .{f.dropped}) catch "Records in the save are gone from the roster.");
    }

    var started = ev.reader(events.RunStarted, .log);
    while (started.next()) |_| sim.log.push(.dim, res_mod.opening_line);

    var begun = ev.reader(events.WorkBegun, .log);
    while (begun.next()) |f| switch (f.doing) {
        // Labor says what it paid as it begins, then warns when that toll wearies; what it
        // gathered is said when it finishes. A build begins silently.
        .labor => {
            var buf: [192]u8 = undefined;
            sim.log.push(.normal, actions.spentText(&buf, f.energy, f.paid));
            if (f.weary) sim.log.push(.warn, "You feel weak. Work will yield less.");
        },
        .build => {},
    };

    var cancelled = ev.reader(events.BuildCancelled, .log);
    while (cancelled.next()) |f| {
        // A recipe the roster no longer has salvaged nothing (`capital.cancel_build`).
        const building = raised(cat, f.recipe) orelse {
            sim.log.push(.warn, "You gave up on the build.");
            continue;
        };
        var buf: [128]u8 = undefined;
        const lines = f.refund.slice();
        sim.log.push(.warn, std.mem.print(&buf, "You gave up on the {s}. Salvaged {d:.0} {s}.", .{
            actions.goodName(roster.tag_of(building)),
            f.refund.total(),
            if (lines.len > 0) actions.goodName(lines[0].good) else "units",
        }) catch "You gave up on the build.");
    }

    var collected = ev.reader(events.GeneratorCollected, .log);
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
                .buy => (if (f.acquired) |t| copyOf(cat, t) else null) orelse "You trade with the passerby.",
                // The passerby pays in food or in materials, the word the player reads for biomass.
                .sell => if (f.paid) |p| std.mem.print(&buf, "You sell to the passerby for {d:.1} {s}.", .{ p.qty, if (p.item == .food) "food" else "materials" }) catch "You sell." else "You sell to the passerby.",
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
            sim.log.push(if (actions.landed(f.receipt) == 0) .dim else .normal, actions.gatheredText(&buf, f.receipt));
            // The first unit of a good says what it is for, in the good's own words.
            if (f.first_good) |t| if (copyOf(cat, t)) |copy| sim.log.push(.good, copy);
        },
        .build => |id| {
            const building = raised(cat, id) orelse {
                sim.log.push(.good, "You built it.");
                continue;
            };
            const name = actions.goodName(roster.tag_of(building));
            const units: u32 = if (f.receipt.len > 0) @intFromFloat(f.receipt.slice()[0].qty) else 0;
            if (f.owned > units) {
                // A repeat build is stock, not a second effect: count it and say so.
                var buf: [80]u8 = undefined;
                sim.log.push(.good, std.mem.print(&buf, "Another {s}. You have {d}.", .{ name, f.owned }) catch "You made another.");
            } else {
                // The building by name, then what it does.
                var buf: [@import("../kernel/log.zig").max_len]u8 = undefined;
                sim.log.push(.good, if (said(building)) |copy|
                    std.mem.print(&buf, "{s} built. {s}", .{ name, copy }) catch copy
                else
                    std.mem.print(&buf, "{s} built.", .{name}) catch "You built it.");
            }
        },
    };

    var lost = ev.reader(events.WorkLost, .log);
    while (lost.next()) |_| sim.log.push(.dim, "The work came to nothing.");

    var broke = ev.reader(events.GoodBroke, .log);
    while (broke.next()) |f| {
        var buf: [64]u8 = undefined;
        sim.log.push(.warn, std.mem.print(&buf, "Your {s} broke.", .{actions.goodName(f.good)}) catch "Something of yours broke.");
    }

    var reach = ev.reader(events.RecipeInReach, .log);
    while (reach.next()) |f| {
        const building = raised(cat, f.recipe) orelse {
            sim.log.push(.good, "A new building is within reach.");
            continue;
        };
        var buf: [96]u8 = undefined;
        sim.log.push(.good, std.mem.print(&buf, "A new building is within reach: {s}.", .{actions.goodName(roster.tag_of(building))}) catch "A new building is within reach.");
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
    var saved = ev.reader(events.RunSaveSuccess, .log);
    while (saved.next()) |_| {}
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

/// The building recipe `id` raises, or null when the roster no longer has the recipe or it raises
/// none.
fn raised(cat: *const roster.Catalog, id: Id) ?*const roster.GoodDef {
    const r = roster.find_recipe(cat, id.slice()) orelse return null;
    return roster.raises(cat, r);
}

/// What the good or the building tagged `t` does, in the player's words, or null when its
/// definition says nothing or the roster no longer has it.
fn copyOf(cat: *const roster.Catalog, t: ecs.Tag) ?[]const u8 {
    return said(roster.find_good_named(cat, @tagName(t)) orelse return null);
}

/// What `g` does, in the player's words, or null when its `copy` says nothing.
fn said(g: *const roster.GoodDef) ?[]const u8 {
    const copy = g.copy orelse return null;
    return if (copy.len > 0) copy else null;
}

// ============================ Tests ==========================================

const testing = std.testing;
const tags = @import("../tags.zig");
const Tone = @import("../kernel/log.zig").Tone;
const Receipt = @FieldType(events.WorkDone, "receipt");

/// Recipe `id` as an event carries it.
fn idOf(id: []const u8) Id {
    return Id.of(id).?;
}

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

    fn emit(self: *Rig, ev: anytype) void {
        _ = self.res.events.writer(@TypeOf(ev)).push(ev);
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

test "WorkBegun: labor says what it paid and warns when that wearies; a build says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    const forage = idOf("forage");
    var paid = Receipt{};
    paid.add(.Wood, 1);
    rig.emit(events.WorkBegun{ .agent = 0, .doing = .{ .labor = forage }, .weary = true, .energy = 4, .paid = paid });
    rig.emit(events.WorkBegun{ .agent = 0, .doing = .{ .labor = forage }, .energy = 4, .paid = paid });
    rig.emit(events.WorkBegun{ .agent = 0, .doing = .{ .build = idOf("make_root_cellar") }, .weary = true, .energy = 2 });
    try rig.run();
    try testing.expectEqual(@as(usize, 3), rig.res.sim.log.count);
    try expectLine(&rig, 2, .normal, "You spent 4.0e 1 Wood.");
    try expectLine(&rig, 1, .warn, "You feel weak. Work will yield less.");
    try expectLine(&rig, 0, .normal, "You spent 4.0e 1 Wood.");
    try rig.run(); // each event is worded once
    try testing.expectEqual(@as(usize, 3), rig.res.sim.log.count);
}

fn expectLine(rig: *const Rig, i: usize, tone: Tone, text: []const u8) !void {
    try testing.expectEqualStrings(text, rig.line(i));
    try testing.expectEqual(tone, rig.res.sim.log.get(i).tone);
}

test "the body's events: food ran out, a fall in band, death; a climb is silent" {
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

test "WorkDone: labor's line, a first good's copy, a miss, a first build, a repeat build; WorkLost" {
    var rig = try Rig.init();
    defer rig.deinit();
    const cat = &rig.res.catalog;
    const forage = idOf("forage");
    var r = Receipt{};
    r.add(.Berries, 2.6);
    r.add(.Fish, 1.5);
    var bed = Receipt{};
    bed.add(.LeafBed, 1);
    var spear = Receipt{};
    spear.add(.Spear, 1);
    var cellar = Receipt{};
    cellar.add(.RootCellar, 1);
    var snares = Receipt{};
    snares.add(.WireSnares, 1);
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = forage }, .receipt = r });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = forage } });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = idOf("make_leaf_bed") }, .receipt = bed, .first_good = .LeafBed });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .labor = idOf("make_spear") }, .receipt = spear, .first_good = .Spear }); // no copy
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .build = idOf("make_root_cellar") }, .receipt = cellar, .owned = 1 });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .build = idOf("make_wire_snares") }, .receipt = snares, .owned = 2 });
    rig.emit(events.WorkLost{ .agent = 0, .doing = .{ .labor = forage } });
    try rig.run();
    try testing.expectEqual(@as(usize, 8), rig.res.sim.log.count);
    try expectLine(&rig, 7, .normal, "You gathered 3 Berries and 2 Fish.");
    try expectLine(&rig, 6, .dim, "You gathered nothing.");
    try expectLine(&rig, 5, .normal, "You gathered 1 LeafBed.");
    try expectLine(&rig, 4, .good, roster.find_good(cat, tags.LeafBed).?.copy.?);
    try expectLine(&rig, 3, .normal, "You gathered 1 Spear.");
    var buf: [256]u8 = undefined;
    try expectLine(&rig, 2, .good, try std.fmt.bufPrint(&buf, "RootCellar built. {s}", .{roster.find_good(cat, tags.RootCellar).?.copy.?}));
    try expectLine(&rig, 1, .good, "Another WireSnares. You have 2.");
    try expectLine(&rig, 0, .dim, "The work came to nothing.");
}

test "a build whose recipe the roster no longer has is still worded" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.BuildCancelled{ .agent = 0, .recipe = idOf("make_nothing") });
    rig.emit(events.WorkDone{ .agent = 0, .doing = .{ .build = idOf("make_nothing") }, .owned = 1 });
    rig.emit(events.RecipeInReach{ .agent = 0, .recipe = idOf("forage") }); // raises no building
    try rig.run();
    try testing.expectEqual(@as(usize, 3), rig.res.sim.log.count);
    try expectLine(&rig, 2, .warn, "You gave up on the build.");
    try expectLine(&rig, 1, .good, "You built it.");
    try expectLine(&rig, 0, .good, "A new building is within reach.");
}

test "a cancelled build names its salvage; a collected cycle names its recipe" {
    var rig = try Rig.init();
    defer rig.deinit();
    var refund = Receipt{};
    refund.add(.Wood, 5);
    rig.emit(events.BuildCancelled{ .agent = 0, .recipe = idOf("make_wire_snares"), .refund = refund });
    rig.emit(events.BuildCancelled{ .agent = 0, .recipe = idOf("make_wire_snares") });
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    const bed = w.spawn(.{ comp.Owner{ .holder = 0, .amount = 1 }, comp.Generator{ .v = &.{"tend_garden"} } });
    rig.emit(events.GeneratorCollected{ .agent = 0, .building = bed, .slot = 0 });
    rig.emit(events.GeneratorCollected{ .agent = 0, .building = bed + 1, .slot = 0 }); // gone
    ecs.run(&w, &rig.res, log);
    try testing.expectEqual(@as(usize, 4), rig.res.sim.log.count);
    try expectLine(&rig, 3, .warn, "You gave up on the WireSnares. Salvaged 5 Wood.");
    try expectLine(&rig, 2, .warn, "You gave up on the WireSnares. Salvaged 0 units.");
    try expectLine(&rig, 1, .good, "Tend garden cycle collected.");
    try expectLine(&rig, 0, .good, "A generator's cycle collected.");
}

test "the passerby's arrival and departure; Refused says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.Arrived{ .who = .passerby });
    rig.emit(events.Departed{ .who = .passerby });
    rig.emit(events.Refused{ .agent = 0, .event = .begin_build, .reason = .busy });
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
    rig.emit(events.Traded{ .agent = 0, .with = .passerby, .direction = .buy, .acquired = .Cookpot });
    rig.emit(events.Traded{ .agent = 0, .with = .passerby, .direction = .sell, .paid = .{ .item = .food, .qty = 2 } });
    try rig.run();
    try testing.expectEqual(@as(usize, 4), rig.res.sim.log.count);
    try expectLine(&rig, 3, .good, "You trade with the passerby.");
    try expectLine(&rig, 2, .good, "You sell to the passerby for 5.0 materials.");
    try expectLine(&rig, 1, .good, roster.find_good(&rig.res.catalog, tags.Cookpot).?.copy.?);
    try expectLine(&rig, 0, .good, "You sell to the passerby for 2.0 food.");
}

test "Traded with the merchant names the lot and how many" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.Traded{ .agent = 0, .with = .merchant, .direction = .buy, .lot = 0, .lots = 1 });
    rig.emit(events.Traded{ .agent = 0, .with = .merchant, .direction = .sell, .lot = 12, .lots = 3 });
    try rig.run();
    try testing.expectEqual(@as(usize, 2), rig.res.sim.log.count);
    try expectLine(&rig, 1, .good, "You trade for " ++ merchant.lots[0].lot ++ ".");
    try expectLine(&rig, 0, .good, "You sell " ++ merchant.lots[12].lot ++ ", 3 lots.");
}

test "a broken good, a building in reach; GoodsChanged says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.GoodBroke{ .agent = 0, .good = .Sandals });
    rig.emit(events.RecipeInReach{ .agent = 0, .recipe = idOf("make_coop") });
    rig.emit(events.GoodsChanged{ .agent = 0 });
    try rig.run();
    try testing.expectEqual(@as(usize, 2), rig.res.sim.log.count);
    try expectLine(&rig, 1, .warn, "Your Sandals broke.");
    try expectLine(&rig, 0, .good, "A new building is within reach: Coop.");
}

test "RunLoadSuccess: the slot, then the records the roster no longer has; RunSaveSuccess says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.RunSaveSuccess{ .slot = 0 });
    rig.emit(events.RunLoadSuccess{ .slot = 0, .dropped = 0 });
    rig.emit(events.RunLoadSuccess{ .slot = 1, .dropped = 1 });
    rig.emit(events.RunLoadSuccess{ .slot = 2, .dropped = 3 });
    try rig.run();
    try testing.expectEqual(@as(usize, 5), rig.res.sim.log.count);
    try expectLine(&rig, 4, .normal, "Loaded slot 1.");
    try expectLine(&rig, 3, .normal, "Loaded slot 2.");
    try expectLine(&rig, 2, .warn, "1 record in the save is gone from the roster.");
    try expectLine(&rig, 1, .normal, "Loaded slot 3.");
    try expectLine(&rig, 0, .warn, "3 records in the save are gone from the roster.");
}

test "RunStarted: the opening line, dim; ActEnded says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.RunStarted{});
    rig.emit(events.ActEnded{ .act = .act_one });
    try rig.run();
    try testing.expectEqual(@as(usize, 1), rig.res.sim.log.count);
    try expectLine(&rig, 0, .dim, "You wake alone. Cold. Hungry.");
}
