//! `save` — the run's save and load: the handlers of `SaveRun` and `LoadRun`, and the run made
//! into the shape of its save file (`save_file.zig`) and back.
//!
//! `save_run` writes the run to the slot a `SaveRun` names (`res.zig`'s `saves`), through the
//! host's I/O, saves folder and allocator (`Resources.io`, `saves_dir`, `gpa`), and answers
//! `Saved`. It refuses when the run cannot be saved now (`queries/save.zig`'s `canSave`) or there
//! is nowhere to save it, and when the write fails. `load_run` reads the slot and replaces the run
//! with it, answering `Loaded` with the records it dropped; it refuses when the file cannot be
//! read, and the run stays as it was. A load drops every event written before it, since an event
//! from before names an entity of a run that is gone, and stills the tick's time, so the run
//! begins as it was saved. Both run in `tick`, before the schedule's sets (`schedule.zig` says
//! why). A failure is logged to the console with its error; a slot with no file in it is a
//! warning, since the slot list shows it empty.
//!
//! `capture` builds a `Save` from the world, `Sim` and the state: one record per live entity that
//! is no holding, in entity order, and under each agent what it holds, by its good's tag name,
//! with a generator's run, its attached recipe by id. `apply` replaces the run with one: it
//! empties the world and spawns each record afresh, so the entities take fresh ids, and spawns
//! each holding from the roster it finds (`roster.spawn_good`), its amount the one saved; an agent
//! gets an empty `Holdings`, which the `holdings` system fills before anything reads it. A record
//! naming a name or an id the roster no longer has is dropped and counted (`Report.dropped`). The
//! prng's state comes back, so a load carries the run's luck as `Sim.reset` does, and the log's
//! lines are pushed back in order, each then stamped with its own time.

const std = @import("std");
const comp = @import("../components.zig");
const tags = @import("../tags.zig");
const roster = @import("../roster.zig");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const res_mod = @import("../res.zig");
const logmod = @import("../log.zig");
const save_file = @import("../save_file.zig");
const save = @import("../queries/save.zig");
const market = @import("../queries/market.zig");
const neighbours = @import("../queries/neighbours.zig");
const neighbours_sys = @import("./neighbours.zig");
const effects = @import("./effects.zig");
const stacks = @import("../queries/stacks.zig");
const stacks_sys = @import("./stacks.zig");
const GameState = @import("../state.zig").GameState;

const Allocator = std.mem.Allocator;
const World = ecs.World;
const Entity = ecs.Entity;
const Resources = res_mod.Resources;
const Sim = res_mod.Sim;
const Reason = events.Refused.Reason;
const Save = save_file.Save;
const AgentSave = save_file.AgentSave;
const SimSave = save_file.SimSave;
const GoodSave = save_file.GoodSave;
const OfferSave = save_file.OfferSave;
const LineSave = save_file.LineSave;
const Report = save_file.Report;
const Tag = save_file.Tag;
const plain = save_file.plain;
const version = save_file.version;
const v4_hand_axe = save_file.v4_hand_axe;
const actOf = save_file.actOf;

/// Read `SaveRun` and write the run to each slot asked for, answering each with `Saved`, or with
/// `Refused` when the run cannot be saved now or there is nowhere to save it (`cannot_save`), and
/// when the file could not be written (`write_failed`).
pub fn save_run(
    w: *const World,
    res: *const Resources,
    save_runs: ecs.EventReader(events.SaveRun, .save),
    saved: ecs.EventWriter(events.Saved),
    refused: ecs.EventWriter(events.Refused),
) void {
    while (save_runs.next()) |it| {
        if (writeRun(w, res, it.slot)) |reason| {
            _ = refused.push(.{ .agent = null, .event = .{ .save_run = it.slot }, .reason = reason });
        } else _ = saved.push(.{ .slot = it.slot });
    }
}

/// Capture the run and write it to slot `slot`: null once it is written, else why it was not.
fn writeRun(w: *const World, res: *const Resources, slot: u8) ?Reason {
    const io = res.io orelse return .cannot_save;
    const dir = res.saves_dir orelse return .cannot_save;
    const gpa = res.gpa orelse return .cannot_save;
    if (slot >= res_mod.saves.slot_count or !save.canSave(res)) return .cannot_save;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const written = if (capture(arena.allocator(), res, w)) |s| save_file.write(io, dir, res_mod.saves.slotFile(slot), gpa, &s) else |err| err;
    written catch |err| {
        std.log.err("save to slot {d} failed: {s}", .{ slot + 1, @errorName(err) });
        return .write_failed;
    };
    return null;
}

