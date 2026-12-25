//! Thin authenticated WebSocket transport tunnel (ADR 0019).
//!
//! Owns TCP/TLS 1.3 + SPKI certificate pinning, Ed25519/token handshake
//! (`challenge` -> `hello` -> `welcome`/`refused`), pairing state persistence,
//! route failover, reconnect loop, watchdog deadlines, and bounded inbound
//! frame batching. Delivers both status transitions and post-welcome JSON text
//! frames through **one** ordered `on_event` callback tagged with a monotonic
//! connection `epoch` (`>= 1`), so async JS bridges (Tauri `Channel`, Expo
//! native modules) can never reorder status and frames.

use crate::server::{Route, Server};
use crate::socket::{Transport, WAITS, Waits, Watchdog};
use crate::state::Store;
use helyx_client_core::client::UNAUTHORIZED;
use helyx_client_core::handshake::{Handshake, Step};
use helyx_client_core::json::{self, Limits, REQUEST_BYTES, SERVER_FRAME_BYTES};
use helyx_client_core::link::Link;
use std::io::ErrorKind;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, TryRecvError, channel};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::Instant;
use tungstenite::error::ProtocolError;
use tungstenite::protocol::WebSocketConfig;
use tungstenite::{Error, Message, WebSocket};

/// Maximum frame size before `welcome` (64 KiB, matching `net.rs`).
const HANDSHAKE_FRAME_BYTES: usize = 65_536;
/// Maximum text frames drained in one non-blocking inbound batch.
const MAX_BATCH_FRAMES: usize = 64;
/// Maximum total bytes drained in one non-blocking inbound batch (1 MiB).
/// A single valid frame larger than this limit is delivered alone in its own batch.
const MAX_BATCH_BYTES: usize = 1_048_576;

/// Source of the `Server` for each connection attempt.
pub type TunnelSource = dyn Fn() -> Result<Server, String> + Send;

/// Transport connection status emitted by the tunnel (mirrors `TunnelStatus` in
/// `clients/shared/wire/types.ts`).
///
/// Note: `Error` is terminal for protocol breaks, `4401` auth refusals, failed
/// pairing saves, and initial connect failures, but is **retryable** when
/// emitted for a failing `source()` before the first `welcome` (e.g., while a
/// local server is still starting up and has not written its port file yet).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TunnelStatus {
    Starting,
    Connected {
        extensions: Vec<String>,
        remote: Option<String>,
    },
    Reconnecting,
    Refused {
        server_protocol: u64,
    },
    Closed {
        code: Option<u16>,
        will_reconnect: bool,
    },
    Error {
        reason: String,
    },
}

/// Single ordered event stream from the tunnel (ADR 0019 §2).
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TunnelEvent {
    Status { epoch: u64, status: TunnelStatus },
    Frames { epoch: u64, frames: Vec<String> },
}

/// Commands sent from the host (JS / Tauri / UniFFI) to the tunnel thread.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum TunnelCommand {
    /// Send outbound post-welcome JSON text frames for `epoch`. Stale epochs
    /// are dropped cleanly.
    Send { epoch: u64, frames: Vec<String> },
    /// Terminate `epoch` due to a server protocol break and stop reconnecting.
    Break { epoch: u64, reason: String },
    /// Host returned to foreground: drop an already-welcomed socket without
    /// sending a close frame and reconnect immediately. Ignored before `welcome`.
    BecameActive,
    /// Stop the tunnel thread cleanly.
    Stop,
}

/// Latest status readout held by `TunnelHandle`.
///
/// This is a convenience snapshot; bridges that need atomic replay-on-attach
/// with zero gap against live events must hold their own lock across both the
/// replay and the `on_event` delivery callback (ADR 0019 §2).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TunnelSnapshot {
    pub epoch: u64,
    pub status: TunnelStatus,
    pub pairing_saved: bool,
}

impl Default for TunnelSnapshot {
    fn default() -> Self {
        Self {
            epoch: 1,
            status: TunnelStatus::Starting,
            pairing_saved: false,
        }
    }
}

/// Cloneable control handle for a running tunnel thread.
#[derive(Clone)]
pub struct TunnelHandle {
    commands: Sender<TunnelCommand>,
    state: Arc<Mutex<TunnelSnapshot>>,
}

