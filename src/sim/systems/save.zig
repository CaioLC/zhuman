//! `save` — the run's save and load: the handlers of `RunSave` and `RunLoad`, the run made into
//! the shape of its save file (`save_file.zig`) and back, and the list of what each slot holds.
//!
//! `save_run` and `load_run` handle `RunSave` and `RunLoad`; `capture` and `apply` turn the run
//! into a `Save` and back. `list_slots` reads the saves folder into `SaveSlots`. The three run in
//! `tick`, before the schedule's sets.
//!
//! A load drops every event written before it, because those name entities of a run that is
//! gone. A record naming a name or an id the roster no longer has is dropped and counted.

const std = @import("std");
const comp = @import("../components.zig");
const tags = @import("../tags.zig");
const roster = @import("../formats/roster.zig");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const res_mod = @import("../res.zig");
const logmod = @import("../kernel/log.zig");
const save_file = @import("../formats/save_file.zig");
const holdings = @import("../queries/holdings.zig");
const GameState = @import("../state.zig").GameState;
const States = @import("../state.zig").States;

const Allocator = std.mem.Allocator;
const World = ecs.World;
const Entity = ecs.Entity;
const Resources = res_mod.Resources;
const Catalog = roster.Catalog;
const Disk = res_mod.Disk;
const Time = res_mod.Time;
const Log = res_mod.Log;
const Random = res_mod.Random;
const Settings = res_mod.Settings;
const Config = res_mod.Config;
const SaveSlots = res_mod.SaveSlots;
const saves = save_file.saves;
const Why = events.RunSaveFailure.Why;
const Save = save_file.Save;
const AgentSave = save_file.AgentSave;
const SimSave = save_file.SimSave;
const GoodSave = save_file.GoodSave;
const RunSave = save_file.RunSave;
const LineSave = save_file.LineSave;
const Report = save_file.Report;
const Tag = ecs.Tag;
const plain = save_file.plain;
const version = save_file.version;

/// Whether the run can be saved now: it is in an act, and no transition is pending.
fn canSave(states: *const States) bool {
    const in_act = switch (states.current) {
        .act_one, .act_two, .act_three => true,
        .title, .game_over => false,
    };
    return in_act and states.next == null;
}

/// Read `RunSave` and write the run to each slot asked for, answering each with `RunSaveSuccess`,
/// or with `RunSaveFailure`: `cannot_save` when the run cannot be saved now (`canSave`) or there
/// is nowhere to save it (no saves folder, no such slot), `write_failed` when
/// the file could not be written, the slot holding what it held.
pub fn save_run(
    w: *const World,
    res: Saved,
    run_saves: ecs.EventReader(events.RunSave, .save),
    saved: ecs.EventWriter(events.RunSaveSuccess),
    failed: ecs.EventWriter(events.RunSaveFailure),
) void {
    while (run_saves.next()) |it| {
        if (writeRun(w, res, it.slot)) |why| {
            _ = failed.push(.{ .slot = it.slot, .why = why });
        } else _ = saved.push(.{ .slot = it.slot });
    }
}

/// What a save reads: the doors to the disk, the roster its goods are named against, and the
/// resource groups the file holds.
const Saved = ecs.Res(.{ Disk, Catalog, States, Time, Log, Random, Settings });

/// Capture the run and write it to slot `slot`: null once it is written, else why it was not. It
/// works in the world's allocator.
fn writeRun(w: *const World, res: Saved, slot: u8) ?Why {
    const disk: *const Disk, const cat: *const Catalog, const states: *const States, const time: *const Time, const log: *const Log, const random: *const Random, const settings: *const Settings = res.get();
    const host = disk.io orelse return .cannot_save;
    const dir = disk.saves_dir orelse return .cannot_save;
    if (slot >= saves.slot_count or !canSave(states)) return .cannot_save;
    const gpa = w.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const written = if (capture(arena.allocator(), w, cat, states, time, log, random, settings)) |s| save_file.write(host, dir, saves.slotFile(slot), gpa, &s) else |err| err;
    written catch |err| {
        std.log.err("save to slot {d} failed: {s}", .{ slot + 1, @errorName(err) });
        return .write_failed;
    };
    return null;
}

