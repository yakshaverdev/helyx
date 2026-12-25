//! Wire transport primitives for Helyx clients (ADR 0019): the protocol 1
//! handshake (`challenge` -> `hello` -> `welcome`/`refused`), Ed25519 peer
//! keys, pairing links, and bounded wire JSON. It does no I/O; post-welcome
//! protocol state and event folding live in `clients/shared/wire/`.

mod check;
pub mod handshake;
pub mod json;
pub mod key;
pub mod link;

pub use check::{Broken, Checked};
