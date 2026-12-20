# Product roadmap

**With [`branch_roadmap.md`](branch_roadmap.md), the only documents that discuss what is not built.** This one holds the prototype contract, the UI and engine gaps, the hardening and the definition of done; the branch roadmap holds the simulation's components, tags and game logic, in the order to build them. Gaps, limitations, sequencing, deferred ideas, and arguments about future work belong in one of the two and nowhere else. Present-tense product rules live in [`design.md`](design.md) and [`ui_design.md`](ui_design.md); implemented architecture lives in [`../src/README.md`](../src/README.md), [`../src/ui/README.md`](../src/ui/README.md), and [`../src/ui_client/README.md`](../src/ui_client/README.md).

Work is split below by architectural responsibility and tied back together by the delivery order. `src/ui/` remains a generic, extractable immediate-mode engine; `src/ui_client/` binds that engine to SDL; `src/pages/templates/` owns game-specific reusable compositions; `src/pages/` owns screens and applies user intent to the simulation; simulation modules own authoritative rules and atomic state changes.

## 0. Contract for using the prototypes

### Source precedence

When two references disagree, use this order:

1. `prototypes/menu.html`, `prototypes/title.html`, `prototypes/market.html` and `prototypes/trade.html` (the most recent decisions; they win over anything older that contradicts them), then `prototypes/act-i.html` and `prototypes/act-ii.html`, as the rendered-product and interaction truth, including their current embedded scripts. The act pages frame `trade.html` (behind `TRADE →`) and `market.html` (Act II's MARKET tab) rather than carrying copies.
2. `prototypes/prototype.css` for exact visual tokens, density, state styling, breakpoints, clipping, and transition timing.
3. `prototypes/UNIFIED_UI_SPEC.md` for cross-act component identity, vocabulary, and normalization decisions.
4. Screenshots in `prototypes/` as visual regression fixtures. Screenshots with older merchant wording or the obsolete direct-barter Act II exchange do not override current HTML.
5. `docs/design.md` and `docs/ui_design.md` for game rules outside the rendered prototype. An unresolved economic rule remains a blocker or fixture-backed interface; UI code must not silently invent it.

The prototypes have no visible `blocked` recipe state, one normalized merchant modal, query-and-sort BUILD in both acts, collapsible milestone cards, and per-view rail collapse. Dead CSS or stale screenshot text is not a feature request. HTML is authoritative for rendered behavior; the explicit cross-act economic and topology invariants below override fixture-data drift. In particular, the unified `1:1` rule makes the Act I `12m` versus Act II `8 biomass` Garden bed mismatch a bug: normalize the shared recipe to `8` rather than preserving two prices.

### Native translation rules

The implementation is not a browser port and must not grow a CSS or DOM interpreter.

- CSS selectors become explicit Zig template state and style fragments.
- CSS grid layouts become the smallest required engine sizing primitive plus ordinary row/column composition. A general web-grid engine is out of scope.
- Media queries become frame-local `ViewMetrics` and explicit compact/narrow template branches.
- ARIA becomes keyboard behavior, visible focus, semantic metadata, and an accessibility bridge where the platform supports one.
- URL hashes/query parameters are prototype review controls, not player-facing desktop requirements. Equivalent deterministic states belong in a development fixture/deep-link harness; normal tab, query, sort, disclosure, camera, and collapse state persists in keyed UI/session state. No equivalents of `window.prototype*`, DOM CustomEvents, hash routing, or query-parameter state belong in game code.
- Native HTML controls (`dialog`, `search`, `select`, `range`) become reusable SDL controls with equivalent pointer, keyboard, focus, disabled, and dismissal behavior.
- Prototype JavaScript that mutates balances is illustrative wiring. Production UI calls authoritative simulation operations and never completes half of a trade, build, or act transition locally.

### Non-negotiable product invariants

- The header's stockline: Act I has Vigor, Food, and Materials; Act II has Vigor, Food, Materials, Fiber, Fuel, Metal, Minerals, and Coin. Population is not a header stock: it is the first line of the rail's SETTLEMENT panel. Materials is one stock in both acts (the sim's `biomass`), shown as "materials" throughout.
- At the Act I curtain, Food and Materials carry unchanged. Built goods remain built. Same-named Act I and Act II materials costs remain numerically equal.
- Energy is a flow/rate on the rail's SETTLEMENT panel, never a stockline balance. The runline carries the act and the day.
- Act I has ACTIONS, BUILD, and MARKET. Act II has ACTIONS, BUILD and MARKET; each act's MARKET is an inventory of the goods held while the neighbours wait on ACT2-23, and Act II's RESEARCH view waits on DEFER-16. ACTIONS lists the held generators after the labor verbs, one per building; Act II's lists the union of the Act I and Act II generators held.
- ACTIONS is one pane in both acts: it searches, sorts and hides its tiles. Act I's tiles are at the regular density, Act II's compact.
- BUILD uses one data-generated six-column recipe catalog in both acts. Act I lists the recipes whose gates pass, so a gated recipe (the root cellar) appears once what it needs is owned (the shovel), and dims the ones short; Act II lists its complete shelf. Newly eligible recipes appear with an event-log announcement.
- Recipe states visible to the player are `ready`, `reach`, `owned`, and `building`; milestone states are `locked`, `unfunded`, `ready`, and `done` (`built`/`standing` copy is act-specific).
- Shelter and Exchange share one milestone component. Passerby, Merchant, and Exchange share one market-strip/trade-dialog skeleton with identity-specific wording.
- Rail collapse is remembered separately for ACTIONS and BUILD. Entering a focus view (MARKET) forces collapse each time without overwriting those memories.
- ACTIONS and BUILD retain the four-line event log and the merchant/activity strips. The focus views hide them.
- **Parity rule.** Zig reproduces the prototypes visually and functionally; only content (goods, prices, names) may differ. The UI is built for Act I only: a later act's screen waits for its backend (section 1) and is not built ahead of it against a stub or fixture.

## 1. Delivery order

1. **Simulation:** [`branch_roadmap.md`](branch_roadmap.md) in its order: what an agent holds, then Act II's catalog, ledgers, population, deciders and exchange.
2. **Hardening:** lifecycle tests, keyboard-only journeys, performance and leak checks, provenance (`QA-*`; Act II's domain tests are the branch roadmap's QA-05).

Live Act II UI requires typed ledgers and catalog snapshots (the branch roadmap's `ACT2-01..07`); a fixture-backed screen is not product completion. Until then Act II has no page: `act_two` and `act_three` show the play page, and the Act II page returns on that backend with the template forms only it used (the compact tile and stockline, the SETTLEMENT panel and its flows, the Merchant's and the Exchange's strip and dialog identities, the BUILD shelf's composed Exchange goal and the buildings an earlier act carries). The gaps in section 2 block nothing in this order and are picked up where a consumer needs them.

## 2. Engine and host gaps — `src/ui/`, `src/ui_client/`, the shell

- [ ] **UIE-11 — Give an in-tree popup a top layer.** *Deferred: no screen has an in-tree popup (nothing uses `select`); pick this up only when one is designed.* The paint walk is pre-order and the hit test follows paint order, so an anchored child such as the select's popup is painted under, and loses pointer hits to, every node that comes later in the tree: a `select` opened above later siblings sits beneath them (no shipped screen uses `select` today; the debug page does). The only overlays that float today are separate roots (tooltip, modal). Either a deferred-paint flag that the stamp and render walks honour after the rest of the tree, which keeps hit order consistent with paint order, or the popup as its own root handed up through the page's root list. Until then a select's options are reliable only where nothing follows them in the tree.
- [ ] **UI-23 — Stop two lanes truncating.** Act II BUILD's COST and STATE lanes cut off an entry that names two resources (`24ma 2me…`, `18/24ma · 1/2…`), the trade dialog's row cuts off a long effect sentence (`fishing costs less and catches more`), and the Exchange card's collapsed bar clips its ready line (`Pumping station · population 520 · inputs ready`) where the prototype ellipsizes it. Widen the lanes, wrap, or shorten the copy.

## 3. Verification and acceptance

### Deterministic UI fixture harness

- [ ] **QA-20 — Template-level state and lifecycle tests.** Hide and show through a state pointer (BUILD's query and sort survive the ACTIONS tab), reorder by domain key, a focused control disappearing, independent ACTIONS and BUILD state, modal opener restoration and initial focus, scroll preservation. Needs the fixture harness (`HA_FIXTURE`) and the replay driver (`ui_client/replay.zig`) plus an SDL-free text measurer: a template with a text leaf measures through the platform font, which is why only `control.zig` has lifecycle tests without a window today.

### Interaction journeys

- [ ] **QA-14 — Keyboard-only Act I journey.** Navigate tabs, change eating rate, start/cancel build, inspect/raise Shelter, open/switch/select/complete/close trade, and return focus correctly without a pointer. The interaction spine is automated SDL-free in `src/ui_client/journey.zig` (tab across the shell's roving nav + slider + trade action, Enter to activate, arrow to drive the eating-rate range owner, Escape to dismiss a trapped dialog, focus returns correctly); the live-page journey over the rendered screen awaits the SDL-free text measurer QA-20 also needs.
- [ ] **QA-15 — Keyboard-only Act II journey.** Search/sort actions and recipes, trade, open milestone details, and leave with view state preserved. The catalog-controls spine is automated SDL-free in `src/ui_client/journey.zig` (the `/` search shortcut, Tab across search → sort → the roving view nav, roving arrow switches ACTIONS/BUILD, Shift+Tab reverses, disabled controls are skipped); the live-page journey over the rendered screen awaits the same SDL-free text measurer.

### Performance and resource acceptance

- [ ] **QA-17 — Profile representative worst cases.** At minimum: 20 actions, 50 recipes, open dialog. Maintain the application's frame target on the reference machine without per-frame SVG loads or unbounded arena/pool growth. The five-pass `FrameProfiler` is the instrument; a development smoke capture on the Act I screen is not this evidence.
- [ ] **QA-18 — Run leak/lifecycle checks.** Repeatedly switch tabs, filter catalogs, open/close overlays, and resize; verify text/SVG/geometry textures and owned buffers evict, pointer capture/focus clears, and stale slots do not remain hittable.
- [ ] **QA-19 — Verify copy/data provenance.** Every displayed balance, requirement, deficit, duration, progress, stock count, effect, and readiness comes from one authoritative snapshot/catalog/quote. Search the implementation for duplicated prototype fixture numbers outside fixture/catalog data.

## 4. Explicit non-goals and deferred work

These do not block Act I/II prototype parity unless a measured dependency proves otherwise. The deferred simulation work, and the note on Act III's economy, are in [`branch_roadmap.md`](branch_roadmap.md) where each would be picked up.

- [ ] **DEFER-03 — Audio/music.** Add ambient music only after core UI/simulation lifecycle provides volume/configuration ownership.
- [ ] **DEFER-04 — Act III board thirds.** A later site may split one hex into three rhombi meeting at its center. This should cost the engine no new tiling concept—the same tile geometry, offset placement, and host-supplied hit predicate can compose it—so preserve APIs that allow adoption without a rewrite, but do not render or reserve thirds in Act II.
- [ ] **DEFER-06 — Additional sizing combinators.** Add `range`/`max_of`, `stretch`/`align-content`, and—only if measured compositions require it—a `strictness: f32` violation pass that distributes slack/overflow among siblings. Do not pre-build web layout breadth while `grow` plus per-axis min/max expresses the concrete responsive layouts. The one place a combinator is missing today: PLAYER does not stretch to SETTLEMENT's height when the two sit side by side (`stretch`).
- [ ] **DEFER-07 — O(interactive) stamping.** Profile before attempting. The event stage is already O(interactive) because `mark` iterates live slots without a tree walk; `stamp_rects` is only one inexpensive O(all) pass among sizing, percentage resolution, placement, stamping, and drawing. Z-ordered hit testing does not retire it: the paint-order list must still be produced by this walk because query order is not paint order. QA-17 is the gate; the development smoke capture measured stamping at well under 1% of the five passes.
- [ ] **DEFER-08 — ZLS query tuple ergonomics.** `q.iter().next()` returns a `@Tuple`-constructed tuple that ZLS does not evaluate, so multi-fetch destructuring currently needs explicit annotations. Declaring `Query` parameters as concrete `[]const type` instead of `anytype` was measured and changes nothing; the limit is `@Tuple`. Complete type visibility only if ZLS's comptime interpreter gains that support.
- [ ] **DEFER-09 — Parameterized distribution curves.** If playtesting needs the mini-curve to encode an action's actual p10–p90 parameters rather than only its distribution family, generate it through the geometry feature and replace the five static SVGs in `assets/svg/`. Treat that as a reviewed extension to the finalized prototype, not a board prerequisite; the static assets stay until every live consumer (the action tiles) has migrated.
- [ ] **DEFER-12 — The UI script.** Screens written in a script the host evaluates instead of Zig composition, one of the UI engine's two long-range goals; the draft specification is [`feat-script-lang.md`](feat-script-lang.md).
- [ ] **DEFER-13 — Board chords.** Selecting a good lights every technology upstream of it on the research board, so the density of chords across wedges shows the division of labour. The board draws no chords.
- [ ] **DEFER-16 — Research.** Act II's RESEARCH view, the board of `prototypes/act-ii.html#research`, is not built; what it shows is [`branch_roadmap.md`](branch_roadmap.md)'s ACT2-10. The board holds one noninteractive ring-0 foundation plus exactly 60 technology tiles in rings 1–4, and reserves no Act III rings. The last RESEARCH view, its hex pixel transform and its parity fixtures are in git at `bf40e4e` (`src/pages/templates/research_board.zig`, `src/pages/hex_pixel.zig`, `docs/parity_checklist.md`). DEFER-04 and DEFER-13 build on it.

## Definition of done

Act I/II implementation is complete only when no non-deferred item here or in [`branch_roadmap.md`](branch_roadmap.md) remains and each of these is evidenced:

1. The production app reproduces the prototype shell, visual states, responsive layouts, and interaction state machines without HTML/DOM runtime code.
2. Every shared instrument is one reusable Zig component with act-specific data/vocabulary, not parallel copies.
3. All changing values and atomic operations are backed by authoritative simulation/catalog/quote state; fixtures exist only in the development harness.
4. Pointer, keyboard, focus, modal capture, scrolling, slider, and catalog interactions pass automated journeys and visual review.
5. Act I transitions safely into Act II with the exact resource invariants of the curtain; Act II can raise Exchange and switch to Act III identity exactly once.
6. `zig build`, `zig build test`, `zig build test-ui`, `zig build test-sim`, each engine package's own `zig build test` and `sh tools/boundary_check.sh` are green; required screenshot matrices and leak/performance checks are recorded; no escaped code `TODO` remains.
