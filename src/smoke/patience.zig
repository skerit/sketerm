//! How long the screen rigs wait for something to appear. Such a wait ends
//! in a failure, so a long limit costs a passing run nothing, and beside
//! other programs a first dialog takes 20 s.

/// Times what an idle machine needs.
pub const TIMES: i64 = 4;

/// The limit for a wait of `ms`. A short one is a poll, or proves that
/// nothing comes, and stays what it is.
pub fn wait(ms: i64) i64 {
    return if (ms >= 5_000) ms * TIMES else ms;
}
