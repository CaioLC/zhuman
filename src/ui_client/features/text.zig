//! `text` feature: cached, host-measured glyph text. Co-locates its whole surface —
//! the pooled `State`, the `attach` mixin (measure + content-size + cache), and the
//! `draw` (blit). `State` (`TextState`) is *declared* in `ctx_binding.UiState` and
//! only referenced here, because the pool registry can't import a feature module
//! without a cycle (this module imports ctx_binding, not the reverse).

const std = @import("std");
const sdl = @import("sdl3");
const ui = @import("ui");
const cb = @import("../ctx_binding.zig");
const paint = @import("paint.zig");
const style = @import("../style.zig");
const wrap = @import("wrap.zig");
const text_cache = @import("text_cache.zig");

const UiCtx = cb.UiCtx;
const Node = cb.Node;

pub const name = "text";
pub const Payload = ?cb.Color;
pub const State = cb.UiState.TextState;

// --- Font-backed measurer for the pure wrap routine -------------------------------------
//
// `wrap.wrapLines` is deliberately SDL-free (see `wrap.zig`): it asks a `wrap.Measurer` for
// pixel widths. Here we back that interface with the live `sdl.ttf.Font` — resolved once at
// the caller's `px` — so build-time measurement and per-line rendering run the *same* wrap
// over the *same* metrics. On a font error the width/prefix functions report 0, which
// degrades to "nothing fits" rather than panicking mid-frame; the caller treats a failed
// measure as an empty box (like a refused string), keeping box and render in agreement.
//
// **Tracking:** the measurer carries a device-px `tracking` delta added *between*
// glyph clusters. When `tracking == 0` every width/prefix call falls through to SDL's own
// `getStringSize`/`measureString`, so untracked
// text costs nothing. When `tracking != 0`, width/prefix are computed by the shared
// `trackedAdvance` routine that walks codepoint clusters accumulating per-glyph advances
// (plus kerning) and adding `tracking` between clusters — the SAME routine `draw`'s
// per-cluster blit loop uses to place glyphs, so measurement and rendering add the identical
// integer `dx` between the identical clusters and cannot drift on any path (single-line,
// wrap, clip, ellipsis). Walking per codepoint also means no multi-codepoint run is ever
// handed to a shaper, so no ligature can form — the render-path half of the
// two-layer "no ligatures" defense (the NL font asset is the other half).

const FontMeasurer = struct {
    font: sdl.ttf.Font,
    /// Device-px letter-spacing added between glyph clusters. `0` = SDL's native metrics.
    tracking: f32 = 0,

    fn width(ptr: *const anyopaque, text: []const u8) f32 {
        const self: *const FontMeasurer = @ptrCast(@alignCast(ptr));
        if (self.tracking == 0) {
            const w, _ = self.font.getStringSize(text) catch return 0;
            return @floatFromInt(w);
        }
        return trackedWidth(self.font, text, self.tracking);
    }
    fn prefixBytes(ptr: *const anyopaque, text: []const u8, max_w: f32) usize {
        const self: *const FontMeasurer = @ptrCast(@alignCast(ptr));
        if (self.tracking == 0) {
            const iw: c_int = if (max_w <= 0) 0 else @intFromFloat(max_w);
            _, const len = self.font.measureString(text, iw) catch return 0;
            return len;
        }
        return trackedPrefixBytes(self.font, text, max_w, self.tracking);
    }
    fn measurer(self: *const FontMeasurer) wrap.Measurer {
        return .{ .ptr = self, .widthFn = width, .prefixBytesFn = prefixBytes };
    }
};

/// One glyph cluster's contribution while walking tracked text: the byte span it occupies
/// and the device-px x-advance to add *after* placing it (its glyph advance plus the kerning
/// against the previous cluster; the inter-cluster `tracking` delta is added by the caller).
const Cluster = struct { start: usize, len: usize, advance: f32 };

/// Walk `text` one UTF-8 codepoint cluster at a time, invoking `emit` with each cluster's
/// byte span and per-glyph advance (glyph advance + kerning-from-previous). This is the ONE
/// place cluster iteration + per-glyph metrics live, so the tracked measurer and the tracked
/// draw loop step identically. Kerning is queried between consecutive codepoints (SDL returns
/// 0 when the font has no kern pair, so this is a no-op for monospace-without-kerning too).
/// A malformed byte is treated as a 1-byte cluster so the walk always terminates. On a font
/// metric error the cluster's advance degrades to 0 (matching the width `catch 0` policy).
fn walkClusters(
    font: sdl.ttf.Font,
    text: []const u8,
    comptime Ctx: type,
    ctx: Ctx,
    comptime emit: fn (Ctx, Cluster) void,
) void {
    var i: usize = 0;
    var prev_cp: ?u32 = null;
    while (i < text.len) {
        const seq = std.unicode.utf8ByteSequenceLength(text[i]) catch 1;
        const end = @min(i + seq, text.len);
        const cp: u32 = std.unicode.utf8Decode(text[i..end]) catch text[i];
        const m = font.getGlyphMetrics(cp) catch null;
        var adv: f32 = if (m) |mm| @floatFromInt(mm.advance) else 0;
        if (prev_cp) |p| {
            const k = font.getGlyphKerning(p, cp) catch 0;
            adv += @floatFromInt(k);
        }
        emit(ctx, .{ .start = i, .len = end - i, .advance = adv });
        prev_cp = cp;
        i = end;
    }
}

/// The tracked device-px width of `text`: Σ (per-glyph advance + kerning) + `tracking` ×
/// (cluster_count − 1). The single width source for tracked single-line measure, wrap, and
/// ellipsis budgeting — and it equals the cumulative x the draw loop reaches after the last
/// glyph, so measure and draw agree. Empty text is width 0 (no trailing tracking).
fn trackedWidth(font: sdl.ttf.Font, text: []const u8, tracking: f32) f32 {
    const Acc = struct {
        w: f32 = 0,
        n: usize = 0,
        tracking: f32,
        fn take(self: *@This(), cl: Cluster) void {
            if (self.n > 0) self.w += self.tracking; // gap before every cluster after the first
            self.w += cl.advance;
            self.n += 1;
        }
    };
    var acc = Acc{ .tracking = tracking };
    walkClusters(font, text, *Acc, &acc, Acc.take);
    return @max(0, acc.w);
}

/// The largest **codepoint-aligned** byte length of `text` whose tracked width does not
/// exceed `max_w` — the tracked counterpart of `TTF_MeasureString`, used only by the wrap
/// hard-break fallback and (indirectly) ellipsis budgeting. Walks clusters accumulating the
/// same running width as `trackedWidth`; stops before the first cluster that would exceed
/// `max_w`. Always allows at least the running total to include a cluster boundary, never a
/// mid-codepoint cut.
fn trackedPrefixBytes(font: sdl.ttf.Font, text: []const u8, max_w: f32, tracking: f32) usize {
    if (max_w <= 0) return 0;
    const Acc = struct {
        w: f32 = 0,
        n: usize = 0,
        fitted: usize = 0,
        max_w: f32,
        tracking: f32,
        done: bool = false,
        fn take(self: *@This(), cl: Cluster) void {
            if (self.done) return;
            var next = self.w;
            if (self.n > 0) next += self.tracking;
            next += cl.advance;
            if (next > self.max_w) {
                self.done = true;
                return;
            }
            self.w = next;
            self.n += 1;
            self.fitted = cl.start + cl.len;
        }
    };
    var acc = Acc{ .max_w = max_w, .tracking = tracking };
    walkClusters(font, text, *Acc, &acc, Acc.take);
    return acc.fitted;
}

/// The per-line vertical step, in px — one line's advance. Uses the font's line skip so
/// stacked lines get the font's own leading (consistent with how a paragraph renders),
/// rather than the tight per-glyph height. Both `attach` (height) and `draw` (offset) read
/// this, so the reserved box height and the drawn line positions cannot drift.
fn lineSkip(font: sdl.ttf.Font) f32 {
    return @floatFromInt(font.getLineSkip());
}

/// Accumulator for the wrap measurement pass: widest line and line count.
const MeasureAcc = struct {
    src: []const u8,
    m: wrap.Measurer,
    max_line_w: f32 = 0,
    count: usize = 0,

    fn take(self: *MeasureAcc, line: wrap.Line) bool {
        const w = if (line.len == 0) 0 else self.m.width(self.src[line.start .. line.start + line.len]);
        if (w > self.max_line_w) self.max_line_w = w;
        self.count += 1;
        return true;
    }
};

