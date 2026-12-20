//! `fixture` — a **development-only deterministic fixture harness**. Where `debug_page` audits
//! one *template* at a time against the prototype, this seeds one *named screen state* — a
//! deterministic window size, game clock, catalogs, balances, and a seeded domain snapshot — and
//! then renders it through the **production page** (`ui_playgame`). It is a reproducible way to
//! reach "ACTIONS with a build running at the 760 width class" or "the trade dialog open
//! against a present passerby" without playing the game to that state.
//!
//! Reached by setting `HA_FIXTURE=<name>` before launch (`build_ui` routes here when it is set
//! and non-empty); an unknown name lists the catalog and falls back to the first fixture. It is a
//! developer tool — off unless explicitly requested — and never affects the shipped routes.
//!
//! **Seeded through events.** The harness holds `*const World`, as every page does, and changes
//! the simulation only by writing events the schedule's next tick applies (`write`): `NewRun`
//! begins the run (`begin_run` spawns the player, and the log opens the run with its line), a
//! `DebugPoke` for the state moves the run to the one the screen shows, and the seed's
//! `DebugPoke`s (`systems/debug.zig`) set the clock, the passerby, the log, the body, the goods and
//! the rest every frame, so the seeded values stay pinned whatever a handler does to them.
//! The curtain, the menu, the view, the playback and the window are the host's, and the build sets
//! them directly. The run reaches its seeded state on frame `settled_frame`, the screen's first:
//! the frames before it render nothing and hold the run paused.
//!
//! **A fixture holds its run's time still.** The seed's `hold` zeroes each tick's time, so the
//! `update` set that runs after the pokes spends none and every frame renders the seed as it was
//! set; the playback still reads as it is. A developer who needs time to pass in a fixture removes
//! the hold from `seed`.
//!
//! **Two halves, kept apart.** The `Spec` catalog and the events it writes are **pure and
//! SDL-free**: a `Spec` is deterministic data (the logical window size that drives
//! `view.compute`, the game clock in days, the seed instructions), and the tests run its events
//! through the real schedule over a `World` + `sim.Resources` with no window, so the catalog's
//! determinism is unit-tested without a font. Only `build_fixture` touches the platform, by
//! handing the seeded world to the real page builder — exactly as `main` does. Pixel rendering
//! therefore stays out of the tested surface: the tests assert input and layout, not pixels.

const std = @import("std");
const ha = @import("ha");

const comp = ha.sim.comp;
const tag = ha.sim.tag;
const uic = ha.ui_client;
const ecs = ha.sim.ecs;
const market = ha.sim.queries.market;
const World = ha.sim.ecs.World;
const Entity = ha.sim.ecs.Entity;
const DebugPoke = ha.sim.events.DebugPoke;

const p_playgame = @import("./play_game.zig").ui_playgame;
const p_act_two = @import("./act_two/page.zig").ui_act_two;
const A2View = @import("./act_two/page.zig").View;
const p_gameover = @import("./gameover.zig").ui_gameover;
const p_act_one_end = @import("./act_one_end.zig").ui_act_one_end;
const p_title = @import("./title.zig").ui_title;
const t = @import("./templates/root.zig");

/// The screen a fixture seeds the shell onto. Act I is the live survival page; `act_two` renders
/// the Act II shared-shell catalogs; `title` is the title screen with its attract loop pinned.
pub const Screen = enum { act_one, act_two, gameover, act_one_end, title };

/// The passerby's visit state a fixture wants reachable. `absent` leaves the market strip
/// dormant; `present` seeds a dealable encounter with a full satchel so the trade dialog can
/// open. Mirrors `sim.res.market.Phase` but names only the two states a fixture cares to reach.
pub const Encounter = enum { absent, present };

/// One owned good or building for a fixture: a record id, how many, and for a generator the
/// recipe attached (null keeps the run's: its only one, or none) and the mode its corner shows,
/// seeded every frame like the count (null leaves the run's mode).
pub const Owned = struct { id: []const u8, n: u32, mode: ?comp.Generators.Mode = null, recipe: ?[]const u8 = null };

/// Owning the hatchet, fishing rod and spear puts all five body-occupying verbs on ACTIONS.
const five_verbs = [_]Owned{
    .{ .id = "hatchet", .n = 1 },
    .{ .id = "fish_rod", .n = 1 },
    .{ .id = "spear", .n = 1 },
};

/// A deterministic actor balance sheet. Each field seeds the player to an exact value every
/// frame, so a fixture reproduces the same body and holdings every launch regardless of the
/// simulation clock. `null` leaves the spawn's for that field.
pub const Balances = struct {
    /// Vigor current / ceiling. Null keeps the rested spawn baseline (10/10).
    vigor: ?struct { v: f32, max: f32 } = null,
    /// Larder units. Null keeps the thin perishable spawn larder.
    food: ?f32 = null,
    /// Stockpiled Biomass (displayed as Materials in Act I). Null keeps the empty stockpile.
    biomass: ?f32 = null,
    /// Metabolism rate multiplier (eating policy). Null keeps the spawn's rate.
    metabolism: ?f32 = null,
    /// Owned goods and buildings, each by its tag. What they open follows from the catalog, so a
    /// verb arrives by owning its tool. Empty leaves the actor empty-handed.
    goods: []const Owned = &.{},
};

/// A named, fully deterministic fixture: the screen, the logical window size (which drives the
/// responsive width class through `view.compute`), the game clock in whole days, the passerby
/// state, and the actor balances. Pure data — no window, font, or clock is read to build one.
pub const Spec = struct {
    /// The catalog key, used by `HA_FIXTURE=<name>` and the dev index.
    name: []const u8,
    /// A one-line description for the dev index / an unknown-name listing.
    about: []const u8,
    screen: Screen = .act_one,
    /// The view the fixture opens on, as an index into the act's tabs. Act I: 0 ACTIONS,
    /// 1 BUILD, 2 MARKET; Act II names its `View` (`@intFromEnum(A2View.market)`).
    view: usize = 0,
    /// The deterministic pre-base logical window size. Feeds `view.compute` after conversion to
    /// physical SDL client pixels, so it fixes the responsive width class
    /// (`full`/`w760`/`w560`/`w440`) and centered-terminal geometry. Defaults to the `900×820`
    /// reference the prototype is authored at.
    window_w: f32 = uic.view.ref_w,
    window_h: f32 = uic.view.ref_h,
    /// The pixel density (DPI) the fixture renders at — `1`, `1.5`, `2`. With `ui_scale`, fixes `view.scale`.
    pixel_density: f32 = 1,
    /// The settings' UI scale the fixture renders at. The logical space shrinks by its factor,
    /// as `view.computeZoomed` does for the live setting.
    ui_scale: ha.res.Settings.UiScale = .p100,
    /// The game clock, in whole in-game days. Fixes the header's day counter deterministically
    /// (the production page derives the day from `sim.elapsed`).
    day: u32 = 1,
    /// The passerby's visit state this fixture seeds.
    encounter: Encounter = .absent,
    /// The actor's exact holdings/vigor/larder for this fixture.
    balances: Balances = .{},
    /// The Act II settlement the actor is seeded into, if the fixture is past the curtain.
    settlement: ?Settlement = null,
    /// Event-log history, oldest first. Empty keeps the run's own log.
    log: []const LogLine = &.{},
    /// Open on the first frame with the Status rail collapsed.
    rail_collapsed: bool = false,
    /// Open on the first frame with the Status rail expanded, even on a focus view.
    rail_open: bool = false,
    /// Press Tab this many times once the first frame has published the focus order, so the
    /// capture shows a focus-visible control.
    tab_presses: u8 = 0,
    /// Render under the reduced-motion policy, as `HA_REDUCED_MOTION=1` would.
    reduced_motion: bool = false,
    /// Open on the first frame with the trade dialog showing (Act I needs `encounter = .present`).
    trade_open: bool = false,
    /// Open on the first frame with the recipe dialog of the generator whose building's tag has
    /// this name (`Shack`).
    recipes_open: ?[]const u8 = null,
    /// Open on the first frame with the session menu showing.
    menu_open: bool = false,
    /// The menu's screen when `menu_open` (save, load, settings, quit).
    menu_screen: ha.res.MenuScreen = .menu,
    /// The title screen's screen and the attract loop's pinned time (`screen = .title`).
    title_screen: ha.res.TitleScreen = .menu,
    attract_s: f32 = 6,
    /// The MARKET view's state on the first frame (Act I's `view = 2`, Act II's `view = 3`).
    market: ?uic.UiState.MarketState = null,
    /// The Exchange on the first frame (standing or not), the settlement's population
    /// (`Sim.population`; null keeps the stand-in), and whether the Exchange card opens with
    /// the details showing (`screen = .act_two`, `view = 1`).
    exchange: ha.sim.Sim.Exchange = .{},
    population: ?f32 = null,
    exchange_open: bool = false,
    /// The active catalog's search text and sort on the first frame (ACTIONS or BUILD).
    query: ?[]const u8 = null,
    sort: ?uic.UiState.CatalogState = null,
    /// The ACTIONS pane's catalog state on the first frame, folded in with `sort`: the kind its
    /// eyebrow toggles show, the verbs and generators hidden (a verb by its recipe's id, a
    /// generator by its building's tag name), and whether it opens on the hidden view.
    kind: t.ActionsShow = .all,
    hidden: []const []const u8 = &.{},
    show_hidden: bool = false,
    /// Open the Shelter card's details on the first frame (Act I BUILD).
    milestone_open: bool = false,
    /// The trade dialog's tab, applied on the frame after the first: a fresh open starts on BUY,
    /// so the tab is set once the dialog has opened. 0 BUY, 1 SELL.
    trade_mode: ?usize = null,
    /// The Act II merchant's lots already sold this visit, by lot index (a sold-out lot is its
    /// stock), seeded with the merchant's visit (`Sim.merchant.taken`).
    trade_taken: ?[]const u16 = null,
    /// A build in progress, half done (either act), by its raising recipe's id.
    building: ?[]const u8 = null,
    /// A verb in progress, by its recipe's id, two thirds done: the running tile and its underbar.
    working: ?[]const u8 = null,
    /// The Act II merchant away downriver on the first frame.
    merchant_away: bool = false,
};

