//! The reads of the save: whether the run can be saved now (`canSave`). `save_run` asks it before
//! it captures the run and writes it (`systems/save.zig`); the file is `save_file.zig`.

const std = @import("std");
const States = @import("../state.zig").States;

/// Whether the run can be saved now: it is in an act, and no transition is pending.
pub fn canSave(states: *const States) bool {
    const in_act = switch (states.current) {
        .act_one, .act_two, .act_three => true,
        .title, .game_over => false,
    };
    return in_act and states.next == null;
}

// ============================ Tests =====================================================

const testing = std.testing;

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
