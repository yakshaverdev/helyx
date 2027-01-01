//! Thin UniFFI transport tunnel bindings for mobile hosts.
//! Owns TCP/TLS 1.3 + SPKI certificate pinning, Ed25519/token handshake,
//! pairing persistence through `PairingStorage`, route failover, reconnect
//! loop, watchdog deadlines, and bounded inbound frame batching. Delivers one
//! ordered JSON-encoded `TunnelEvent` stream (matching `clients/shared/wire/types.ts`)
//! through `TunnelListener::on_event`; wire protocol state, operations, and UI
//! blocks live in `clients/shared/wire/`.

uniffi::setup_scaffolding!();

use helyx_client_core::json::{Json, object};
use helyx_client_core::link::Link;
use helyx_client_net::{
    Server, State, Store, TunnelEvent, TunnelHandle, TunnelStatus, spawn_tunnel,
};
use std::fmt;
use std::net::IpAddr;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, PoisonError};
use std::thread::JoinHandle;

/// Error returned when a tunnel constructor or helper refuses its input.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Error)]
pub enum NetError {
    Invalid { reason: String },
}

impl fmt::Display for NetError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            NetError::Invalid { reason } => f.write_str(reason),
        }
    }
}

impl std::error::Error for NetError {}

impl From<uniffi::UnexpectedUniFFICallbackError> for NetError {
    fn from(err: uniffi::UnexpectedUniFFICallbackError) -> Self {
        NetError::Invalid { reason: err.reason }
    }
}

/// A fallback `(host, port)` route tried in order when the primary route fails to open.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct Route {
    pub host: String,
    pub port: u16,
}

/// Ordered event callback implemented by the mobile host (Swift / Kotlin).
#[uniffi::export(rust, foreign)]
pub trait TunnelListener: Send + Sync {
    /// Delivers one JSON-encoded `TunnelEvent` (`status` or `frames`) in strict
    /// connection order.
    fn on_event(&self, event_json: String) -> Result<(), NetError>;
}

/// Host secret storage (iOS Keychain / Android EncryptedSharedPreferences) for
/// paired server credentials. Called at pairing `welcome` before `connected`.
#[uniffi::export(rust, foreign)]
pub trait PairingStorage: Send + Sync {
    fn save(&self, state: Vec<u8>) -> Result<(), NetError>;
    fn load(&self, name: String) -> Result<Option<Vec<u8>>, NetError>;
}

/// Thin transport tunnel for one server connection. Starts on construction and
/// stops cleanly on `close()` or `Drop` (never joining self if dropped on the
/// tunnel thread).
#[derive(uniffi::Object)]
pub struct Tunnel {
    handle: TunnelHandle,
    muted: Arc<AtomicBool>,
    thread: Mutex<Option<JoinHandle<String>>>,
}

#[uniffi::export]
impl Tunnel {
    /// Connects to a local server at `address`:`port` with `token` and optional
    /// fallback routes.
    #[uniffi::constructor]
    pub fn new_local(
        address: String,
        port: u16,
        token: String,
        fallbacks: Vec<Route>,
        listener: Arc<dyn TunnelListener>,
    ) -> Result<Arc<Tunnel>, NetError> {
        let address: IpAddr = address.parse().map_err(|_| NetError::Invalid {
            reason: "the address is not an IP address".to_owned(),
        })?;
        let mut server = Server::local(address, port, token);
        let extra = routes(fallbacks)?;
        if !extra.is_empty() {
            server = server.with_fallbacks(extra);
        }
        Ok(start_tunnel(server, None, listener))
    }

    /// Pairs with the server of `link` (raw `helyx-pair:1:...` or
    /// `helyx://pair?link=...`), trying `fallbacks` in order if the primary
    /// route fails to open, persists the paired key via `storage` at `welcome`,
    /// and continues on the same authenticated connection.
    #[uniffi::constructor]
    pub fn new_pair(
        link: String,
        fallbacks: Vec<Route>,
        storage: Arc<dyn PairingStorage>,
        listener: Arc<dyn TunnelListener>,
    ) -> Result<Arc<Tunnel>, NetError> {
        let link = parse_link(&link)?;
        let extra = routes(fallbacks)?;
        let store = CallbackStore(storage);
        let mut server =
            Server::pair(&link, &store).map_err(|reason| NetError::Invalid { reason })?;
        if !extra.is_empty() {
            server = server.with_fallbacks(extra);
        }
        Ok(start_tunnel(server, Some(Box::new(store)), listener))
    }