/// Read `LoadRun` and replace the run with the save in the slot asked for (the last, when several
/// were), answering `Loaded`, or `Refused` when the slot's file cannot be read (`read_failed`),
/// the run left as it was. A load drops every event written before it and stills the tick's time
/// (`time.dt`), so nothing after it reads the run that is gone and the run begins as it was saved.
pub fn load_run(
    w: *World,
    res: *Resources,
    load_runs: ecs.EventReader(events.LoadRun, .load),
    loaded: ecs.EventWriter(events.Loaded),
    refused: ecs.EventWriter(events.Refused),
) void {
    var asked: ?u8 = null;
    while (load_runs.next()) |it| asked = it.slot;
    const slot = asked orelse return;
    var file = readSlot(res, slot) orelse {
        _ = refused.push(.{ .agent = null, .event = .{ .load_run = slot }, .reason = .read_failed });
        return;
    };
    defer file.deinit();
    const report = apply(res, w, &file.save);
    // Opening the store twice expires every event written before now; a reader's cursor stays
    // valid by the store's own rule.
    res.events.update();
    res.events.update();
    res.time.dt = 0;
    _ = loaded.push(.{ .slot = slot, .dropped = report.dropped });
}

/// The save in slot `slot`, or null when there is none to read: no saves folder or no such slot,
/// no file in it, or one that does not read as a save. The failure is logged.
fn readSlot(res: *const Resources, slot: u8) ?save_file.Loaded {
    const io = res.io orelse return null;
    const dir = res.saves_dir orelse return null;
    const gpa = res.gpa orelse return null;
    if (slot >= res_mod.saves.slot_count) return null;
    return save_file.read(io, dir, res_mod.saves.slotFile(slot), gpa) catch |err| {
        if (err == error.FileNotFound) {
            std.log.warn("load from slot {d}: the slot holds no save", .{slot + 1});
        } else std.log.err("load from slot {d} failed: {s}", .{ slot + 1, @errorName(err) });
        return null;
    };
}

/// Whether `e` is in any storage.
fn alive(w: *const World, e: Entity) bool {
    inline for (@typeInfo(comp).@"struct".decl_names) |name| {
        if (w.has(e, @field(comp, name))) return true;
    }
    inline for (@typeInfo(tags).@"struct".decl_names) |name| {
        if (w.has(e, @field(tags, name))) return true;
    }
    return false;
}

/// The run as a `Save`, every string and slice allocated in `arena`.
fn capture(arena: Allocator, res: *const Resources, w: *const World) !Save {
    var agents: std.ArrayList(AgentSave) = .empty;
    var e: Entity = 0;
    while (e < w.next_id) : (e += 1) {
        // A stack is saved under its holder.
        if (!alive(w, e) or w.has(e, comp.Stack)) continue;
        try agents.append(arena, try captureAgent(arena, &res.catalog, w, e));
    }
    return .{ .version = version, .state = res.states.current, .sim = try captureSim(arena, res), .agents = agents.items };
}

fn captureAgent(arena: Allocator, cat: *const roster.Catalog, w: *const World, e: Entity) !AgentSave {
    var a: AgentSave = .{};
    var tag_list: std.ArrayList(Tag) = .empty;
    inline for (@typeInfo(Tag).@"enum".field_names) |name| {
        if (w.has(e, @field(tags, name))) try tag_list.append(arena, @field(Tag, name));
    }
    a.tags = tag_list.items;
    inline for (plain) |p| {
        if (w.get(e, p[1])) |v| @field(a, p[0]) = v.*;
    }
    if (w.has(e, comp.Granted)) {
        const h = stacks.of(w, e);
        var list: std.ArrayList(GoodSave) = .empty;
        for (cat.goods, 0..) |rec, gi| {
            if (h.has(gi)) try list.append(arena, .{ .id = try arena.dupe(u8, rec.id), .count = h.amount[gi] });
        }
        a.goods = list.items;
    }
    if (w.get(e, comp.Buildings)) |b| {
        var list: std.ArrayList(GoodSave) = .empty;
        for (cat.buildings, 0..) |rec, bi| {
            if (b.count[bi] > 0) try list.append(arena, .{ .id = try arena.dupe(u8, rec.id), .count = @floatFromInt(b.count[bi]) });
        }
        a.buildings = list.items;
    }
    if (w.get(e, comp.Busy)) |b| {
        a.busy = .{
            .doing = switch (b.doing) {
                .labor => |ai| .{ .labor = try arena.dupe(u8, cat.actions[ai].id) },
                .build => |bi| .{ .build = try arena.dupe(u8, cat.buildings[bi].id) },
            },
            .total = b.total,
            .remaining = b.remaining,
            .quality = b.quality,
        };
    }
    return a;
}

