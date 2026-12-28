//! The log system: the one reader that turns events into `Log` lines. It reads the events that
//! say what happened with the `.log` cursor and words each with its own text helpers and the
//! catalog: a good or a building by its tag's name (`goodName`), what one does by its
//! definition's `copy`, and a build by the building
//! its recipe raises. It reads the event types in the order the frame writes them (a load's,
//! then a transition's, then the handlers', then the tick's in tick order), so one agent's lines
//! land in the order they happened. An event no line describes is not read: `GoodsChanged`,
//! `ActEnded`, whose curtain is the UI's, and a save's outcome and a failed load, which the menu
//! words. A `ConditionChanged` for the better and a build's beginning are read and say nothing.
//! The one other system that pushes a line is the developer's poke (`debug.zig`), which pushes
//! the line it is handed as it is.

const std = @import("std");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const res_mod = @import("../res.zig");
const roster = @import("../formats/roster.zig");
const Id = @import("../kernel/text.zig").Id;
const Tag = ecs.Tag;
const Receipt = @import("../event_data.zig").Receipt;

/// The line every run begins with: how `RunStarted` is worded.
const opening_line = "You wake alone. Cold. Hungry.";

/// Run last in the frame, after every writer of an event it reads. The generators are read for
/// the recipe a collected one ran.
pub fn log(
    res: ecs.Res(.{res_mod.Catalog}),
    res_mut: ecs.ResMut(.{res_mod.Log}),
    generators: ecs.Query(.{comp.Generator}),
    read_run_loaded: ecs.EventReader(events.RunLoadSuccess, .log),
    read_run_started: ecs.EventReader(events.RunStarted, .log),
    read_action_dropped: ecs.EventReader(events.ActionDropped, .log),
    read_roster_reloaded: ecs.EventReader(events.RosterReloaded, .log),
    read_roster_refused: ecs.EventReader(events.RosterRefused, .log),
    read_action_begun: ecs.EventReader(events.ActionBegun, .log),
    read_action_cancelled: ecs.EventReader(events.ActionCancelConfirmed, .log),
    read_generator_collected: ecs.EventReader(events.GeneratorCollected, .log),
    read_food_ran_out: ecs.EventReader(events.FoodRanOut, .log),
    read_condition_changed: ecs.EventReader(events.ConditionChanged, .log),
    read_action_done: ecs.EventReader(events.ActionDone, .log),
    read_good_broke: ecs.EventReader(events.GoodBroke, .log),
    read_died: ecs.EventReader(events.Died, .log),
) void {
    const cat: *const res_mod.Catalog = res.get();
    const feed: *res_mod.Log = res_mut.get();
    // The slot loaded, then the records the roster no longer has.
    while (read_run_loaded.next()) |f| {
        var buf: [64]u8 = undefined;
        feed.push(.normal, std.mem.print(&buf, "Loaded slot {d}.", .{@as(u32, f.slot) + 1}) catch "Loaded.");
        if (f.dropped == 1) feed.push(.warn, "1 record in the save is gone from the roster.");
        if (f.dropped > 1) feed.push(.warn, std.mem.print(&buf, "{d} records in the save are gone from the roster.", .{f.dropped}) catch "Records in the save are gone from the roster.");
    }

    while (read_run_started.next()) |_| feed.push(.dim, opening_line);

    // A roster reload: the work it stopped, then whether it took, naming the file it refused.
    while (read_action_dropped.next()) |_| feed.push(.warn, "The work in progress is gone from the roster.");
    while (read_roster_reloaded.next()) |_| feed.push(.dim, "The roster reloaded from assets/roster/.");
    while (read_roster_refused.next()) |f| {
        const file = f.file orelse {
            feed.push(.danger, "The roster did not load; the old roster stays.");
            continue;
        };
        var buf: [96]u8 = undefined;
        feed.push(.danger, std.mem.print(&buf, "The roster did not load ({s}); the old roster stays.", .{file.path()}) catch
            "The roster did not load; the old roster stays.");
    }

    while (read_action_begun.next()) |f| switch (f.doing) {
        // Labor says what it paid as it begins; what it gathered is said when it finishes. A
        // build begins silently.
        .labor => {
            var buf: [192]u8 = undefined;
            feed.push(.normal, spentText(&buf, f.energy, f.paid));
        },
        .build => {},
    };

    while (read_action_cancelled.next()) |f| {
        var buf: [128]u8 = undefined;
        const lines = f.refund.slice();
        if (raised(cat, f.recipe)) |building| {
            // A build names its building and what came back of it.
            feed.push(.warn, std.mem.print(&buf, "You gave up on the {s}. Salvaged {d:.0} {s}.", .{
                goodName(roster.tag_of(building)),
                f.refund.total(),
                if (lines.len > 0) goodName(lines[0].good) else "units",
            }) catch "You gave up on the build.");
        } else if (lines.len > 0) {
            // Labor says what came back of its item lines.
            feed.push(.warn, std.mem.print(&buf, "You gave up on the work. Salvaged {d:.0} {s}.", .{ f.refund.total(), goodName(lines[0].good) }) catch "You gave up on the work.");
        } else {
            // Labor that paid no item line, or a recipe the roster no longer has (`actions.cancel`).
            feed.push(.warn, "You gave up on the work.");
        }
    }

    while (read_generator_collected.next()) |f| {
        const name = recipeName(generators, cat, f.building, f.slot) orelse "A generator's";
        var buf: [120]u8 = undefined;
        feed.push(.good, std.mem.print(&buf, "{s} cycle collected.", .{name}) catch "A generator's cycle collected.");
    }

    while (read_food_ran_out.next()) |_| feed.push(.warn, "Your food has run out.");

    while (read_condition_changed.next()) |f| {
        // Only a fall is said, whatever took the vigor; climbing back is silent.
        if (f.from == .well and f.to != .well) feed.push(.warn, "You feel weak. Work will yield less.");
        if (f.from != .spent and f.to == .spent) feed.push(.danger, "You are starving.");
    }

    while (read_action_done.next()) |f| switch (f.doing) {
        .labor => {
            var buf: [192]u8 = undefined;
            feed.push(if (landed(f.receipt) == 0) .dim else .normal, gatheredText(&buf, f.receipt));
            // The first unit of a good says what it is for, in the good's own words.
            if (f.first_good) |t| if (copyOf(cat, t)) |copy| feed.push(.good, copy);
        },
        .build => |id| {
            const building = raised(cat, id) orelse {
                feed.push(.good, "You built it.");
                continue;
            };
            const name = goodName(roster.tag_of(building));
            const units: u32 = if (f.receipt.len > 0) @intFromFloat(f.receipt.slice()[0].qty) else 0;
            if (f.owned > units) {
                // A repeat build is stock, not a second effect: count it and say so.
                var buf: [80]u8 = undefined;
                feed.push(.good, std.mem.print(&buf, "Another {s}. You have {d}.", .{ name, f.owned }) catch "You made another.");
            } else {
                // The building by name, then what it does.
                var buf: [@import("../kernel/log.zig").max_len]u8 = undefined;
                feed.push(.good, if (said(building)) |copy|
                    std.mem.print(&buf, "{s} built. {s}", .{ name, copy }) catch copy
                else
                    std.mem.print(&buf, "{s} built.", .{name}) catch "You built it.");
            }
        },
    };

    while (read_good_broke.next()) |f| {
        var buf: [64]u8 = undefined;
        feed.push(.warn, std.mem.print(&buf, "Your {s} broke.", .{goodName(f.good)}) catch "Something of yours broke.");
    }

    while (read_died.next()) |_| feed.push(.danger, "You perished, cold and starved.");
}