    /// Connects to a previously paired server from saved `state` bytes with
    /// optional fallback routes.
    #[uniffi::constructor]
    pub fn new_paired(
        state: Vec<u8>,
        fallbacks: Vec<Route>,
        listener: Arc<dyn TunnelListener>,
    ) -> Result<Arc<Tunnel>, NetError> {
        let state = parse_state(state).map_err(|reason| NetError::Invalid { reason })?;
        let mut server = Server::paired(state);
        let extra = filter_routes(fallbacks);
        if !extra.is_empty() {
            server = server.with_fallbacks(extra);
        }
        Ok(start_tunnel(server, None, listener))
    }

    /// Sends outbound post-welcome JSON text frames for `epoch` (stale epochs
    /// are dropped by the tunnel thread).
    pub fn send(&self, epoch: u64, frames: Vec<String>) {
        self.handle.send(epoch, frames);
    }

    /// Terminates `epoch` on a server protocol break and stops reconnecting.
    pub fn break_connection(&self, epoch: u64, reason: String) {
        self.handle.break_connection(epoch, reason);
    }

    /// Foreground wake-up: drops an already-welcomed socket without a close
    /// frame and reconnects immediately; ignored before `welcome`.
    pub fn became_active(&self) {
        self.handle.became_active();
    }

    /// Mutes further callbacks, stops the tunnel thread, and joins it unless
    /// called from the tunnel thread itself.
    pub fn stop(&self) {
        self.muted.store(true, Ordering::SeqCst);
        self.handle.stop();
        let thread = self
            .thread
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take();
        if let Some(thread) = thread
            && thread.thread().id() != std::thread::current().id()
        {
            let _ = thread.join();
        }
    }
}

