# CLAUDE.md

Guidance for Claude Code (claude.ai/code) working in this repository.

## Build

```bash
zig build run     # build and run
zig build test    # unit tests (the library, then the pages and templates)
zig build test-ui # just the UI layer (engine + host binding, no game content)
zig build test-sim # the simulation's tests on their own: src/ecs + the sim files, no pages
zig build         # build only
zig build -Ddemo  # the Act I demo (ReleaseSafe by default): the game ends on the thank-you after Act I
zig build dist    # the demo packaged for handing out: one release executable per platform in zig-out/dist/, the roster + MODDING.txt beside them, and the .zip/.tar.gz archives packed from them (tools/pack.zig)
sh tools/boundary_check.sh   # composition boundary: no lifecycle wiring or geometry reads outside approved components, no painting in a page, no page or template taking a mutable world or naming a system, no system importing another or exposing a function the schedule does not run, no simulation file but sim/res.zig naming the UI and no system taking the whole Resources, and neither engine (src/ui, src/ecs) imports anything outside its own package
(cd src/ui && zig build test)    # the UI engine package on its own
(cd src/ecs && zig build test)   # the ECS engine package on its own
```

`test-ui` compiles `src/ui/` + `src/ui_client/` in isolation — a faster loop that skips
`main.zig`, `src/sim/` and `src/pages/`. Both test steps also run each engine package's own
tests. `test-sim` runs the tests under `src/sim/` alone (root: `src/test_sim.zig`) and the ECS
package's tests too. All four targets are expected green; if one is
not, say so rather than working around it.

Requires Zig 0.17.0+. SDL3 and SDL3_TTF are fetched via `build.zig.zon`.

## What this is

**Human Action** is a Zig/SDL3 **agent-based praxeology simulation** — emergent economic
behavior from a population of purposeful agents acting under scarcity, named after Ludwig von
Mises. Its shape is an incremental/accumulator game: start alone, cold and starving; end with
a city.

It runs on two things built here rather than imported: an immediate-mode UI layout engine, and
a Bevy-style sparse-set ECS. Those two are the project — the scope rule is **UI and AI,
nothing else**.

Today it plays Act I: a lone actor under scarcity. No trade and no money. When the shelter stands the run crosses into Act II, which has no page of its
own yet: the play page carries on; the demo build (`-Ddemo`) ends there instead.

## Where the knowledge lives

Read the one that covers what you are about to touch. Each describes what exists, not how it
got there — git holds the history.

| Question | Document |
|---|---|
| What is the sim? ECS, components, systems, actions, capital, the frame loop | [`src/README.md`](src/README.md) |
| How does the UI engine work? nodes, the key-cache, interaction, layout | [`src/ui/README.md`](src/ui/README.md) |
| How does the ECS engine work? the world, queries, the const rule, `run` | [`src/ecs/README.md`](src/ecs/README.md) |
| How do I build a screen? elements, `El`, the style fold, paint features, the theme | [`src/ui_client/README.md`](src/ui_client/README.md) |
| What is the game *for*? the vision, the acts, the locked decisions | [`docs/design.md`](docs/design.md) |
| How should a screen be shaped? the surfaces, the grammar, the constraints | [`docs/ui_design.md`](docs/ui_design.md) |
| What is next, what is broken, what is deliberately not built? | [`docs/roadmap.md`](docs/roadmap.md), Act II and after among it; this branch's simulation work, Act I's components, tags and game logic, in [`docs/branch_roadmap.md`](docs/branch_roadmap.md); the ECS engine's in [`docs/ecs_engine_roadmap.md`](docs/ecs_engine_roadmap.md) |

## Layers

Each may only reach downward.

```
src/pages/          screens + the template shelf     game content
src/ui_client/      host binding: elements, style, features, the render walk
src/ui/             the UI engine — imports nothing from the game
```

`src/ui/` is a Zig package of its own (`src/ui/build.zig.zon`): the root manifest names it as a
path dependency and the code imports it as `@import("ui")`, so moving it to its own repository
is swapping that path for a url. Nothing in it may name the game,
the theme's values, or what `res` holds. `src/ui_client/` binds it to this program;
`src/pages/` is the only tier that knows what a vigor bar is. The pages write events through
`res.events` rather than calling a system, and read the outcome in the world next frame; what a page asks of the app (to close, to open a web address) is an event too, which the host loop hears. The UI build holds `*const World`: a page or template reads components, resources and queries (`src/sim/queries/`) and writes events. No page holds a mutable world; the fixture harness seeds a run through events too (`RunBegin`, `DebugPoke`).

