//! Event sequence numbers on the wire (`u64`).

use crate::json::{Json, natural};
use std::fmt;

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, PartialOrd, Ord)]
pub struct Seq(u64);

impl Seq {
    /// Parses a non-negative integer string (`-0` is 0).
    pub fn parse(text: &str) -> Option<Seq> {
        natural(text)?.parse().ok().map(Seq)
    }

    pub fn next(self) -> Seq {
        Seq(self.0.saturating_add(1))
    }

    /// Whether `to` crossed a multiple of `step` that `from` had not.
    pub fn passes(from: &Seq, to: &Seq, step: u64) -> bool {
        to.0 / step > from.0 / step
    }

    pub fn as_u64(self) -> u64 {
        self.0
    }

    pub fn to_u64(self) -> Option<u64> {
        Some(self.0)
    }
}

impl From<u64> for Seq {
    fn from(n: u64) -> Seq {
        Seq(n)
    }
}

impl PartialEq<u64> for Seq {
    fn eq(&self, n: &u64) -> bool {
        self.0 == *n
    }
}

impl From<&Seq> for Json {
    fn from(seq: &Seq) -> Json {
        Json::Number(seq.0.to_string())
    }
}

impl fmt::Display for Seq {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}", self.0)
    }
}