impl TunnelHandle {
    /// Sends outbound frames for `epoch` (stale epochs are ignored by the thread).
    pub fn send(&self, epoch: u64, frames: Vec<String>) {
        let _ = self.commands.send(TunnelCommand::Send { epoch, frames });
    }

    /// Signals a protocol break on `epoch`, closing the socket and stopping reconnects.
    pub fn break_connection(&self, epoch: u64, reason: impl Into<String>) {
        let _ = self.commands.send(TunnelCommand::Break {
            epoch,
            reason: reason.into(),
        });
    }

    /// Wakes the tunnel after foreground resume to drop dead sockets immediately.
    pub fn became_active(&self) {
        let _ = self.commands.send(TunnelCommand::BecameActive);
    }

    /// Stops the tunnel thread cleanly.
    pub fn stop(&self) {
        let _ = self.commands.send(TunnelCommand::Stop);
    }

    /// Returns the latest `(epoch, status, pairing_saved)` readout.
    pub fn snapshot(&self) -> TunnelSnapshot {
        self.state.lock().unwrap().clone()
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum NextAction {
    Reconnect,
    ReconnectImmediate,
    Stop,
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum Kind {
    Local,
    Pairing,
    Paired,
}

impl Kind {
    fn refused(self) -> &'static str {
        match self {
            Kind::Local => "the server refused the token",
            Kind::Pairing => "the server refused the link",
            Kind::Paired => {
                "the server closed this app: another connection uses its name, or it was revoked"
            }
        }
    }
}

type Socket = WebSocket<Transport>;

/// Spawns a tunnel thread using the default `WAITS`, returning its handle and join handle.
pub fn spawn_tunnel(
    source: Box<TunnelSource>,
    store: Option<Box<dyn Store + Send>>,
    on_event: impl Fn(TunnelEvent) + Send + 'static,
) -> (TunnelHandle, JoinHandle<String>) {
    spawn_tunnel_with(source, store, on_event, WAITS)
}

/// Spawns a tunnel thread with custom `waits` (for tests).
pub fn spawn_tunnel_with(
    source: Box<TunnelSource>,
    store: Option<Box<dyn Store + Send>>,
    on_event: impl Fn(TunnelEvent) + Send + 'static,
    waits: Waits,
) -> (TunnelHandle, JoinHandle<String>) {
    let (tx, rx) = channel();
    let state = Arc::new(Mutex::new(TunnelSnapshot::default()));
    let handle = TunnelHandle {
        commands: tx,
        state: state.clone(),
    };
    let thread = std::thread::spawn(move || {
        run_tunnel_inner(
            source.as_ref(),
            store.as_deref().map(|s| s as &dyn Store),
            &state,
            &rx,
            &on_event,
            waits,
        )
    });
    (handle, thread)
}

/// Spawns a pairing tunnel for `link`, saving the paired key to `store` at `welcome`.
pub fn spawn_tunnel_pair(
    link: &Link,
    store: Box<dyn Store + Send>,
    on_event: impl Fn(TunnelEvent) + Send + 'static,
) -> Result<(TunnelHandle, JoinHandle<String>), String> {
    spawn_tunnel_pair_with(link, store, on_event, WAITS)
}

/// `spawn_tunnel_pair` with custom `waits` (for tests).
pub fn spawn_tunnel_pair_with(
    link: &Link,
    store: Box<dyn Store + Send>,
    on_event: impl Fn(TunnelEvent) + Send + 'static,
    waits: Waits,
) -> Result<(TunnelHandle, JoinHandle<String>), String> {
    let server = Server::pair(link, store.as_ref())?;
    let source: Box<TunnelSource> = Box::new(move || Ok(server.clone()));
    Ok(spawn_tunnel_with(source, Some(store), on_event, waits))
}

/// Runs the tunnel on the current thread until stopped or a terminal error occurs.
pub fn run_tunnel(
    source: &dyn Fn() -> Result<Server, String>,
    store: Option<&dyn Store>,
    commands: &Receiver<TunnelCommand>,
    on_event: &dyn Fn(TunnelEvent),
) -> String {
    run_tunnel_with(source, store, commands, on_event, WAITS)
}

/// `run_tunnel` with custom `waits` (for tests).
pub fn run_tunnel_with(
    source: &dyn Fn() -> Result<Server, String>,
    store: Option<&dyn Store>,
    commands: &Receiver<TunnelCommand>,
    on_event: &dyn Fn(TunnelEvent),
    waits: Waits,
) -> String {
    let state = Arc::new(Mutex::new(TunnelSnapshot::default()));
    run_tunnel_inner(source, store, &state, commands, on_event, waits)
}

/// Pairs with `link`, saves state to `store` on welcome, and runs on the current thread.
pub fn run_tunnel_pair(
    link: &Link,
    store: &dyn Store,
    commands: &Receiver<TunnelCommand>,
    on_event: &dyn Fn(TunnelEvent),
) -> String {
    run_tunnel_pair_with(link, store, commands, on_event, WAITS)
}

/// `run_tunnel_pair` with custom `waits` (for tests).
pub fn run_tunnel_pair_with(
    link: &Link,
    store: &dyn Store,
    commands: &Receiver<TunnelCommand>,
    on_event: &dyn Fn(TunnelEvent),
    waits: Waits,
) -> String {
    let state = Arc::new(Mutex::new(TunnelSnapshot::default()));
    match Server::pair(link, store) {
        Ok(server) => {
            let source = move || Ok::<Server, String>(server.clone());
            run_tunnel_inner(&source, Some(store), &state, commands, on_event, waits)
        }
        Err(reason) => {
            emit_status(
                &state,
                on_event,
                1,
                TunnelStatus::Error {
                    reason: reason.clone(),
                },
            );
            reason
        }
    }
}

fn emit_status(
    state: &Mutex<TunnelSnapshot>,
    on_event: &dyn Fn(TunnelEvent),
    epoch: u64,
    status: TunnelStatus,
) {
    {
        let mut guard = state.lock().unwrap();
        guard.epoch = epoch;
        guard.status = status.clone();
    }
    on_event(TunnelEvent::Status { epoch, status });
}

fn run_tunnel_inner(
    source: &dyn Fn() -> Result<Server, String>,
    store: Option<&dyn Store>,
    state: &Mutex<TunnelSnapshot>,
    commands: &Receiver<TunnelCommand>,
    on_event: &dyn Fn(TunnelEvent),
    waits: Waits,
) -> String {
    // Externally visible epochs always start at 1 so `WireClient` (minEpoch >= 1)
    // observes startup source errors and pre-connect shutdowns.
    let mut epoch: u64 = 1;
    let mut epoch_used = false;
    let mut last_connected_epoch: Option<u64> = None;
    let mut last_source_error: Option<String> = None;
    let mut welcomed_ever = false;
    let mut saved = false;

    loop {
        if let Some(reason) =
            drain_between_connections(epoch, last_connected_epoch, state, commands, on_event)
        {
            return reason;
        }

        let (next, line) = match source() {
            Ok(server) => {
                last_source_error = None;
                let mut failed = vec![];
                let mut outcome = (NextAction::Stop, String::new());
                let mut any_opened = false;
                for route in server.routes() {
                    if let Some(reason) = drain_between_connections(
                        epoch,
                        last_connected_epoch,
                        state,
                        commands,
                        on_event,
                    ) {
                        return reason;
                    }
                    let pairing = server.is_pairing() && !saved;
                    let (mut ws, watchdog) = match open_socket(&server, &route, waits) {
                        Ok(opened) => opened,
                        Err(text) => {
                            failed.push(format!(
                                "could not connect to {}: {text}",
                                server.url_at(&route.0, route.1)
                            ));
                            continue;
                        }
                    };
                    // Check for Stop or a late Break targeting the previous connected epoch
                    // that arrived while `open_socket` was connecting/upgrading.
                    if let Some(reason) = drain_between_connections(
                        epoch,
                        last_connected_epoch,
                        state,
                        commands,
                        on_event,
                    ) {
                        let _ = ws.close(None);
                        let _ = ws.flush();
                        return reason;
                    }
                    any_opened = true;
                    if epoch_used {
                        epoch += 1;
                    } else {
                        epoch_used = true;
                    }
                    let res = run_connection(
                        epoch,
                        &mut last_connected_epoch,
                        &server,
                        &route,
                        store,
                        pairing,
                        ws,
                        watchdog,
                        &mut welcomed_ever,
                        &mut saved,
                        state,
                        commands,
                        on_event,
                        waits,
                    );
                    outcome = res;
                    break;
                }
                if !any_opened {
                    let reason = failed.join("; ");
                    if welcomed_ever {
                        emit_status(state, on_event, epoch, TunnelStatus::Reconnecting);
                        (NextAction::Reconnect, reason)
                    } else {
                        emit_status(
                            state,
                            on_event,
                            epoch,
                            TunnelStatus::Error {
                                reason: reason.clone(),
                            },
                        );
                        (NextAction::Stop, reason)
                    }
                } else {
                    outcome
                }
            }
            Err(reason) => {
                if welcomed_ever {
                    emit_status(state, on_event, epoch, TunnelStatus::Reconnecting);
                } else if last_source_error.as_deref() != Some(reason.as_str()) {
                    last_source_error = Some(reason.clone());
                    emit_status(
                        state,
                        on_event,
                        epoch,
                        TunnelStatus::Error {
                            reason: reason.clone(),
                        },
                    );
                }
                (NextAction::Reconnect, reason)
            }
        };

        if next == NextAction::Stop {
            return line;
        }
        if let Some(reason) =
            drain_between_connections(epoch, last_connected_epoch, state, commands, on_event)
        {
            return reason;
        }
        if next == NextAction::ReconnectImmediate {
            continue;
        }

        // Wait out the full reconnect pause unless woken by `BecameActive`, stopped,
        // or terminated by a late `Break` targeting the last connected epoch.
        let until = Instant::now() + waits.pause;
        loop {
            let left = until.saturating_duration_since(Instant::now());
            if left.is_zero() {
                break;
            }
            match commands.recv_timeout(left) {
                Ok(TunnelCommand::Stop) | Err(RecvTimeoutError::Disconnected) => {
                    emit_status(
                        state,
                        on_event,
                        epoch,
                        TunnelStatus::Closed {
                            code: None,
                            will_reconnect: false,
                        },
                    );
                    return "stopped".into();
                }
                Ok(TunnelCommand::Break {
                    epoch: cmd_epoch,
                    reason,
                }) if Some(cmd_epoch) == last_connected_epoch => {
                    emit_status(
                        state,
                        on_event,
                        epoch,
                        TunnelStatus::Error {
                            reason: reason.clone(),
                        },
                    );
                    return reason;
                }
                Ok(TunnelCommand::BecameActive) => {
                    if let Some(reason) = drain_between_connections(
                        epoch,
                        last_connected_epoch,
                        state,
                        commands,
                        on_event,
                    ) {
                        return reason;
                    }
                    break;
                }
                Ok(TunnelCommand::Send { .. } | TunnelCommand::Break { .. }) => {}
                Err(RecvTimeoutError::Timeout) => break,
            }
        }
    }
}

/// Drains commands while no socket is open. Returns `Some(reason)` if the tunnel
/// must stop (host stopped, disconnected, or broke `last_connected_epoch`).
fn drain_between_connections(
    epoch: u64,
    last_connected_epoch: Option<u64>,
    state: &Mutex<TunnelSnapshot>,
    commands: &Receiver<TunnelCommand>,
    on_event: &dyn Fn(TunnelEvent),
) -> Option<String> {
    loop {
        match commands.try_recv() {
            Ok(TunnelCommand::Stop) | Err(TryRecvError::Disconnected) => {
                emit_status(
                    state,
                    on_event,
                    epoch,
                    TunnelStatus::Closed {
                        code: None,
                        will_reconnect: false,
                    },
                );
                return Some("stopped".into());
            }
            Ok(TunnelCommand::Break {
                epoch: cmd_epoch,
                reason,
            }) if Some(cmd_epoch) == last_connected_epoch => {
                emit_status(
                    state,
                    on_event,
                    epoch,
                    TunnelStatus::Error {
                        reason: reason.clone(),
                    },
                );
                return Some(reason);
            }
            Ok(
                TunnelCommand::BecameActive
                | TunnelCommand::Send { .. }
                | TunnelCommand::Break { .. },
            ) => {}
            Err(TryRecvError::Empty) => return None,
        }
    }
}

#[allow(clippy::too_many_arguments)]
fn run_connection(
    epoch: u64,
    last_connected_epoch: &mut Option<u64>,
    server: &Server,
    route: &Route,
    store: Option<&dyn Store>,
    pairing: bool,
    mut ws: Socket,
    watchdog: Watchdog,
    welcomed_ever: &mut bool,
    saved: &mut bool,
    state: &Mutex<TunnelSnapshot>,
    commands: &Receiver<TunnelCommand>,
    on_event: &dyn Fn(TunnelEvent),
    waits: Waits,
) -> (NextAction, String) {
    let kind = match (server, pairing) {
        (Server::Local { .. }, _) => Kind::Local,
        (Server::Remote { .. }, true) => Kind::Pairing,
        (Server::Remote { .. }, false) => Kind::Paired,
    };
    let remote = match server {
        Server::Local { .. } => None,
        Server::Remote { .. } => Some(format!("{}:{}", route.0, route.1)),
    };

    let mut handshake = Some(Handshake::new(server.credential(pairing)));
    let mut welcomed = false;
    // Frame held over when adding it to the current batch would exceed `MAX_BATCH_BYTES`.
    let mut carry: Option<String> = None;

    let ended = |welcomed_now: bool, welcomed_ever: bool, watchdog: &Watchdog| {
        let line = match (watchdog.fired(), welcomed_now, welcomed_ever) {
            (true, false, _) => format!("no welcome within {} ms", waits.welcome.as_millis()),
            (true, true, _) => {
                format!("the server was silent for {} ms", waits.silence.as_millis())
            }
            (false, _, true) => "reconnecting".into(),
            (false, _, false) => "the connection ended".into(),
        };
        if welcomed_ever {
            emit_status(state, on_event, epoch, TunnelStatus::Reconnecting);
            (NextAction::Reconnect, line)
        } else {
            emit_status(
                state,
                on_event,
                epoch,
                TunnelStatus::Error {
                    reason: line.clone(),
                },
            );
            (NextAction::Stop, line)
        }
    };

    loop {
        // 1. Drain outbound / control commands.
        loop {
            match commands.try_recv() {
                Ok(TunnelCommand::Stop) | Err(TryRecvError::Disconnected) => {
                    let _ = ws.close(None);
                    let _ = ws.flush();
                    emit_status(
                        state,
                        on_event,
                        epoch,
                        TunnelStatus::Closed {
                            code: Some(1000),
                            will_reconnect: false,
                        },
                    );
                    return (NextAction::Stop, "stopped".into());
                }
                Ok(TunnelCommand::BecameActive) => {
                    // Per `docs/features/client-kit.md`, drop a wake-up before the
                    // current connection's `welcome` so initial connect/pairing is
                    // never torn down. After `welcome`, drop the socket without
                    // sending a close frame (a dead NAT socket may block writes).
                    if welcomed {
                        emit_status(state, on_event, epoch, TunnelStatus::Reconnecting);
                        return (NextAction::ReconnectImmediate, "reconnecting".into());
                    }
                }
                Ok(TunnelCommand::Break {
                    epoch: cmd_epoch,
                    reason,
                }) => {
                    let active_break = (welcomed && cmd_epoch == epoch)
                        || (!welcomed && Some(cmd_epoch) == *last_connected_epoch);
                    if active_break {
                        let _ = ws.close(None);
                        let _ = ws.flush();
                        emit_status(
                            state,
                            on_event,
                            epoch,
                            TunnelStatus::Error {
                                reason: reason.clone(),
                            },
                        );
                        return (NextAction::Stop, reason);
                    }
                }
                Ok(TunnelCommand::Send {
                    epoch: cmd_epoch,
                    frames,
                }) => {
                    if cmd_epoch == epoch && welcomed {
                        if frames.iter().any(|f| f.len() > REQUEST_BYTES) {
                            let reason = "outbound frame exceeds request byte limit".to_owned();
                            let _ = ws.close(None);
                            let _ = ws.flush();
                            emit_status(
                                state,
                                on_event,
                                epoch,
                                TunnelStatus::Error {
                                    reason: reason.clone(),
                                },
                            );
                            return (NextAction::Stop, reason);
                        }
                        if send_frames(&mut ws, &watchdog, waits, frames).is_err() {
                            return ended(welcomed, *welcomed_ever, &watchdog);
                        }
                    }
                }
                Err(TryRecvError::Empty) => break,
            }
        }

        // 2. Take a carried-over frame or read the next inbound WebSocket message.
        let text = if let Some(carried) = carry.take() {
            carried
        } else {
            match ws.read() {
                Ok(Message::Text(text)) => {
                    heard(&watchdog, welcomed, waits);
                    text.to_string()
                }
                Ok(Message::Close(frame)) => {
                    let code = frame.map(|f| u16::from(f.code));
                    flush_close_ack(&mut ws, &watchdog, waits);
                    return handle_close(epoch, code, kind, *welcomed_ever, state, on_event);
                }
                Err(Error::Protocol(ProtocolError::ResetWithoutClosingHandshake)) => {
                    return ended(welcomed, *welcomed_ever, &watchdog);
                }
                Ok(Message::Binary(_))
                | Err(Error::Capacity(_) | Error::Protocol(_) | Error::Utf8(_)) => {
                    return wire_break(epoch, &mut ws, state, on_event);
                }
                Ok(_) => {
                    heard(&watchdog, welcomed, waits);
                    let _ = ws.flush();
                    continue;
                }
                Err(Error::Io(e))
                    if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) =>
                {
                    let _ = ws.flush();
                    continue;
                }
                Err(_) => {
                    return ended(welcomed, *welcomed_ever, &watchdog);
                }
            }
        };

        // 3. Handshake phase (runs entirely inside Rust before emitting `Connected`).
        if let Some(hs) = handshake.as_mut() {
            let limits = Limits {
                frame_bytes: HANDSHAKE_FRAME_BYTES,
            };
            let Ok(value) = json::decode_within(&text, limits) else {
                return wire_break(epoch, &mut ws, state, on_event);
            };
            match hs.step(&value) {
                Ok(Step::Send(hello)) => {
                    if send_frames(&mut ws, &watchdog, waits, vec![hello.encode()]).is_err() {
                        return ended(welcomed, *welcomed_ever, &watchdog);
                    }
                }
                Ok(Step::Welcome(extensions)) => {
                    // Drain commands that arrived during the blocking read of `welcome`
                    // before accepting it: honor Stop / late Break(last_connected_epoch)
                    // and drop any pre-welcome BecameActive.
                    loop {
                        match commands.try_recv() {
                            Ok(TunnelCommand::Stop) | Err(TryRecvError::Disconnected) => {
                                let _ = ws.close(None);
                                let _ = ws.flush();
                                emit_status(
                                    state,
                                    on_event,
                                    epoch,
                                    TunnelStatus::Closed {
                                        code: Some(1000),
                                        will_reconnect: false,
                                    },
                                );
                                return (NextAction::Stop, "stopped".into());
                            }
                            Ok(TunnelCommand::Break {
                                epoch: cmd_epoch,
                                reason,
                            }) if Some(cmd_epoch) == *last_connected_epoch => {
                                let _ = ws.close(None);
                                let _ = ws.flush();
                                emit_status(
                                    state,
                                    on_event,
                                    epoch,
                                    TunnelStatus::Error {
                                        reason: reason.clone(),
                                    },
                                );
                                return (NextAction::Stop, reason);
                            }
                            Ok(
                                TunnelCommand::BecameActive
                                | TunnelCommand::Send { .. }
                                | TunnelCommand::Break { .. },
                            ) => {}
                            Err(TryRecvError::Empty) => break,
                        }
                    }
                    handshake = None;
                    welcomed = true;
                    *welcomed_ever = true;
                    *last_connected_epoch = Some(epoch);
                    ws.set_config(|cfg| {
                        cfg.max_message_size = Some(SERVER_FRAME_BYTES);
                        cfg.max_frame_size = Some(SERVER_FRAME_BYTES);
                    });
                    watchdog.mark_welcomed(waits.silence);
                    if kind == Kind::Pairing && !*saved {
                        let peer_state = server.state().expect("a pairing has a state");
                        let peer_store = store.expect("a pairing saves its state");
                        match peer_store.save(peer_state, true) {
                            Ok(()) => {
                                *saved = true;
                                state.lock().unwrap().pairing_saved = true;
                            }
                            Err(reason) => {
                                let _ = ws.close(None);
                                let _ = ws.flush();
                                let line = format!(
                                    "the link is used; make a new link and pair again: {reason}"
                                );
                                emit_status(
                                    state,
                                    on_event,
                                    epoch,
                                    TunnelStatus::Error {
                                        reason: line.clone(),
                                    },
                                );
                                return (NextAction::Stop, line);
                            }
                        }
                    }
                    emit_status(
                        state,
                        on_event,
                        epoch,
                        TunnelStatus::Connected {
                            extensions,
                            remote: remote.clone(),
                        },
                    );
                }
                Ok(Step::Refused(server_protocol)) => {
                    let _ = ws.close(None);
                    let _ = ws.flush();
                    let line =
                        format!("the server speaks protocol {server_protocol}: update the app");
                    emit_status(
                        state,
                        on_event,
                        epoch,
                        TunnelStatus::Refused { server_protocol },
                    );
                    return (NextAction::Stop, line);
                }
                Err(_) => return wire_break(epoch, &mut ws, state, on_event),
            }
            continue;
        }

        // 4. Open phase: batch any additional immediately-ready text frames up to
        // `MAX_BATCH_FRAMES` and strictly within `MAX_BATCH_BYTES` (retaining any
        // frame that would overflow the budget in `carry` for the next batch).
        let mut batch_bytes = text.len();
        let mut batch = vec![text];
        let mut trailing: Option<DrainStop> = None;

        if batch_bytes < MAX_BATCH_BYTES && ws.get_ref().set_nonblocking(true).is_ok() {
            while batch.len() < MAX_BATCH_FRAMES && batch_bytes < MAX_BATCH_BYTES {
                match ws.read() {
                    Ok(Message::Text(more)) => {
                        heard(&watchdog, welcomed, waits);
                        let s = more.to_string();
                        if batch_bytes + s.len() > MAX_BATCH_BYTES {
                            carry = Some(s);
                            break;
                        }
                        batch_bytes += s.len();
                        batch.push(s);
                    }
                    Ok(Message::Close(frame)) => {
                        trailing = Some(DrainStop::Close(frame.map(|f| u16::from(f.code))));
                        break;
                    }
                    Err(Error::Protocol(ProtocolError::ResetWithoutClosingHandshake)) => {
                        trailing = Some(DrainStop::Lost);
                        break;
                    }
                    Ok(Message::Binary(_))
                    | Err(Error::Capacity(_) | Error::Protocol(_) | Error::Utf8(_)) => {
                        trailing = Some(DrainStop::Break);
                        break;
                    }
                    Ok(_) => {
                        heard(&watchdog, welcomed, waits);
                        trailing = Some(DrainStop::Flush);
                        break;
                    }
                    Err(Error::Io(e))
                        if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) =>
                    {
                        break;
                    }
                    Err(_) => {
                        trailing = Some(DrainStop::Lost);
                        break;
                    }
                }
            }
            let _ = ws.get_ref().set_nonblocking(false);
        }

        on_event(TunnelEvent::Frames {
            epoch,
            frames: batch,
        });

        match trailing {
            None => {}
            Some(DrainStop::Flush) => {
                let _ = ws.flush();
            }
            Some(DrainStop::Close(code)) => {
                flush_close_ack(&mut ws, &watchdog, waits);
                if let Some(reason) = drain_between_connections(
                    epoch,
                    *last_connected_epoch,
                    state,
                    commands,
                    on_event,
                ) {
                    return (NextAction::Stop, reason);
                }
                return handle_close(epoch, code, kind, *welcomed_ever, state, on_event);
            }
            Some(DrainStop::Lost) => {
                if let Some(reason) = drain_between_connections(
                    epoch,
                    *last_connected_epoch,
                    state,
                    commands,
                    on_event,
                ) {
                    return (NextAction::Stop, reason);
                }
                return ended(welcomed, *welcomed_ever, &watchdog);
            }
            Some(DrainStop::Break) => {
                return wire_break(epoch, &mut ws, state, on_event);
            }
        }
    }
}

