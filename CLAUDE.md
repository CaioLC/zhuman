# CLAUDE.md

Guidance for Claude Code (claude.ai/code) working in this repository.

## Build

```bash
zig build run     # build and run
zig build test    # unit tests (the library, then the pages and templates)
zig build test-ui # just the UI layer (engine + host binding, no game content)
zig build test-sim # the simulation alone: src/ecs + the sim files, no UI host, no SDL
zig build         # build only
zig build -Ddemo  # the Act I demo (ReleaseSafe by default): the game ends on the thank-you after Act I
zig build dist    # the demo packaged for handing out: one release executable per platform in zig-out/dist/, the roster + MODDING.txt beside them, and the .zip/.tar.gz archives packed from them (tools/pack.zig)
sh tools/boundary_check.sh   # composition boundary: no lifecycle wiring or geometry reads outside approved components, no painting in a page, no page or template taking a mutable world or naming a system, and neither engine (src/ui, src/ecs) imports anything outside its own package
(cd src/ui && zig build test)    # the UI engine package on its own
(cd src/ecs && zig build test)   # the ECS engine package on its own
```

`test-ui` compiles `src/ui/` + `src/ui_client/` in isolation — a faster loop that skips
`main.zig`, `src/sim/` and `src/pages/`. Both test steps also run each engine package's own
tests. `test-sim` compiles the sim files and `src/ecs/` with no `sdl3`, `ui` or host import, and
runs the ECS package's tests too. All four targets are expected green; if one is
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

Today it plays Act I: a lone actor under scarcity, and a passing merchant for the first
barter. No money. When the shelter stands the run crosses into Act II, which has no page of its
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
| What is next, what is broken, what is deliberately not built? | [`docs/roadmap.md`](docs/roadmap.md), Act II and after among it; this branch's simulation work, Act I's components, tags and game logic, in [`docs/branch_roadmap.md`](docs/branch_roadmap.md) |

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
the theme's values, or `Resources`' contents. `src/ui_client/` binds it to this program;
`src/pages/` is the only tier that knows what a vigor bar is. The pages write events through
`res.game.events` rather than calling a system, and read the outcome in the world next frame. The UI build holds `*const World`: a page or template reads components, resources and queries (`src/sim/queries/`) and writes events. No page holds a mutable world; the fixture harness seeds a run through events too (`NewRun`, `DebugPoke`).

```
src/sim/                     the simulation: state.zig and schedule.zig (the run's states and the systems each runs, in order), market.zig (the shapes of trade: the passerby, the Coin Merchant and the Exchange), systems/ (the systems, the operations they carry out, and the run made into a save and back), queries/ (the reads systems and the UI share: each returns one answer, and none imports systems/), formats/ (the files the run reads and writes: roster.zig, the authored roster with its definitions and the spawn of what an agent owns; save_file.zig, the save file's shape and its read and write; settings_file.zig, the player's settings), kernel/ (barebones shared utilities that import only `std`, third-party packages such as `sdl3`, and each other: the math, the file watch, the log, the font backend, the embedded assets)
src/sim/ecs.zig              the ECS instantiated over this game's components, tags, sim.Resources
src/sim/res.zig              sim.Resources: what a system may reach, embedded in the host Resources (`src/host.zig`) as `game`
src/ecs/                     the ECS engine — imports nothing from the game
```

`src/ecs/` is a package the same way (`src/ecs/build.zig.zon`, `@import("ecs")`): generic over
the component and tag namespaces and the resources type, it names no component, resource or
game type. `tools/boundary_check.sh` (tier 3) holds both engines to importing only `std`,
`builtin` and their own files.

The sim (`src/sim/`, reached as `ha.sim`) sits beside all of this and knows nothing about the
UI. Three files under it are the exception, and `sim/root.zig` names none of them, so `test-sim`
never compiles them: `kernel/font.zig` and `kernel/assets.zig` import `sdl3`, and
`formats/settings_file.zig` imports the host's `Settings`. The library root (`src/root.zig`)
names them.

## Conventions

**Two documents hold the future.** [`docs/roadmap.md`](docs/roadmap.md), and for this branch's
simulation work (Act I) [`docs/branch_roadmap.md`](docs/branch_roadmap.md),
are the only places that discuss what isn't built — gaps, limitations, intentions, arguments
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

**Components and tags.** `components.zig` and `tags.zig` may contain *only*
`pub const <Name> = struct {…}` type declarations — `World` enumerates them at comptime, and a
stray public decl generates a storage for it. A shared shape that is not a component belongs
in a non-public decl.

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