/// Measure a wrapped block: returns `{ width, height, baseline }` matching what `draw` will
/// render. `width` is the widest line, `height` is `line_count * lineSkip`, and `baseline`
/// is the last line's baseline-from-bottom (the font descent) — a multi-line block's
/// cross-axis reference is its final line, so a wrapped label still baseline-aligns in a
/// row. Runs the *same* `wrap.wrapLines` `draw` runs, so box and glyphs agree.
fn measureWrapped(font: sdl.ttf.Font, text: []const u8, max_w: f32, tracking: f32) struct { f32, f32, f32 } {
    var fm = FontMeasurer{ .font = font, .tracking = tracking };
    const m = wrappedMetrics(fm.measurer(), text, max_w, lineSkip(font), @floatFromInt(font.getAscent()));
    return .{ m.width, m.height, m.baseline };
}

/// The SDL-free core of `measureWrapped`: wrap `text` at `max_w` with `m`, then size the
/// block from the line count, the line `skip` and the font `ascent`.
fn wrappedMetrics(m: wrap.Measurer, text: []const u8, max_w: f32, skip: f32, ascent: f32) Metrics {
    var acc = MeasureAcc{ .src = text, .m = m };
    wrap.wrapLines(text, max_w, m, *MeasureAcc, &acc, MeasureAcc.take);
    const height = @as(f32, @floatFromInt(acc.count)) * skip;
    // Baseline from bottom = descent = one line's height − ascent. For a stacked block the
    // reference is the last line, whose bottom is the box bottom, so the same descent holds.
    const baseline = if (acc.count == 0) 0 else skip - ascent;
    return .{ .width = acc.max_line_w, .height = height, .baseline = baseline };
}

const Metrics = struct { width: f32, height: f32, baseline: f32 };

/// Apply the final axis-aligned text orientation to upright metrics. A 90° rotation swaps
/// width/height exactly; its baseline is zero because a vertical control label does not
/// participate in horizontal row-baseline alignment. This pure rule is also the hit/focus
/// contract: the engine stamps the resulting node box, so its rectangle matches the pixels.
fn orientMetrics(orientation: State.Orientation, upright: Metrics) Metrics {
    return switch (orientation) {
        .horizontal => upright,
        .counter_clockwise_90 => .{ .width = upright.height, .height = upright.width, .baseline = 0 },
    };
}

/// Shared write-through of measured metrics onto a node's size — used by `attach` and by
/// `style.apply`'s re-measure so the two never diverge. Public so `style.zig` can call it
/// without duplicating the wrap-vs-single-line branch.
/// The logical width a single-line label of `str` takes on screen at `logical_px` with
/// `tracking_em`: measured as `remeasure` measures it, at the device size (whose integer
/// advances do not scale with the frame's scale) with the same tracking, then returned in
/// logical px. What a template sizes a box to when the box must hold a label exactly. Null when
/// the font cannot measure it.
pub fn labelWidth(ctx: *UiCtx, str: []const u8, logical_px: f32, tracking_em: f32) ?f32 {
    const typ = @import("../type.zig");
    const scale = if (ctx.res.view.scale > 0) ctx.res.view.scale else 1;
    const px = typ.toDevice(logical_px, scale);
    const tracking = typ.deviceTracking(tracking_em, px);
    const font = ctx.res.platform.font.at(px) catch return null;
    const w: f32 = if (tracking == 0) blk: {
        const tw, _ = font.getStringSize(str) catch return null;
        break :blk @floatFromInt(tw);
    } else trackedWidth(font, str, tracking);
    return w / scale;
}

pub fn remeasure(ctx: *UiCtx, node: *Node) void {
    const st = node.state(ctx, State);
    const measured = st.text() orelse "";
    // `.fill` always measures one line here, whatever width a previous solve left in it:
    // the single-line width is the seed the layout's width pass reads, and the wrapped
    // height is written by `heightForWidth` once the width is solved.
    const upright: Metrics = if (st.fit != .fill and st.fit.wrapWidth() > 0) blk: {
        const font = ctx.res.platform.font.at(st.px) catch return;
        const tw, const th, const baseline = measureWrapped(font, measured, st.fit.wrapWidth(), st.tracking);
        break :blk .{ .width = tw, .height = th, .baseline = baseline };
    } else if (st.fit.overflow() != .visible) blk: {
        // An explicitly allocated single-line cell. The *box* is the allocated
        // width, never the unbounded glyph width — including a legal zero-width cell. A
        // widening label cannot shift its neighbors, and hit-testing uses this stamped cell.
        // Height and baseline still come from the font, single-line, so the cell baseline-aligns
        // like an ordinary label. The drawn glyphs are `draw`'s concern. A `.cell_fill` reserves
        // no width at all (CSS `min-width: 0`): its box is whatever the solve gives it, and the
        // solve's measurer records that width on the fit (`heightForWidth`).
        _, const th, const baseline = ctx.res.platform.font.measureBaseline(measured, st.px) catch return;
        const cell_w = cellBoxWidth(st.fit);
        break :blk .{ .width = cell_w, .height = @floatFromInt(th), .baseline = baseline };
    } else blk: {
        // Single-line, unconstrained. Height/baseline always come from the font; the width
        // is the tracking-aware advance when tracking is set and SDL's native width otherwise.
        const tw, const th, const baseline = ctx.res.platform.font.measureBaseline(measured, st.px) catch return;
        const w: f32 = if (st.tracking == 0)
            @floatFromInt(tw)
        else tracked: {
            const font = ctx.res.platform.font.at(st.px) catch break :tracked @floatFromInt(tw);
            break :tracked trackedWidth(font, measured, st.tracking);
        };
        break :blk .{ .width = w, .height = @floatFromInt(th), .baseline = baseline };
    };

    const oriented = orientMetrics(st.fit.orientation(), upright);
    node.size.data_width = oriented.width;
    node.size.data_height = oriented.height;
    node.size.baseline = oriented.baseline;
}

/// The `data_width` `remeasure` reserves for a cell fit: the allocated width of a `.cell`,
/// and 0 for a `.cell_fill` whatever width a previous solve recorded on it, so the cell never
/// inflates a `fit_children` parent or pushes a sibling (it takes what layout gives it).
fn cellBoxWidth(fit: State.Fit) f32 {
    return if (fit == .cell_fill) 0 else fit.cellWidth();
}

/// The layout measurer's text half (`measure.TextMeasurer`): the wrapped height and
/// baseline of a `.fill` leaf at its solved content width `w` (device px). Returns null,
/// keeping the build-time single-line `data_height`, for a node without the text aspect,
/// for any fit but `.fill`, for a refused/empty string, for a width under one device px
/// and on a font error.
///
/// A `.cell_fill` leaf is a single line whatever its width, so it always returns null (the
/// build-time height and baseline stand) and runs no font measure. The measurer **records**
/// the solved width instead: floored to whole device px (0 under one px) into
/// `st.fit.cell_fill.width`, which `draw` elides/clips at and the cache key carries. This is
/// a write to host-side `TextState`, not to the tree's layout.
///
/// `w` is floored to whole device px before use, so a fractional layout width (a
/// percentage, a grow share) yields one stable `wrap_width_bits` in the texture cache key
/// rather than a re-raster whenever the fraction moves. The floored width is stored in
/// `st.fit.fill`, which `draw` wraps at. A width the text can't fill in one line breaks
/// exactly as `.wrap` would at that width.
///
/// Memoized on the state (`State.fill_memo`): equal content, px, tracking and quantized
/// width return the stored metrics without a font call. `.fill` has no vertical form (the
/// `Fit` union holds one of `.fill`/`.vertical`), so the result is always upright.
pub fn heightForWidth(ctx: *UiCtx, node: *Node, w: f32) ?ui.Measured {
    if (node.render_data.text == null) return null;
    const st = node.state(ctx, State);
    const Fonts = struct {
        ctx: *UiCtx,
        fn wrapped(self: @This(), text: []const u8, px: f32, width: f32, tracking: f32) ?Metrics {
            const font = self.ctx.res.platform.font.at(px) catch return null;
            const tw, const th, const baseline = measureWrapped(font, text, width, tracking);
            return .{ .width = tw, .height = th, .baseline = baseline };
        }
    };
    return fillMeasure(st, w, Fonts{ .ctx = ctx });
}

/// A solved width floored to whole device px, or null when it is under one px (nothing
/// can be wrapped into it; the leaf keeps its single-line seed).
fn quantizeFillWidth(w: f32) ?f32 {
    if (!(w >= 1)) return null; // also rejects NaN
    return @floor(w);
}