enum DrainStop {
    Flush,
    Close(Option<u16>),
    Lost,
    Break,
}

/// Flushes tungstenite's queued close acknowledgement within the write deadline
/// so the peer observes a clean closing handshake.
fn flush_close_ack(ws: &mut Socket, watchdog: &Watchdog, waits: Waits) {
    watchdog.sending(waits.send);
    let _ = ws.flush();
    watchdog.sent();
}

fn handle_close(
    epoch: u64,
    code: Option<u16>,
    kind: Kind,
    welcomed_ever: bool,
    state: &Mutex<TunnelSnapshot>,
    on_event: &dyn Fn(TunnelEvent),
) -> (NextAction, String) {
    if code == Some(UNAUTHORIZED) {
        let reason = kind.refused().to_owned();
        emit_status(
            state,
            on_event,
            epoch,
            TunnelStatus::Error {
                reason: reason.clone(),
            },
        );
        return (NextAction::Stop, reason);
    }
    if welcomed_ever {
        emit_status(state, on_event, epoch, TunnelStatus::Reconnecting);
        (NextAction::Reconnect, "reconnecting".into())
    } else {
        emit_status(
            state,
            on_event,
            epoch,
            TunnelStatus::Closed {
                code,
                will_reconnect: false,
            },
        );
        (NextAction::Stop, "the connection ended".into())
    }
}

