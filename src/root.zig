comptime {
    // This will ensure that the file 'api.zig' is always discovered (as long as this file is discovered).
    // It is useful if 'api.zig' contains important exported declarations.
    // _ = @import("sdl3");
}
pub const sdl = @import("sdl3");
pub const ui = @import("ui");
pub const ui_client = @import("./ui_client/root.zig");
pub const UiCtx = ui_client.UiCtx;
// `font` and `assets` live in `sim/kernel/` but import `sdl3`, which `test-sim` does not give
// the sim, so the library names them here and `sim/root.zig` does not.
pub const font = @import("./sim/kernel/font.zig");
pub const assets = @import("./sim/kernel/assets.zig");
pub const palette = @import("./palette.zig");
pub const tokens = @import("./tokens.zig");
pub const host = @import("./host.zig");
pub const settings_file = @import("./sim/formats/settings_file.zig");
pub const sim = @import("./sim/root.zig");

test {
    _ = ui;
    _ = ui_client;
    _ = palette;
    _ = tokens;
    _ = host;
    _ = settings_file;
    _ = font;
    _ = assets;
    _ = sim;
}