/// The SDL-free body of `heightForWidth`: quantize, record the width on the fit, then hit
/// the memo or measure through `fonts.wrapped(text, px, width, tracking) ?Metrics`. A
/// `.cell_fill` only records the floored width (0 under one px) and returns null.
fn fillMeasure(st: *State, w: f32, fonts: anytype) ?ui.Measured {
    if (st.fit == .cell_fill) {
        st.fit.cell_fill.width = quantizeFillWidth(w) orelse 0;
        return null;
    }
    if (st.fit != .fill) return null;
    const qw = quantizeFillWidth(w) orelse {
        st.fit = .{ .fill = 0 }; // draw falls back to the single line it was measured as
        return null;
    };
    st.fit = .{ .fill = qw };
    const content = st.text() orelse return null;
    const key = State.FillMemo.keyOf(content, st.px, st.tracking, qw);
    if (st.fill_memo) |memo| {
        if (memo.matches(key)) return .{ .height = memo.height, .baseline = memo.baseline };
    }
    const upright = fonts.wrapped(content, st.px, qw, st.tracking) orelse return null;
    const m = orientMetrics(st.fit.orientation(), upright);
    var memo = key;
    memo.height = m.height;
    memo.baseline = m.baseline;
    st.fill_memo = memo;
    return .{ .height = m.height, .baseline = m.baseline };
}

/// Give `node` cached text — measured at build (the host has the font on hand),
/// content-sized, and flagged for the render walk. Apply it **after** the node is
/// wired into the tree, so `node.key` is final. Overrides both size axes to `.content`,
/// keeping the node's existing padding.
///
/// Measures the **same** string the state accepted, not the caller's argument, so the
/// reserved layout box always matches what `draw` will render. When `State.update`
/// refuses a source past `State.cap` (non-silent, whole-string), the state holds no text,
/// so this measures nothing (a zero box) rather than reserving space for a string the
/// renderer will not draw — box and render stay in agreement. A too-long string is thus
/// dropped visibly (empty node), never cut mid-codepoint. Text that must actually be
/// longer than `State.cap` goes through the wrap fit.
///
/// Wrapping is off here (the fit stays `.free`, the single-line fast path) — a caller opts a
/// node into constrained multiline with `El.text_fit(.{ .wrap = w })`, which sets the width and re-measures.
pub fn attach(ctx: *UiCtx, node: *Node, text: []const u8) !void {
    const st = node.state(ctx, State);
    _ = st.update(text); // copies in full or refuses the whole string (sets `refused`)
    // Seed the default (body) size through the one logical→device seam, so an unstyled leaf
    // opens the font at the same device px a `style.body` leaf would; `style.apply` overrides
    // + re-measures for a heading/eyebrow. Tracking defaults to 0 (untracked fast path) until
    // a role fragment resolves it. See `ui_client/type.zig`.
    st.px = @import("../type.zig").toDevice(style.default_font, ctx.res.view.scale);
    var size = node.size;
    size.w = .content;
    size.h = .content;
    node.size = size;
    // Measure from what the state will actually render, single-line or wrapped, via the one
    // shared routine `draw` also runs — so the content box always matches the drawn lines.
    remeasure(ctx, node);
    node.render_data.text = ctx.res.view.theme.fg; // present ⟹ walk blits it; caller may recolor
}

/// Blit the node's cached text in `c` over its content box. **Every** variant is cached as
/// one composite white texture in `State.tex`: a cache miss generates the composite
/// once (see `renderComposite`), a hit blits it tinted — no variant re-rasterizes per frame,
/// unlike a naive rasterize-every-frame path.
///
/// The variant a node draws is decided by its state and reproduced *inside* the composite by
/// `planVariant` (the one place each variant's glyph placement lives), so the cached pixels
/// match the measure pass glyph-for-glyph:
///   - single-line, unconstrained (`fit == .free`) — the whole
///     string (tracked: per-cluster at the measured advances; untracked: one span).
///   - wrapped (`fit == .wrap`, or a measured `.fill` at its solved width) — the *same*
///     `wrap.wrapLines` the measure pass ran, one
///     stamped line per break at `i*lineSkip` (a blank line keeps its height), tracked or not.
///   - `.clip` — the whole string is cached (its pixels depend only on keyed inputs); the
///     clip **rect** is the one per-frame render-time op, scoped to the prior clip ∩ the cell
///     around the blit and **restored afterward** (including on error) so a leaf's glyphs are
///     cropped to its box without leaking the clip to siblings.
///   - `.ellipsis` — the identical `wrap.ellipsisFit` (one source of truth): the
///     codepoint-aligned prefix plus the deterministic ellipsis token, baked into the
///     composite; a too-narrow cell composites nothing rather than overflowing.
pub fn draw(u: *UiCtx, node: *Node, c: cb.Color, opacity: f32) void {
    const st = node.state(u, State);
    const fmt = st.text() orelse {
        // Refused/empty: nothing to draw. Release any texture still cached from a
        // prior accepted string (renderer alive here) so an emptied label doesn't leak.
        if (st.tex != null) st.deinit();
        return;
    };
    const tint = paint.applyOpacity(c, opacity); // subtree dimming (tint-on-blit)
    // A `.cell_fill` reserves no `data_width`, so its box is the resolved content box (the
    // solved width minus padding), and a cell solved under one px draws nothing.
    const r = (if (st.fit == .cell_fill) paint.resolvedContent(node) else paint.content(node)) orelse return;
    if (st.fit == .cell_fill and st.fit.cellWidth() <= 0) return;
    const f = u.res.platform.font.at(st.px) catch return;

    // **All variants cached:** every accepted variant — normal, tracked, wrapped,
    // clip, ellipsis, and their tracked combinations — is rasterized into **one composite
    // white texture** on a cache miss and blitted (tinted) thereafter. The only per-frame,
    // render-time-only operation is the `.clip` cell's clip rectangle: the *pixels* of a
    // clipped string are the whole string (they depend only on keyed inputs), so they are
    // cached like any other variant and the clip scope is applied around the cached blit.
    // No variant re-rasterizes a glyph on a cache hit.
    const clip_cell: ?ui.Rect = if (st.fit.wrapWidth() <= 0 and st.fit.overflow() == .clip) r else null;
    drawCached(u, st, f, fmt, tint, r, clip_cell);
}

/// Build the cache inputs from the current state + the live renderer generation.
/// The one place `State` fields are projected onto the SDL-free key seam, so the enumerated
/// key dimensions stay in sync with `text_cache.Key`. Color is deliberately absent (tint-on-
/// blit). `content` is the accepted/transformed bytes (`fmt`), already folded by `attach`.
fn cacheInputs(u: *UiCtx, st: *const State, fmt: []const u8) text_cache.Inputs {
    return .{
        .content = fmt,
        .px = st.px,
        .font_id = text_cache.default_font_id,
        .tracking = st.tracking,
        .overflow = @backingInt(st.fit.overflow()),
        .overflow_width = st.fit.cellWidth(),
        .wrap_width = st.fit.wrapWidth(),
        .smooth = u.res.view.text_smooth,
        .generation = u.res.platform.generation,
    };
}

/// The deterministic ellipsis token appended by `.ellipsis` overflow: U+2026 HORIZONTAL
/// ELLIPSIS. Its width is *measured* from the live font (never assumed), so the fit budget
/// tracks the actual glyph and the same token draws as was measured.
pub const ellipsis_token = "\u{2026}";

// ============================ Unified composite cache ========================
//
// **Every** accepted variant — normal, tracked, wrapped, clip, ellipsis, and the tracked
// combinations of wrap/clip/ellipsis — rasterizes into **one composite white texture** on a
// cache miss and blits (tinted) thereafter. There is no per-frame glyph raster on a
// hit for any variant. The composite is generated **atomically**: on a miss the renderer's
// target/clip/draw-color/blend state is snapshotted, a fresh `.target` texture is made and
// cleared transparent, the variant's white sub-spans are drawn into it at the exact relative
// offsets the pre-cache per-frame paths used, and the prior render state is **always**
// restored (including on any error path). If any step fails, the partial texture is freed
// and **no** key is latched, so the next frame retries — a failure is never cached.
//
// Why white + tint-on-blit: the composite carries the glyph *shapes* only; color is applied
// at blit via `setColorMod`/`setAlphaMod` (the `svg.draw` model), so a hover/focus recolor
// reuses the same texture with zero cache churn — color is not a key dimension.

/// One white sub-span to stamp into the composite at a **composite-relative** offset. The
/// bytes are a slice of the accepted buffer (a whole line, a single cluster, the ellipsis
/// token, …). Collected by the per-variant planners and replayed against either a real SDL
/// target (`renderComposite`) or a pure geometry sink (the SDL-free layout tests).
const SubBlit = struct { bytes: []const u8, x: f32, y: f32 };

/// A `Plan.Sink` callback that discards every sub-blit — used for the pure measurement pass
/// (the composite bounds are the accumulated `Plan.w`/`Plan.h`, no SDL touched) and by the
/// SDL-free layout tests as the "measure only" sink.
fn noopEmit(_: *anyopaque, _: SubBlit) void {}

