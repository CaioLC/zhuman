//! Implement Concrete Types for the Ui-Engine generic types

const std = @import("std");
const ui = @import("ui");
const sdl = @import("sdl3");
const theme = @import("./theme.zig");
/// What the context holds as `res`: the simulation's resource groups, the app's and the UI's.
pub const Resources = @import("../sim/res.zig").Resources;
const screens = @import("./screens.zig");
const verdict = @import("./verdict.zig");
const view = @import("./view.zig");
const semantics = @import("./semantics.zig");
const command = @import("./command.zig");
const editor = @import("./editor.zig");
const Id = @import("../sim/kernel/text.zig").Id;

/// The host color type, re-exposed here so the whole `ui_client` layer names one `Color`
/// (SDL's `pixels.Color`) — the engine carries it opaquely on `RenderData` and never
/// reads it. Defined in `ui_client/theme.zig` (the color leaf); aliased here for the layer.
pub const Color = theme.Color;

/// Context Binding
/// The registry of widget-state (render-state) types kept in the UI cache. One
/// `Pool(T)` is generated per declaration. This is where the generic `ui` engine
/// meets the concrete state types — see `README.md` in this folder.
pub const UiState = struct {
    /// Pure text-state data — one slot per text widget, sourced and blit by the `text`
    /// feature (`features/text.zig`). The `State` types live *here*, not with their
    /// feature: the pool registry `UiState` is scanned by `Ctx` to generate pools, and a
    /// feature module already imports `ctx_binding` for `UiCtx`/`Node` — so declaring the
    /// state in the feature and referencing it back here would be an import cycle. The
    /// feature exposes it as `pub const State = cb.UiState.TextState` for the contract.
    pub const TextState = struct {
        /// Longest cached string, in bytes. Sized to comfortably hold real UI strings —
        /// labels, values, a full `max_query_bytes = 128` search query rendered as text,
        /// and the game's short log/status copy — with headroom. A source past this is
        /// **refused as a whole** (see `update`), never a silently cut prefix, so the
        /// renderer never draws half a string or a severed UTF-8 codepoint. The wrap and cell
        /// fits are the mechanism for text that genuinely needs to be longer.
        pub const cap = 256;

        buf: [cap]u8,
        len: usize,
        /// The last `update` was refused because the source exceeded `cap` (or was not a
        /// codepoint-aligned prefix of a longer string — an impossible-to-render partial).
        /// The renderer treats a refused state as "no reliable text here" — it draws
        /// nothing rather than a cut string, matching the `semantics.OwnedText` policy and
        /// the editor's non-silent refusal. Cleared by the next accepted `update`.
        refused: bool,
        /// Point size to render this text at, in px. Set by the `text` feature's `attach`
        /// (default) and overridden by `style.apply` when a `font` fragment resolves — so
        /// the size travels from build to the feature's `draw`, which renders at it. The
        /// pool calls `init`, which seeds `px` at 0; `attach` (run every frame before `draw`)
        /// (re)sets this; a stray 0 would just clamp to the backend's 1px floor.
        px: f32,
        /// The leaf's measurement constraint, exactly one of six by construction (`El.text_fit`
        /// sets it; `style.apply` re-measures at it), widths in device px. POD: line spans and
        /// ellipsis prefixes are recomputed from it, never stored.
        ///   - `.free` (default) - the **single-line fast path**: one measured line, so dense
        ///     rows pay nothing for the wrap or cell machinery.
        ///   - `.wrap` - multiline at this width through the pure `features/wrap.zig` routine,
        ///     the same for measure and draw, so the box and the drawn lines agree.
        ///   - `.fill` - multiline at the width the layout solve resolves for the node: the
        ///     build measures one line (the width seed), and the solve's measurer
        ///     (`text.heightForWidth`) writes the solved width here and the wrapped height
        ///     onto the node, before any height is computed. Draw then wraps at that width.
        ///   - `.cell` - a single line in an allocated width (a stock token, a catalog name
        ///     column): `remeasure` writes `data_width = width`, never the glyph width, so a
        ///     widening label cannot shove its neighbours. `.clip` draws the whole string under
        ///     a clip scoped to the cell; `.ellipsis` draws the longest codepoint-aligned prefix
        ///     that fits `width - ellipsis_width` plus the ellipsis token. `0` is a legal
        ///     zero-width cell (draws nothing, reserves nothing).
        ///   - `.cell_fill` - a `.cell` at the width the layout solve gives the node: the box
        ///     reserves no width (`data_width = 0`), the solve's measurer records the solved
        ///     width here, and draw clips or elides at it.
        ///   - `.vertical` - one line rotated 90 degrees counter-clockwise at blit (the
        ///     collapsed rail label reads bottom-to-top); `remeasure` swaps the box axes, so
        ///     layout, focus outline and hit geometry match the rotated pixels. Rotation is a
        ///     final-blit transform, so it reuses the upright texture.
        fit: Fit = .free,
        /// **Device-px letter-spacing** added between glyph clusters when rendering and
        /// measuring this text. `0` (the default) is the **untracked fast path**:
        /// measure uses one `getStringSize` and draw uses one rasterized span, so
        /// untracked text (and dense rows) pay nothing. A non-zero value (set by
        /// `style.apply` from a role's `tracking_em` resolved through the frame `scale` at
        /// `st.px`, via `type.deviceTracking`) makes both `remeasure` and `draw` run the *same*
        /// per-cluster advance routine — the measured width and the drawn glyph positions add
        /// the identical integer `dx` between the identical clusters, so box and render agree
        /// exactly for single-line, wrapped, clip, and ellipsis paths. Already an **integer**
        /// device px (rounded at resolve time) so it stays crisp. POD like `fit` in *shape*,
        /// but the state as a whole is **not POD**
        /// (see `tex`/`cache_key` below): it owns a GPU texture and declares `deinit`.
        /// This is the render-affecting attribute the texture cache keys on.
        tracking: f32 = 0,

        /// **Cached composite texture.** The uploaded, white-rasterized **composite**
        /// for whatever variant this node draws — single-line (tracked or not), wrapped,
        /// `.clip`, or `.ellipsis`, including the tracked combinations — tinted at blit via
        /// `setColorMod`/`setAlphaMod` (so color is not a cache dimension — a hover/focus
        /// recolor reuses this texture). One composite per `TextState`, generated atomically on
        /// a cache miss (`features/text.zig`'s `renderComposite`) and blitted on every hit, so
        /// no variant re-rasterizes per frame. `null` = nothing
        /// cached yet (or a refused/empty string, or a just-abandoned post-reset handle). This
        /// makes `TextState` a **resource-owning** state exactly like `SvgState`: the pool's
        /// eviction hook (`cache.zig`) calls `deinit` on prune (scrolled-away / filtered-out
        /// node) and once more at pool teardown, freeing the texture **exactly once** per live
        /// occupant. The handle is a thin `sdl.render.Texture` (a `*SDL_Texture`), so it is
        /// memcpy-safe and survives pool growth/relocation by value — the same relocation the
        /// handles-not-pointers `Pool` contract already proves for `SvgState`. Never hold this
        /// across a pool `acquire`; deref through the pool each frame.
        tex: ?sdl.render.Texture = null,
        /// The `text_cache.Key` (all render-affecting inputs) that produced `tex`, or `null`
        /// when nothing is cached. `draw` compares the wanted key to this: equal ⇒ reuse;
        /// differ ⇒ free-or-abandon `tex` and re-rasterize (see `text_cache.decide`). Stored
        /// alongside the texture exactly like `SvgState.src_key`, generalized to the full key.
        cache_key: ?@import("features/text_cache.zig").Key = null,

        /// The `.fill` measure memo: the last `text.heightForWidth` result and the inputs it
        /// depends on (content, px, tracking, quantized width). A repeat measure with equal
        /// inputs returns the stored metrics without touching the font, so a still frame
        /// costs a content hash per `.fill` leaf. `null` until the first measure.
        fill_memo: ?FillMemo = null,

        pub const FillMemo = struct {
            content_hash: u64,
            px_bits: u32,
            tracking_bits: u32,
            width: f32,
            height: f32,
            baseline: f32,

            /// The memo key for these inputs (the result fields are left 0).
            pub fn keyOf(content: []const u8, px: f32, tracking: f32, width: f32) FillMemo {
                return .{
                    .content_hash = std.hash.Wyhash.hash(0, content),
                    .px_bits = @bitCast(px),
                    .tracking_bits = @bitCast(tracking),
                    .width = width,
                    .height = 0,
                    .baseline = 0,
                };
            }

            /// Whether `self` was measured from the same inputs as `key`.
            pub fn matches(self: FillMemo, key: FillMemo) bool {
                return self.content_hash == key.content_hash and self.px_bits == key.px_bits and
                    self.tracking_bits == key.tracking_bits and self.width == key.width;
            }
        };

        /// Single-line overflow modes, derived from `fit` (`Fit.overflow`) for the texture cache
        /// key and the draw branch. `.visible` is every fit but a cell. Declared here (not with
        /// the feature) for the same import-cycle reason as `TextState` itself.
        pub const Overflow = enum { visible, clip, ellipsis };

        /// The only axis-aligned text orientations the product uses. A bounded enum
        /// keeps measurement exact (90° is a width/height swap) instead of exposing arbitrary
        /// angles whose non-axis-aligned hit bounds would require a broader geometry policy.
        pub const Orientation = enum { horizontal, counter_clockwise_90 };

        /// See the `fit` field. Widths are device px.
        pub const Fit = union(enum) {
            free,
            wrap: f32,
            /// Wrap at the width the layout solve gives the node (`El.text_fit(.., .fill)`):
            /// the last solved content width in whole device px, written by
            /// `text.heightForWidth` at the solve's phase boundary. 0 until measured; while 0,
            /// `remeasure` measures one line, which seeds `data_width`. `remeasure` measures one
            /// line for every `.fill` value — the wrapped height is the measurer's to write.
            fill: f32,
            cell: Cell,
            /// A single-line cell at the width the layout solve gives the node
            /// (`El.text_fit(.., .{ .cell_fill = mode })`). The box reserves no width of its own
            /// (`remeasure` writes `data_width = 0`, CSS `min-width: 0`), so the cell takes what
            /// layout gives it and never pushes a sibling or inflates a `fit_children` parent.
            /// `width` is the solved content width in whole device px, recorded by the solve's
            /// measurer (`text.heightForWidth`) at the phase boundary; 0 until measured, or when
            /// the solved width is under one px (draws nothing). Draw and the cache key elide or
            /// clip at it exactly like `.cell`.
            cell_fill: Cell,
            vertical,

            pub const Cell = struct { mode: CellMode, width: f32 };
            pub const CellMode = enum { clip, ellipsis };

            /// The wrap width, or 0 for a single-line fit. A measured `.fill` reports its
            /// solved width, so draw, `planVariant` and the cache key wrap exactly where the
            /// layout measured.
            pub fn wrapWidth(self: Fit) f32 {
                return switch (self) {
                    .wrap, .fill => |w| w,
                    else => 0,
                };
            }
            /// The cell discipline; `.visible` for every fit but a cell (`.cell`, `.cell_fill`).
            pub fn overflow(self: Fit) Overflow {
                return switch (self) {
                    .cell, .cell_fill => |c| switch (c.mode) {
                        .clip => .clip,
                        .ellipsis => .ellipsis,
                    },
                    else => .visible,
                };
            }
            /// The cell width draw and the cache key elide/clip at: the allocated width of a
            /// `.cell`, the last solved width of a `.cell_fill`, 0 for every other fit.
            pub fn cellWidth(self: Fit) f32 {
                return switch (self) {
                    .cell, .cell_fill => |c| c.width,
                    else => 0,
                };
            }
            pub fn orientation(self: Fit) Orientation {
                return if (self == .vertical) .counter_clockwise_90 else .horizontal;
            }
        };

        pub fn init() TextState {
            return .{ .buf = undefined, .len = 0, .refused = false, .px = 0 };
        }

        /// Release the cached GPU texture — the pool eviction hook. Called by
        /// `Pool.evict` on prune (node disappeared) and once more at pool teardown for a live
        /// slot; `initialValue` re-inits a reused hole so a freed slot never double-frees or
        /// inherits a stale handle. Frees **exactly once** per occupant (the proven pattern,
        /// tested for `SvgState` and, SDL-free, for the fake-backed slot in `text_cache.zig`).
        /// Convention (see `cache.zig`): teardown order frees the ui pools **before** the
        /// renderer (`main.zig`'s `App.deinit`), so this always runs while the renderer is
        /// still alive — a normal free, never a post-reset abandon.
        pub fn deinit(self: *TextState) void {
            if (self.tex) |t| t.deinit();
            self.tex = null;
            self.cache_key = null;
        }

        /// Drop the cached texture **without** freeing it (renderer-reset path). Used
        /// only when a true render-device reset has already invalidated the underlying GPU
        /// texture: calling `deinit` on it would double-free an object SDL already destroyed,
        /// so the handle is **abandoned** instead. The ordinary content/px/tracking
        /// invalidation frees (renderer alive); any renderer-generation mismatch abandons,
        /// even when content or another key field changed during the reset frame — the
        /// decision lives in `text_cache.decide`, this is just the effect.
        pub fn abandonTexture(self: *TextState) void {
            self.tex = null;
            self.cache_key = null;
        }

        /// Copy `t` into the persistent buffer **in full**, or refuse it **as a whole** if
        /// it would not fit `cap`. Returns whether it was accepted. On refusal the buffer
        /// is cleared (`len = 0`) and `refused` is set, so a reader/renderer never observes
        /// a truncated or mid-codepoint prefix — the same non-silent contract as
        /// `semantics.OwnedText.set` and the editor's whole-edit refusal. An empty slice
        /// clears the field (accepted). The content buffer stays **inline/allocator-free**
        /// (owned by value, safe under pool relocation); the cached texture is the
        /// state's only heap/GPU resource and is released by `deinit`, so the pool contract
        /// (init on fresh/reused slots, eviction frees the texture exactly once) holds.
        pub fn update(self: *TextState, t: []const u8) bool {
            if (t.len > cap) {
                self.len = 0;
                self.refused = true;
                return false;
            }
            @memcpy(self.buf[0..t.len], t);
            self.len = t.len;
            self.refused = false;
            return true;
        }

        /// The current text, reconstructed from `buf` + `len` at the call site. Returns
        /// `null` (renders nothing) when empty **or when the last `update` was refused** —
        /// a refused string is never partially rendered. Never store the result across a
        /// pool `acquire` — the slot may move; call this again instead.
        pub fn text(self: *const TextState) ?[]const u8 {
            if (self.refused or self.len == 0) return null;
            return self.buf[0..self.len];
        }
    };
    /// A scroll container's persisted offset and active thumb-drag anchors, keyed by its
    /// own `node.key`. The offset survives frame-arena reset; drag ownership remains in
    /// generic `Ctx` capture and these fields only preserve host scroll math.
    pub const ScrollState = struct {
        offset: f32 = 0,
        dragging: bool = false,
        drag_origin_y: f32 = 0,
        drag_origin_offset: f32 = 0,
        drag_pointer_kind: @import("../sim/kernel/input.zig").PointerKind = .unknown,
        drag_pointer_id: ?u64 = null,
        drag_owner_key: ?u64 = null,
        /// The focused key the view last brought into view, so a newly focused child is
        /// revealed once and the player can still scroll away from it.
        revealed: ?u64 = null,

        pub fn clearDrag(self: *ScrollState) void {
            self.dragging = false;
            self.drag_origin_y = 0;
            self.drag_origin_offset = 0;
            self.drag_pointer_kind = .unknown;
            self.drag_pointer_id = null;
            self.drag_owner_key = null;
        }
    };
    /// A tab strip's persisted selection (an index into its labels), keyed by the strip's
    /// own `node.key` — the `ScrollState` pattern for content that switches. Tab 0 is the
    /// semantic and bitwise-zero default, so this state uses the zeroable fallback.
    pub const TabsState = struct { active: usize = 0 };
    /// A multi-step panel's position in its sequence, keyed by the panel's own
    /// `node.key` — the `TabsState` pattern for content that advances rather than
    /// switches: the caller reads `step`, builds that step, and bumps it on a click.
    /// Step 0 is the semantic and bitwise-zero default.
    pub const StepState = struct { step: usize = 0 };
    /// A collapsible rail's expanded/collapsed memory, keyed by the rail's own
    /// `node.key`. `false` (expanded) is the semantic and bitwise-zero default. Distinct
    /// rails carry distinct keys, so the ACTIONS and BUILD rails keep *separate* collapse
    /// memories for free; the STRUCTURE rail is forced collapsed on every entry by the
    /// template overwriting this each frame, which leaves the other keys' values untouched.
    pub const RailState = struct { collapsed: bool = false };
    /// A modal shell's open-edge memory, pooled on its root: `seen` marks frames after the first,
    /// `opener` the key focused when it opened (restored on close). Pruned with the dialog, and
    /// reset by the closing frame so an immediate reopen is a fresh open.
    pub const ModalState = struct { seen: bool = false, opener: ?u64 = null };
    /// A disclosure control's expanded/collapsed memory, keyed by the control's own
    /// `node.key`. `false` (collapsed — details hidden, summary showing) is the semantic and
    /// bitwise-zero default. The whole summary row owns the toggle (the button contract);
    /// the details subtree is built only while `expanded`, so a collapsed disclosure has no
    /// details nodes and nothing in them is focusable.
    pub const DisclosureState = struct { expanded: bool = false };
    /// A stock token's last read state (hovered or focused), keyed by the token, and how open
    /// its read overlay stood when that state last changed (0 closed, 1 open), so a change
    /// eases from where the overlay stands.
    pub const RevealState = struct { shown: bool = false, from: f32 = 0 };
    /// A catalog controls bar's persisted state: `sort` is the chosen sort-kind index,
    /// `dir` the direction (`none` disables/resets ordering), `sort_open` whether the disclosed
    /// sort row is showing, `kind` a catalog's kind filter, an index the caller interprets (0 is
    /// every kind), `hidden` a catalog's hidden entries by name (`Hidden`), and `show_hidden`
    /// whether the catalog lists its hidden entries instead of the rest. It lives where the
    /// caller keeps it — on an always-built owner (BUILD's
    /// is on the Act I surface) or the bar's own node — and distinct ids keep ACTIONS and BUILD
    /// **independent**. The query *text* is the search field's `TextInputState`, likewise on the
    /// owner the caller names or the field's own node. Bitwise zero is the semantic default:
    /// nothing hidden, the full list.
    pub const CatalogState = struct {
        pub const Direction = enum { none, ascending, descending };
        sort: usize = 0,
        dir: Direction = .none,
        sort_open: bool = false,
        kind: u8 = 0,
        show_hidden: bool = false,
        hidden: Hidden = .empty,

        /// A catalog's hidden entries, each by the name the caller keys it by (a recipe's id, a
        /// building's tag as written), so an entry stays hidden through a re-sort, a filter and a
        /// roster reload. Held inline: past `capacity` names, or for a name longer than an `Id`,
        /// a hide is refused and the entry stays shown. Bitwise zero is empty.
        pub const Hidden = struct {
            pub const capacity = 64;

            names: [capacity]Id = @splat(.{}),
            len: u8 = 0,

            pub const empty: Hidden = .{};

            /// How many names it holds.
            pub fn count(self: *const Hidden) usize {
                return self.len;
            }

            /// Whether it holds `name`.
            pub fn isSet(self: *const Hidden, name: []const u8) bool {
                return self.find(name) != null;
            }

            /// Add `name`; one it holds already, or one it cannot hold, leaves it as it was.
            pub fn set(self: *Hidden, name: []const u8) void {
                if (self.find(name) != null or self.len == capacity) return;
                self.names[self.len] = Id.of(name) orelse return;
                self.len += 1;
            }

            /// Drop `name`, when it holds it.
            pub fn unset(self: *Hidden, name: []const u8) void {
                const i = self.find(name) orelse return;
                self.len -= 1;
                self.names[i] = self.names[self.len];
                self.names[self.len] = .{};
            }

            /// Drop `name` when it holds it, else add it.
            pub fn toggle(self: *Hidden, name: []const u8) void {
                if (self.isSet(name)) self.unset(name) else self.set(name);
            }

            fn find(self: *const Hidden, name: []const u8) ?usize {
                for (self.names[0..self.len], 0..) |*id, i| if (id.is(name)) return i;
                return null;
            }
        };
    };
    /// The recipe dialog's state, on the page's always-built owner: whether it is open and the
    /// generator, by its building's tag number (`@intFromEnum` of its `ecs.Tag`), it chooses a
    /// recipe for. Bitwise zero is closed.
    pub const RecipeState = struct {
        open: bool = false,
        bi: u16 = 0,
    };
    /// The MARKET view's state, on the view's always-built owner so it survives a tab switch:
    /// the page of its inventory.
    pub const MarketState = struct {
        page: u32 = 0,
    };
    /// Which view a page showed last frame, so a focus view collapses the Status rail on entry
    /// only and the player may open it again while there.
    pub const ViewMemory = struct {
        last: ?usize = null,
    };
    /// One key's functional transition (`tween.zig`): the rail's collapse, the workspace's gap,
    /// the stock token's read overlay. Advanced where it is read, pruned with its node.
    pub const TweenState = @import("./tween.zig").State;
    /// What the open session menu shows, on the dialog's root.
    pub const MenuState = screens.MenuState;
    /// The title screen's sub-screen and attract clock, on the title's root.
    pub const TitleState = screens.TitleState;
    /// A scene's clock, on the scene's root.
    pub const SceneState = screens.SceneState;
    /// The **range slider value math** — pure, stateless, no UI. The slider control
    /// owns *no domain math* ("no eating math"): it only produces a value in `[min, max]`
    /// snapped to `step`; the caller maps that to a rate. Both the pointer drag and the
    /// keyboard deltas resolve through these, so a drag and an arrow land on the same grid.
    pub const SliderModel = struct {
        min: f32,
        max: f32,
        step: f32,

        /// Clamp `v` to `[min, max]` and snap to the nearest `step` from `min` (a
        /// non-positive step means continuous — clamp only). The one place a value is made legal.
        pub fn snap(self: SliderModel, v: f32) f32 {
            const c = std.math.clamp(v, self.min, self.max);
            if (self.step <= 0) return c;
            const steps = @round((c - self.min) / self.step);
            return std.math.clamp(self.min + steps * self.step, self.min, self.max);
        }
        /// The value for a track fraction `f` in `[0,1]` (a pointer position along the track),
        /// snapped. `f=0` → min, `f=1` → max.
        pub fn fromFraction(self: SliderModel, f: f32) f32 {
            return self.snap(self.min + std.math.clamp(f, 0, 1) * (self.max - self.min));
        }
        /// The `[0,1]` track fraction for a value (for placing the thumb / filling the track).
        pub fn toFraction(self: SliderModel, v: f32) f32 {
            if (self.max <= self.min) return 0;
            return std.math.clamp((v - self.min) / (self.max - self.min), 0, 1);
        }
        /// Keyboard nudge: arrows ±one step, PageUp/Down ±a coarse step (10× or a tenth of the
        /// range, whichever is larger), Home/End jump to the ends. Returns the snapped result.
        pub const Key = enum { left, right, up, down, page_up, page_down, home, end };
        pub fn nudge(self: SliderModel, v: f32, key: Key) f32 {
            const one = if (self.step > 0) self.step else (self.max - self.min) / 100.0;
            const page = @max(one * 10, (self.max - self.min) / 10.0);
            return switch (key) {
                .right, .up => self.snap(v + one),
                .left, .down => self.snap(v - one),
                .page_up => self.snap(v + page),
                .page_down => self.snap(v - page),
                .home => self.min,
                .end => self.max,
            };
        }
    };

    /// A range slider's pointer-drag state, keyed by the slider's own `node.key`:
    /// whether the thumb currently owns capture, and the captured pointer's identity so an
    /// unrelated pointer cannot steal the drag. The value itself is **not** stored here — the
    /// caller owns it (the control owns no domain math); this is only the transient capture.
    pub const SliderState = struct {
        dragging: bool = false,
        pointer_kind: @import("../sim/kernel/input.zig").PointerKind = .unknown,
        pointer_id: ?u64 = null,
    };
    /// The BUILD list's sort and filter, keyed on a node that is built **every** frame —
    /// the tab strip's container, not the list itself, which only exists while its tab is
    /// active and would have its slot pruned on every visit to the other one.
    ///
    /// `init` returns the declared semantic defaults, so enum declaration order can
    /// change without silently changing what the player sees on a fresh run.
    /// A `text_input`'s persisted, authoritative editing model. This is the
    /// full host editor — buffer plus caret/anchor selection, UTF-8 and single-line
    /// validation, an explicit `max_query_bytes`, and non-silent refusal — defined in
    /// `ui_client/editor.zig` so the generic engine stays unaware of editor semantics.
    /// The widget acquires it via `node.state(ctx, UiState.TextInputState)` each frame and
    /// reads caret/selection to render; `main.zig` routes SDL text/clipboard/command
    /// events into its methods against whichever stable key `UiCtx.focusedKey()` returns.
    /// See `text_input`.
    pub const TextInputState = editor.LineEditor;
    /// The `svg` feature's cached rasterization (see `ui_client/features/svg.zig`): the
    /// texture SDL_image produced for the current source+size, plus the `src_key` hash
    /// that produced it — so the feature's `attach` re-rasterizes only when the source
    /// or target size changes. Unlike the POD states above, this **owns a GPU resource**,
    /// so it declares `deinit`: the pool's eviction hook (`cache.zig`) frees the texture
    /// when the node disappears or the app tears down. Without it, the texture would leak
    /// every time a scrolled-away / closed SVG node's slot is pruned. `src_key == 0` means
    /// "nothing rasterized yet"; `SvgState` intentionally uses the zeroable fallback.
    pub const SvgState = struct {
        src_key: u64 = 0,
        tex: ?sdl.render.Texture = null,
        pub fn deinit(self: *SvgState) void {
            if (self.tex) |t| t.deinit();
            self.tex = null;
        }
    };

    /// An indexed triangle **mesh** for the `geometry` feature: the vertices and
    /// `u16` indices produced by `features/geometry_tess.zig` (a convex-polygon fan, a thick
    /// polyline with miter joins/caps). This is the *variable-length* kind of
    /// state — a mesh has a variable vertex/index count that does not fit in a `RenderData`
    /// payload — and it follows the same POD, fixed-capacity contract: inline buffers owned by
    /// value, **no allocator and no `deinit`**, so the pool's init-on-fresh/reuse and
    /// eviction-reclaims-the-slot guarantees hold with nothing to free (the mesh is CPU-side
    /// vertex data uploaded per frame by `renderGeometry`, not a retained GPU texture). A mesh
    /// too large for the capacity is **refused as a whole** by the tessellator's `Mesh`
    /// builder (it latches overflow and emits no partial triangle), so an over-budget shape
    /// draws nothing rather than a torn mesh — the whole-refusal policy shared with
    /// `TextState`. Positions are node-local unit-square coords (see `Vert`); the
    /// feature maps them to device px at draw. Uses the zeroable fallback, so an unset mesh has
    /// `vlen == 0` and draws nothing.
    pub const GeometryState = struct {
        /// Vertex/index capacities. Sized for the shapes this draws — a hex body (6),
        /// its rails (a closed 6-edge polyline ≈ 24 verts), a distribution curve, a slider
        /// diamond — with headroom, while staying POD. A shape needing more wants its own node.
        pub const vcap = 256;
        pub const icap = 512;
        verts: [vcap]Vert = undefined,
        vlen: usize = 0,
        idx: [icap]u16 = undefined,
        ilen: usize = 0,

        /// Copy a tessellated mesh (from `geometry_tess.Mesh`) into this state. Positions and
        /// colors are stored as-is (unit-square local coords + per-vertex `Color`); on
        /// capacity overflow it stores nothing (`vlen = ilen = 0`) — whole-refusal, so `draw`
        /// paints nothing rather than a partial mesh.
        pub fn set(self: *GeometryState, vs: []const Vert, is: []const u16) void {
            if (vs.len > vcap or is.len > icap) {
                self.vlen = 0;
                self.ilen = 0;
                return;
            }
            @memcpy(self.verts[0..vs.len], vs);
            @memcpy(self.idx[0..is.len], is);
            self.vlen = vs.len;
            self.ilen = is.len;
        }

        /// The stored vertices. Never hold the slice across a pool `acquire` — the slot may
        /// move; call this again instead.
        pub fn vertices(self: *const GeometryState) []const Vert {
            return self.verts[0..self.vlen];
        }
        /// The stored indices (length is a multiple of 3).
        pub fn indices(self: *const GeometryState) []const u16 {
            return self.idx[0..self.ilen];
        }
    };

    /// The `glyph_grid` feature's state: the grid of cells a scene composed this frame, the
    /// palette its inks index, and one white texture a distinct glyph, tinted at blit. The
    /// cells and palette are inline POD, copied in at attach. The textures are **GPU
    /// resources**, so this declares `deinit` and the pool's eviction hook frees them when
    /// the node disappears, as it does `SvgState`'s raster. They belong to one device size
    /// one rasterizer and one renderer generation (`tex_px`, `tex_smooth`,
    /// `tex_generation`); the feature's `draw` frees them on a new size or TEXT setting and
    /// abandons them after a renderer reset.
    pub const GlyphGridState = struct {
        pub const Cells = @import("./features/glyph_cells.zig").Cells;
        /// Inks a palette holds, ink 0 included (it is the empty cell and is never drawn).
        pub const palette_cap = 16;
        /// Distinct glyphs one grid may show. A glyph past this draws nothing.
        pub const glyph_cap = 128;

        pub const Glyph = struct {
            cp: u16 = 0,
            /// Null when the glyph would not rasterize; the slot is kept so it is not retried.
            tex: ?sdl.render.Texture = null,
            w: f32 = 0,
            h: f32 = 0,
        };

        cells: Cells = .{},
        palette: [palette_cap]Color = undefined,
        palette_len: u8 = 0,
        /// The device font size, and the cell it gives: the advance wide, the line tall.
        px: f32 = 0,
        cell_w: f32 = 0,
        cell_h: f32 = 0,

        glyphs: [glyph_cap]Glyph = undefined,
        glyph_len: usize = 0,
        tex_px: f32 = 0,
        tex_smooth: bool = false,
        tex_generation: u32 = 0,

        /// Free every glyph texture (renderer alive): the eviction hook, and a size change.
        pub fn deinit(self: *GlyphGridState) void {
            for (self.glyphs[0..self.glyph_len]) |g| if (g.tex) |t| t.deinit();
            self.glyph_len = 0;
        }

        /// Drop the glyph textures **without** freeing them: a renderer reset has already
        /// destroyed them, so a free would be a double free (`TextState.abandonTexture`).
        pub fn abandonGlyphs(self: *GlyphGridState) void {
            self.glyph_len = 0;
        }
    };
};