/// The name of the recipe at `slot` of generator `building`, or null when the building or the
/// recipe is gone.
fn recipeName(generators: ecs.Query(.{comp.Generator}), cat: *const roster.Catalog, building: ecs.Entity, slot: u8) ?[]const u8 {
    const gen = generators.get(building) orelse return null;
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

// --- the labor lines ---------------------------------------------------------------------

/// A good's name in a sentence: what a receipt's line names, its tag as written (`Wood`).
fn goodName(good: Tag) []const u8 {
    return @tagName(good);
}

/// The line labor writes as it begins: what it paid. "You spent 1.7e 1 Wood." The energy reads
/// to a tenth and each good paid as a whole count (a fraction to a tenth, `0.5 Wood`).
fn spentText(buf: []u8, energy: f32, paid: Receipt) []const u8 {
    var wr = std.Io.Writer.fixed(buf);
    wr.print("You spent {d:.1}e", .{energy}) catch {};
    for (paid.slice()) |l| {
        if (l.qty == @round(l.qty))
            wr.print(" {d:.0} {s}", .{ l.qty, goodName(l.good) }) catch {}
        else
            wr.print(" {d:.1} {s}", .{ l.qty, goodName(l.good) }) catch {};
    }
    wr.writeAll(".") catch {};
    return wr.buffered();
}

/// The line labor writes when it finishes: what landed. "You gathered 3 Berries and 2 Fish."
/// Each amount is rounded the way the HUD displays it, and a rounded-to-zero draw reads as the
/// miss it felt like ("You gathered nothing.").
fn gatheredText(buf: []u8, r: Receipt) []const u8 {
    var wr = std.Io.Writer.fixed(buf);
    wr.writeAll("You gathered ") catch {};

    const n = landed(r);
    if (n == 0) wr.writeAll("nothing") catch {};
    var i: usize = 0;
    for (r.slice()) |d| {
        const amt = @round(d.qty);
        if (amt <= 0) continue;
        if (i > 0) wr.writeAll(if (i + 1 == n) " and " else ", ") catch {};
        wr.print("{d:.0} {s}", .{ amt, goodName(d.good) }) catch {};
        i += 1;
    }
    wr.writeAll(".") catch {};
    return wr.buffered();
}

/// How many of a receipt's lines the labor line names: those that round to a whole unit. None
/// is the miss the line words as "gathered nothing".
fn landed(r: Receipt) usize {
    var n: usize = 0;
    for (r.slice()) |d| if (@round(d.qty) > 0) {
        n += 1;
    };
    return n;
}

// ============================ Tests ==========================================

const testing = std.testing;
const tags = @import("../tags.zig");
const Tone = @import("../kernel/log.zig").Tone;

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
        return self.res.log.get(i).text();
    }
};