/// A planner walks the variant once and emits each `SubBlit` plus the composite's bounding
/// size, so the *same* placement code drives both measurement (composite size) and the
/// actual white stamps — measure and render cannot drift. `emit` returns the drawn span's
/// device width so a planner can advance a pen without re-measuring.
const Plan = struct {
    font: sdl.ttf.Font,
    tracking: f32,
    /// The running composite bounds (max x reached, max y+lineHeight reached).
    w: f32 = 0,
    h: f32 = 0,
    sink: *Sink,

    /// A sink receives each planned sub-blit. Two implementations: the real compositor
    /// (stamps a white texture into the current target) and a pure collector (tests).
    const Sink = struct {
        ctx: *anyopaque,
        emitFn: *const fn (*anyopaque, SubBlit) void,
        fn emit(self: *Sink, b: SubBlit) void {
            self.emitFn(self.ctx, b);
        }
    };

    /// The font's tracking-aware device width of `bytes`.
    fn widthOf(self: *Plan, bytes: []const u8) f32 {
        if (self.tracking == 0) {
            const w, _ = self.font.getStringSize(bytes) catch return 0;
            return @floatFromInt(w);
        }
        return trackedWidth(self.font, bytes, self.tracking);
    }

    fn lineHeight(self: *Plan) f32 {
        // Minimum transparent line box for blank lines. Non-empty spans additionally grow
        // the target to their actual `getStringSize` raster bounds in `span`, so a font whose
        // surface height or glyph overhang differs from this nominal metric cannot be cropped.
        return @floatFromInt(self.font.getHeight());
    }

    /// Stamp a whole span at composite-relative (`x`, `y`). Untracked: one sub-blit sized to
    /// its actual raster box. Tracked: one sub-blit **per cluster** at the cumulative advance,
    /// matching `trackedWidth`, while the composite bounds include both the logical pen and
    /// each cluster's actual surface bounds. The nominal `line_h` preserves blank-line space;
    /// real glyph dimensions may grow beyond it but can never be cropped by the target.
    fn span(self: *Plan, bytes: []const u8, x: f32, y: f32, line_h: f32) void {
        if (bytes.len == 0) {
            self.grow(x, y, line_h);
            return;
        }
        if (self.tracking == 0) {
            const rw, const rh = self.font.getStringSize(bytes) catch return;
            self.sink.emit(.{ .bytes = bytes, .x = x, .y = y });
            self.grow(x + @as(f32, @floatFromInt(rw)), y, @max(line_h, @as(f32, @floatFromInt(rh))));
            return;
        }
        const Ctx = struct {
            plan: *Plan,
            src: []const u8,
            x: f32,
            y: f32,
            line_h: f32,
            n: usize = 0,
            fn take(s: *@This(), cl: Cluster) void {
                if (s.n > 0) s.x += s.plan.tracking; // inter-cluster gap, matching the measurer
                const b = s.src[cl.start .. cl.start + cl.len];
                const glyph_x = s.x;
                s.plan.sink.emit(.{ .bytes = b, .x = glyph_x, .y = s.y });
                s.x += cl.advance;
                const rw, const rh = s.plan.font.getStringSize(b) catch {
                    s.n += 1;
                    s.plan.grow(s.x, s.y, s.line_h);
                    return;
                };
                const raster_right = glyph_x + @as(f32, @floatFromInt(rw));
                s.plan.grow(@max(s.x, raster_right), s.y, @max(s.line_h, @as(f32, @floatFromInt(rh))));
                s.n += 1;
            }
        };
        var c = Ctx{ .plan = self, .src = bytes, .x = x, .y = y, .line_h = line_h };
        walkClusters(self.font, bytes, *Ctx, &c, Ctx.take);
    }

    fn grow(self: *Plan, right: f32, top: f32, line_h: f32) void {
        if (right > self.w) self.w = right;
        const bottom = top + line_h;
        if (bottom > self.h) self.h = bottom;
    }
};

/// Walk a variant, emitting each white sub-blit to `sink` and returning the composite bounds
/// (`w`, `h`) in device px. This is the ONE place a variant's glyph placement lives for the
/// cache; `renderComposite` replays it against a real target, so the composite pixels match
/// what the pre-cache per-frame paths drew glyph-for-glyph. The fit is
/// read from `st.fit`, matching `remeasure`'s cell/wrap branches.
fn planVariant(st: *const State, font: sdl.ttf.Font, text: []const u8, sink: *Plan.Sink) struct { f32, f32 } {
    var plan = Plan{ .font = font, .tracking = st.tracking, .sink = sink };
    const skip = lineSkip(font);
    const line_h = plan.lineHeight();

    if (st.fit.wrapWidth() > 0) {
        // Wrapped (tracked or not): each line stamped at (0, i*skip); a blank line still
        // advances `y` so the composite reserves its height, matching the measure pass.
        const Ctx = struct {
            plan: *Plan,
            src: []const u8,
            skip: f32,
            line_h: f32,
            i: usize = 0,
            fn take(s: *@This(), line: wrap.Line) bool {
                const ly = @as(f32, @floatFromInt(s.i)) * s.skip;
                s.plan.span(s.src[line.start .. line.start + line.len], 0, ly, s.line_h);
                s.i += 1;
                return true;
            }
        };
        var fm = FontMeasurer{ .font = font, .tracking = st.tracking };
        var c = Ctx{ .plan = &plan, .src = text, .skip = skip, .line_h = line_h };
        wrap.wrapLines(text, st.fit.wrapWidth(), fm.measurer(), *Ctx, &c, Ctx.take);
        return .{ plan.w, plan.h };
    }

    if (st.fit.overflow() == .ellipsis) {
        // Ellipsis cell: the identical `wrap.ellipsisFit` (measure == draw), then the
        // codepoint-aligned prefix and — if elided — the deterministic token at the prefix's
        // tracked width plus one inter-cluster gap. A too-narrow cell yields an empty fit.
        var fm = FontMeasurer{ .font = font, .tracking = st.tracking };
        const m = fm.measurer();
        const ell_w: f32 = m.width(ellipsis_token);
        const r = wrap.ellipsisFit(text, st.fit.cellWidth(), ell_w, m);
        const prefix = text[0..r.prefix_len];
        plan.span(prefix, 0, 0, line_h);
        if (r.elided) {
            var pw: f32 = if (prefix.len == 0) 0 else m.width(prefix);
            if (st.tracking != 0 and prefix.len != 0) pw += st.tracking;
            plan.span(ellipsis_token, pw, 0, line_h);
        }
        return .{ plan.w, plan.h };
    }

    // Single line — normal, tracked, or `.clip` (clip renders the whole string; the clip
    // *rect* is applied at blit, not baked into the pixels). One stamped span at the origin.
    plan.span(text, 0, 0, line_h);
    return .{ plan.w, plan.h };
}

/// The real compositor sink: stamps one white sub-span into whatever target is currently
/// bound on the renderer. Each span's own surface is rasterized white — anti-aliased
/// (`renderTextBlended`, 8-bit coverage in alpha, lifted by `liftCoverage`) when
/// `View.text_smooth` is set, one-bit (`renderTextSolid`) otherwise; both report the same `getStringSize`, so the measure pass
/// does not depend on the choice — and rendered at its composite-relative offset; a failed glyph frame is skipped silently and marks the plan
/// incomplete so the caller can decide whether the composite is usable (it still is — a
/// missing glyph is cosmetic, matching every text path's `catch return`).
const Compositor = struct {
    u: *UiCtx,
    font: sdl.ttf.Font,
    fn emit(ctx: *anyopaque, b: SubBlit) void {
        const self: *Compositor = @ptrCast(@alignCast(ctx));
        if (b.bytes.len == 0) return;
        const white: sdl.ttf.Color = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
        var surface = (if (self.u.res.view.text_smooth)
            self.font.renderTextBlended(b.bytes, white)
        else
            self.font.renderTextSolid(b.bytes, white)) catch return;
        defer surface.deinit();
        if (self.u.res.view.text_smooth) liftCoverage(surface);
        const texture = self.u.res.platform.renderer.createTextureFromSurface(surface) catch return;
        defer texture.deinit();
        // Composite the glyph's own alpha onto the transparent target: `.blend` keeps the
        // span's transparent margins transparent, and over the cleared target it leaves each
        // pixel as coverage × white with coverage in alpha — a premultiplied composite, which
        // `blitCached` blends as such.
        texture.setBlendMode(.blend) catch {};
        const w, const h = self.font.getStringSize(b.bytes) catch return;
        const dst: ui.Rect = .{ .x = b.x, .y = b.y, .w = @floatFromInt(w), .h = @floatFromInt(h) };
        self.u.res.platform.renderer.renderTexture(texture, null, paint.frect(dst)) catch return;
    }
    fn sink(self: *Compositor) Plan.Sink {
        return .{ .ctx = self, .emitFn = emit };
    }
};

