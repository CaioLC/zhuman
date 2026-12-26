//! The act boundary. `detect_shelter`, in Act I's `update` set, requests Act II the tick the
//! player owns the Act I milestone and emits `ActEnded` with it: the event belongs to the
//! detector, not to an `on_exit` set, because a restart also leaves Act I and the act did not
//! end. The curtain the player sees is the UI's response to `ActEnded`.

const ecs = @import("../ecs.zig");
const events = @import("../events.zig");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");
const capital = @import("../queries/capital.zig");
const roster = @import("../formats/roster.zig");
const States = @import("../state.zig").States;

const World = ecs.World;
const Entity = ecs.Entity;

/// Request Act II and emit `ActEnded{ .act_one }` once, the tick the player owns the Act I
/// milestone. Only in Act I with no transition pending, so the request is made once.
pub fn detect_shelter(
    w: *const World,
    res: ecs.Res(.{roster.Catalog}),
    res_mut: ecs.ResMut(.{States}),
    ended: ecs.EventWriter(events.ActEnded),
    player: ecs.MaybeSingle(.{ Entity, comp.Holdings, ecs.With(tag.Player) }),
) void {
    const cat: *const roster.Catalog = res.get();
    const states: *States = res_mut.get();
    if (!states.in(.act_one) or states.next != null) return;
    const p = player.get() orelse return;
    if (!capital.ownsMilestone(w, p[0], cat, .act_one)) return;
    states.set(.act_two);
    _ = ended.push(.{ .act = .act_one });
}