/// One seeded event-log line, stamped at in-game `day` (from 1) and `hour` of that day.
pub const LogLine = struct { day: u32 = 1, hour: f32 = 0, tone: ha.sim.log.Tone = .normal, text: []const u8 };

/// One resource amount for a fixture's stocks.
pub const Amount = struct { item: ha.sim.roster.Resource, n: f32 };

/// An Act II settlement: the exact stocks it holds, and the build going up, by its raising
/// recipe's id, if any. Owned goods and the body come from `Balances` as in Act I. Coin is no
/// good, so a settlement holds none.
pub const Settlement = struct {
    stocks: []const Amount = &.{},
    building: ?[]const u8 = null,
};

/// The settlement the Act II fixtures show: thin stocks, and a granary going up.
const settlement = Settlement{
    .stocks = &.{
        .{ .item = .fiber, .n = 9 },
        .{ .item = .fuel, .n = 14 },
        .{ .item = .metal, .n = 7 },
        .{ .item = .minerals, .n = 3 },
        .{ .item = .biomass, .n = 31 },
        .{ .item = .coin, .n = 42 },
    },
    .building = "granary",
};

/// The settlement on the Exchange's threshold: stocks that cover the Exchange's price.
const exchange_settlement = Settlement{
    .stocks = &.{
        .{ .item = .fiber, .n = 9 },
        .{ .item = .fuel, .n = 14 },
        .{ .item = .metal, .n = 30 },
        .{ .item = .minerals, .n = 44 },
        .{ .item = .biomass, .n = 96 },
        .{ .item = .coin, .n = 42 },
    },
};

/// The settlement down to 4 coin: what the merchant's coin refusals read against.
const poor_settlement = Settlement{
    .stocks = &.{
        .{ .item = .fiber, .n = 9 },
        .{ .item = .fuel, .n = 14 },
        .{ .item = .metal, .n = 7 },
        .{ .item = .minerals, .n = 3 },
        .{ .item = .biomass, .n = 31 },
        .{ .item = .coin, .n = 4 },
    },
};

/// Act I goods of five buildable kinds, the rope bag and leaf bed among them: the Shelter's
/// gate and its GOODS condition met.
const shelter_goods = [_]Owned{
    .{ .id = "sandals", .n = 1 },
    .{ .id = "rope_bag", .n = 1 },
    .{ .id = "root_cellar", .n = 1 },
    .{ .id = "leaf_bed", .n = 1 },
    .{ .id = "wire_snares", .n = 1 },
};

/// The lone actor the Act I MARKET shows: food and materials stocked as corn and wood, two pairs
/// of sandals, two hatchets and a leaf bed, and three buildings, which MARKET does not list.
const act_one_market_balances = Balances{
    .vigor = .{ .v = 14, .max = 15 },
    .food = 11.6,
    .biomass = 31,
    .goods = &.{
        .{ .id = "sandals", .n = 2 },
        .{ .id = "hatchet", .n = 2 },
        .{ .id = "wire_snares", .n = 1 },
        .{ .id = "farm_bed", .n = 1 },
        .{ .id = "root_cellar", .n = 1 },
        .{ .id = "leaf_bed", .n = 1 },
    },
};

/// Act I's generators: the shack empty, the snares on, the farm bed on auto.
const act_one_generators = [_]Owned{
    .{ .id = "wire_snares", .n = 1, .mode = .on },
    .{ .id = "farm_bed", .n = 1, .mode = .auto },
};

/// The settlement's body and buildings: the firepit and the forge, each opening a recipe.
const settlement_balances = Balances{
    .vigor = .{ .v = 6, .max = 15 },
    .food = 22,
    .goods = &.{
        .{ .id = "firepit", .n = 1 },
        .{ .id = "forge", .n = 1 },
    },
};

/// The settlement's balances plus two made goods a neighbour trades in, so the INVENTORY rows
/// show a good's short effect beside its spare.
const market_stall_balances = Balances{
    .vigor = settlement_balances.vigor,
    .food = settlement_balances.food,
    .goods = &.{
        .{ .id = "firepit", .n = 1 },
        .{ .id = "forge", .n = 1 },
        .{ .id = "fish_net", .n = 2 },
        .{ .id = "work_clothes", .n = 3 },
    },
};

/// The settlement with generators from both acts: the household's snares and farm bed carried
/// across the curtain, and the settlement's own coop, off.
const settlement_generator_balances = Balances{
    .vigor = .{ .v = 6, .max = 15 },
    .food = 22,
    .goods = &.{
        .{ .id = "firepit", .n = 1 },
        .{ .id = "forge", .n = 1 },
        .{ .id = "lean_to", .n = 1 },
        .{ .id = "wire_snares", .n = 1, .mode = .on },
        .{ .id = "farm_bed", .n = 1, .mode = .auto },
        .{ .id = "garden_bed_two", .n = 1, .mode = .off },
    },
};