/// The `glyph_grid` feature's payload. The cells, the palette and the glyph textures are
/// all in `GlyphGridState`; present ⟹ draw the node's pooled grid.
pub const GlyphGrid = struct {};

/// One mesh vertex for the `geometry` feature: a node-local unit-square position plus its
/// own `Color`. Per-vertex color is what lets one mesh carry a flat fill (all equal), a
/// gradient/mixed fill (unequal — the gradient seam), or a multi-hue rail. The device-px
/// mapping and the `Color`→SDL `FColor` conversion happen in `features/geometry.zig` at draw.
pub const Vert = struct { p: Point, color: Color };

/// A point in a node's own box, in the unit square: (0,0) is its top-left corner and
/// (1,1) its bottom-right. Relative rather than pixel so a polyline survives a resize
/// and a zoom without the caller recomputing it. See `features/geometry.zig`.
pub const Point = struct { x: f32, y: f32 };

/// The `geometry` feature's payload: the per-mesh draw parameters that are *not*
/// the variable-length vertices (those live in `GeometryState`). It is a single
/// `opacity` multiplier applied to every vertex's
/// alpha at draw — a cheap mesh-wide fade that is the natural hook for per-node dimming
/// without recomputing each vertex color. Present ⟹ draw the node's pooled mesh.
pub const Geometry = struct { opacity: f32 = 1 };

