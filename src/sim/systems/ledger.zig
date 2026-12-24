//! `ledger` — where a record's amounts move an agent's holdings.
//!
//! Everything an agent holds is a good, one entity per good per holder (`queries/holdings.zig`). A
//! payment spends in place, on the `Owner.amount` of the goods it takes: an item line from its
//! good first, then a stockpile (`food` …) across the goods that count toward it, soonest-spoiling
//! first and then the most per unit (`pay`). What comes in lands on the good's entity or spawns it
//! (`systems/stacks.zig`'s `put`): a recipe's output (`draw`) and a cancelled build's goods
//! (`refund`). What a path checks first is read in `queries/ledger.zig`.

const std = @import("std");
const comp = @import("../components.zig");
const dist = @import("../kernel/dist.zig");
const text = @import("../kernel/text.zig");
const roster = @import("../formats/roster.zig");
const stacks_sys = @import("./stacks.zig");
const holdings = @import("../queries/holdings.zig");
const ledger = @import("../queries/ledger.zig");
const ecs = @import("../ecs.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Catalog = roster.Catalog;
const Tag = ecs.Tag;
const Receipt = @FieldType(@import("../events.zig").ActionDone, "receipt");

/// Pay `cost` at `scale` from what agent `e` holds, in place, and return the goods it took: each
/// item line first, so a stockpile cannot spend a good a line names, then each stockpile
/// (`spend`). The energy is the body's, paid by the caller, and the hours the clock's. The caller
/// has checked `ledger.affords`. A line naming no good of the catalog is passed over.
pub fn pay(w: *World, e: Entity, cat: *const Catalog, cost: *const roster.Cost, scale: f32) Receipt {
    var r = Receipt{};
    for (cost.items) |it| {
        const g = roster.find_good_named(cat, it.name) orelse continue;
        const t = roster.tag_of(g);
        const ge = holdings.find(w, e, t) orelse continue;
        const owner = w.get(ge, comp.Owner).?;
        const take = @min(owner.amount, it.n * scale);
        owner.amount -= take;
        r.add(t, take);
    }
    inline for (@typeInfo(roster.Cost).@"struct".field_names) |field| {
        if (comptime (@FieldType(roster.Cost, field) != f32 or std.mem.eql(u8, field, "energy") or std.mem.eql(u8, field, "hours"))) continue;
        const n = @field(cost, field);
        if (n > 0) spend(w, e, cat, @field(comp, text.pascal(field)), n * scale, &r);
    }
    return r;
}

/// Spend `amount` of the stockpile `C` counts (`comp.Food` for food) across the goods `e` holds
/// that carry it, in place: soonest-spoiling first (the highest `Decay`, one that does not decay
/// last), then the most per unit. Each good it takes is a line of `r`. It stops when nothing that
/// counts is left.
fn spend(w: *World, e: Entity, cat: *const Catalog, comptime C: type, amount: f32, r: *Receipt) void {
    var left = amount;
    while (left > 0) {
        var best: ?struct { owner: *comp.Owner, per: f32, decay: f32, good: Tag } = null;
        for (cat.goods) |*g| {
            if (g.component(C) == null) continue;
            const t = roster.tag_of(g);
            const ge = holdings.find(w, e, t) orelse continue;
            const owner = w.get(ge, comp.Owner).?;
            const per = (w.get(ge, C) orelse continue).v;
            if (owner.amount <= 0 or per <= 0) continue;
            const decay = if (w.get(ge, comp.Decay)) |d| d.v else 0;
            if (best) |b| if (decay < b.decay or (decay == b.decay and per <= b.per)) continue;
            best = .{ .owner = owner, .per = per, .decay = decay, .good = t };
        }
        const b = best orelse return;
        if (b.owner.amount * b.per >= left) {
            const units = left / b.per;
            b.owner.amount -= units;
            r.add(b.good, units);
            return;
        }
        r.add(b.good, b.owner.amount);
        left -= b.owner.amount * b.per;
        b.owner.amount = 0;
    }
}

/// Give back the goods of `cost`'s item lines at `scale` — a cancelled build's salvage — and
/// return them. Its stockpiles are not given back: the goods that paid them were the payment's
/// choice, and nothing keeps which.
pub fn refund(w: *World, e: Entity, cat: *const Catalog, cost: *const roster.Cost, scale: f32) Receipt {
    const r = ledger.receiptOf(cat, cost, scale);
    for (r.slice()) |d| stacks_sys.put(w, cat, e, d.good, d.qty);
    return r;
}

/// Draw every good of `out`, each draw's scale moved by `yield`, at `quality` and `scale`, and
/// deposit what comes up. Returns what landed, in line order, so the caller can write the
/// receipt. A line naming no good of the catalog is passed over.
pub fn draw(w: *World, e: Entity, cat: *const Catalog, out: *const roster.Output, yield: f32, rng: std.Random, quality: f32, scale: f32) Receipt {
    var r = Receipt{};
    for (out.items) |it| {
        const g = roster.find_good_named(cat, it.name) orelse continue;
        const t = roster.tag_of(g);
        const n = quality * dist.sample(it.draw.scaledBy(yield), rng) * scale;
        stacks_sys.put(w, cat, e, t, n);
        r.add(t, n);
    }
    return r;
}

// ============================ Tests =====================================================

const testing = std.testing;

/// A catalog of four goods: berries spoil fastest, fish slower, corn not at all, all food; wood is
/// materials.
fn foods() !Catalog {
    var cat = Catalog.init(testing.allocator);
    errdefer cat.deinit();
    try cat.load_goods(
        \\.{
        \\    .{ .name = "Berries", .attr = .{ .good = true, .food = 0.2, .decay = 0.5 }, .effects = null, .copy = null },
        \\    .{ .name = "Fish", .attr = .{ .good = true, .food = 1.0, .decay = 0.3 }, .effects = null, .copy = null },
        \\    .{ .name = "Corn", .attr = .{ .good = true, .food = 0.5 }, .effects = null, .copy = null },
        \\    .{ .name = "Wood", .attr = .{ .good = true, .biomass = 1.0 }, .effects = null, .copy = null },
        \\    .{ .name = "Plank", .attr = .{ .good = true, .biomass = 2.0 }, .effects = null, .copy = null },
        \\}
    , null);
    return cat;
}

fn give(w: *World, cat: *const Catalog, e: Entity, good: Tag, n: f32) void {
    stacks_sys.put(w, cat, e, good, n);
}

test "a stockpile is paid across its goods, soonest-spoiling first, then the most per unit, and the receipt names them" {
    var cat = try foods();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = w.spawn(.{comp.Holdings{}});
    give(&w, &cat, e, .Berries, 10); // 2 food
    give(&w, &cat, e, .Fish, 3); // 3 food
    give(&w, &cat, e, .Corn, 4); // 2 food
    try testing.expectApproxEqAbs(@as(f32, 7), holdings.total(&w, e, comp.Food), 1e-5);
    try testing.expect(!ledger.short(&w, e, &cat, &.{ .food = 7 }, 1)); // spent to exactly zero
    try testing.expect(ledger.short(&w, e, &cat, &.{ .food = 7.5 }, 1));

    const r = pay(&w, e, &cat, &.{ .food = 4, .energy = 9, .hours = 3 }, 1); // energy and hours are not the ledger's
    try testing.expectEqual(@as(usize, 2), r.slice().len);
    try testing.expectEqual(Tag.Berries, r.slice()[0].good);
    try testing.expectApproxEqAbs(@as(f32, 10), r.slice()[0].qty, 1e-5); // all of them first
    try testing.expectEqual(Tag.Fish, r.slice()[1].good);
    try testing.expectApproxEqAbs(@as(f32, 2), r.slice()[1].qty, 1e-5); // then two fish
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Berries)); // kept, at zero
    try testing.expectApproxEqAbs(@as(f32, 1), holdings.amount(&w, e, .Fish), 1e-5);
    try testing.expectEqual(@as(f32, 4), holdings.amount(&w, e, .Corn)); // never spoils: last
    try testing.expectApproxEqAbs(@as(f32, 3), holdings.total(&w, e, comp.Food), 1e-5);
}