fn captureSim(arena: Allocator, res: *const Resources) !SimSave {
    const s = &res.sim;
    var reach: std.ArrayList([]const u8) = .empty;
    for (res.catalog.buildings, 0..) |b, bi| {
        if (s.reach_seen[bi]) try reach.append(arena, try arena.dupe(u8, b.id));
    }
    const lines = try arena.alloc(LineSave, s.log.count);
    for (lines, 0..) |*l, k| {
        const entry = s.log.get(s.log.count - 1 - k);
        l.* = .{ .text = try arena.dupe(u8, entry.text()), .tone = entry.tone, .at = entry.at, .refused = entry.refused };
    }
    return .{
        .elapsed = s.elapsed,
        .tutorial_done = s.tutorial_done,
        .prng = s.prng.s,
        .reach_seen = reach.items,
        .encounter = .{
            .phase = s.encounter.phase,
            .id = s.encounter.id,
            .remaining = s.encounter.remaining,
            .stock = try arena.dupe(f32, &s.encounter.stock),
            .visit = try arena.dupe(f32, &s.encounter.visit),
            .sold = try arena.dupe(u16, &s.encounter.sold),
            .bought = try arena.dupe(u16, &s.encounter.bought),
            .level = try arena.dupe(i8, &s.encounter.level),
        },
        .merchant = s.merchant,
        .exchange = s.exchange,
        .population = s.population,
        .neighbours = .{
            .agents = try arena.dupe(res_mod.neighbours.Agent, neighbours.peopleOf(&s.neighbours)),
            .sell_posts = s.neighbours.sell_posts,
            .buy_posts = s.neighbours.buy_posts,
            .act_one = try captureOffers(arena, &res.catalog, &s.neighbours.act_one),
            .history = try arena.dupe(res_mod.neighbours.Evidence, s.neighbours.history[0..s.neighbours.history_len]),
            .seeded = s.neighbours.seeded,
        },
        .log = .{ .pushed = s.log.pushed, .now = s.log.now, .lines = lines },
        .difficulty = s.difficulty,
    };
}

/// The Act I offers standing, each keyed by its holding's id.
fn captureOffers(arena: Allocator, cat: *const roster.Catalog, offers: *const res_mod.neighbours.Offers) ![]const OfferSave {
    var list: std.ArrayList(OfferSave) = .empty;
    for (offers.qty[0..@min(offers.qty.len, 2 + cat.goods.len)], 0..) |q, k| {
        if (q == 0) continue;
        const id = switch (res_mod.neighbours.Holding.ofKey(@intCast(k))) {
            .food => "food",
            .biomass => "biomass",
            .good => |gi| cat.goods[gi].id,
        };
        try list.append(arena, .{ .id = try arena.dupe(u8, id), .qty = q });
    }
    return list.items;
}

/// The holding an offer record names, or null when the roster has no such good.
fn holdingOf(cat: *const roster.Catalog, id: []const u8) ?res_mod.neighbours.Holding {
    if (std.mem.eql(u8, id, "food")) return .food;
    if (std.mem.eql(u8, id, "biomass")) return .biomass;
    return .{ .good = cat.goodIndex(id) orelse return null };
}

/// Replace the run with `s`: empty the world and spawn each agent afresh, resolving every id
/// against the roster in `res.catalog`; rebuild `Sim`, its difficulty also the one requested and
/// its neighbour book seeded past the curtain; set the state. The state is written
/// directly, never requested through `States.set`: a transition would run its `on_enter`, and
/// entering Act I begins a new run.
fn apply(res: *Resources, w: *World, s: *const Save) Report {
    var report: Report = .{};
    const cat = &res.catalog;
    w.clear();
    for (s.agents[0..@min(s.agents.len, ecs.MAX_ENTITIES)]) |*a| applyAgent(w, cat, a, &report);
    applySim(&res.sim, cat, &s.sim, s.version, &report);
    // The run's difficulty is also the one asked for, so no day boundary moves it before the
    // host's setting follows the load.
    res.requested.difficulty = s.sim.difficulty;
    res.states = .{ .current = s.state, .next = null };
    // Past the curtain the book has its neighbours, as the curtain leaves it: a file whose book
    // was never seeded, written before the MARKET was first shown, loads seeded.
    if (actOf(s.state) >= 2 and !res.sim.neighbours.seeded) neighbours_sys.seed(&res.sim.neighbours, res_mod.neighbours.people);
    return report;
}

fn applyAgent(w: *World, cat: *const roster.Catalog, a: *const AgentSave, report: *Report) void {
    const e = w.spawn(.{});
    for (a.tags) |t| switch (t) {
        inline else => |k| {
            const T = @field(tags, @tagName(k));
            if (!w.has(e, T)) w.add(e, T{});
        },
    };
    inline for (plain) |p| {
        if (@field(a, p[0])) |v| w.add(e, v);
    }
    // An agent: what it holds, an older file's buildings among it.
    if (a.goods != null or a.buildings != null) {
        var buildings = comp.Buildings{};
        for ([_]?[]const GoodSave{ a.goods, a.buildings }) |maybe| for (maybe orelse &.{}) |r| {
            if (cat.goodIndex(r.id)) |gi| {
                stacks_sys.set(w, cat, e, gi, r.count);
            } else if (cat.buildingIndex(r.id)) |bi| {
                buildings.count[bi] = @intFromFloat(@round(r.count));
            } else report.dropped += 1;
        };
        w.add(e, buildings);
    }
    if (a.busy) |b| {
        const doing: ?comp.Busy.Doing = switch (b.doing) {
            .labor => |id| if (cat.actionIndex(id)) |ai| .{ .labor = ai } else null,
            .build => |id| if (cat.buildingIndex(id)) |bi| .{ .build = bi } else null,
        };
        if (doing) |d| {
            w.add(e, comp.Busy{
                .doing = d,
                .total = b.total,
                .remaining = b.remaining,
                .quality = b.quality,
            });
        } else report.dropped += 1;
    }
    // The body and the larder against the goods as this roster reads them: delta-based against
    // the saved `Granted`, so an unchanged roster changes nothing.
    effects.apply(w, e, cat);
}

