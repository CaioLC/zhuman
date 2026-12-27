//! `GameState` is what the schedule (`schedule.zig`) routes on
const ecs = @import("ecs");

pub const GameState = enum {
    title,
    act_one,
    act_two,
    act_three,
    game_over,
};

/// The current state and the transition requested for the next tick.
pub const States = ecs.States(GameState);
