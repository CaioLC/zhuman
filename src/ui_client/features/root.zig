//! The **feature interface** and registry. A *feature* is one kind of thing a node can
//! be — text, a fill, an image, an svg — as one module declaring `name`, `Payload` and `draw`
//! (required) and `State` and `attach` (optional).
//!
//! `RenderData` is hand-written and `assertFeature` fails the build if it drifts from `list`, so
//! a new feature needs a module, a `list` entry and a matching `RenderData` field.

const std = @import("std");
const cb = @import("../ctx_binding.zig");

pub const text = @import("text.zig");
pub const fill = @import("fill.zig");
pub const outline = @import("outline.zig");
pub const image = @import("image.zig");
pub const svg = @import("svg.zig");
pub const geometry = @import("geometry.zig");
pub const glyph_grid = @import("glyph_grid.zig");

/// The registered features, **in draw order** (back → front): a solid fill under any
/// image/vector, under a glyph grid, under text, with the outline ring last so it shows over
/// opaque tiles.
/// The list's order *is* the z-order — the render walk (`draw.draw_tree`) iterates it
/// per node. Add a feature by adding its module and one entry here (and its `RenderData`
/// field). Only nodes sharing several aspects (a button's text+outline) see the order.
pub const list = .{ fill, image, svg, geometry, glyph_grid, text, outline };

/// Compile-time conformance check for one feature `F` — the closest Zig gets to
/// "implements Interface". Verifies the required surface *and* that the hand-written
/// `RenderData` has a matching field, so the descriptor can't silently drift from the
/// list (a listed feature whose field is missing/mistyped is a build error, not a
/// silently-undrawn aspect). Run over the whole `list` in the `comptime` block below.
pub fn assertFeature(comptime F: type) void {
    if (!@hasDecl(F, "name")) @compileError(@typeName(F) ++ ": a feature must declare `pub const name`");
    if (!@hasDecl(F, "Payload")) @compileError(@typeName(F) ++ ": a feature must declare `pub const Payload`");
    if (!@hasDecl(F, "draw")) @compileError(@typeName(F) ++ ": a feature must declare `pub fn draw`");
    if (!@hasField(cb.RenderData, F.name))
        @compileError("RenderData has no field '" ++ F.name ++ "' for feature " ++ @typeName(F));
    if (@FieldType(cb.RenderData, F.name) != F.Payload)
        @compileError("RenderData." ++ F.name ++ " type does not match feature Payload for " ++ @typeName(F));
}

comptime {
    for (list) |F| assertFeature(F);
}

// --- Ergonomic attach wrappers -------------------------------------------------
// The `data_*` mixin names: thin aliases onto the owning feature's `attach`, so call sites
// name the mixin while the definition lives with its feature.

pub const data_text = text.attach;
pub const data_img = image.attach_texture;
pub const data_sprite = image.attach_sprite;
pub const data_svg = svg.attach;
pub const data_polygon = geometry.attach_polygon;
pub const data_polyline = geometry.attach_polyline;
pub const data_gradient = geometry.attach_gradient;
pub const data_glyph_grid = glyph_grid.attach;

test {
    std.testing.refAllDecls(@This());
    _ = paint;
    _ = text;
    _ = fill;
    _ = outline;
    _ = image;
    _ = svg;
    _ = geometry;
    _ = glyph_grid;
}

const paint = @import("paint.zig");
