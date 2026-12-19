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
multiplier, `1.0` at normal, that the Eating Policy slider sets through a `SetRation` event;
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

**The band is worked out where it is read, and never stored.** `sim.Band` (`res.zig`) is how
tired an agent is, `alive`, `weary` or `spent`: the vigor fraction against the two thresholds,
`Config.condition(vigor.v / vigor.max)`. Labor's yield step (`actions.yield_factor`) and the
vigor chip's tone read it. A crossing is the band before a change to the vigor against the band
after, taken where the vigor changes (`Band.crossing`). `metabolize` reports its own as
`BandCrossed`; `actions.begin` and `capital.begin` carry theirs on `WorkBegun.weary`
(`Band.wearied`), because the log words labor's toll ("You feel weak. Work will yield less.")
apart from hunger ("You feel weak with hunger."); a generator's collection reports none.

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
3. **Update** — host `real_dt` advances roster watching and the tween registry, then a web
   address a link asked for (`res.open_url`) is opened in the system's browser with
   `SDL_OpenURL`, a failure logged and the game going on. `Playback` derives simulation
   `time.dt` at pause/1×/2×/3×, and the difficulty setting is written as the run's request
   (`game.requested`, see *Difficulty*). Then one call,
   `sim.schedule.tick(&world, &res.game)`, runs the simulation (see *The states and the
   schedule*), a save or a load the last build asked for among it, and the host hears what a
   save or a load left for it (`hearSaves`, see *Saves*).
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