/// A saved per-ware list into `dst`, in `market.Ware` order, passing over the place `skip`
/// names; a ware the list is too short for keeps its value.
fn wares(comptime T: type, dst: []T, src: []const T, skip: ?usize) void {
    var j: usize = 0;
    for (src, 0..) |v, i| {
        if (skip == i) continue;
        if (j == dst.len) break;
        dst[j] = v;
        j += 1;
    }
}

fn applySim(sim: *Sim, cat: *const roster.Catalog, s: *const SimSave, file_version: u32, report: *Report) void {
    sim.reset();
    sim.elapsed = s.elapsed;
    sim.tutorial_done = s.tutorial_done;
    sim.prng.s = s.prng;
    // The reach set is the buildings'; a good an older file names there no longer has one.
    for (s.reach_seen) |id| {
        if (cat.buildingIndex(id)) |bi| sim.reach_seen[bi] = true else if (cat.goodIndex(id) == null) report.dropped += 1;
    }
    sim.encounter = .{ .phase = s.encounter.phase, .id = s.encounter.id, .remaining = s.encounter.remaining };
    const skip: ?usize = if (file_version < 5) v4_hand_axe else null;
    wares(f32, &sim.encounter.stock, s.encounter.stock, skip);
    wares(f32, &sim.encounter.visit, s.encounter.visit, skip);
    wares(u16, &sim.encounter.sold, s.encounter.sold, skip);
    wares(u16, &sim.encounter.bought, s.encounter.bought, skip);
    wares(i8, &sim.encounter.level, s.encounter.level, skip);
    sim.merchant = s.merchant;
    sim.exchange = s.exchange;
    sim.population = s.population;
    sim.difficulty = s.difficulty;

    const n = @min(s.neighbours.agents.len, res_mod.neighbours.max_agents);
    @memcpy(sim.neighbours.agents[0..n], s.neighbours.agents[0..n]);
    sim.neighbours.n = @intCast(n);
    sim.neighbours.sell_posts = s.neighbours.sell_posts;
    sim.neighbours.buy_posts = s.neighbours.buy_posts;
    for (s.neighbours.act_one) |o| {
        if (holdingOf(cat, o.id)) |h| {
            sim.neighbours.act_one.qty[h.key()] = o.qty;
        } else report.dropped += 1;
    }
    const h = @min(s.neighbours.history.len, sim.neighbours.history.len);
    @memcpy(sim.neighbours.history[0..h], s.neighbours.history[0..h]);
    sim.neighbours.history_len = @intCast(h);
    sim.neighbours.seeded = s.neighbours.seeded;

    // Each line pushed back in order, at its own time, then flagged as it was.
    for (s.log.lines) |l| {
        sim.log.now = l.at;
        sim.log.push(l.tone, l.text);
        sim.log.entries[(sim.log.head + logmod.capacity - 1) % logmod.capacity].refused = l.refused;
    }
    sim.log.pushed = @max(s.log.pushed, sim.log.pushed);
    sim.log.now = s.log.now;
}

// ============================ Tests =====================================================

const testing = std.testing;
const ration = @import("./ration.zig");
const encode = save_file.encode;
const decode = save_file.decode;

fn shipped() !roster.Catalog {
    return roster.load(testing.allocator, roster.shipped, null);
}

/// Resources over the shipped roster that save to and load from `dir`, the store opened.
fn keeping(dir: std.Io.Dir) !Resources {
    var res = Resources{ .catalog = try shipped(), .io = testing.io, .saves_dir = dir, .gpa = testing.allocator };
    res.events.update();
    return res;
}

/// The one live `T`, or null when there is none; more than one is an error.
fn only(res: *const Resources, comptime T: type) !?T {
    var cursor: u64 = 0;
    const r = res.events.readerAt(T, &cursor);
    const first = r.next() orelse return null;
    if (r.next() != null) return error.MoreThanOne;
    return first;
}

/// A player as a run spawns one: rested, eating, holding nothing.
fn spawnPlayer(w: *World) Entity {
    return w.spawn(.{ comp.Vigor{}, comp.Metabolism{}, comp.Holdings{}, tags.Player{} });
}