test "an equal spoil is paid from the most per unit first; a stockpile at scale" {
    var cat = try foods();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = w.spawn(.{comp.Holdings{}});
    give(&w, &cat, e, .Wood, 3); // 3 materials
    give(&w, &cat, e, .Plank, 2); // 4 materials
    const r = pay(&w, e, &cat, &.{ .biomass = 6 }, 0.5); // 3 materials
    try testing.expectEqual(@as(usize, 1), r.slice().len);
    try testing.expectEqual(Tag.Plank, r.slice()[0].good);
    try testing.expectApproxEqAbs(@as(f32, 1.5), r.slice()[0].qty, 1e-5);
    try testing.expectEqual(@as(f32, 3), holdings.amount(&w, e, .Wood));
}

test "a cost's goods are short, paid and refunded, and a yield deposits them" {
    var cat = try foods();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const e = w.spawn(.{comp.Holdings{}});
    give(&w, &cat, e, .Wood, 4);
    const cost = roster.Cost{ .biomass = 1, .items = &.{.{ .name = "Plank", .n = 2 }} };
    try testing.expectEqual(Tag.Plank, ledger.shortGood(&w, e, &cat, &cost, 1).?);
    try testing.expect(!ledger.affords(&w, e, &cat, &cost, 1));
    const out = roster.Output{ .items = &.{.{ .name = "Plank", .draw = .{ .fixed = 3 } }} };
    const landed = draw(&w, e, &cat, &out, 1, prng.random(), 1, 1);
    try testing.expect(ledger.hasGood(&landed));
    try testing.expectEqual(Tag.Plank, landed.slice()[0].good);
    try testing.expect(ledger.affords(&w, e, &cat, &cost, 1));
    // Four planks' worth of materials are the two planks the line takes: not enough left over.
    try testing.expect(ledger.short(&w, e, &cat, &.{ .biomass = 7.5, .items = &.{.{ .name = "Plank", .n = 2 }} }, 1));
    const paid = pay(&w, e, &cat, &cost, 1);
    try testing.expectEqual(Tag.Plank, paid.slice()[0].good); // the item line first
    try testing.expectApproxEqAbs(@as(f32, 2), paid.slice()[0].qty, 1e-5);
    try testing.expectEqual(Tag.Plank, paid.slice()[1].good); // then the material, the most per unit
    try testing.expectApproxEqAbs(@as(f32, 0.5), paid.slice()[1].qty, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), holdings.amount(&w, e, .Plank), 1e-5);
    const back = refund(&w, e, &cat, &cost, 0.5);
    try testing.expectEqual(@as(usize, 1), back.slice().len); // the goods only
    try testing.expectApproxEqAbs(@as(f32, 1.5), holdings.amount(&w, e, .Plank), 1e-5);
}

test "draw samples each good at quality, yield and scale and reports what landed" {
    var cat = try foods();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    var prng = std.Random.DefaultPrng.init(5);
    const e = w.spawn(.{comp.Holdings{}});
    const out = roster.Output{ .items = &.{ .{ .name = "Berries", .draw = .{ .fixed = 4 } }, .{ .name = "Wood", .draw = .{ .uniform = 2 } } } };
    const r = draw(&w, e, &cat, &out, 1.5, prng.random(), 0.5, 1);
    try testing.expectEqual(@as(usize, 2), r.slice().len);
    try testing.expectEqual(Tag.Berries, r.slice()[0].good);
    try testing.expectEqual(@as(f32, 3), r.slice()[0].qty); // 4 × 1.5 yield × 0.5 quality
    try testing.expectEqual(@as(f32, 3), holdings.amount(&w, e, .Berries));
    try testing.expectEqual(Tag.Wood, r.slice()[1].good);
}