/// The fixture catalog, in a stable order. The first entry is the fallback for an unknown
/// `HA_FIXTURE` value. Every value is deterministic, so each name reproduces the same screen
/// state on every launch — the regression surface for the screenshot matrix and the seed state
/// the keyboard journeys drive from.
pub const catalog = [_]Spec{
    .{
        .name = "act_one_default",
        .about = "Act I at the 900x820 reference: rested actor, empty stockpile, no passerby, the snares and an auto garden bed.",
        .day = 1,
        .balances = .{ .goods = &act_one_generators },
    },
    .{
        .name = "act_one_working",
        .about = "Act I mid-run: representative holdings, materials toward Shelter, all five verbs, a scrollable log.",
        .day = 19,
        .log = &.{
            .{ .day = 1, .hour = 0, .text = "You wake alone. Cold. Hungry." },
            .{ .day = 1, .hour = 9, .text = "You return with 3 food." },
            .{ .day = 3, .hour = 14.5, .text = "You finish a pair of Sandals." },
            .{ .day = 6, .hour = 21, .tone = .warn, .text = "You feel weak." },
            .{ .day = 11, .hour = 7.25, .text = "You return with 4 materials." },
            .{ .day = 14, .hour = 16, .tone = .good, .text = "The Root cellar slows what the larder loses." },
            .{ .day = 18, .hour = 11.75, .text = "You finish a second Hatchet. One is effect; one is stock." },
            .{ .day = 19, .hour = 0, .text = "Someone is walking the shoreline. Their pack carries made goods." },
        },
        .balances = .{
            .vigor = .{ .v = 14, .max = 15 },
            .food = 11.6,
            .biomass = 31,
            .goods = &.{
                .{ .id = "sandals", .n = 2 },
                .{ .id = "hatchet", .n = 2 },
                .{ .id = "root_cellar", .n = 1 },
                .{ .id = "leaf_bed", .n = 1 },
                .{ .id = "fish_rod", .n = 1 },
                .{ .id = "wire_snares", .n = 1 },
                .{ .id = "spear", .n = 1 },
            },
        },
    },
    .{
        .name = "act_one_build",
        .about = "Act I BUILD at the reference size: the full recipe table, scrolling when it overflows.",
        .day = 4,
        .view = 1,
        .balances = .{ .biomass = 12 },
    },
    .{
        .name = "gameover",
        .about = "The game-over curtain: the dead figure and Start over.",
        .screen = .gameover,
    },
    .{
        .name = "act_one_end",
        .about = "The Act I curtain, after the Shelter is built: the shelter scene from its first frame.",
        .screen = .act_one_end,
    },
    .{
        .name = "act_one_low_stock",
        .about = "Act I under scarcity: weary vigor, empty larder, nothing stockpiled (danger tones).",
        .day = 7,
        .balances = .{
            .vigor = .{ .v = 1.5, .max = 10 },
            .food = 0,
            .biomass = 0,
        },
    },
    .{
        .name = "act_one_passerby",
        .about = "Act I with a present passerby and a full satchel: the trade dialog can open.",
        .day = 12,
        .encounter = .present,
        .balances = .{
            .food = 11.6,
            .biomass = 31,
            .goods = &.{
                .{ .id = "sandals", .n = 2 },
                .{ .id = "hatchet", .n = 2 },
                .{ .id = "fish_rod", .n = 1 },
                .{ .id = "wire_snares", .n = 1 },
            },
        },
    },
    .{
        .name = "act_one_w760",
        .about = "Act I at the 760 width class: full-window stacked page grid.",
        .window_w = 760,
        .window_h = 900,
        .day = 19,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "act_one_w560",
        .about = "Act I at the 560 width class: reduced padding, two action columns.",
        .window_w = 560,
        .window_h = 900,
        .day = 19,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "act_one_w440",
        .about = "Act I at the 440 width class: one action column, hidden BUILD cost column.",
        .window_w = 440,
        .window_h = 900,
        .day = 19,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "act_one_hidpi",
        .about = "Act I at the reference width, 2x DPI: hit geometry and text cells at high-DPI.",
        .pixel_density = 2,
        .day = 19,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "act_one_scale110",
        .about = "Act I at the reference window, UI scale 110%: framed at about 818 logical pixels wide.",
        .ui_scale = .p110,
        .day = 19,
        .encounter = .present,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "act_one_scale125",
        .about = "Act I at the reference window, UI scale 125%: the 760 class, stacked.",
        .ui_scale = .p125,
        .day = 19,
        .encounter = .present,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "act_two_scale125",
        .about = "Act II ACTIONS at the reference window, UI scale 125%.",
        .screen = .act_two,
        .ui_scale = .p125,
        .day = 112,
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_two_actions",
        .about = "Act II shared shell on ACTIONS: VI..CO stockline, 20 verbs then both acts' generators, merchant strip.",
        .screen = .act_two,
        .day = 112,
        .balances = settlement_generator_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_two_build",
        .about = "Act II shared shell on BUILD: the shared BUILD pane over the 50 Act II recipes.",
        .screen = .act_two,
        .view = @intFromEnum(A2View.build),
        .day = 112,
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_two_w560",
        .about = "Act II at the 560 width class: compact padding, two action columns.",
        .screen = .act_two,
        .window_w = 560,
        .window_h = 900,
        .day = 112,
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_two_build_w560",
        .about = "Act II BUILD at the 560 width class: the page scrolls, the table takes its height.",
        .screen = .act_two,
        .view = @intFromEnum(A2View.build),
        .window_w = 560,
        .window_h = 900,
        .day = 112,
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_one_actions_generators",
        .about = "Act I ACTIONS with the GENERATORS kind toggle pressed: the held generators alone, the empty shack, their mode corners and underbars.",
        .day = 19,
        .kind = .generators,
        .balances = .{
            .food = 11.6,
            .biomass = 31,
            .goods = &.{
                .{ .id = "wire_snares", .n = 1, .mode = .on },
                .{ .id = "farm_bed", .n = 1, .mode = .auto },
            },
        },
    },
    .{
        .name = "act_one_shack_running",
        .about = "Act I ACTIONS with the generators alone and the shack running Make rope bag: the name row's recipe slot beside the snares' and the farm bed's.",
        .day = 19,
        .kind = .generators,
        .balances = .{
            .food = 11.6,
            .biomass = 31,
            .goods = &.{
                .{ .id = "shack", .n = 0, .recipe = "make_rope_bag", .mode = .on },
                .{ .id = "wire_snares", .n = 1, .mode = .on },
                .{ .id = "farm_bed", .n = 1, .mode = .auto },
            },
        },
    },
    .{
        .name = "act_one_recipes",
        .about = "Act I with the shack's recipe dialog open over ACTIONS, Make rope bag running.",
        .day = 19,
        .recipes_open = "shack",
        .balances = .{
            .food = 11.6,
            .biomass = 31,
            .goods = &.{
                .{ .id = "shack", .n = 0, .recipe = "make_rope_bag", .mode = .on },
                .{ .id = "wire_snares", .n = 1, .mode = .on },
                .{ .id = "farm_bed", .n = 1, .mode = .auto },
            },
        },
    },
    .{
        .name = "act_one_collapsed",
        .about = "Act I ACTIONS with the Status rail collapsed to its restore control.",
        .day = 19,
        .rail_collapsed = true,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "act_one_trade",
        .about = "Act I with the passerby's trade dialog open.",
        .day = 12,
        .encounter = .present,
        .trade_open = true,
        .balances = .{
            .food = 11.6,
            .biomass = 31,
            .goods = &.{
                .{ .id = "sandals", .n = 2 },
                .{ .id = "hatchet", .n = 2 },
                .{ .id = "fish_rod", .n = 1 },
            },
        },
    },
    .{
        .name = "act_one_menu",
        .about = "Act I with the session menu open over the frozen page.",
        .day = 19,
        .menu_open = true,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "title",
        .about = "The title screen: the menu over the attract loop.",
        .screen = .title,
    },
    .{
        .name = "title_settings",
        .about = "The title screen's settings panel.",
        .screen = .title,
        .title_screen = .settings,
    },
    .{
        .name = "title_credits",
        .about = "The title screen's credits.",
        .screen = .title,
        .title_screen = .credits,
    },
    .{
        .name = "menu_save",
        .about = "The session menu's save screen: three slots.",
        .day = 19,
        .menu_open = true,
        .menu_screen = .save,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "menu_settings",
        .about = "The session menu's settings panel.",
        .day = 19,
        .menu_open = true,
        .menu_screen = .settings,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "menu_quit",
        .about = "The session menu's quit confirmation.",
        .screen = .act_two,
        .day = 43,
        .menu_open = true,
        .menu_screen = .quit,
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_one_focus",
        .about = "Act I with keyboard focus three Tabs in: the focus-visible outline.",
        .day = 19,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
        .tab_presses = 3,
    },
    .{
        .name = "act_one_oversized",
        .about = "Act I in a 1400x1000 window: the terminal capped at 900x820 and centred on the ground.",
        .window_w = 1400,
        .window_h = 1000,
        .day = 19,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "act_one_reduced_motion",
        .about = "Act I under reduced motion with the Status rail collapsed: the rail snaps, nothing eases.",
        .day = 19,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
        .rail_collapsed = true,
        .reduced_motion = true,
    },
    .{
        .name = "title_w560",
        .about = "The title screen at the 560 width class.",
        .screen = .title,
        .window_w = 560,
        .window_h = 900,
    },
    .{
        .name = "menu_settings_w560",
        .about = "The session menu's settings at the 560 width class: the dialog narrows to the window.",
        .window_w = 560,
        .window_h = 900,
        .day = 19,
        .menu_open = true,
        .menu_screen = .settings,
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "act_two_trade_w560",
        .about = "The merchant dialog at the 560 width class: long lot copy wraps inside the narrow dialog.",
        .screen = .act_two,
        .window_w = 560,
        .window_h = 900,
        .day = 43,
        .balances = settlement_balances,
        .settlement = settlement,
        .trade_open = true,
    },
    .{
        .name = "act_two_exchange",
        .about = "Act II BUILD: the Exchange card opened, locked on population.",
        .screen = .act_two,
        .view = @intFromEnum(A2View.build),
        .day = 112,
        .balances = settlement_balances,
        .settlement = settlement,
        .exchange_open = true,
    },
    .{
        .name = "act_two_exchange_ready",
        .about = "Act II BUILD: the Exchange ready to build (population 520, inputs held).",
        .screen = .act_two,
        .view = @intFromEnum(A2View.build),
        .day = 140,
        .balances = settlement_balances,
        .settlement = exchange_settlement,
        .population = 520,
        .exchange_open = true,
    },
    .{
        .name = "act_two_exchange_standing",
        .about = "Act III identity: the Exchange standing, the market strip an EXCHANGE.",
        .screen = .act_two,
        .view = @intFromEnum(A2View.build),
        .day = 160,
        .balances = settlement_balances,
        .settlement = exchange_settlement,
        .exchange = .{ .standing = true },
        .population = 520,
        .exchange_open = true,
    },
    .{
        .name = "act_two_actions_hidden",
        .about = "Act II ACTIONS on the hidden view: Burn charcoal and the auto Garden bed hidden, dashed and dim.",
        .screen = .act_two,
        .day = 112,
        .hidden = &.{ "burn_charcoal", "tend_garden" },
        .show_hidden = true,
        .balances = settlement_generator_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_two_market",
        .about = "Act II MARKET: the neighbours focus view, by good (24 neighbours).",
        .screen = .act_two,
        .view = @intFromEnum(A2View.market),
        .day = 112,
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "market_people",
        .about = "MARKET by person, with a neighbour's deal open on the slip.",
        .screen = .act_two,
        .view = @intFromEnum(A2View.market),
        .day = 112,
        .balances = settlement_balances,
        .settlement = settlement,
        .market = .{ .group = 1, .pick_kind = 1, .pick = 0, .take = blk: {
            var take: [13]u16 = @splat(0);
            take[5] = 2;
            take[12] = 0;
            break :blk take;
        }, .give = blk: {
            var give: [13]u16 = @splat(0);
            give[12] = 8;
            break :blk give;
        } },
    },
    .{
        .name = "market_good",
        .about = "MARKET by good, with a good's cheapest sellers and best buyers on the slip.",
        .screen = .act_two,
        .view = @intFromEnum(A2View.market),
        .day = 112,
        .balances = settlement_balances,
        .settlement = settlement,
        .market = .{ .group = 2, .pick_kind = 2, .pick = 0 },
    },
    .{
        .name = "market_deal_good",
        .about = "MARKET by good: a deal opened from FOOD's detail, its BACK returning there and FOOD's row held.",
        .screen = .act_two,
        .view = @intFromEnum(A2View.market),
        .day = 112,
        .balances = settlement_balances,
        .settlement = settlement,
        .market = .{ .group = 2, .pick_kind = 1, .pick = 1, .from = 0, .take = blk: {
            var take: [13]u16 = @splat(0);
            take[0] = 4;
            break :blk take;
        } },
    },
    .{
        .name = "act_one_market",
        .about = "Act I MARKET: the focus view with nobody in it, the player's own row and nothing posted.",
        .view = 2,
        .day = 19,
        .balances = act_one_market_balances,
    },
    .{
        .name = "act_one_market_inventory",
        .about = "Act I MARKET's INVENTORY: what the lone actor holds, a spare pair of sandals and a spare hatchet, no price.",
        .view = 2,
        .day = 19,
        .balances = act_one_market_balances,
        .market = .{ .stall = true },
    },
    // --- Act I: query, building, Shelter, trade and working states ----------------------
    .{
        .name = "act_one_build_query",
        .about = "Act I BUILD searched for tools and sorted by time, quickest first.",
        .day = 19,
        .view = 1,
        .query = "type:tool",
        .sort = .{ .sort = 2, .dir = .ascending },
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "act_one_building",
        .about = "Act I BUILD with Sandals half built: the row's meter, time left and cancel corner.",
        .day = 19,
        .view = 1,
        .building = "sandals",
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    .{
        .name = "act_one_shelter_locked",
        .about = "Act I BUILD, the Shelter card open and locked: the rope bag and leaf bed not owned, vigor, food and goods short.",
        .day = 19,
        .view = 1,
        .milestone_open = true,
        .balances = .{ .food = 4, .biomass = 12, .goods = &five_verbs },
    },
    .{
        .name = "act_one_shelter_unfunded",
        .about = "Act I BUILD, the Shelter card open: every condition met, the materials short.",
        .day = 40,
        .view = 1,
        .milestone_open = true,
        .balances = .{ .vigor = .{ .v = 15, .max = 15 }, .food = 16, .biomass = 31, .goods = &shelter_goods },
    },
    .{
        .name = "act_one_shelter_ready",
        .about = "Act I BUILD, the Shelter card open and ready to build.",
        .day = 44,
        .view = 1,
        .milestone_open = true,
        .balances = .{ .vigor = .{ .v = 15, .max = 15 }, .food = 16, .biomass = 250, .goods = &shelter_goods },
    },
    .{
        .name = "act_one_shelter_busy",
        .about = "Act I BUILD, the Shelter card open: everything on hand, the hands on a Spear half built.",
        .day = 44,
        .view = 1,
        .milestone_open = true,
        .building = "spear",
        .balances = .{ .vigor = .{ .v = 15, .max = 15 }, .food = 16, .biomass = 250, .goods = &shelter_goods },
    },
    .{
        .name = "act_one_shelter_building",
        .about = "Act I BUILD, the Shelter card open and half built: the order paid, the CTA's underbar at half.",
        .day = 47,
        .view = 1,
        .milestone_open = true,
        .building = "shelter",
        .balances = .{ .vigor = .{ .v = 15, .max = 15 }, .food = 16, .biomass = 10, .goods = &shelter_goods },
    },
    .{
        .name = "act_one_shelter_building_closed",
        .about = "Act I BUILD, the Shelter half built with its card closed: the bar's readiness, progress and CTA.",
        .day = 47,
        .view = 1,
        .building = "shelter",
        .balances = .{ .vigor = .{ .v = 15, .max = 15 }, .food = 16, .biomass = 10, .goods = &shelter_goods },
    },
    .{
        .name = "act_one_trade_sell",
        .about = "Act I with the passerby's trade dialog open on SELL.",
        .day = 12,
        .encounter = .present,
        .trade_open = true,
        .trade_mode = 1,
        .balances = .{
            .food = 11.6,
            .biomass = 31,
            .goods = &.{
                .{ .id = "sandals", .n = 2 },
                .{ .id = "hatchet", .n = 2 },
                .{ .id = "fish_rod", .n = 1 },
                .{ .id = "wire_snares", .n = 1 },
            },
        },
    },
    .{
        .name = "act_one_foraging",
        .about = "Act I ACTIONS with Forage two thirds done: the running tile's underbar.",
        .day = 19,
        .working = "forage",
        .balances = .{ .food = 11.6, .biomass = 31, .goods = &five_verbs },
    },
    // --- Act II: filtered, empty, trade, Exchange and collapsed states ------------------
    .{
        .name = "act_two_actions_filtered",
        .about = "Act II ACTIONS filtered to the verbs that yield food.",
        .screen = .act_two,
        .day = 112,
        .query = "out:food",
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_two_build_none",
        .about = "Act II BUILD with a query nothing answers: the empty table.",
        .screen = .act_two,
        .view = @intFromEnum(A2View.build),
        .day = 112,
        .query = "zeppelin",
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_two_trade_sell",
        .about = "Act II merchant dialog open on SELL.",
        .screen = .act_two,
        .day = 112,
        .trade_open = true,
        .trade_mode = 1,
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_two_trade_sold_out",
        .about = "Act II merchant dialog with the fiber and fuel lots sold out.",
        .screen = .act_two,
        .day = 112,
        .trade_open = true,
        .trade_taken = &.{ 3, 0, 2 },
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_two_trade_poor",
        .about = "Act II merchant dialog with 4 coin: every lot refused for coin.",
        .screen = .act_two,
        .day = 112,
        .trade_open = true,
        .balances = settlement_balances,
        .settlement = poor_settlement,
    },
    .{
        .name = "act_two_merchant_away",
        .about = "Act II with the merchant away downriver: the strip dim, TRADE disabled.",
        .screen = .act_two,
        .day = 112,
        .merchant_away = true,
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_two_exchange_unfunded",
        .about = "Act II BUILD: the Exchange's conditions met, its inputs short.",
        .screen = .act_two,
        .view = @intFromEnum(A2View.build),
        .day = 140,
        .balances = settlement_balances,
        .settlement = .{ .stocks = settlement.stocks },
        .population = 520,
        .exchange_open = true,
    },
    .{
        .name = "market_stall",
        .about = "MARKET's INVENTORY on OFFERS: what the player holds, what it offers and who would buy.",
        .screen = .act_two,
        .view = @intFromEnum(A2View.market),
        .day = 112,
        .balances = market_stall_balances,
        .settlement = settlement,
        .market = .{ .stall = true },
    },
    .{
        .name = "market_stall_wants",
        .about = "MARKET's INVENTORY on WANTS: what neighbours offer, what the player wants and who would sell.",
        .screen = .act_two,
        .view = @intFromEnum(A2View.market),
        .day = 112,
        .balances = settlement_balances,
        .settlement = settlement,
        .market = .{ .stall = true, .side = 1 },
    },
    .{
        .name = "act_two_collapsed",
        .about = "Act II ACTIONS with the Status rail collapsed.",
        .screen = .act_two,
        .day = 112,
        .rail_collapsed = true,
        .balances = settlement_balances,
        .settlement = settlement,
    },
    .{
        .name = "act_two_trade",
        .about = "Act II with the merchant's trade dialog open.",
        .screen = .act_two,
        .day = 112,
        .trade_open = true,
        .balances = settlement_balances,
        .settlement = settlement,
    },
};

/// Find a spec by name, or null when the catalog has no such fixture.
pub fn find(name: []const u8) ?Spec {
    for (catalog) |spec| {
        if (std.mem.eql(u8, spec.name, name)) return spec;
    }
    return null;
}

/// Convert one pre-base fixture dimension to whole SDL client pixels. Specs stay in the
/// prototype's logical space; the default UI base factor is applied only at the window boundary.
fn physicalWindowDimension(logical: f32) f32 {
    return @round(logical * ha.res.Settings.UiScale.base);
}

/// The deterministic view metrics a spec resolves to, computed the same way `build_ui`'s
/// prologue does — from the fixture's physical SDL client size and pixel density against the
/// `900x820` reference. Pure, so the responsive class a fixture targets is unit-testable.
pub fn metricsOf(spec: Spec) uic.view.ViewMetrics {
    return uic.view.computeZoomed(
        physicalWindowDimension(spec.window_w),
        physicalWindowDimension(spec.window_h),
        spec.pixel_density,
        spec.ui_scale.factor(),
    );
}

/// The frame a fixture's screen first renders, when its run has reached the seeded state:
/// `NewRun`, written on frame 1, begins the run at the top of tick 3 (`new_run` requests Act I in
/// tick 2, and `begin_run` enters it in tick 3, the player with it); the seed and the state the
/// build of frame 3 writes land in tick 4, and the state's transition applies at the top of tick
/// 5. The tests hold every fixture to it.
const settled_frame = 5;

/// One frame's `DebugPoke`s, at the player.
const Pokes = struct {
    writer: ecs.EventWriter(DebugPoke),
    agent: Entity,

    fn push(self: Pokes, what: DebugPoke.What) void {
        _ = self.writer.push(.{ .agent = self.agent, .what = what });
    }
};

/// Write this frame's events for `spec`, which the schedule's next tick applies. With no living
/// player on the title, `NewRun`, as the title's New game asks; once the player lives, a
/// `DebugPoke` for the spec's state while the run stands in another with no transition pending,
/// and the seed (`seed`) every frame. A frame's pokes still stand while the next frame writes its
/// own, so a frame writes at most half the events store's capacity; the tests hold every fixture
/// to it.
fn write(game: *ha.sim.res.Resources, world: *const World, spec: Spec) void {
    const living = ecs.ConstMaybeSingle(.{ Entity, comp.Vigor, ecs.With(tag.Player) }){ .world = world };
    const player = living.get() orelse {
        if (game.states.in(.title) and game.states.next == null) _ = game.events.writer(ha.sim.events.NewRun).push(.{});
        return;
    };
    const pokes = Pokes{ .writer = game.events.writer(DebugPoke), .agent = player[0] };
    const want = stateOf(spec);
    if (!game.states.in(want) and game.states.next == null) pokes.push(.{ .state = want });
    seed(pokes, game, spec);
}

/// Push a spec's seed for the player, in the order it applies: the tick's time held still, the
/// clock, the passerby, the log, the body, the goods and the buildings (with what each generator
/// runs) and what they do, the settlement, the neighbour book, the merchant, the Exchange and the
/// population, the work in progress, and last what is in reach after all that. What a fixture pins
/// is pushed every frame; what a handler may change and the fixture leaves to it (the book, the
/// merchant's visit, the Exchange, the population) only until the run holds it.
fn seed(pokes: Pokes, game: *const ha.sim.res.Resources, spec: Spec) void {
    const cat = &game.catalog;
    const sim = &game.sim;

    // Time: none passes, so every seeded value renders as it was set.
    pokes.push(.hold);

    // Clock: the start of the requested day, so the header's day counter is deterministic. The
    // production page derives `day = 1 + elapsed/secs_per_day`.
    pokes.push(.{ .day = spec.day });

    // Encounter: `present` is dealable with a full satchel; `absent` is the dormant default. The
    // visit `id` is fixed so a captured quote revalidates.
    pokes.push(.{ .passerby = switch (spec.encounter) {
        .absent => .absent,
        .present => .present,
    } });

    // Log: replace the run's history with the fixture's, so a long feed is reproducible.
    if (spec.log.len > 0) {
        pokes.push(.clear_log);
        for (spec.log) |line| pokes.push(logLine(line));
    }

    // Balances: each requested field to its exact value, leaving the spawn baseline for any field
    // the spec left null.
    const b = spec.balances;
    if (b.vigor) |v| pokes.push(.{ .vigor = .{ .v = v.v, .max = v.max } });
    if (b.food) |f| pokes.push(.{ .food = f });
    if (b.biomass) |mat| pokes.push(.{ .biomass = mat });
    if (b.metabolism) |rate| pokes.push(.{ .rate = rate });

    // The goods' and the buildings' amounts, each by its tag, and what a generator runs.
    for (b.goods) |pair| {
        if (cat.goodIndex(pair.id)) |gi| {
            pokes.push(.{ .good = .{ .gi = @intCast(gi), .count = pair.n } });
        } else if (cat.buildingIndex(pair.id)) |bi| {
            pokes.push(.{ .building = .{ .bi = @intCast(bi), .count = pair.n } });
        } else continue;
        if (pair.recipe == null and pair.mode == null) continue;
        const ai = if (pair.recipe) |r| cat.actionIndex(r) else ha.sim.queries.capital.generatorOf(cat, pair.id);
        if (pair.recipe != null) if (cat.buildingIndex(pair.id)) |bi| {
            pokes.push(.{ .attach = .{ .bi = @intCast(bi), .ai = if (ai) |a| @as(u16, @intCast(a)) else null } });
        };
        if (ai) |a| if (pair.mode) |mode| pokes.push(.{ .recipe_mode = .{ .ai = @intCast(a), .mode = mode } });
    }
    pokes.push(.settle);

    // A settlement: its stocks, and a build in progress half done.
    if (spec.settlement) |st| {
        for (st.stocks) |a| pokes.push(.{ .stock = .{ .item = @intFromEnum(a.item), .n = a.n } });
        if (st.building) |id| building(pokes, cat, id);
    }
    // The run reaches Act II and Act III by a transition (`DebugPoke.state`), and Act III's crosses
    // no curtain, so the neighbour book is seeded here as the curtain seeds it; once, so the
    // MARKET's posts and deals stand from frame to frame.
    if (spec.screen == .act_two and !sim.neighbours.seeded) pokes.push(.neighbours);
    // The merchant two fifths into its three-day stay, as the prototype reads (`2.4 DAYS`), or away
    // downriver for a day, with the lots the spec has sold; once, before its clock has started, so
    // the lots a deal takes stand.
    if (sim.merchant.remaining < 0) {
        var taken: @FieldType(ha.sim.res.market.MerchantVisit, "taken") = @splat(0);
        if (spec.trade_taken) |sold| for (sold, 0..) |n, i| {
            if (i < taken.len) taken[i] = n;
        };
        const days: f32 = if (spec.merchant_away) 1 else 2.4;
        pokes.push(.{ .merchant = .{ .present = !spec.merchant_away, .days = days, .taken = taken } });
    }
    // The Exchange standing and the population, until the run holds them: nothing in the run
    // takes either back.
    if (spec.exchange.standing and !sim.exchange.standing) pokes.push(.{ .exchange = spec.exchange });
    if (spec.population) |people| if (sim.population != people) pokes.push(.{ .population = people });

    if (spec.building) |id| building(pokes, cat, id);
    // An action in progress, two thirds done (the running tile's underbar).
    if (spec.working) |id| if (cat.actionIndex(id)) |ai| pokes.push(.{ .busy = .{ .doing = .{ .labor = @intCast(ai) }, .left = 1.0 / 3.0 } });

    // A seeded state is set, not reached: the Act I buildings already listed and affordable are
    // seen, so `track_reach` does not announce a fixture's stock as news.
    pokes.push(.reach_seen);
}

/// A build of `id` in progress, half done (Act I's BUILD row with its cancel corner).
fn building(pokes: Pokes, cat: *const ha.sim.roster.Catalog, id: []const u8) void {
    const bi = cat.buildingIndex(id) orelse return;
    pokes.push(.{ .busy = .{ .doing = .{ .build = @intCast(bi) }, .left = 0.5 } });
}

/// A seeded log line as its poke, the text copied into the event's buffer. Every fixture's lines
/// fit it: the tests hold them to `log.max_len`.
fn logLine(line: LogLine) DebugPoke.What {
    var poke: @FieldType(DebugPoke.What, "log_line") = .{ .day = line.day, .hour = line.hour, .tone = line.tone, .len = @intCast(line.text.len), .text = @splat(0) };
    @memcpy(poke.text[0..line.text.len], line.text);
    return .{ .log_line = poke };
}

/// Build the fixture: write the frame's events (`write`), resize the real window to the spec's
/// base-scaled physical client size so the live prologue's metrics agree with the spec's, put the
/// spec's view metrics back over the prologue's (the window's pixel density is not the spec's),
/// and, once the run has reached its seeded state, set the first frame's host state and render
/// the production page. Before `settled_frame` it renders nothing and holds the run paused.
/// Touches the platform (window resize), so it is not unit-tested; the conversion and the events
/// are covered by the `physicalWindowDimension`, `metricsOf` and settled-fixture tests.
pub fn build_fixture(ctx: *uic.UiCtx, world: *const World, name: []const u8) !uic.Trees {
    const spec = find(name) orelse catalog[0];
    const m = metricsOf(spec);
    ctx.res.view.metrics = m;
    ctx.res.view.scale = m.dpi_scale;
    ctx.res.settings.ui_scale = spec.ui_scale;

    // Match the live window to the spec's physical client size so the prologue's metrics equal
    // the spec's. A resize failure is non-fatal — `view.metrics` is already the spec's, and the
    // prologue degrades to the window's real size.
    ctx.res.platform.window.setSize(
        @intFromFloat(physicalWindowDimension(spec.window_w)),
        @intFromFloat(physicalWindowDimension(spec.window_h)),
    ) catch {};

    if (spec.screen != .title) ctx.res.route = .game;
    if (spec.reduced_motion) ctx.res.motion.reduced_motion = true;

    write(&ctx.res.game, world, spec);
    // No time passes while the run settles, before the seed's hold is in place, and nothing is
    // shown.
    if (ctx.frame < settled_frame) {
        ctx.res.playback.paused = true;
        return &.{};
    }
    // The screen's first frame: the fixture opens its view, rail, dialog, curtain and menu there,
    // and the controls own them after, so the seeded screen stays navigable.
    const first = ctx.frame == settled_frame;
    if (first) ctx.res.playback.paused = false;
    // The slots are empty whatever the saves folder holds, so a fixture renders alike everywhere.
    if (first) ctx.res.saves.slots = @splat(.{});
    // The curtain stands over a run already in Act II, opened (and pausing it) as `ActEnded`
    // would open it.
    if (first and spec.screen == .act_one_end) _ = ctx.res.curtain.show(&ctx.res.playback);
    // The focus order exists once the first frame has ended; Tab from there.
    const second = ctx.frame == settled_frame + 1;
    if (second) for (0..spec.tab_presses) |_| {
        _ = ctx.moveFocus(.next, true);
    };
    const opening: ?usize = if (first) spec.view else null;
    const collapsed: ?bool = if (first and spec.rail_collapsed) true else if (first and spec.rail_open) false else null;
    const open_trade = first and spec.trade_open;
    if (first and spec.menu_open) {
        ctx.res.menu.show(&ctx.res.playback);
        ctx.res.menu.screen = spec.menu_screen;
    }
    return switch (spec.screen) {
        .act_one => try p_playgame(ctx, world, .{
            .initial_view = opening,
            .initial_collapsed = collapsed,
            .open_trade = open_trade,
            .open_recipes = if (first) spec.recipes_open else null,
            .initial_query = if (first) spec.query else null,
            .initial_sort = if (first) catalogOf(spec, &ctx.res.game.catalog) else null,
            .milestone_open = first and spec.milestone_open,
            .trade_mode = if (second) spec.trade_mode else null,
            .market = if (first) spec.market else null,
        }),
        .act_two => try p_act_two(ctx, world, .{
            .initial_view = opening,
            .initial_collapsed = collapsed,
            .open_trade = open_trade,
            .market = if (first) spec.market else null,
            .exchange_open = first and spec.exchange_open,
            .initial_query = if (first) spec.query else null,
            .initial_sort = if (first) catalogOf(spec, &ctx.res.game.catalog) else null,
            .trade_mode = if (second) spec.trade_mode else null,
        }),
        .gameover => try p_gameover(ctx, world),
        .act_one_end => try p_act_one_end(ctx),
        .title => blk: {
            // The attract loop is pinned (the page adds this frame's real time after) and the
            // title screen is the spec's from the first frame.
            ctx.res.title.attract_s = spec.attract_s;
            if (first) ctx.res.title.screen = spec.title_screen;
            ctx.res.route = .title;
            break :blk try p_title(ctx, world);
        },
    };
}

/// The first frame's catalog state: `sort` with the ACTIONS pane's kind, hidden set and hidden
/// view folded in. Null when the spec seeds none of them, so the view keeps its own.
fn catalogOf(spec: Spec, cat: *const ha.sim.roster.Catalog) ?uic.UiState.CatalogState {
    if (spec.sort == null and spec.kind == .all and spec.hidden.len == 0 and !spec.show_hidden) return null;
    var cs = spec.sort orelse uic.UiState.CatalogState{};
    cs.kind = @intFromEnum(spec.kind);
    cs.show_hidden = spec.show_hidden;
    for (spec.hidden) |id| if (t.actionsSlotOf(cat, id)) |n| cs.hidden.set(n);
    return cs;
}

/// The state a spec's screen shows: Act II with the Exchange standing is Act III, and the
/// curtain stands over a world already in Act II.
pub fn stateOf(spec: Spec) ha.sim.GameState {
    return switch (spec.screen) {
        .act_one => .act_one,
        .act_two => if (spec.exchange.standing) .act_three else .act_two,
        .act_one_end => .act_two,
        .gameover => .game_over,
        .title => .title,
    };
}

// =============================== Tests (pure, SDL-free) ===================================
// The catalog and the events it writes are deterministic data, run through the real schedule
// over a `World` + `sim.Resources` as the host runs its frames, a tick and then the build's
// events, with no time passing. No window, no font: the determinism contract is what is
// asserted, not any pixel.

const testing = std.testing;

/// A fixture settled on its first frame, for the tests. The caller frees it with `freeRig`.
const Rig = struct { res: ha.sim.res.Resources, world: World, player: Entity };

fn seedRig(spec: Spec) !Rig {
    var diag: ha.sim.roster.Diagnostics = .{};
    var res: ha.sim.res.Resources = .{ .catalog = try ha.sim.roster.load(testing.allocator, ha.sim.roster.shipped, &diag) };
    errdefer res.catalog.deinit();
    var world = try World.init(testing.allocator);
    errdefer world.deinit();

    // The frames up to the screen's first, each a tick and then what its build writes.
    for (0..settled_frame) |_| {
        ha.sim.schedule.tick(&world, &res);
        write(&res, &world, spec);
    }
    const living = ecs.ConstMaybeSingle(.{ Entity, comp.Vigor, ecs.With(tag.Player) }){ .world = &world };
    const player = living.get() orelse return error.NoPlayer;
    return .{ .res = res, .world = world, .player = player[0] };
}

fn freeRig(rig: *Rig) void {
    rig.world.deinit();
    rig.res.catalog.deinit();
}

test "catalog names are unique and findable; an unknown name is null" {
    for (catalog, 0..) |a, i| {
        for (catalog[i + 1 ..]) |b| {
            try testing.expect(!std.mem.eql(u8, a.name, b.name));
        }
        try testing.expect(find(a.name) != null);
    }
    try testing.expect(find("no_such_fixture") == null);
}

test "fixture dimensions convert from pre-base logical units to whole SDL client pixels" {
    try testing.expectEqual(@as(f32, 990), physicalWindowDimension(900));
    try testing.expectEqual(@as(f32, 902), physicalWindowDimension(820));
    try testing.expectEqual(@as(f32, 836), physicalWindowDimension(760));
    try testing.expectEqual(@as(f32, 616), physicalWindowDimension(560));
    try testing.expectEqual(@as(f32, 484), physicalWindowDimension(440));
}

test "width-class fixtures resolve to their intended responsive class" {
    try testing.expectEqual(uic.view.WidthClass.full, metricsOf(find("act_one_default").?).width_class);
    try testing.expectEqual(uic.view.WidthClass.w760, metricsOf(find("act_one_w760").?).width_class);
    try testing.expectEqual(uic.view.WidthClass.w560, metricsOf(find("act_one_w560").?).width_class);
    try testing.expectEqual(uic.view.WidthClass.w440, metricsOf(find("act_one_w440").?).width_class);
}

test "the reference fixture launches at 990x902 and resolves to 900x820 logical" {
    const m = metricsOf(find("act_one_default").?);
    try testing.expect(m.framed());
    try testing.expectEqual(@as(f32, 990), m.px_w);
    try testing.expectEqual(@as(f32, 902), m.px_h);
    try testing.expectApproxEqAbs(@as(f32, 900), m.logical_w, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 820), m.logical_h, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 900), m.terminal.w, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 820), m.terminal.h, 1e-3);
    try testing.expectApproxEqAbs(@as(f32, 1.1), m.dpi_scale, 1e-6);
}