/// Read what each slot's file holds into the slot list (`SaveSlots`): once, when there is a saves
/// folder, and again after every `RunSaveSuccess`. A missing file is an empty slot; one that cannot
/// be read, or holds another version, is an empty slot and a warning. It works in the world's
/// allocator.
pub fn list_slots(
    w: *const World,
    res: ecs.Res(.{ Disk, Config }),
    res_mut: ecs.ResMut(.{SaveSlots}),
    saved: ecs.EventReader(events.RunSaveSuccess, .slots),
) void {
    const disk: *const Disk, const cfg: *const Config = res.get();
    const list: *SaveSlots = res_mut.get();
    var stale = !list.listed;
    while (saved.next()) |_| stale = true;
    if (!stale) return;
    const host = disk.io orelse return;
    const dir = disk.saves_dir orelse return;
    for (&list.slots, 0..) |*slot, i| {
        const name = saves.slotFile(i);
        slot.* = null;
        dir.access(host, name, .{}) catch |err| {
            if (err != error.FileNotFound) std.log.warn("save {s}: {s}", .{ name, @errorName(err) });
            continue;
        };
        slot.* = save_file.peek(host, dir, name, w.allocator, cfg) orelse {
            std.log.warn("save {s} could not be read, or is of another version; the slot shows empty", .{name});
            continue;
        };
    }
    list.listed = true;
}

/// Read `RunLoad` and replace the run with the save in the slot asked for (the last, when several
/// were), answering `RunLoadSuccess`, or `RunLoadFailure` when the slot's file cannot be read, the
/// run left as it was. A load drops every event written before it and stills the tick's time
/// (`time.dt`), so nothing after it reads the run that is gone and the run begins as it was saved.
pub fn load_run(
    w: *World,
    res: ecs.Res(.{ Disk, Catalog }),
    res_mut: ecs.ResMut(.{ States, Time, Log, Random, Settings, ecs.Events }),
    run_loads: ecs.EventReader(events.RunLoad, .load),
    loaded: ecs.EventWriter(events.RunLoadSuccess),
    failed: ecs.EventWriter(events.RunLoadFailure),
) void {
    const disk: *const Disk, const cat: *const Catalog = res.get();
    const states: *States, const time: *Time, const log: *Log, const random: *Random, const settings: *Settings, const store: *ecs.Events = res_mut.get();
    var asked: ?u8 = null;
    while (run_loads.next()) |it| asked = it.slot;
    const slot = asked orelse return;
    var file = readSlot(disk, w.allocator, slot) orelse {
        _ = failed.push(.{ .slot = slot });
        return;
    };
    defer file.deinit();
    const report = apply(w, cat, states, time, log, random, settings, &file.save);
    // Opening the store twice expires every event written before now; a reader's cursor stays
    // valid by the store's own rule.
    store.update();
    store.update();
    time.dt = 0;
    _ = loaded.push(.{ .slot = slot, .dropped = report.dropped });
}