/// Host-defined interaction vocabulary (policy — the engine stores it opaquely,
/// keyed by widget key). Pointer-derived fields are transient and republished from
/// input/capture every frame. Semantic fields persist through the event stage, but a
/// control must publish all of them from its authoritative widget/domain owner each
/// build with `publishControlState`; none is an unowned toggle.
pub const Interaction = packed struct {
    hovering: bool = false,
    pressed: bool = false,
    held: bool = false,
    released: bool = false,
    wheel: bool = false,
    clicked: bool = false,
    dragging: bool = false,
    captured: bool = false,
    dismissed: bool = false,

    // Keyboard range-control commands routed by the host to the focused registered slider.
    // Transient like pointer edges: a template consumes them during this frame's build, then
    // `beginFrame` clears them before the next event stage.
    decrement: bool = false,
    increment: bool = false,
    page_decrement: bool = false,
    page_increment: bool = false,
    minimum: bool = false,
    maximum: bool = false,
    // Arrow keys routed to the focused grid owner (`Registry.registerGrid`).
    nav_left: bool = false,
    nav_right: bool = false,
    nav_up: bool = false,
    nav_down: bool = false,
    // Scroll keys routed to the focused key and bubbled to its scroll viewport (or the
    // focused viewport itself): Up/Down a line, Page Up/Down a viewport, Home/End the ends.
    scroll_up: bool = false,
    scroll_down: bool = false,
    scroll_page_up: bool = false,
    scroll_page_down: bool = false,
    scroll_top: bool = false,
    scroll_bottom: bool = false,

    disabled: bool = false,
    focused: bool = false,
    focus_visible: bool = false,
    selected: bool = false,
    checked: bool = false,

    /// The **hot** predicate: the control is engaged by the pointer (hovered, or held by a
    /// press that began on it, even if the pointer has since dragged off) or by the keyboard
    /// (focus-visible). The one lift condition the `.hot` state rule (`style.When.hot`) and the
    /// templates share, matching the prototype's `:hover, :focus-visible` rules plus the press
    /// latch. Reads `focus_visible`, the CSS state the lift mirrors; `control` publishes it
    /// equal to `focused`, so on a control the two are interchangeable.
    pub fn hot(self: @This()) bool {
        return self.held or self.hovering or self.focus_visible;
    }

    /// `hot` without the press latch: hovered or focus-visible only, the literal prototype
    /// `:hover, :focus-visible` lift. It differs from `hot` exactly while a press that began
    /// on the control is dragged off it (`held` without `hovering`) on an unfocused control;
    /// sites that do not light for that gesture use this form.
    pub fn hover_focus(self: @This()) bool {
        return self.hovering or self.focus_visible;
    }

    pub const transient = [_][]const u8{
        "hovering",
        "pressed",
        "held",
        "released",
        "wheel",
        "clicked",
        "dragging",
        "captured",
        "dismissed",
        "decrement",
        "increment",
        "page_decrement",
        "page_increment",
        "minimum",
        "maximum",
        "nav_left",
        "nav_right",
        "nav_up",
        "nav_down",
        "scroll_up",
        "scroll_down",
        "scroll_page_up",
        "scroll_page_down",
        "scroll_top",
        "scroll_bottom",
    };
};

