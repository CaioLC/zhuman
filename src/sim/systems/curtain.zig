//! The act boundaries. `detect_shelter`, in Act I's `update` set, requests Act II the tick the
//! player owns the Act I milestone and emits `ActEnded` with it: the fact belongs to the
//! detector, not to an `on_exit` set, because a restart also leaves Act I and the act did not
//! end. `cross_curtain`, Act II's `on_enter`, carries the player across
//! (`migration.migrate_to_act_two`). `detect_exchange`, in Act II's `update` set, requests Act
//! III once the Exchange stands. The curtain the player sees is the UI's response to `ActEnded`.

const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const res_mod = @import("../res.zig");
const capital = @import("../rules/capital.zig");
const migration = @import("../data/migration.zig");
const roster = @import("../data/roster.zig");
const States = @import("../state.zig").States;

const World = ecs.World;
const Entity = ecs.Entity;

/// Request Act II and emit `ActEnded{ .act_one }` once, the tick the player owns the Act I
/// milestone. Only in Act I with no transition pending, so the request is made once.
pub fn detect_shelter(
    w: *World,
    cat: *const roster.Catalog,
    states: *States,
    ended: ecs.EventWriter(events.ActEnded),
    player: ecs.MaybeSingle(.{ Entity, comp.Granted, ecs.With(tag.Player) }),
) void {
    if (!states.in(.act_one) or states.next != null) return;
    const p = player.get() orelse return;
    if (!capital.ownsMilestone(w, p[0], cat, .act_one)) return;
    states.set(.act_two);
    _ = ended.push(.{ .act = .act_one });
}

/// Carry every player across the Act I curtain. The migration is versioned and idempotent, so
/// a player already carried is untouched. The lone actor's Act I offers stay behind: the book
/// is emptied here, and the Act II market starts from its own seed on first use.
pub fn cross_curtain(
    w: *World,
    sim: *res_mod.Sim,
    cat: *const roster.Catalog,
    players: ecs.Query(.{ Entity, comp.Vigor, ecs.With(tag.Player) }),
) void {
    sim.neighbours = .{};
    var ids: [ecs.MAX_ENTITIES]Entity = undefined;
    var n: usize = 0;
    var it = players.iter();
    while (it.next()) |entry| {
        ids[n] = entry[0];
        n += 1;
    }
    for (ids[0..n]) |e| _ = migration.migrate_to_act_two(w, e, cat);
}

/// Request Act III once the Exchange stands, from Act II with no transition pending.
pub fn detect_exchange(sim: *const res_mod.Sim, states: *States) void {
    if (sim.exchange.standing and states.in(.act_two) and states.next == null) states.set(.act_three);
}
