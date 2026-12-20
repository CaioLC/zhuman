//! The `sim` namespace: the simulation, re-exported by the library as `ha.sim`. A caller spells
//! the folder (`sim.systems.actions.begin`, `sim.queries.market.buy_quote`, `sim.kernel.dist`), so
//! the call says what it reaches. `state` holds the run's states and `schedule` the systems each
//! runs, in order, with `tick`. The folders are namespaces declared here as nested structs:
//! `systems` (what the schedule runs, the operations it carries out, and the run's save and load,
//! which `tick` runs before the schedule's sets), `queries`
//! (the reads: each returns one answer from components, resources and the roster, and imports
//! nothing under `systems/`),
//! `kernel` (the shared utilities, barebones: a kernel file imports `std`, third-party packages
//! and other kernel files, nothing else of the simulation) and `formats` (the files the run reads
//! and writes: `roster`, the authored roster with its definitions and the spawn of what an agent
//! owns; `save_file`, the save file's shape, its write and its read; and `config`, the game's
//! knobs, the player's `Settings` with the settings file and the simulation's `Config`).
//!
//! It is also the root of `test-sim`, which compiles the simulation with no UI host and no SDL.
//! That module is given only `ecs` and the roster files, so a sim file that imports
//! `ui_client/`, the host `host.zig` or `sdl3` fails the step. The `test` block names every file,
//! because Zig analyses a file only when something references it, except the files it cannot
//! compile: `kernel/font.zig` and `kernel/assets.zig` import `sdl3`, so the library root
//! (`src/root.zig`) names them.

const std = @import("std");

pub const comp = @import("./components.zig");
pub const tag = @import("./tags.zig");
pub const res = @import("./res.zig");
pub const market = @import("./market.zig");
pub const Resources = res.Resources;
pub const Sim = res.Sim;
pub const Config = res.Config;
pub const Time = res.Time;
pub const Band = res.Band;
pub const hours_to_secs = res.hours_to_secs;
pub const ecs = @import("./ecs.zig");
pub const events = @import("./events.zig");
pub const state = @import("./state.zig");
pub const GameState = state.GameState;
pub const States = state.States;
pub const schedule = @import("./schedule.zig");

pub const systems = struct {
    pub const tick = @import("./systems/tick.zig");
    pub const labor = @import("./systems/labor.zig");
    pub const builds = @import("./systems/builds.zig");
    pub const generators = @import("./systems/generators.zig");
    pub const holdings = @import("./systems/holdings.zig");
    pub const passerby = @import("./systems/passerby.zig");
    pub const ration = @import("./systems/ration.zig");
    pub const barter = @import("./systems/barter.zig");
    pub const merchant = @import("./systems/merchant.zig");
    pub const exchange = @import("./systems/exchange.zig");
    pub const reload = @import("./systems/reload.zig");
    pub const save = @import("./systems/save.zig");
    pub const run = @import("./systems/run.zig");
    pub const curtain = @import("./systems/curtain.zig");
    pub const debug = @import("./systems/debug.zig");
    pub const log = @import("./systems/log.zig");
    pub const actions = @import("./systems/actions.zig");
    pub const capital = @import("./systems/capital.zig");
    pub const ledger = @import("./systems/ledger.zig");
    pub const stacks = @import("./systems/stacks.zig");
};

pub const queries = struct {
    pub const market = @import("./queries/market.zig");
    pub const effects = @import("./queries/effects.zig");
    pub const ledger = @import("./queries/ledger.zig");
    pub const holdings = @import("./queries/holdings.zig");
    pub const actions = @import("./queries/actions.zig");
    pub const capital = @import("./queries/capital.zig");
    pub const generators = @import("./queries/generators.zig");
    pub const merchant = @import("./queries/merchant.zig");
    pub const exchange = @import("./queries/exchange.zig");
    pub const barter = @import("./queries/barter.zig");
    pub const save = @import("./queries/save.zig");
};

pub const kernel = struct {
    pub const dist = @import("./kernel/dist.zig");
    pub const reload = @import("./kernel/reload.zig");
    pub const text = @import("./kernel/text.zig");
    pub const log = @import("./kernel/log.zig");
};

pub const formats = struct {
    pub const roster = @import("./formats/roster.zig");
    pub const save_file = @import("./formats/save_file.zig");
    pub const config = @import("./formats/config.zig");
};

test {
    _ = comp;
    _ = tag;
    _ = res;
    _ = ecs;
    _ = events;
    _ = state;
    _ = schedule;
    std.testing.refAllDecls(systems);
    std.testing.refAllDecls(queries);
    std.testing.refAllDecls(kernel);
    std.testing.refAllDecls(formats);
    _ = @import("./playthrough.zig");
}
