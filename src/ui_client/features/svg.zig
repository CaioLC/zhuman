//! `svg` feature: the feature with a *resource-owning, invalidating* state, the shape `text`
//! and `img` do not have.
//!
//! An SVG is expensive to rasterize, so — unlike `text` (re-rasterized every frame) —
//! its `State` (`SvgState`) **caches** the produced texture, and `attach` re-rasterizes
//! only when the source or size changes (a hash compare, cheap to do every frame). That
//! cached texture is a GPU resource, so `SvgState.deinit` frees it and the pool's
//! eviction hook (`cache.zig`) calls it when the node disappears — without which every
//! scrolled-away / closed SVG would leak a texture. Rasterization is SDL_image
//! (`build.zig` enables `ext_image` + SVG), decoding the SVG document from memory: the
//! source is the file's bytes, which the game compiles in.

const std = @import("std");
const ui = @import("ui");
const sdl = @import("sdl3");
const cb = @import("../ctx_binding.zig");
const paint = @import("paint.zig");

const UiCtx = cb.UiCtx;
const Node = cb.Node;

pub const name = "svg";
pub const Payload = ?cb.Color; // tint
pub const State = cb.UiState.SvgState;

/// Give `node` a cached SVG raster of the document `source`, drawn at `px`×`px`, tinted
/// `theme.fg` by default (the caller may recolor `node.render_data.svg`). Re-rasterizes only
/// when `source`/`px` change, so the expensive load happens once and then never until the
/// source does — the invalidation `text` doesn't need and `img` can't express.
pub fn attach(ctx: *UiCtx, node: *Node, source: []const u8, px: f32) !void {
    const st = node.state(ctx, State);
    const k = key_of(source, px);
    if (st.src_key != k) {
        st.deinit(); // free the previous rasterization (if any) before replacing it
        st.tex = rasterize(ctx.res.platform.renderer.*, source) catch null;
        st.src_key = k;
    }
    node.size = ui.features.Size.initContent(px, px);
    node.render_data.svg = ctx.res.view.theme.fg;
}

/// Blit the cached raster over the node's content box, tinted `c`.
pub fn draw(u: *UiCtx, node: *Node, c: cb.Color, opacity: f32) void {
    const tex = node.state(u, State).tex orelse return;
    const r = paint.content(node) orelse return;
    const col = paint.applyOpacity(c, opacity); // subtree dimming
    // Honor the tint alpha explicitly rather than relying on the texture's
    // default blend mode, so a dimmed/translucent icon composites consistently.
    tex.setBlendMode(.blend) catch {};
    tex.setColorMod(col.r, col.g, col.b) catch {};
    tex.setAlphaMod(col.a) catch {};
    u.res.platform.renderer.renderTexture(tex, null, paint.frect(r)) catch return;
}

fn rasterize(renderer: sdl.render.Renderer, source: []const u8) !sdl.render.Texture {
    const stream = try sdl.io_stream.Stream.initFromConstMem(source);
    return sdl.image.loadTextureTypedIo(renderer, stream, true, "SVG");
}

/// Invalidation key: the source document folded with the target size. A change in either
/// misses the cache and triggers a re-rasterization in `attach`.
fn key_of(source: []const u8, px: f32) u64 {
    var h = std.hash.Wyhash.init(0);
    h.update(source);
    h.update(std.mem.asBytes(&px));
    return h.final();
}