pub const ControlState = struct {
    disabled: bool = false,
    focused: bool = false,
    focus_visible: bool = false,
    selected: bool = false,
    checked: bool = false,
};

/// Publish every semantic visual state, including false, from the control's actual
/// owner. These values survive into the next event stage but never self-toggle/latch.
pub fn publishControlState(ctx: *UiCtx, key: u64, state: ControlState) void {
    ctx.setFlag(key, .disabled, state.disabled);
    ctx.setFlag(key, .focused, state.focused);
    ctx.setFlag(key, .focus_visible, state.focus_visible);
    ctx.setFlag(key, .selected, state.selected);
    ctx.setFlag(key, .checked, state.checked);
}

/// The binding's own state, held by value in the context as `ctx.inner`: what the UI works
/// with that is neither injected from outside (`Resources`) nor one node's (`UiState`). It lives
/// and dies with the context, and every field has a default.
pub const InnerState = struct {
    /// The roles every widget paints from. `build_ui` installs the game's palette over the
    /// foundation's neutral defaults.
    theme: theme.Theme = .{},
    /// The role each verdict paints with (`verdict.zig`). The foundation's table is the
    /// default; a game replaces it the way it replaces `theme`.
    verdicts: verdict.Roles = .{},
    /// This frame's view metrics: the logical viewport, the drawable and DPI scale
    /// (`dpi_scale`, the one logical→device factor every font size and authored dimension is
    /// multiplied by), the centered terminal rect and the responsive width class. Computed once
    /// per frame in `build_ui`'s prologue from the window's size and pixel density against the
    /// `900×820` reference; the reference metrics until then.
    metrics: view.ViewMetrics = .{},
    /// The accessibility model: the double-buffered semantic snapshot the build publishes
    /// in paint order and the accessibility bridge reads after end-frame.
    semantics: semantics.SemanticRegistry = .{},
    /// The command owners the build registers (Escape, a range, a grid), which the next
    /// frame's event stage dispatches keyboard commands to. Begun and published by the frame
    /// driver, like `semantics`.
    commands: command.Registry = .{},
    /// What decides which screen is built (`screens.zig`): the route, the fade, the curtain
    /// and the session menu over the run.
    session: screens.Session = .{},
};

