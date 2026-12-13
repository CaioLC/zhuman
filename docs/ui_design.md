# UI design

**How the screens are shaped, and why.** [`design.md`](design.md) is what the game *is*;
this is what its interface is. The two are parallel: both describe an intended shape, and
both leave the list of work to [`roadmap.md`](roadmap.md) and [`branch_roadmap.md`](branch_roadmap.md),
the only documents that discuss what isn't built.

Mechanism lives elsewhere and is not repeated here — how a node is built and laid out is
[`../src/ui/README.md`](../src/ui/README.md), how a screen binds to it is
[`../src/ui_client/README.md`](../src/ui_client/README.md).

## The one rule

**A surface answers one question.** When a screen answers several, it answers all of them
badly: the shape that serves one question is rarely the shape that serves another, so a
surface with three jobs ends up with the furniture of none of them. A BUILD pane of identical
tiles would be a shop, a catalog and an inventory at once.

Everything below follows from splitting questions apart and giving each its own shape. A
surface's subheading states its answer as a statement, not a question.

| Surface | Subheading | Shape |
|---|---|---|
| **ACTIONS** | Work available to you. | a searchable, bounded grid of compact verbs |
| **BUILD** | Recipes available to you. | a sorted, filtered list of rows |
| **STATUS** | none: it shows the settlement in aggregate and your own condition | a persistent rail |
| **MARKET** | Neighbours, what they offer and what they want. | a list of people (or goods) and a deal slip |
| **RESEARCH** | Specialize your skills. | a board |

## Grammar

These hold across every screen, and a new one should read as though written by the same
hand.

**Say it in the player's words.** A row says *food keeps twice as long*, not `spoil ×0.5`.
Notation is what a box too small for a sentence forces, and five unit conventions in one
column is what it decays into. Effect text is presentation and lives in
`pages/templates/good_text.zig`, shared by every surface that names a good, so one sentence
serves both "what would this get me?" and "what is it doing for me?" rather than two lists
drifting apart.

**Units the player already reads.** Time in **days**, because the header counts days.
Hours are the authoring unit (`Requires.hours`) and stay out of the interface.

**Every unavailable state says which one it is.** Not-yet-affordable, prerequisite missing,
standing conditions unmet, hands busy, and already-built are five different facts, and
rendering them as one grey is the single largest failure the interface can make. A state
that hides a thing entirely is worse than a grey one — grey at least says the thing exists.

**Derive, never restate.** A number shown beside a number the sim owns will drift from it.
PLAYER reads its food days, recovery and pace from the outlook view (`views.Outlook`), which runs the
metabolism loop's own arithmetic, rather than repeating its constants. Where a baseline isn't reachable,
show the current value and say so, rather than copying a constant.

**Interaction reads from the box that owns it.** The interactive node is the outer box, and
its children are content — so a row is hovered as a row even while the pointer is over the
`×` inside it.

## ACTIONS — the verb browser

Twenty unlocked verbs do not fit as large cards, so ACTIONS is one search-first browser
with compact two-column rows. Each row is one full button and carries name, readiness, energy,
time, distribution shape and expected output. Plain text plus `in:`, `out:`, `type:`/`kind:`,
`state:`/`status:` and `is:` qualifiers search all 20 actions; comma alternatives, leading `-` and
`*` use the same grammar as BUILD; `in:` and `out:` name a good by its name or by the resource
it counts toward, so `out:food` and `out:berries` both find Forage. The grid also lists the
generators the body holds, after the labor verbs, as the generator tile (collect on the body,
the mode corner on its lower right),
one per building and named for it and the recipe it runs: `Farm bed [Tend garden]`, `Wire snares
[Check traps]`, and the shack, which stands for everyone, as `Shack [EMPTY]` until it runs one;
a generator answers `type:generator`, a verb `type:verb`, and free text finds a generator by its
name or its recipe's. A toolbar under the search holds the hidden count on the
left and the sort chips `SORT DEFAULT · STATE · NAME · COST · TIME` on the right: a chip
pressed first sorts in its natural direction (DEFAULT the authored order, verbs then
generators; STATE ready first; the rest ascending), pressed again it flips, and equal keys read
by name. Every tile has a `hide` corner at its top right that takes it out of the grid; a
hidden generator keeps running. The count is a toggle, `{n} hidden out of {N} →`, inert
while nothing is hidden: pressed, it opens the hidden view, which lists only the hidden tiles,
dashed and dim with an `unhide` corner, under `← {n} hidden out of {N} · unhide all`,
and the kind, the search and the sort apply there too. `unhide all` empties the set and
returns to the full grid, as the view does by itself when its last tile is unhidden; the set is
per-view UI state and is not saved. The heading's eyebrow, `{n} VERBS · {m} GENERATORS`, is
two kind toggles: pressing one shows that kind alone, pressing it again shows everything.
Every act uses the same ACTIONS pane (`actions_section`); only its content differs (which verbs
and generators, the subtitle and the density). Act I lists the body's verbs and generators at the
regular density; Act II lists the settlement's verbs and the union of both acts' held
generators, compact.

