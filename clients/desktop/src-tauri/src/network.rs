//! Thin tunnel manager for the desktop shell.
//! Runs one `helyx_client_net::tunnel` thread at a time, translates per-tunnel
//! epochs onto a strictly monotonic epoch sequence across server switches, and
//! serializes attach-replay with live event delivery under a single mutex so
//! the webview `Channel` can never observe out-of-order status or frames.

use crate::state::{Connect, paired_server, read_local_server};
use helyx_client_net::{TunnelEvent, TunnelHandle, TunnelSource, TunnelStatus, spawn_tunnel};
use serde::Serialize;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;

/// Wire-compatible status payload matching `TunnelStatus` in `clients/shared/wire/types.ts`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum WireTunnelStatus {
    Starting,
    Connected {
        extensions: Vec<String>,
        remote: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        pin: Option<String>,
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

impl WireTunnelStatus {
    fn from_tunnel(status: TunnelStatus, pin: Option<String>) -> Self {
        match status {
            TunnelStatus::Starting => Self::Starting,
            TunnelStatus::Connected { extensions, remote } => Self::Connected {
                extensions,
                pin: if remote.is_some() { pin } else { None },
                remote,
            },
            TunnelStatus::Reconnecting => Self::Reconnecting,
            TunnelStatus::Refused { server_protocol } => Self::Refused { server_protocol },
            TunnelStatus::Closed {
                code,
                will_reconnect,
            } => Self::Closed {
                code,
                will_reconnect,
            },
            TunnelStatus::Error { reason } => Self::Error { reason },
        }
    }
}

/// Wire-compatible single ordered event stream matching `TunnelEvent` in
/// `clients/shared/wire/types.ts`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum WireTunnelEvent {
    Status {
        epoch: u64,
        status: WireTunnelStatus,
    },
    Frames {
        epoch: u64,
        frames: Vec<String>,
    },
}

pub type EventSink = Arc<dyn Fn(WireTunnelEvent) + Send + Sync>;

struct HubState {
    last_epoch: u64,
    last_status: WireTunnelStatus,
    /// True once any attached sink has observed `Connected` on the current tunnel.
    /// A subsequent `attach` (e.g. webview reload) must restart on a fresh epoch so
    /// the new `WireClient` never shares an authenticated connection with an older
    /// client's server-side subscriptions.
    ever_connected: bool,
    sink: Option<EventSink>,
}

struct ActiveTunnel {
    base_epoch: u64,
    muted: Arc<AtomicBool>,
    handle: TunnelHandle,
    thread: Option<JoinHandle<String>>,
}

/// Owns the active transport tunnel and atomic ordered event delivery.
pub struct Network {
    hub: Arc<Mutex<HubState>>,
    active: Mutex<ActiveTunnel>,
}

impl Network {
    /// Starts the initial tunnel for `connect`. `on_paired_connected` fires once
    /// when a `Connect::Pairing` tunnel reaches `Connected` (after `Store::save`).
    pub fn start(connect: Connect, on_paired_connected: Arc<dyn Fn() + Send + Sync>) -> Network {
        let hub = Arc::new(Mutex::new(HubState {
            last_epoch: 1,
            last_status: WireTunnelStatus::Starting,
            ever_connected: false,
            sink: None,
        }));
        let active = spawn_active(connect, 0, hub.clone(), on_paired_connected);
        Network {
            hub,
            active: Mutex::new(active),
        }
    }

    /// Attaches a new ordered event sink and atomically replays the latest
    /// `(epoch, status)` under the same lock as live event delivery.
    /// If a prior sink already observed `Connected` (e.g., webview page reload),
    /// restarts the active tunnel onto a fresh epoch so the new `WireClient` starts
    /// with clean server-side subscriptions.
    pub fn attach(
        &self,
        sink: EventSink,
        reconnect: Connect,
        on_paired_connected: Arc<dyn Fn() + Send + Sync>,
    ) {
        let mut active = self.active.lock().unwrap();
        let needs_restart = {
            let mut guard = self.hub.lock().unwrap();
            if guard.sink.is_some() && guard.ever_connected {
                // Mute the old tunnel while still holding `hub` so no in-flight frame
                // from the old tunnel can reach the replacement sink before `Starting`.
                active.muted.store(true, Ordering::SeqCst);
                guard.sink = Some(sink);
                true
            } else {
                let replay = WireTunnelEvent::Status {
                    epoch: guard.last_epoch,
                    status: guard.last_status.clone(),
                };
                if matches!(guard.last_status, WireTunnelStatus::Connected { .. }) {
                    guard.ever_connected = true;
                }
                sink(replay);
                guard.sink = Some(sink);
                false
            }
        };
        if needs_restart {
            self.switch_locked(&mut active, reconnect, on_paired_connected);
        }
    }