test "ActionBegun: labor says what it paid; a build says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    const forage = idOf("forage");
    var paid = Receipt{};
    paid.add(.Wood, 1);
    rig.emit(events.ActionBegun{ .entity = 0, .doing = .{ .labor = forage }, .energy = 4, .paid = paid });
    rig.emit(events.ActionBegun{ .entity = 0, .doing = .{ .build = idOf("make_root_cellar") }, .energy = 2 });
    try rig.run();
    try testing.expectEqual(@as(usize, 1), rig.res.log.count);
    try expectLine(&rig, 0, .normal, "You spent 4.0e 1 Wood.");
    try rig.run(); // each event is worded once
    try testing.expectEqual(@as(usize, 1), rig.res.log.count);
}

fn expectLine(rig: *const Rig, i: usize, tone: Tone, text: []const u8) !void {
    try testing.expectEqualStrings(text, rig.line(i));
    try testing.expectEqual(tone, rig.res.log.get(i).tone);
}

test "the body's events: food ran out, a fall in condition, death; a climb is silent" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.FoodRanOut{ .agent = 0 });
    rig.emit(events.ConditionChanged{ .agent = 0, .from = .well, .to = .spent });
    rig.emit(events.ConditionChanged{ .agent = 0, .from = .spent, .to = .well });
    rig.emit(events.ConditionChanged{ .agent = 0, .from = .weary, .to = .spent });
    rig.emit(events.Died{ .agent = 0 });
    try rig.run();
    try testing.expectEqual(@as(usize, 5), rig.res.log.count);
    try expectLine(&rig, 4, .warn, "Your food has run out.");
    try expectLine(&rig, 3, .warn, "You feel weak. Work will yield less.");
    try expectLine(&rig, 2, .danger, "You are starving.");
    try expectLine(&rig, 1, .danger, "You are starving.");
    try expectLine(&rig, 0, .danger, "You perished, cold and starved.");
}

