//! The MARKET view headless through the replay rig, over a world whose player holds goods seeded
//! through the debug door. The view carries text, so the test opens the real font (SDL_ttf needs
//! no window) and builds the real view; a control is found by its accessible name.

const std = @import("std");
const ha = @import("ha");
const uic = ha.ui_client;
const el = uic.elements;
const style = uic.style;
const roster = ha.sim.formats.roster;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;
const mv = @import("./market_view.zig");

const testing = std.testing;

/// The view alone in a 900 × 640 box, as the Act II page hosts it.
const MarketFixture = struct {
    world: *const World,
    e: Entity,
    st: uic.UiState.MarketState = .{},

    pub fn build(self: *MarketFixture, ctx: *uic.UiCtx) anyerror!uic.Trees {
        const root = try el.root(ctx, "root");
        const host = try root.box("host", .{ .w = .{ .fixed = 900 }, .h = .{ .fixed = 640 } }, .{});
        try mv.market_view(host, self.world, self.e, "market", &self.st);
        const out = try ctx.arena.alloc(*uic.Node, 1);
        out[0] = root.get();
        return out;
    }
};

fn control(res: *const ha.host.Resources, name: []const u8) ?uic.SemanticNode {
    for (res.semantics.snapshot()) |n| if (std.mem.eql(u8, n.labelText(), name)) return n;
    return null;
}

/// Where the good tagged `t` sits in the catalog's goods, or null.
fn placeOf(cat: *const roster.Catalog, t: ha.sim.ecs.Tag) ?usize {
    for (cat.goods, 0..) |*g, i| if (roster.tag_of(g) == t) return i;
    return null;
}

test "market: the view lists each good held, its amount, in the catalog's order and on one page" {
    try ha.sdl.ttf.init();
    defer ha.sdl.ttf.quit();
    var fonts = try ha.font.Fonts.init(testing.allocator, ha.assets.font, style.default_font);
    defer fonts.deinit();
    var res = uic.replay.headlessResources();
    res.platform.font = &fonts;
    res.game.catalog = try roster.load(testing.allocator, roster.shipped, null);
    defer res.game.catalog.deinit();
    const cat = &res.game.catalog;
    res.game.events.update();
    var w = try World.init(testing.allocator);
    defer w.deinit();

    // Two hatchets, one pair of sandals and the snares, seeded through the debug door.
    const e = w.spawn(.{ ha.sim.comp.Vigor{}, ha.sim.comp.Metabolism{}, ha.sim.comp.Holdings{}, ha.sim.tag.Player{} });
    const poker = res.game.events.writer(ha.sim.events.DebugPoke);
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .good = .Hatchet, .count = 2 } } });
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .good = .Sandals, .count = 1 } } });
    _ = poker.push(.{ .agent = e, .what = .{ .good = .{ .good = .WireSnares, .count = 1 } } });
    ha.sim.ecs.run(&w, &res.game, ha.sim.systems.debug.poke);

    // A row per good, each after the one before it in the catalog; the snares, a building, are
    // not listed.
    var rows_arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer rows_arena.deinit();
    const held = try mv.inventory(rows_arena.allocator(), cat, &w, e);
    try testing.expectEqual(@as(usize, 2), held.len);
    var last: ?usize = null;
    for (held) |h| {
        const at = placeOf(cat, h.tag).?;
        if (last) |l| try testing.expect(at > l);
        last = at;
        try testing.expectEqualStrings(@tagName(h.tag), h.name);
        switch (h.tag) {
            .Hatchet => try testing.expectEqual(@as(f32, 2), h.amount),
            .Sandals => try testing.expectEqual(@as(f32, 1), h.amount),
            else => return error.UnexpectedRow,
        }
    }

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var ui = uic.UiCtx.init(&res, testing.allocator, arena.allocator());
    defer ui.deinit();
    var driver = uic.FrameDriver.init(&ui, &arena, testing.io, .none);
    var fx = MarketFixture{ .world = &w, .e = e };
    var r = uic.Replay.init(&driver, uic.replay.hostOf(MarketFixture, &fx));
    try r.frame(&.{.{ .resize = .{ .logical_w = 900, .logical_h = 820 } }});
    try r.idle(2);
    // A handful of goods is one page: neither page button has a page to go to.
    try testing.expect((control(&res, "Previous page") orelse return error.NoSuchControl).state.disabled);
    try testing.expect((control(&res, "Next page") orelse return error.NoSuchControl).state.disabled);
    try testing.expectEqual(@as(u32, 0), fx.st.page);
}

test "every building carries its copy" {
    var cat = try roster.load(testing.allocator, roster.shipped, null);
    defer cat.deinit();
    for (cat.goods) |*g| if (g.tag(ha.sim.tag.Building)) try testing.expect(g.copy != null and g.copy.?.len > 0);
    try testing.expectEqualStrings("Cooked food feeds you further.", roster.find_good(&cat, ha.sim.tag.Cookpot).?.copy.?);
    try testing.expectEqualStrings("Food keeps twice as long.", roster.find_good(&cat, ha.sim.tag.RootCellar).?.copy.?);
}