    /// Sends outbound wire frames for `external_epoch` (stale epochs are dropped).
    pub fn send(&self, external_epoch: u64, frames: Vec<String>) {
        let guard = self.active.lock().unwrap();
        if let Some(local_epoch) = external_epoch.checked_sub(guard.base_epoch)
            && local_epoch > 0
        {
            guard.handle.send(local_epoch, frames);
        }
    }

    /// Signals a server protocol break on `external_epoch` (stale epochs are dropped).
    pub fn break_connection(&self, external_epoch: u64, reason: String) {
        let guard = self.active.lock().unwrap();
        if let Some(local_epoch) = external_epoch.checked_sub(guard.base_epoch)
            && local_epoch > 0
        {
            guard.handle.break_connection(local_epoch, reason);
        }
    }

    /// Stops and joins the current tunnel, emits a fresh `Starting` status at
    /// `next_base + 1`, and starts a new tunnel for `connect`.
    pub fn switch(&self, connect: Connect, on_paired_connected: Arc<dyn Fn() + Send + Sync>) {
        let mut active = self.active.lock().unwrap();
        self.switch_locked(&mut active, connect, on_paired_connected);
    }

    fn switch_locked(
        &self,
        active: &mut ActiveTunnel,
        connect: Connect,
        on_paired_connected: Arc<dyn Fn() + Send + Sync>,
    ) {
        active.muted.store(true, Ordering::SeqCst);
        active.handle.stop();
        if let Some(thread) = active.thread.take() {
            let _ = thread.join();
        }
        let next_base = {
            let mut guard = self.hub.lock().unwrap();
            let base = guard.last_epoch;
            guard.last_epoch = base + 1;
            guard.last_status = WireTunnelStatus::Starting;
            guard.ever_connected = false;
            if let Some(sink) = guard.sink.as_ref() {
                sink(WireTunnelEvent::Status {
                    epoch: guard.last_epoch,
                    status: WireTunnelStatus::Starting,
                });
            }
            base
        };
        *active = spawn_active(connect, next_base, self.hub.clone(), on_paired_connected);
    }
}

impl Drop for Network {
    fn drop(&mut self) {
        let mut active = self.active.lock().unwrap();
        active.muted.store(true, Ordering::SeqCst);
        active.handle.stop();
        if let Some(thread) = active.thread.take() {
            let _ = thread.join();
        }
    }
}