test "ActionDone: labor's line, a first good's copy, a miss, a first build, a repeat build" {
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
    rig.emit(events.ActionDone{ .entity = 0, .doing = .{ .labor = forage }, .receipt = r });
    rig.emit(events.ActionDone{ .entity = 0, .doing = .{ .labor = forage } });
    rig.emit(events.ActionDone{ .entity = 0, .doing = .{ .labor = idOf("make_leaf_bed") }, .receipt = bed, .first_good = .LeafBed });
    rig.emit(events.ActionDone{ .entity = 0, .doing = .{ .labor = idOf("make_spear") }, .receipt = spear, .first_good = .Spear }); // no copy
    rig.emit(events.ActionDone{ .entity = 0, .doing = .{ .build = idOf("make_root_cellar") }, .receipt = cellar, .owned = 1 });
    rig.emit(events.ActionDone{ .entity = 0, .doing = .{ .build = idOf("make_wire_snares") }, .receipt = snares, .owned = 2 });
    try rig.run();
    try testing.expectEqual(@as(usize, 7), rig.res.log.count);
    try expectLine(&rig, 6, .normal, "You gathered 3 Berries and 2 Fish.");
    try expectLine(&rig, 5, .dim, "You gathered nothing.");
    try expectLine(&rig, 4, .normal, "You gathered 1 LeafBed.");
    try expectLine(&rig, 3, .good, roster.find_good(cat, tags.LeafBed).?.copy.?);
    try expectLine(&rig, 2, .normal, "You gathered 1 Spear.");
    var buf: [256]u8 = undefined;
    try expectLine(&rig, 1, .good, try std.fmt.bufPrint(&buf, "RootCellar built. {s}", .{roster.find_good(cat, tags.RootCellar).?.copy.?}));
    try expectLine(&rig, 0, .good, "Another WireSnares. You have 2.");
}

test "work whose recipe the roster no longer has is still worded" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.ActionCancelConfirmed{ .entity = 0, .recipe = idOf("make_nothing") });
    rig.emit(events.ActionDone{ .entity = 0, .doing = .{ .build = idOf("make_nothing") }, .owned = 1 });
    try rig.run();
    try testing.expectEqual(@as(usize, 2), rig.res.log.count);
    try expectLine(&rig, 1, .warn, "You gave up on the work.");
    try expectLine(&rig, 0, .good, "You built it.");
}

test "cancelled work names its salvage, a build its building; a collected cycle names its recipe" {
    var rig = try Rig.init();
    defer rig.deinit();
    var refund = Receipt{};
    refund.add(.Wood, 5);
    var corn = Receipt{};
    corn.add(.Corn, 1);
    rig.emit(events.ActionCancelConfirmed{ .entity = 0, .recipe = idOf("make_wire_snares"), .refund = refund });
    rig.emit(events.ActionCancelConfirmed{ .entity = 0, .recipe = idOf("make_wire_snares") });
    rig.emit(events.ActionCancelConfirmed{ .entity = 0, .recipe = idOf("forage") });
    rig.emit(events.ActionCancelConfirmed{ .entity = 0, .recipe = idOf("make_flour"), .refund = corn });
    var w = try ecs.World.init(std.testing.allocator);
    defer w.deinit();
    const bed = w.spawn(.{ comp.Owner{ .holder = 0, .amount = 1 }, comp.Generator{ .v = &.{"tend_garden"} } });
    rig.emit(events.GeneratorCollected{ .agent = 0, .building = bed, .slot = 0 });
    rig.emit(events.GeneratorCollected{ .agent = 0, .building = bed + 1, .slot = 0 }); // gone
    ecs.run(&w, &rig.res, log);
    try testing.expectEqual(@as(usize, 6), rig.res.log.count);
    try expectLine(&rig, 5, .warn, "You gave up on the WireSnares. Salvaged 5 Wood.");
    try expectLine(&rig, 4, .warn, "You gave up on the WireSnares. Salvaged 0 units.");
    try expectLine(&rig, 3, .warn, "You gave up on the work.");
    try expectLine(&rig, 2, .warn, "You gave up on the work. Salvaged 1 Corn.");
    try expectLine(&rig, 1, .good, "Tend garden cycle collected.");
    try expectLine(&rig, 0, .good, "A generator's cycle collected.");
}

