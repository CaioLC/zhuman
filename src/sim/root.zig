//! The `sim` namespace: the simulation, re-exported by the library as `ha.sim`. A caller spells
//! the folder (`sim.systems.actions.begin`, `sim.queries.holdings.total`), so the call says what
//! it reaches. `state` holds the run's states and `schedule` the systems each runs, with `tick`.
//! The folders `systems`, `queries`, `kernel` and `formats` are declared here as nested structs.
//!
//! `test-sim` runs its tests on their own (`src/test_sim.zig`). The `test` block names every
//! file, because Zig analyses a file only when referenced, except `kernel/font.zig` and
//! `kernel/assets.zig`, which the library root (`src/root.zig`) names.

const std = @import("std");

pub const comp = @import("./components.zig");
pub const tag = @import("./tags.zig");
pub const res = @import("./res.zig");
pub const Resources = res.Resources;
pub const Time = res.Time;
pub const Condition = comp.Condition;
pub const hours_to_secs = kernel.time.hours_to_secs;
pub const ecs = @import("./ecs.zig");
pub const events = @import("./events.zig");
pub const event_data = @import("./event_data.zig");
pub const state = @import("./state.zig");
pub const GameState = state.GameState;
pub const States = state.States;
pub const schedule = @import("./schedule.zig");

pub const systems = struct {
    pub const tick = @import("./systems/tick.zig");
    pub const vigor = @import("./systems/vigor.zig");
    pub const decay = @import("./systems/decay.zig");
    pub const condition = @import("./systems/condition.zig");
    pub const generators = @import("./systems/generators.zig");
    pub const holdings = @import("./systems/holdings.zig");
    pub const ration = @import("./systems/ration.zig");
    pub const reload = @import("./systems/reload.zig");
    pub const save = @import("./systems/save.zig");
    pub const run = @import("./systems/run.zig");
    pub const curtain = @import("./systems/curtain.zig");
    pub const debug = @import("./systems/debug.zig");
    pub const log = @import("./systems/log.zig");
    pub const actions = @import("./systems/actions.zig");
};

pub const queries = struct {
    pub const effects = @import("./queries/effects.zig");
    pub const holdings = @import("./queries/holdings.zig");
    pub const actions = @import("./queries/actions.zig");
    pub const capital = @import("./queries/capital.zig");
    pub const generators = @import("./queries/generators.zig");
};

pub const kernel = struct {
    pub const dist = @import("./kernel/dist.zig");
    pub const reload = @import("./kernel/reload.zig");
    pub const text = @import("./kernel/text.zig");
    pub const log = @import("./kernel/log.zig");
    pub const time = @import("./kernel/time.zig");
    pub const random = @import("./kernel/random.zig");
    pub const input = @import("./kernel/input.zig");
    pub const cursor = @import("./kernel/cursor.zig");
};

pub const formats = struct {
    pub const roster = @import("./formats/roster.zig");
    pub const save_file = @import("./formats/save_file.zig");
    pub const settings = @import("./formats/settings.zig");
};

test {
    _ = comp;
    _ = tag;
    _ = res;
    _ = ecs;
    _ = events;
    _ = event_data;
    _ = state;
    _ = schedule;
    std.testing.refAllDecls(systems);
    std.testing.refAllDecls(queries);
    std.testing.refAllDecls(kernel);
    std.testing.refAllDecls(formats);
    _ = @import("./playthrough.zig");
}
