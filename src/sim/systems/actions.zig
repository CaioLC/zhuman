//! Actions: an agent's work

const std = @import("std");
const testing = std.testing;

const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const world = @import("../ecs.zig");
const World = world.World;
const Entity = world.Entity;
const Query = world.Query;
const QueryMut = world.QueryMut;
const Res = world.Res;
const ResMut = world.ResMut;
const Maybe = world.Maybe;
const With = world.With;
const Without = world.Without;
const Tag = world.Tag;
const events = @import("../events.zig");
const roster = @import("../formats/roster.zig");
const dist = @import("../kernel/dist.zig");
const text = @import("../kernel/text.zig");
const Id = text.Id;
const actions = @import("../queries/actions.zig");
const capital = @import("../queries/capital.zig");
const effects = @import("../queries/effects.zig");
const holdings = @import("../queries/holdings.zig");
const res_mod = @import("../res.zig");
const Resources = res_mod.Resources;
const hours_to_secs = @import("../kernel/time.zig").hours_to_secs;

const Receipt = @import("../event_data.zig").Receipt;

/// Share of cancelled work's item lines that comes back, labor's or a build's (`cancel`). Flat,
/// not prorated by how far the work got: the cost is paid in full at the begin and nothing
/// draws it down over time, so a time-proportional refund would imply a consumption schedule
/// the sim doesn't run. What it means is salvage. The stockpiles, the energy and the hours are
/// gone: which goods paid a stockpile was the payment's choice, and nothing keeps which.
const cancel_refund: f32 = 0.5;

/// Begin the work each `ActionBegin` names: labor, or a build when the recipe raises a building
/// (`roster.raises`). It needs an agent with a body and no work in progress, a recipe the roster
/// has that no generator runs, every gate passing, and the price at the run's difficulty payable:
/// the energy strictly short of the body's vigor, the rest out of the goods held. Otherwise it
/// writes `ActionError` and changes nothing. `ActionBegun` is the player's.
pub fn begin(
    w: *World,
    q: QueryMut(.{ comp.Vigor, Maybe(tag.Player), With(comp.Holdings), Without(comp.Busy) }),
    res: Res(.{ res_mod.Catalog, res_mod.Time, res_mod.Settings }),
    read_action_begin: world.EventReader(events.ActionBegin, .actions),
    write_action_begun: world.EventWriter(events.ActionBegun),
    write_action_err: world.EventWriter(events.ActionError),
    write_goods_changed: world.EventWriter(events.GoodsChanged),
) void {
    const cat: *const res_mod.Catalog, const time: *const res_mod.Time, const settings: *const res_mod.Settings = res.get();
    while (read_action_begin.next()) |it| {
        const e = it.entity;
        const vigor: *comp.Vigor, const player: ?*tag.Player = q.get(e) orelse {
            _ = write_action_err.push(.{ .entity = e, .recipe = it.recipe });
            continue;
        };
        const r = roster.find_recipe(cat, it.recipe.slice()) orelse {
            _ = write_action_err.push(.{ .entity = e, .recipe = it.recipe });
            continue;
        };
        // A build is priced in whole units (`effects.price`), as the BUILD row shows it.
        const build = roster.raises(cat, r) != null;
        const price = if (build) effects.price(r, settings.difficulty) else effects.terms(r, settings.difficulty).cost;
        const doing: comp.Busy.Doing = if (build) .{ .build = it.recipe } else .{ .labor = it.recipe };
        if (roster.generator_of(cat, r.id) != null or !gatesPass(w, e, cat, r) or
            price.energy >= vigor.v or !holdings.affords(w, e, cat, &price, 1))
        {
            _ = write_action_err.push(.{ .entity = e, .recipe = it.recipe });
            continue;
        }

        // Pay: the energy out of vigor, the stockpiles and item lines out of the goods held.
        vigor.v -= price.energy;
        const paid = pay(w, e, cat, &price, 1);
        if (paid.hasGood()) _ = write_goods_changed.push(.{ .agent = e });

        // Start the work; its yield is deposited when `resolve_busy` finishes it, the recipe's
        // hours later.
        const total = hours_to_secs(price.hours, time.secs_per_day);
        w.add(e, comp.Busy{ .doing = doing, .total = total, .remaining = total });
        if (player != null) {
            _ = write_action_begun.push(.{
                .entity = e,
                .doing = doing,
                .energy = price.energy,
                .paid = paid,
            });
        }
    }
}

/// Whether every gate of `r` passes on what agent `e` holds; a recipe with no gate always does.
fn gatesPass(w: *const World, e: Entity, cat: *const roster.Catalog, r: *const roster.Recipe) bool {
    const gates = r.gates orelse return true;
    const h = holdings.tally(w, e) orelse return false;
    return effects.gatesMet(cat, &h, &gates);
}

