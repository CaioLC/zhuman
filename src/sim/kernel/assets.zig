//! The files the game draws with, compiled into the binary so the executable runs from any
//! folder with nothing beside it. `build.zig` names each file as an import of its own
//! (`asset_files`), the way it names the roster files, because `assets/` sits outside `src/`.

const std = @import("std");
const sdl = @import("sdl3");

/// The UI typeface, JetBrains Mono NL Regular. Its license, `JetBrainsMono-OFL.txt`, is
/// installed next to every packaged build.
pub const font: []const u8 = @embedFile("JetBrainsMonoNL-Regular.ttf");

/// The 2×2 sheet of 512px capital-good icons.
pub const icons: []const u8 = @embedFile("icons.png");

/// The distribution-shape curves an action tile shows.
pub const svg = struct {
    pub const dist_normal: []const u8 = @embedFile("dist_normal.svg");
    pub const dist_poisson: []const u8 = @embedFile("dist_poisson.svg");
    pub const dist_uniform: []const u8 = @embedFile("dist_uniform.svg");
    pub const dist_exponential: []const u8 = @embedFile("dist_exponential.svg");
    pub const dist_fixed: []const u8 = @embedFile("dist_fixed.svg");
};

/// Decode an embedded image (`icons`, or an `svg`) into a texture.
pub fn texture(renderer: sdl.render.Renderer, bytes: []const u8) !sdl.render.Texture {
    const stream = try sdl.io_stream.Stream.initFromConstMem(bytes);
    return sdl.image.loadTextureIo(renderer, stream, true);
}

test "the embedded files are the ones the names say" {
    try std.testing.expect(std.mem.startsWith(u8, icons, "\x89PNG"));
    try std.testing.expect(std.mem.find(u8, svg.dist_normal, "<svg") != null);
    try std.testing.expect(font.len > 100_000);
}
