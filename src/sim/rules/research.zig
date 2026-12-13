//! `rules/research` — the progression logic for the Act II STRUCTURE board: the adjacency rule
//! and atomic research resolution, operating over the **authored roster** (`roster.zig`)
//! and an agent's live `comp.Research` state array. The canonical entry state is seeded by
//! `comp.Research.entry(cat)` at the curtain (`systems/curtain.zig`); this module promotes and
//! establishes tiles from there.
//!
//! The board is the catalog's technology table (rings 1..4) keyed by catalog index — the same
//! stable key `comp.Research.state` is indexed by. Ring 0 is a logical Researched neighbor for
//! ring-1 adjacency only — it has no record and is never counted among the tiles.
//!
//! Unlike `hex`, it reads the authored data (`roster.Catalog`) and the agent's state
//! (`comp.Research`). It owns no rendering, palette, or SDL — the rendering layer reads a
//! `comp.Research`'s per-tile state and the catalog's records and draws the bodies itself; it
//! never recomputes adjacency.
//!
//! Adjacency rule: a Locked tile becomes Available when at least one of its six neighbors
//! with a **strictly lower ring number** is Researched. Researching a tile recomputes only its
//! outward neighbors; nothing unrelated opens.

const std = @import("std");
const hex = @import("../kernel/hex.zig");
const roster = @import("../kernel/roster.zig");
const comp = @import("../components.zig");

const Axial = hex.Axial;
const State = roster.TechState;
const Resource = roster.Resource;
const Catalog = roster.Catalog;
const Technology = roster.Technology;
const Research = comp.Research;

/// Convert an authored board coordinate (`roster.Coord`) to the pure hex geometry's `Axial`.
/// The two carry the same `(q, r)`; the board's adjacency math lives in `hex`, so a tile's
/// authored coordinate crosses into that geometry here.
fn axial(c: roster.Coord) Axial {
    return .{ .q = c.q, .r = c.r };
}

/// A held balance of the research resources, indexed by `@backingInt(Resource)`. Used to test
/// affordability and to apply an atomic research deduction. The six research currencies (Food,
/// Fiber, Fuel, Metal, Minerals, Biomass) are the only ones a cost ever names; Coin and generic
/// Materials have slots here but are never a research price.
pub const Balances = struct {
    amounts: [res_count]u32 = @splat(0),

    const res_count = @typeInfo(Resource).@"enum".field_names.len;

    pub fn get(self: Balances, r: Resource) u32 {
        return self.amounts[@backingInt(r)];
    }

    pub fn set(self: *Balances, r: Resource, v: u32) void {
        self.amounts[@backingInt(r)] = v;
    }

    pub fn add(self: *Balances, r: Resource, v: u32) void {
        self.amounts[@backingInt(r)] += v;
    }
};

/// One unmet resource requirement, for a factual deficit readout (show the factual deficit
/// only, no acquisition-route advice).
pub const Deficit = struct {
    resource: Resource,
    /// How much more is needed beyond the current balance.
    short: u32,
};

/// The resources a tile's cost names, in `Resource` order.
pub fn costResources(tech: *const Technology, out: *[resource_count]Resource) []Resource {
    var n: usize = 0;
    for (std.enums.values(Resource)) |r| if (tech.cost.get(r) > 0) {
        out[n] = r;
        n += 1;
    };
    return out[0..n];
}

const resource_count = @typeInfo(Resource).@"enum".field_names.len;

/// The research cost of resource `r` on a tile. The authored quantities are whole numbers
/// (`assets/roster/technologies.zon`); they are rounded to the nearest unit for the integer
/// balance the board spends.
pub fn costOf(tech: *const Technology, r: Resource) u32 {
    return @intFromFloat(@round(tech.cost.get(r)));
}

/// The number of authored technologies — the number of board tiles (`roster` holds rings 1..4).
pub fn tileCount(cat: *const Catalog) usize {
    return cat.technologies.len;
}

/// The state of the tile at catalog `index`.
pub fn state(board: *const Research, index: usize) State {
    return board.state[index];
}

/// The state of the tile with stable id `id`, or `null` if the catalog has no such tile.
pub fn stateOf(cat: *const Catalog, board: *const Research, id: []const u8) ?State {
    const i = cat.techIndex(id) orelse return null;
    return board.state[i];
}

/// Whether a coordinate counts as a Researched neighbor for adjacency. Ring 0 (the foundation)
/// is always a logical Researched neighbor; any authored tile counts only if its current
/// state is `researched`.
fn researchedAt(cat: *const Catalog, board: *const Research, coord: Axial) bool {
    if (hex.ring(coord) == 0) return true; // the foundation is a logical Researched neighbor
    for (cat.technologies, 0..) |t, i| if (axial(t.coord).eql(coord))
        return board.state[i] == .researched;
    return false; // off-board or no tile
}

/// Whether the tile at catalog `index` qualifies as Available under the adjacency rule: at
/// least one neighbor with a **strictly lower ring** is Researched. (A Researched tile trivially
/// also satisfies this; the rule governs the Locked→Available promotion.)
pub fn qualifiesAvailable(cat: *const Catalog, board: *const Research, index: usize) bool {
    const coord = axial(cat.technologies[index].coord);
    const my_ring = hex.ring(coord);
    var buf: [6]Axial = undefined;
    const ns = hex.neighbors(coord, &buf);
    for (ns) |nb| {
        if (hex.ring(nb) < my_ring and researchedAt(cat, board, nb)) return true;
    }
    return false;
}