/// Concrete UI context type, bound here where `ui`, `res` and `inner` meet.
pub const UiCtx = ui.Ctx(UiState, Interaction, Resources, InnerState);

/// The `T` state pooled on `key`, acquired for this frame: `Node.state` for a key whose node
/// is not built yet, or that no node has. The slot is kept while something acquires it every
/// frame. Do not hold the pointer across another acquire of a `T`.
pub fn stateAt(ctx: *UiCtx, key: u64, comptime T: type) *T {
    return ctx.pool(T).get(ctx.cache(key, T));
}

/// The `T` state on the root named `id`, the same slot `root.state(T)` reaches once the root is
/// built: a root's key is its id's alone (`ui.key(0, id)`). A page reads it before it builds the
/// root, and a rig seeds or reads it between frames.
pub fn rootState(ctx: *UiCtx, id: []const u8, comptime T: type) *T {
    return stateAt(ctx, ui.key(0, id), T);
}

/// Node Binding
pub const icon_cell = 512.0;
pub const Sprite = struct {
    texture: sdl.render.Texture,
    src: ?sdl.rect.FRect = null,
};
/// A stroked border for the `outline` feature. `width` is the bar thickness in px (drawn
/// *inward*, so it never grows the node's box); `style` picks solid / dashed / dotted. The
/// whole feature payload, so a caller can vary thickness and pattern per node — see
/// `features/outline.zig` for how each `style` rasterizes. Defaults (`width = 1`, `.solid`)
/// give a 1px solid border.
pub const LineStyle = enum { solid, dashed, dotted };
pub const Outline = struct {
    color: Color,
    width: f32 = 1,
    style: LineStyle = .solid,
};