/// Pay `cost` at `scale` from what agent `e` holds, in place, and return the goods it took: each
/// item line first, so a stockpile cannot spend a good a line names, then each stockpile
/// (`spend`). The energy is the body's, paid by `begin`, and the hours the clock's. `begin` has
/// checked `holdings.affords`. A line naming no good of the catalog is passed over.
fn pay(w: *World, e: Entity, cat: *const roster.Catalog, cost: *const roster.Cost, scale: f32) Receipt {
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
fn spend(w: *World, e: Entity, cat: *const roster.Catalog, comptime C: type, amount: f32, r: *Receipt) void {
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

/// Give up the work in progress of each `ActionCancelRequest`'s agent, labor or a build: free the
/// body, deposit `cancel_refund` of the item lines of the recipe's cost at the run's
/// difficulty now (a verb's terms, a build's price), and write `ActionCancelConfirmed` with what
/// comes back. No stockpile comes back, since which goods paid it was the payment's choice, and
/// the energy and every hour already spent are gone: this is an exit, not an undo. The refund is
/// flat rather than prorated because the cost is charged in full at the begin and nothing draws
/// it down over time. A recipe the roster no longer has salvages nothing, and an idle body is
/// passed over.
pub fn cancel(
    w: *World,
    q: Query(.{comp.Busy}),
    res: Res(.{ res_mod.Catalog, res_mod.Settings }),
    read_action_cancel: world.EventReader(events.ActionCancelRequest, .actions),
    write_action_cancelled: world.EventWriter(events.ActionCancelConfirmed),
    write_deposit: world.EventWriter(events.Deposit),
    write_goods_changed: world.EventWriter(events.GoodsChanged),
) void {
    const cat: *const res_mod.Catalog, const settings: *const res_mod.Settings = res.get();
    while (read_action_cancel.next()) |it| {
        const e = it.entity;
        const doing = (q.get(e) orelse continue).doing;
        const id = switch (doing) {
            inline else => |r| r,
        };
        const refund = if (roster.find_recipe(cat, id.slice())) |r| blk: {
            const cost = switch (doing) {
                .labor => effects.terms(r, settings.difficulty).cost,
                .build => effects.price(r, settings.difficulty),
            };
            break :blk receiptOf(cat, &cost, cancel_refund);
        } else Receipt{};
        w.remove(e, comp.Busy);
        for (refund.slice()) |line| _ = write_deposit.push(.{ .holder = e, .good = line.good, .amount = line.qty });
        if (refund.hasGood()) _ = write_goods_changed.push(.{ .agent = e });
        _ = write_action_cancelled.push(.{ .entity = e, .recipe = id, .refund = refund });
    }
}

/// `cost`'s item lines at `scale` as a receipt, in line order: what `cancel` salvages. Its
/// stockpiles are no line of it, since which goods paid one was `pay`'s choice.
fn receiptOf(cat: *const roster.Catalog, cost: *const roster.Cost, scale: f32) Receipt {
    var r = Receipt{};
    for (cost.items) |it| {
        const g = roster.find_good_named(cat, it.name) orelse continue;
        r.add(roster.tag_of(g), it.n * scale);
    }
    return r;
}

/// Work off every work in progress, at the pace the body's eating keeps (`Metabolism.pace`: the hours
/// a job is authored at are its hours at the normal ration, and a body with no metabolism works
/// at that pace), and finish the ones whose time is up: drop the `Busy`, deposit what the work
/// yields and write `ActionDone` with the receipt. A good on its way is a `GoodsChanged`.
///
/// Labor draws each good of its output at the run's difficulty (the spread *is* the risk: no
/// separate success roll), and names the first good the agent held none of. A build deposits one
/// unit of the building its recipe raises and says how many the agent then owns. Work whose
/// recipe is gone (a roster reload dropped it), labor the agent no longer holds the verb of, and
/// a build whose recipe raises nothing finish as nothing: no deposit and no event.
///
/// Collect-then-apply: finishing removes from the storage this query walks. Runs after
/// `vigor` (the body pays its keep while working) and before `mark_dead`.
pub fn resolve_busy(
    w: *World,
    q: QueryMut(.{ Entity, comp.Busy, Maybe(comp.Metabolism) }),
    res: Res(.{ res_mod.Catalog, res_mod.Time, res_mod.Settings }),
    res_mut: ResMut(.{res_mod.Random}),
    write_action_done: world.EventWriter(events.ActionDone),
    write_deposit: world.EventWriter(events.Deposit),
    write_goods_changed: world.EventWriter(events.GoodsChanged),
) void {
    const cat: *const res_mod.Catalog, const time: *const res_mod.Time, const settings: *const res_mod.Settings = res.get();
    const chance: *res_mod.Random = res_mut.get();
    var done: [world.MAX_ENTITIES]Entity = undefined;
    var n: usize = 0;
    var it = q.iter();
    while (it.next()) |entry| {
        const e: Entity, const b: *comp.Busy, const met: ?*comp.Metabolism = entry;
        const pace = if (met) |m| comp.Metabolism.pace(m.rate, holdings.total(w, e, comp.Food) > 0) else 1;
        b.remaining -= time.dt * pace;
        if (b.remaining <= 0) {
            done[n] = e;
            n += 1;
        }
    }
    for (done[0..n]) |e| {
        const doing = w.get(e, comp.Busy).?.doing; // copied out before the slot goes
        w.remove(e, comp.Busy);
        const id = switch (doing) {
            inline else => |named| named,
        };
        const r = roster.find_recipe(cat, id.slice()) orelse continue;
        switch (doing) {
            .labor => {
                const v = actions.verbOf(w, e, cat, r, settings.difficulty) orelse continue;
                var receipt = Receipt{};
                var first_good: ?Tag = null;
                for (v.output.items) |line| {
                    const g = roster.find_good_named(cat, line.name) orelse continue;
                    const t = roster.tag_of(g);
                    const amount = dist.sample(line.draw.scaledBy(v.yield), chance.random());
                    receipt.add(t, amount);
                    if (amount <= 0) continue;
                    if (first_good == null and holdings.amount(w, e, t) == 0) first_good = t;
                    _ = write_deposit.push(.{ .holder = e, .good = t, .amount = amount });
                }
                if (receipt.hasGood()) _ = write_goods_changed.push(.{ .agent = e });
                _ = write_action_done.push(.{ .entity = e, .doing = doing, .receipt = receipt, .first_good = first_good });
            },
            .build => {
                const t = roster.tag_of(roster.raises(cat, r) orelse continue);
                var receipt = Receipt{};
                receipt.add(t, 1);
                _ = write_deposit.push(.{ .holder = e, .good = t, .amount = 1 });
                _ = write_action_done.push(.{
                    .entity = e,
                    .doing = doing,
                    .receipt = receipt,
                    .owned = capital.buildingCount(w, e, t) + 1, // the unit on its way among them
                });
                _ = write_goods_changed.push(.{ .agent = e });
            },
        }
    }
}

// ============================ Tests ==========================================

/// The one live event of `T`, or null when there is none.
fn only(res: *Resources, comptime T: type) ?T {
    var cursor: u64 = 0;
    const r = res.events.readerAt(T, &cursor);
    const first = r.next() orelse return null;
    std.debug.assert(r.next() == null);
    return first;
}

/// The last live event of `T`, or null when there is none.
fn last(res: *Resources, comptime T: type) ?T {
    var cursor: u64 = 0;
    const r = res.events.readerAt(T, &cursor);
    var out: ?T = null;
    while (r.next()) |ev| out = ev;
    return out;
}

/// How much of the good tagged `good` the live `Deposit`s bring `holder`.
fn deposited(res: *Resources, holder: Entity, good: Tag) f32 {
    var cursor: u64 = 0;
    const r = res.events.readerAt(events.Deposit, &cursor);
    var sum: f32 = 0;
    while (r.next()) |d| {
        if (d.holder == holder and d.good == good) sum += d.amount;
    }
    return sum;
}

/// The simulation's resources with the shipped catalog. The prng is seeded fixed so a test's
/// draws are reproducible. The caller deinits the catalog.
fn test_res() !Resources {
    return .{
        .random = .{ .prng = std.Random.DefaultPrng.init(42) },
        .catalog = try roster.load(testing.allocator, roster.shipped, null),
    };
}

/// The player, with `vigor` and `materials` of wood; Forage, which has no gate, is its.
fn spawn_agent(w: *World, res: *Resources, vigor: f32, materials: f32) Entity {
    const e = w.spawn(.{ comp.Vigor{ .v = vigor, .max = @max(vigor, 10) }, comp.Holdings{}, tag.Player{} });
    if (materials > 0) _ = roster.spawn_good(w, &res.catalog, tag.Wood, e, materials);
    return e;
}

/// Write `ActionBegin` for agent `e` and recipe `id`, and run the handler.
fn beginAs(w: *World, res: *Resources, e: Entity, id: []const u8) void {
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of(id).? });
    world.run(w, res, begin);
}