/// Recompute every Locked tile's eligibility and promote those that now qualify to Available.
/// Available/Researched tiles are left untouched (promotion is one-way: it never
/// demotes). Returns the number of tiles promoted.
pub fn recomputeLocked(cat: *const Catalog, board: *Research) u32 {
    var promoted: u32 = 0;
    for (0..cat.technologies.len) |i| {
        if (board.state[i] == .locked and qualifiesAvailable(cat, board, i)) {
            board.state[i] = .available;
            promoted += 1;
        }
    }
    return promoted;
}

/// Recompute only the **outward neighbors** of the tile at `index` (researching a tile
/// changes only its immediate outward neighbors from Locked to Available; nothing unrelated
/// opens). An outward neighbor is one on a strictly higher ring.
fn promoteOutwardNeighbors(cat: *const Catalog, board: *Research, index: usize) void {
    const coord = axial(cat.technologies[index].coord);
    const my_ring = hex.ring(coord);
    var buf: [6]Axial = undefined;
    const ns = hex.neighbors(coord, &buf);
    for (ns) |nb| {
        if (hex.ring(nb) <= my_ring) continue; // only outward
        for (cat.technologies, 0..) |nt, j| if (axial(nt.coord).eql(nb)) {
            if (board.state[j] == .locked and qualifiesAvailable(cat, board, j))
                board.state[j] = .available;
        };
    }
}

/// Whether the given tile's authored cost is fully affordable from `bal`.
pub fn affordable(tech: *const Technology, bal: Balances) bool {
    var buf: [resource_count]Resource = undefined;
    for (costResources(tech, &buf)) |r| {
        if (bal.get(r) < costOf(tech, r)) return false;
    }
    return true;
}

/// Fill `out` with the factual deficits for an unaffordable tile and return the slice. `out`
/// must hold one per resource the cost names.
pub fn deficits(tech: *const Technology, bal: Balances, out: []Deficit) []Deficit {
    var n: usize = 0;
    var buf: [resource_count]Resource = undefined;
    for (costResources(tech, &buf)) |r| {
        const need = costOf(tech, r);
        const have = bal.get(r);
        if (have < need) {
            out[n] = .{ .resource = r, .short = need - have };
            n += 1;
        }
    }
    return out[0..n];
}

/// The outcome of a research attempt.
pub const ResearchResult = enum {
    /// Not Available (Locked, or already Researched) — nothing changed.
    not_available,
    /// Available but the balance cannot pay the full bundle — nothing changed (never a
    /// partial payment).
    unaffordable,
    /// Paid atomically; the tile is now Researched and its outward neighbors recomputed.
    researched,
};

/// Attempt to research the tile at catalog `index`, paying from `bal` (research resolution):
/// verify it is Available and fully affordable; deduct the complete bundle atomically; mark it
/// Researched on `research`; recompute only its outward neighbors. On any failure nothing
/// changes and `bal` is untouched.
pub fn research(cat: *const Catalog, board: *Research, index: usize, bal: *Balances) ResearchResult {
    if (board.state[index] != .available) return .not_available;
    const tech = &cat.technologies[index];
    if (!affordable(tech, bal.*)) return .unaffordable;
    // Atomic deduction — affordability was proven above, so no entry underflows.
    var buf: [resource_count]Resource = undefined;
    for (costResources(tech, &buf)) |r| bal.amounts[@backingInt(r)] -= costOf(tech, r);
    board.state[index] = .researched;
    promoteOutwardNeighbors(cat, board, index);
    return .researched;
}

/// How many material-reference dots a tile carries (ring 1 = 6, ring 2 = 18, ring 3 =
/// 36, ring 4 = 66 in all): its own wedges up to ring 2, two from ring 3, three on a ring-4
/// hybrid.
pub fn markerCount(coord: roster.Coord) usize {
    const a = axial(coord);
    const n = hex.ring(a);
    const hybrid = switch (hex.classify(a)) {
        .hybrid => true,
        else => false,
    };
    if (n == 4 and hybrid) return 3;
    if (n >= 3) return 2;
    return if (hybrid) 2 else 1;
}

/// The wedge of a research resource, or null for one with no wedge (coin).
fn wedgeOf(r: Resource) ?hex.Wedge {
    return switch (r) {
        .food => .food,
        .fiber => .fiber,
        .fuel => .fuel,
        .metal => .metal,
        .minerals => .minerals,
        .biomass => .biomass,
        .coin => null,
    };
}

/// The material-reference dots of a tile, in order: its own wedges first, then the resources
/// its cost names that are not already shown, to `markerCount`. Fills `out` and returns the
/// slice; a tile whose cost cannot supply its count returns fewer (the catalog test fails it).
pub fn materialMarkers(t: *const Technology, out: *[3]hex.Wedge) []hex.Wedge {
    const want = markerCount(t.coord);
    var n: usize = 0;
    switch (hex.classify(axial(t.coord))) {
        .foundation => {},
        .pure => |p| {
            out[0] = p.wedge;
            n = 1;
        },
        .hybrid => |h| {
            out[0] = h.wedge;
            out[1] = h.wedge.next();
            n = 2;
        },
    }
    var buf: [resource_count]Resource = undefined;
    for (costResources(t, &buf)) |r| {
        if (n >= want) break;
        const w = wedgeOf(r) orelse continue;
        if (std.mem.findScalar(hex.Wedge, out[0..n], w) == null) {
            out[n] = w;
            n += 1;
        }
    }
    return out[0..@min(n, want)];
}

/// Count tiles in a given state — for tests and HUD summaries.
pub fn countState(cat: *const Catalog, board: *const Research, s: State) u32 {
    var n: u32 = 0;
    for (0..cat.technologies.len) |i| if (board.state[i] == s) {
        n += 1;
    };
    return n;
}