/// An Act I run with a little of everything: goods, one spent to zero, a generator with its run, a
/// build in progress, a second entity with a tag, and a `Sim` with lines, reach and a passerby.
fn seedRun(res: *Resources, w: *World) Entity {
    const cat = &res.catalog;
    const e = spawnPlayer(w);
    stacks_sys.set(w, cat, e, .Sandals, 2);
    stacks_sys.set(w, cat, e, .Berries, 6.5);
    stacks_sys.set(w, cat, e, .Hatchet, 1);
    stacks_sys.set(w, cat, e, .Hatchet, 0); // spent, kept at zero
    stacks_sys.set(w, cat, e, .Shack, 1);
    w.add(holdings.find(w, e, .Shack).?, comp.GeneratorRun{ .attached = 1, .mode = .auto, .progress = 3.5 });
    stacks_sys.set(w, cat, e, .FarmBed, 1);
    w.add(e, comp.Busy{ .doing = .{ .build = Id.of("make_root_cellar").? }, .total = 5, .remaining = 2.125, .quality = 0.7 });
    w.get(e, comp.Vigor).?.v = 7.3;

    _ = w.spawn(.{ comp.Vigor{ .v = 1, .max = 3 }, tags.Dead{} });

    const sim = &res.sim;
    sim.elapsed = 1234.5;
    sim.tutorial_done = true;
    _ = res.random().int(u64);
    sim.reach_seen.insert(.RootCellar);
    sim.encounter = .{ .phase = .present, .id = 3, .remaining = 17.5, .stock = .{ 1, 2.5, 3, 4, 1, 1, 1 }, .visit = .{ -1, 2.5, 0, 1, 0, 0, -1 }, .sold = .{ 2, 0, 0, 0, 0, 0, 1 }, .bought = .{ 0, 3, 1, 0, 0, 0, 0 }, .level = .{ -2, 0, 4, 1, 0, -4, 0 } };
    sim.exchange = .{ .standing = true };
    sim.difficulty = .harsh;
    sim.log.now = 10;
    sim.log.push(.normal, "You wake alone. Cold. Hungry.");
    sim.log.now = 20.5;
    sim.log.push(.good, "Shelter raised \u{2014} at last.");
    var over: [logmod.max_len + 1]u8 = undefined;
    @memset(&over, 'x');
    sim.log.push(.warn, &over);
    sim.log.now = 30;
    sim.log.push(.danger, "\"Quoted\" and \\ escaped.");
    sim.log.now = 1234.5;
    res.states = .{ .current = .act_one };
    return e;
}

/// Every entity of `a` and `b` alike, component by component and tag by tag. A generator's list
/// points into its own catalog, so it is compared by its ids; `Holdings` by what it lists.
fn expectWorldsEqual(a: *const World, b: *const World) !void {
    var e: Entity = 0;
    while (e < @max(a.next_id, b.next_id)) : (e += 1) {
        inline for (@typeInfo(comp).@"struct".decl_names) |name| {
            const T = @field(comp, name);
            try testing.expectEqual(a.has(e, T), b.has(e, T));
            if (a.get(e, T)) |va| {
                const vb = b.get(e, T).?;
                if (T == comp.Generator) {
                    try testing.expectEqual(va.v.len, vb.v.len);
                    for (va.v, vb.v) |x, y| try testing.expectEqualStrings(x, y);
                } else if (T == comp.Holdings) {
                    try testing.expectEqualSlices(Entity, va.slice(), vb.slice());
                } else try testing.expect(std.meta.eql(va.*, vb.*));
            }
        }
        inline for (@typeInfo(tags).@"struct".decl_names) |name| {
            try testing.expectEqual(a.has(e, @field(tags, name)), b.has(e, @field(tags, name)));
        }
    }
}

fn expectSimsEqual(a: *Sim, b: *Sim) !void {
    try testing.expectEqual(a.elapsed, b.elapsed);
    try testing.expectEqual(a.tutorial_done, b.tutorial_done);
    try testing.expectEqual(a.prng.s, b.prng.s);
    try testing.expect(a.reach_seen.eql(b.reach_seen));
    try testing.expect(std.meta.eql(a.encounter, b.encounter));
    try testing.expect(std.meta.eql(a.merchant, b.merchant));
    try testing.expectEqual(a.exchange, b.exchange);
    try testing.expectEqual(a.population, b.population);
    try testing.expectEqual(a.difficulty, b.difficulty);
    try testing.expectEqual(a.log.pushed, b.log.pushed);
    try testing.expectEqual(a.log.now, b.log.now);
    try testing.expectEqual(a.log.head, b.log.head);
    try testing.expectEqual(a.log.count, b.log.count);
    for (0..a.log.count) |i| {
        const x = a.log.get(i);
        const y = b.log.get(i);
        try testing.expectEqualStrings(x.text(), y.text());
        try testing.expectEqual(x.tone, y.tone);
        try testing.expectEqual(x.at, y.at);
        try testing.expectEqual(x.refused, y.refused);
    }
    for (0..3) |_| try testing.expectEqual(a.prng.random().int(u64), b.prng.random().int(u64));
}