/// Write `ActionCancelRequest` for agent `e`, and run the handler.
fn cancelAs(w: *World, res: *Resources, e: Entity) void {
    _ = res.events.writer(events.ActionCancelRequest).push(.{ .entity = e });
    world.run(w, res, cancel);
}

/// Let every work in progress run out: one tick longer than any job.
fn workOff(w: *World, res: *Resources) void {
    res.time.dt = res.time.secs_per_day * 1000;
    world.run(w, res, resolve_busy);
}

test "begin pays upfront and starts the work; done, its yield is deposited and ActionDone says what" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    // 0 materials on purpose: a zero-input action must act at stock 0.
    const e = spawn_agent(&w, &res, 10, 0);

    beginAs(&w, &res, e, "forage");

    // Paid and busy — but nothing delivered yet.
    try testing.expectApproxEqAbs(@as(f32, 8.3), w.get(e, comp.Vigor).?.v, 1e-5); // 10 − 1.7 energy
    const b = w.get(e, comp.Busy).?;
    try testing.expect(b.isLabor("forage"));
    try testing.expectEqual(hours_to_secs(4, res.time.secs_per_day), b.total); // Forage's 4h
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Deposit)); // no deposit
    const begun = only(&res, events.ActionBegun).?;
    try testing.expectApproxEqAbs(@as(f32, 1.7), begun.energy, 1e-5);

    // A second begin while busy must refuse, leaving no trace.
    beginAs(&w, &res, e, "forage");
    try testing.expect(only(&res, events.ActionError) != null);
    try testing.expectApproxEqAbs(@as(f32, 8.3), w.get(e, comp.Vigor).?.v, 1e-5); // unpaid

    // Done: the body is free, and each good of the receipt is on its way to the holder.
    workOff(&w, &res);
    try testing.expect(!w.has(e, comp.Busy));
    const done = only(&res, events.ActionDone).?;
    try testing.expect(done.doing.labor.is("forage"));
    try testing.expect(done.receipt.slice().len > 0);
    for (done.receipt.slice()) |line| try testing.expectEqual(line.qty, deposited(&res, e, line.good));
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Berries)); // `holdings` lands it next tick
}

