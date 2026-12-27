//! The game's palette — art direction, values only. The `Theme` *shape* it fills in
//! belongs to the UI foundation (`ui_client/theme.zig`), which paints from its own plain
//! defaults when no palette is installed; this module is what makes the HUD look like
//! this game rather than like a default toolkit.
//!
//! One palette, and `build_ui` installs it by assigning `theme` onto `ctx.inner.theme`:
//! a dim amber terminal — near-black grounds, warm greys for ink, an ochre accent, and
//! `warn`/`danger` kept off that ramp so a severity still reads as a severity. Nothing else
//! of it lives on `Resources`: a template that wants a colour outside the theme reads it here.

const std = @import("std");
const uitheme = @import("ha").ui_client.theme;

const rgb = uitheme.rgb;

const Theme = uitheme.Theme;

pub const theme = Theme{
    .bg = rgb(14, 12, 9),
    .panel = rgb(21, 18, 15),
    .line = rgb(35, 34, 30),
    .line2 = rgb(60, 58, 51),
    .dim = rgb(119, 116, 106),
    .fg = rgb(181, 176, 161),
    .acc = rgb(166, 150, 113),
    .warn = rgb(215, 170, 76),
    .danger = rgb(210, 86, 66),
    .good = rgb(143, 155, 115), // #8f9b73 — a desaturated olive that reads positive on the amber ramp
    .ground = rgb(9, 8, 6), // #090806 — the window around the framed terminal, a notch below `bg` (#0e0c09)
};

/// The six resource/sector colors — Food, Fiber, Fuel, Metal, Minerals, Biomass. These are
/// **game content**, not foundation `Theme` roles: the engine has no notion of a "resource",
/// so they are a fixed record authored here, for a template to sample by name.
pub const ResourceColors = struct {
    food: uitheme.Color = rgb(217, 121, 102), // #d97966
    fiber: uitheme.Color = rgb(91, 159, 196), // #5b9fc4
    fuel: uitheme.Color = rgb(213, 166, 78), // #d5a64e
    metal: uitheme.Color = rgb(132, 151, 163), // #8497a3
    minerals: uitheme.Color = rgb(154, 124, 180), // #9a7cb4
    biomass: uitheme.Color = rgb(120, 162, 118), // #78a276
};

/// The resource colors as authored.
pub const resources = ResourceColors{};

test "the palette overrides every default role" {
    const base: Theme = .{};
    inline for (@typeInfo(Theme).@"struct".field_names) |name| {
        try std.testing.expect(!std.meta.eql(@field(base, name), @field(theme, name)));
    }
}