**Systems and reads.** A **system** is a function the schedule calls with system params, and
the only code that holds `*World`. The operations systems carry out (a verb or a build begun
and finished, a payment, a deposit, the body's settling) live beside them in `systems/` and take
`*World` from the system that calls them. A **read** is a pure function over values or over a
`*const World`: a query (`queries/`: a gate, the interpreter, what an agent owns), or a view,
the pages' own display helper worked out from the queries (`pages/views.zig`); that is what the
UI holds. The UI build takes `*const World`, reads components
through the `Const` queries and the reads, and writes events; a template that writes a
component does not compile, and `tools/boundary_check.sh` fails a page or template whose `pub fn`
takes a mutable world, or whose code outside its tests names `ha.sim.systems`: the UI changes
the simulation only by writing an event, and a system returns nothing for it to read. The
developer's harnesses are pages like the others: the template audit harness and the fixture
harness (`pages/fixture.zig`) set what they show through `DebugPoke` (*Events*), and the fixture
harness begins its run with `NewRun`.

**Resources.** `sim/res.zig` holds `sim.Resources { sim, config, time, requested, catalog, events }`:
exactly what a system may reach. `sim: Sim` is the run (the clock, the log, the prng behind `random()`, the
reach seen-set, the passerby, the merchant, the stub neighbours, the Exchange, the
population stand-in and the difficulty; `reset` starts a
fresh one), `config: Config` the tuning, `time: Time` this frame's real and simulation deltas,
`requested: Requested` what the player has asked of the run (the difficulty, *Difficulty*),
`catalog` the authored roster, `events` the event store (*Events*, below); `hours_to_secs`
lives beside them. Every field has a default, so
a sim test builds `sim.Resources{}` whole. The host's `Resources` (`res.zig`) embeds it as the
field `game` beside its own: the platform, input, the UI registries, playback, menu, route,
title, scene, fade, demo, settings, saves and view. The UI reads the simulation through `ctx.res.game.sim`,
`ctx.res.game.config`, `ctx.res.game.catalog` directly and writes events through
`ctx.res.game.events.writer(T)`; it reads an outcome it waits on (a trade settled, the
Exchange raised) as an event, with a cursor of its own. `sim/root.zig` is the `sim` namespace,
re-exported by the library as `ha.sim`; a caller spells the folder (`ha.sim.systems.actions`,
`ha.sim.kernel.dist`). `zig build test-sim` compiles the sim files and the `ecs` package with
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
names agents, records and items by index and amounts by number, never by text. A system
writes an event through an `EventWriter(T)` param and reads one through an `EventReader(T, id)`
param; an operation a system calls takes no params and writes through `res.events.writer(T)`.
The UI, the host and the harnesses run outside the schedule: they write through
`ctx.res.game.events.writer(T).push(…)` and mutate nothing, and any decider writes the same
events.

`events.zig` groups them by what they are about:

| Group | Events |
|---|---|
| the run | `NewRun`, `RunBegun`, `ActEnded{act}`, `SaveRun{slot}`, `Saved{slot}`, `LoadRun{slot}`, `Loaded{slot, dropped}`, `RosterChanged` |
| labor and building | `BeginLabor`, `BeginBuild`, `CancelBuild`, `WorkBegun`, `WorkDone`, `WorkLost`, `BuildCancelled`, `RecipeInReach` |
| generators | `ToggleGenerator`, `CollectGenerator`, `AttachRecipe`, `Collected` |
| goods | `Deposit`, `GoodsChanged`, `GoodBroke` |
| the body | `SetRation`, `BandCrossed`, `FoodRanOut`, `Died` |
| trade | `Barter`, `PostOffer`, `SetPost`, `MerchantDeal`, `NeighbourDeal`, `Traded`, `NeighbourSettled`, `RaiseExchange`, `ExchangeRaised`, `Arrived`, `Departed` |
| refusals | `Refused` |
| the developer's poke | `DebugPoke` |

A **handler** is a system that reads an event and carries it out, calling the operation that
does; an operation that refuses changes nothing and returns a `Refused.Reason`, and the handler
answers with `Refused{agent, event, reason}` (a save's or a load's names no agent, and its
`event` names the slot). `NewRun` asks for a fresh run and `RunBegun` says one began;
`ActEnded{act}` says the player's act ended and the next is requested. `SaveRun{slot}` and
`LoadRun{slot}` ask for the run written to a save slot and replaced with the one a slot holds
(*Saves*), and `Saved{slot}` and `Loaded{slot, dropped}` say it was, `dropped` counting the
records whose id the roster no longer has. The host writes `RosterChanged` when its watch sees
an `assets/roster/` file change (*Live reload*). The
developer's harnesses write `DebugPoke` (`systems/debug.zig`), which sets one thing outright and
is never refused: a component of an agent (its body and stocks, a good's or a building's count,
what a generator runs, the work in progress), or a part of the run (its clock, log, passerby,
merchant, neighbour book, Exchange, population, the buildings seen in reach, its state, as a
requested transition, or the tick's time, held still). Its log line carries the line's text, in a buffer as long as a log line
may be: what the line says, not a name for a record.

`Deposit { holder, good, amount }` says a good lands with a holder, naming the good by its tag
(`events.Tag`, the same across a roster reload); the `holdings` system lands it.
A receipt in an event (`WorkBegun.paid`, `WorkDone.receipt`, `BuildCancelled.refund`) is
`events.zig`'s `Receipt`: up to `Receipt.capacity` lines of `{ good, qty }`, a good by its index
in the catalog's goods. It is not public, since a public struct there is an event; a file that
builds one names it as `@FieldType(events.WorkDone, "receipt")`.

**The two-tick rule.** `events.update()` opens each frame and expires what was written before
the previous frame began. An event the UI writes during frame N's build is read by the
handlers of frame N+1, and gone at the top of N+2; an event a system writes is readable for the
rest of its frame and the next.

**Reader ids.** `ReaderId` names every reader the simulation runs: `labor`, `build`, `generators`,
`ration`, `passerby`, `barter`, `merchant`, `exchange`, `neighbours`, `run`
(`new_run`), `save` (`save_run`), `load` (`load_run`), `debug`, `reload`, `holdings`, `log`. The store keeps one cursor per event type per id, so a handler
reading its event sees each one once. The UI reads events with a `u64` cursor it keeps
itself, through `events.readerAt(T, &cursor)`: the trade dialogs read `Traded` on
`TradeState.heard`, the Act II page
`ExchangeRaised` on `ViewMemory.heard`, and `build_ui` `ActEnded` on `CurtainState.heard`; the
host reads `Saved`, `Loaded` and `Refused` on `SaveSlots.heard` (*Saves*).

**The log.** `systems/log.zig` is the one reader that writes `Log`. It reads the events that say
what happened with the `.log` cursor, in the order the frame writes the types, and words each with the text helpers
(`queries/actions.zig`'s `spentText`, `gatheredText` and `goodName`, `kernel/text.zig`'s
`lowerName`) and the catalog (the roster's authored `copy`, the merchant's lot records);
`RunBegun` is the opening line, "You wake alone. Cold. Hungry." Labor writes what it paid as it
begins, from `WorkBegun`, "You spent 1.7e 1 Wood.", followed by the weariness warning when the
toll crossed out of `alive`; and what landed as it finishes, from `WorkDone`, "You gathered 3 Berries and 2
Fish." (dim when it reads "You gathered nothing."). `Loaded` is "Loaded slot 1.", followed by a
warning counting the records the roster no longer has, "2 records in the save are gone from the
roster." An event no line describes, such as `GoodsChanged`, an upward `BandCrossed`, `ActEnded` or
`Saved`, is passed over.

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
| `act_one` → `act_two` | `curtain.detect_shelter`, the tick the player owns the Act I milestone (`capital.ownsMilestone`); it emits `ActEnded{ .act_one }` with the request, once | `curtain.cross_curtain`: the neighbour book emptied and seeded (`neighbours.seed`), so the Act I offers stay behind and the Act II market opens with its neighbours |
| `act_two` → `act_three` | `curtain.detect_exchange`, once `Sim.exchange` stands | — |
| an act → `game_over` | `run.detect_death`, after `despawn_dead`, when no player remains | — |

`ActEnded` belongs to the detector rather than to an `on_exit` set, because a restart also
leaves Act I and the act did not end.

`schedule.tick(world, res)` does, in order: `events.update()`; `save.save_run` and
`save.load_run`; apply the pending transition; run the current state's `handle` set; if
`time.dt > 0`, run its `update` set. The save and the load are in no set and run in every state,
before anything else of the tick reads the run a load replaces (`schedule.zig`'s header says
why): a load drops every event written before it, writes the state directly, so no transition
of the old run applies, and zeroes `time.dt`, so the loaded run's first tick runs its `handle`
set alone; its `Loaded` is the tick's first event, which `log` words at the end of the loaded
act's `handle` set and the host hears after the tick. The save comes before the transition, so
`canSave` sees one still pending. The split between the two sets is
what pausing means: an event the UI writes applies while the menu or the curtain holds the run still, so a
slider does not snap back, while nothing that spends or detects time runs. `log` closes both of
an act's sets, so an event a handler writes while the run is paused becomes its line in the same
tick instead of expiring unread; its cursor makes the second run of a tick read nothing twice.
`debug.poke`, the developer's door the template audit and fixture harnesses write through, runs
in every act's `handle` set after the handlers and `new_run`; the title and game over do not run
it, since a harness begins a run with `NewRun` and moves it to those states from Act I. Its
`hold` zeroes `time.dt` after the tick has decided to run the `update` set, which then runs and
spends no time. `reload` opens every
`handle` set, so a roster the host's watch saw change is swapped in before any other system
reads the catalog, and `holdings` follows it, so goods are made at that one point in
every tick, paused or not, before any system reads what an agent holds. Each set runs in the order it declares, and
`schedule.zig`'s tests hold the rules: `log` last in every `update` set and in every act's
`handle` set, `new_run` in every `handle` set, `reload` first and `holdings` second in every
`handle` set, no handler in an `update` set, `save_run` and `load_run` in no set.

The `handle` sets:

| State | Handlers, in order |
|---|---|
| `title`, `game_over` | `reload`, `holdings`, `new_run` |
| `act_one` | `reload`, `holdings`, `labor`, `build`, `cancel`, `generators_toggle`, `generators_attach`, `generators_collect`, `ration`, `barter`, `post_offer`, `new_run`, `poke`, `log` |
| `act_two`, `act_three` | `reload`, `holdings`, `labor`, `build`, `cancel`, `generators_toggle`, `generators_attach`, `generators_collect`, `ration`, `merchant_deal`, `raise_exchange`, `neighbour_deal`, `set_post`, `new_run`, `poke`, `log` |

| Handler | Reads | Does |
|---|---|---|
| `save.save_run` (in `tick`, before the sets) | `SaveRun` | refuses when `canSave` fails or there is no saves folder or no such slot, and when the write fails; else captures the run and writes it to the slot, `Saved` |
| `save.load_run` (in `tick`, after `save_run`) | `LoadRun` | refuses when the slot's file cannot be read; else replaces the world, `Sim` and the state with the file's, drops every event written before, zeroes `time.dt`, `Loaded` |
| `reload.reload` | `RosterChanged` | re-reads `assets/roster/` and swaps the catalog in (`reload.swap`), or keeps it and logs why |
| `holdings.holdings` | `Deposit` | lands each deposit on the holder's entity for its good or spawns it, rebuilds every `Holdings` |
| `labor.labor` | `BeginLabor` | `actions.begin`: pays and starts the work, `WorkBegun` |
| `build.build` | `BeginBuild` | `capital.begin`: pays and starts the build, `WorkBegun` |
| `build.cancel` | `CancelBuild` | `capital.cancel_build`: the salvage, `BuildCancelled` |
| `generators.generators_toggle` | `ToggleGenerator` | the agent's generator's next mode, on → auto → off → on |
| `generators.generators_attach` | `AttachRecipe` | the recipe the agent's generator runs: another swaps in and starts the cycle again |
| `generators.generators_collect` | `CollectGenerator` | a ready cycle collected (`generators.quote`), `Collected` |
| `ration.ration` | `SetRation` | `Metabolism.rate`, clamped by `Config.clampMetabolism` |
| `barter.barter` | `Barter` | `barter.resolve`: both bundles move against the passerby, `Traded` |
| `neighbours.post_offer` | `PostOffer` | stands the offer on the book's Act I offers (`Market.act_one`) at most at the agent's spare (`neighbours.spareOf`), then holds every standing offer to the player's spare as it is now, so a good sold or lost takes its offer down; never refused |
| `merchant.merchant_deal` | `MerchantDeal` | revalidates the lot against `Sim.merchant` (present, in stock) and the agent's holdings at the visit's coin amounts (`merchant.amount`), moves both sides, takes the stock, `Traded` |
| `exchange.raise_exchange` | `RaiseExchange` | refuses while standing, locked (`exchange.lifecycle`: no more than 500 of `Sim.population`) or short; else pays `exchange.cost` from the ledger and stands it, `ExchangeRaised` |
| `neighbours.neighbour_deal` | `NeighbourDeal` | seeds the stub book if unseeded; refuses an unknown neighbour, a deal the neighbour's `verdict` does not accept on the agent's spare (held less `neighbours.reserve`), or one the agent cannot pay; else settles both sides (`settle` on the book, the agent's ledger, goods and coin), `NeighbourSettled` |
| `neighbours.set_post` | `SetPost` | seeds the stub book if unseeded; sets the player's Act II post on one side of one item (`Market.sell_posts`, `buy_posts`) through `postItem`: an offer's units at most the agent's spare (held less `neighbours.reserve`), a want's at most `neighbours.post_max`, the price within `[1, post_max]`; never refused |
| `run.new_run` | `NewRun` | requests `act_one`; several in one tick are one request |
| `debug.poke` | `DebugPoke` | sets what the poke names outright, the state as a requested transition; never refused, and a poke at a missing agent or component changes nothing |

The `update` sets, one column per act; the rows are in the order each set runs them:

| System | `act_one` | `act_two` | `act_three` | Does |
|---|---|---|---|---|
| `tick.advance_clock` | ✓ | ✓ | ✓ | bumps `sim.elapsed`, only while a player exists; on entering a new day, makes the requested difficulty the run's |
| `tick.update_food` | ✓ | ✓ | ✓ | rots each larder by its `spoils` fraction per day, in proportion to what it holds |
| `tick.metabolize` | ✓ | ✓ | ✓ | eats at the ration rate and regains vigor at `Config.regen` (clamped at `max`), or starves vigor down on an empty larder at `starve_per_day × rate`; `FoodRanOut` once, on the frame the larder empties, and `BandCrossed` when the band moves |
| `tick.resolve_busy` | ✓ | ✓ | ✓ | ticks work in progress at the body's pace (`Config.pace`) and dispatches its finish half at completion (`WorkDone`, `WorkLost`), then drops the `Busy` |
| `tick.track_reach` | ✓ | | | `RecipeInReach` once when an Act I building is first both listed (`capital.listed`: built rather than standing, not the milestone, every gate passing) and affordable; the seen-set is `Sim.reach_seen`, by catalog index, so tab/filter/sort rebuilds never re-announce, falling short again does not re-arm it, and leaving the shelf (a gate's tool lost) does |
| `passerby.passerby` | ✓ | | | advances the passerby's clock (`passerby.tick`), `Arrived` / `Departed`; a departure rolls its price levels (`passerby.remember`) |
| `generators.generators` | ✓ | ✓ | ✓ | matures every running generator not switched off by `dt`, and collects each `auto` one that is ready |
| `merchant.merchant` | | ✓ | | the merchant's visit clock (`merchant.tickMerchant`), `Arrived` / `Departed`; a departure rolls its price levels (`merchant.remember`), a return clears the lots taken (`Sim.merchant.taken`). In Act III the standing Exchange replaces the cart |
| `tick.mark_dead` | ✓ | ✓ | ✓ | tags `Dead` at `vigor ≤ 0`, `Died` |
| `tick.despawn_dead` | ✓ | ✓ | ✓ | reaps them |
| `run.detect_death` | ✓ | ✓ | ✓ | no player left: requests `game_over` |
| `curtain.detect_shelter` | ✓ | | | requests `act_two`, `ActEnded` |
| `curtain.detect_exchange` | | ✓ | | requests `act_three` |
| `log.log` | ✓ | ✓ | ✓ | turns the events written since its last run into `Log` lines |

`title` and `game_over` have no `update` set: before a run and after it, only the save and the
load, `reload`, `holdings` and `new_run` run.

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

Band crossings — "You feel weak with hunger.", "You are starving." — are `metabolize`'s
`BandCrossed`, from `Config.condition(frac)`, the single definition of the ALIVE/WEARY/SPENT
thresholds.

## Actions and capital (`sim/queries/actions.zig`, `sim/queries/capital.zig`, `sim/systems/actions.zig`, `sim/systems/capital.zig`)

**An agent holds goods and buildings, and everything it can do follows from them.** A good
held is a stack: an entity of its own (`systems/stacks.zig`, read in `queries/stacks.zig`), `comp.Stack { good, holder, amount }`
with a fractional amount, plus one component per resource the good's record counts toward
(`comp.Food`, `comp.Fuel` …, each the record's amount as `v`), `comp.Decay` when the record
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
list of goods, buildings and verbs, a good passing while one unit is owned and a verb while
it is held (`effects.held`, read from the world by `actions.verbOf`). A verb with no gate is everyone's: Forage and Scavenge are the player's from
the first breath that way. `actions.quote` is the one gate
calculation: the verb's effective terms, the quality a begin would lock (`yield_factor` over
the agent's band, `Config.condition`), and a `Standing` of `ready`, `busy`, `energy` or `short`
with the first resource it cannot pay. The pages' `views.Quotes` fills its verb slots from it
for the tile, the playthrough asks it for a verb it begins, and `begin` asks it again at apply
time.
An agent without a `Vigor` has no quote, and a recipe a generator runs has none: it is
collected, not begun.

**Labor resolves in two halves,** because actions take time:

- `begin` — refuse unless the quote is ready (one body, one act; energy strict; resources
  payable), returning the `Refused.Reason`; pay the energy and the resources upfront; lock
  `quality` at the *advertised* pre-payment band; take the band's crossing, before the toll against after; add
  `comp.Busy{ .doing = .{ .labor = index } }`; emit `WorkBegun` with the energy and the
  amounts paid, `weary` when the toll crossed out of `alive`.
- `finish` — draw each yield at the locked quality (**the spread is the risk**, there is no
  separate success roll), deposit through `ledger.draw`, restore the verb's `vigor` up to the
  ceiling, emit `WorkDone` with the receipt of what landed. A verb lost mid-task — the rod sold
  while fishing — finishes as
  nothing, `WorkLost`.

Both take a catalog index; `systems.resolve_busy` dispatches on the busy marker's tag.
The affordability gates are asymmetric on purpose — **energy is strict** (vigor must stay
above zero), **a resource may be spent to exactly zero** (a `>=` gate would refuse every
action that costs no materials at all).

### Capital

Every building goes through one path — `quote`, `begin`, `finish` — and a build yields one
unit. A good is never built: a verb's yield makes it — the by-hand recipe Make spear makes the
spear — and a trade moves it. What a good or a building does once owned is its
`effects`, interpreted by `queries/effects.zig`: a good's scales or offsets one verb's energy, hours or
yields, or one of the holder's own quantities (the vigor ceiling, the food's decay); a
building's a scale or offset on a verb's energy, hours, a resource it consumes or one it yields,
a ceiling, a larder quality step, a spoilage factor.
What it opens is the other side: a verb whose gate names it is held while one unit is owned,
so the garden bed opens its recipe Tend garden and the spear opens Hunt.

`capital.quote` answers for a building's BUILD row (through the pages' `views.Quotes`) and the gate at once: the
units owned, the `reach` of the build cost (the smallest held-over-needed across its
resources), and a `Standing` in precedence order — `needs` (a gate does not pass — the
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

**A generator is a building that runs a recipe (`systems/generators.zig`, read in `queries/generators.zig`).** An owned building
whose `attr` sets `generator` carries `comp.Generator`, the recipes it lists by id, and each of
them is its alone: never labor (`effects.held`). Its state is the generator's, not a recipe's:
`comp.GeneratorRun` on the building holds the recipe attached (its place in the list), the mode
and the cycle's progress, one of each. A generator that lists one recipe runs it; one that
lists several stands empty until `AttachRecipe` attaches one, and attaching another swaps it in
and starts the cycle again, the mode unchanged. A generator starts `off`, with no
`GeneratorRun` until the first toggle or attach adds it. The events name the building, and a
building the agent does not hold refuses them. `generators` matures every running generator
that is not `off` by the frame's dt, up to the recipe's `cost.hours`, without occupying `Busy`,
then collects each `auto` one that is ready. `quote` is the one answer to where a generator
stands, in precedence order `off`, `charging`, `energy` (the recipe's energy at the run's
difficulty would take the holder's vigor to zero) and `ready`. A collection, the player's
(refused with the standing) or an `auto` one, takes that energy from the holder's vigor, starts
the cycle again and emits `Collected`; it pays none of the recipe's other cost and deposits none
of its output ([`../docs/branch_roadmap.md`](../docs/branch_roadmap.md), ACT1-21). An `auto`
generator whose holder cannot pay the energy holds its full cycle and collects on the first
frame it can.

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

## Passerby and barter (`sim/res.zig`'s `market`, `sim/queries/market.zig`, `sim/queries/barter.zig`, `sim/systems/passerby.zig`, `sim/systems/barter.zig`)

The passerby's state, the shapes a trade moves and the board's rates are `res.zig`'s `market`
namespace, and what is read from them (the encounter's stock and levels, the board's prices and
quotes, a quote's refusal) is `queries/market.zig`; both are `market` below. The passerby
system advances the encounter, and `systems/barter.zig` resolves a trade, reading
`queries/barter.zig` first.

**The passerby is sim state, not UI.** `market.Encounter` lives on `Sim` as a clock-driven
machine `absent → approaching → present → departed → absent`, ticked by the `passerby`
system's `tick` off the
sim clock (never a calendar day). Nobody comes to an actor with nothing: the system reads the
building kinds the player has raised (`capital.buildingsOwned`) and passes them to `tick`,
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
regenerate until the next visit. `market.dealable` is `phase == .present`, the only gate the UI
reads, so hiding the strip cannot change whether a passerby is here.

**One transfer grammar.** A `Line{item, qty}` and a fixed-cap `Bundle` express both sides of
any deal; a `Quote` carries the offer's stable `id`, the encounter `rev` it was captured
under, its `Direction`, give/receive bundles and remaining `stock` in lots. `market.refusal` is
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
spread holds at every level. When the passerby leaves, the `passerby` system's `remember`
rolls each level against the visit's tallies (`bought`, `sold`)
through `market.reprice`: lots taken of a ware raise its level with chance `1 − 0.7^lots`, a
ware no one took lowers it with chance 0.3; lots brought to the passerby lower it and a ware
no one brought raises it, by the same chances. The tallies count lots whoever the agent was.
The Coin Merchant keeps the same memory: `MerchantVisit.level`, one level for the lots of an
item (`res.zig`'s `merchant.group_of`), scaling a lot's coin side (`queries/merchant.zig`'s
`amount`), rolled by `systems/merchant.zig`'s `remember` when the cart leaves; its SELL lots
carry a per-visit `stock` as its BUY lots do.

**`barter.resolve` is all-or-nothing.** The `barter` handler calls it for each `Barter`
event. It revalidates the quote plus give-side ownership before touching anything, then moves
both bundles: Food/Materials on the inventory components, a sold good through
`capital.release` (its effect leaves with the last unit), a bought good through
`capital.acquire` (its effect lands once; a repeat is stock), the satchel paid out and topped
up, the lots counted on the passerby's tallies, and one `Traded{ .with = .passerby }` emitted with the materials
moved, the good a buy `acquired` (the log reads its `copy`) and what a sell was `paid`. A failed check mutates nothing
and returns the `Refused.Reason`, a quote's `market.Refusal` mapped onto it by name
(`barter.reasonOf`). The market's shapes and reads stay world-free; `barter` is the only place
a `Quote` meets an entity.

**Act I's offers.** Act I's MARKET is the neighbours view before anyone else exists, and what
the lone actor posts there stands on the same book, `Sim.neighbours`, as `Market.act_one`: a
quantity per `neighbours.Holding` (food, materials, or a good by catalog index), with no price,
since there is no coin in Act I. The book's Act II posts are keyed by its fixed twelve `items`,
which hold no Act I good, so the offers are keyed by what is offered instead. What may be
offered is the spare (`neighbours.spareOf`): the larder and the stockpile stay whole, and a good
keeps the one unit whose effect is in use. The
page writes a `PostOffer`; `post_offer` caps it at the spare and holds every standing offer to
the spare each tick. An offer counts in the market's standing total (`neighbours.standing`). No one
reads the offers in Act I, and the curtain drops them (`cross_curtain` empties the book and seeds
it anew).

## The authored roster (`sim/roster.zig`, `assets/roster/`)

The goods with the buildings among them, and the recipes, which are everything an agent does,
are data: `assets/roster/goods.zon` and `assets/roster/recipes.zon`. `std.zon.parse` reads each
into its descriptor, the definitions as the file writes them (`Catalog.load_goods`,
`load_recipes`), and the two are the `roster.Catalog` on `sim.Resources`. A definition is
read from the catalog; what an agent owns is in the world. The files are the contract new
content is written against.

**Names and ids.** A good and a building are named for their tag in `sim/tags.zig`
(`.name = "FishingRod"`), and a file naming one no tag carries is refused, so a file can retune a
good or a building and cannot add one. A recipe has an `.id` in snake case (`forage`,
`make_spear`) and a `.name` in the player's words. `find_good` reads a good's or a building's
definition by its tag type; `find_recipe` reads a recipe by id.

**What is owned is an entity.** `spawn_good` takes the tag, the owner and an
amount, and spawns the tag, `comp.Owner { holder, amount }`, and what the
definition's `.attr` sets: a component per value (`.food = 0.2` is `comp.Food{ .v = 0.2 }`,
`.wear` is `comp.Wear`, a building's `.milestone` is `comp.Milestone` and its `.generator`
`comp.Generator`) and a tag per flag
(`.good = true` is `tag.Good`, a building's `.building = true` `tag.Building`, `.consumable = true`
`tag.Consumable`). A key of `.attr` is a component's or a tag's name in snake case (`WaterC` is
`water_c`), matched when the file loads: `roster.Key` lists every one, generated from
`components.zig` and `tags.zig`, so a new component is writable with no other edit, and
`Owner`, which the spawn writes, is not among them. The loader reads `goods.zon` from its syntax
tree (`Reader`) and parses each value from its own text into the type its key names: a component
whose one field is `v` is written as that value (`Food`, `Decay`, `Wear`, `Milestone`,
`Generator`), any other as the whole component (`.vigor = .{ .v = 3, .max = 4 }`), and a tag as
`true`. The definition keeps what it read as `Good.attr`, a list of `roster.Attribute`, a union
over every key, which `Good.component(C)` and `Good.tag(T)` read; the spawn attaches the list
as it is. `effects` and `copy` sit beside `.attr` and are no component: a reader takes them from
the definition. Each good is named for a tag of its own, so `roster.max_goods`, the number of
tags, bounds a good's index in the catalog.

**What an agent holds (`systems/holdings.zig`).** An agent's goods are the entities whose
`Owner.holder` it is, one per good, and `comp.Holdings` on the agent lists those above zero: a
derived component, worked out from the owned entities and kept on the agent between ticks, which
a system or the UI reads like any other. The `holdings` system is its one writer and the one point
in a tick where goods are made: second in every `handle` set, it lands the `Deposit`s written
since it last ran (each adds to the holder's entity for its good, or spawns that entity through
`spawn_good`) and rebuilds every `Holdings`. Between two runs a system that pays writes
`Owner.amount` in place, so a holding only shrinks within a tick: a good spent to nothing stays
listed at zero, which a reader takes as not held, until the next run leaves it out, and what is
gained lands at the next run. A good spent to nothing is not despawned: it stays its holder's
entity for that good and the next deposit lands on it, because the engine does not reuse an
entity id, so a holder spends one id per good it has ever held. An agent carries `Holdings` from
its spawn; a holder without one is in no list. A save does not keep it: it is rebuilt from the
goods.

**Cost, gates and output.** `Cost { energy, hours, food … minerals, items }` is what a record
spends: the body's energy, the hours, an amount of each resource, and `items`, a list of
`{ name, n }` goods. `Gates { any, all }` is what it needs and keeps: an entry is a good's or a
building's name, or a recipe's id; a recipe that needs nothing writes `.gates = null`. `Output { items }` is what a
recipe yields: a list of `{ name, draw }` goods, each draw a `dist.Dist` written
`.{ .poisson = 3.0 }` (`fixed`, `normal`, `poisson`, `uniform`, `exponential`, the number its
scale, so the spread is the risk).

**The definitions.** A `Recipe { id, name, cost, gates, output }` is something an agent does. A
`Good { name, attr, effects, copy }` is an item an agent holds, raw, intermediate or finished.
Every good writes all four, `null` for an effect or a sentence it has none of, and its `attr`
sets at least `good`: there a resource value says how much of that resource one unit counts
for, a consumable carries `decay` and the `consumable` flag and a capital good `wear`. `copy`
is one sentence in the player's words. A recipe's yield makes a good, and a trade moves it.
A building, a structure an agent raises, is a record of the same file and shape whose `attr` sets
`building` where a good's sets `good`. The recipe that yields a building raises it and holds its
cost and its gates (`make_root_cellar` yields one `RootCellar`); no recipe yields the Shack. A
building whose `attr` sets `generator`, a list of recipe ids, is a
generator, and a recipe it lists is run by it alone, once the player attaches it; any other
recipe is labor, a verb: at a building it names among its gates, or by hand when it has no gate
(`forage`). A generator's mode, its attached recipe and its progress are `comp.GeneratorRun` on
the owned building (*A generator is a building that runs a recipe*).

**Effects.** A good's or a building's `.effects` names an event for each moment of owning it,
`.{ .on_first, .on_new, .on_destroy, .on_last }`, each a name or `null`, or is `null` for one
that does nothing. It is parsed and kept as written, and nothing reads it
([`../docs/branch_roadmap.md`](../docs/branch_roadmap.md), CAT-04).

**The interpreter (`queries/effects.zig`, `queries/ledger.zig`; their writes in `systems/`).** What an agent can do, and on what
terms, is a pure function of the catalog and its `Holdings` — the goods it owns and the
buildings standing: `effects.held` reads the gates, and
`effects.verb` folds every held good's effect, then every standing building's, into the
base record, in roster order, scales the result by the run's difficulty (`effects.terms`,
below), and returns null when the agent does not hold the verb. A building's cost is
`effects.price`, scaled by the same difficulty. Nothing is cached and there is no remove path —
losing a good is a different input to the same function, which is what keeps a trade → sell →
trade cycle bit-exact. The
body and larder are the one exception to derive-never-store, because their components have
other writers: `effects.apply` computes the contribution (`effects.contribution`), diffs it against `comp.Granted`,
and applies the delta — a raised ceiling fills what it adds, a lowered one only clamps.
The ledger is where an amount meets holdings: the one switch over `Resource` to the inventory
components — an agent spawns with every one, empty, and Act I shows only Food and Materials
(`GameState.pastCurtain`); coin's is a stand-in, since the simulation recognizes no medium of
exchange (see [`../docs/roadmap.md`](../docs/roadmap.md))
— plus the stacks for a good and `comp.Buildings` counts for a building, with
`short`/`shortGood`/`affords`/`pay`/`refund` over a `Consumes` and `draw` over an `Output`, the
resources in `Resource` order and then the item lines, a good moving in fractional amounts. Per
agent that leaves `Buildings` (a count per catalog index) and `Granted`, and its
stacks beside it; the catalog
itself sits on `sim.Resources` as `catalog`, so a system declares `*const roster.Catalog`.

**What a load refuses.** A file is refused whole, and the catalog keeps what it had, and every
refusal carries its line and column: a parse error, a value of the wrong kind, a key a good does
not have or leaves out or writes twice, an `.attr` key that names no component or tag, a tag set
to anything but `true`, and a record named for no tag, or for one another record has, or whose
`attr` sets neither or both of `good` and `building`.
`Catalog.check` reads the files together once the three are loaded, and refuses a generator that
lists an id no recipe has. `roster.load` reads the three from bytes, checks them and names
the file that failed (`roster.Diagnostics`). The shipped files are compiled in
(`roster.shipped`, wired in `build.zig`) and parsed through the same path, so
`zig build test` parses the real content. The shipped recipes are also imported against their
template when `roster.zig` compiles, so a key it does not have, or a value of the wrong kind, is a
compile error at its line in `recipes.zon`; the shipped goods are checked when they load, since
the keys of `.attr` are matched then.

**Live reload (`roster.zig`, `kernel/reload.zig`, `systems/reload.zig`).** An
`assets/roster/` directory in the working directory overrides the shipped files one by one:
`Resources.init` loads through `roster.loadData`, and a broken file there starts the game on the shipped copy with the reason
in the console. While the game runs, the main loop's `reload.Watch` looks at the files'
modification times twice a second and reports a change as `RosterChanged`; the `reload` system,
first in every state's `handle` set, re-parses them through `Resources.io` before any other
system or the page build reads the catalog. A load that
fails keeps the catalog and logs why, in full to the console and in one line to the event
log. A load that succeeds is swapped in: each agent's goods, buildings and generator state,
the work in progress, the reach seen-set and the Act I offers move to the new catalog indices by id, a record the files
no longer hold takes its count and any work on it with it, and every agent resettles its body and
larder. Rows that repeat are keyed by the record's id, so focus survives a reload that reorders
a file.

## Saves (`sim/save_file.zig`, `sim/systems/save.zig`)

A run is the world, `Sim` and the state, and a save holds those three as one ZON file, written
by `std.zon.stringify` and read by `std.zon.parse`. The file's shape (`Save`), its write and its
read are `save_file.zig`, which reaches no world; the run made into a `Save` (`capture`) and a
`Save` made into the run (`apply`) are `systems/save.zig`, whose handlers `save_run` and
`load_run` carry out `SaveRun` and `LoadRun`. Each live entity is one record, in
entity order; entity ids are not saved, and a load spawns fresh ones into a cleared world
(`World.clear`). Plain components are saved as they are. A stack is not a record of its own:
its holder's record lists its goods as ids with their amounts, and a load spawns the stacks
again through `stacks.set`. The components kept by catalog index
(`Buildings`, `Busy`) and the goods are saved as records keyed by the
roster's ids, so a save survives a roster edit: a load resolves each id
against the roster it finds (an id an older file lists among its goods that names a building
is placed among the buildings, and the list of verbs and the generator records an older file
kept for an agent are passed over), drops and counts a record whose id is gone (a `Busy` on one
is dropped whole), and resettles each agent's body and larder through
`effects.apply`, which changes nothing on an unchanged roster. A view is no component and is
not saved. `Label` is not saved. A component the module does not name, a tag that carries
data, or a field of `Sim` it does not name is a compile error. `Sim` is saved field by field: the
prng's state is kept, so the run's luck carries over as it does across `Sim.reset`; the reach
seen-set as building ids (a good an older file names there is passed over); the Act I offers as their holdings' ids (`food`, `biomass` or a good's id)
with the quantity, a file without them loading with none and one naming a good the roster lacks
dropped and counted; the run's difficulty by name, a file without it loading as temperate, and a
load making it the requested difficulty too, which the host copies into the settings panel; the
log as its lines, oldest first, pushed back in order with each line's
own time, and its count of lines ever pushed. A run past the curtain whose file holds an
unseeded neighbour book loads with it seeded, as the curtain leaves it.

`version` guards the shape: `read` parses the version alone first and refuses one outside
`oldest` (2) to `version` (6) (`error.UnknownVersion`); an older file made in Act II does not
parse (`save_file.oldest` says why). The merchant's visit is saved as it is,
and its array indexes a table in code rather than the roster, so a change to that table is a
change of version. The encounter's per-ware arrays are saved as lists in `market.Ware` order,
so a ware appended to the end reads as zero from an older file; a file before version 5 keeps
the hand axe among them, which a load passes over (`save_file.v4_hand_axe`). A write goes to a temporary file renamed over the slot
(`std.Io.Dir.createFileAtomic`), so a failed write leaves the slot as it was.

The slots are three files, `slot1.zon` to `slot3.zon` (`sim/res.zig`'s `saves`), in the saves
folder: SDL's per-user preference path for the game (`%APPDATA%\human_action\` on Windows),
opened in `App.init` and held on `sim.Resources.saves_dir`, beside the host's I/O and allocator
(`io`, `gpa`) that a save and a load work through. A slot click in the session menu, or the
title's Continue (the filled slot with the latest day), writes `SaveRun{slot}` or
`LoadRun{slot}`; while the curtain is open the menu asks for no save and its flash says it cannot
be made now. The next tick carries it out before anything else reads the run (*The states and
the schedule*). `save_run` needs `canSave` (`sim/queries/save.zig`: the run is in an act with no
transition pending), captures the run and writes it, and answers `Saved`. `load_run` reads the
slot and applies it, writing the state directly, never through `States.set`, whose transition
into Act I would begin a new run, and answers `Loaded` with the records it dropped, which the log
words. A refusal is `Refused` (`cannot_save`, `write_failed`, `read_failed`), and a failure is
logged to the console with its error (a slot with no file in it, as a warning). After the tick
the host hears the events on `SaveSlots.heard` (`main.zig`'s `hearSaves`): an outcome or a refusal
is the menu's flash ("Saved to slot 1.", "Cannot save now.", "Could not save.", "Could not load
slot 1."), and a save rereads the slot list (`SaveSlots.refresh`: a missing file is an empty
slot, an unreadable one or one of another version an empty slot and a warning); a load routes to
the game with the menu and the curtain closed and the simulation paused, sets the difficulty
setting to the save's, and forgets the log lines already announced (`log_heard`). With no saves
folder every slot is disabled and the game runs without saving.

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

## The views (`pages/views.zig`)

**The views are the player's, and none is stored.** `pages/views.zig` holds the display helpers
the pages and templates read that are worked out from components, resources and queries: each is
computed when it is read, never stored, and read by nothing in the simulation, whose systems and
playthrough ask the gates themselves. Each declares the calculation that works it out from the
world (`of`). A reader asks through `views.outlook`, `views.quotes` and `views.generator`, and the
agent's band through `views.condition`, each holding the simulation's resources `*const`. A
template that builds a tile or a row per entry is handed the view its driver worked out once: the
ACTIONS pane works out the quotes and the pace for its tiles, and the BUILD list the pace for its
rows.

- `views.Outlook` is the PLAYER projection: the days the larder lasts at the current rate
  (`food_days`) and a tagged `Recovery`, `at_ceiling`, `no_food`, `no_quality`,
  `partial { days, restored }` or `recovering { days }`. `Outlook.of` works it out (`project`)
  with the same terms `metabolize` applies (`base_rate × rate`, `Config.regen`), and the pace the
  body works at (`pace`), which the tiles and rows divide a job's hours and time left by, so the
  projection and the loop agree by construction; the rail's PLAYER sentences read it in both
  acts.
- `views.Quotes` is what each verb and recipe would answer right now: per verb the standing and
  the quality a begin would lock, per recipe the standing, the count owned and the reach, and in
  each the first resource it cannot pay. `Quotes.of` fills every slot (`fill`) through
  `actions.quote` and `capital.quote`, so the ACTIONS tile and the BUILD row read one answer; the
  handlers still ask the rule at apply time, and the rule is the authority. It holds
  standings and not a verb's terms, which stay the pure read `actions.verbOf`.
- `views.generator` is where one generator's cycle stands: the recipe it runs, by its place in
  the building's `Generator.v`, the standing and the progress. It reads `generators.quote`, which
  the collect handler asks again at apply time.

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
| `main.zig` | `App`, the event loop, the preference folder, the settings file's read at launch and its writes, the web address a link asks to open, the frame's one `sim.schedule.tick`, and what a save or a load left for the host, heard as its events after the tick (`hearSaves`) |
| `root.zig` | the `ha` library root: re-exports `sdl`, `ui`, `ui_client`, `UiCtx`, `font`, `palette`, `tokens`, `res` (the host resources), `settings_file` and `sim` (the simulation root) |
| `test_ui.zig` | the test root of the UI layer alone (engine + host binding, no game content) |
| `font.zig` | `Fonts`, a lazy size → `ttf.Font` cache. One font per point size |
| `settings_file.zig` | the settings file: its ZON shape, the field-by-field read, the atomic write, and `Store`, when a change is written (see *Settings*) |
| `res.zig` | the host `Resources`: `platform`, `input`, `view`, `playback`, `menu`, `curtain`, `route`, `title`, `settings`, `saves` (the slot list and the host's cursors on the save handlers' events), `open_url`, the host registries (`cursor`, `commands`, `semantics`, `announcements`, `a11y`, `motion`, `tween`), and `game: sim.Resources`, the simulation's resources embedded whole |
| `palette.zig` | the game's palette — the ten `Theme` roles, the terminal ground, and the six resource hues |
| `tokens.zig` | the non-color design tokens, in logical px |
| `ecs/` | the ECS engine package: `World(comps, tags)`, the queries, `Events`, `run`, `States`, `Schedule` (see `ecs/README.md`) |

`sim/` is the simulation: its root, the schema, the resources a system may reach, and the ECS bound to them.

| File | Holds |
|---|---|
| `root.zig` | the `sim` namespace: re-exports every file below as `sim.comp`, `sim.tag`, `sim.res`, `sim.ecs`, `sim.events`, `sim.log`, `sim.baselines`, `sim.roster`, `sim.save_file`, `sim.state` (with `GameState` and `States`), `sim.schedule`, and declares the three folders as nested structs, `sim.systems.*`, `sim.queries.*`, `sim.kernel.*`; also the module root of the `test-sim` build step, which compiles the simulation with no UI host and no SDL |
| `components.zig` / `tags.zig` | component and tag types — **only** `pub const <Name> = struct {…}`, since `World` enumerates them at comptime |
| `res.zig` | `sim.Resources { sim, config, time, requested, catalog, events, states, io, saves_dir, gpa }`: exactly what a system may reach, `io` being the host's I/O the `reload` system reads the roster through and the save handlers the saves, in the saves folder `saves_dir` with the allocator `gpa`. `Sim` carries the log, the reach seen-set, the passerby encounter, the merchant visit, the stubbed neighbours, the Exchange, `population`, a stand-in (see `../docs/roadmap.md`), and the run's `difficulty`; `Config`, `Time`, `Requested`, `Difficulty`, `Band` (how tired an agent is, with its `Crossing`, `crossing` and `wearied`) and `hours_to_secs` live here; `random()` is a `std.Random` over `sim.prng`. The `market` namespace holds the passerby's and the merchant's shapes: the encounter, its wares, phases and schedule, bundles, quotes and refusals, the board's food rates and a trader's memory (its level bounds, the chances of a reprice, `Flow`); the merchant's visit, the lots taken in it and its price levels. The `merchant` namespace holds the Coin Merchant's lots (a stand-in; see `../docs/roadmap.md`): `MerchantTerm`, `MerchantLot`, `lots`, and `group_of`, the lot each item's price level is kept at; the `exchange` namespace the Exchange's price (`cost`) and the population it waits on (`people_needed`); the `neighbours` namespace the neighbour book (a stand-in; see `../docs/roadmap.md`): `Market`, the book `Sim.neighbours` holds, its `Agent`s with their `Trade`, the `Evidence` of its trades, the player's `Post`s on either `Side` and the most one names (`post_max`), the lone actor's Act I `Offers` keyed by `Holding`, the twelve `items` and their `base` values, the name tables, the neighbours seeded (`people`) and the settlement's `reserve`; the `saves` namespace the save slots, `slot_count` files in the saves folder named by `slotFile`; `opening_line` is the line every run begins with |
| `ecs.zig` | this game's `World` (the engine's over `components.zig` and `tags.zig`), the system params and `run` over that `World` and `sim.Resources`, with the `Const` forms; `Events` (the engine's store over `events.zig`), `EventWriter(T)` and `EventReader(T, id)` |
| `events.zig` | the events, grouped by what they are about, `Refused.Event` and `Refused.Reason`, `Who`, and `ReaderId`: every public struct is an event, `DebugPoke` (the developer's harnesses' poke of one thing, *Events*), `RosterChanged` (the host's report of a changed roster file), and the run's save and load (`SaveRun`, `LoadRun`, `Saved`, `Loaded`) among them |
| `state.zig` | `GameState` and `States`, the engine's state resource over it |
| `schedule.zig` | `schedule`, the systems per state in the order they run, and `tick`, the host's one call per frame, which runs the run's save and load before the sets |
| `log.zig` | `Log`, a 64-entry ring buffer of toned event lines; refuses an over-long line whole. Leaf module |
| `baselines.zig` | the fresh-agent baseline, read from the component defaults |
| `roster.zig` | the authored roster: the definitions of the goods (the buildings among them), and the recipes as their files write them, the `Catalog` of the two parsed files (`load_*`), `check` across them, `find_*` to read one definition by its tag or its id, and `spawn_good`, which makes an owned entity from one; and the files themselves: their paths (`file_paths`, what the host watches), the shipped copies, and the catalog loaded from bytes (`load`), from a directory whose files override the shipped ones (`loadDir`), or from `assets/roster/` in the working directory (`loadData`). Imports `std`, `kernel/dist.zig`, the components, the tags and the engine |
| `save_file.zig` | the save file (see *Saves*): the `Save` shape, one `AgentSave` per live entity and a `SimSave` for `Sim`, with `version`, `oldest` and `Tag`, and `Report`, what a load could not place; `encode`/`decode` as ZON text, `write`/`read` through a caller's directory, and `summary`/`peek`, what a slot shows (its act by `actOf`). Reaches no world |
| `playthrough.zig` | a test, no API: Act I played from a new run to the shelter through the schedule and the events a page writes under three policies (a generalist, a fisher who sells food, a woodcutter who buys it), on several seeds up to a cap of 400 days, printing per path how many stood the shelter and on which day (mean, min, max), how many died and when, and how many reached the cap; it fails only when the script breaks, never on balance |

`sim/systems/` holds the systems the schedule runs, the operations they carry out (a verb or a build begun and finished, a payment, a deposit, the body's settling), and the run's save and load, which `tick` runs before the sets. An operation writes, and takes `*World` from the system that calls it; what it reads first, the gate it asks (`capital.quote`, `actions.quote`) and the ownership it checks (`capital.ownsMilestone`, `actions.holds`, …), is a query (`sim/queries/`, below).

| File | Holds |
|---|---|
| `tick.zig` | the tick systems, in tick order |
| `labor.zig` | the `BeginLabor` handler |
| `build.zig` | the `BeginBuild` and `CancelBuild` handlers |
| `generators.zig` | the `ToggleGenerator`, `AttachRecipe` and `CollectGenerator` handlers, and the `generators` update system |
| `holdings.zig` | the `holdings` system: lands the `Deposit`s, rebuilds every `Holdings` |
| `ration.zig` | the `SetRation` handler |
| `barter.zig` | the `Barter` handler and what it calls, `resolve`: the atomic resolution of a quote against the world |
| `merchant.zig` | the Coin Merchant's visit system, its clock (`tickMerchant`) and its memory of a visit (`remember`), and the `MerchantDeal` handler |
| `exchange.zig` | the `RaiseExchange` handler |
| `neighbours.zig` | the `NeighbourDeal` handler that settles both sides of a deal, the `SetPost` handler, and the `PostOffer` handler; the neighbour book's writes: `seed` (the deterministic stand-in neighbours Act II's MARKET view shows), `postItem` (an Act II post, an offer at most at the spare), `post` (an Act I offer, at most at the spare), and a deal's `settle` on the book with the evidence it leaves (`record`) |
| `passerby.zig` | the passerby's update system, the encounter's clock (`tick`) and its memory of a visit (`remember`) |
| `run.zig` | the run's lifecycle: `spawn_player`, `new_run`, `begin_run` and `detect_death` |
| `curtain.zig` | the act boundaries: `detect_shelter`, `cross_curtain`, `detect_exchange` |
| `reload.zig` | the `RosterChanged` handler, `reload`: re-reads the roster and swaps it in, `swap` carrying index-keyed state to the new catalog by id |
| `debug.zig` | the `DebugPoke` handler, `poke`: sets one thing outright for the template audit and fixture harnesses, a component of an agent or a part of the run, the state as a requested transition; never refused, and a missing component changes nothing |
| `log.zig` | the log system: the events that say what happened, each into its `Log` line |
| `actions.zig` | per-agent labor: `begin`, which pays and starts a verb, and `finish`, which draws and deposits its yield |
| `capital.zig` | the build path (`begin`, `finish`, `cancel_build`), the doors of ownership (`acquire`, `release`, `break_one`) and the settling each ends in (`settle`, `goodsMoved`) |
| `effects.zig` | `apply`: the body and the larder settled on what the owned goods and buildings contribute, by the delta against `comp.Granted` |
| `ledger.zig` | where a line moves holdings: `move` on a resource's inventory component, `pay` and `refund` over a `Consumes`, `give` by id, `draw` over an `Output` |
| `stacks.zig` | the goods an agent holds, one entity per good per holder (`comp.Stack`), and what changes them: `put` and `set`, `despawnHeld` and `despawnWith` |
| `save.zig` | the `SaveRun` and `LoadRun` handlers, `save_run` and `load_run`, and the run and the `Save` shape of `save_file.zig` between them: `capture`, the world, `Sim` and the state as a `Save`, and `apply`, a `Save` as the run |

`sim/queries/` holds the reads. A query returns one answer, read from components, resources and the roster, and takes `*const World`: a pure function over the world is a read, so the UI build may call it as well, and the compiler is what tells a read from a write, since `get` through a `*const World` yields `?*const T`. A query file imports `res.zig`, the components and tags, the roster, `ecs.zig`, `events.zig` (the `Receipt` an event carries, the `Refused.Reason` a refusal maps onto), the kernel and other queries, never a file under `systems/`.

| File | Holds |
|---|---|
| `market.zig` | the reads of `res.zig`'s `market`: a trader's price levels (`modifier`, `priced`, `noticed`, `reprice`); the encounter's `dealable`, `stockOf`, `soldOf`, `levelOf`, `wantsLeft` and `holds`; the board's prices and quotes (`prerequisite`, `tool_price`, `wanted`, `sell_value`, `sell_lot`, `paid_in`, `buy_quote`, `sell_quote`); a quote's `refusal` and `takeable` against the encounter; and `merchantDealable` |
| `effects.zig` | the interpreter: a verb's effective terms from the catalog, the owned goods and buildings and the difficulty (`verb`, `terms`, the `Verb` they answer), and a building's price at it (`price`); the gates (`Holdings`, `holdingsOf`, `held`, `gatesMet`, `firstUnmet`, `gatePasses`, `standing`); what the goods and buildings contribute to the body and the larder (`contribution`) |
| `ledger.zig` | where a line meets holdings: the `Resource` → inventory-component switch (`Stock`), `balance`, an item and how much of it is held (`Item`, `item`, `heldItem`), `short`/`shortGood`/`affords` over a `Consumes`, a cost as a receipt (`receiptOf`) and `hasGood`; `ItemScale`, what a verb's effects make of a good it yields |
| `stacks.zig` | a holder's goods, read from its stacks: `of` (the `Held` amounts per good), `find` and `amount` for one good, and `ComponentOf`, the component that carries how much of a resource one unit counts for |
| `actions.zig` | the reads of labor: whether an agent holds a verb and on what terms (`holds`, `verbOf`), the gate (`quote`, answered as a `Quote` with a `Standing`), the yield step of a condition band (`yield_factor`), and the text the log and the activity strip share (`doing_label`, `is_build`, `goodName`, `spentText`, `gatheredText`, `landed`) |
| `capital.zig` | the reads of capital: the gate of a build (`quote`, answered as a `Quote` with a `Standing`), the BUILD shelf's listing and gates (`listed`, `gatesMet`, `firstUnmetGate`, `unlockMet`), what an agent owns (`buildingCount`, `buildingsOwned`, `owns`, `ownsMilestone`, `capacity`), and the first verb an id opens (`opens`) |
| `generators.zig` | where a generator stands: the recipe it runs (`running`) and its standing and cycle (`quote`, answered as a `Quote` with a `Standing`) |
| `merchant.zig` | the Coin Merchant's lots against its visit: a lot's price level (`levelOf`), what one of its terms moves at it (`amount`), the effect text it shows (`effectOf`) and its stock left (`stockLeft`) |
| `exchange.zig` | where the Exchange stands (`lifecycle`, answered as a `Lifecycle`: locked, unfunded, ready, done) and how many of its price's inputs an agent holds too little of (`shortKinds`) |
| `barter.zig` | the reads of a passerby trade: a quote's refusal as the handler's reason (`reasonOf`), the roster good a tool `Ware` stands for (`goodOf`), and whether the passerby offers a ware to an agent (`offered`) |
| `neighbours.zig` | the reads of `res.zig`'s `neighbours`: what an agent holds of an item or an Act I holding and its spare (`heldItem`, `heldOf`, `spareOf`); the book's neighbours (`peopleOf`), the evidence of its trades (`evidence`), how many would take a post (`buyersFor`, `sellersFor`), what neighbours offer and want (`offered`, `wanted`) and the market's `standing`; the Act I offers (`offerOf`, `offerCount`, `offerUnits`); and a neighbour's valuation of a bundle (`valueOf`), whether it wants what the player holds spare (`wantsAny`) and its `verdict` on a deal, and the `Verdict` it answers |
| `save.zig` | whether the run can be saved now (`canSave`, which `save_run` asks): it is in an act, and no transition is pending |

`sim/kernel/` holds the shared utilities, barebones: a kernel file imports `std` and other kernel files, and nothing else of the simulation.

| File | Holds |
|---|---|
| `dist.zig` | the distribution engine: `Dist`, a kind (normal / poisson / uniform / exponential / fixed) with its scale, which is also how a recipe writes a draw; `sample`, `stats` for the p10–p90 band, and `kindLabel` for the glyphs' spoken names |
| `text.zig` | a name between a type's `PascalCase` and a file's `snake_case`: `pascal` and `snake`, at comptime; and `lowerName`, a record's name in sentence position |
| `reload.zig` | `Watch`: a set of files' modification times, looked at on a timer, and whether any appeared, changed or went away. The host watches the roster's `file_paths` and reports a change as `RosterChanged` |

`pages/` is game content: the screens, the template shelf, and the helpers only a page or a template reads.

| File | Holds |
|---|---|
| `root.zig`, `act_one/`, `act_two/`, `templates/` | the screens (`build_ui`, which routes on the state over a `*const World`; `play_game`; `gameover`; `act_one_end`, the curtain over a world already in Act II, opened on `ActEnded`; the Act II shell in `act_two/`), the fixture harness (`fixture.zig`: named screen states it reaches through events, `NewRun` and the `DebugPoke`s of its seed, rendering a state once the run has settled into it and holding the run's time still, so the state renders as it was set), and the template shelf |
| `eating.zig` | the Eating Policy math: slider value ↔ rate, the word ladder, per-act coverage/recovery |
| `query.zig` | the catalog query parser |
| `views.zig` | the views, player-only display helpers: `Outlook` (`of`, `project`), `Quotes` (`of`, `fill`) and `Generator`, and the readers `condition` (the agent's `Band`), `outlook`, `quotes` and `generator`; computed when read from components, resources and queries, never stored, and read by nothing in the simulation (see *The views*) |

Every file under `sim/` imports its siblings by relative path, and nothing in `sim/` imports the host (`res.zig`), `ui_client/` or SDL; the `test-sim` build step, rooted at `sim/root.zig`, is what holds that true. The UI engine is a package of its own, `src/ui/`, which `build.zig.zon` names as a path dependency; `build.zig` hands it to `ha` and to the UI tests as the module `ui`, and runs its tests in both test steps. The ECS engine `src/ecs/` is a package the same way, imported as `ecs`, with its tests run in every test step.

`dist`'s `.fixed` kind is exempt from the `scaleOf` 0.2 floor — every action leaves one yield slot at a fixed zero, and without the exemption each draw would silently deposit +0.2.

## Assets

- `assets/roster/goods.zon`, `assets/roster/recipes.zon` — the authored roster, compiled in by
  `build.zig`, and read from `assets/roster/` at startup and whenever a file changes.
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
