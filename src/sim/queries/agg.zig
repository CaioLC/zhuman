const ecs = @import("../ecs.zig");
const comp = @import("../components.zig");
const tag = @import("../tags.zig");

/// every body not marked dead.
pub fn population(w: *const ecs.World) u32 {
    const q: ecs.Query(.{ comp.Vigor, ecs.Without(tag.Dead) }) = .{ .world = w };
    return q.count();
}