test "resolve_busy works a job off and finishes it exactly once, at completion" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    res.time.dt = hours_to_secs(2, res.time.secs_per_day); // 2h per tick
    const total = hours_to_secs(4, res.time.secs_per_day); // 4h of work
    const e = w.spawn(.{
        comp.Vigor{ .v = 10, .max = 10 },
        comp.Holdings{},
        comp.Busy{ .doing = .{ .labor = Id.of("forage").? }, .total = total, .remaining = total },
    });

    world.run(&w, &res, resolve_busy); // 2h in — still working
    try testing.expect(w.has(e, comp.Busy));
    try testing.expectEqual(@as(usize, 0), res.events.len(events.ActionDone));

    world.run(&w, &res, resolve_busy); // 4h — done: the receipt, and the Busy gone
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectEqual(@as(usize, 1), res.events.len(events.ActionDone));

    world.run(&w, &res, resolve_busy); // idle tick — nothing to finish
    try testing.expectEqual(@as(usize, 1), res.events.len(events.ActionDone));
}

test "resolve_busy works a job off at the pace the body's ration keeps" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = Resources{ .catalog = roster.Catalog.init(std.testing.allocator) };
    defer res.catalog.deinit();
    try res.catalog.load_goods(
        \\.{ .{ .name = "Corn", .attr = .{ .good = true, .food = 1.0 }, .effects = null, .copy = null } }
    , null);
    const total: f32 = 100;
    res.time.dt = total / 2; // half the job at the normal pace
    const job = comp.Busy{ .doing = .{ .labor = Id.of("forage").? }, .total = total, .remaining = total };
    const normal = w.spawn(.{ job, comp.Metabolism{ .rate = 1.0 } });
    const meager = w.spawn(.{ job, comp.Metabolism{ .rate = comp.Metabolism.rate_min } });
    const feast = w.spawn(.{ job, comp.Metabolism{ .rate = 2.0 } });
    for ([_]Entity{ normal, meager, feast }) |fed| _ = roster.spawn_good(&w, &res.catalog, tag.Corn, fed, 50);
    const unfed = w.spawn(.{ job, comp.Metabolism{ .rate = 2.0 } });
    const bodiless = w.spawn(.{job}); // no metabolism: the normal pace

    world.run(&w, &res, resolve_busy);
    const left = struct {
        fn of(wld: *World, e: Entity) f32 {
            return wld.get(e, comp.Busy).?.remaining;
        }
    }.of;
    try testing.expectApproxEqAbs(total / 2, left(&w, normal), 1e-3);
    try testing.expectApproxEqAbs(total / 2, left(&w, bodiless), 1e-3);
    const slowest = comp.Metabolism.pace(comp.Metabolism.rate_min, true);
    try testing.expectApproxEqAbs(total - total / 2 * slowest, left(&w, meager), 1e-3);
    try testing.expectEqual(left(&w, meager), left(&w, unfed)); // a feast with nothing to eat is the slowest pace
    try testing.expect(left(&w, feast) < left(&w, normal) and left(&w, normal) < left(&w, meager));
}

test "quote: not held, then short, ready, energy, busy" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, &res, 10, 0);
    const fish = roster.find_recipe(cat, "go_fish").?;
    try testing.expect(actions.quote(&w, e, cat, .temperate, fish) == null); // no rod
    _ = roster.spawn_good(&w, cat, tag.FishingRod, e, 1);
    const q = actions.quote(&w, e, cat, .temperate, fish).?;
    try testing.expectEqual(actions.Standing.short, q.standing); // the bait

    _ = roster.spawn_good(&w, cat, tag.Wood, e, 0.2); // exactly the bait — spendable to 0
    try testing.expect(actions.quote(&w, e, cat, .temperate, fish).?.ready());
    w.get(e, comp.Vigor).?.v = 3.0; // exactly the price — strict gate refuses
    try testing.expectEqual(actions.Standing.energy, actions.quote(&w, e, cat, .temperate, fish).?.standing);
    w.add(e, comp.Busy{ .doing = .{ .labor = roster.id_of(fish) }, .total = 1, .remaining = 1 });
    try testing.expectEqual(actions.Standing.busy, actions.quote(&w, e, cat, .temperate, fish).?.standing);
}

