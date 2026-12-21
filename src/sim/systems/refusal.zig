//! Why an operation refused: what `actions.begin`, `capital.begin`, `actions.cancel` and
//! `barter.resolve` answer when they change nothing. A quote's standing maps onto it by name.

pub const Reason = enum {
    /// No such recipe for this agent: not held, not buildable, or one the roster does not have.
    unavailable,
    /// A gate does not pass: a good, a building or a recipe it names is not held.
    needs,
    /// The body is occupied.
    busy,
    /// The energy price would take vigor to zero.
    energy,
    /// An input is short.
    short,
    /// No work is in progress.
    nothing_to_cancel,
    /// The passerby has gone.
    departed,
    /// The quote was made by a passerby who is no longer the one here.
    stale,
    /// The passerby has no more of it, or wants no more.
    sold_out,
    /// The agent cannot cover the price.
    unaffordable,
    /// The agent does not own the good it offers, or the tool a lot waits on.
    not_owned,
};