impl Drop for Tunnel {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Extracts the pairing name from a raw `helyx-pair:1:` link or a
/// `helyx://pair?link=` URL.
#[uniffi::export]
pub fn pairing_name(link: String) -> Result<String, NetError> {
    parse_link(&link).map(|link| link.name)
}

/// Verifies an Ed25519 signature over UTF-8 `message` where `public_key` and
/// `signature` are base64url without padding (used for signed mobile OTA manifests).
#[uniffi::export]
pub fn verify_ed25519(public_key: String, message: String, signature: String) -> bool {
    helyx_client_core::key::verify_url_safe(&public_key, message.as_bytes(), &signature)
}

fn start_tunnel(
    server: Server,
    store: Option<Box<dyn Store + Send>>,
    listener: Arc<dyn TunnelListener>,
) -> Arc<Tunnel> {
    let muted = Arc::new(AtomicBool::new(false));
    let event_muted = muted.clone();
    let (handle, thread) =
        spawn_tunnel(Box::new(move || Ok(server.clone())), store, move |event| {
            if event_muted.load(Ordering::SeqCst) {
                return;
            }
            let _ = listener.on_event(encode_event(&event));
        });
    Arc::new(Tunnel {
        handle,
        muted,
        thread: Mutex::new(Some(thread)),
    })
}

/// Serializes `TunnelEvent` to the exact wire JSON shape consumed by
/// `clients/shared/wire/types.ts` (`TunnelEvent` / `TunnelStatus`).
pub fn encode_event(event: &TunnelEvent) -> String {
    match event {
        TunnelEvent::Status { epoch, status } => object([
            ("kind", Json::from("status")),
            ("epoch", Json::from(*epoch)),
            ("status", encode_status(status)),
        ])
        .encode(),
        TunnelEvent::Frames { epoch, frames } => object([
            ("kind", Json::from("frames")),
            ("epoch", Json::from(*epoch)),
            (
                "frames",
                Json::Array(frames.iter().map(|f| Json::from(f.as_str())).collect()),
            ),
        ])
        .encode(),
    }
}

fn encode_status(status: &TunnelStatus) -> Json {
    match status {
        TunnelStatus::Starting => object([("kind", Json::from("starting"))]),
        TunnelStatus::Connected { extensions, remote } => object([
            ("kind", Json::from("connected")),
            (
                "extensions",
                Json::Array(extensions.iter().map(|e| Json::from(e.as_str())).collect()),
            ),
            ("remote", remote.as_deref().map_or(Json::Null, Json::from)),
        ]),
        TunnelStatus::Reconnecting => object([("kind", Json::from("reconnecting"))]),
        TunnelStatus::Refused { server_protocol } => object([
            ("kind", Json::from("refused")),
            ("server_protocol", Json::from(*server_protocol)),
        ]),
        TunnelStatus::Closed {
            code,
            will_reconnect,
        } => object([
            ("kind", Json::from("closed")),
            (
                "code",
                code.map_or(Json::Null, |c| Json::from(u64::from(c))),
            ),
            ("will_reconnect", Json::Bool(*will_reconnect)),
        ]),
        TunnelStatus::Error { reason } => object([
            ("kind", Json::from("error")),
            ("reason", Json::from(reason.as_str())),
        ]),
    }
}

fn parse_link(text: &str) -> Result<Link, NetError> {
    Link::parse_input(text).map_err(|reason| NetError::Invalid {
        reason: reason.to_owned(),
    })
}

fn parse_state(bytes: Vec<u8>) -> Result<State, String> {
    let text = String::from_utf8(bytes).map_err(|_| "the state is not valid".to_owned())?;
    State::from_bytes(&text).ok_or_else(|| "the state is not valid".to_owned())
}

fn filter_routes(fallbacks: Vec<Route>) -> Vec<helyx_client_net::Route> {
    let mut cleaned = Vec::new();
    for route in fallbacks {
        let host = route.host.trim();
        let formatted = if host.contains(':') {
            format!("[{host}]:{}", route.port)
        } else {
            format!("{host}:{}", route.port)
        };
        if let Ok((canon_host, canon_port)) = helyx_client_core::link::parse_address(&formatted)
            && !cleaned
                .iter()
                .any(|(h, p)| h == &canon_host && *p == canon_port)
        {
            cleaned.push((canon_host, canon_port));
            if cleaned.len() >= helyx_client_core::link::MAX_ROUTES {
                break;
            }
        }
    }
    cleaned
}

fn routes(fallbacks: Vec<Route>) -> Result<Vec<helyx_client_net::Route>, NetError> {
    let mut cleaned = Vec::new();
    for route in fallbacks {
        let host = route.host.trim();
        if host.is_empty() {
            return Err(NetError::Invalid {
                reason: "a fallback route has no host".to_owned(),
            });
        }
        let formatted = if host.contains(':') {
            format!("[{host}]:{}", route.port)
        } else {
            format!("{host}:{}", route.port)
        };
        let (canon_host, canon_port) =
            helyx_client_core::link::parse_address(&formatted).map_err(|err| {
                NetError::Invalid {
                    reason: err.text().to_owned(),
                }
            })?;
        if !cleaned
            .iter()
            .any(|(h, p)| h == &canon_host && *p == canon_port)
        {
            cleaned.push((canon_host, canon_port));
        }
        if cleaned.len() >= helyx_client_core::link::MAX_ROUTES {
            break;
        }
    }
    Ok(cleaned)
}

struct CallbackStore(Arc<dyn PairingStorage>);

impl Store for CallbackStore {
    fn save(&self, state: &State, _replace: bool) -> Result<(), String> {
        self.0.save(state.to_bytes()).map_err(|e| e.to_string())
    }

    fn load(&self, name: &str) -> Result<Option<State>, String> {
        let Some(bytes) = self.0.load(name.to_owned()).map_err(|e| e.to_string())? else {
            return Ok(None);
        };
        parse_state(bytes).map(Some)
    }
}