test "a failed save or load says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.RunSaveFailure{ .slot = 0, .why = .write_failed });
    rig.emit(events.RunLoadFailure{ .slot = 1 });
    try rig.run();
    try testing.expectEqual(@as(usize, 0), rig.res.log.count);
}

test "a broken good; GoodsChanged says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.GoodBroke{ .agent = 0, .good = .Sandals });
    rig.emit(events.GoodsChanged{ .agent = 0 });
    try rig.run();
    try testing.expectEqual(@as(usize, 1), rig.res.log.count);
    try expectLine(&rig, 0, .warn, "Your Sandals broke.");
}

test "RunLoadSuccess: the slot, then the records the roster no longer has; RunSaveSuccess says nothing" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.RunSaveSuccess{ .slot = 0 });
    rig.emit(events.RunLoadSuccess{ .slot = 0, .dropped = 0 });
    rig.emit(events.RunLoadSuccess{ .slot = 1, .dropped = 1 });
    rig.emit(events.RunLoadSuccess{ .slot = 2, .dropped = 3 });
    try rig.run();
    try testing.expectEqual(@as(usize, 5), rig.res.log.count);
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
    try testing.expectEqual(@as(usize, 1), rig.res.log.count);
    try expectLine(&rig, 0, .dim, "You wake alone. Cold. Hungry.");
}

test "a roster reload: the work it stopped, that it took, the file it refused, or none when memory ran out" {
    var rig = try Rig.init();
    defer rig.deinit();
    rig.emit(events.RosterRefused{ .file = .recipes });
    rig.emit(events.RosterRefused{ .file = null });
    rig.emit(events.RosterReloaded{});
    rig.emit(events.ActionDropped{ .entity = 0, .doing = .{ .labor = idOf("forage") } });
    try rig.run();
    try testing.expectEqual(@as(usize, 4), rig.res.log.count);
    try expectLine(&rig, 3, .warn, "The work in progress is gone from the roster.");
    try expectLine(&rig, 2, .dim, "The roster reloaded from assets/roster/.");
    try expectLine(&rig, 1, .danger, "The roster did not load (assets/roster/recipes.zon); the old roster stays.");
    try expectLine(&rig, 0, .danger, "The roster did not load; the old roster stays.");
}

test "labor's begin line names what it paid, a fraction to a tenth" {
    var buf: [192]u8 = undefined;
    var paid = Receipt{};
    paid.add(.Wood, 1);
    try testing.expectEqualStrings("You spent 1.7e 1 Wood.", spentText(&buf, 1.7, paid));
    paid.add(.Rope, 0.5);
    try testing.expectEqualStrings("You spent 4.0e 1 Wood 0.5 Rope.", spentText(&buf, 4, paid));
    try testing.expectEqualStrings("You spent 1.7e.", spentText(&buf, 1.7, .{}));
}

test "labor's finish line names what landed, in line order, and a miss as nothing" {
    var buf: [192]u8 = undefined;
    var r = Receipt{};
    r.add(.Berries, 2.6);
    r.add(.Fish, 0.2); // rounds to nothing
    try testing.expectEqualStrings("You gathered 3 Berries.", gatheredText(&buf, r));
    r.lines[1].qty = 1.5;
    try testing.expectEqualStrings("You gathered 3 Berries and 2 Fish.", gatheredText(&buf, r));
    try testing.expectEqual(@as(usize, 2), landed(r));
    r.add(.Flax, 4);
    try testing.expectEqualStrings("You gathered 3 Berries, 2 Fish and 4 Flax.", gatheredText(&buf, r));
    r.len = 0;
    try testing.expectEqualStrings("You gathered nothing.", gatheredText(&buf, r));
    try testing.expectEqual(@as(usize, 0), landed(r));
}