test "fixture UI scale options apply above the default base-sized window" {
    const scale110 = metricsOf(find("act_one_scale110").?);
    try testing.expect(scale110.framed());
    try testing.expectApproxEqAbs(@as(f32, 900.0 / 1.1), scale110.logical_w, 1e-3);

    const scale125 = metricsOf(find("act_one_scale125").?);
    try testing.expectEqual(uic.view.WidthClass.w760, scale125.width_class);
    try testing.expectApproxEqAbs(@as(f32, 720), scale125.logical_w, 1e-3);
}

test "the high-DPI fixture fixes the scale to 2x the base without changing logical size" {
    const m = metricsOf(find("act_one_hidpi").?);
    try testing.expectApproxEqAbs(@as(f32, 2.2), m.dpi_scale, 1e-6);
    try testing.expectApproxEqAbs(@as(f32, 900), m.logical_w, 1e-3);
    try testing.expectEqual(uic.view.WidthClass.full, m.width_class);
}

test "seed pins the game clock to the start of the requested day" {
    var rig = try seedRig(find("act_one_working").?); // day 19
    defer freeRig(&rig);
    const day = 1 + @as(u64, @intFromFloat(rig.res.sim.elapsed / rig.res.config.secs_per_day));
    try testing.expectEqual(@as(u64, 19), day);
}