test "a run survives capture, ZON and apply exactly" {
    var res = Resources{ .catalog = try shipped() };
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    _ = seedRun(&res, &w);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try capture(a, &res, &w);
    try testing.expectEqual(@as(usize, 2), s.agents.len); // the player and the dead; the goods under the player
    try testing.expectEqual(@as(usize, 5), s.agents[0].goods.?.len);
    try testing.expect(s.agents[1].goods == null); // no agent
    const text = try encode(a, &s);
    // Goods by their tags' names, the run's recipe by id, nothing a definition sets.
    try testing.expect(std.mem.indexOf(u8, text, "\"Sandals\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"make_rope_bag\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "decay") == null);
    const back = try decode(a, try a.dupeSentinel(u8, text, 0));

    var res2 = Resources{ .catalog = try shipped() };
    defer res2.catalog.deinit();
    var w2 = try World.init(testing.allocator);
    defer w2.deinit();
    _ = spawnPlayer(&w2); // what the load replaces
    res2.states.set(.act_one);
    const report = apply(&res2, &w2, &back);
    try testing.expectEqual(@as(u32, 0), report.dropped);
    try testing.expectEqual(w.next_id, w2.next_id);
    try expectWorldsEqual(&w, &w2);
    try expectSimsEqual(&res.sim, &res2.sim);
    try testing.expectEqual(GameState.act_one, res2.states.current);
    try testing.expectEqual(@as(?GameState, null), res2.states.next);
}

test "the run's difficulty survives a save; a file written without it loads as temperate" {
    var res = Resources{ .catalog = try shipped(), .states = .{ .current = .act_one } };
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    _ = spawnPlayer(&w);
    res.sim.difficulty = .barren;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try encode(a, &(try capture(a, &res, &w)));
    try testing.expect(std.mem.indexOf(u8, text, ".difficulty = .barren") != null);
    var res2 = Resources{ .catalog = try shipped() };
    defer res2.catalog.deinit();
    var w2 = try World.init(testing.allocator);
    defer w2.deinit();
    _ = apply(&res2, &w2, &(try decode(a, try a.dupeSentinel(u8, text, 0))));
    try testing.expectEqual(res_mod.Difficulty.barren, res2.sim.difficulty);
    try testing.expectEqual(res_mod.Difficulty.barren, res2.requested.difficulty); // asked for too

    // A version-3 file from before the field: the terms every run had then.
    const old =
        \\.{ .version = 3, .state = .act_one,
        \\   .sim = .{ .elapsed = 0, .tutorial_done = false, .prng = .{ 1, 2, 3, 4 }, .reach_seen = .{}, .encounter = .{}, .merchant = .{}, .exchange = .{}, .population = 48, .neighbours = .{}, .log = .{} },
        \\   .agents = .{} }
    ;
    _ = apply(&res2, &w2, &(try decode(a, try a.dupeSentinel(u8, old, 0))));
    try testing.expectEqual(res_mod.Difficulty.temperate, res2.sim.difficulty);
    try testing.expectEqual(res_mod.Difficulty.temperate, res2.requested.difficulty);
}

