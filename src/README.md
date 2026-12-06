# The Simulation

The game's model and the loop that runs it: the ECS, the components, the systems, and the
per-agent actions and capital goods.

The UI engine is [`ui/README.md`](ui/README.md) and its host binding is
[`ui_client/README.md`](ui_client/README.md). What the game is *for* is
[`../docs/design.md`](../docs/design.md); what is next is
[`../docs/roadmap.md`](../docs/roadmap.md).

## The model

Act I is **one actor under scarcity** — Robinson Crusoe economics, plus a passing
merchant for the first barter; no money. There is deliberately **no world and no space**:
everything the player sees and does is UI.

The resource model separates survival from accounting:

- **Energy** is the *unit of work* — the **price** of an action, never a stock you hold. It is
  paid from a source, and that source is the body.
- **Vigor** (`comp.Vigor { v, max }`) is that source, and **`vigor == 0` is death**. The
  fraction `v/max` also scales an action's output quality, so a tired actor produces less.
- **Food** (`comp.InventoryFood { v, quality, spoils }`) is a perishable larder — produced by
  labor, consumed continuously by the metabolism, and always spoiling: `spoils` is the fraction
  of the stock that rots per in-game day (a tenth at spawn, halved by a root cellar), so a
  larder of 10 loses one a day and a larder of 3 loses 0.3.
- **Biomass** (`comp.InventoryBiomass { v }`) is the fungible durable stockpile in every act:
  the UI and log prose of every act show it as **materials** (label `Materials`, stock-line
  code `MA`). The curtain carries the same balance unchanged.

**Eating is a standing policy, not an action.** `systems.metabolize` eats the larder every
tick at `base_rate × rate`, where `comp.Metabolism.rate` is a persisted agent-local
multiplier, `1.0` at normal, that the Eating Policy slider sets through a `SetRation` intent;
`Config` owns the range and the default, the meagerest ration, which a body begins at (`sim/res.zig`, where every number of the metabolism
lives), and `Config.clampMetabolism` is the one place a rate is made legal.
While the larder feeds it the body regains vigor at `Config.regen(rate, quality)` a day, a
saturating curve toward a full speed it never reaches, so each further unit of food restores
less than the one before and the ration worth eating depends on what food costs the actor to
get. The larder's quality multiplies how far the food goes. The same curve sets the pace the
body works at (`Config.pace`, `1.0` at the normal ration): `resolve_busy` works labor and
builds off at it, so a job's authored hours are its hours at the normal ration, a meager or
unfed body takes longer over everything and a feast a little less, and eating through a long
build is a price paid for its days. A generator's cycle is not the body's work and keeps its
own clock. An
empty larder drains vigor instead, at `Config.starve_per_day × rate`: hunger is the ration
missed, so the appetite the policy sets is also how fast the body starves. Because labor's energy gate is strict — an action can never
take vigor to zero — **starvation is the only path to death**.

**Starting values live on the components.** `Vigor`, `InventoryFood`, and `Metabolism` carry
field defaults, `spawn_agent` spawns them default-valued, and `baselines.zig` *reads* those
defaults (`(comp.Vigor{}).max`) as the canonical ceiling/larder baseline, a value that cannot drift from the spawn.

**Three components are derived, each by one writer system.** The UI reads them and recomputes
none of them, and each writer is idempotent: run twice on an unchanged world it writes the same
values and emits nothing new, and a test says so.