test "seed writes the exact balances a fixture names and leaves others at baseline" {
    var rig = try seedRig(find("act_one_working").?);
    defer freeRig(&rig);
    const e = rig.player;
    const holdings = ha.sim.queries.holdings;

    // The body, and the stockpiles as the goods that count toward them.
    try testing.expectEqual(comp.Vigor{ .v = 14, .max = 15 }, rig.world.get(e, comp.Vigor).?.*);
    try testing.expectEqual(@as(f32, 12), holdings.total(&rig.world, e, comp.Food));
    try testing.expectEqual(@as(f32, 31), holdings.total(&rig.world, e, comp.Biomass));
    try testing.expectEqual(@as(f32, 12), holdings.amount(&rig.world, e, .Corn));
    try testing.expectEqual(@as(f32, 31), holdings.amount(&rig.world, e, .Wood));

    // The goods held and the buildings raised, each by its tag.
    try testing.expectEqual(@as(f32, 2), holdings.amount(&rig.world, e, .Sandals));
    try testing.expectEqual(@as(f32, 2), holdings.amount(&rig.world, e, .Hatchet));
    try testing.expectEqual(@as(f32, 1), holdings.amount(&rig.world, e, .RootCellar));
    try testing.expectEqual(@as(f32, 1), holdings.amount(&rig.world, e, .WireSnares));

    // The owned tools open the verbs they gate.
    const cat = &rig.res.catalog;
    const tally = holdings.tally(&rig.world, e).?;
    for ([_][]const u8{ "chop_wood", "go_fish", "hunt" }) |verb| {
        try testing.expect(ha.sim.queries.effects.held(cat, &tally, ha.sim.roster.find_recipe(cat, verb).?));
    }
}

