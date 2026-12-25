//! The thin WebSocket transport tunnel of the Helyx client kit (ADR 0019):
//! TCP/TLS 1.3 with SPKI certificate pinning, Ed25519/token handshake,
//! pairing state persistence, route failover, reconnect loop, watchdog
//! deadlines, and bounded inbound frame batching. Post-welcome protocol logic
//! lives in `clients/shared/wire/`.
//!
//! The feature `stub` builds test support that only tests enable: the loopback
//! stub server and the send-buffer cap on the socket so send-batch deadline
//! tests cannot fit in OS buffers. No host build enables `stub`.

mod server;
pub mod socket;
pub mod state;
#[cfg(feature = "stub")]
pub mod stub;
pub mod tls;
pub mod tunnel;

pub use server::{Route, Server};
pub use state::{FileStore, State, Store};
pub use tunnel::{
    TunnelCommand, TunnelEvent, TunnelHandle, TunnelSnapshot, TunnelSource, TunnelStatus,
    run_tunnel, run_tunnel_pair, run_tunnel_pair_with, run_tunnel_with, spawn_tunnel,
    spawn_tunnel_pair, spawn_tunnel_pair_with, spawn_tunnel_with,
};