/// Rasterize a whole variant into **one composite white texture**, uploaded once, sized to
/// the variant's full pixel bounds. Returns the texture, or `null` on any failure — always
/// leaving **no** partial owned state (the target texture is freed on any error) and never
/// mutating persistent renderer state (target/clip/draw-color/blend are snapshotted and
/// restored on every path). The composite is a `.target`-access texture holding
/// **premultiplied** white (each pixel is coverage × white, coverage in alpha), which is what
/// stamping a span with `.blend` onto a transparent clear produces; `blitCached` blends it
/// as premultiplied, so a partly covered edge pixel is weighted by its coverage once. A zero-area variant (empty fit / blank) yields `null` (nothing to cache/draw).
fn renderComposite(u: *UiCtx, st: *const State, font: sdl.ttf.Font, text: []const u8) ?sdl.render.Texture {
    const renderer = u.res.platform.renderer;

    // First pass: measure the composite bounds with a no-op sink (no SDL, no allocation).
    var noop_ctx: u8 = 0;
    var measure_sink = Plan.Sink{ .ctx = &noop_ctx, .emitFn = noopEmit };
    const cw_f, const ch_f = planVariant(st, font, text, &measure_sink);
    const cw: usize = @intFromFloat(@ceil(@max(0, cw_f)));
    const ch: usize = @intFromFloat(@ceil(@max(0, ch_f)));
    if (cw == 0 or ch == 0) return null; // nothing visible (empty fit, blank, refused-ish)

    const target = renderer.createTexture(.packed_rgba_8_8_8_8, .target, cw, ch) catch return null;
    // On any failure past this point the target must be freed (no partial owned state).
    var ok = false;
    defer if (!ok) target.deinit();
    target.setBlendMode(.blend_premultiplied) catch return null;

    // Snapshot every renderer state the composite pass mutates, and restore it on every path
    // (success or error) so no sibling draw inherits our target/clip/color/blend.
    const prior_target = renderer.getTarget();
    const prior_enabled = renderer.getClipEnabled();
    const prior_clip = effectiveClip(prior_enabled, renderer.getClipRect() catch null);
    const prior_color = renderer.getDrawColor() catch null;
    const prior_blend = renderer.getDrawBlendMode() catch null;
    defer {
        renderer.setTarget(prior_target) catch {};
        renderer.setClipRect(prior_clip) catch {};
        if (prior_color) |pc| renderer.setDrawColor(pc) catch {};
        if (prior_blend) |pb| renderer.setDrawBlendMode(pb) catch {};
    }

    renderer.setTarget(target) catch return null;
    // The composite lives in its own coordinate space: no inherited clip, and a transparent
    // clear (blend on) so only the glyph pixels carry alpha.
    renderer.setClipRect(null) catch {};
    renderer.setDrawBlendMode(.blend) catch {};
    renderer.setDrawColor(.{ .r = 0, .g = 0, .b = 0, .a = 0 }) catch return null;
    renderer.clear() catch return null;

    // Second pass: stamp each white sub-span into the target at its composite-relative offset,
    // via the SAME planner that produced the bounds — so pixels match the measured layout.
    var compositor = Compositor{ .u = u, .font = font };
    var draw_sink = compositor.sink();
    _ = planVariant(st, font, text, &draw_sink);

    ok = true; // keep the target: it is the finished composite
    return target;
}

/// The unified cached draw for **all** variants. Consults `text_cache.decide` against the
/// stored key/texture: a **hit** blits the cached composite (no raster/upload, no free); a
/// **miss** frees-or-abandons the old texture per the free-vs-reset rule, renders a fresh
/// composite atomically, and latches the new key on success — or leaves the slot empty to
/// retry next frame on failure. When `clip_cell` is set (`.clip` overflow) the renderer's
/// clip is scoped to the prior clip ∩ the cell around the blit and restored after (even on
/// error) — the only per-frame render-time op; the cached pixels are the whole string.
fn drawCached(u: *UiCtx, st: *State, font: sdl.ttf.Font, text: []const u8, c: cb.Color, box: ui.Rect, clip_cell: ?ui.Rect) void {
    if (text.len == 0) return;
    const wanted = text_cache.keyOf(cacheInputs(u, st, text));
    switch (text_cache.decide(st.cache_key, st.tex != null, wanted)) {
        .none => {
            if (st.tex != null) st.deinit();
            return;
        },
        .hit => {},
        .miss => |m| {
            if (m.free_old) st.deinit() else st.abandonTexture();
            const tex = renderComposite(u, st, font, text) orelse return; // failure: nothing latched, retry
            st.tex = tex;
            st.cache_key = wanted; // latch only on success
        },
    }

    if (clip_cell) |cell| {
        // `.clip`: scope the renderer clip to the prior clip ∩ the cell for the blit, then
        // restore the prior clip (never `null` — this leaf may sit inside an ancestor clip).
        const renderer = u.res.platform.renderer;
        const prior_enabled = renderer.getClipEnabled();
        const reported_prior = renderer.getClipRect() catch return;
        const prior = effectiveClip(prior_enabled, reported_prior);
        defer renderer.setClipRect(prior) catch {};
        // Horizontal glyph textures snap their final origin to device pixels below. Derive the
        // clip cell from that same origin so clipping and the shifted pixels cannot disagree by
        // one pixel at a fractional layout coordinate. Rotated text retains its exact center.
        const aligned_cell = if (st.fit.orientation() == .horizontal) snapHorizontalOrigin(cell) else cell;
        const cell_clip = paint.irect(aligned_cell) orelse return;
        const narrowed: sdl.rect.IRect = if (prior) |p| intersectIRect(p, cell_clip) else cell_clip;
        renderer.setClipRect(narrowed) catch return;
        blitCached(u, st.tex.?, c, box, st.fit.orientation());
    } else {
        blitCached(u, st.tex.?, c, box, st.fit.orientation());
    }
}

const BlitPlacement = struct {
    dst: ui.Rect,
    clockwise_degrees: ?f64,
};

/// Snap a horizontal text destination's origin to the nearest whole device pixel without
/// changing its extent. Cached glyph textures are already rasterized at an integer device
/// size; fractional destination origins make SDL resample those pixels and visibly soften
/// otherwise-identical text. Width/height remain untouched so the texture is still blitted 1:1.
fn snapHorizontalOrigin(rect: ui.Rect) ui.Rect {
    return .{
        .x = paint.snap(rect.x),
        .y = paint.snap(rect.y),
        .w = rect.w,
        .h = rect.h,
    };
}

/// Place an upright cached texture inside its already-oriented content box. Horizontal text
/// starts at the box origin snapped to whole device pixels, preventing centered/baseline/grow
/// layout from resampling the glyph texture. For 90° CCW, center the unrotated `w×h`
/// destination on the swapped `h×w` box; rotating that destination 270° clockwise around its
/// own center lands the final pixels exactly on the oriented box. The rotated path deliberately
/// remains unsnapped because its half-pixel center can be required for that exact identity.
fn blitPlacement(orientation: State.Orientation, box: ui.Rect, texture_w: f32, texture_h: f32) BlitPlacement {
    return switch (orientation) {
        .horizontal => .{
            .dst = snapHorizontalOrigin(.{ .x = box.x, .y = box.y, .w = texture_w, .h = texture_h }),
            .clockwise_degrees = null,
        },
        .counter_clockwise_90 => .{
            .dst = .{
                .x = box.x + (box.w - texture_w) / 2,
                .y = box.y + (box.h - texture_h) / 2,
                .w = texture_w,
                .h = texture_h,
            },
            .clockwise_degrees = 270,
        },
    };
}

/// Blit an already-cached upright composite, tinted in `c`. Orientation is deliberately a
/// final-blit transform: horizontal and vertical uses share the same texture and a
/// mode switch causes no glyph raster/upload churn. The 90° path uses an axis-aligned center
/// rotation, matching `orientMetrics`' swapped layout/focus/hit box.
fn blitCached(u: *UiCtx, tex: sdl.render.Texture, c: cb.Color, box: ui.Rect, orientation: State.Orientation) void {
    const w, const h = tex.getSize() catch return;
    // The composite is premultiplied white, so the tint is premultiplied too: the colour
    // mod carries `rgb × alpha` and the alpha mod carries `alpha`, and
    // `dst = src + dst × (1 − srcA)` then weights an edge pixel by its coverage exactly once.
    // (`.blend` would multiply the already-premultiplied colour by coverage a second time and
    // thin every anti-aliased edge.)
    tex.setBlendMode(.blend_premultiplied) catch {};
    const pm = premultiplied(c);
    tex.setColorMod(pm.r, pm.g, pm.b) catch {};
    tex.setAlphaMod(c.a) catch {};
    const placement = blitPlacement(orientation, box, w, h);
    if (placement.clockwise_degrees) |angle| {
        u.res.platform.renderer.renderTextureRotated(tex, null, paint.frect(placement.dst), angle, null, .{}) catch return;
    } else {
        u.res.platform.renderer.renderTexture(tex, null, paint.frect(placement.dst)) catch return;
    }
}