test "the ACTIONS fixtures open on the kind and the hidden view they name" {
    var rig = try seedRig(find("act_one_actions_generators").?);
    defer freeRig(&rig);
    const cat = &rig.res.catalog;
    var spec = find("act_one_actions_generators").?;
    spec.kind = .all;
    spec.hidden = &.{ "scavenge", "FarmBed" };
    spec.show_hidden = true;
    const hidden = catalogOf(spec, cat).?;
    try testing.expect(hidden.show_hidden);
    try testing.expectEqual(@as(usize, 2), hidden.hidden.count());
    try testing.expect(hidden.hidden.isSet("scavenge"));
    try testing.expect(hidden.hidden.isSet("FarmBed"));
    const kind = catalogOf(find("act_one_actions_generators").?, cat).?;
    try testing.expectEqual(@as(u8, @intFromEnum(t.ActionsShow.generators)), kind.kind);
    try testing.expectEqual(@as(usize, 0), kind.hidden.count());
    try testing.expect(catalogOf(find("act_one_default").?, cat) == null);
}

test "the default fixture leaves the spawn baseline untouched" {
    var rig = try seedRig(find("act_one_default").?);
    defer freeRig(&rig);
    const e = rig.player;
    const holdings = ha.sim.queries.holdings;
    // No body balance named: rested spawn vigor (10/10), and no good that counts toward FOOD or
    // MATERIALS.
    try testing.expectEqual(ha.sim.baselines.vigor_ceiling, rig.world.get(e, comp.Vigor).?.v);
    try testing.expectEqual(@as(f32, 0), holdings.total(&rig.world, e, comp.Food));
    try testing.expectEqual(@as(f32, 0), holdings.total(&rig.world, e, comp.Biomass));
    // Only the three generators are named: no tool is owned.
    try testing.expectEqual(@as(f32, 1), holdings.amount(&rig.world, e, .Shack));
    try testing.expectEqual(@as(f32, 0), holdings.amount(&rig.world, e, .Sandals));
    // No passerby.
    try testing.expect(!market.dealable(&rig.res.sim.encounter));
}

