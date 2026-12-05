# Visual parity and screenshot matrix

How the prototype-parity checklist and the screenshot matrix are evidenced. This describes the
verification *apparatus* — the deterministic fixtures, the capture driver, and what each check
looks for; the open checklist items live in [`roadmap.md`](roadmap.md).

## The apparatus

Visual verification has no synthetic-input render path into SDL (a frame's node tree needs the
platform font to measure text), so a screen is confirmed with a **window screenshot** compared to
the prototype. Two pieces make that reproducible:

- **Deterministic fixtures** — [`src/pages/fixture.zig`](../src/pages/fixture.zig). `HA_FIXTURE=<name>`
  seeds one named screen state (fixed logical window size, game clock, catalogs, balances, passerby
  state) and renders it through the **production page**. Because every value is fixed, a name yields
  the same screen on every launch, which is what makes a screenshot diff meaningful. The catalog's
  determinism (width class, clock, balances, encounter) is unit-tested SDL-free in that file.
- **The capture driver** — [`tools/capture_screenshots.ps1`](../tools/capture_screenshots.ps1).
  Launches the binary once per fixture, PrintWindow-captures the client area, and writes one PNG per
  fixture under `docs/screenshots/`. Run after `zig build`:
  `pwsh -File tools/capture_screenshots.ps1`.

The input/interaction half of verification is automated and SDL-free: the scripted-input replay
driver ([`src/ui_client/replay.zig`](../src/ui_client/replay.zig)) and the keyboard journeys
([`src/ui_client/journey.zig`](../src/ui_client/journey.zig)) assert the interaction state machines
in `zig build test-ui`. Pixel rendering stays out of those tests by design.

## Reference sizes

The default game launch/client and screenshot are **990×902 physical pixels**. At the UI base
factor of `1.1`, that raster maps to the **900×820 logical layout** used for parity. Layout geometry,
CSS dimensions, and responsive behavior are therefore evaluated against 900×820 logical pixels;
the default PNG dimensions are 990×902 physical pixels.

The prototype capture driver keeps `-Width 900` and `-Height 820` as logical CSS-pixel defaults and
applies `-DeviceScaleFactor 1.1` when Edge rasterizes the page:

```
pwsh -File tools/capture_prototypes.ps1
```

By default it writes `docs/screenshots/prototypes/*.png` at 990×902. `-Width`, `-Height`,
`-DeviceScaleFactor`, `-BudgetMs`, `-OutDir`, `-Only`, and `-Edge` can override the corresponding
capture settings. The driver creates an isolated temporary Edge profile for each run so saved page
zoom cannot compound the device scale.

The 900×820 reference viewport does not change the prototypes' existing internal caps. Title,
menu, market, and scene surfaces that cap at **900×700 logical pixels** keep those dimensions inside
the viewport. The responsive thresholds also remain **760, 560, and 440 logical CSS pixels**.

## Screenshot matrix

Capture the default at 990×902 physical pixels and compare its 900×820 logical layout to the
prototype HTML/screenshots in [`prototypes/`](../prototypes/). Capture the narrower logical width
classes separately as listed below.