/// The display gamma the coverage lift undoes.
const coverage_gamma: f64 = 2.2;

/// Coverage `a` as the alpha that makes an sRGB-space blend emit `a` of the ink's light over
/// a black ground: `a^(1/gamma)`. The renderer blends encoded values, so an edge pixel at
/// half coverage would otherwise emit about a fifth of the ink's light and anti-aliased text
/// would read darker than the same text one-bit. The curve is exact over black and close
/// over the terminal's near-black ground, which is what every label sits on; it holds 0 and
/// 255 where they are, so a glyph's interior and its margins are untouched.
const coverage_lift: [256]u8 = blk: {
    @setEvalBranchQuota(100_000);
    var t: [256]u8 = undefined;
    for (&t, 0..) |*out, a| {
        const cov = @as(f64, @floatFromInt(a)) / 255.0;
        out.* = @intFromFloat(@round(255.0 * std.math.pow(f64, cov, 1.0 / coverage_gamma)));
    }
    break :blk t;
};

/// Run every pixel's alpha of an anti-aliased glyph surface through `coverage_lift`, in
/// place. The surface is SDL_ttf's blended output, ARGB8888 with coverage in alpha; any other
/// format is left as it came.
pub fn liftCoverage(surface: sdl.surface.Surface) void {
    const format = surface.getFormat() orelse return;
    if (format != .packed_argb_8_8_8_8) return;
    const locked = surface.mustLock();
    if (locked) surface.lock() catch return;
    defer if (locked) surface.unlock();
    const bytes = surface.getPixels() orelse return;
    liftAlpha(bytes, surface.getWidth(), surface.getHeight(), surface.getPitch());
}

/// The alpha byte of a native-endian ARGB8888 pixel.
const argb_alpha_byte: usize = if (@import("builtin").cpu.arch.endian() == .little) 3 else 0;

/// `liftCoverage` over raw ARGB8888 rows: `h` rows of `w` pixels, `pitch` bytes apart.
fn liftAlpha(bytes: []u8, w: usize, h: usize, pitch: usize) void {
    for (0..h) |y| {
        const row = bytes[y * pitch ..][0 .. w * 4];
        var i: usize = argb_alpha_byte;
        while (i < row.len) : (i += 4) row[i] = coverage_lift[row[i]];
    }
}

test "coverage lift: empty and full coverage hold, partial coverage rises, and the curve never falls" {
    try std.testing.expectEqual(@as(u8, 0), coverage_lift[0]);
    try std.testing.expectEqual(@as(u8, 255), coverage_lift[255]);
    // Half coverage → the alpha whose encoded blend over black emits half the light.
    try std.testing.expectEqual(@as(u8, 186), coverage_lift[128]);
    for (1..256) |a| {
        try std.testing.expect(coverage_lift[a] >= a);
        try std.testing.expect(coverage_lift[a] >= coverage_lift[a - 1]);
    }
}

test "liftAlpha: only the alpha byte of each pixel changes, and row padding is left alone" {
    // Two rows of one pixel, pitch 8: four bytes of pixel, four of padding.
    var bytes: [16]u8 = @splat(128);
    liftAlpha(&bytes, 1, 2, 8);
    for (0..2) |y| {
        for (0..8) |i| {
            const want: u8 = if (i == argb_alpha_byte) 186 else 128;
            try std.testing.expectEqual(want, bytes[y * 8 + i]);
        }
    }
}

/// `c` with its alpha folded into its colour channels, rounded to the nearest step.
fn premultiplied(c: cb.Color) cb.Color {
    const a: u32 = c.a;
    return .{
        .r = @intCast((@as(u32, c.r) * a + 127) / 255),
        .g = @intCast((@as(u32, c.g) * a + 127) / 255),
        .b = @intCast((@as(u32, c.b) * a + 127) / 255),
        .a = c.a,
    };
}

test "premultiplied: an opaque tint is unchanged, a half tint halves its colour and keeps its alpha" {
    const opaque_tint: cb.Color = .{ .r = 200, .g = 100, .b = 0, .a = 255 };
    try std.testing.expectEqual(opaque_tint, premultiplied(opaque_tint));
    const half = premultiplied(.{ .r = 200, .g = 100, .b = 0, .a = 128 });
    try std.testing.expectEqual(cb.Color{ .r = 100, .g = 50, .b = 0, .a = 128 }, half);
    try std.testing.expectEqual(cb.Color{ .r = 0, .g = 0, .b = 0, .a = 0 }, premultiplied(.{ .r = 255, .g = 255, .b = 255, .a = 0 }));
}

/// Normalize SDL's clip query into the state `setClipRect` must restore. The binding returns
/// `null` both when clipping is disabled and when SDL reports an enabled zero-area rectangle;
/// the separate enable bit disambiguates those states. Any zero rectangle clips everything,
/// so its exact origin is irrelevant.
fn effectiveClip(enabled: bool, reported: ?sdl.rect.IRect) ?sdl.rect.IRect {
    if (!enabled) return null;
    return reported orelse .{ .x = 0, .y = 0, .w = 0, .h = 0 };
}

/// Integer-rect intersection for the clip stack (SDL clip rects are integer px). An empty
/// result (non-overlapping) yields a zero-area rect, which clips everything out — the safe
/// outcome for a cell fully outside its ancestor's clip.
fn intersectIRect(a: sdl.rect.IRect, b: sdl.rect.IRect) sdl.rect.IRect {
    const x0 = @max(a.x, b.x);
    const y0 = @max(a.y, b.y);
    const x1 = @min(a.x + a.w, b.x + b.w);
    const y1 = @min(a.y + a.h, b.y + b.h);
    return .{ .x = x0, .y = y0, .w = @max(0, x1 - x0), .h = @max(0, y1 - y0) };
}

// --- Tests ------------------------------------------------------------------------------
//
// `attach` and `draw` cannot run without a live SDL font/renderer, but their
// correctness rests on a single, SDL-free invariant: both derive the string they act on
// from the *same* accessor, `State.text()`. `attach` measures `st.text() orelse ""` (so
// the reserved layout box matches what will be drawn, and a refused/over-cap string
// reserves a zero box rather than space for text that will never appear); `draw` renders
// `st.text() orelse return` (drawing nothing for that same refused/empty state). These
// tests pin that shared source directly, so the measure-vs-render agreement — the bug
// the whole-refusal rule exists for — is guarded without a graphics context. The wrap
// *routine* itself (`wrap.zig`) is separately and thoroughly tested SDL-free with a fake
// measurer.

test {
    _ = wrap; // pull `wrap.zig`'s SDL-free wrap tests into the feature test binary
}

test "text feature: measure and draw read the same accepted string" {
    var st = State.init();
    try std.testing.expect(st.update("Forage the ridge"));
    // The string attach measures (`st.text() orelse ""`) and the string draw renders
    // (`st.text() orelse return`) are byte-identical — one source of truth.
    const measured = st.text() orelse "";
    const rendered = st.text() orelse "";
    try std.testing.expectEqualStrings("Forage the ridge", measured);
    try std.testing.expectEqualStrings(measured, rendered);
}

test "text feature: an over-cap string measures an empty box and draws nothing" {
    var st = State.init();
    var over: [State.cap + 1]u8 = undefined;
    @memset(&over, 'x');
    try std.testing.expect(!st.update(&over)); // refused whole
    // attach's measured source and draw's rendered source both collapse to nothing, so the
    // node reserves a zero content box and paints no cut string — box and render agree.
    try std.testing.expectEqualStrings("", st.text() orelse "");
    try std.testing.expect(st.text() == null); // draw's `orelse return` path
}