test "the passerby fixture seeds a dealable encounter with a full satchel" {
    var rig = try seedRig(find("act_one_passerby").?);
    defer freeRig(&rig);
    try testing.expect(market.dealable(&rig.res.sim.encounter));
    const sched = ha.sim.market.Schedule{};
    try testing.expectEqual(sched.satchel[@backingInt(ha.sim.market.Ware.food)], market.stockOf(&rig.res.sim.encounter, .food));
    try testing.expectEqual(sched.satchel[@backingInt(ha.sim.market.Ware.biomass)], market.stockOf(&rig.res.sim.encounter, .biomass));
}

test "the low-stock fixture reaches a danger-toned scarcity state" {
    var rig = try seedRig(find("act_one_low_stock").?);
    defer freeRig(&rig);
    const e = rig.player;
    const vigor = rig.world.get(e, comp.Vigor).?;
    // Weary/spent band and no food or materials: the danger tones the screenshot matrix wants.
    try testing.expect(vigor.v / vigor.max <= rig.res.config.weary_frac);
    try testing.expectEqual(@as(f32, 0), ha.sim.queries.holdings.total(&rig.world, e, comp.Food));
    try testing.expectEqual(@as(f32, 0), ha.sim.queries.holdings.total(&rig.world, e, comp.Biomass));
}