test "begin refuses when energy would hit zero, leaving no trace" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 1.7, 0); // exactly the price — strict gate must refuse

    beginAs(&w, &res, e, "forage");
    try testing.expect(only(&res, events.ActionError) != null);

    try testing.expectApproxEqAbs(@as(f32, 1.7), w.get(e, comp.Vigor).?.v, 1e-5); // unpaid
    try testing.expect(!w.has(e, comp.Busy)); // no work started
    try testing.expect(only(&res, events.ActionBegun) == null);
}

test "a stockpile is paid at begin in the goods that count toward it, and the receipt names them" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 10, 3);
    _ = roster.spawn_good(&w, &res.catalog, tag.FishingRod, e, 1);
    beginAs(&w, &res, e, "go_fish");
    try testing.expectApproxEqAbs(@as(f32, 2.8), holdings.amount(&w, e, .Wood), 1e-5); // the bait
    const begun = only(&res, events.ActionBegun).?;
    try testing.expectApproxEqAbs(@as(f32, 3.0), begun.energy, 1e-5);
    try testing.expectEqual(@as(usize, 1), begun.paid.slice().len);
    try testing.expectEqual(Tag.Wood, begun.paid.slice()[0].good);
    try testing.expectApproxEqAbs(@as(f32, 0.2), begun.paid.slice()[0].qty, 1e-5);
    try testing.expectEqual(@as(usize, 1), res.events.len(events.GoodsChanged));
}

test "a verb lost mid-task finishes as nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 10, 0);
    // Never held the rod: the busy marker is stale, and finishing it must not crash.
    w.add(e, comp.Busy{ .doing = .{ .labor = Id.of("go_fish").? }, .total = 1, .remaining = 0 });
    world.run(&w, &res, resolve_busy);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expect(only(&res, events.ActionDone) == null);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Deposit));
}

test "work whose recipe is gone finishes as nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 10, 0);
    w.add(e, comp.Busy{ .doing = .{ .build = Id.of("make_nothing").? }, .total = 1, .remaining = 0 });
    world.run(&w, &res, resolve_busy);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expect(only(&res, events.ActionDone) == null);
    try testing.expect(only(&res, events.GoodsChanged) == null);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Deposit));
}

/// Resources over a roster of a saw pit raised from wood and planks, and flour ground from corn.
fn cancel_res() !Resources {
    return .{
        .random = .{ .prng = std.Random.DefaultPrng.init(7) },
        .catalog = try roster.load(testing.allocator, .{
            .goods =
            \\.{
            \\    .{ .name = "Wood", .attr = .{ .good = true, .biomass = 1.0 }, .effects = null, .copy = null },
            \\    .{ .name = "Plank", .attr = .{ .good = true, .biomass = 2.0 }, .effects = null, .copy = null },
            \\    .{ .name = "Corn", .attr = .{ .good = true, .food = 1.0 }, .effects = null, .copy = null },
            \\    .{ .name = "Flour", .attr = .{ .good = true }, .effects = null, .copy = null },
            \\    .{ .name = "SawPit", .attr = .{ .building = true }, .effects = null, .copy = null },
            \\}
            ,
            .recipes =
            \\.{
            \\    .{ .id = "make_saw_pit", .name = "Build saw pit", .cost = .{ .energy = 2.0, .hours = 8.0, .biomass = 6.0, .items = .{.{ .name = "Plank", .n = 4 }} },
            \\       .gates = null, .output = .{ .items = .{.{ .name = "SawPit", .draw = .{ .fixed = 1.0 } }} } },
            \\    .{ .id = "make_flour", .name = "Make flour", .cost = .{ .energy = 1.0, .hours = 5.0, .items = .{.{ .name = "Corn", .n = 4 }} },
            \\       .gates = null, .output = .{ .items = .{.{ .name = "Flour", .draw = .{ .fixed = 5.0 } }} } },
            \\}
            ,
        }, null),
    };
}

test "labor deposits what its output draws, and names the first good the agent held none of" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try cancel_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, &res, 10, 0);
    _ = roster.spawn_good(&w, cat, tag.Corn, e, 8);

    beginAs(&w, &res, e, "make_flour");
    workOff(&w, &res);
    try testing.expectEqual(@as(f32, 5), deposited(&res, e, .Flour));
    const done = last(&res, events.ActionDone).?;
    try testing.expectEqual(Receipt.Line{ .good = .Flour, .qty = 5 }, done.receipt.slice()[0]);
    try testing.expectEqual(@as(?Tag, .Flour), done.first_good);

    // Holding flour already, the next batch is no news.
    _ = roster.spawn_good(&w, cat, tag.Flour, e, 5); // as `holdings` lands the deposit
    beginAs(&w, &res, e, "make_flour");
    workOff(&w, &res);
    try testing.expectEqual(@as(f32, 10), deposited(&res, e, .Flour));
    try testing.expectEqual(@as(?Tag, null), last(&res, events.ActionDone).?.first_good);
}

