//! The simulation's one source of chance, a struct of its own (`sim.Resources.random`): every
//! uncertain outcome is rolled against it, so every actor draws from the same stream. A new run
//! carries it on, since rewinding it would make every run replay the first one's luck.

const std = @import("std");

prng: std.Random.DefaultPrng = std.Random.DefaultPrng.init(0),

/// A `std.Random` over the stream: call `.float(f32)`, `.boolean()` and the like on it.
pub fn random(self: *@This()) std.Random {
    return self.prng.random();
}