test "text feature: the fit defaults to the single-line fast path and is one variant at a time" {
    var st = State.init();
    try std.testing.expect(st.fit == .free);
    try std.testing.expectEqual(@as(f32, 0), st.fit.wrapWidth());
    try std.testing.expectEqual(State.Overflow.visible, st.fit.overflow());
    try std.testing.expectEqual(@as(f32, 0), st.fit.cellWidth());
    try std.testing.expectEqual(State.Orientation.horizontal, st.fit.orientation());
    try std.testing.expect(st.update("You are not alone here anymore."));

    st.fit = .{ .wrap = 120 };
    try std.testing.expectEqual(@as(f32, 120), st.fit.wrapWidth());
    try std.testing.expectEqual(State.Overflow.visible, st.fit.overflow());

    // A cell replaces the wrap: the union cannot hold both, so no precedence rule is needed.
    st.fit = .{ .cell = .{ .mode = .ellipsis, .width = 64 } };
    try std.testing.expectEqual(@as(f32, 0), st.fit.wrapWidth());
    try std.testing.expectEqual(State.Overflow.ellipsis, st.fit.overflow());
    try std.testing.expectEqual(@as(f32, 64), st.fit.cellWidth());
    try std.testing.expectEqual(State.Orientation.horizontal, st.fit.orientation());

    st.fit = .vertical;
    try std.testing.expectEqual(State.Orientation.counter_clockwise_90, st.fit.orientation());
    try std.testing.expectEqual(State.Overflow.visible, st.fit.overflow());

    // Reused as an ordinary label, nothing of the old constraint lingers.
    st.fit = .free;
    try std.testing.expectEqual(@as(f32, 0), st.fit.cellWidth());
    try std.testing.expectEqual(State.Orientation.horizontal, st.fit.orientation());
    // The fit never mutates the accepted string; measure and render read one buffer.
    try std.testing.expectEqualStrings("You are not alone here anymore.", st.text() orelse "");
}

test "text feature: an over-cap string is still refused whole under any fit" {
    // Neither wrapping nor a cell is a way to smuggle a too-long source past the cap.
    var over: [State.cap + 1]u8 = undefined;
    @memset(&over, 'x');
    for ([_]State.Fit{ .{ .wrap = 200 }, .{ .cell = .{ .mode = .clip, .width = 120 } } }) |fit| {
        var st = State.init();
        st.fit = fit;
        try std.testing.expect(!st.update(&over));
        try std.testing.expect(st.text() == null);
    }
}

test "text feature: a cell measures to the allocated width, not the glyph width" {
    // `remeasure` writes `data_width = fit.cellWidth()` for a cell (it needs a live font for
    // height and baseline, so the width rule is pinned here): the width comes from the fit,
    // never a measurement, and zero is a legal zero-width cell, not the unconstrained case.
    var st = State.init();
    st.fit = .{ .cell = .{ .mode = .clip, .width = 48 } };
    try std.testing.expect(st.update("a string far wider than forty-eight pixels of glyphs"));
    try std.testing.expect(st.fit.overflow() != .visible);
    try std.testing.expectEqual(@as(f32, 48), st.fit.cellWidth());
    st.fit = .{ .cell = .{ .mode = .ellipsis, .width = 0 } };
    try std.testing.expect(st.fit.overflow() != .visible);
    try std.testing.expectEqual(@as(f32, 0), st.fit.cellWidth());
}

test "text feature: the ellipsis token is a single deterministic codepoint (U+2026)" {
    // draw's `.ellipsis` path appends exactly this; pin it so the token never drifts and is
    // valid UTF-8 (measured once, drawn as measured).
    try std.testing.expectEqualStrings("\u{2026}", ellipsis_token);
    try std.testing.expect(std.unicode.utf8ValidateSlice(ellipsis_token));
    try std.testing.expectEqual(@as(usize, 1), std.unicode.utf8CountCodepoints(ellipsis_token) catch 0);
}

test "text feature: enabled empty clip remains enabled-empty; disabled remains disabled" {
    try std.testing.expect(effectiveClip(false, null) == null);
    const empty = effectiveClip(true, null).?;
    try std.testing.expectEqual(@as(i32, 0), empty.w);
    try std.testing.expectEqual(@as(i32, 0), empty.h);

    const reported: sdl.rect.IRect = .{ .x = 3, .y = 4, .w = 20, .h = 10 };
    try std.testing.expectEqual(reported, effectiveClip(true, reported).?);
}

test "text feature: integer clip-rect intersection is the overlap, empties to zero area" {
    // The clip abstraction `drawCached` uses for a `.clip` cell is pure integer-rect math —
    // testable without a renderer. Overlap is the intersection; a disjoint pair yields a
    // zero-area rect (clips everything out — the safe outcome for a cell fully outside its ancestor's clip).
    const a: sdl.rect.IRect = .{ .x = 0, .y = 0, .w = 100, .h = 50 };
    const b: sdl.rect.IRect = .{ .x = 20, .y = 10, .w = 200, .h = 20 };
    const o = intersectIRect(a, b);
    try std.testing.expectEqual(@as(i32, 20), o.x);
    try std.testing.expectEqual(@as(i32, 10), o.y);
    try std.testing.expectEqual(@as(i32, 80), o.w); // min(100,220) - 20
    try std.testing.expectEqual(@as(i32, 20), o.h); // min(50,30) - 10
    // Disjoint → zero area, never negative.
    const d = intersectIRect(.{ .x = 0, .y = 0, .w = 10, .h = 10 }, .{ .x = 100, .y = 100, .w = 10, .h = 10 });
    try std.testing.expectEqual(@as(i32, 0), d.w);
    try std.testing.expectEqual(@as(i32, 0), d.h);
}

test "text feature: tracking is POD state that round-trips; default is the untracked fast path" {
    // `tracking` defaults to 0 (the untracked fast path — one getStringSize measure and one
    // rasterized span). A resolved device-px delta round-trips like
    // `fit`, with no allocator (POD).
    var st = State.init();
    try std.testing.expectEqual(@as(f32, 0), st.tracking); // default: untracked
    try std.testing.expect(st.update("IN REACH"));
    st.tracking = 1; // e.g. +0.07em eyebrow at 11px device rounds to +1px
    try std.testing.expectEqual(@as(f32, 1), st.tracking);
    // Tracking never mutates the accepted string — measure and draw read one buffer.
    try std.testing.expectEqualStrings("IN REACH", st.text() orelse "");
    // Negative (tightening) tracking round-trips too.
    st.tracking = -1;
    try std.testing.expectEqual(@as(f32, -1), st.tracking);
}

test "text feature: an over-cap string is still refused whole even with tracking set" {
    // Tracking is not a way to smuggle a too-long source past the cap.
    var st = State.init();
    st.tracking = 1;
    var over: [State.cap + 1]u8 = undefined;
    @memset(&over, 'x');
    try std.testing.expect(!st.update(&over)); // refused whole, tracked or not
    try std.testing.expect(st.text() == null); // draws nothing
}

test "text feature: counter-clockwise orientation swaps layout axes and clears baseline" {
    const upright = Metrics{ .width = 72, .height = 11, .baseline = 3 };
    try std.testing.expectEqual(upright, orientMetrics(.horizontal, upright));

    const vertical = orientMetrics(.counter_clockwise_90, upright);
    try std.testing.expectEqual(@as(f32, 11), vertical.width);
    try std.testing.expectEqual(@as(f32, 72), vertical.height);
    try std.testing.expectEqual(@as(f32, 0), vertical.baseline);
}

test "text feature: rotated blit is centered on the swapped content box" {
    // Upright texture 72×11 becomes an axis-aligned 11×72 footprint at (20,30).
    const box: ui.Rect = .{ .x = 20, .y = 30, .w = 11, .h = 72 };
    const p = blitPlacement(.counter_clockwise_90, box, 72, 11);
    try std.testing.expectEqual(@as(?f64, 270), p.clockwise_degrees);
    try std.testing.expectEqual(@as(f32, -10.5), p.dst.x);
    try std.testing.expectEqual(@as(f32, 60.5), p.dst.y);
    try std.testing.expectEqual(@as(f32, 72), p.dst.w);
    try std.testing.expectEqual(@as(f32, 11), p.dst.h);

    // Rotating the unrotated destination around its center produces exactly the box bounds.
    const cx = p.dst.x + p.dst.w / 2;
    const cy = p.dst.y + p.dst.h / 2;
    try std.testing.expectEqual(box.x, cx - p.dst.h / 2);
    try std.testing.expectEqual(box.y, cy - p.dst.w / 2);
    try std.testing.expectEqual(box.x + box.w, cx + p.dst.h / 2);
    try std.testing.expectEqual(box.y + box.h, cy + p.dst.w / 2);
}

test "text feature: horizontal blit preserves an integer origin and texture extent" {
    const box: ui.Rect = .{ .x = 7, .y = 9, .w = 80, .h = 20 };
    const p = blitPlacement(.horizontal, box, 42, 14);
    try std.testing.expectEqual(@as(?f64, null), p.clockwise_degrees);
    try std.testing.expectEqual(ui.Rect{ .x = 7, .y = 9, .w = 42, .h = 14 }, p.dst);
}