test "cancel salvages half a build's item lines, frees the body, and raises nothing" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try cancel_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, &res, 10, 6);
    _ = roster.spawn_good(&w, cat, tag.Plank, e, 4);

    beginAs(&w, &res, e, "make_saw_pit");
    try testing.expect(w.has(e, comp.Busy));
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Plank)); // the item line first
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Wood)); // then the materials

    cancelAs(&w, &res, e);
    try testing.expect(!w.has(e, comp.Busy)); // the body is free again
    try testing.expectEqual(@as(f32, 0), deposited(&res, e, .SawPit)); // and owns nothing for the trouble
    try testing.expectApproxEqAbs(4 * cancel_refund, deposited(&res, e, .Plank), 1e-5);
    try testing.expectEqual(@as(f32, 0), deposited(&res, e, .Wood)); // a stockpile is not given back
    const back = only(&res, events.ActionCancelConfirmed).?;
    try testing.expect(back.recipe.is("make_saw_pit"));
    try testing.expectEqual(Tag.Plank, back.refund.slice()[0].good);
    // The energy is gone with the hours: cancelling is an exit, not an undo.
    try testing.expectEqual(@as(f32, 8), w.get(e, comp.Vigor).?.v);
}

test "cancel frees a body at labor and salvages its item lines; an idle body is passed over" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try cancel_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, &res, 10, 5);
    cancelAs(&w, &res, e); // nothing in progress
    try testing.expectEqual(@as(f32, 5), holdings.amount(&w, e, .Wood));
    try testing.expect(only(&res, events.ActionCancelConfirmed) == null);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Deposit));

    _ = roster.spawn_good(&w, cat, tag.Corn, e, 4);
    beginAs(&w, &res, e, "make_flour");
    try testing.expect(w.has(e, comp.Busy));
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Corn));
    cancelAs(&w, &res, e);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectApproxEqAbs(4 * cancel_refund, deposited(&res, e, .Corn), 1e-5);
    try testing.expectEqual(@as(f32, 0), deposited(&res, e, .Flour)); // nothing was made
    try testing.expect(only(&res, events.ActionCancelConfirmed).?.recipe.is("make_flour"));
}

const snares = Id.of("make_wire_snares").?;

test "the begin handler refuses a begin the body cannot pay, and one naming no recipe, without mutating" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 1.7, 0);
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of("forage").? });
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of("no_such_recipe").? });
    world.run(&w, &res, begin);

    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectApproxEqAbs(@as(f32, 1.7), w.get(e, comp.Vigor).?.v, 1e-6);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.ActionBegun));
    try testing.expectEqual(@as(usize, 2), res.events.len(events.ActionError));
}

test "the begin handler begins the work once and emits ActionBegun" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 10, 0);
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = Id.of("forage").? });
    world.run(&w, &res, begin);
    world.run(&w, &res, begin); // the event is consumed once

    try testing.expect(w.get(e, comp.Busy).?.isLabor("forage"));
    const begun = only(&res, events.ActionBegun).?;
    try testing.expectEqual(e, begun.entity);
    try testing.expect(begun.doing.labor.is("forage"));
}

test "the begin handler refuses a build the agent is short of, without mutating" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const e = spawn_agent(&w, &res, 10, 1); // short of the build order
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = snares });
    world.run(&w, &res, begin);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectEqual(@as(f32, 1), holdings.amount(&w, e, .Wood));
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v);
    try testing.expect(only(&res, events.ActionBegun) == null);
}

test "the begin handler begins a build for a recipe that raises a building; the cancel handler frees the body and emits ActionCancelConfirmed" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const order = roster.find_recipe(&res.catalog, snares.slice()).?.cost.biomass;
    const e = spawn_agent(&w, &res, 10, order);
    _ = res.events.writer(events.ActionBegin).push(.{ .entity = e, .recipe = snares });
    world.run(&w, &res, begin);
    try testing.expect(w.get(e, comp.Busy).?.isBuild(snares.slice()));
    const begun = only(&res, events.ActionBegun).?;
    try testing.expect(begun.doing.build.is(snares.slice()));
    try testing.expectEqual(order, begun.paid.total());

    cancelAs(&w, &res, e);
    try testing.expect(!w.has(e, comp.Busy));
    const back = only(&res, events.ActionCancelConfirmed).?;
    try testing.expect(back.recipe.is(snares.slice()));
    try testing.expectEqual(@as(usize, 0), back.refund.slice().len); // its cost names no goods to salvage
}