/// Name one cell of the shared icon sheet by grid (col, row). The single place that
/// knows the sheet lives on `res.icons` and how big a cell is — callers reference a
/// cell, not a texture+rect, so the spritesheet isn't threaded through every icon.
pub fn icon_sprite(res: *Resources, col: f32, row: f32) Sprite {
    return .{
        .texture = res.icons,
        .src = .{ .x = col * icon_cell, .y = row * icon_cell, .w = icon_cell, .h = icon_cell },
    };
}

/// Host-defined render descriptor carried on every node (policy — core stores it
/// opaquely, never reads it). One field per **paint feature** (`ui_client/features/`):
/// each is an *optional payload* — present ⟹ draw that aspect, and the value is the
/// payload the feature's `draw` needs (a `Color` to paint in, a `Sprite` to blit).
/// Composable: a node can set several at once. Hand-written (not generated), but kept
/// honest by `features.assertFeature`, which fails to compile if a listed feature's
/// `name`/`Payload` doesn't match a field here. Field *order* is irrelevant — the draw
/// z-order is the feature `list`'s order, not this struct's. Add a feature: add its
/// module to `features/`, list it, and add the matching field here — no engine change.
///
/// Overflow/clip is **not** here: it is `Layout.overflow` (it's geometry read by
/// the render walk *and* hit-testing, not a paint aspect). See `src/ui/features/layout.zig`.
pub const RenderData = struct {
    text: ?Color = null, // cached glyphs (in node.state(TextState)), blit in this color
    fill: ?Color = null, // solid rect spanning the node's resolved box, in this color
    outline: ?Outline = null, // stroked border (color + width + solid/dashed/dotted), drawn inward
    img: ?Sprite = null, // textured draw (texture + optional sheet cell), blit over the node's box
    svg: ?Color = null, // cached SVG raster (in node.state(SvgState)), tinted this color
    geometry: ?Geometry = null, // indexed triangle mesh in node.state(GeometryState), per-vertex color
    glyph_grid: ?GlyphGrid = null, // a grid of monospace cells in node.state(GlyphGridState), one glyph and ink each

    /// **Per-node visual opacity**, 0..1, default fully opaque. *Not* a paint
    /// feature — it is a render-walk modulation: `draw_tree` multiplies a node's opacity into
    /// the opacity it inherits from ancestors and folds the product into every feature's paint
    /// alpha, so a whole subtree dims (a filtered board tile, a disabled control) without
    /// recomputing each child's color. Purely visual: hit-testing (`mark`/interaction) never
    /// reads it, so opacity never changes clickability — state logic decides that separately.
    opacity: f32 = 1,

    /// The keyboard focus ring (the prototype's `outline-offset: 3px` ring). Not a
    /// paint feature: `control` sets it on the focused control and the render walk strokes it
    /// after the node's subtree, outside the box, under the ancestors' clip (inset when that
    /// clip would cut it).
    focus_ring: bool = false,

    /// Set by `control` on the node it runs the lifecycle for: "this node owns an
    /// interaction". Not a paint aspect — `style.resolve` walks up from a styled node to the
    /// nearest marked ancestor (or the node itself) to evaluate `Style.on` state rules against
    /// that control's interaction. Rebuilt with the tree every frame.
    control: bool = false,
};

/// Concrete node type for this host, bound to the host's `RenderData`. Persistent
/// per-node state (the glyph surface, an svg raster) lives in a `UiState` pool keyed by
/// `node.key`, reached lazily via `node.state(u, T)` — the node itself holds no handle.
pub const Node = ui.Node(RenderData);

test "pointer states reset while authoritative control states persist and republish false" {
    // res/arena are untouched by the interaction methods, so `undefined` is safe.
    var u = UiCtx.init(undefined, std.testing.allocator, undefined);
    defer u.deinit();
    u.beginFrame();

    const k = ui.key(0, "btn");
    u.setFlag(k, .hovering, true);
    u.setFlag(k, .pressed, true);
    u.setFlag(k, .held, true);
    u.setFlag(k, .released, true);
    u.setFlag(k, .wheel, true);
    u.setFlag(k, .clicked, true);
    u.setFlag(k, .dragging, true);
    u.setFlag(k, .captured, true);
    u.setFlag(k, .dismissed, true);
    publishControlState(&u, k, .{
        .disabled = true,
        .focused = true,
        .focus_visible = true,
        .selected = true,
        .checked = true,
    });

    const on = u.interactionOf(k);
    try std.testing.expect(on.hovering and on.pressed and on.held and on.released and on.wheel and on.clicked);
    try std.testing.expect(on.dragging and on.captured and on.dismissed);
    try std.testing.expect(on.disabled and on.focused and on.focus_visible and on.selected and on.checked);

    u.clearTransient();
    const after = u.interactionOf(k);
    try std.testing.expect(!after.hovering and !after.pressed and !after.held and !after.released and !after.wheel and !after.clicked);
    try std.testing.expect(!after.dragging and !after.captured and !after.dismissed);
    try std.testing.expect(after.disabled and after.focused and after.focus_visible and after.selected and after.checked);

    publishControlState(&u, k, .{});
    const cleared = u.interactionOf(k);
    try std.testing.expect(!cleared.disabled and !cleared.focused and !cleared.focus_visible and !cleared.selected and !cleared.checked);
}

