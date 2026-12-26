//! The Shelter card headless through the replay rig, over a live world. The card carries text,
//! so the test opens the real font (SDL_ttf needs no window) and builds the real card the BUILD
//! list pins (`build_list.milestone_goal`); synthetic clicks go through the router onto the
//! CTA's stamped geometry, found by its accessible name. The simulation's side — the build
//! beginning — is the rule itself, called between frames.

const std = @import("std");
const ha = @import("ha");
const uic = ha.ui_client;
const el = uic.elements;
const style = uic.style;
const comp = ha.sim.comp;
const roster = ha.sim.formats.roster;
const build_list = @import("./build_list.zig");
const views = @import("../views.zig");
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;

const testing = std.testing;

/// The Shelter card alone, the width of the BUILD lane.
const ShelterFixture = struct {
    world: *const World,
    e: Entity,

    const words = build_list.MilestoneCopy{
        .which = .act_one,
        .kicker = "A PLACE FOR OTHERS",
        .copy = "",
        .explanation = "",
        .building = "The Shelter is going up.",
        .waiting = "Everything is on hand; the Shelter waits for free hands.",
        .action = "BUILD SHELTER \u{2192}",
    };

    pub fn build(self: *ShelterFixture, ctx: *uic.UiCtx) anyerror!uic.Trees {
        const root = try el.root(ctx, "root");
        const lane = try root.box("lane", .{ .w = .{ .fixed = 608 }, .h = .fit_children, .flow = .{ .dir = .column } }, .{});
        try build_list.milestone_goal(lane, self.world, self.e, "goal", words);
        const out = try ctx.arena.alloc(*uic.Node, 1);
        out[0] = root.get();
        return out;
    }
};

/// The published control named `name`, or null.
fn controlNamed(res: *const ha.host.Resources, name: []const u8) ?uic.SemanticNode {
    for (res.semantics.snapshot()) |n| if (std.mem.eql(u8, n.labelText(), name)) return n;
    return null;
}

fn click(r: *uic.Replay, x: f32, y: f32) !void {
    try r.frame(&.{ .{ .pointer_press = .{ .x = x, .y = y } }, .{ .pointer_release = .{ .x = x, .y = y } } });
}

test "the Shelter card: busy hands wait, a ready click writes ActionBegin, and building, its CTA is a disabled ■ BUILDING with the build's progress" {
    try ha.sdl.ttf.init();
    defer ha.sdl.ttf.quit();
    var fonts = try ha.font.Fonts.init(testing.allocator, ha.assets.font, style.default_font);
    defer fonts.deinit();
    var res = uic.replay.headlessResources();
    res.platform.font = &fonts;
    res.game.catalog = try roster.load(testing.allocator, roster.shipped, null);
    defer res.game.catalog.deinit();
    const cat = &res.game.catalog;
    var w = try World.init(testing.allocator);
    defer w.deinit();

    // A rested body holding what the Shelter's recipe gates on (the firepit, the rope bag and
    // the leaf bed) and its order, as wood, through the debug door.
    const e = w.spawn(.{ ha.sim.comp.Vigor{}, ha.sim.comp.Metabolism{}, ha.sim.comp.Holdings{}, ha.sim.tag.Player{} });
    const shelter = roster.raised_by(cat, "Shelter").?;
    const order = ha.sim.queries.effects.price(shelter, res.game.sim.difficulty).biomass;
    const poker = res.game.events.writer(ha.sim.events.DebugPoke);
    _ = poker.push(.{ .agent = e, .what = .{ .vigor = .{ .v = 15, .max = 15 } } });
    for ([_]ha.sim.ecs.Tag{ .Firepit, .RopeBag, .LeafBed }) |good| _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .good = good, .count = 1 } } });
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .good = .Wood, .count = @as(u32, @intFromFloat(@ceil(order))) + 10 } } });
    ha.sim.ecs.run(&w, &res.game, ha.sim.systems.debug.poke);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ui = uic.UiCtx.init(&res, testing.allocator, arena.allocator());
    defer ui.deinit();
    var driver = uic.FrameDriver.init(&ui, &arena, testing.io, .none);
    var fx = ShelterFixture{ .world = &w, .e = e };
    var r = uic.Replay.init(&driver, uic.replay.hostOf(ShelterFixture, &fx));

    // The hands on a farm bed: everything is on hand, so the card waits on them, not on inputs.
    const bed = roster.id_of(roster.find_recipe(cat, "make_farm_bed").?);
    w.add(e, comp.Busy{ .doing = .{ .build = bed }, .total = 10, .remaining = 5 });
    try testing.expectEqual(ha.sim.queries.capital.Standing.busy, views.build(&w, &res.game, e, shelter).?.standing);
    try r.idle(2);
    try testing.expect((controlNamed(&res, "HANDS BUSY") orelse return error.NoSuchControl).state.disabled);

    // Free hands: ready to build.
    w.remove(e, comp.Busy);
    try r.idle(1);
    const build = controlNamed(&res, "BUILD SHELTER \u{2192}") orelse return error.NoSuchControl;
    try testing.expect(!build.state.disabled);
    const rect = ui.rectOf(build.key) orelse return error.NotStamped;
    const x = rect.x + rect.w / 2;
    const y = rect.y + rect.h / 2;
    try click(&r, x, y);
    try testing.expectEqual(@as(usize, 1), res.game.events.len(ha.sim.events.ActionBegin));

    // The simulation begins the build: the order is paid, the energy spent, and the hands are
    // on it.
    ha.sim.ecs.run(&w, &res.game, ha.sim.systems.actions.begin);
    try testing.expect(w.get(e, comp.Busy).?.isBuild(shelter.id));
    try r.idle(1);
    try testing.expect(controlNamed(&res, "BUILD SHELTER \u{2192}") == null);
    const building = controlNamed(&res, "\u{25A0} BUILDING") orelse return error.NoSuchControl;
    try testing.expect(building.state.disabled);
    try testing.expectEqualStrings("0%", building.value.slice());

    // Half built, the CTA speaks the same progress its underbar fills to; a click on it writes
    // nothing.
    const busy = w.get(e, comp.Busy).?;
    busy.remaining = busy.total / 2;
    try r.idle(1);
    try testing.expectEqualStrings("50%", (controlNamed(&res, "\u{25A0} BUILDING") orelse return error.NoSuchControl).value.slice());
    try click(&r, x, y);
    try testing.expectEqual(@as(usize, 1), res.game.events.len(ha.sim.events.ActionBegin));
}