test "a build pays upfront and starts the work; done, it deposits the building and says how many are owned" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const price = roster.find_recipe(cat, "make_root_cellar").?.cost;
    const e = spawn_agent(&w, &res, 20, price.biomass); // exactly the order — spendable to 0
    _ = roster.spawn_good(&w, cat, tag.Shovel, e, 1); // its gate

    beginAs(&w, &res, e, "make_root_cellar");

    // Paid and busy — the cellar doesn't exist until the work completes.
    try testing.expectEqual(20 - price.energy, w.get(e, comp.Vigor).?.v);
    try testing.expectEqual(@as(f32, 0), holdings.amount(&w, e, .Wood)); // spent to 0, in wood
    const b = w.get(e, comp.Busy).?.*;
    try testing.expect(b.isBuild("make_root_cellar"));
    try testing.expectEqual(hours_to_secs(price.hours, res.time.secs_per_day), b.total);
    const begun = only(&res, events.ActionBegun).?;
    try testing.expect(begun.doing.build.is("make_root_cellar"));
    try testing.expectEqual(Tag.Wood, begun.paid.slice()[0].good); // the receipt names the goods
    try testing.expectEqual(price.biomass, begun.paid.total());
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Deposit));

    workOff(&w, &res);
    try testing.expect(!w.has(e, comp.Busy));
    try testing.expectEqual(@as(f32, 1), deposited(&res, e, .RootCellar));
    const done = only(&res, events.ActionDone).?;
    try testing.expect(done.doing.build.is("make_root_cellar"));
    try testing.expectEqual(Tag.RootCellar, done.receipt.slice()[0].good);
    try testing.expectEqual(@as(u32, 1), done.owned);
}

test "a build is refused when unaffordable or busy, and a name the roster lacks; the quote says why" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const recipe = roster.find_recipe(cat, "make_wire_snares").?;
    const order = recipe.cost.biomass;
    const e = spawn_agent(&w, &res, 10, order - 1); // one material short

    try testing.expectEqual(capital.Standing.short, capital.quote(&w, e, cat, .temperate, recipe).?.standing);
    beginAs(&w, &res, e, "make_wire_snares");
    try testing.expectEqual(@as(usize, 1), res.events.len(events.ActionError));
    try testing.expect(!w.has(e, comp.Busy)); // refused, no work started
    try testing.expectEqual(@as(f32, 10), w.get(e, comp.Vigor).?.v); // unpaid
    beginAs(&w, &res, e, "make_nothing");
    try testing.expectEqual(@as(usize, 2), res.events.len(events.ActionError));

    w.get(holdings.find(&w, e, .Wood).?, comp.Owner).?.amount = order + 3;
    beginAs(&w, &res, e, "make_wire_snares"); // starts the build
    try testing.expectEqual(@as(usize, 2), res.events.len(events.ActionError));
    try testing.expectEqual(capital.Standing.busy, capital.quote(&w, e, cat, .temperate, recipe).?.standing);
    beginAs(&w, &res, e, "make_wire_snares"); // must refuse, not double-pay
    try testing.expectEqual(@as(usize, 3), res.events.len(events.ActionError));
    try testing.expectEqual(@as(f32, 3), holdings.amount(&w, e, .Wood)); // paid once

    workOff(&w, &res);
    _ = roster.spawn_good(&w, cat, tag.WireSnares, e, 1); // as `holdings` lands the deposit
    try testing.expectEqual(@as(u32, 1), capital.quote(&w, e, cat, .temperate, recipe).?.count); // owned, and still buildable
    beginAs(&w, &res, e, "make_wire_snares"); // short of a second
    try testing.expect(!w.has(e, comp.Busy));
}

test "a repeat build is stock: the count rises with each" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const e = spawn_agent(&w, &res, 10, roster.find_recipe(cat, "make_wire_snares").?.cost.biomass * 3);

    beginAs(&w, &res, e, "make_wire_snares");
    workOff(&w, &res);
    try testing.expectEqual(@as(u32, 1), last(&res, events.ActionDone).?.owned);
    _ = roster.spawn_good(&w, cat, tag.WireSnares, e, 1); // as `holdings` lands the deposit

    beginAs(&w, &res, e, "make_wire_snares");
    workOff(&w, &res);
    try testing.expectEqual(@as(u32, 2), last(&res, events.ActionDone).?.owned);
    try testing.expectEqual(@as(f32, 2), deposited(&res, e, .WireSnares));
}

test "the shelter waits on its gates; done, the Shelter is deposited" {
    var w = try World.init(std.testing.allocator);
    defer w.deinit();
    var res = try test_res();
    defer res.catalog.deinit();
    const cat = &res.catalog;
    const shelter = roster.find_recipe(cat, "make_shelter").?;
    const e = spawn_agent(&w, &res, 13, shelter.cost.biomass + 80); // the price and 80 over
    _ = roster.spawn_good(&w, cat, tag.Firepit, e, 1);
    _ = roster.spawn_good(&w, cat, tag.LeafBed, e, 1);

    // Its gate: without the rope bag the shelter needs it.
    try testing.expectEqual(capital.Standing.needs, capital.quote(&w, e, cat, .temperate, shelter).?.standing);
    try testing.expectEqualStrings("RopeBag", capital.firstUnmetGate(&w, e, cat, shelter).?);
    beginAs(&w, &res, e, "make_shelter");
    try testing.expect(only(&res, events.ActionError) != null);
    try testing.expect(!w.has(e, comp.Busy));

    _ = roster.spawn_good(&w, cat, tag.RopeBag, e, 1);
    beginAs(&w, &res, e, "make_shelter");
    try testing.expect(w.get(e, comp.Busy).?.isBuild("make_shelter"));
    try testing.expectEqual(@as(f32, 13 - shelter.cost.energy), w.get(e, comp.Vigor).?.v);
    try testing.expectEqual(@as(f32, 80), holdings.amount(&w, e, .Wood)); // what was over the price

    workOff(&w, &res);
    try testing.expectEqual(@as(f32, 1), deposited(&res, e, .Shelter));
}