test "control activation marks press immediately and click once on valid release" {
    var u = UiCtx.init(undefined, std.testing.allocator, undefined);
    defer u.deinit();
    u.beginFrame();

    const parent = ui.key(0, "activation-parent");
    const control = ui.key(parent, "activation-control");
    _ = u.interactionOf(parent);
    _ = u.stampRect(parent, .{ .x = 0, .y = 0, .w = 100, .h = 40 }, null, null);
    _ = u.interactionOf(control);
    _ = u.stampRect(control, .{ .x = 60, .y = 0, .w = 40, .h = 40 }, null, parent);

    var gesture: @import("activation.zig").PointerActivation = .{};
    const pressed_target = u.markTarget(.pressed, 80, 20);
    gesture.press(pressed_target, .mouse, 1, .{ .x = 80, .y = 20 });
    try std.testing.expect(u.interactionOf(control).pressed);
    try std.testing.expect(u.interactionOf(parent).pressed);
    try std.testing.expect(!u.interactionOf(control).clicked);

    try std.testing.expectEqual(@as(?u64, control), u.markTarget(.released, 80, 20));
    try std.testing.expect(u.interactionOf(control).released);
    try std.testing.expect(u.interactionOf(parent).released);
    try std.testing.expect(!u.interactionOf(control).clicked);
    if (gesture.release(u.targetAt(80, 20), .mouse, 1, .{ .x = 80, .y = 20 })) |key| {
        try std.testing.expect(u.markKey(key, .clicked));
    }
    try std.testing.expect(u.interactionOf(control).clicked);
    try std.testing.expect(u.interactionOf(parent).clicked);
    try std.testing.expectEqual(@as(?u64, null), gesture.release(u.targetAt(80, 20), .mouse, 1, .{ .x = 80, .y = 20 }));
}

test "a disabled control consumes its click so it neither reports nor bubbles" {
    var u = UiCtx.init(undefined, std.testing.allocator, undefined);
    defer u.deinit();
    u.beginFrame();

    // A row containing a disabled button. Both are stamped; the click lands on the button.
    const row = ui.key(0, "kit03-row");
    const btn = ui.key(row, "kit03-btn");
    _ = u.interactionOf(row);
    _ = u.stampRect(row, .{ .x = 0, .y = 0, .w = 100, .h = 40 }, null, null);
    _ = u.interactionOf(btn);
    _ = u.stampRect(btn, .{ .x = 60, .y = 0, .w = 40, .h = 40 }, null, row);

    // A pointer click routes to the button and bubbles to the row (engine mechanism).
    _ = u.markKey(btn, .clicked);
    try std.testing.expect(u.interactionOf(btn).clicked);
    try std.testing.expect(u.interactionOf(row).clicked); // bubbled

    // The disabled button consumes its own click (what the button contract does when
    // `!enabled`). Consuming clears the flag on the node AND its ancestors, so neither the
    // button (its caller) nor the row (an ancestor control) can act on it.
    try std.testing.expect(u.consumeFlag(btn, .clicked));
    try std.testing.expect(!u.interactionOf(btn).clicked);
    try std.testing.expect(!u.interactionOf(row).clicked); // ancestor no longer sees it
}

test "held dragging and captured states follow pointer owners and reset" {
    var u = UiCtx.init(undefined, std.testing.allocator, undefined);
    defer u.deinit();
    u.beginFrame();

    const key = ui.key(0, "drag-owner");
    _ = u.interactionOf(key);
    _ = u.stampRect(key, .{ .x = 0, .y = 0, .w = 40, .h = 40 }, null, null);

    var gesture: @import("activation.zig").PointerActivation = .{};
    gesture.press(key, .mouse, 1, .{ .x = 5, .y = 5 });
    try std.testing.expect(u.markKey(gesture.pressedKey().?, .held));
    gesture.motion(.mouse, 1, .{ .x = 10, .y = 5 });
    try std.testing.expect(u.markKey(gesture.draggingKey().?, .dragging));
    try std.testing.expect(u.capturePointer(key));
    u.setFlag(u.capturedPointerKey().?, .captured, true);

    const on = u.interactionOf(key);
    try std.testing.expect(on.held and on.dragging and on.captured);
    u.clearTransient();
    const cleared = u.interactionOf(key);
    try std.testing.expect(!cleared.held and !cleared.dragging and !cleared.captured);
}

// --- TextState: non-silent, whole-string cached text -------------------------

const TextStateT = UiState.TextState;

test "TextState copies a fitting string in full and round-trips" {
    var st = TextStateT.init();
    try std.testing.expect(st.text() == null); // empty renders nothing
    try std.testing.expect(st.update("Forage the ridge"));
    try std.testing.expect(!st.refused);
    try std.testing.expectEqualStrings("Forage the ridge", st.text().?);
    // An empty slice clears the field and is accepted (not a refusal).
    try std.testing.expect(st.update(""));
    try std.testing.expect(!st.refused);
    try std.testing.expect(st.text() == null);
}

test "TextState accepts a string exactly at capacity" {
    var st = TextStateT.init();
    var at_cap: [TextStateT.cap]u8 = undefined;
    @memset(&at_cap, 'a');
    try std.testing.expect(st.update(&at_cap));
    try std.testing.expect(!st.refused);
    try std.testing.expectEqual(@as(usize, TextStateT.cap), st.text().?.len);
}

test "TextState refuses an over-capacity string as a whole, never a cut prefix" {
    var st = TextStateT.init();
    // Seed with accepted text first, to prove a refusal clears rather than keeps a prefix.
    try std.testing.expect(st.update("kept"));
    var over: [TextStateT.cap + 1]u8 = undefined;
    @memset(&over, 'x');
    try std.testing.expect(!st.update(&over));
    try std.testing.expect(st.refused);
    try std.testing.expectEqual(@as(usize, 0), st.len);
    try std.testing.expect(st.text() == null); // renders nothing, not a truncated prefix
    // A subsequent fitting update clears the refusal.
    try std.testing.expect(st.update("ok"));
    try std.testing.expect(!st.refused);
    try std.testing.expectEqualStrings("ok", st.text().?);
}

test "TextState refuses long multibyte UTF-8 whole, never cutting a codepoint" {
    var st = TextStateT.init();
    // Fill just past cap with 3-byte codepoints (U+2603 SNOWMAN = E2 98 83). A silent
    // @min-style truncation would have severed the final codepoint mid-sequence; the
    // whole-string refusal must instead keep nothing and flag it.
    const snowman = "\u{2603}";
    var buf: [TextStateT.cap + 3]u8 = undefined;
    var n: usize = 0;
    while (n + snowman.len <= buf.len) : (n += snowman.len) @memcpy(buf[n .. n + snowman.len], snowman);
    try std.testing.expect(n > TextStateT.cap); // genuinely over capacity
    try std.testing.expect(!st.update(buf[0..n]));
    try std.testing.expect(st.refused);
    try std.testing.expectEqual(@as(usize, 0), st.len);
    try std.testing.expect(st.text() == null);
    // A multibyte string that *fits* is stored intact, byte-for-byte.
    const short = "\u{2603}\u{2603}\u{2603}\u{2603}"; // 12 bytes, well within cap
    try std.testing.expect(st.update(short));
    try std.testing.expect(std.unicode.utf8ValidateSlice(st.text().?));
    try std.testing.expectEqualStrings(short, st.text().?);
}

const Pool = ui.cache.Pool;

