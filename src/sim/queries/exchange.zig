//! The reads of the Exchange (its price and the population it waits on are `market.zig`'s
//! `exchange`; `systems/exchange.zig` raises it): where it stands (`lifecycle`, answered as a
//! `Lifecycle`) and how many of its price's stockpiles an agent holds too little of
//! (`shortKinds`). The Act II card reads the lifecycle, and the `RaiseExchange` handler asks both
//! again at apply time.

const std = @import("std");
const comp = @import("../components.zig");
const ecs = @import("../ecs.zig");
const roster = @import("../formats/roster.zig");
const text = @import("../kernel/text.zig");
const holdings = @import("./holdings.zig");
const market_mod = @import("../market.zig");

const World = ecs.World;
const cost = market_mod.exchange.cost;
const people_needed = market_mod.exchange.people_needed;

/// Where the Exchange stands: locked until its conditions are met, unfunded while an input is
/// short, ready to raise, then done.
pub const Lifecycle = enum { locked, unfunded, ready, done };

/// The Exchange's lifecycle: standing once raised; locked until the settlement is strictly
/// more than 500 people; then unfunded while any input is short.
pub fn lifecycle(standing: bool, people: f32, short_kinds: u32) Lifecycle {
    if (standing) return .done;
    if (!(people > people_needed)) return .locked;
    return if (short_kinds > 0) .unfunded else .ready;
}

/// How many of the price's stockpiles the agent holds too little of, each the total of the goods
/// that count toward it (`holdings.total`).
pub fn shortKinds(w: *const World, e: ecs.Entity) u32 {
    var n: u32 = 0;
    inline for (@typeInfo(roster.Cost).@"struct".field_names) |field| {
        if (comptime (@FieldType(roster.Cost, field) != f32 or std.mem.eql(u8, field, "energy") or std.mem.eql(u8, field, "hours"))) continue;
        const need = @field(cost, field);
        if (need > 0 and holdings.total(w, e, @field(comp, text.pascal(field))) < need) n += 1;
    }
    return n;
}