- `comp.Condition` is the agent's band, `alive`, `weary` or `spent` (`Condition.Band`, `sim.Band`).
  `rules/condition.refresh` is the one place the two thresholds (`Config.condition`) are
  applied, and the `condition` system calls it on every agent and emits `BandCrossed` for each
  band that moved. The vigor chip's tone and labor's yield step
  (`actions.yield_factor`) read the band. `actions.begin` and `capital.begin` also refresh the
  agent they charge, and carry the crossing on `WorkBegun.weary`, because the log words labor's
  toll ("You feel weak. Work will yield less.") apart from hunger ("You feel weak with
  hunger.") and a writer that only compares with the previous band cannot tell the two causes
  apart; a generator's collection (the player's through `capital.collect_generator`, or an
  `auto` generator's own) refreshes for the same reason, since a collection's energy can
  outweigh the vigor it restores. Every crossing the writer reports is the metabolism's.
- `comp.Outlook` is the PLAYER projection: the days the larder lasts at the current rate
  (`food_days`) and a tagged `Recovery`, `at_ceiling`, `no_food`, `no_quality`,
  `partial { days, restored }` or `recovering { days }`. The `outlook` system computes it with
  the same terms `metabolize` applies (`base_rate × rate`, `Config.regen`), and publishes the
  pace the body works at (`pace`), which the tiles and rows divide a job's hours and time left by, so
  the projection and the loop agree by construction; the rail's PLAYER sentences read it in
  both acts.
- `comp.Quotes` is what each verb, recipe and generator would answer right now: per verb the
  standing and the quality a begin would lock, per recipe the standing, the count owned and the
  reach, per generator the standing and its progress, and in each the first resource it cannot
  pay. The `quotes` system fills every slot through `actions.quote`, `capital.quote` and
  `capital.generator_quote`, so the ACTIONS tile (a verb or a generator), the BUILD row and a
  decider read one answer; the handlers still ask the rule at apply time, and the rule is the
  authority. It holds standings and not a verb's terms, which stay the pure read
  `actions.verbOf`, because the world stores every component for its full `MAX_ENTITIES`
  capacity and a copy of the terms per verb would add tens of megabytes to it.

The writers close each act's `handle` and `update` sets, just before `log`, so a paused intent
or a build finished this tick shows the next frame (the schedule, below). The fixture seed,
which runs after the tick, brings all three current after it sets a world by hand
(`fixture.derive`); a seeded band is set, not reached, so it is written without a
`BandCrossed`. The debug page's pokes are intents, applied before the writers run.

`eating.zig` is the slider's side of the PLAYER: `rate(value, band)` over a `0..100` slider, two
exponential halves meeting at normal whose ends are the config's band (`Band.of`), its inverse
`valueFromRate`, the policy word ladder (meager … lavish), and the per-act coverage/recovery
constants; it imports nothing and serves the template.

That yields the two praxeological margins the game is about: *labor vs. leisure* (working
spends vigor, which refills only through eating, whose rate is a standing choice) and *now vs.
later* (act for food and materials now, or spend materials and hours on capital).

Death is total: a new run (`begin_run`) wipes everything accumulated (`Sim.reset`).

The decision is split **`decide → act`**. The player is the only decider; AI deciders are
in [`../docs/roadmap.md`](../docs/roadmap.md).

## Main loop (`main.zig`)

`App` owns all state. `App.init` does SDL and window setup: it opens the preference folder and
reads the settings file (see *Settings*) before the window exists, then creates the window
hidden, grows it to the UI scale the settings hold, and shows it, so the first frame is already
at it; a saved fullscreen is entered after that first frame, as the settings panel enters it,
because a window made fullscreen before it has presented leaves the screen frozen for seconds
on Windows. `App.setup` runs once after
`App` is stable on the stack — font, `Resources` (their `settings` the ones read), the ECS
`World` (its storages allocated from
the app's allocator, empty until a `NewRun` or a load begins a run), the saves folder (see
*Saves*), the per-frame arena, and the `UiCtx` (safe here because internal pointers are
taken after the struct's address is fixed). `main.zig` owns `App`, the event loop and the one
call to the schedule; the screens live in `pages/`.

Each frame:

1. **Events** — the SDL poll updates `res.input`. Hover, primary press/release, and wheel
   route through the last frame's reverse paint order (capture first). Primary down emits
   `.pressed`; motion tracks a 4px drag threshold; up emits `.released`, and matching
   release over the same key emits one `.clicked`. Drag, cancellation, focus loss, pointer
   mismatch, and release elsewhere suppress activation. Each frame republishes `.held` on
   the stable press key, `.dragging` after threshold crossing, and `.captured` only on the
   exact capture owner. Scroll consumers require routed `.wheel`, not merely hover; their
   thumbs preserve the press origin, capture through outside movement, apply the release
   position, and owner-release. UI build resets and resolves cursor requests (pointer,
   text, grab/grabbing, horizontal-resize, not-allowed) before SDL applies the shape: the
   host's drawn colour cursor for that kind, with system/default fallbacks where one cannot
   be created. Key events normalize into semantic commands before build: Tab traverses, arrows move/activate roving groups,
   Enter/Space emit the same `.clicked` as pointer release, `/` focuses registered search,
   and editing/text reach registered text owners only. Escape is focus/overlay dismissal;
   only SDL quit/terminating exits the process.
2. **Mark** — `ui.mark(.hovering, …)` hit-tests *last* frame's stamped rects by iterating the
   interaction slot pool. No tree walk.
3. **Update** — host `real_dt` advances roster watching and the tween registry, and a save or
   load the last build asked for is applied (see *Saves*), then a web address a link asked
   for (`res.open_url`) is opened in the system's browser with `SDL_OpenURL`, a failure
   logged and the game going on. `Playback` derives simulation
   `time.dt` at pause/1×/2×/3×, and the difficulty setting is written as the run's request
   (`game.requested`, see *Difficulty*). Then one call,
   `sim.schedule.tick(&world, &res.game)`, runs the simulation (see *The states and the
   schedule*). Then `pages.prepare(&ui, &world)`: with `HA_FIXTURE` set, the fixture harness
   seeds the world here, after the tick and before the build, so the seed is what renders;
   otherwise it does nothing.
4. **Build UI** — `ui.beginFrame()`, arena reset, `pages.build_ui(ui, &world)` builds fresh
   trees over a `*const World` and returns `Trees`, a flat list of independent roots (a screen, plus any floating overlay).
   The command registry and the host **semantic snapshot** (`res.semantics`) both
   `beginBuild` here, so interactive controls publish their prior-build command owners and
   their owned accessibility metadata (role/label/value/state/relationships/live-region) in
   paint order as they build.
5. **Layout** — `set_global_pos_measured()` per root: solve sizes, then resolve positions.
   Content was measured at build time; the one host call is the text measurer re-measuring
   `.fill` text at its solved width, between the width and height passes.
6. **Stamp** — `ui.stamp_rects(root)` copies each queried node's rect into its slot, feeding
   the next frame's step 2.
7. **Render** — `ui_client.draw_tree()` per root in list order, so later trees paint on top.
   Then `ui.endFrame()`; the command registry and the semantic snapshot `endBuild` here,
   double-buffer-swapping this frame's build into the completed prior snapshot the next
   event stage (and the accessibility bridge) reads — the semantic snapshot owns its
   strings by value, so it never borrows the frame arena that resets in step 4.
8. **Settings** — the settings file sees this frame's `res.settings` and writes a change
   that has held still (see *Settings*). When the loop ends, a change still settling is
   written before the game closes.

There is no retained tree between frames. The interaction slot pool is what bridges the
boundary.

## ECS (`ecs/`, `sim/ecs.zig`)

A [Bevy](https://bevyengine.org)-inspired ECS over a sparse-set `World`: the ergonomics are
modelled on Bevy, the storage is comptime Zig rather than archetypes. The engine is the package
`src/ecs/` (module `ecs`), generic over the component and tag namespaces and the resources
type, and knows nothing of this game; its API, the queries and the binding rules of `run` are
in [`ecs/README.md`](ecs/README.md). This game instantiates it in one file, `sim/ecs.zig`:
`World = ecs.World(components.zig, tags.zig)`, plus `Entity`, `MAX_ENTITIES` and `SparseSet`,
and the system params over that `World` and `sim.Resources`. `Query(.{…})`, `Single` and
`MaybeSingle` are over `*World` and yield `*T`; `ConstQuery`, `ConstSingle` and
`ConstMaybeSingle` are over `*const World` and yield `*const T`. `With`, `Without`, `Maybe` and
`getMany` are the engine's; `run(world, res, system)` takes `*World` and `*sim.Resources`, so
the host calls `ecs.run(&world, &res.game, system)`.

**System, rule, read.** A **system** is a function the schedule calls with system params, and
the only code that holds `*World`. A **rule** is a function a system calls (a gate, a payment, a
deposit, an interpretation): it takes `*World` for a write and `*const World` for a read. A
**read** is a pure function over values, or a component a system derived; that is what the UI
holds. The UI build takes `*const World`, reads components through the `Const` queries and the
read rules, and writes intents; a template that writes a component does not compile, and
`tools/boundary_check.sh` fails a page or template whose `pub fn` takes a mutable world. The one
exception is the fixture harness, which seeds the world before the build (`pages.prepare`).

**Resources.** `sim/res.zig` holds `sim.Resources { sim, config, time, requested, catalog, events }`:
exactly what a system may reach. `sim: Sim` is the run (the clock, the log, the prng behind `random()`, the
reach seen-set, the passerby, the merchant, the stub neighbours, the Exchange, the
population stand-in and the difficulty; `reset` starts a
fresh one), `config: Config` the tuning, `time: Time` this frame's real and simulation deltas,
`requested: Requested` what the player has asked of the run (the difficulty, *Difficulty*),
`catalog` the authored roster, `events` the intents and facts (*Events*, below); `hours_to_secs`
lives beside them. Every field has a default, so
a sim test builds `sim.Resources{}` whole. The host's `Resources` (`res.zig`) embeds it as the
field `game` beside its own: the platform, input, the UI registries, playback, menu, route,
title, scene, fade, demo, settings, saves and view. The UI reads the simulation through `ctx.res.game.sim`,
`ctx.res.game.config`, `ctx.res.game.catalog` directly and writes intents through
`ctx.res.game.events.writer(T)`; it reads an outcome it waits on (a trade settled, a tile
researched) as a fact, with a cursor of its own. `sim/root.zig` is the `sim` namespace,
re-exported by the library as `ha.sim`; a caller spells the folder (`ha.sim.rules.actions`,
`ha.sim.data.roster`). `zig build test-sim` compiles the sim files and the `ecs` package with
no `sdl3`, `ui` or host import (root: `sim/root.zig`), so a sim file that reaches the host fails
it.

**World.** One `SparseSet` per public decl of `components.zig` and `tags.zig`.
`spawn(bundle)` takes a tuple of component *instances* and bare *tag types*; then `add`,
`remove`, `get`, `has`, `despawn`. `get` through a `*const World` yields `?*const T`. Ids are
never recycled, so `MAX_ENTITIES` is a lifetime-spawn cap, not a live one.

**System params** are declared as a system function's parameter types and built by `ecs.run`
through comptime introspection:

| Param | Meaning |
|---|---|
| `Query(.{…})` | iterate every matching entity |
| `Single` / `MaybeSingle` | expect exactly one / at most one |
| bare component type | a *fetch*: drives iteration, yields `*T` |
| `With(T)` / `Without(T)` | filter without fetching |
| `Maybe(T)` | yields `?*T` |
| `Entity` | yields the id; does not drive iteration |
| `*sim.Resources` / `*World` | taken directly |
| `*Sim`, `*const Config`, `*const Time`, `*const Requested`, `*const roster.Catalog`, `*Events` | one **resource group**: any struct-typed field of `sim.Resources` |
| `EventWriter(T)` | appends `T` to the store on `sim.Resources.events` |
| `EventReader(T, id)` | reads `T` with the cursor the store keeps for reader `id` |

Prefer naming groups over taking `*sim.Resources`: the signature then states what the system
reaches, and the compiler holds it to that. No system can touch the renderer, the input or the
view, because `run` is handed the simulation's resources, not the host's. `*const` vs `*` says
whether it reads or writes, which is why `*const Config` (tuning) and `*Sim` (the run) read
differently at a glance. The groups are derived from `sim.Resources`' fields, so a new group
needs no change in `ecs.zig`, and the engine's two guards apply (struct-typed fields only,
distinct types). `resolve_busy` takes `*sim.Resources`, because it delegates to
`finish_labor`/`finish_build`, which do too.

`ecs.getMany(world, entity, params)` is `Query`'s non-iterating sibling, for pulling several
components off an entity you already have. It panics on a missing required component rather
than degrading to `?*T`, because the caller is expected to have already qualified the entity;
`With`/`Without` are a compile error there, since there is no set to filter.

**Annotate a multi-fetch destructure.** `it.next()` returns a comptime-built tuple, and no
language server evaluates `@Tuple`-constructed types — so `const vigor, const food = entry;`
leaves an editor with nothing to offer on `vigor.`. Writing the types restores it:

```zig
const vigor: *comp.Vigor, const food: *comp.InventoryFood, const met: *comp.Metabolism = entry;
```

Worth it wherever several components come out at once, where the annotation doubles as
documentation of which name is which. A single-component capture (`while (it.next()) |f|`) is
already unambiguous from the `Query` a line above, and is left bare.

**Structural changes go through a raw `*World` param.** A deferred `Commands` buffer is
rejected (see the `project_commands_deferred` memory). Two consequences bind
every system: mutating the storage you are iterating is unsafe, so collect ids first and apply
after (`despawn_dead` is the pattern); and an entity that can be despawned must be read with
`MaybeSingle`, or the UI build panics the frame it dies.

## Events (`sim/events.zig`)

The simulation's event store is the engine's `Events` (see [`ecs/README.md`](ecs/README.md))
over `sim/events.zig`, held on `sim.Resources.events`. Every event is plain fixed-size data that
names agents, records and items by index and amounts by number, never by text.

**Intents** say what an agent means to do: `BeginLabor`, `BeginBuild`, `CancelBuild`,
`ToggleGenerator`, `CollectGenerator`, `SetRation`, `Barter`, `PostOffer`, `MerchantDeal`,
`Research`, `RaiseExchange`, `NeighbourDeal`, and `NewRun`, which asks for a fresh run. The UI writes them through
`ctx.res.game.events.writer(T).push(…)` and mutates nothing; any decider writes the same
events. A **handler** system reads one intent family and calls the
rule it already has; a rule that refuses changes nothing and returns a `Refused.Reason`, and
the handler answers with `Refused{agent, intent, reason}`.

**Facts** say what happened: `WorkBegun`, `WorkDone`, `WorkLost`, `BuildCancelled`,
`GoodBroke`, `Collected`, `BandCrossed`, `FoodRanOut`, `Died`, `GoodsChanged`,
`RecipeInReach`, `Traded`, `Researched`, `ExchangeRaised`, `NeighbourSettled`, `Arrived`,
`Departed`, `Refused`, and the run's own: `RunBegun` (a run began) and `ActEnded{act}` (the
player's act ended and the next is requested). Systems and the rules they call write them.
A receipt in a fact is a `ledger.Receipt`: up to a record's `roster.max_lines` lines of
`{ item: ledger.Item, qty }`.

**The two-tick rule.** `events.update()` opens each frame and expires what was written before
the previous frame began. An intent the UI writes during frame N's build is read by the
handlers of frame N+1, and gone at the top of N+2; a fact a system writes is readable for the
rest of its frame and the next.

**Reader ids.** `ReaderId` names every scheduled reader: `labor`, `build`, `generators`,
`ration`, `passerby`, `barter`, `merchant`, `research`, `exchange`, `neighbours`, `run`
(`new_run`), `log`. The store keeps one cursor per event type per id, so a handler
reading its family sees each intent once. The UI reads facts with a `u64` cursor it keeps
itself, through `events.readerAt(T, &cursor)`: the trade dialogs read `Traded` on
`TradeState.heard`, the research board `Researched` on `ResearchState.heard`, the Act II page
`ExchangeRaised` on `ViewMemory.heard`, and `build_ui` `ActEnded` on `CurtainState.heard`.

**The log.** `systems/log.zig` is the one reader that writes `Log`. It reads every fact with
the `.log` cursor, in the order the frame writes the types, and words each with the rules' text
helpers (`actions.workText`, `actions.itemWordOf`, `capital.lowerName`) and the catalog (the
roster's authored `copy`, a technology's cost, the merchant's lot records); `RunBegun`
is the opening line, "You wake alone. Cold. Hungry." Labor writes one line, when it finishes:
what it paid to begin and what landed, "You spent 1.7e 1ma and gathered 3 food and 2
materials." (dim when it reads "and gathered nothing."); its `WorkBegun` writes only the
weariness warning, when the toll crossed out of `alive`. Labor whose payment was not recorded,
begun in a save written before `Busy.payment`, finishes with what landed alone: "You gathered
3 food." A fact no line describes, such as `GoodsChanged`, an upward `BandCrossed` or
`ActEnded`, is passed over.

## The states and the schedule (`sim/state.zig`, `sim/schedule.zig`)

`GameState` is `{ title, act_one, act_two, act_three, game_over }`, held as the engine's
`States` on `sim.Resources.states` (see [`ecs/README.md`](ecs/README.md)). A fresh
`sim.Resources{}` is on the title with an empty world. A system requests a transition with
`states.set`; the schedule applies it at the top of the next tick, running the leaving state's
`on_exit` set and the entering state's `on_enter` set once each (a request for the current state
is a restart). The transitions, and who requests them:

| Transition | Requested by | On entering |
|---|---|---|
| any → `act_one` | `run.new_run`, reading `NewRun`, in every state's `handle` set | `run.begin_run`: retires any living player, spawns one (`spawn_player`), `Sim.reset` (the prng carries over), the requested difficulty made the run's, `RunBegun` |
| `act_one` → `act_two` | `curtain.detect_shelter`, the tick the player owns the Act I milestone (`capital.ownsMilestone`); it emits `ActEnded{ .act_one }` with the request, once | `curtain.cross_curtain`: `migration.migrate_to_act_two` on the player, and the neighbour book emptied, so the Act I offers stay behind and the Act II market starts from its own seed |
| `act_two` → `act_three` | `curtain.detect_exchange`, once `Sim.exchange` stands | — |
| an act → `game_over` | `run.detect_death`, after `despawn_dead`, when no player remains | — |

`ActEnded` belongs to the detector rather than to an `on_exit` set, because a restart also
leaves Act I and the act did not end.

`schedule.tick(world, res)` does, in order: `events.update()`; apply the pending transition;
run the current state's `handle` set; if `time.dt > 0`, run its `update` set. That split is
what pausing means: an intent applies while the menu or the curtain holds the run still, so a
slider does not snap back, while nothing that spends or detects time runs. `log` closes both of
an act's sets, so a fact a handler writes while the run is paused becomes its line in the same
tick instead of expiring unread; its cursor makes the second run of a tick read nothing twice.
The derived components' writers (`condition`, `outlook`, `quotes`) run just before `log` in
both of an act's sets, for the same reason. `debug.poke`, the template audit harness's door,
runs in every act's `handle` set after the handlers and `new_run` and before the writers, so a
`DebugPoke` shows in the derived components the tick it applies. Each set runs in the order it declares, and
`schedule.zig`'s tests hold the rules: `log` last in every `update` set and in every act's
`handle` set, `outlook` and `quotes` the two before it, `condition` the one before them (after `metabolize`),
`new_run` in every `handle` set, no handler in an `update` set.

The `handle` sets:

| State | Handlers, in order |
|---|---|
| `title`, `game_over` | `new_run` |
| `act_one` | `labor`, `build`, `cancel`, `generators_toggle`, `generators_attach`, `generators_collect`, `ration`, `barter`, `post_offer`, `new_run`, `condition`, `outlook`, `quotes`, `log` |
| `act_two`, `act_three` | `labor`, `build`, `cancel`, `generators_toggle`, `generators_attach`, `generators_collect`, `ration`, `merchant_deal`, `research`, `raise_exchange`, `neighbour_deal`, `new_run`, `condition`, `outlook`, `quotes`, `log` |

| Handler | Reads | Does |
|---|---|---|
| `labor.labor` | `BeginLabor` | `actions.begin`: pays and starts the work, `WorkBegun` |
| `build.build` | `BeginBuild` | `capital.begin`: pays and starts the build, `WorkBegun` |
| `build.cancel` | `CancelBuild` | `capital.cancel_build`: the salvage, `BuildCancelled` |
| `generators.generators_toggle` | `ToggleGenerator` | `capital.toggle_generator`: the generator's next mode, on → auto → off → on |
| `generators.generators_attach` | `AttachRecipe` | `capital.attach_recipe`: the recipe the generator runs |
| `generators.generators_collect` | `CollectGenerator` | `capital.collect_generator`: the cycle's yield, `Collected` |
| `ration.ration` | `SetRation` | `Metabolism.rate`, clamped by `Config.clampMetabolism` |
| `barter.barter` | `Barter` | `barter.resolve`: both bundles move against the passerby, `Traded` |
| `neighbours.post_offer` | `PostOffer` | stands the offer on the book's Act I offers (`Market.act_one`) at most at the agent's spare (`neighbours.spareOf`), then holds every standing offer to the player's spare as it is now, so a good sold or lost takes its offer down; never refused |
| `merchant.merchant_deal` | `MerchantDeal` | revalidates the lot against `Sim.merchant` (present, in stock) and the agent's holdings at the visit's coin amounts (`merchant.amount`), moves both sides, takes the stock, `Traded` |
| `research.research` | `Research` | `rules/research.research` on the agent's board, then pays the tile's cost from the ledger in the same function, `Researched` with the tiles it opened |
| `exchange.raise_exchange` | `RaiseExchange` | refuses while standing, locked (`exchange.lifecycle`: a ring-4 technology and more than 500 of `Sim.population`) or short; else pays `exchange.cost` from the ledger and stands it, `ExchangeRaised` |
| `neighbours.neighbour_deal` | `NeighbourDeal` | seeds the stub book if unseeded; refuses an unknown neighbour, a deal the neighbour's `verdict` does not accept on the agent's spare (held less `neighbours.reserve`), or one the agent cannot pay; else settles both sides (the book's `settle`, the agent's ledger, goods and coin), `NeighbourSettled` |
| `run.new_run` | `NewRun` | requests `act_one`; several in one tick are one request |

The `update` sets, one column per act; the rows are in the order each set runs them:

| System | `act_one` | `act_two` | `act_three` | Does |
|---|---|---|---|---|
| `tick.advance_clock` | ✓ | ✓ | ✓ | bumps `sim.elapsed`, only while a player exists; on entering a new day, makes the requested difficulty the run's |
| `tick.update_food` | ✓ | ✓ | ✓ | rots each larder by its `spoils` fraction per day, in proportion to what it holds |
| `tick.metabolize` | ✓ | ✓ | ✓ | eats at the ration rate and regains vigor at `Config.regen` (clamped at `max`), or starves vigor down on an empty larder at `starve_per_day × rate`; `FoodRanOut` once, on the frame the larder empties |
| `tick.resolve_busy` | ✓ | ✓ | ✓ | ticks work in progress at the body's pace (`Config.pace`) and dispatches its finish half at completion (`WorkDone`, `WorkLost`), then drops the `Busy` |
| `tick.track_reach` | ✓ | | | `RecipeInReach` once when an Act I building is first both listed (`capital.listed`: built rather than standing, not the milestone, every gate passing) and affordable; the seen-set is `Sim.reach_seen`, by catalog index, so tab/filter/sort rebuilds never re-announce, falling short again does not re-arm it, and leaving the shelf (a gate's tool lost) does |
| `passerby.passerby` | ✓ | | | advances the passerby's clock (`market.tick`), `Arrived` / `Departed`; a departure rolls its price levels (`Encounter.remember`) |
| `generators.generators` | ✓ | ✓ | ✓ | matures every running generator recipe not switched off by `dt`, and collects each `auto` one whose collection is ready (`capital.run_generators`) |
| `merchant.merchant` | | ✓ | | the merchant's visit clock (`market.tickMerchant`), `Arrived` / `Departed`; a departure rolls its price levels (`merchant.remember`), a return clears the lots taken (`Sim.merchant.taken`). In Act III the standing Exchange replaces the cart |
| `tick.mark_dead` | ✓ | ✓ | ✓ | tags `Dead` at `vigor ≤ 0`, `Died` |
| `tick.despawn_dead` | ✓ | ✓ | ✓ | reaps them |
| `run.detect_death` | ✓ | ✓ | ✓ | no player left: requests `game_over` |
| `curtain.detect_shelter` | ✓ | | | requests `act_two`, `ActEnded` |
| `curtain.detect_exchange` | | ✓ | | requests `act_three` |
| `condition.condition` | ✓ | ✓ | ✓ | writes each agent's `Condition` band after everything that moved vigor; `BandCrossed` once, on the crossing |
| `outlook.outlook` | ✓ | ✓ | ✓ | writes each agent's `Outlook` |
| `quotes.quotes` | ✓ | ✓ | ✓ | writes each agent's `Quotes` |
| `log.log` | ✓ | ✓ | ✓ | turns the facts written since its last run into `Log` lines |

`title` and `game_over` have no `update` set: before a run and after it, only `new_run` runs.

**The curtain is the UI's, not a state.** The host `Resources` keeps a `CurtainState` beside
`MenuState`. `build_ui` hears `ActEnded` on the curtain's own cursor and opens it, which pauses
playback the way the menu does, so the world, already crossed into Act II by `cross_curtain`,
holds still while the player watches the curtain's scene (`pages/shelter.zig`). Its
`CONTINUE →` closes the curtain and restores the pause state; the next frame routes to the Act II
page over the live world. In the demo (`zig build -Ddemo`, read once into `Resources.demo`) it
sets the `Route` to the thank-you instead, and Act II is never shown. Each of these changes
is made in the dark of a fade (`Resources.fade`, a `FadeState`): the page that asks for one
calls `fade.to(transition)`, `build_ui` advances the fade on real time and makes the change on
the frame the dark is whole, and the `fade` template draws the dark over whatever was routed.
`build_ui` routes on the
state: the arrival scene while the host's `Route` says so (New game sets it, and the scene's
Begin writes `NewRun`), the thank-you while the `Route` says so, the title while the `Route` or the state says so (Quit to menu leaves a live run
paused behind the title), the curtain while it is open, the game-over screen in `game_over` or
when no player remains (the frame between `despawn_dead` and the transition), the Act I page in
`act_one`, the Act II page in `act_two` and `act_three`.

Naming convention: `update_<component_snake_case>` drives one component.

Band crossings — "You feel weak with hunger.", "You are starving." — are the `condition`
system's `BandCrossed`, from `Config.condition(frac)`, the single definition of the
ALIVE/WEARY/SPENT thresholds, applied in `rules/condition.refresh` alone.

## Actions and capital (`sim/rules/actions.zig`, `sim/rules/capital.zig`)

**An agent holds goods and buildings, and everything it can do follows from them.** A good
held is a stack: an entity of its own (`rules/stacks.zig`), `comp.Stack { good, holder, amount }`
with a fractional amount, plus one component per resource the good's record counts toward
(`comp.Food`, `comp.Fuel` …, each the record's `per_unit`), `comp.Decay` when the record
decays and `comp.Wear` when it wears — the good's record is the blueprint the stack is spawned
from. A holder has one stack
per good; `stacks.put` spawns it the first time the good lands and despawns it when it comes to
zero, and a holder's stacks despawn with it (`stacks.despawnWith`). `stacks.of` folds a holder's
stacks into a `Held`, an amount per good, which the gates and effects read. `comp.Buildings` is
one count per building of the authored roster (below); zero is not owned, and a building that
costs nothing stands for every agent without a count. A verb's terms are
never stored on the agent: `effects.verb`
derives them from the base record, the goods and buildings held and the run's difficulty, so
each agent's Forage has its own price once it owns sandals. `comp.Granted` records what the
goods and buildings contribute to the body and larder, so those deltas stay relative, and marks
an agent that holds.

### Actions

An agent holds a verb whose every gate passes: one of an `any` list and every one of an `all`
list of goods, buildings, verbs and technologies, a good passing while one unit is owned, a
verb while it is held and a technology once researched (`effects.held`, read from the world by
`actions.verbOf`). A verb with no gate is everyone's: Forage and Scavenge are the player's from
the first breath that way. `actions.quote` is the one gate
calculation: the verb's effective terms, the quality a begin would lock (`yield_factor` over
the agent's `Condition` band), and a `Standing` of `ready`, `busy`, `energy` or `short` with
the first resource it cannot pay. It fills the verb slots of `comp.Quotes`, which the tile
reads, and `begin` asks it again at apply time. An agent without a `Vigor` or a `Condition`
has no quote, and a recipe a generator runs has none: it is collected, not begun.

**Labor resolves in two halves,** because actions take time:

- `begin` — refuse unless the quote is ready (one body, one act; energy strict; resources
  payable), returning the `Refused.Reason`; pay the energy and the resources upfront; lock
  `quality` at the *advertised* pre-payment band; refresh the agent's `Condition`; add
  `comp.Busy{ .doing = .{ .labor = index } }` with its `payment` (the energy and the amounts
  paid); emit `WorkBegun`, `weary` when the toll crossed out of `alive`.
- `finish` — draw each yield at the locked quality (**the spread is the risk**, there is no
  separate success roll), deposit through `ledger.draw`, restore the verb's `vigor` up to the
  ceiling, emit `WorkDone` with the receipt of what landed and the `Busy.payment`. A verb lost mid-task — the rod sold while fishing — finishes as
  nothing, `WorkLost`.

Both take a catalog index; `systems.resolve_busy` dispatches on the busy marker's tag.
The affordability gates are asymmetric on purpose — **energy is strict** (vigor must stay
above zero), **a resource may be spent to exactly zero** (a `>=` gate would refuse every
action that costs no materials at all).

### Capital

Every building goes through one path — `quote`, `begin`, `finish` — and a build yields one
unit. A good is never built: a verb's yield makes it — the by-hand recipe Make spear makes the
spear — and a trade moves it. What a good or a building does once owned is its
`effects`, interpreted by `effects.zig`: a good's scales or offsets one verb's energy, hours or
yields, or one of the holder's own quantities (the vigor ceiling, the food's decay); a
building's a scale or offset on a verb's energy, hours, a resource it consumes or one it yields,
a ceiling, a larder quality step, a spoilage factor.
What it opens is the other side: a verb whose gate names it is held while one unit is owned,
so the garden bed opens its recipe Tend garden and the spear opens Hunt.

`capital.quote` answers for a building's BUILD row (through `comp.Quotes`) and the gate at once: the
units owned, the `reach` of the build cost (the smallest held-over-needed across its
resources), and a `Standing` in precedence order — `tech` (a technology among the
building's gates is not researched on the agent's board; `effects.firstUnmet` reads
technologies before goods, buildings and verbs), `needs` (another gate does not pass — the
chicken coop is never offered without a garden bed, and the shelter names the rope bag and the
leaf bed; the gates read the same way a verb's do, `effects.gatesMet`), `unlock` (the
shelter's standing conditions: an absolute current-vigor floor, a larder floor, a count of
building kinds raised — read at `begin` and not again, so a dip mid-build doesn't stop work
already paid for), `busy`, `energy`, `short` (a resource or a good of the cost), `ready`.

**Ownership moves through five doors and settles the same way each time.** `finish` adds the
built building; a verb's yield adds a made good, and its cost takes the goods it spends
(`goodsMoved`); `acquire` adds a traded good; `release` takes units, spares first; `break_one`
is `release` with `GoodBroke`. Each emits `GoodsChanged` when a count moves. On the way in from zero and on the way out to zero they
*settle*: `effects.apply` moves the body and larder by the delta of what the owned goods and buildings now
contribute — a raised ceiling fills what it adds, a lowered one only clamps. **Only the
first unit carries the effect**: a second pair of sandals
is stock, and losing a spare keeps the discount.

**Goods on one verb stack, by derivation.** Every held good's effect folds in, so the fishing
net's cut to Fish's energy stacks on whatever else targets Fish, losing a good restores the
terms without it exactly, and any number of buy → sell → buy cycles leaves the terms
bit-exact, because nothing is ever mutated in place.

`cancel_build` abandons work in progress: it salvages `config.cancel_refund` of the build's
resources and frees the body, while the energy and every hour already spent are gone. The
refund is flat rather than prorated because the resources are charged in full at `begin` and
nothing draws them down over time. It refuses on a labor verb — half-foraging is not a thing you can
take materials back from — and on an idle body, with `nothing_to_cancel`.

**A generator is a building that runs a recipe.** A building that lists `recipes` is a
generator, and each recipe it lists is its alone: never labor (`effects.held`), and run only
attached. A generator that lists one recipe runs it; one that lists several stands empty
until the `AttachRecipe` intent attaches one of its recipes whose own gates pass
(`attach_recipe`), and the one attached before stops and keeps its progress (`attachedOf`). An
attached recipe accumulates its `input.consumes.hours` without occupying `Busy` (`runningTerms`
reads its terms); the state is `comp.Generators`: the recipe the player attached per building
index (none: the only one, or nothing), and a progress and a mode per recipe's action index, a
recipe being run by one generator. Every recipe starts `off`: a generator accumulates nothing
until the player switches it on. `run_generators` matures every
running recipe whose mode is not `off` by the frame's dt, up to its cycle, then collects each
`auto` one whose `generator_quote` is ready. A collection, the player's (`collect_generator`,
which refuses with the quote's standing) or an `auto` one, is one private path: it pays the
verb's whole `input.consumes` (the energy, strictly, and the resources), draws its `output`, restores
its `output.vigor`, refreshes the condition band, zeroes the progress and emits `Collected`.
An `auto` generator the agent cannot pay for (`energy`, `short`) holds its full cycle and
collects on the first frame it can; it never skips a yield. A recipe that stops running — its
generator gone, another attached — keeps its progress and mode the way an `off` one does and
accumulates nothing; a second unit of the building runs no second cycle.

`buildingsOwned` counts **kinds** — two root cellars are one, and a building that costs nothing
is not one raised; `ownsMilestone` is what `detect_shelter` reads; `capacity` sums the housing of
what is raised.

### Difficulty

**How hard the land is scales the terms, in one place.** `sim.Difficulty` (`res.zig`) is
abundant, temperate, harsh or barren, each a cost multiplier (0.8, 1, 1.25, 1.5) and a yield
multiplier (1.25, 1, 0.8, 0.65). `effects.terms` applies it last, after every good's effects:
the energy and every resource a verb consumes take the cost, rounded to the nearest tenth (the
tile prints a verb's costs to the tenth), and every draw's scale and the vigor it restores take
the yield, unrounded. `effects.price` is a good's build cost the same way, rounded to whole units
(the BUILD row prints whole units); a nonzero cost never rounds to nothing. The hours are time,
not something spent, and are never scaled; the gates are not amounts. Energy is scaled because
the roster prices it beside the resources (`Consumes.energy`): it is the price of the act, paid
out of the body's vigor. Temperate returns every amount untouched, so it is the authored roster
bit for bit. Every reader — the quotes, `begin`, `finish`, a collection, a cancel's refund,
`track_reach`, the tiles and the BUILD rows — takes its terms from these two functions, so the
cards print what the sim charges. A labor verb's yield is drawn at the difficulty of the frame it
finishes, as its goods' effects are.

The run's difficulty is `Sim.difficulty`. The host writes the settings panel's choice each frame
as `Resources.requested.difficulty`, which nothing acts on directly: `begin_run` makes it the
run's from a new run's first breath, and `advance_clock` makes it the run's on the frame the
clock enters a new day, so a change mid-run applies from the next day onward and paused time
changes nothing. A save keeps it (*Saves*).

## Passerby and barter (`sim/rules/market.zig`, `sim/rules/barter.zig`)

**The passerby is sim state, not UI.** `market.Encounter` lives on `Sim` as a clock-driven
machine `absent → approaching → present → departed → absent`, ticked by `market.tick` from
the `passerby` system off the
sim clock (never a calendar day). Nobody comes to an actor with nothing: the system reads the
building kinds the player has raised (`capital.buildingsOwned`) and passes them to `market.tick`,
and an absent encounter stands still — its gap does not count down — while they are fewer than
`Schedule.camp_kinds`. A run starts with no gap left, so the passerby is seen approaching the
tick the camp stands; a visit already under way runs its course whatever the player loses, and
after it the next gap runs in full once the camp is back. Each arrival bumps a monotonic `id` and refills a finite
satchel of `Ware`s (`Schedule.satchel`): food and materials, enough to carry what an actor who
makes only one of the two needs of the other between visits, and one each of the fishing rod
(`fish_hook`), the hatchet (`whetstone`), the fishing net, the work gloves and the cookpot —
goods no recipe makes in Act I. The satchel is finite both ways:
whatever the passerby hands over — the food, materials or tool a buy receives, and the payment
for a sell — comes out of it, whatever the player hands over goes into it, and it does not
regenerate until the next visit. `dealable()` is `phase == .present`, the only gate the UI
reads, so hiding the strip cannot change whether a passerby is here.

**One transfer grammar.** A `Line{item, qty}` and a fixed-cap `Bundle` express both sides of
any deal; a `Quote` carries the offer's stable `id`, the encounter `rev` it was captured
under, its `Direction`, give/receive bundles and remaining `stock` in lots. `Quote.refusal` is
the single revalidation everyone shares, in precedence order: `departed`, then `stale` (the
passerby changed), then `sold_out` (no stock, or the satchel cannot hand over the receive
side), then `unaffordable`; every refusal has player-readable copy.

**The board has a spread.** `market.buy_quote` and `market.sell_quote` are the passerby's
offers, which the page lists and a scripted test takes alike. The passerby values a food at
`market.food_bid` materials when an agent gives food and at `food_ask` when an agent takes it,
from either tab, so a round trip loses a third. The two rates sit either side of what bare
hands make of an hour, about a material for a food, so an actor good at making one of the two
gains by trading for the other: that is what makes living by the rod or by the axe a way
through the act beside making both (`sim/playthrough.zig` plays all three and reports the
day each stands the shelter). A good costs food and materials (`market.tool_price`); the
fishing net is offered only to the holder of the fishing rod, and the work gloves only to the
holder of the hatchet (`market.prerequisite`, `barter.offered`), each absent otherwise.

**Fixed in a visit, remembered between visits.** Within a visit every price is fixed and every
lot finite both ways: the satchel bounds what the passerby hands over, and `market.wanted`
bounds the lots of a ware it takes (food by the unit, materials by the lot of 3, one of each
tool; `Encounter.sold` counts them). A sell pays the board's rate: a food `food_bid` materials,
3 materials the food they would cost, a good the materials of its price.
Each ware carries a price level on `Encounter.level`, a tenth of the board's price a step
(`market.modifier`), within `market.passerby_swing` steps either side: narrower than the Coin
Merchant's `max_level`, so an actor who lives by selling the passerby one thing, visit after
visit, is not priced out of doing it. Food's level is the one rate food and materials change
hands at from either tab, and a tool's level scales its price and its sell-back alike, so the
spread holds at every level. When the passerby leaves, the `passerby` system calls
`Encounter.remember`, which rolls each level against the visit's tallies (`bought`, `sold`)
through `market.reprice`: lots taken of a ware raise its level with chance `1 − 0.7^lots`, a
ware no one took lowers it with chance 0.3; lots brought to the passerby lower it and a ware
no one brought raises it, by the same chances. The tallies count lots whoever the agent was.
The Coin Merchant keeps the same memory: `MerchantVisit.level`, one level for the lots of an
item (`merchant.group_of`), scaling a lot's coin side (`merchant.amount`), rolled by
`merchant.remember` when the cart leaves; its SELL lots carry a per-visit `stock` as its BUY
lots do.

**`barter.resolve` is all-or-nothing.** The `barter` handler calls it for each `Barter`
intent. It revalidates the quote plus give-side ownership before touching anything, then moves
both bundles: Food/Materials on the inventory components, a sold good through
`capital.release` (its effect leaves with the last unit), a bought good through
`capital.acquire` (its effect lands once; a repeat is stock), the satchel paid out and topped
up, the lots counted on the passerby's tallies, and one `Traded{ .with = .passerby }` emitted with the materials
moved, the good a buy `acquired` (the log reads its `copy`) and what a sell was `paid`. A failed check mutates nothing
and returns the `Refused.Reason`, a quote's `market.Refusal` mapped onto it by name
(`barter.reasonOf`). `market` stays world-free; `barter` is the only place a `Quote` meets an
entity.

**Act I's offers.** Act I's MARKET is the neighbours view before anyone else exists, and what
the lone actor posts there stands on the same book, `Sim.neighbours`, as `Market.act_one`: a
quantity per `neighbours.Holding` (food, materials, or a good by catalog index), with no price,
since there is no coin in Act I. The book's Act II posts are keyed by its fixed twelve `items`,
which hold no Act I good, so the offers are keyed by what is offered instead. What may be
offered is the spare (`neighbours.spareOf`): the larder and the stockpile stay whole, and a good
keeps the one unit whose effect is in use. The
page writes a `PostOffer`; `post_offer` caps it at the spare and holds every standing offer to
the spare each tick. An offer counts in the market's standing total (`Market.standing`). No one
reads the offers in Act I, and the curtain drops them (`cross_curtain` empties the book).

## The authored roster (`sim/data/roster.zig`, `assets/roster/`)

The labor verbs, the goods, the buildings and the technologies are data:
`assets/roster/actions.zon`, `assets/roster/goods.zon`, `assets/roster/buildings.zon` and
`assets/roster/technologies.zon`, parsed at load by `std.zon.parse` into one `roster.Catalog`,
which is what the sim runs on (`actions.zig`, `capital.zig`, `effects.zig`) and the pages
read. No component type stands for a verb, a good, a building or a technology: an agent holds
goods and buildings as counts and research as one state per tile, and everything else is
derived from the records. The files are the contract new content is written against.

**One id space.** A record's id is plain snake case — `forage`, `hatchet`, `garden_bed` — and
the file is its kind. Actions (the recipes among them), goods, buildings and technologies share
the space, and none may take a resource's name: a gate, an item line or an
effect target resolves by lookup, and a collision is a load error.
Resources are the `Resource` enum in code, not data, because each one is structural (a
stockline, a palette hue, a board wedge) and has its own behavior (food spoils, coin
settles); a record keys an amount by its tag name.

**Amounts are keyed by resource; goods are listed.** A resource amount is a field named for a
`Resource`, so a new resource fails to compile until each keyed shape follows (a `comptime`
check against the enum's tags); a good is named in an item line. A record's
`Input { consumes, requires }` keeps what it spends apart from what it must hold:
`Consumes { energy, hours, food … coin, items }` is the body's energy (strictly below current
vigor), the hours, an amount of each resource, spendable to zero, and `items`, a list of
`{ id, n }` goods, spent in whole units; `Requires { any, all }` is its gates and nothing else.
`Output { food … coin, vigor, items }` is what a verb yields: a `Draw` per resource,
`.{ .poisson = 3.0 }` (`fixed`, `normal`, `poisson`, `uniform`, `exponential`, the number the
scale `dist.Dist.s`, so the spread is the risk), `vigor` restored directly, clamped at the
ceiling, and `items`, a list of `{ id, draw }` goods, deposited in whole units. A technology's
`cost` is a `Stock`, an amount per resource.

**The hierarchy is research → build → action.** A verb is an `Action { id, name, sectors,
input, output }`. Its `input.consumes` is paid at begin and `output` drawn at completion; a
recipe a generator runs instead accumulates `input.consumes.hours` passively and pays the whole
of `input.consumes` and draws `output` at each collection. A gate entry is a good or
a building id (passing while one unit is owned), a verb id (passing while that verb is held) or a technology id (passing once researched). A verb
is held while every gate passes, so one without a gate is everyone's.

A `Good { id, name, food … coin, decay, wear, tags, sectors, effects, copy }` is an item an
agent holds — raw, intermediate or finished. Its resource fields say how much of each resource
one unit counts for, zero for none. A consumable carries `decay`, the rate it decays at while
held; a capital good carries `wear`, what one use wears off it; nothing reads either yet.
`tags` are words a surface shows beside it, and `copy` is one sentence in the player's words:
its row, the market's line, and the log line when its first unit arrives. A good is never
built: a verb's yield makes it, a trade moves it.

`buildings.zon` holds two lists side by side, `.{ .buildings = .{ … }, .recipes = .{ … } }`. A
`Building { id, name, sectors, input, effects, unlock, capacity, milestone, copy, recipes }` is
a structure an agent raises: its `input` is the construction, and a build yields one unit. One
whose `input` is empty costs nothing and stands for every agent from the start
(`Building.stands`): the shack, the generator of the crudest goods. A
recipe is a verb in the `actions.zon` grammar, and the catalog lists the recipes among the
verbs, after `actions.zon`'s. A building that lists `recipes` by id is a generator, and a recipe
it lists is run by it alone (`Catalog.runBy`), once the player attaches it; any other recipe is
labor — at a building it names among its gates, or by hand, everyone's from the first breath,
when it has no gate. A generator's recipe opens no earlier than its generator.

**A record has no act of its own; its gates place it.** `Catalog.actionAct` and
`buildingAct` are read off the gates at load: `all` asks every entry, so the latest of theirs;
`any` asks one, so the earliest. A technology opens on the board, which is Act II's
(`roster.board_act`); a milestone building opens the act after the one it ends, so the
buildings that open with the curtain name the shelter; any other good, building or verb opens
where its own act stands, and a record with no gate is Act I's. A good opens with the earliest
verb that yields it (`goodAct`), or in Act I when nothing does. The act decides which surface lists a record, never what it may name: any
record may cost, yield or gate on anything. Each running generator recipe has a mode
(`comp.Generators.Mode`), which the toggle cycles on → auto → off → on: `on` accumulates and
waits for the player to collect, `auto` accumulates and collects itself, `off` preserves its
progress and consumes nothing.

**Effects.** What holding a good does is one `GoodEffect { target, mod }`. The `target` is a
verb, written as its id (`.target = "fish"`), or one of the holder's own quantities, written as
an enum literal: `.decays`, how fast its food spoils (the larder's spoilage rate), or
`.vigor_ceiling`. Each `Mod { stat, type, value }` applies `value` by `type`, `scale` or `add`;
on a verb it names the `stat` it moves — `energy`, `hours`, or `output`, everything the verb
yields: every resource, its vigor, and every good, which `ledger.draw` moves by the verb's
`ItemScale` — and on a quantity it names none. The parser reads the target as a raw node and resolves it after the parse
(`roster.parseGoods`), because one ZON field cannot take a string and an enum literal straight
into a union. What a standing building does is a list from a fixed vocabulary: `scale` or `add`
a verb's `energy`, `hours`, a resource it consumes (`.{ .input = .biomass }`) or one it yields
(`.{ .output = .food }`) — an `add` to an absent yield inserts it as `fixed`; `vigor_ceiling`;
`food_quality`; `spoil_scale`. A building's `unlock`, `capacity` and `milestone` are the
shelter's, and its `copy` is one sentence in the player's words: its BUILD row, and the log
line when it completes, after its name (`Root cellar built. Food keeps twice as long.`).

**Technologies.** A tile of the research board is a `Technology { id, name, short, coord,
cost, initial, effect, enables }`: a `short` board label of a few capitals, an axial `coord`
the ring and wedge derive from, a research `cost` keyed by resource, and the `initial` state
the act opens on (`locked`, `available`, `researched`). A tile's id is in the one id space, so
a recipe and the technology that opens it may share a display name but never an id. Per agent
the board is `comp.Research`, one `TechState` per catalog index, seeded at the curtain by
`Research.entry`; a recipe whose gates name a technology quotes `tech` until that state reads
`researched`, and a verb that names one is held from then on, once its other gates pass.

**The research board.** The records in `assets/roster/technologies.zon` are the tiles;
the rules they obey are here. The board is an adoption board: research establishes already-known
technology at the settlement's scale and is priced in resources, so there is no knowledge
currency and nothing to discover.

*Geometry (`kernel/hex.zig`).* The grid is pointy-top, in axial `(q, r)`. A hex's ring is
`max(|q|, |r|, |q + r|)` and ring `n` holds `6n` hexes, so rings 0–4 are 61 logical hexes: the
foundation at `(0, 0)` and sixty places for tiles in rings 1–4, a place holding at most one and
some holding none. Six wedges, one per resource, run
clockwise on screen from 3 o'clock in the order Food `(1, 0)`, Fiber `(0, 1)`, Fuel `(-1, 1)`,
Metal `(-1, 0)`, Minerals `(0, -1)`, Biomass `(1, -1)` (`hex.Wedge`). The order is fixed, because
every adjacent pair is a hybrid domain: Food–Fiber (nets, boats), Fiber–Fuel (tar,
steam), Fuel–Metal (smelting, rail), Metal–Minerals (concrete, glass), Minerals–Biomass (kilns,
paper), Biomass–Food (farming, storage). Non-adjacent pairs, Food–Metal for one, have no hybrid
tiles. `pages/hex_pixel.zig` is the one-way transform from these integers to screen floats.

*Classification (`hex.classify`).* At ring `n ≥ 1` a hex is a pure corner when it is
`n * dir[w]` for exactly one wedge `w`: six per ring, owned by that resource. Every other hex is
a hybrid on the edge between wedges `w` and `w + 1`, at `n * dir[w] + k * (dir[w+1] - dir[w])`
for `k = 1 .. n-1`: `6(n - 1)` per ring, leaning toward `w` for a small `k` and toward `w + 1`
for a large one. It is solved from exact coordinates and never from a rounded screen angle,
because float angle thresholds are ambiguous on a boundary.

*The foundation.* Ring 0 has no record, is not a resource, a tile or an action, and is never
counted among the tiles' states. It is the logical Researched neighbor of every ring-1 tile,
for adjacency only.

*Unlocking (`rules/research.zig`).* A Locked tile becomes Available when at least one of its six
neighbors on a strictly lower ring is Researched, so every ring-1 tile is at least Available,
a pure corner chains outward along its wedge, and a hybrid is reachable from either adjacent
wedge without the neighboring corner. Promotion is one-way. Entering the board from the
curtain's `initial` states gives 1 Researched (Woodcutting, carried over from Act I), 9
Available and 26 Locked. The rule computes all of it except Gamekeeping and Net fishery, which
are authored Available though no tile below them starts Researched. Four tiles no gate names
(Firepit, Spring well, Gamekeeping, Bronze casting) stand because each is the only way to a
tile that one does.

*Researching.* `research.research` takes a tile that is Available and whose whole cost is held,
deducts the complete bundle (never part of it), marks the tile Researched and promotes only its
outward neighbors; on any failure nothing changes. A cost is an amount of each of the six
research resources: never Coin, vigor, population, finished goods or Materials. A tile's wedge or
hybrid pair names its domain, not its recipe, so a cost may name resources outside it. Every
resource a cost names has an authored source (an action that yields it), checked by
test. Affordability is not a state: a tile that cannot be paid stays Available and `deficits`
reports the shortfall per resource, with no advice on how to cover it. Research builds
nothing: it unlocks actions, recipes and buildings; the buildings are raised in BUILD and the
goods made by verbs.

*Material dots (`materialMarkers`).* A tile carries one to three dots naming its composition:
its own wedge or wedges first, then the first distinct resources its cost names. The count is 1
for a pure tile of rings 1–2 and 2 for rings 3–4, and 2 for a hybrid of rings 2–3 and 3 on
ring 4.

*Invariants.* At most one tile to a place and none on the foundation, which the loader holds
(`bad_coord`); a place on rings 1–4 may hold no tile, and the rail paths (see
[`../docs/ui_design.md`](../docs/ui_design.md), *RESEARCH*) are drawn for the tiles there are.

**Acts.** A record's act is read off its gates (*The hierarchy*, above), and nothing is
refused for naming a later act's resource, record or technology. The Act I surfaces — the
ACTIONS grid, the BUILD list and its total, the reach announcements — read records of act 1
only, so later content is authored into the same files without leaking back; the Act II pages
(`pages/act_two/`) read the records of act 2.

**The interpreter (`effects.zig`, `ledger.zig`).** What an agent can do, and on what
terms, is a pure function of the catalog and its `Holdings` — the goods it owns, the
buildings standing and its research: `effects.held` reads the gates, and
`effects.verb` folds every held good's effect, then every standing building's, into the
base record, in roster order, scales the result by the run's difficulty (`effects.terms`,
below), and returns null when the agent does not hold the verb. A building's cost is
`effects.price`, scaled by the same difficulty. Nothing is cached and there is no remove path —
losing a good is a different input to the same function, which is what keeps a trade → sell →
trade cycle bit-exact. The
body and larder are the one exception to derive-never-store, because their components have
other writers: `effects.apply` computes the contribution, diffs it against `comp.Granted`,
and applies the delta — a raised ceiling fills what it adds, a lowered one only clamps.
`ledger.zig` is where an amount meets holdings: the one switch over `Resource` to the inventory
components — the Act II ones opened at the curtain, none for coin, since the simulation
recognizes no medium of exchange (a stand-in; see [`../docs/roadmap.md`](../docs/roadmap.md))
— plus the stacks for a good and `comp.Buildings` counts for a building, with
`short`/`shortGood`/`affords`/`pay`/`refund` over a `Consumes` and `draw` over an `Output`, the
resources in `Resource` order and then the item lines, a good moving in fractional amounts. Per
agent that leaves `Buildings` (a count per catalog index), `Generators` and `Granted`, and its
stacks beside it; the catalog
itself sits on `sim.Resources` as `catalog`, so a system declares `*const roster.Catalog`.

**Validation.** `roster.load` refuses a file whole: a parse error carries its line and
column — a field naming no resource is one — and a shape or cross-reference failure its `Rule`
and the offending id: an id used twice across the four files (a recipe counted as a verb),
an effect target that is no verb or, for a good, none of the holder's quantities, a good's
effect with no modifier or a modifier whose `stat` does not fit its target, a gate entry
naming no good, building, verb or technology, an item line naming no good, a building's `recipes` naming no verb or
one another generator already runs, a verb whose gates lead back to itself, a milestone claimed
twice, a negative amount, a non-positive item amount, draw scale, effect scale, decay or wear,
a generator's recipe with no cycle, a tile not established at
the curtain with no cost, a tile on the foundation or on another's coordinate, more records
than the per-agent containers hold (`max_actions`, `max_goods`, `max_buildings`,
`max_techs`). The
shipped files are compiled in (`roster.shipped`, wired in `build.zig`) and parsed through the
same path, so `zig build test` validates the real content.

**Live reload (`reload.zig`).** An `assets/roster/` directory in the working directory overrides
the shipped files one by one: `Resources.init` loads through
`roster.loadData`, and a broken file there starts the game on the shipped copy with the reason
in the console. While the game runs, `reload.Watch` looks at the files' modification times
twice a second from the main loop, and a change re-parses them between frames. A load that
fails keeps the catalog and logs why, in full to the console and in one line to the event
log. A load that succeeds is swapped in: each agent's goods, buildings, generator state and
research, the work in progress, the reach seen-set and the Act I offers move to the new catalog indices by id, a record the files
no longer hold takes its count and any work on it with it, and every agent resettles its body and
larder. Rows that repeat are keyed by the record's id, so focus survives a reload that reorders
a file.

## Saves (`sim/data/save.zig`)

A run is the world, `Sim` and the state, and a save holds those three as one ZON file, written
by `std.zon.stringify` and read by `std.zon.parse`. Each live entity is one record, in entity
order; entity ids are not saved, and a load spawns fresh ones into a cleared world
(`World.clear`). Plain components are saved as they are. A stack is not a record of its own:
its holder's record lists its goods as ids with their amounts, and a load spawns the stacks
again through `stacks.set`. The components kept by catalog index
(`Buildings`, `Generators`, `Research`, `Busy`) and the goods are saved as records keyed by the
roster's ids, so a save survives a roster edit: a load resolves each id
against the roster it finds (an id an older file lists among its goods that names a building
is placed among the buildings, and the list of verbs an older file kept for an agent is passed
over), drops and counts a record whose id is gone (a `Busy` on one is dropped whole; labor's payment is keyed
by each item's id, and a `Busy` written without it loads with none), reads a generator record's
`off = true`, the older word for its mode, as mode `off`, reads a version-2 generator record,
keyed by the good that ran it, as the recipe the generator of that id runs, keeps an attached
recipe while the generator still runs it, turns on every generator recipe a file before
version 6 does not name (those saved only the recipes that were not on), opens a technology new to
the roster at its authored initial, and resettles each agent's body and larder through
`effects.apply`, which changes nothing on an unchanged roster. `Quotes` is derived, so a save
says only that an agent carries it; the `quotes` writer refills it on the load frame's tick,
before the build. `Label` is not saved. A component the module does not name, a tag that carries
data, or a field of `Sim` it does not name is a compile error. `Sim` is saved field by field: the
prng's state is kept, so the run's luck carries over as it does across `Sim.reset`; the reach
seen-set as building ids (a good an older file names there is passed over); the Act I offers as their holdings' ids (`food`, `biomass` or a good's id)
with the quantity, a file without them loading with none and one naming a good the roster lacks
dropped and counted; the run's difficulty by name, a file without it loading as temperate, and a
load making it the requested difficulty too, which the host copies into the settings panel; the
log as its lines, oldest first, pushed back in order with each line's
own time, and its count of lines ever pushed.

`version` guards the shape: `read` parses the version alone first and refuses one outside
`oldest` (2) to `version` (5) (`error.UnknownVersion`); an older file made in Act II does not
parse (`save.oldest` says why). The merchant's visit is saved as it is,
and its array indexes a table in code rather than the roster, so a change to that table is a
change of version. The encounter's per-ware arrays are saved as lists in `market.Ware` order,
so a ware appended to the end reads as zero from an older file; a file before version 5 keeps
the hand axe among them, which a load passes over (`save.v4_hand_axe`). A write goes to a temporary file renamed over the slot
(`std.Io.Dir.createFileAtomic`), so a failed write leaves the slot as it was.

The host's side is `Resources.saves` (`res.zig`): the saves folder, SDL's per-user preference
path for the game (`%APPDATA%\human_action\` on Windows) opened in `App.init`; three slot
files, `slot1.zon` to `slot3.zon`, read into the slot list by `refresh` (a missing file is an
empty slot, an unreadable one or one of another version an empty slot and a warning); and
`request`, a save or a load that a slot click in the session menu or the title's Continue (the
filled slot with the latest day) sets. The host applies it between frames, after the roster
watch and before the tick. A save needs `save.canSave` (the run is in an act with no transition
pending) and the curtain closed, and leaves its outcome as the menu's flash. A load writes the
state directly, never through `States.set`, whose transition into Act I would begin a new run;
then the host routes to the game with the menu and the curtain closed and the simulation paused,
forgets the log lines already announced (`log_heard`), and logs the load and any records it
dropped. With no saves folder every slot is disabled and the game runs without saving.

## Settings (`settings_file.zig`)

`Resources.settings` — difficulty, UI scale, brightness, text and window — are kept between
launches in `settings.zon`, in the same preference folder as the saves. The file is ZON, a
`version` and one field per setting, enums by name and brightness as its percent:

```zig
.{
    .version = 1,
    .difficulty = .harsh,
    .ui_scale = .p110,
    .brightness = 120,
    .text = .smooth,
    .window = .fullscreen,
}
```

`App.init` reads it before the window exists. A missing file is every default, silently. The
text is parsed once and each field read on its own, so a bad field keeps its default and the
good ones load: a value of the wrong type, an enum name this build lacks, or a brightness off
80–140 or its 5-step grid is rejected (not clamped); an unknown field is ignored; text that is
not ZON is every default. What was wrong is logged once, and the file is not written until a
setting changes. Under `HA_FIXTURE` or `HA_DEBUG_PAGE` the file is neither read nor written.

The pages edit `res.settings` in place; the host compares it each frame with what
the file holds (`settings_file.Store`) and writes a change once the settings have held still
for a second of real time (`settle_s`), so a BRIGHTNESS drag of many frames, or a run of key
steps, is one write, whatever control made it. The loop's end writes a change still settling.
A write goes to a temporary file renamed over the old one, so a failed write leaves the file as
it was; it is logged and the game goes on. A load sets the difficulty setting to the save's
(*Saves*), which is a change like any other and is written. With no preference folder the
settings hold for the session and nothing is written.

## Shared text and search

`query.zig` is the one catalog query parser. It tokenizes a search string once into a bounded
`Query` whose terms are slices of the input — quoted phrases, a leading `-` for negation, a
bare `*` wildcard, `field:value` with comma-OR alternatives, all case-insensitive — and
matches rows through a duck-typed provider (`text(field)`, `haystack()`, `inReach()`) with no
per-row allocation. Fields are one enum for both catalogs (`in`/`out`/`type`/`state`/`is`,
plus the recipe-only `tech`); `input`/`output`/`kind`/`status` alias onto them, `built` folds
to `owned`, `state:in-reach` means ready or reach ≥ 0.5, and `is:` matches state or type.

`log.Log` is a 64-entry ring of toned lines with a `max_len` of 256 bytes per entry. A longer
message is refused as a whole: the entry stores the visible `overflow_marker` and sets
`refused`, never a cut or mid-codepoint prefix, and `push` stays `void` because the refusal is
observable on the stored entry.

`tokens.zig` is the leaf of design tokens — page padding, the gap ladder, the hairline, the
control-height and rail-width ladders — in logical px, with the typography sizes and
transition durations re-exported from `ui_client` so every finalized number has one home.

## Module map

`src/` is the host: the program, its resources, the library root and the test roots, with the game's palette and design tokens. `palette.zig` and `tokens.zig` live here rather than in `pages/` because they import `ui_client/` by relative path and the host `res.zig` carries the palette's resource hues: a file under `pages/` belongs to the executable module, and one file cannot sit in two modules.

| File | Holds |
|---|---|
| `main.zig` | `App`, the event loop, the preference folder, the settings file's read at launch and its writes, the save or load a request asks for, the web address a link asks to open, and the frame's one `sim.schedule.tick` |
| `root.zig` | the `ha` library root: re-exports `sdl`, `ui`, `ui_client`, `UiCtx`, `font`, `palette`, `tokens`, `res` (the host resources), `settings_file` and `sim` (the simulation root) |
| `test_ui.zig` | the test root of the UI layer alone (engine + host binding, no game content) |
| `font.zig` | `Fonts`, a lazy size → `ttf.Font` cache. One font per point size |
| `settings_file.zig` | the settings file: its ZON shape, the field-by-field read, the atomic write, and `Store`, when a change is written (see *Settings*) |
| `res.zig` | the host `Resources`: `platform`, `input`, `view`, `playback`, `menu`, `curtain`, `route`, `title`, `settings`, `saves`, `open_url`, the host registries (`cursor`, `commands`, `semantics`, `announcements`, `a11y`, `motion`, `tween`), and `game: sim.Resources`, the simulation's resources embedded whole |
| `palette.zig` | the game's palette — the ten `Theme` roles, the terminal ground, and the six resource hues |
| `tokens.zig` | the non-color design tokens, in logical px |
| `ecs/` | the ECS engine package: `World(comps, tags)`, the queries, `Events`, `run`, `States`, `Schedule` (see `ecs/README.md`) |

`sim/` is the simulation: its root, the schema, the resources a system may reach, and the ECS bound to them.

| File | Holds |
|---|---|
| `root.zig` | the `sim` namespace: re-exports every file below as `sim.comp`, `sim.tag`, `sim.res`, `sim.ecs`, `sim.events`, `sim.log`, `sim.baselines`, `sim.state` (with `GameState` and `States`), `sim.schedule`, and declares the four folders as nested structs, `sim.systems.*`, `sim.rules.*`, `sim.kernel.*`, `sim.data.*`; also the module root of the `test-sim` build step, which compiles the simulation with no UI host and no SDL |
| `components.zig` / `tags.zig` | component and tag types — **only** `pub const <Name> = struct {…}`, since `World` enumerates them at comptime |
| `res.zig` | `sim.Resources { sim, config, time, requested, catalog, events, states }`: exactly what a system may reach. `Sim` carries the log, the reach seen-set, the passerby encounter, the merchant visit, the stubbed neighbours, the Exchange, `population`, a stand-in (see `../docs/roadmap.md`), and the run's `difficulty`; `Config`, `Time`, `Requested`, `Difficulty`, `Band` (the `comp.Condition` enum) and `hours_to_secs` live here; `random()` is a `std.Random` over `sim.prng` |
| `ecs.zig` | this game's `World` (the engine's over `components.zig` and `tags.zig`), the system params and `run` over that `World` and `sim.Resources`, with the `Const` forms; `Events` (the engine's store over `events.zig`), `EventWriter(T)` and `EventReader(T, id)` |
| `events.zig` | the intents and facts, `Refused.Intent` and `Refused.Reason`, `Who`, and `ReaderId`: every public struct is an event, `DebugPoke` (the template audit harness's poke of one component) among them |
| `state.zig` | `GameState` and `States`, the engine's state resource over it |
| `schedule.zig` | `schedule`, the systems per state in the order they run, and `tick`, the host's one call per frame |
| `log.zig` | `Log`, a 64-entry ring buffer of toned event lines; refuses an over-long line whole. Leaf module |
| `baselines.zig` | the fresh-agent baseline, read from the component defaults |
| `playthrough.zig` | a test, no API: Act I played from a new run to the shelter through the schedule and the pages' intents under three policies (a generalist, a fisher who sells food, a woodcutter who buys it), on several seeds up to a cap of 400 days, printing per path how many stood the shelter and on which day (mean, min, max), how many died and when, and how many reached the cap; it fails only when the script breaks, never on balance |

`sim/systems/` holds the systems the schedule runs.

| File | Holds |
|---|---|
| `tick.zig` | the tick systems, in tick order |
| `condition.zig` | the `condition` system, the one writer of `comp.Condition` |
| `outlook.zig` | the `outlook` system, the one writer of `comp.Outlook`, and the PLAYER projection's pure math (`project`) |
| `quotes.zig` | the `quotes` system, the one writer of `comp.Quotes`, and `fill`, one agent's quotes |
| `labor.zig` | the `BeginLabor` handler |
| `build.zig` | the `BeginBuild` and `CancelBuild` handlers |
| `generators.zig` | the `ToggleGenerator` and `CollectGenerator` handlers, and the `generators` update system |
| `ration.zig` | the `SetRation` handler |
| `barter.zig` | the `Barter` handler |
| `merchant.zig` | the Coin Merchant's lots (a stand-in; see `../docs/roadmap.md`), its visit system and the `MerchantDeal` handler |
| `research.zig` | the `Research` handler: the board and the ledger's one writer for a research |
| `exchange.zig` | the Exchange's price, its `lifecycle` and `ringFour` reads (the card reads them too), and the `RaiseExchange` handler |
| `neighbours.zig` | the reserve table (a stand-in), `heldItem`, `heldOf` and `spareOf` (an Act I holding), the `NeighbourDeal` handler that settles both sides of a deal, and the `PostOffer` handler |
| `passerby.zig` | the passerby's update system |
| `run.zig` | the run's lifecycle: `spawn_player`, `new_run`, `begin_run`, `detect_death` and the opening line |
| `curtain.zig` | the act boundaries: `detect_shelter`, `cross_curtain`, `detect_exchange` |
| `debug.zig` | the `DebugPoke` handler, `poke`: sets one component of an agent for the debug page; never refused, and a missing component changes nothing |
| `log.zig` | the log system: every fact into its `Log` line |

`sim/rules/` holds the functions a system calls: a gate, a payment, a deposit, an interpretation. A rule that writes takes `*World` from the system that calls it. A rule that only reads (`capital.quote`, `capital.ownsMilestone`, `actions.holds`, `ledger.balance`, `migration.actOf`, …) takes `*const World`: a pure function over the world is a read, so the UI build may call it as well, and the compiler is what tells the two apart, since `get` through a `*const World` yields `?*const T`.

| File | Holds |
|---|---|
| `actions.zig` | per-agent labor: `quote`, `begin`/`finish`, `verbOf`, `yield_factor` |
| `condition.zig` | `refresh`: the condition band from the vigor, the one caller of `Config.condition`, and the crossing it made |
| `capital.zig` | the build path, ownership and settling, the generator system |
| `effects.zig` | the interpreter: a verb's effective terms from the catalog, the owned goods and buildings and the difficulty, and a building's price at it; the body/larder delta |
| `ledger.zig` | where a line meets holdings: the `Resource` → inventory-component switch, good and building counts, `short`/`affords`/`pay`/`draw` |
| `barter.zig` | atomic resolution of a quote against the world |
| `market.zig` | the passerby encounter, wares, bundles, quotes, refusals, the board's prices and a trader's memory (price levels, `reprice`); the merchant's visit clock, the lots taken in a visit and its price levels |
| `neighbours.zig` | the neighbours' stub book: the deterministic stand-in market Act II's MARKET view shows and `systems/neighbours.zig` settles with, and the lone actor's Act I offers on it (`Holding`, `spareOf`, `Offers`) |
| `research.zig` | the research board's progression: the adjacency rule and atomic research resolution over the catalog and `comp.Research` |

`sim/kernel/` holds pure math over values; a kernel imports only `std`.

| File | Holds |
|---|---|
| `dist.zig` | the distribution engine (normal / poisson / uniform / exponential / fixed) + `stats` for the p10–p90 band, and `kindLabel` for the glyphs' spoken names |
| `hex.zig` | pointy-top axial hex topology: coordinates, rings, neighbours, wedges and classification. Pure; imports only `std` |

`sim/data/` holds the authored roster and its lifecycle: the loader, the live reload, the cross-act migration, and the save.

| File | Holds |
|---|---|
| `roster.zig` | the authored roster: the record grammar for verbs, goods, buildings and technologies, the ZON loader and validator. Reaches only `std` and `dist`, since `sim/res.zig` carries it |
| `reload.zig` | live reload: the `assets/roster/` watch, and the swap that carries index-keyed state to a new catalog by id |
| `migration.zig` | the Act I → II curtain, run by `cross_curtain`: Biomass from Materials, the other Act II stocks opened, the board's entry state, the version stamp |
| `save.zig` | a run as a ZON file: `capture`/`apply` between the world, `Sim`, the state and the `Save` shape, `write`/`read` through a caller's directory, `summary`/`peek` for a slot, `canSave` |

`pages/` is game content: the screens, the template shelf, and the helpers only a page or a template reads.

| File | Holds |
|---|---|
| `root.zig`, `act_one/`, `act_two/`, `templates/` | the screens (`prepare`, the fixture harness's world work between the tick and the build; `build_ui`, which routes on the state over a `*const World`; `play_game`; `gameover`; `act_one_end`, the curtain over a world already in Act II, opened on `ActEnded`; the Act II shell in `act_two/`), the fixture harness (`fixture.zig`), and the template shelf |
| `eating.zig` | the Eating Policy math: slider value ↔ rate, the word ladder, per-act coverage/recovery |
| `query.zig` | the catalog query parser |
| `hex_pixel.zig` | the hex pixel transform the research board paints with: axial → pixel, the six vertex offsets, pixel → hex, and the point-in-hex test |

Every file under `sim/` imports its siblings by relative path, and nothing in `sim/` imports the host (`res.zig`), `ui_client/` or SDL; the `test-sim` build step, rooted at `sim/root.zig`, is what holds that true. The UI engine is a package of its own, `src/ui/`, which `build.zig.zon` names as a path dependency; `build.zig` hands it to `ha` and to the UI tests as the module `ui`, and runs its tests in both test steps. The ECS engine `src/ecs/` is a package the same way, imported as `ecs`, with its tests run in every test step.

`dist`'s `.fixed` kind is exempt from the `scaleOf` 0.2 floor — every action leaves one yield slot at a fixed zero, and without the exemption each draw would silently deposit +0.2.

## Assets

- `assets/roster/actions.zon`, `assets/roster/goods.zon`, `assets/roster/buildings.zon`,
  `assets/roster/technologies.zon` — the
  authored roster, compiled in by `build.zig`, and read from `assets/roster/` at startup and
  whenever a file changes.
- `assets/MODDING.txt` — the player's guide to editing the roster, shipped by `zig build dist`.
- `assets/fonts/` — TTF variants; `JetBrainsMonoNL-Regular.ttf` is the one in use.
- `assets/icons.png` — a 2×2 sheet of 512px capital-good icons, sampled by
  `ui_client.icon_sprite`. Unused.
- `assets/svg/` — the distribution-shape curves an action tile shows.

The typeface, the icon sheet and the curves are compiled into the binary (`assets.zig`, over the
files `build.zig` lists in `asset_files`) and decoded from memory, so the executable reads
nothing from `assets/` to draw; the roster's files are the only ones it looks for on disk, and it
runs on its compiled-in copy without them. Saves and the settings file live in SDL's per-user
preference path.

`zig build dist` writes the Act I demo to `zig-out/dist/` as one release executable per
platform, Windows and Linux x86_64 from any machine and the two macOS architectures on a Mac,
with the typeface's license, `MODDING.txt` and the roster's files at `assets/roster/` beside
them, so a player can edit the roster the game reads from its working directory. It also writes
the archives that are handed out, packed by `tools/pack.zig` from the executables the same step
builds: `HumanAction-demo-windows.zip`, `HumanAction-demo-linux.tar.gz` and, on a Mac,
`HumanAction-demo-macos.tar.gz` (both architectures), each holding its platform's executables
(mode 0755) and the files beside them at its root, every entry stamped 1980-01-01, so the same
inputs give the same bytes. A release build on Windows is a window with no console, and
`-Ddemo` builds `safe` unless `-Doptimize` or `--release` says otherwise.
