//! The starting baselines of a fresh agent, named once. The values live on the component field
//! defaults; this module surfaces them as the baseline a new agent spawns at.
//! `spawn_agent` spawns the default-valued components (`comp.Vigor{}`, `comp.Metabolism{}`), so
//! there is one source for what a new player starts with.
//!
//! Leaf module: imports only the components. The values are reads of the component defaults
//! (`(comp.Vigor{}).max`), never a second copy, so a default edit moves the spawn and the
//! baseline together.

const comp = @import("./components.zig");

/// The vigor ceiling a fresh agent spawns at (its `Vigor.max` default).
pub const vigor_ceiling: f32 = (comp.Vigor{}).max;

// ============================ Tests =====================================================
const std = @import("std");

test "baselines mirror the component defaults (single source, no drift)" {
    // A fresh agent's components equal the baseline.
    try std.testing.expectEqual(@as(f32, 10), vigor_ceiling);
    try std.testing.expectEqual((comp.Vigor{}).max, vigor_ceiling);
    try std.testing.expectEqual((comp.Vigor{}).v, vigor_ceiling); // rested: v == max at spawn
}