test "an older file's neighbour book is passed over: the run loads, and a capture writes none" {
    var res = Resources{ .catalog = try shipped() };
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old =
        \\.{ .version = 6, .state = .act_two,
        \\   .sim = .{ .elapsed = 0, .tutorial_done = false, .prng = .{ 1, 2, 3, 4 }, .reach_seen = .{}, .encounter = .{}, .merchant = .{}, .exchange = .{}, .population = 48, .log = .{},
        \\       .neighbours = .{
        \\           .agents = .{ .{ .first = 1, .trade = .fisher, .sells = .{ 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .coin = 22 } },
        \\           .sell_posts = .{ .{}, .{ .qty = 2, .price = 5 } },
        \\           .act_one = .{ .{ .id = "sandals", .qty = 1 } },
        \\           .history = .{ .{ .item = 0, .coin = 4 } },
        \\           .seeded = true,
        \\       } },
        \\   .agents = .{} }
    ;
    try testing.expectEqual(@as(u32, 0), apply(&res, &w, &(try decode(a, try a.dupeSentinel(u8, old, 0)))).dropped);
    try testing.expectEqual(GameState.act_two, res.states.current);
    const text = try encode(a, &(try capture(a, &res, &w)));
    try testing.expect(std.mem.indexOf(u8, text, "neighbours") == null);
}

test "an older file's balances and buildings load; a name or an id the roster no longer has is dropped and counted" {
    var res = Resources{ .catalog = try shipped() };
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old =
        \\.{ .version = 6, .state = .act_one,
        \\   .sim = .{ .elapsed = 0, .tutorial_done = false, .prng = .{ 1, 2, 3, 4 }, .reach_seen = .{ "gone_too", "RootCellar", "Sandals" }, .encounter = .{}, .merchant = .{}, .exchange = .{}, .population = 48, .log = .{} },
        \\   .agents = .{ .{
        \\       .tags = .{.Player},
        \\       .vigor = .{},
        \\       .food = .{ .v = 11.6, .quality = 1, .spoils = 0.1 },
        \\       .biomass = .{ .v = 31 },
        \\       .coin = .{ .v = 4 },
        \\       .granted = .{ .vigor_ceiling = 1, .food_quality = 0, .spoil_scale = 0.5 },
        \\       .verbs = .{ "forage", "no_such_verb" },
        \\       .goods = .{ .{ .id = "Sandals", .count = 1 }, .{ .id = "sandals", .count = 3 }, .{ .id = "Shack", .count = 1, .run = .{ .attached = "no_such_recipe", .mode = .on, .progress = 2 } } },
        \\       .buildings = .{ .{ .id = "FarmBed", .count = 1 }, .{ .id = "root_cellar", .count = 1 } },
        \\       .busy = .{ .doing = .{ .labor = "no_such_verb" }, .total = 1, .remaining = 1, .quality = 1 },
        \\   } } }
    ;
    const report = apply(&res, &w, &(try decode(a, try a.dupeSentinel(u8, old, 0))));
    // An older id for the sandals and the cellar, the Shack's recipe, the reach entry and the work;
    // the balances, the granted record and the verbs are passed over.
    try testing.expectEqual(@as(u32, 5), report.dropped);
    try testing.expect(w.has(0, tags.Player) and w.has(0, comp.Holdings));
    try testing.expectEqual(@as(f32, 1), holdings.amount(&w, 0, .Sandals));
    try testing.expectEqual(@as(f32, 1), holdings.amount(&w, 0, .FarmBed)); // a building kept apart, placed as a good
    const run = w.get(holdings.find(&w, 0, .Shack).?, comp.GeneratorRun).?;
    try testing.expectEqual(comp.GeneratorRun{ .attached = null, .mode = .on, .progress = 0 }, run.*);
    try testing.expect(!w.has(0, comp.Busy));
    try testing.expect(res.sim.reach_seen.contains(.RootCellar));
    try testing.expect(!res.sim.reach_seen.contains(.Sandals)); // a good has no reach
    const text = try encode(a, &(try capture(a, &res, &w)));
    for ([_][]const u8{ "granted", "biomass", "verbs", "buildings" }) |gone| try testing.expect(std.mem.indexOf(u8, text, gone) == null);
}

test "a version-3 file's labor in progress loads and goes on" {
    var res = Resources{ .catalog = try shipped(), .states = .{ .current = .act_one } };
    defer res.catalog.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old =
        \\.{ .version = 3, .state = .act_one,
        \\   .sim = .{ .elapsed = 0, .tutorial_done = false, .prng = .{ 1, 2, 3, 4 }, .reach_seen = .{}, .encounter = .{}, .merchant = .{}, .exchange = .{}, .population = 48, .neighbours = .{}, .log = .{} },
        \\   .agents = .{ .{ .busy = .{ .doing = .{ .labor = "forage" }, .total = 4, .remaining = 2, .quality = 1 } } } }
    ;
    var w3 = try World.init(testing.allocator);
    defer w3.deinit();
    try testing.expectEqual(@as(u32, 0), apply(&res, &w3, &(try decode(a, try a.dupeSentinel(u8, old, 0)))).dropped);
    try testing.expect(w3.get(0, comp.Busy).?.isLabor("forage"));
}

test "a version-2 file's generator records are passed over; a capture writes none" {
    var res = Resources{ .catalog = try shipped() };
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const src =
        \\.{ .version = 2, .state = .act_one,
        \\   .sim = .{ .elapsed = 0, .tutorial_done = false, .prng = .{ 1, 2, 3, 4 }, .reach_seen = .{}, .encounter = .{ .phase = .present, .id = 2, .stock = .{ 8, 20, 1, 0 } }, .merchant = .{}, .exchange = .{}, .population = 48, .neighbours = .{}, .log = .{} },
        \\   .agents = .{ .{ .generators = .{
        \\       .{ .id = "wire_snares", .off = true },
        \\       .{ .id = "farm_bed", .progress = 2.5, .off = false },
        \\       .{ .id = "coop", .mode = .auto },
        \\   } } } }
    ;
    const old = try decode(a, try a.dupeSentinel(u8, src, 0));
    try testing.expectEqual(@as(u32, 0), apply(&res, &w, &old).dropped);
    try testing.expect(!w.has(0, comp.GeneratorRun));
    // Its encounter, written before the net, gloves and cookpot, loads with them at zero.
    try testing.expectEqual(@as(f32, 20), market.stockOf(&res.sim.encounter, .biomass));
    try testing.expectEqual(@as(f32, 0), market.stockOf(&res.sim.encounter, .whetstone));
    try testing.expectEqual(@as(f32, 0), market.stockOf(&res.sim.encounter, .cookpot));

    const text = try encode(a, &(try capture(a, &res, &w)));
    try testing.expect(std.mem.indexOf(u8, text, ".generators") == null);
}

test "write then read through a directory; peek gives the act, the day and the people" {
    var res = Resources{ .catalog = try shipped() };
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    _ = seedRun(&res, &w);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const s = try capture(arena.allocator(), &res, &w);
    try save_file.write(testing.io, tmp.dir, "slot1.zon", testing.allocator, &s);
    try save_file.write(testing.io, tmp.dir, "slot1.zon", testing.allocator, &s); // over an existing file

    var loaded = try save_file.read(testing.io, tmp.dir, "slot1.zon", testing.allocator);
    defer loaded.deinit();
    var res2 = Resources{ .catalog = try shipped() };
    defer res2.catalog.deinit();
    var w2 = try World.init(testing.allocator);
    defer w2.deinit();
    _ = apply(&res2, &w2, &loaded.save);
    try expectWorldsEqual(&w, &w2);
    try expectSimsEqual(&res.sim, &res2.sim);

    // 1234.5 game-seconds at 20 a day is day 62; Act I is one person.
    const got = save_file.peek(testing.io, tmp.dir, "slot1.zon", testing.allocator, &res.config).?;
    try testing.expectEqual(save_file.Summary{ .act = 1, .day = 62, .people = 1 }, got);
}

test "SaveRun writes the slot it names, and LoadRun reads it back into an equal run" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var res = try keeping(tmp.dir);
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    _ = seedRun(&res, &w);
    _ = res.events.writer(events.SaveRun).push(.{ .slot = 1 });
    ecs.run(&w, &res, save_run);
    try testing.expectEqual(@as(?events.Saved, .{ .slot = 1 }), try only(&res, events.Saved));
    try tmp.dir.access(testing.io, res_mod.saves.slotFile(1), .{});

    var res2 = try keeping(tmp.dir);
    defer res2.catalog.deinit();
    var w2 = try World.init(testing.allocator);
    defer w2.deinit();
    _ = spawnPlayer(&w2); // what the load replaces
    res2.states.set(.act_two);
    _ = res2.events.writer(events.LoadRun).push(.{ .slot = 1 });
    ecs.run(&w2, &res2, load_run);
    try testing.expectEqual(@as(?events.Loaded, .{ .slot = 1, .dropped = 0 }), try only(&res2, events.Loaded));
    try expectWorldsEqual(&w, &w2);
    try expectSimsEqual(&res.sim, &res2.sim);
    try testing.expectEqual(GameState.act_one, res2.states.current);
    try testing.expectEqual(@as(?GameState, null), res2.states.next);
}