test "text feature: horizontal blit snaps only its fractional device-pixel origin" {
    const box: ui.Rect = .{ .x = 7.6, .y = 9.4, .w = 80.5, .h = 20.25 };
    const p = blitPlacement(.horizontal, box, 42, 14);
    try std.testing.expectEqual(@as(?f64, null), p.clockwise_degrees);
    try std.testing.expectEqual(ui.Rect{ .x = 8, .y = 9, .w = 42, .h = 14 }, p.dst);

    // The same helper aligns a clipped cell's origin but never rounds its allocated extent.
    try std.testing.expectEqual(
        ui.Rect{ .x = 8, .y = 9, .w = 80.5, .h = 20.25 },
        snapHorizontalOrigin(box),
    );
}

// --- `.fill` measure, SDL-free -------------------------------------------------
//
// `heightForWidth` needs a live font only for the wrap itself; quantization, the fit write and
// the memo live in `fillMeasure`, driven here by a 1px-per-byte fake through the same
// `wrappedMetrics` core `measureWrapped` uses (line skip 10, ascent 8 → baseline 2).

const FakeFonts = struct {
    calls: *usize,
    fn width(_: *const anyopaque, t: []const u8) f32 {
        return @floatFromInt(t.len);
    }
    fn prefixBytes(_: *const anyopaque, t: []const u8, max_w: f32) usize {
        if (max_w <= 0) return 0;
        return @min(t.len, @as(usize, @intFromFloat(max_w)));
    }
    fn wrapped(self: FakeFonts, t: []const u8, _: f32, w: f32, _: f32) ?Metrics {
        self.calls.* += 1;
        const dummy: u8 = 0;
        const m: wrap.Measurer = .{ .ptr = &dummy, .widthFn = width, .prefixBytesFn = prefixBytes };
        return wrappedMetrics(m, t, w, 10, 8);
    }
};

test "text feature: .fill wraps at the floored solved width and the draw width follows it" {
    var st = State.init();
    try std.testing.expect(st.update("aaaa bbbb cccc"));
    st.fit = .{ .fill = 0 };
    try std.testing.expectEqual(@as(f32, 0), st.fit.wrapWidth()); // unmeasured: single line
    var calls: usize = 0;
    // 9.75 floors to 9: "aaaa bbbb" (9) fits, "cccc" wraps → 2 lines.
    const m = fillMeasure(&st, 9.75, FakeFonts{ .calls = &calls }).?;
    try std.testing.expectEqual(@as(f32, 20), m.height);
    try std.testing.expectEqual(@as(f32, 2), m.baseline);
    try std.testing.expectEqual(@as(f32, 9), st.fit.wrapWidth()); // draw/cache key wrap here
    try std.testing.expectEqual(State.Overflow.visible, st.fit.overflow());
}

test "text feature: .fill memo hits on equal inputs and misses on any change" {
    var st = State.init();
    try std.testing.expect(st.update("aaaa bbbb cccc"));
    st.fit = .{ .fill = 0 };
    var calls: usize = 0;
    const fonts = FakeFonts{ .calls = &calls };
    _ = fillMeasure(&st, 9, fonts).?;
    try std.testing.expectEqual(@as(usize, 1), calls);
    // Same inputs, and a fraction that floors to the same width: no font call.
    _ = fillMeasure(&st, 9, fonts).?;
    _ = fillMeasure(&st, 9.5, fonts).?;
    try std.testing.expectEqual(@as(usize, 1), calls);
    // A new width, px, tracking or content each re-measure once.
    try std.testing.expectEqual(@as(f32, 10), fillMeasure(&st, 14, fonts).?.height); // one line
    try std.testing.expectEqual(@as(usize, 2), calls);
    st.px = 12;
    _ = fillMeasure(&st, 14, fonts).?;
    st.tracking = 1;
    _ = fillMeasure(&st, 14, fonts).?;
    try std.testing.expect(st.update("aaaa bbbb dddd"));
    _ = fillMeasure(&st, 14, fonts).?;
    try std.testing.expectEqual(@as(usize, 5), calls);
    _ = fillMeasure(&st, 14, fonts).?;
    try std.testing.expectEqual(@as(usize, 5), calls);
}

test "text feature: .fill measure declines other fits, empty text and sub-pixel widths" {
    var calls: usize = 0;
    const fonts = FakeFonts{ .calls = &calls };
    var st = State.init();
    try std.testing.expect(st.update("aaaa bbbb"));
    st.fit = .{ .wrap = 5 };
    try std.testing.expect(fillMeasure(&st, 5, fonts) == null);
    try std.testing.expectEqual(@as(f32, 5), st.fit.wrapWidth()); // `.wrap` untouched
    st.fit = .free;
    try std.testing.expect(fillMeasure(&st, 5, fonts) == null);
    st.fit = .{ .fill = 7 };
    try std.testing.expect(fillMeasure(&st, 0.5, fonts) == null);
    try std.testing.expectEqual(@as(f32, 0), st.fit.wrapWidth()); // back to the single line
    try std.testing.expect(fillMeasure(&st, std.math.nan(f32), fonts) == null);
    _ = st.update("");
    st.fit = .{ .fill = 0 };
    try std.testing.expect(fillMeasure(&st, 20, fonts) == null);
    try std.testing.expectEqual(@as(usize, 0), calls);
}
// --- `.cell_fill`, SDL-free ---------------------------------------------------

test "text feature: .cell_fill records the floored solved width and keeps the single-line height" {
    var calls: usize = 0;
    const fonts = FakeFonts{ .calls = &calls };
    var st = State.init();
    try std.testing.expect(st.update("What exists, and what does it take?"));
    st.fit = .{ .cell_fill = .{ .mode = .ellipsis, .width = 0 } };
    try std.testing.expectEqual(@as(f32, 0), st.fit.cellWidth()); // unmeasured
    // Null: the build-time single-line `data_height`/`baseline` stand.
    try std.testing.expect(fillMeasure(&st, 380.6, fonts) == null);
    try std.testing.expectEqual(@as(f32, 380), st.fit.cellWidth()); // draw/cache key elide here
    try std.testing.expectEqual(State.Overflow.ellipsis, st.fit.overflow());
    try std.testing.expectEqual(@as(f32, 0), st.fit.wrapWidth()); // single line, never wrapped
    // A new solve re-records; no font measure runs for a cell.
    try std.testing.expect(fillMeasure(&st, 120, fonts) == null);
    try std.testing.expectEqual(@as(f32, 120), st.fit.cellWidth());
    try std.testing.expectEqual(@as(usize, 0), calls);
    try std.testing.expect(st.fill_memo == null);
}

test "text feature: .cell_fill under one px records 0 (draws nothing)" {
    var calls: usize = 0;
    const fonts = FakeFonts{ .calls = &calls };
    var st = State.init();
    try std.testing.expect(st.update("abc"));
    st.fit = .{ .cell_fill = .{ .mode = .clip, .width = 50 } };
    try std.testing.expect(fillMeasure(&st, 0.9, fonts) == null);
    try std.testing.expectEqual(@as(f32, 0), st.fit.cellWidth());
    try std.testing.expectEqual(State.Overflow.clip, st.fit.overflow());
    st.fit.cell_fill.width = 50;
    try std.testing.expect(fillMeasure(&st, std.math.nan(f32), fonts) == null);
    try std.testing.expectEqual(@as(f32, 0), st.fit.cellWidth());
    try std.testing.expectEqual(@as(usize, 0), calls);
}

test "text feature: a .cell_fill reserves no data_width; a .cell keeps its allocated width" {
    // `remeasure`'s cell branch (it needs a live font for height and baseline, so the width
    // rule is pinned through `cellBoxWidth`): a solved `.cell_fill` width never feeds back
    // into the box, so `style.apply`'s re-measure cannot widen the cell's parent.
    try std.testing.expectEqual(@as(f32, 0), cellBoxWidth(.{ .cell_fill = .{ .mode = .ellipsis, .width = 0 } }));
    try std.testing.expectEqual(@as(f32, 0), cellBoxWidth(.{ .cell_fill = .{ .mode = .clip, .width = 380 } }));
    try std.testing.expectEqual(@as(f32, 48), cellBoxWidth(.{ .cell = .{ .mode = .clip, .width = 48 } }));
    // The measure path leaves an authored `.cell` alone.
    var calls: usize = 0;
    var st = State.init();
    try std.testing.expect(st.update("abc"));
    st.fit = .{ .cell = .{ .mode = .ellipsis, .width = 64 } };
    try std.testing.expect(fillMeasure(&st, 10, FakeFonts{ .calls = &calls }) == null);
    try std.testing.expectEqual(@as(f32, 64), st.fit.cellWidth());
}