fn wire_break(
    epoch: u64,
    ws: &mut Socket,
    state: &Mutex<TunnelSnapshot>,
    on_event: &dyn Fn(TunnelEvent),
) -> (NextAction, String) {
    let _ = ws.close(None);
    let _ = ws.flush();
    let reason = "the server broke the wire contract".to_owned();
    emit_status(
        state,
        on_event,
        epoch,
        TunnelStatus::Error {
            reason: reason.clone(),
        },
    );
    (NextAction::Stop, reason)
}

fn heard(watchdog: &Watchdog, welcomed: bool, waits: Waits) {
    if welcomed {
        watchdog.heard(waits.silence);
    }
}

fn send_frames(
    ws: &mut Socket,
    watchdog: &Watchdog,
    waits: Waits,
    frames: Vec<String>,
) -> Result<(), Error> {
    if frames.is_empty() {
        return Ok(());
    }
    watchdog.sending(waits.send);
    let sent = frames
        .into_iter()
        .try_for_each(|frame| ws.send(Message::text(frame)));
    watchdog.sent();
    sent
}

fn open_socket(server: &Server, route: &Route, waits: Waits) -> Result<(Socket, Watchdog), String> {
    let (host, port) = route;
    let stream = crate::tls::connect(host, *port, waits.connect)?;
    #[cfg(feature = "stub")]
    if let Some(size) = waits.send_buffer {
        socket2::SockRef::from(&stream)
            .set_send_buffer_size(size)
            .map_err(|e| e.to_string())?;
    }
    stream
        .set_read_timeout(Some(waits.poll))
        .map_err(|e| e.to_string())?;
    stream
        .set_write_timeout(Some(waits.send))
        .map_err(|e| e.to_string())?;
    let watchdog =
        Watchdog::start(&stream, waits.welcome, waits.poll).map_err(|e| e.to_string())?;
    let progress = watchdog.progress(waits.silence);
    let transport = match server {
        Server::Local { .. } => Transport::plain(stream, progress),
        Server::Remote { state, .. } => match crate::tls::handshake(stream, host, &state.pin) {
            Ok(tls) => Transport::tls(tls, progress),
            Err(text) => {
                return Err(match watchdog.fired() {
                    true => format!("the upgrade took over {} ms", waits.welcome.as_millis()),
                    false => text,
                });
            }
        },
    };
    let config = WebSocketConfig::default()
        .max_message_size(Some(HANDSHAKE_FRAME_BYTES))
        .max_frame_size(Some(HANDSHAKE_FRAME_BYTES));
    let mut handshake = tungstenite::client::client_with_config(
        server.url_at(host, *port),
        transport,
        Some(config),
    );
    loop {
        match handshake {
            Ok((ws, _)) => return Ok((ws, watchdog)),
            Err(tungstenite::HandshakeError::Interrupted(mid)) => handshake = mid.handshake(),
            Err(tungstenite::HandshakeError::Failure(e)) => {
                return Err(match watchdog.fired() {
                    true => format!("the upgrade took over {} ms", waits.welcome.as_millis()),
                    false => e.to_string(),
                });
            }
        }
    }
}