/// The save in slot `slot`, or null when there is none to read: no saves folder or no such slot,
/// no file in it, or one that does not read as a save. The failure is logged.
fn readSlot(disk: *const Disk, gpa: Allocator, slot: u8) ?save_file.Loaded {
    const host = disk.io orelse return null;
    const dir = disk.saves_dir orelse return null;
    if (slot >= saves.slot_count) return null;
    return save_file.read(host, dir, saves.slotFile(slot), gpa) catch |err| {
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

/// The definition the holding `e` was spawned from: the one of `cat` whose tag it carries, or
/// null.
fn definitionOf(w: *const World, cat: *const roster.Catalog, e: Entity) ?*const roster.GoodDef {
    for (cat.goods) |*g| {
        const carries = switch (roster.tag_of(g)) {
            inline else => |t| w.has(e, ecs.TagType(t)),
        };
        if (carries) return g;
    }
    return null;
}

/// The slot of recipe `id` in a generator's list, or null when it lists no such recipe.
fn slotOf(gen: *const comp.Generator, id: []const u8) ?u8 {
    for (gen.v, 0..) |listed, i| {
        if (std.mem.eql(u8, listed, id)) return std.math.cast(u8, i);
    }
    return null;
}

/// The run as a `Save`, every string and slice allocated in `arena`.
fn capture(arena: Allocator, w: *const World, cat: *const Catalog, states: *const States, time: *const Time, log: *const Log, random: *const Random, settings: *const Settings) !Save {
    var agents: std.ArrayList(AgentSave) = .empty;
    var held: std.ArrayList(std.ArrayList(GoodSave)) = .empty;
    // Each entity's record, by its id, so a holding finds its holder's.
    const record = try arena.alloc(?usize, w.next_id);
    @memset(record, null);
    var e: Entity = 0;
    while (e < w.next_id) : (e += 1) {
        // A holding is saved under its holder.
        if (!alive(w, e) or w.has(e, comp.Owner)) continue;
        record[e] = agents.items.len;
        try agents.append(arena, try captureAgent(arena, w, e));
        try held.append(arena, .empty);
    }
    e = 0;
    while (e < w.next_id) : (e += 1) {
        const owner = w.get(e, comp.Owner) orelse continue;
        if (owner.holder >= w.next_id) continue;
        const i = record[owner.holder] orelse continue;
        if (agents.items[i].goods == null) continue; // held by no agent
        const def = definitionOf(w, cat, e) orelse continue;
        try held.items[i].append(arena, .{ .id = @tagName(roster.tag_of(def)), .count = owner.amount, .run = try captureRun(arena, w, e) });
    }
    for (agents.items, held.items) |*a, list| {
        if (a.goods != null) a.goods = list.items;
    }
    return .{ .version = version, .state = states.current, .sim = try captureSim(arena, time, log, random, settings), .agents = agents.items };
}

/// One record, its holdings left to `capture`: an agent's `goods` is set empty here.
fn captureAgent(arena: Allocator, w: *const World, e: Entity) !AgentSave {
    var a: AgentSave = .{};
    var tag_list: std.ArrayList(Tag) = .empty;
    inline for (@typeInfo(Tag).@"enum".field_names) |name| {
        if (w.has(e, @field(tags, name))) try tag_list.append(arena, @field(Tag, name));
    }
    a.tags = tag_list.items;
    inline for (plain) |p| {
        if (w.get(e, p[1])) |v| @field(a, p[0]) = v.*;
    }
    if (w.has(e, comp.Holdings)) a.goods = &.{};
    if (w.get(e, comp.Busy)) |b| {
        a.busy = .{
            .doing = switch (b.doing) {
                .labor => |*id| .{ .labor = try arena.dupe(u8, id.slice()) },
                .build => |*id| .{ .build = try arena.dupe(u8, id.slice()) },
            },
            .total = b.total,
            .remaining = b.remaining,
        };
    }
    return a;
}

/// The run of generator `e`, its attached recipe by id; null when it has none.
fn captureRun(arena: Allocator, w: *const World, e: Entity) !?RunSave {
    const run = w.get(e, comp.GeneratorRun) orelse return null;
    var out = RunSave{ .mode = run.mode, .progress = run.progress };
    if (run.attached) |slot| if (w.get(e, comp.Generator)) |gen| {
        if (slot < gen.v.len) out.attached = try arena.dupe(u8, gen.v[slot]);
    };
    return out;
}

/// The run's resources as the file holds them: the clock, the log's lines oldest first, the
/// stream of chance and the difficulty.
fn captureSim(arena: Allocator, time: *const Time, log: *const Log, random: *const Random, settings: *const Settings) !SimSave {
    const lines = try arena.alloc(LineSave, log.count);
    for (lines, 0..) |*l, k| {
        const entry = log.get(log.count - 1 - k);
        l.* = .{ .text = try arena.dupe(u8, entry.text()), .tone = entry.tone, .at = entry.at, .refused = entry.refused };
    }
    return .{
        .elapsed = time.elapsed,
        .prng = random.prng.s,
        .log = .{ .pushed = log.pushed, .now = log.now, .lines = lines },
        .difficulty = settings.difficulty,
    };
}

/// Replace the run with `s`: empty the world and spawn each record afresh, resolving every name
/// and id against the roster `cat`; put back the clock, the log, the stream of chance and the
/// difficulty, an older file's tutorial flag, population, neighbour book, reach list, merchant and
/// Exchange passed over; set the state. The state is written directly, never requested through
/// `States.set`: a transition would run its `on_enter`, and entering Act I begins a new run. A
/// body's `Condition` is not in the file: the `condition` system gives it back from its vigor.
fn apply(w: *World, cat: *const Catalog, states: *States, time: *Time, log: *Log, random: *Random, settings: *Settings, s: *const Save) Report {
    var report: Report = .{};
    w.clear();
    for (s.agents) |*a| {
        if (w.next_id >= ecs.MAX_ENTITIES) break;
        applyAgent(w, cat, a, &report);
    }
    applySim(time, log, random, settings, &s.sim);
    states.* = .{ .current = s.state, .next = null };
    return report;
}

fn applyAgent(w: *World, cat: *const roster.Catalog, a: *const AgentSave, report: *Report) void {
    const e = w.spawn(.{});
    for (a.tags) |t| switch (t) {
        inline else => |k| {
            const T = ecs.TagType(k);
            if (!w.has(e, T)) w.add(e, T{});
        },
    };
    inline for (plain) |p| {
        if (@field(a, p[0])) |v| w.add(e, v);
    }
    // An agent: what it holds, an older file's buildings among it.
    if (a.goods != null or a.buildings != null) {
        w.add(e, comp.Holdings{});
        for ([_]?[]const GoodSave{ a.goods, a.buildings }) |maybe| for (maybe orelse &.{}) |*r| {
            applyHolding(w, cat, e, r, report);
        };
    }
    if (a.busy) |b| {
        const id = switch (b.doing) {
            .labor, .build => |named| named,
        };
        if (roster.find_recipe(cat, id)) |r| {
            w.add(e, comp.Busy{
                .doing = switch (b.doing) {
                    .labor => .{ .labor = roster.id_of(r) },
                    .build => .{ .build = roster.id_of(r) },
                },
                .total = b.total,
                .remaining = b.remaining,
            });
        } else report.dropped += 1;
    }
}

/// Spawn `holder`'s holding `r` from its definition, with its amount and a generator's run; a
/// name listed twice adds to the first.
fn applyHolding(w: *World, cat: *const roster.Catalog, holder: Entity, r: *const GoodSave, report: *Report) void {
    const def = roster.find_good_named(cat, r.id) orelse {
        report.dropped += 1;
        return;
    };
    const t = roster.tag_of(def);
    if (holdings.find(w, holder, t)) |g| {
        w.get(g, comp.Owner).?.amount += r.count;
        return;
    }
    if (w.next_id >= ecs.MAX_ENTITIES) {
        report.dropped += 1;
        return;
    }
    const g = switch (t) {
        inline else => |k| roster.spawn_good(w, cat, ecs.TagType(k), holder, r.count),
    } orelse return;
    const run = r.run orelse return;
    const gen = w.get(g, comp.Generator) orelse return;
    // The recipe attached, by id; one the building no longer lists is dropped, and the cycle
    // toward it with it.
    var attached: ?u8 = null;
    if (run.attached) |id| {
        attached = slotOf(gen, id);
        if (attached == null) report.dropped += 1;
    }
    const kept = run.attached == null or attached != null;
    w.add(g, comp.GeneratorRun{ .attached = attached, .mode = run.mode, .progress = if (kept) run.progress else 0 });
}

fn applySim(time: *Time, log: *Log, random: *Random, settings: *Settings, s: *const SimSave) void {
    time.elapsed = s.elapsed;
    random.prng.s = s.prng;
    settings.difficulty = s.difficulty;

    // Each line pushed back in order, at its own time, then flagged as it was.
    log.* = .{};
    for (s.log.lines) |l| {
        log.now = l.at;
        log.push(l.tone, l.text);
        log.entries[(log.head + logmod.capacity - 1) % logmod.capacity].refused = l.refused;
    }
    log.pushed = @max(s.log.pushed, log.pushed);
    log.now = s.log.now;
}

// ============================ Tests =====================================================

const testing = std.testing;
const Id = @import("../kernel/text.zig").Id;
const encode = save_file.encode;
const decode = save_file.decode;

fn shipped() !roster.Catalog {
    return roster.load(testing.allocator, roster.shipped, null);
}

/// Resources over the shipped roster that save to and load from `dir`, the store opened.
fn keeping(dir: std.Io.Dir) !Resources {
    var res = Resources{ .catalog = try shipped(), .disk = .{ .io = testing.io, .saves_dir = dir } };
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
    return w.spawn(.{ comp.Vigor{}, comp.Condition.well, comp.Metabolism{}, comp.Holdings{}, tags.Player{} });
}

/// `capture` over the groups of `res`.
fn captureOf(arena: Allocator, res: *const Resources, w: *const World) !Save {
    return capture(arena, w, &res.catalog, &res.states, &res.time, &res.log, &res.random, &res.settings);
}

/// `apply` over the groups of `res`.
fn applyTo(res: *Resources, w: *World, s: *const Save) Report {
    return apply(w, &res.catalog, &res.states, &res.time, &res.log, &res.random, &res.settings, s);
}

/// An Act I run with a little of everything: goods, one spent to zero, a generator with its run, a
/// build in progress, a second entity with a tag, a clock, a stream drawn from, and a log with lines.
fn seedRun(res: *Resources, w: *World) Entity {
    const cat = &res.catalog;
    const e = spawnPlayer(w);
    _ = roster.spawn_good(w, cat, tags.Sandals, e, 2);
    _ = roster.spawn_good(w, cat, tags.Berries, e, 6.5);
    _ = roster.spawn_good(w, cat, tags.Hatchet, e, 0); // spent, kept at zero
    _ = roster.spawn_good(w, cat, tags.Shack, e, 1);
    w.add(holdings.find(w, e, .Shack).?, comp.GeneratorRun{ .attached = 1, .mode = .auto, .progress = 3.5 });
    _ = roster.spawn_good(w, cat, tags.FarmBed, e, 1);
    w.add(e, comp.Busy{ .doing = .{ .build = Id.of("make_root_cellar").? }, .total = 5, .remaining = 2.125 });
    w.get(e, comp.Vigor).?.v = 7.3;

    _ = w.spawn(.{ comp.Vigor{ .v = 1, .max = 3 }, tags.Dead{} });

    res.time.elapsed = 1234.5;
    _ = res.random.random().int(u64);
    res.settings.difficulty = .harsh;
    const log = &res.log;
    log.now = 10;
    log.push(.normal, "You wake alone. Cold. Hungry.");
    log.now = 20.5;
    log.push(.good, "Shelter raised \u{2014} at last.");
    var over: [logmod.max_len + 1]u8 = undefined;
    @memset(&over, 'x');
    log.push(.warn, &over);
    log.now = 30;
    log.push(.danger, "\"Quoted\" and \\ escaped.");
    log.now = 1234.5;
    res.states = .{ .current = .act_one };
    return e;
}

/// Every entity of `a` and `b` alike, component by component and tag by tag. A generator's list
/// points into its own catalog, so it is compared by its ids; `Holdings` by what it lists. A
/// `Condition` is passed over: a load leaves it to the `condition` system.
fn expectWorldsEqual(a: *const World, b: *const World) !void {
    var e: Entity = 0;
    while (e < @max(a.next_id, b.next_id)) : (e += 1) {
        inline for (@typeInfo(comp).@"struct".decl_names) |name| {
            const T = @field(comp, name);
            if (T == comp.Condition) continue;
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

/// The resource groups a save holds, alike in `a` and `b`.
fn expectRunsEqual(a: *Resources, b: *Resources) !void {
    try testing.expectEqual(a.time.elapsed, b.time.elapsed);
    try testing.expectEqual(a.random.prng.s, b.random.prng.s);
    try testing.expectEqual(a.settings.difficulty, b.settings.difficulty);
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
    for (0..3) |_| try testing.expectEqual(a.random.random().int(u64), b.random.random().int(u64));
}

test "canSave is false off an act and with a transition pending" {
    var states = States{};
    try testing.expect(!canSave(&states)); // title
    states = .{ .current = .game_over };
    try testing.expect(!canSave(&states));
    states = .{ .current = .act_one };
    try testing.expect(canSave(&states));
    states.set(.act_two);
    try testing.expect(!canSave(&states));
    states = .{ .current = .act_three };
    try testing.expect(canSave(&states));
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
    const s = try captureOf(a, &res, &w);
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
    const report = applyTo(&res2, &w2, &back);
    try testing.expectEqual(@as(u32, 0), report.dropped);
    try testing.expectEqual(w.next_id, w2.next_id);
    try expectWorldsEqual(&w, &w2);
    try expectRunsEqual(&res, &res2);
    try testing.expectEqual(GameState.act_one, res2.states.current);
    try testing.expectEqual(@as(?GameState, null), res2.states.next);
}

test "the run's difficulty survives a save and becomes the setting on a load; a file written without it loads as temperate" {
    var res = Resources{ .catalog = try shipped(), .states = .{ .current = .act_one } };
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    _ = spawnPlayer(&w);
    res.settings.difficulty = .barren;

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try encode(a, &(try captureOf(a, &res, &w)));
    try testing.expect(std.mem.indexOf(u8, text, ".difficulty = .barren") != null);
    var res2 = Resources{ .catalog = try shipped() };
    defer res2.catalog.deinit();
    var w2 = try World.init(testing.allocator);
    defer w2.deinit();
    _ = applyTo(&res2, &w2, &(try decode(a, try a.dupeSentinel(u8, text, 0))));
    try testing.expectEqual(res_mod.Difficulty.barren, res2.settings.difficulty);

    // A version-3 file from before the field: the terms every run had then.
    const old =
        \\.{ .version = 3, .state = .act_one,
        \\   .sim = .{ .elapsed = 0, .tutorial_done = false, .prng = .{ 1, 2, 3, 4 }, .reach_seen = .{}, .encounter = .{}, .merchant = .{}, .exchange = .{}, .population = 48, .neighbours = .{}, .log = .{} },
        \\   .agents = .{} }
    ;
    _ = applyTo(&res2, &w2, &(try decode(a, try a.dupeSentinel(u8, old, 0))));
    try testing.expectEqual(res_mod.Difficulty.temperate, res2.settings.difficulty);
}

test "an older file's tutorial flag, population, neighbour book, reach list, merchant and Exchange are passed over: the run loads, and a capture writes none" {
    var res = Resources{ .catalog = try shipped() };
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const old =
        \\.{ .version = 6, .state = .act_two,
        \\   .sim = .{ .elapsed = 0, .tutorial_done = false, .prng = .{ 1, 2, 3, 4 }, .reach_seen = .{ "RootCellar", "gone_too" }, .encounter = .{},
        \\       .merchant = .{ .present = false, .id = 3, .remaining = 12.5, .taken = .{ 0, 2, 0 }, .level = .{ 1, 0, -1 } }, .exchange = .{ .standing = true }, .population = 48, .log = .{},
        \\       .neighbours = .{
        \\           .agents = .{ .{ .first = 1, .trade = .fisher, .sells = .{ 4, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0 }, .coin = 22 } },
        \\           .sell_posts = .{ .{}, .{ .qty = 2, .price = 5 } },
        \\           .act_one = .{ .{ .id = "sandals", .qty = 1 } },
        \\           .history = .{ .{ .item = 0, .coin = 4 } },
        \\           .seeded = true,
        \\       } },
        \\   .agents = .{} }
    ;
    try testing.expectEqual(@as(u32, 0), applyTo(&res, &w, &(try decode(a, try a.dupeSentinel(u8, old, 0)))).dropped);
    try testing.expectEqual(GameState.act_two, res.states.current);
    const text = try encode(a, &(try captureOf(a, &res, &w)));
    for ([_][]const u8{ "tutorial_done", "population", "neighbours", "reach_seen", "merchant", "exchange" }) |gone| try testing.expect(std.mem.indexOf(u8, text, gone) == null);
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
    const report = applyTo(&res, &w, &(try decode(a, try a.dupeSentinel(u8, old, 0))));
    // An older id for the sandals and the cellar, the Shack's recipe and the work; the balances,
    // the granted record, the verbs and the reach list are passed over.
    try testing.expectEqual(@as(u32, 4), report.dropped);
    try testing.expect(w.has(0, tags.Player) and w.has(0, comp.Holdings));
    try testing.expectEqual(@as(f32, 1), holdings.amount(&w, 0, .Sandals));
    try testing.expectEqual(@as(f32, 1), holdings.amount(&w, 0, .FarmBed)); // a building kept apart, placed as a good
    const run = w.get(holdings.find(&w, 0, .Shack).?, comp.GeneratorRun).?;
    try testing.expectEqual(comp.GeneratorRun{ .attached = null, .mode = .on, .progress = 0 }, run.*);
    try testing.expect(!w.has(0, comp.Busy));
    const text = try encode(a, &(try captureOf(a, &res, &w)));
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
    try testing.expectEqual(@as(u32, 0), applyTo(&res, &w3, &(try decode(a, try a.dupeSentinel(u8, old, 0)))).dropped);
    try testing.expect(w3.get(0, comp.Busy).?.isLabor("forage"));
}

test "a version-2 file's generator records and its passerby are passed over; a capture writes neither" {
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
    try testing.expectEqual(@as(u32, 0), applyTo(&res, &w, &old).dropped);
    try testing.expect(!w.has(0, comp.GeneratorRun));

    const text = try encode(a, &(try captureOf(a, &res, &w)));
    try testing.expect(std.mem.indexOf(u8, text, ".generators") == null);
    try testing.expect(std.mem.indexOf(u8, text, "encounter") == null);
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
    const s = try captureOf(arena.allocator(), &res, &w);
    try save_file.write(testing.io, tmp.dir, "slot1.zon", testing.allocator, &s);
    try save_file.write(testing.io, tmp.dir, "slot1.zon", testing.allocator, &s); // over an existing file

    var loaded = try save_file.read(testing.io, tmp.dir, "slot1.zon", testing.allocator);
    defer loaded.deinit();
    var res2 = Resources{ .catalog = try shipped() };
    defer res2.catalog.deinit();
    var w2 = try World.init(testing.allocator);
    defer w2.deinit();
    _ = applyTo(&res2, &w2, &loaded.save);
    try expectWorldsEqual(&w, &w2);
    try expectRunsEqual(&res, &res2);

    // 1234.5 game-seconds at 20 a day is day 62; Act I is one person.
    const got = save_file.peek(testing.io, tmp.dir, "slot1.zon", testing.allocator, &res.config).?;
    try testing.expectEqual(save_file.Summary{ .act = 1, .day = 62, .people = 1 }, got);
}

test "RunSave writes the slot it names, and RunLoad reads it back into an equal run" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var res = try keeping(tmp.dir);
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    _ = seedRun(&res, &w);
    _ = res.events.writer(events.RunSave).push(.{ .slot = 1 });
    ecs.run(&w, &res, save_run);
    try testing.expectEqual(@as(?events.RunSaveSuccess, .{ .slot = 1 }), try only(&res, events.RunSaveSuccess));
    try tmp.dir.access(testing.io, saves.slotFile(1), .{});

    var res2 = try keeping(tmp.dir);
    defer res2.catalog.deinit();
    var w2 = try World.init(testing.allocator);
    defer w2.deinit();
    _ = spawnPlayer(&w2); // what the load replaces
    res2.states.set(.act_two);
    _ = res2.events.writer(events.RunLoad).push(.{ .slot = 1 });
    ecs.run(&w2, &res2, load_run);
    try testing.expectEqual(@as(?events.RunLoadSuccess, .{ .slot = 1, .dropped = 0 }), try only(&res2, events.RunLoadSuccess));
    try expectWorldsEqual(&w, &w2);
    try expectRunsEqual(&res, &res2);
    try testing.expectEqual(GameState.act_one, res2.states.current);
    try testing.expectEqual(@as(?GameState, null), res2.states.next);
}

test "a RunSave the run cannot take writes nothing and answers RunSaveFailure" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var res = try keeping(tmp.dir);
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    _ = spawnPlayer(&w);
    // On the title, then in an act with a transition pending.
    _ = res.events.writer(events.RunSave).push(.{ .slot = 0 });
    ecs.run(&w, &res, save_run);
    res.states = .{ .current = .act_one };
    res.states.set(.act_two);
    _ = res.events.writer(events.RunSave).push(.{ .slot = 0 });
    ecs.run(&w, &res, save_run);

    var cursor: u64 = 0;
    const failures = res.events.readerAt(events.RunSaveFailure, &cursor);
    const failed = events.RunSaveFailure{ .slot = 0, .why = .cannot_save };
    try testing.expectEqual(failed, failures.next().?);
    try testing.expectEqual(failed, failures.next().?);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.RunSaveSuccess));
    try testing.expectError(error.FileNotFound, tmp.dir.access(testing.io, saves.slotFile(0), .{}));
}

test "a RunLoad of an empty slot answers RunLoadFailure and leaves the run as it was" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var res = try keeping(tmp.dir);
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const e = seedRun(&res, &w);
    const next_id = w.next_id;
    res.time.dt = 0.05;
    _ = res.events.writer(events.RationSet).push(.{ .agent = e, .rate = 2 });
    _ = res.events.writer(events.RunLoad).push(.{ .slot = 2 });
    ecs.run(&w, &res, load_run);
    try testing.expectEqual(@as(?events.RunLoadFailure, .{ .slot = 2 }), try only(&res, events.RunLoadFailure));
    try testing.expectEqual(@as(usize, 0), res.events.len(events.RunLoadSuccess));
    try testing.expectEqual(next_id, w.next_id);
    try testing.expectEqual(@as(f32, 7.3), w.get(e, comp.Vigor).?.v);
    try testing.expectEqual(@as(f32, 1234.5), res.time.elapsed);
    try testing.expectEqual(GameState.act_one, res.states.current);
    try testing.expectEqual(@as(f32, 0.05), res.time.dt);
    try testing.expectEqual(@as(usize, 1), res.events.len(events.RationSet)); // the run's events stand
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
    _ = res.events.writer(events.RunSave).push(.{ .slot = 0 });
    ecs.run(&w, &res, save_run);

    // An event of the run the load replaces, naming its player by the id the loaded player
    // takes too.
    res.time.dt = 0.05;
    _ = res.events.writer(events.RationSet).push(.{ .agent = e, .rate = 2 });
    _ = res.events.writer(events.RunLoad).push(.{ .slot = 0 });
    ecs.run(&w, &res, load_run);
    try testing.expect(w.has(e, tags.Player));
    try testing.expectEqual(rate, w.get(e, comp.Metabolism).?.rate);
    try testing.expectEqual(@as(usize, 0), res.events.len(events.RationSet));
    try testing.expectEqual(@as(usize, 0), res.events.len(events.RunSaveSuccess)); // an event from before goes too
    try testing.expectEqual(@as(usize, 1), res.events.len(events.RunLoadSuccess));
    try testing.expectEqual(@as(f32, 0), res.time.dt); // and the tick spends no time
}

