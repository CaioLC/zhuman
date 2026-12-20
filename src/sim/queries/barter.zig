//! The reads of a passerby trade (`systems/barter.zig` resolves one): a quote's refusal as the
//! handler's reason (`reasonOf`), the tag of the good a tool `Ware` stands for (`goodOf`), and
//! whether the passerby offers a ware to an agent (`offered`). The trade dialog reads the last two,
//! and `barter.resolve` asks all three as it revalidates a quote.

const market = @import("./market.zig");
const capital = @import("./capital.zig");
const roster = @import("../formats/roster.zig");
const market_mod = @import("../market.zig");
const ecs = @import("../ecs.zig");
const events = @import("../events.zig");

const World = ecs.World;
const Entity = ecs.Entity;
const Tag = ecs.Tag;
const Ware = market_mod.Ware;
const Reason = events.Refused.Reason;

/// A quote's refusal as the handler's reason, by name; null when the quote is takeable.
pub fn reasonOf(r: market_mod.Refusal) ?Reason {
    return switch (r) {
        .none => null,
        inline else => |tag| @field(Reason, @tagName(tag)),
    };
}

/// The tag of the good a tradeable tool `Ware` stands for, or null for food and materials, which
/// are stockpiles rather than one good. The passerby's good slots carry the manufactured Act I
/// unlockers, the fishing rod and hatchet, the fishing net, and the work gloves and cookpot.
pub fn goodOf(w: Ware) ?Tag {
    return switch (w) {
        .food, .biomass => null,
        .fish_hook => .FishingRod,
        .whetstone => .Hatchet,
        .fish_net => .FishingNet,
        .work_gloves => .WorkGloves,
        .cookpot => .Cookpot,
    };
}

/// Whether the passerby offers `ware` to agent `e`: a lot with a prerequisite only to a holder
/// of that tool (`market.prerequisite`); every other ware always. A lot not offered is absent
/// from the dialog, and a buy of one is refused.
pub fn offered(w: *const World, e: Entity, cat: *const roster.Catalog, ware: Ware) bool {
    const pre = market.prerequisite(ware) orelse return true;
    return capital.owns(w, e, cat, goodOf(pre).?);
}
