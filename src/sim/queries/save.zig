//! The reads of the save: whether the run can be saved now (`canSave`). The host asks it before
//! it captures the run and writes it (`main.zig`); the file is `save_file.zig`, and the run made
//! into it and back is `systems/save.zig`.

const std = @import("std");
const res_mod = @import("../res.zig");

const Resources = res_mod.Resources;

/// Whether the run can be saved now: it is in an act, and no transition is pending.
pub fn canSave(res: *const Resources) bool {
    const in_act = switch (res.states.current) {
        .act_one, .act_two, .act_three => true,
        .title, .game_over => false,
    };
    return in_act and res.states.next == null;
}

// ============================ Tests =====================================================

const testing = std.testing;

test "canSave is false off an act and with a transition pending" {
    var res = Resources{};
    try testing.expect(!canSave(&res)); // title
    res.states = .{ .current = .game_over };
    try testing.expect(!canSave(&res));
    res.states = .{ .current = .act_one };
    try testing.expect(canSave(&res));
    res.states.set(.act_two);
    try testing.expect(!canSave(&res));
    res.states = .{ .current = .act_three };
    try testing.expect(canSave(&res));
}