test "seeding is deterministic: the same spec yields identical state twice" {
    const Observed = struct { elapsed: f32, vigor: f32, biomass: f32 };
    const spec = find("act_one_working").?;
    var seen: [2]Observed = undefined;
    for (&seen) |*o| {
        var rig = try seedRig(spec);
        defer freeRig(&rig);
        o.* = .{
            .elapsed = rig.res.sim.elapsed,
            .vigor = rig.world.get(rig.player, comp.Vigor).?.v,
            .biomass = ha.sim.queries.holdings.total(&rig.world, rig.player, comp.Biomass),
        };
    }
    try testing.expectEqual(seen[0], seen[1]);
}

test "each screen's fixture puts the run in the state that screen shows" {
    try testing.expectEqual(ha.sim.GameState.act_one, stateOf(find("act_one_low_stock").?));
    try testing.expectEqual(ha.sim.GameState.game_over, stateOf(find("gameover").?));
    for (catalog) |spec| switch (spec.screen) {
        .title => try testing.expectEqual(ha.sim.GameState.title, stateOf(spec)),
        else => {},
    };
}

test "every fixture settles by its first frame in the state its screen shows, its stockpiles what it names, its events within the events store" {
    for (catalog) |spec| {
        var rig = try seedRig(spec);
        defer freeRig(&rig);
        testing.expect(rig.res.states.in(stateOf(spec)) and rig.res.states.next == null) catch |err| {
            std.debug.print("fixture {s} is in {s}\n", .{ spec.name, @tagName(rig.res.states.current) });
            return err;
        };
        // Each stockpile it names reads that amount, the goods that count toward it; a settlement
        // names only stockpiles the table seeds.
        if (spec.settlement) |st| for (st.stocks) |a| {
            try testing.expect(for (stockpile_goods) |entry| {
                if (std.mem.eql(u8, entry[0], a.stockpile)) break true;
            } else false);
        };
        inline for (stockpile_goods) |entry| if (named(spec, entry[0])) |n| {
            const have = ha.sim.queries.holdings.total(&rig.world, rig.player, @field(comp, ha.sim.kernel.text.pascal(entry[0])));
            testing.expectEqual(@as(f32, @floatFromInt(n)), have) catch |err| {
                std.debug.print("fixture {s}: {s} reads {d}\n", .{ spec.name, entry[0], have });
                return err;
            };
        };
        // Two frames of pokes stand at once; none was refused.
        try testing.expectEqual(@as(u32, 0), rig.res.events.dropped(DebugPoke));
        try testing.expectEqual(spec.day, 1 + @as(u32, @intFromFloat(rig.res.sim.elapsed / rig.res.config.secs_per_day)));
    }
}

/// The amount `spec` seeds stockpile `name` at, its settlement's over its balances', or null.
fn named(spec: Spec, name: []const u8) ?u32 {
    if (spec.settlement) |st| for (st.stocks) |a| {
        if (std.mem.eql(u8, a.stockpile, name)) return a.n;
    };
    if (std.mem.eql(u8, name, "food")) return spec.balances.food;
    if (std.mem.eql(u8, name, "biomass")) return spec.balances.biomass;
    return null;
}

test "a fixture's log is its history, each line at its day and hour, and the clock the day's" {
    var rig = try seedRig(find("act_one_working").?);
    defer freeRig(&rig);
    const spec = find("act_one_working").?;
    const log = &rig.res.sim.log;
    const spd = rig.res.config.secs_per_day;
    try testing.expectEqual(spec.log.len, log.count);
    try testing.expectEqual(@as(u64, spec.log.len), log.pushed);
    for (spec.log, 0..) |line, i| {
        const entry = log.get(spec.log.len - 1 - i);
        // The entry's live bytes, what `Entry.text` answers.
        try testing.expectEqualStrings(line.slice(), entry.buf[0..entry.len]);
        try testing.expectEqual(line.tone, entry.tone);
        try testing.expectEqual(@as(f32, @floatFromInt(line.day - 1)) * spd + ha.sim.hours_to_secs(line.hour, spd), entry.at);
    }
    try testing.expectEqual(rig.res.sim.elapsed, log.now);
}

test "a fixture without a history keeps the run's opening line" {
    var rig = try seedRig(find("act_one_low_stock").?);
    defer freeRig(&rig);
    try testing.expectEqual(@as(usize, 1), rig.res.sim.log.count);
    const entry = rig.res.sim.log.get(0);
    try testing.expectEqualStrings(ha.sim.res.opening_line, entry.buf[0..entry.len]);
}

test "a fixture's work in progress stands at the fraction it names" {
    {
        var rig = try seedRig(find("act_one_building").?);
        defer freeRig(&rig);
        const b = rig.world.get(rig.player, comp.Busy).?;
        try testing.expect(b.doing == .build);
        try testing.expectEqual(b.total * 0.5, b.remaining);
    }
    {
        var rig = try seedRig(find("act_one_foraging").?);
        defer freeRig(&rig);
        const b = rig.world.get(rig.player, comp.Busy).?;
        try testing.expect(b.doing == .labor);
        try testing.expectApproxEqAbs(b.total / 3, b.remaining, 1e-4);
    }
}

test "a fixture holds its run's time still: frames that pass time leave every seeded value as it was set" {
    var rig = try seedRig(find("act_one_shelter_building").?);
    defer freeRig(&rig);
    const spd = rig.res.config.secs_per_day;
    // The frames after the first, each giving the tick its time as the host does.
    for (0..3) |_| {
        rig.res.time.dt = 0.05;
        ha.sim.schedule.tick(&rig.world, &rig.res);
        write(&rig.res, &rig.world, find("act_one_shelter_building").?);
    }
    try testing.expectEqual(@as(f32, 46) * spd, rig.res.sim.elapsed);
    try testing.expectEqual(@as(f32, 16), ha.sim.queries.holdings.total(&rig.world, rig.player, comp.Food));
    const b = rig.world.get(rig.player, comp.Busy).?;
    try testing.expectEqual(b.total * 0.5, b.remaining);
}

test "an Act II fixture is past the curtain, the merchant two fifths into its stay" {
    var rig = try seedRig(find("act_two_actions").?);
    defer freeRig(&rig);
    const spd = rig.res.config.secs_per_day;
    try testing.expect(rig.res.states.in(.act_two));
    try testing.expect(rig.res.sim.merchant.present);
    try testing.expectApproxEqAbs(2.4 * spd, rig.res.sim.merchant.remaining, 1e-3);
    // The granary going up, half done.
    const b = rig.world.get(rig.player, comp.Busy).?;
    try testing.expect(b.doing == .build);
    try testing.expectEqual(b.total * 0.5, b.remaining);
}

test "Act II fixtures seed the merchant away, its lots sold, and the Exchange standing in Act III" {
    {
        var rig = try seedRig(find("act_two_merchant_away").?);
        defer freeRig(&rig);
        try testing.expect(!rig.res.sim.merchant.present);
        try testing.expectEqual(rig.res.config.secs_per_day, rig.res.sim.merchant.remaining);
    }
    {
        var rig = try seedRig(find("act_two_trade_sold_out").?);
        defer freeRig(&rig);
        const sold = find("act_two_trade_sold_out").?.trade_taken.?;
        for (sold, 0..) |n, i| try testing.expectEqual(n, rig.res.sim.merchant.taken[i]);
    }
    {
        var rig = try seedRig(find("act_two_exchange_standing").?);
        defer freeRig(&rig);
        try testing.expect(rig.res.states.in(.act_three));
        try testing.expect(rig.res.sim.exchange.standing);
        try testing.expectEqual(@as(f32, 520), rig.res.sim.population);
    }
}