test "list_slots reads the saves folder once, and again after a save" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var res = try keeping(tmp.dir);
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    _ = seedRun(&res, &w);

    // An empty folder: read, and every slot empty.
    ecs.run(&w, &res, list_slots);
    try testing.expect(res.saves.listed);
    for (res.saves.slots) |slot| try testing.expect(slot == null);
    try testing.expectEqual(@as(?usize, null), res.saves.latest());

    // A save is heard as its `RunSaveSuccess`: 1234.5 game-seconds at 20 a day is day 62.
    _ = res.events.writer(events.RunSave).push(.{ .slot = 1 });
    ecs.run(&w, &res, save_run);
    ecs.run(&w, &res, list_slots);
    try testing.expectEqual(@as(?save_file.Summary, .{ .act = 1, .day = 62, .people = 1 }), res.saves.slots[1]);
    try testing.expect(res.saves.slots[0] == null);
    try testing.expectEqual(@as(?usize, 1), res.saves.latest());

    // With nothing saved since, the folder is not read again.
    res.saves.slots[1] = null;
    ecs.run(&w, &res, list_slots);
    try testing.expect(res.saves.slots[1] == null);
}

test "list_slots leaves the list as it is with no saves folder" {
    var res = Resources{ .catalog = try shipped() };
    defer res.catalog.deinit();
    var w = try World.init(testing.allocator);
    defer w.deinit();
    res.events.update();
    res.saves.slots[0] = .{ .act = 1, .day = 2, .people = 1 };
    ecs.run(&w, &res, list_slots);
    try testing.expect(!res.saves.listed);
    try testing.expect(res.saves.slots[0] != null);
}