/// A catalog of five goods: berries spoil fastest, fish slower, corn not at all, all food; wood
/// and planks are materials.
fn foods() !roster.Catalog {
    var cat = roster.Catalog.init(testing.allocator);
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

test "a stockpile is paid across its goods, soonest-spoiling first, then the most per unit, and the receipt names them" {
    var cat = try foods();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = w.spawn(.{comp.Holdings{}});
    _ = roster.spawn_good(&w, &cat, tag.Berries, e, 10); // 2 food
    _ = roster.spawn_good(&w, &cat, tag.Fish, e, 3); // 3 food
    _ = roster.spawn_good(&w, &cat, tag.Corn, e, 4); // 2 food
    try testing.expectApproxEqAbs(@as(f32, 7), holdings.total(&w, e, comp.Food), 1e-5);
    try testing.expect(!holdings.short(&w, e, &cat, &.{ .food = 7 }, 1)); // spent to exactly zero
    try testing.expect(holdings.short(&w, e, &cat, &.{ .food = 7.5 }, 1));

    const r = pay(&w, e, &cat, &.{ .food = 4, .energy = 9, .hours = 3 }, 1); // energy and hours are not the goods'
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
    _ = roster.spawn_good(&w, &cat, tag.Wood, e, 3); // 3 materials
    _ = roster.spawn_good(&w, &cat, tag.Plank, e, 2); // 4 materials
    const r = pay(&w, e, &cat, &.{ .biomass = 6 }, 0.5); // 3 materials
    try testing.expectEqual(@as(usize, 1), r.slice().len);
    try testing.expectEqual(Tag.Plank, r.slice()[0].good);
    try testing.expectApproxEqAbs(@as(f32, 1.5), r.slice()[0].qty, 1e-5);
    try testing.expectEqual(@as(f32, 3), holdings.amount(&w, e, .Wood));
}

test "a cost's item lines are paid first, then its stockpile from what is left" {
    var cat = try foods();
    defer cat.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = w.spawn(.{comp.Holdings{}});
    _ = roster.spawn_good(&w, &cat, tag.Wood, e, 4);
    const cost = roster.Cost{ .biomass = 1, .items = &.{.{ .name = "Plank", .n = 2 }} };
    try testing.expectEqual(Tag.Plank, holdings.shortGood(&w, e, &cat, &cost, 1).?);
    try testing.expect(!holdings.affords(&w, e, &cat, &cost, 1));
    _ = roster.spawn_good(&w, &cat, tag.Plank, e, 3);
    try testing.expect(holdings.affords(&w, e, &cat, &cost, 1));
    // Three planks' worth of materials less the two the line takes, and the wood: not enough left over.
    try testing.expect(holdings.short(&w, e, &cat, &.{ .biomass = 7.5, .items = &.{.{ .name = "Plank", .n = 2 }} }, 1));
    const paid = pay(&w, e, &cat, &cost, 1);
    try testing.expectEqual(Tag.Plank, paid.slice()[0].good); // the item line first
    try testing.expectApproxEqAbs(@as(f32, 2), paid.slice()[0].qty, 1e-5);
    try testing.expectEqual(Tag.Plank, paid.slice()[1].good); // then the material, the most per unit
    try testing.expectApproxEqAbs(@as(f32, 0.5), paid.slice()[1].qty, 1e-5);
    try testing.expectApproxEqAbs(@as(f32, 0.5), holdings.amount(&w, e, .Plank), 1e-5);
}

test "Metabolism.pace: the normal ration keeps the pace, a meager or unfed body the slowest, a feast a little more" {
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), comp.Metabolism.pace(1.0, true), 1e-5);
    const slowest = comp.Metabolism.pace(comp.Metabolism.rate_min, true);
    try std.testing.expect(slowest < 1.0 and slowest > 0);
    try std.testing.expectEqual(slowest, comp.Metabolism.pace(1.0, false)); // unfed
    try std.testing.expectEqual(slowest, comp.Metabolism.pace(0.01, true)); // below the band
    // More food, more pace, by ever less, and never past what full speed is of normal.
    const feast = comp.Metabolism.pace(2.0, true);
    const top = comp.Metabolism.pace(comp.Metabolism.rate_max, true);
    try std.testing.expect(feast > 1.0 and top > feast);
    try std.testing.expect(feast - 1.0 < 1.0 - slowest);
    try std.testing.expect(top < 1.0 / comp.Metabolism.regen_at_normal);
}