```
src/sim/                     the simulation: state.zig and schedule.zig (the run's states and the systems each runs, in order), systems/ (the systems, which coordinate only through the schedule's order and events, and the run made into a save and back), queries/ (the reads systems and the UI share: each returns one answer, and none imports systems/), formats/ (the files the run reads and writes: roster.zig, the authored roster with its definitions and the spawn of what an agent owns; save_file.zig, the save file's shape and its read and write; settings.zig, the player's settings with the settings file), kernel/ (barebones shared utilities that import only `std`, third-party packages such as `sdl3`, and each other: the math, the file watch, the log, the font backend, the embedded assets)
src/sim/ecs.zig              the ECS instantiated over this game's components, tags, sim.Resources
src/sim/res.zig              sim.Resources: one resource group per field, the simulation's and, beside them, what is injected from outside (the device's handles, what the launch settled, the frame's input and cursor request); the UI context holds it as `res`, and a system reaches only the groups it lists
src/ecs/                     the ECS engine — imports nothing from the game
```

`src/ecs/` is a package the same way (`src/ecs/build.zig.zon`, `@import("ecs")`): generic over
the component and tag namespaces and the resources type, it names no component, resource or
game type. `tools/boundary_check.sh` (tier 3) holds both engines to importing only `std`,
`builtin` and their own files.

The sim (`src/sim/`, reached as `ha.sim`) sits beside all of this, and its systems know nothing
about the UI: no file under it imports `ui_client/` or the engine. `sdl3` is imported by
`res.zig`, which names the device's handles so that there is one `Resources`, and by
`kernel/font.zig`, `kernel/assets.zig` and `kernel/input.zig`, which wrap it.
`tools/boundary_check.sh` (tier 8) holds every sim file to that, and every system to listing
its groups rather than taking the whole struct.

What the UI works with has three homes. `ctx.res` is `sim.Resources`, injected from outside.
`ctx.inner` is the binding's own state (`ui_client`'s `InnerState`: the theme, the view
metrics, the semantic and command registries, the session that decides which screen shows),
held by value in the context. The pools hold what one node or one screen remembers (a scroll
offset, a tween, a scene's clock). What the UI asks of the app or the screen reader is an event
(`AppQuit`, `UrlOpen`, `TextAnnounce`).

## Conventions

**Three documents hold the future.** [`docs/roadmap.md`](docs/roadmap.md), for this branch's
simulation work (Act I) [`docs/branch_roadmap.md`](docs/branch_roadmap.md), and for the ECS
engine [`docs/ecs_engine_roadmap.md`](docs/ecs_engine_roadmap.md), are the only places that discuss what isn't built — gaps, limitations, intentions, arguments
about future features. Every other document, and every code comment, describes what *is*. A `TODO` in the
code is a roadmap entry that escaped; put the content in the roadmap and leave at most a
pointer where it matters.

**Writing docs and comments.** Describe what a thing *is*, in the present tense. A date inside
a description is a smell — it means the sentence is about a change rather than about the
thing, and git already records that. History earns its place in exactly two shapes: a live
constraint whose reason is not visible from the code (write it as rule + because-clause, no
date), and a road already tried and rejected that someone would otherwise re-propose (one
line). A fact lives in exactly one document; the others link to it.

**Commits.** Split a batch into logical commits, staging straddling files at intermediate
states so every snapshot compiles. Never commit a tree that does not build. Commit on the
current branch — do not create a branch unless asked.

**Keeping docs in sync.** A change to the UI layer updates the matching README in the same
pass, not later.

**Components and tags.** `components.zig` and `tags.zig` may contain *only* type declarations
that are components or tags: `pub const <Name> = struct {…}`, or an enum where the component is
one (`Condition`). `World` enumerates them at comptime, and a stray public decl generates a
storage for it. A shared shape that is not a component belongs in a non-public decl.

**Repeated rows carry a domain key.** A row or tile that repeats is keyed by what it is — the
recipe's id, the offer's quote id — never by its sorted position or filtered
index, so selection, focus, scroll anchors and cached textures follow the thing through a
re-sort or filter. `tools/boundary_check.sh` rejects a formatted loop id in a page or template.

**Pages lay out; templates paint.** A page under `src/pages/` places nodes and composes the
shelf; only a template styles a node or places a text leaf. The rule and its reasons are in
[`src/ui_client/README.md`](src/ui_client/README.md), *The four tiers*; `tools/boundary_check.sh`
enforces it.

**Verifying UI changes.** There is no synthetic-input path into SDL. Confirm visual work with
a screenshot (PrintWindow) and, where a state is hard to reach, a temporarily flipped flag —
see the `project_dev_workflow` memory.
