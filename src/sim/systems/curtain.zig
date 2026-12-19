//! The act boundaries. `detect_shelter`, in Act I's `update` set, requests Act II the tick the
//! player owns the Act I milestone and emits `ActEnded` with it: the event belongs to the
//! detector, not to an `on_exit` set, because a restart also leaves Act I and the act did not
//! end. `cross_curtain` is Act II's `on_enter`. `detect_exchange`, in Act II's `update` set,
//! requests Act III once the Exchange stands. The curtain the player sees is the UI's response
//! to `ActEnded`.

const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const res_mod = @import("../res.zig");
const capital = @import("../queries/capital.zig");
const neighbours = @import("./neighbours.zig");
const roster = @import("../roster.zig");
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

/// Leave the lone actor's Act I offers behind as the curtain is crossed: the book is emptied
/// here and seeded, so the Act II market opens with its neighbours.
pub fn cross_curtain(sim: *res_mod.Sim) void {
    sim.neighbours = .{};
    neighbours.seed(&sim.neighbours, res_mod.neighbours.people);
}

/// Request Act III once the Exchange stands, from Act II with no transition pending.
pub fn detect_exchange(sim: *const res_mod.Sim, states: *States) void {
    if (sim.exchange.standing and states.in(.act_two) and states.next == null) states.set(.act_three);
}