test "TextState pool: fresh + reused slots initialize clean via init contract" {
    const alloc = std.testing.allocator;
    var p: Pool(TextStateT) = .{};
    defer p.deinit(alloc);

    // Fresh slot starts empty/unrefused (the declared init defaults, not garbage).
    const a = try p.acquire(alloc, 111, 1);
    try std.testing.expect(p.get(a).text() == null);
    try std.testing.expect(!p.get(a).refused);

    // Dirty it (accepted text + then a refusal latch), prune, and prove the reused hole
    // is reinitialized to clean defaults rather than inheriting the previous occupant.
    try std.testing.expect(p.get(a).update("stale"));
    var over: [TextStateT.cap + 1]u8 = undefined;
    @memset(&over, 'z');
    try std.testing.expect(!p.get(a).update(&over));
    try std.testing.expect(p.get(a).refused);
    try p.prune(alloc, 2);

    const reused = try p.acquire(alloc, 222, 2);
    try std.testing.expectEqual(a, reused);
    try std.testing.expect(p.get(reused).text() == null);
    try std.testing.expect(!p.get(reused).refused);
    try std.testing.expectEqual(@as(usize, 0), p.get(reused).len);
}

test "TextState pool: values survive pool growth (handle, not pointer)" {
    const alloc = std.testing.allocator;
    var p: Pool(TextStateT) = .{};
    defer p.deinit(alloc);

    const h0 = try p.acquire(alloc, 1, 1);
    try std.testing.expect(p.get(h0).update("anchor"));

    // Force many appends so the backing array reallocates/moves.
    var n: u64 = 2;
    while (n < 300) : (n += 1) {
        const h = try p.acquire(alloc, n, 1);
        try std.testing.expect(p.get(h).update("filler"));
    }
    // Re-deref the original handle: its owned bytes are intact across the move.
    try std.testing.expectEqualStrings("anchor", p.get(h0).text().?);
}

test "TextState pool: deinit under a failing allocator does not leak (POD state)" {
    // TextState owns no heap (fixed inline buffer), so a mid-growth allocation failure
    // must leave the pool safely deinitializable with the testing allocator asserting no
    // leak. This guards the POD ownership claim.
    var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = 8 });
    const alloc = failing.allocator();
    var p: Pool(TextStateT) = .{};
    defer p.deinit(alloc);

    var n: u64 = 0;
    while (n < 64) : (n += 1) {
        const h = p.acquire(alloc, n, 1) catch break; // stop at the injected failure
        try std.testing.expect(p.get(h).update("x"));
    }
    // Reaching here (and the deferred deinit) proves teardown is clean after a failure.
}

test "regression: text input keeps its 128-byte whole-edit refusal" {
    // The render-cache `TextState` and the authoritative text-input editor are separate
    // models; the editor stays the 128-byte LineEditor that refuses an
    // over-length edit as a whole rather than becoming unbounded or truncating.
    const LineEditor = editor.LineEditor;
    try std.testing.expectEqual(UiState.TextInputState, LineEditor);
    try std.testing.expectEqual(@as(usize, 128), LineEditor.max_query_bytes);

    var ed: LineEditor = .{};
    try std.testing.expect(!ed.refused);
    try std.testing.expectEqual(LineEditor.Result.accepted, ed.insert("iron ore"));
    try std.testing.expectEqualStrings("iron ore", ed.text());

    // An edit that would exceed max_query_bytes is refused whole, mutating nothing.
    var over: [LineEditor.max_query_bytes + 1]u8 = undefined;
    @memset(&over, 'a');
    try std.testing.expectEqual(LineEditor.Result.refused, ed.insert(&over));
    try std.testing.expect(ed.refused); // visible, non-silent refusal latch
    try std.testing.expectEqualStrings("iron ore", ed.text()); // unchanged, not truncated
}

test "a catalog's hidden set holds names, toggles them, and refuses one past its capacity" {
    var h: UiState.CatalogState.Hidden = .empty;
    h.toggle("forage");
    h.set("FarmBed");
    h.set("forage"); // held already
    try std.testing.expectEqual(@as(usize, 2), h.count());
    try std.testing.expect(h.isSet("forage") and h.isSet("FarmBed") and !h.isSet("Farm"));
    h.toggle("forage");
    try std.testing.expect(!h.isSet("forage") and h.isSet("FarmBed"));
    // A name longer than an id cannot be held.
    h.set("a_name_longer_than_any_id_may_be_written");
    try std.testing.expectEqual(@as(usize, 1), h.count());
    // Full, a further name is refused.
    var buf: [8]u8 = undefined;
    for (1..UiState.CatalogState.Hidden.capacity) |i| h.set(std.fmt.bufPrint(&buf, "r{d}", .{i}) catch unreachable);
    try std.testing.expectEqual(@as(usize, UiState.CatalogState.Hidden.capacity), h.count());
    h.set("one_more");
    try std.testing.expect(!h.isSet("one_more"));
    // Bitwise zero is the empty set.
    try std.testing.expectEqual(@as(usize, 0), std.mem.zeroes(UiState.CatalogState).hidden.count());
}

// ---- range slider value math -------------------------------------------------------

test "SliderModel.snap clamps to range and snaps to the nearest step" {
    const m = UiState.SliderModel{ .min = 0, .max = 100, .step = 1 };
    try std.testing.expectApproxEqAbs(@as(f32, 0), m.snap(-5), 1e-4); // clamp low
    try std.testing.expectApproxEqAbs(@as(f32, 100), m.snap(150), 1e-4); // clamp high
    try std.testing.expectApproxEqAbs(@as(f32, 3), m.snap(3.4), 1e-4); // snap down
    try std.testing.expectApproxEqAbs(@as(f32, 4), m.snap(3.6), 1e-4); // snap up
    // A coarser step snaps to its grid.
    const q = UiState.SliderModel{ .min = 0, .max = 100, .step = 25 };
    try std.testing.expectApproxEqAbs(@as(f32, 50), q.snap(60), 1e-4);
    // Continuous (step 0) clamps only.
    const c = UiState.SliderModel{ .min = 0, .max = 1, .step = 0 };
    try std.testing.expectApproxEqAbs(@as(f32, 0.37), c.snap(0.37), 1e-4);
}

test "SliderModel fraction round-trips the ends and midpoint" {
    const m = UiState.SliderModel{ .min = 10, .max = 20, .step = 1 };
    try std.testing.expectApproxEqAbs(@as(f32, 10), m.fromFraction(0), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 20), m.fromFraction(1), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 15), m.fromFraction(0.5), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), m.toFraction(10), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 1), m.toFraction(20), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0.5), m.toFraction(15), 1e-4);
}

test "SliderModel.nudge: arrows one step, page coarse, Home/End jump to ends" {
    const m = UiState.SliderModel{ .min = 0, .max = 100, .step = 1 };
    try std.testing.expectApproxEqAbs(@as(f32, 51), m.nudge(50, .right), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 49), m.nudge(50, .left), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 51), m.nudge(50, .up), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 49), m.nudge(50, .down), 1e-4);
    // Page = max(step*10, range/10) = max(10, 10) = 10.
    try std.testing.expectApproxEqAbs(@as(f32, 60), m.nudge(50, .page_up), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 40), m.nudge(50, .page_down), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), m.nudge(50, .home), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 100), m.nudge(50, .end), 1e-4);
    // Nudging past an end clamps.
    try std.testing.expectApproxEqAbs(@as(f32, 100), m.nudge(100, .right), 1e-4);
    try std.testing.expectApproxEqAbs(@as(f32, 0), m.nudge(0, .left), 1e-4);
}