| Fixture name | What it shows | Prototype reference |
|---|---|---|
| `act_one_default`   | Act I ACTIONS, reference 900×820 | `prototypes/act-i.html`, `legacy/act-i-final-actions.png` |
| `act_one_working`   | Act I BUILD + the rail mid-run | `legacy/act-i-final-build.png`, `legacy/act-i-final-building.png` |
| `act_one_low_stock` | low-stock / disabled states (danger tones) | `legacy/act-i-final-actions.png` |
| `act_one_passerby`  | Passerby present; trade dialog openable | `legacy/trade-screen.png` |
| `act_one_w760`      | narrow layout, 760 width class | `act-i.html` ≤760 media query |
| `act_one_w560`      | narrow layout, 560 width class | `act-i.html` ≤560 media query |
| `act_one_w440`      | narrow layout, 440 width class | `act-i.html` ≤440 media query |
| `act_one_hidpi`     | reference width at 2× DPI | `act-i.html` (crispness, not layout) |
| `act_two_actions`   | Act II shell ACTIONS / catalog | `act-ii.html`, `legacy/act-ii-focus-actions.png` |
| `act_two_build`     | Act II shell BUILD / recipe catalog | `legacy/act-ii-focus-build.png` |
| `act_two_w560`      | Act II narrow, 560 width class | `act-ii.html` ≤560 media query |
| `act_two_build_w560` | Act II BUILD stacked: the page scrolls, the table takes its height | `act-ii.html` ≤560 media query |
| `act_one_actions_generators` | Act I ACTIONS with the GENERATORS kind toggle pressed: the owned generators alone | `act-i.html?kind=generator#actions` |
| `act_two_actions_hidden` | Act II ACTIONS on the hidden view: Burn charcoal and the auto Garden bed hidden, dashed and dim | `act-ii.html?hidden=Burn%20charcoal,Garden%20bed&showhidden=1#actions` |
| `act_two_collapsed` | Act II Status rail collapsed | `act-ii.html?holdings=collapsed` |
| `act_two_research`  | RESEARCH opening: Gamekeeping selected, `all` filter, 100% camera | `act-ii.html#research` |
| `act_two_research_w560` | RESEARCH stacked: 560px board, detail beneath | `act-ii.html#research` ≤560 media query |
| `research_available` / `research_researched` | the cumulative filters | `act-ii.html?filter=available#research`, `?filter=researched` |
| `research_search` | search dimming (`iron`) | `act-ii.html#research` with a query |
| `research_deficit` | an available tile the stocks cannot pay for: `NEEDS …` | `act-ii.html?tech=…#research` |
| `research_outward` | a researched tile's available outward neighbours, warn and dashed | `act-ii.html?tech=Granary#research` |
| `research_tooltip` / `research_focus` | the tooltip (pinned by the fixture) and the board holding keyboard focus | `act-ii.html#research` hovered / focused |
| `research_status` | the Status rail opened again beside the board | `act-ii.html#research` with the rail expanded |
| `research_zoom_75` / `research_zoom_250` | the camera floor and ceiling (the latter panned) | `act-ii.html#research` after zooming |
| `act_two_exchange`  | the Exchange card opened, locked | `act-ii.html?exchangeopen=1#build` |
| `act_two_exchange_ready` | the Exchange ready to build | `act-ii.html` (state of `refreshExchangeMilestone`) |
| `act_two_exchange_standing` | Act III identity: `◆ EXCHANGE`, `Act III`, `ACT III OPEN` | `act-ii.html?exchange=standing` |
| `act_two_market`    | MARKET by good | `act-ii.html#market`, `market.html` |
| `market_people` / `market_good` | MARKET by person with a person-row deal open (`← BACK` closes it), and a good's detail | `market.html?pick=Mira`, `market.html?by=good` |
| `market_deal_good` | a deal opened from FOOD's detail: FOOD's row held, `← BACK` returns to it | `market.html?by=good` after picking a name under FOOD |
| `market_stall` / `market_stall_wants` | INVENTORY on OFFERS (a good's short effect beside its spare) and on WANTS | `act-ii.html?stall=1#market`, `market.html?stall=1&side=buy` |
| `act_one_market` | Act I MARKET, a focus view with nobody in it: the player's own row (`NOTHING POSTED`), `No neighbours yet.`, `No deal open.`, `A passerby trades from the strip.`; the strips and log aside, the Status rail collapsed | `act-i.html#market` |
| `act_one_market_inventory` | Act I INVENTORY: food, materials and the goods held, `{spare} spare of {held} held`, a spare pair of sandals and a spare hatchet; no PRICE column, no coin | `act-i.html?stall=1#market` |
| `act_one_trade` / `act_two_trade` | the trade dialog over each act | `act-i.html?modal=merchant`, `act-ii.html?modal=merchant` |
| `act_one_menu` / `menu_save` / `menu_settings` / `menu_quit` | the session menu and its screens | `menu.html`, `menu.html?screen=…` |
| `act_one_focus` | focus-visible: three Tabs in | any page, keyboard focus |
| `act_one_oversized` | the terminal capped and centred in a 1400×1000 window | `act-i.html` in a large window |
| `act_one_reduced_motion` | the terminal under reduced motion (the rail snaps) | `prefers-reduced-motion: reduce` |
| `act_two_trade_w560` | the trade dialog at 560: one column, lot copy wrapping | `trade.html` ≤760 media query |
| `menu_settings_w560` | the session menu at 560: `min(620, w-28)` wide | `menu.html` at 560 |
| `title_w560` | the title at 560: 700px tall on the ground, the stockline wrapping clear of the run context | `title.html` at 560 |
| `act_one_build_query` | BUILD searched `type:tool`, sorted by TIME ascending | `act-i.html` BUILD with a query and a sort |
| `act_one_building` | a build half done: the row's meter, time left and cancel corner; other rows "hands busy" | `act-i.html` `.build-row.is-building` |
| `act_one_shelter_locked` / `_unfunded` / `_ready` | the Shelter card's details open in each lifecycle state | `act-i.html` milestone card |
| `act_one_shelter_busy` | the Shelter's inputs on hand, the hands on a Spear: `hands busy` / `HANDS BUSY` | `act-i.html?shelter=busy&shelteropen=1` |
| `act_one_shelter_building` / `_building_closed` | the Shelter half built, details open and closed: accent rail, `building · 3.0d left`, `50%`, `■ BUILDING` with its underbar, the order `240 paid` | `act-i.html?shelter=building&shelteropen=1`, `act-i.html?shelter=building` |
| `act_one_trade_sell` | the passerby dialog on SELL | `trade.html` SELL |
| `act_two_actions_filtered` | ACTIONS filtered `out:food` | `act-ii.html` ACTIONS with a query |
| `act_two_build_none` | BUILD with a query nothing answers (the active build is not filtered out) | `act-ii.html` BUILD, empty result |
| `act_two_trade_sell` / `_sold_out` / `_poor` | the merchant on SELL; with lots sold out; with every lot refused for coin | `trade.html` SELL, sold out, refusal |
| `act_two_exchange_unfunded` | the Exchange's conditions met, its inputs short | `act-ii.html` Exchange card, unfunded |
| `title` / `title_settings` / `title_credits` | the title screen and its screens | `title.html`, `title.html?screen=…` |

`tools/capture_prototypes.ps1` captures the prototype side of the same names in headless Edge at
the documented logical viewport and raster scale, so each pair can be set side by side.

BUILD sorts from its column headers, so no sort popup exists to capture.

## Parity checklist

What each parity check inspects, and the fixture(s) and interaction tests that evidence it. The
screenshot of each fixture is read against the matching prototype reference above.

### Global visual grammar
Dark-only terminal, square corners, regular-weight monospace, tight density, one-pixel lines, the
accent/warn/danger/good role usage, no unapproved rounded cards. Evidenced across every `act_one_*`
and `act_two_*` fixture — the grammar is global, so any capture shows a violation. The role colors
come from one theme (`src/palette.zig` → `res.view.theme`); hairlines snap through `paint.hairline`.

### Focus and disabled states
Every interactive control shows a focus-visible outline; disabled controls use line2/dim + reduced
opacity, cannot activate, and keep readable reason text. The *behavioral* half is asserted SDL-free:
`control.zig` publishes `disabled`/`focused`/`focus_visible` and consumes a disabled click; the
keyboard journeys (`journey.zig`) confirm a disabled control is skipped by Tab traversal and that
focus-visible follows focus. The *visual* half (outline color/offset) is read from the
`act_one_working` (enabled controls) and `act_one_low_stock` (disabled/not-ready) captures.

### Overflow
Terminal/dialog clip correctly; scroll regions do not paint or hit outside; scrollbar gutter stable;
long single-line cells ellipsize; multiline copy wraps; no hidden control becomes unreachable at
narrow widths. Evidenced by the narrow captures (`act_one_w760/w560/w440`, `act_two_w560`) and the
passerby trade dialog (`act_one_passerby`) for clip/wrap. Scroll clip/hit behavior is additionally
covered by `drag.zig`'s scroll-thumb tests and the replay driver's topmost-hit / wheel-target tests.

### Motion
Rail collapse, stock-label sizing, board state, and opacity transitions use short functional timing,
interrupt cleanly, and snap under reduced motion; completion comes from simulation state, never a
decorative timer. The reduced-motion policy and the tween registry's interrupt/snap behavior are
unit-tested in `motion.zig`/`tween.zig`. The reduced-motion terminal-state capture is the
`act_one_reduced_motion` fixture.

### Semantic redundancy
Locked/available/researched, deficit/met, idle/working/building, selected, and low-stock states are
distinguishable by copy/glyph/border/opacity as well as hue. Evidenced by comparing `act_one_working`
(met/working, holdings present) against `act_one_low_stock` (deficit/weary, danger tones) — the two
states must be told apart with hue removed. The published semantic bits backing this redundancy
(`selected`, `disabled`, `checked`, `expanded`) are asserted in `control.zig`/`semantics.zig`.

## Running the full verification

```
zig build test-ui                          # the interaction state machines, SDL-free
zig build                                  # the binary the capture driver launches
zig build test                             # library + pages + templates, including fixture determinism
pwsh -File tools/capture_screenshots.ps1   # native matrix; default capture is 990×902 physical pixels
pwsh -File tools/capture_prototypes.ps1    # logical 900×820 prototypes rasterized to 990×902
```
