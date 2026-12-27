//! Compile + test entry for the simulation's tests on their own: the sim files and the `ecs`
//! package, without the pages or `main.zig`. See `build.zig`'s `test-sim` step.
//!
//! Lives in `src/` (not `src/sim/`) so its module path covers `ui_client/`, whose resource
//! groups `sim/res.zig` names — Zig forbids `@import`ing files above a module's root.

test {
    _ = @import("./sim/root.zig");
}