fn spawn_active(
    connect: Connect,
    base_epoch: u64,
    hub: Arc<Mutex<HubState>>,
    on_paired_connected: Arc<dyn Fn() + Send + Sync>,
) -> ActiveTunnel {
    let is_pairing = matches!(connect, Connect::Pairing { .. });
    let muted = Arc::new(AtomicBool::new(false));
    let event_muted = muted.clone();
    let active_pin: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));
    let source_pin = active_pin.clone();
    let (raw_source, store): (
        Box<TunnelSource>,
        Option<Box<dyn helyx_client_net::Store + Send>>,
    ) = match connect {
        Connect::Local(data_dir) => (Box::new(move || read_local_server(&data_dir)), None),
        Connect::Paired { store, name } => {
            let saved = store.clone();
            (
                Box::new(move || paired_server(&saved, &name)),
                Some(Box::new(store)),
            )
        }
        Connect::Pairing { store, server } => {
            (Box::new(move || Ok(server.clone())), Some(Box::new(store)))
        }
    };
    let source: Box<TunnelSource> = Box::new(move || {
        let server = raw_source()?;
        let pin = match &server {
            helyx_client_net::Server::Remote { state, .. } => Some(state.pin.clone()),
            helyx_client_net::Server::Local { .. } => None,
        };
        *source_pin.lock().unwrap() = pin;
        Ok(server)
    });

    let (handle, thread) = spawn_tunnel(source, store, move |event| {
        if event_muted.load(Ordering::SeqCst) {
            return;
        }
        let (wire_event, notify_paired) = match event {
            TunnelEvent::Status { epoch, status } => {
                let notify = is_pairing && matches!(status, TunnelStatus::Connected { .. });
                let ext_epoch = base_epoch + epoch;
                let pin = active_pin.lock().unwrap().clone();
                let wire_status = WireTunnelStatus::from_tunnel(status, pin);
                (
                    WireTunnelEvent::Status {
                        epoch: ext_epoch,
                        status: wire_status,
                    },
                    notify,
                )
            }
            TunnelEvent::Frames { epoch, frames } => (
                WireTunnelEvent::Frames {
                    epoch: base_epoch + epoch,
                    frames,
                },
                false,
            ),
        };
        if notify_paired {
            on_paired_connected();
        }
        let mut guard = hub.lock().unwrap();
        if event_muted.load(Ordering::SeqCst) {
            return;
        }
        match &wire_event {
            WireTunnelEvent::Status { epoch, status } => {
                guard.last_epoch = *epoch;
                guard.last_status = status.clone();
                if guard.sink.is_some() && matches!(status, WireTunnelStatus::Connected { .. }) {
                    guard.ever_connected = true;
                }
            }
            WireTunnelEvent::Frames { epoch, .. } => {
                guard.last_epoch = *epoch;
            }
        }
        if let Some(sink) = guard.sink.as_ref() {
            sink(wire_event);
        }
    });

    ActiveTunnel {
        base_epoch,
        muted,
        handle,
        thread: Some(thread),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::mpsc::channel;
    use std::time::{Duration, Instant};

    #[test]
    fn switch_advances_epochs_monotonically_and_replays_status_on_attach() {
        let noop = Arc::new(|| {});
        let network = Network::start(Connect::Local("/no/helyx/a".into()), noop.clone());
        let (tx, rx) = channel();
        network.attach(
            Arc::new(move |ev| {
                let _ = tx.send(ev);
            }),
            Connect::Local("/no/helyx/a".into()),
            noop.clone(),
        );

        // Wait for initial source error on epoch 1.
        let deadline = Instant::now() + Duration::from_secs(5);
        loop {
            assert!(Instant::now() < deadline, "timed out waiting for error");
            if let Ok(WireTunnelEvent::Status {
                epoch: 1,
                status: WireTunnelStatus::Error { reason },
            }) = rx.recv_timeout(Duration::from_millis(50))
            {
                assert_eq!(reason, "no server runs for the data folder");
                break;
            }
        }

        // Switching to a new target advances the epoch strictly past 1.
        network.switch(Connect::Local("/no/helyx/b".into()), noop.clone());
        let deadline = Instant::now() + Duration::from_secs(5);
        let switched_epoch = loop {
            assert!(Instant::now() < deadline, "timed out waiting for epoch 2");
            if let Ok(WireTunnelEvent::Status {
                epoch,
                status: WireTunnelStatus::Error { reason },
            }) = rx.recv_timeout(Duration::from_millis(50))
            {
                assert!(epoch >= 2, "expected epoch >= 2 after switch, got {epoch}");
                assert_eq!(reason, "no server runs for the data folder");
                break epoch;
            }
        };

        // Re-attaching after a previous sink observed `Connected` (page reload)
        // restarts the tunnel on a strictly newer epoch with `Starting`.
        {
            let mut guard = network.hub.lock().unwrap();
            guard.last_status = WireTunnelStatus::Connected {
                extensions: vec![],
                remote: None,
                pin: None,
            };
            guard.ever_connected = true;
        }
        let (tx2, rx2) = channel();
        network.attach(
            Arc::new(move |ev| {
                let _ = tx2.send(ev);
            }),
            Connect::Local("/no/helyx/c".into()),
            noop,
        );
        let first = rx2
            .recv_timeout(Duration::from_secs(2))
            .expect("starting event");
        assert_eq!(
            first,
            WireTunnelEvent::Status {
                epoch: switched_epoch + 1,
                status: WireTunnelStatus::Starting,
            }
        );
    }
}