**A generator is collectable passive capital.** Its tile's underbar fills from authoritative
simulation progress; while charging it is not collectable, at completion the tile lights as a
ready verb does, and collection pays the displayed small Vigor/upkeep price and realizes the
complete cycle immediately. Collection never creates or interrupts `Busy`, so a trap round, a
garden's crop or the eggs can be collected while the body is already working. The mode corner
cycles `● ON`, `◉ AUTO` and `○ OFF` with one click, and a recipe starts `○ OFF`: a generator
accumulates nothing until the player switches it on. On accumulates and waits to be collected;
auto collects each complete cycle itself whenever it is payable; off freezes its current progress
and consumes nothing, and turning it on resumes from that exact point. A generator tile stands
as tall as a verb tile. At Act II's compact density a state word (`accumulating`, `off`, `ready —
collect`, `needs vigor`, `needs input`) rides the name row after the recipe; Act I's regular tile
has no room for one beside the recipe, so its underbar, its mode corner and its lit body say it.
A generator's cost and yield are authored per cycle. No generator transfers resources every frame. Selling the good
that opens a generator stops its cycle where it stands; a second unit runs no second cycle.

**A generator runs one recipe, and the player chooses it.** The tile's name row reads
`Generator [recipe]`: the building at the name's size, then the recipe in brackets at the
metrics' size on the same baseline, so the longest pair fits a two-column Act I tile beside the
`hide` corner. A generator that lists one recipe runs it and its slot only names it, dimmed. One
that lists several stands empty until the player picks one: its slot reads `[EMPTY]` in warn,
its metrics line counts and names what it could make
(`5 recipes · sandals, rope bag, …`), and it has no underbar and no mode corner; a click
anywhere on it opens the recipe dialog. Once it runs a recipe, its `[recipe]` slot is the button
that opens the dialog, beside the body that collects. The dialog (`generator.html`) is the trade
dialog's ledger in one column under `GENERATOR · SHACK · 5 RECIPES` and `What should the shack
make?`: a row per recipe with what the player holds of what it makes and that good's line, the
cost and cycle each collection pays, the yield, and where it stands (`● running`, or the
progress kept by one switched away from). One click on a row runs it and closes the dialog;
switching loses nothing, because each recipe keeps its own progress and mode, so there is no
confirmation. A recipe whose own gates fail is listed disabled with why.

The action collection—not the whole play surface—scrolls on desktop. Eating Policy is not a verb,
so it lives inside the Status rail's PLAYER panel in both acts, collapsing with it. It is a `0..100` slider, not a set of named
rations: the rate climbs exponentially from the meagerest ration to normal at `50` and from
normal to the most lavish above it (the ends are the sim `Config`'s), and the slider's word (`meager`, `lean`, `modest`, `normal`,
`hearty`, `generous`, `lavish`) steps every sixteen points. Its line reads
`Eating policy` and `{word} · {rate}×`; the lines above it project coverage (how long the larder lasts), recovery (days to
full vigor) and the work pace (see the PLAYER block below) from the same arithmetic the metabolism loop runs; the simulation stores only
the resulting bounded multiplier. A count-only summary reports `<visible> of 20 actions
shown`.

## BUILD — the shop

A list of **rows**, six fixed columns, sorted so the top is always the next thing.

```
Root cellar     10m 4e   0.5d   food keeps twice as long        Build →
Hatchet         48m 2e   4.2d   you can split wood        ▁▁▁  31/48m
Garden bed      12m 4e   0.7d   grows food on its own      ▓▓▁  0.3d left  ×
Work gloves     24m 1e   2.1d   splitting wood costs less  needs Split wood
```

*name · cost · time · what it changes · state · corner.* The last two carry everything a
plain grey row would hide: `Build →`, a reach meter against the limiting stock, time remaining, or
the verb a blocked good is waiting on.

**A build in progress keeps its row.** It does not become a bar on a dim box — it stays in
place, pinned to the top under every sort, and its corner is how you abandon it. A long
build with an emptying larder needs a visible way out.

**Search first; sort on demand.** A larger catalog makes fixed groups less useful, not more.
BUILD remains one list behind one search field. Plain text searches names, effects and costs;
`in:<resource>` and `out:<resource>` inspect recipe edges; `type:<kind>` covers generator,
tool, comfort, storage and shelter; `state:<state>`/`is:<value>` inspect current
state or kind. Tokens are ANDed, comma values are alternatives, a leading `-` excludes, and
`*` exposes the complete catalog. `/` focuses the field and Escape clears it.

A blank query shows the act's complete shelf — owned and distant recipes included, disabled
rather than hidden — and typing only narrows it. Act I's shelf is what its gates allow: a recipe
is listed once every gate of its `requires` passes, so the chicken coop appears once the garden bed
is owned, and a recipe whose gate fails is absent. Act II
lists research-gated and prerequisite-short recipes disabled. Every act uses the same BUILD pane
(`build_section`); only its content differs: which records are the act's recipes, whether a
failed gate hides one, the subtitle, and the milestone card. So no FILTER, SHOW, built, preset or
syntax-help rows are needed, and every recipe stays reachable.

**Sort from the column headers.** RECIPE (name), COST (order size), TIME and STATE (reach) are
sortable: clicking one sorts on it in its natural direction — STATE nearest first, the others
cheapest, quickest, A–Z — and clicking it again flips the direction. Only the column in force
wears an arrow (`↑`/`↓`) and reads in `fg`. The header row is one Tab stop; arrows rove across its
columns and Enter/Space sorts. The default is STATE ↓.

The summary is count-only (`{shown} of {total} recipes shown`); balances already live in the
header. A build in progress remains visible regardless of query and linked research updates
recipe state without rebuilding the list. There is no explanatory footnote: the browser and
goal card must explain themselves.

Defaults are the whole design: most players never touch the controls, so the blank view keeps
every recipe reachable without typing. ACTIONS and BUILD use one shared catalog scroll element
and the same global scrollbar treatment. The six-column heading is sticky, and a long list
leaves search, Exchange and the event log fixed.

**The log is part of ACTIONS and BUILD.** One four-line live event log occupies the terminal footer
on both panes and keeps its place while their result collections scroll. Lines read newest
first, each stamped with the game day and time it happened (`D19 11:45`); the newest is painted
at full tone while older lines dim a step; a gain
reads in the `good` tone. The feed keeps up to 64 lines; the footer is a four-row scroll region,
so it rests on the newest four and the wheel, the scrollbar or the keyboard reaches older ones. RESEARCH and MARKET
hide it to recover their height. At 760 px and below the fixed-height workspace is released: the page is one
scroll, the Status rail sits above the surface (SETTLEMENT and PLAYER side by side at 760, stacked below 560),
ACTIONS and BUILD take their natural height, narrow BUILD drops lower-priority columns, and the log
remains at the end of the document. RESEARCH drops its detail under a 560 px board there.

**Every scroll answers the keyboard.** A scroll region that overflows is a Tab stop and the scroll owner of the
controls inside it: Up/Down move a line, Page Up/Down a viewport, Home/End go to the ends, and a newly focused
control inside it is scrolled into view. The wheel goes to the innermost region under the pointer, so the log
or the board never also scrolls the page around it.

**The goal card ends the act but is not filtered with ordinary goods.** One milestone
component serves both acts: a fixed semantic bar, a disclosure whose summary carries title,
readiness and a compact line, a primary action enabled only when ready, and disclosed
details (kicker, cost, copy, a live requirement row, an explanation). Its lifecycle is
`locked → unfunded → ready → building → done`, with `busy` beside ready, and every requirement
is recomputed from live state each frame and shown as `current/required`, so an unmet gate is a
readable fact. The held side prints floored to a whole number, never rounded (239.6 of 240
materials reads `239/240`, 14.96 food `14/15`), so a counter never reads its target before the
condition is met; met or unmet compares the real amounts. Locked names the first good its gate still needs (`needs a rope bag`), else
counts the standing conditions unmet (`locked · 1 condition`). `busy` is everything on hand
with the hands on other work: the card stays danger-toned and reads `hands busy` /
`HANDS BUSY`, never `inputs short`. In Act I this is
the Shelter, which asks for a rested body, a stocked larder, several kinds of goods already
made, and the materials for the largest build in the act; building it pays through the same
build path as any recipe, so it holds the hands and the activity strip and every other build
waits on it. While it goes up the card is the sibling of a building row: the rail, wash and
readiness (`building · 3.5d left`) take the accent, the compact line reads the progress
(`42%`), every requirement reads met with the order `paid`, and the CTA keeps its 132×28 lane
as a disabled `■ BUILDING` with a 3px accent underbar filling with the build. The curtain
falls only when the build completes. In Act II it is
the **Exchange**, a standing trading floor. Its recipe is unlocked
only when population is strictly greater than 500 and at least one ring-4 skill is
researched. The recipe costs 80 materials, 40 minerals and 24 metal (`80ma 40mi 24me · 18d`) and takes 18 days. Building it pays those inputs, replaces the temporary passerby-descended merchant row
with a permanent Exchange, and opens Act III. A compact Exchange bar remains fixed below the
recipe scroller and outside filtering; its Details disclosure shrinks the list rather than growing
the pane. Locked, unfunded, ready and standing facts remain available in the disclosed body.

## The Status rail — the readout

A column, never opened, because its value peaks while you are looking at something else. It
lives in the left rail, which collapses to a 36 px strip carrying a chevron and the label
`STATUS` set vertically; ACTIONS and BUILD each remember their own collapse, and entering
RESEARCH or MARKET forces the rail closed without touching those memories.

The rail is not an inventory: what the actor owns, spare against held, with each good's
effect, is MARKET's INVENTORY view. The rail holds two kinds of information, each in its own
panel, and nothing else.

The header carries only what the player spends and the day: neither the population nor the
energy rate is a header item, so a collapsed rail (and a focus view, which collapses it) shows
neither.

**SETTLEMENT** is the aggregates, what the population is and does as a whole: how many people
against the housing (`48/640`), then, in the same list with no heading of their own,
one line for energy and one per stock, each showing both sides of the day's flow
(`Food +14 / −8`) rather than their difference, because what a settlement makes and what it
uses are two facts and the net hides both. The value's color says the net: more produced
than demanded a gain, less a penalty. A stock's line ends on its stockpile, in a column of
its own (`Food +14 / −8  22`), so the rate reads beside what it is filling or draining;
energy is a flow and holds none. One person is no settlement, so Act I builds no SETTLEMENT
panel and PLAYER leads the column; the panel appears at the curtain.

**PLAYER** is the player's own condition, the numbers that inform the next decision, the same
panel in both acts. Its
lines project forward: how many days of food remain at the current appetite (`Food lasts`),
and whether vigor is recovering (`Full vigor in`), already full, starving, or stalled on food
that feeds but does not restore. The
last of them, in both acts, is the work pace, `Work pace` and `{N}%`: the
share of the normal ration's pace the body works at on its current ration, as a whole percentage
(`100%` at normal, lower on a meager ration or an empty larder, a little higher on a feast), in
the neutral value ink, since a job's hours on the tiles and rows are already divided by it.
The list ends on the eating policy, the one control on the rail, in the panel whose
lines it moves: an `Eating policy` line with its word and rate, then the slider and the
`meager` / `lavish` scale. Every
number comes from the simulation's own arithmetic, never a copied constant.

The two panels are one grammar, so they read as one column: the same padding, a title, the
same gap under it, then `label … value` lines on one rhythm, the label in the body ink and
the value small at the panel's right edge. A value is in the value ink unless it means
something: a gain, a penalty, a shortage.

## Playback controls

The compact `<< {speed} >>` stepper sits on the HUD's right, after the run context and before
`MENU`. Its one linear scale is PAUSE, 1×, 2×, 3×: the chevrons step it and dim at their bound, and
the value cell is fixed-width so stepping never moves them. It is one accessible slider ("Simulation
speed"): arrows step, Home pauses, End jumps to 3×; the chevrons are pointer targets, not extra Tab
stops. Stepping up out of PAUSE lands on 1×, and so does clicking the `PAUSE` readout itself. State persists across tabs and fresh runs.
The multiplier applies only to simulation time: clock, spoilage, metabolism, work, passerby phases,
and generator accumulation advance together. Pause skips that complete simulation stage without
cancelling `Busy`, discarding generator progress, or changing the selected speed. Input, rendering,
roster reload polling, and UI motion remain on real frame time, so controls, modal dismissal, and
transitions stay responsive while paused or at faster game speeds.

## Session menu

`MENU` sits at the far right, after the speed stepper. It opens the session menu on the trade
dialog's shell, through the same focus trap, Escape handling, and opener restoration; a click on
the backdrop does nothing. Opening pauses the simulation and remembers whether it was already paused; the HUD
behind it is frozen. The kicker reads `PAUSED · ACT {n} · DAY {d}` and the title names the
screen. The menu lists Continue, Save, Load, Settings and Quit to menu. Save and Load share one
list of three slots that flips its verbs (`SAVE HERE`/`OVERWRITE`, `LOAD`), each slot describing
the settlement it holds. Settings is the panel the title screen shares: difficulty, UI scale,
brightness, text and window — gameplay, then display.
Difficulty scales what every verb and build costs and what every verb yields, by the two
multipliers its note names; a new game starts at it, and in a run under way it applies from the
next day onward, which the menu's footer says.
Text is `SHARP` or `SMOOTH`: one-bit letters, every pixel ink or not, or anti-aliased ones;
sharp is the default, and a click redraws every label without moving the layout.
Brightness (80–140% in fives) multiplies every colour on screen, live while the slider moves,
the screen behind the panel as well as the panel. Quitting and saving over a filled slot are the
destructive choices, so they are the two that confirm. Quit names the day it would lose and
offers to save first. A click on an `OVERWRITE` slot opens `Overwrite save`, one line —
`Slot {n} holds Act I · Day 12 · population 1.`, the slot's description in the warn ink — over
`OVERWRITE` and `CANCEL`; an empty slot saves in one click, and so does a load. Escape on the
overwrite screen returns to the slot list, on any other sub-screen to the menu; on the menu,
Escape or × resumes. Speed is the header stepper's alone.

## Title screen

Before a run, the title screen shows the game itself, receded: a ticking stockline, the merchant
strip, work filling, the settlement's list (the people, then production against demand) and an
event log behind a wordmark and the menu list (Continue, New game,
Settings, Credits, Quit). Continue stays visible but disabled, saying there is no settlement to
resume, because a hidden control teaches nothing.

## The arrival

New game does not open on the HUD. It opens on a scene: a wide, empty valley under a sky of
twinkling stars, a far range, low hills, a few trees, all drawn in ASCII in the theme's faintest
inks. One small figure, the only thing in the foreground ink, walks in from the left edge,
stops once to catch breath, and sits down just past the middle, its footprints fading behind
it. The emptiness is the point: the player should feel how little there is before the first
number appears.

A scene's screen is the scene centred in its stage, a hairline, and a footer. The footer's
left holds two caption lines that type themselves out once the scene has said its piece
(`Day 1.`, then `Alone, cold and starving.`), the first dim and the second in the foreground
ink. Its right holds two small text links on the same bottom edge: `REPLAY`, which starts the
scene over, and the one that moves on (`BEGIN →` starts the run). The links are there from
the first frame and a click on the scene skips to its end, so a scene never has to be waited
out.

A scene is never cut to or from. The screen darkens to the window's ground, the change happens
in the dark, and the next screen comes up out of it: the title into the arrival, the arrival
into the game, the shelter into Act II or the thank-you, the thank-you into the title. The one
exception is the way into the shelter: the world has already crossed when the Shelter is
raised, so the HUD goes dark at once and the scene comes up slowly.

## The shelter

Raising the Shelter ends Act I on a second scene, and this one is about faces. It is set
inside, at the fire, under the thatch, with the valley visible only through a doorway where it
is still snowing. One face is there from the start. The others appear as small figures on the
horizon in the doorway, walk up to the threshold, and then their faces come out of the dark
into the firelight one at a time: an elder, a woman and a child, a man in a hat. Everyone
blinks; the one who was alone looks up at each newcomer and smiles once the first is lit. The
faces are drawn wide, with small eyes under brows and shoulders beneath them, so they read as
people and not as masks. The caption is `The shelter stands.` and `You are no longer alone.`,
and `CONTINUE →` crosses into Act II.

## The thank-you

The Act I demo ends one scene later. It is the valley of the arrival, seen from the same
place, so it is recognised: the shelter stands where the figure sat down, smoke rises from its
roof, its windows and door are lit, and the people are outside at a fire, the one who came
alone waving now and then and the child running back and forth. `THANK YOU FOR PLAYING`, the
game's one-line description, the credits (role and name either side of a middle dot, the
last of them the AI disclosure) and the line naming Mises and Rothbard come up in the sky a
line at a time, clearing the stars behind them. The caption says the demo ends here and where
to subscribe, and `MAIN MENU →` goes back to the title screen.

The two web addresses, the subscription in the caption and the disclosure's in the sky, are
links, and so is the disclosure's in the title screen's Credits. Only the address is the link,
never the line around it: it takes a text link's inks (dim, the accent while hovered or
focused) over a hairline underline that lifts with it, because a resting dim word inside a
sentence does not read as a link on its own. It shows the pointer, takes keyboard focus, and
opens in the system's browser on a click or Enter. The caption's address types in the link's ink with
no underline and answers nothing, and becomes a link, without moving, once it has typed out; the sky's once its line has
fully risen. A click on the sky's address opens it and does not skip the scene.

## The market strip and the trade dialog

One strip and one dialog serve every counterparty the game will have; an identity map supplies
the glyph and wording (`● PASSERBY`, `● MERCHANT`, `◆ EXCHANGE`), the kicker and title, the
ledger heads and give-label for each direction, and the call to action. The strip reports who
is here and offers one action; the dialog is a modal with BUY/SELL tabs over a **ledger** of lots
on the left and a **deal slip** on the right.

**A lot is a quote, and a quote can be refused.** Each ledger row names the lot, says what you
already hold of what it moves, shows the counterpart bundle and either how many lots you could
take or, in danger, why you cannot — sold out, you hold too little, or how much more you need.
A refused row can still be selected; the slip explains it. The slip takes a lot count (linear
in the lot), shows what you give and receive and the before → after of every stock the deal
touches, and settles. Settling is atomic, and it does not close the dialog: a visit is one
sitting, the footer keeps a running tally of what the visit has moved, and the header, the rail
and the log reflect each settlement in the same frame. Search and pages appear only when a
direction holds more lots than fit. Switching direction selects the first lot that can be
taken; closing the dialog returns focus to the control that opened it.

**The dialog holds one size and its call to action holds its place.** The body under the tabs is
410px high whatever lot is selected, whichever tab is open and however many lots have sold out.
The slip stacks its heading, a content region and the call to action pinned at its foot: only
the region scrolls, so a tall lot (a two-resource price, three AFTER rows, a consequence) never
pushes the call to action out of view, and a short or refused lot leaves it in the same place.
At 410px the tallest authored slip fits without scrolling. Stacked (≤760px) the body is 460px,
the ledger above a 250px slip, and the slip's region scrolls there.

In Act I the counterparty is the passerby, who arrives on the simulation's clock, lingers
with a small satchel, and leaves; the strip reads that state and never infers it from the
day count. While absent the strip is dim and disabled and its `TRADE →` link is hidden. While
present the link returns and opens the dialog.

## MARKET — the neighbours

Act II's MARKET tab is a view, not a dialog, and its primitive is a person, not a good. With
few neighbours the list reads as people in sentences; with many it collapses to goods in
notation, each with a price range drawn only from trades that happened. A deal composes both
sides on THE DEAL, and a refusal is answered in the counterparty's own valuation. A deal
opened from a good's detail keeps that good's row lit, and its `← BACK` returns to the detail;
opened from a person, `← BACK` closes it. INVENTORY, the first control, posts what you offer
and what you want at your own prices — what the neighbours read while you work — and each post
says how many would take it at that price. The header is the tab's and stays the same in
either view: `MARKET`, its subheading, and the whole market's standing total
(`58 offers · 86 wants`, yours among them). Like RESEARCH it owns the whole surface: the
strips and the log step aside and the Status rail collapses.

Act I has the same tab, beside ACTIONS and BUILD, and the same view with nobody in it: your own
row (no trade named, `NOTHING POSTED`), `No neighbours yet.`, `No deal open.`, and a footer that
points at the strip (`A passerby trades from the strip.`), where the passerby still trades.
There is no coin before Act II, so nothing in it speaks of one: INVENTORY has no PRICE column
and a tally counts only items. It lists what the lone actor holds, food, materials and then
each good owned, as `{spare} spare of {held} held · {the good's effect}`. The larder and the
stockpile are the body's and stay whole; a good keeps the unit in use, so only a second pair of
sandals or a second hatchet is spare, and an offer steps up to the spare and no further. A
posted offer counts in the header and reads `0 would buy`, and WANTS has nothing to list
(`Nobody is offering anything yet.`). The offers stay behind at the curtain: Act II's market
starts from its own neighbours.

## RESEARCH — the board

The board is built as a hex of up to sixty technologies around a neutral foundation, four rings
out (the four eras: crude production, settlement works, craft, early industrial), six wedges
for the six resources. A tile is locked (a silhouette with no label), available, or
researched; a tile becomes available when a researched neighbour on a lower ring touches it,
and nothing else opens. Selecting a tile shows its ring, era, kind and state, what it costs
against what is held, what it does, and what it opens outward; `RESEARCH →` pays the cost at
once and establishes it, or names what is short. The camera zooms on the wheel about the
pointer and pans on a drag; the arrows walk the lit tiles and Escape clears the selection.
Filters (researched, available, all) and a search dim what they leave out rather than
removing it, so the map keeps its shape. The filters are cumulative from narrow to broad:
`all` keeps the anonymous locked silhouettes, and a search never reveals a locked tile's label.

**Tile states.** A locked tile is the resource colour at about 24% opacity with no label, and
is neither selectable, clickable nor a focus target. An available tile is at about 66%, labelled
and interactive. A researched tile is at full opacity with a marker, and stays selectable to
inspect. Affordability is not a state: an available tile the settlement cannot pay for stays
available, and its action reads the deficit as a fact, `NEEDS 2 MATERIALS · 1 FOOD`, never a
route to cover it. A researched tile has no repeat action. Locked labels are hidden so that
progression and the silhouette of the board stay legible, not because the society lacks the
knowledge.

**Resource identity.** A pure tile's body is its resource colour toned toward neutral and a
hybrid's is the toned midpoint of its two. A pure tile has one inset closed rail in its
colour on all six edges; a hybrid has two, each resource owning the three contiguous edges
nearest its direction, so the pair partitions the six without overlap: 24 closed rails and 36
hybrids of two make 96 rail paths. Small material dots near a tile's lower edge show its
composition (the rule is in [`../src/README.md`](../src/README.md), *The research board*); they
do not replace the full cost in the detail pane. `HYBRID` in the detail and the tooltip is the
textual cue for the same fact. The six resource colours are equal in lightness, so bodies,
rails and dots stay distinct without harsh seams (`src/palette.zig`).

**The board's surface.** The foundation is one undivided neutral hex with no label, no rail
and no interaction: its accessible name is *Ring 0 foundation*, it is never a focus target,
hover target or action, and a camera drag may start from it. The board has no circular or
wedge backdrop, no stage-circle guides, no ring labels and no summary beneath it; the only
text outside the tiles is the six resource labels on the perimeter, on a neutral-cool charcoal
surface.

**Reading a tile.** Hovering a lit tile shows a tooltip with its name, ring, domain and state.
The detail pane shows the name, ring and era, pure or hybrid domain, state, effect, authored
cost against what is held, the deficit, and what it enables. It never offers BUILD: research
can open a recipe, and BUILD stays the construction surface. The camera has zoom-out, zoom-in,
percentage and reset controls; the scale is 100% by default and clamped to 75%–250%. A drag
pans once it passes a small movement threshold and suppresses the click that ends it, while a
press that did not move selects. Expanding or collapsing the rail never rebuilds or resets the
board.

A tile's ring is its stage and its sextant its specialization: a ring at distance *n* holds
exactly *6n* tiles, so the radius is the length of production, centre the gifts of nature and
the outer rings later stages. A tile on a seam between two wedges belongs to both trades,
which falls out of the grid rather than being authored.

**Say stages, not orders.** Menger numbers inward from consumption — first-order is the
loaf — so on a board with nature at the centre, "higher order outward" inverts him.
Böhm-Bawerk's stages run raw to finished, which is the direction drawn.

The board is the map and the place research is paid for; BUILD is the shop.

## Constraints that shape the work

Real limits. Their *fixes* are in [`roadmap.md`](roadmap.md); what they mean for a screen is
here.

- **A text leaf has exactly one fit** — free, wrapped to a width, a clipped or ellipsized
  cell of a fixed width, or vertical — chosen where it is created. A string past the text
  cap is refused whole and draws nothing rather than a cut tail (the cap is in
  [`../src/ui_client/README.md`](../src/ui_client/README.md)); copy that must exceed it is
  wrapped or split across nodes.
- **The font is monospace**, so a column's capacity is a character count: roughly 8px per
  character at body size. A cell of fixed width clips or ellipsizes; a free leaf grows.
- **An in-tree popup has no top layer.** A select's open list is painted under, and loses
  hits to, whatever follows it in the tree, so its options are reliable only where nothing
  follows them. Only separate roots (the tooltip, the modal) float.
- **The search shortcut ignores the focus trap.** With a dialog open, `/` still reaches the
  catalog's search field behind it.
- **Keyboard operation exists; screen-reader export does not.** Every control is reachable
  by Tab or a roving group, shows keyboard focus (a large element by lifting its label to
  accent, a small control by its outline), and states its condition by copy and shape as well
  as hue; the semantic tree is built but no platform exposes it. Focus shows only after
  keyboard input, as `:focus-visible` does; a click on clear space or Escape drops it, and
  Escape with nothing to dismiss opens the session menu.
- **Verification is by eye.** No synthetic input reaches the platform, so a screen is
  confirmed with a screenshot and, for a state that is hard to reach, a temporarily seeded
  world — never by a test that clicks.