test "a SaveRun the run cannot take writes nothing and is refused" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var res = try keeping(tmp.dir);
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    _ = spawnPlayer(&w);
    // On the title, then in an act with a transition pending.
    _ = res.events.writer(events.SaveRun).push(.{ .slot = 0 });
    ecs.run(&w, &res, save_run);
    res.states = .{ .current = .act_one };
    res.states.set(.act_two);
    _ = res.events.writer(events.SaveRun).push(.{ .slot = 0 });
    ecs.run(&w, &res, save_run);

    var cursor: u64 = 0;
    const refusals = res.events.readerAt(events.Refused, &cursor);
    const refused = events.Refused{ .agent = null, .event = .{ .save_run = 0 }, .reason = .cannot_save };
    try testing.expectEqual(refused, refusals.next().?);
    try testing.expectEqual(refused, refusals.next().?);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Saved));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, res_mod.saves.slotFile(0), .{}));
}

test "a LoadRun of an empty slot is refused and leaves the run as it was" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var res = try keeping(tmp.dir);
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = seedRun(&res, &w);
    const next_id = w.next_id;
    res.time.dt = 0.05;
    _ = res.events.writer(events.SetRation).push(.{ .agent = e, .rate = 2 });
    _ = res.events.writer(events.LoadRun).push(.{ .slot = 2 });
    ecs.run(&w, &res, load_run);
    try testing.expectEqual(@as(?events.Refused, .{ .agent = null, .event = .{ .load_run = 2 }, .reason = .read_failed }), try only(&res, events.Refused));
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Loaded));
    try testing.expectEqual(next_id, w.next_id);
    try testing.expectEqual(@as(f32, 7.3), w.get(e, comp.Vigor).?.v);
    try testing.expectEqual(@as(f32, 1234.5), res.sim.elapsed);
    try testing.expectEqual(GameState.act_one, res.states.current);
    try testing.expectEqual(@as(f32, 0.05), res.time.dt);
    try testing.expectEqual(@as(usize, 1), res.events.len(events.SetRation)); // the run's events stand
}

test "after a load no handler reads an event written before it" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var res = try keeping(tmp.dir);
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = seedRun(&res, &w);
    const rate = w.get(e, comp.Metabolism).?.rate;
    _ = res.events.writer(events.SaveRun).push(.{ .slot = 0 });
    ecs.run(&w, &res, save_run);

    // An event of the run the load replaces, naming its player by the id the loaded player
    // takes too.
    res.time.dt = 0.05;
    _ = res.events.writer(events.SetRation).push(.{ .agent = e, .rate = 2 });
    _ = res.events.writer(events.LoadRun).push(.{ .slot = 0 });
    ecs.run(&w, &res, load_run);
    ecs.run(&w, &res, ration.ration);
    try testing.expect(w.has(e, tags.Player));
    try testing.expectEqual(rate, w.get(e, comp.Metabolism).?.rate);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.SetRation));
    try testing.expectEqual(@as(usize, 0), res.events.len(events.Saved)); // an event from before goes too
    try testing.expectEqual(@as(usize, 1), res.events.len(events.Loaded));
    try testing.expectEqual(@as(f32, 0), res.time.dt); // and the tick spends no time
}
