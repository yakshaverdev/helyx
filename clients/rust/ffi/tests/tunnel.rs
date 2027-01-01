//! Integration tests for the thin UniFFI transport tunnel (`helyx-client-ffi`).

use helyx_client_core::json::{Json, decode};
use helyx_client_ffi::{
    NetError, PairingStorage, Route, Tunnel, TunnelListener, pairing_name, verify_ed25519,
};
use helyx_client_net::stub;
use std::collections::HashMap;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

struct ChannelListener(Sender<String>);

impl TunnelListener for ChannelListener {
    fn on_event(&self, event_json: String) -> Result<(), NetError> {
        let _ = self.0.send(event_json);
        Ok(())
    }
}

#[derive(Default)]
struct MemoryStorage(Mutex<HashMap<String, Vec<u8>>>);

impl PairingStorage for MemoryStorage {
    fn save(&self, state: Vec<u8>) -> Result<(), NetError> {
        let text = String::from_utf8(state.clone()).map_err(|_| NetError::Invalid {
            reason: "invalid utf-8".into(),
        })?;
        let val = decode(&text).map_err(|_| NetError::Invalid {
            reason: "invalid json".into(),
        })?;
        let name = val
            .get("name")
            .and_then(Json::as_str)
            .ok_or_else(|| NetError::Invalid {
                reason: "missing name".into(),
            })?
            .to_owned();
        self.0.lock().unwrap().insert(name, state);
        Ok(())
    }

    fn load(&self, name: String) -> Result<Option<Vec<u8>>, NetError> {
        Ok(self.0.lock().unwrap().get(&name).cloned())
    }
}

fn recv_until(rx: &Receiver<String>, mut pred: impl FnMut(&Json) -> bool) -> Json {
    let deadline = Instant::now() + Duration::from_secs(5);
    while Instant::now() < deadline {
        if let Ok(raw) = rx.recv_timeout(Duration::from_millis(50)) {
            let val = decode(&raw).expect("valid TunnelEvent json");
            if pred(&val) {
                return val;
            }
        }
    }
    panic!("timed out waiting for expected tunnel event");
}

#[test]
fn validates_inputs_and_pairing_name() {
    let (tx, _rx) = channel();
    let listener = Arc::new(ChannelListener(tx));
    assert!(
        Tunnel::new_local(
            "not-an-ip".into(),
            4000,
            "tok".into(),
            vec![],
            listener.clone()
        )
        .is_err()
    );
    assert!(
        Tunnel::new_local(
            "127.0.0.1".into(),
            4000,
            "tok".into(),
            vec![Route {
                host: "  ".into(),
                port: 4001
            }],
            listener.clone()
        )
        .is_err()
    );
    assert!(Tunnel::new_paired(b"not json".to_vec(), vec![], listener).is_err());

    let link = "helyx-pair:1:eyJhIjoiMTAwLjY0LjAuMjo0NDQzIiwidCI6InRvayIsInAiOiJBQUVDQXdRRkJnY0lDUW9MREEwT0R4QVJFaE1VRlJZWEdCa2FHeHdkSGg4IiwiayI6ImNsaWVudCIsIm4iOiJwaG9uZSJ9";
    assert_eq!(pairing_name(link.into()).unwrap(), "phone");
    assert_eq!(
        pairing_name(format!("helyx://pair?link={}", link.replace(':', "%3A"))).unwrap(),
        "phone"
    );
    assert!(pairing_name("helyx-pair:2:bad".into()).is_err());

    // Ed25519 verification matches base64url (no padding) keys/signatures from Helyx.MobileBundle
    // (vector computed via Elixir `:crypto.sign(:eddsa, :none, msg, [priv, :ed25519])` for seed `[7; 32]`).
    let msg = "0.3.1|0.3.0|ios|".to_owned() + &"ab".repeat(32);
    let pk_url = "6kpsY-KcUgq-9VB7Ey7F-ZVHdq6-vnuSQh7qaRRG0iw";
    let sig_url =
        "iq7fwe9yglGRz0ghvGv1cwK9jTWHZxE6bJMratFF6CWIaKXBVpPsocvl1j95ABc-o1QDrcbLhxLpUC_1OFNyDQ";
    assert!(verify_ed25519(pk_url.into(), msg.clone(), sig_url.into()));
    assert!(!verify_ed25519(pk_url.into(), msg + "x", sig_url.into()));
    assert!(!verify_ed25519("bad".into(), "msg".into(), "bad".into()));
}

#[test]
fn local_tunnel_connects_exchanges_frames_and_breaks_cleanly() {
    let (server, stub_thread) = stub::one(|mut ws| {
        stub::welcome(&mut ws, "tok-q4");
        if let Ok(tungstenite::Message::Text(req)) = ws.read() {
            let parsed = decode(&req).unwrap();
            let id = parsed.get("id").and_then(Json::as_str).unwrap();
            let reply =
                format!(r#"{{"type":"res","id":"{id}","ok":true,"result":{{"items":[]}}}}"#);
            let _ = ws.send(tungstenite::Message::Text(reply.into()));
        }
        let _ = ws.read();
    });
    let (_, port, token) = server.local_parts().unwrap();

    let (tx, rx) = channel();
    let tunnel = Tunnel::new_local(
        "127.0.0.1".into(),
        port,
        token.to_owned(),
        vec![],
        Arc::new(ChannelListener(tx)),
    )
    .expect("starts local tunnel");

    let connected = recv_until(&rx, |v| {
        v.get("kind").and_then(Json::as_str) == Some("status")
            && v.get("status")
                .and_then(|s| s.get("kind"))
                .and_then(Json::as_str)
                == Some("connected")
    });
    let epoch = connected.get("epoch").and_then(Json::as_u64).unwrap();
    assert_eq!(epoch, 1);

    tunnel.send(
        epoch,
        vec![r#"{"type":"req","id":"1","op":"todo.list","params":{}}"#.into()],
    );
    let frames = recv_until(&rx, |v| {
        v.get("kind").and_then(Json::as_str) == Some("frames")
    });
    assert_eq!(frames.get("epoch").and_then(Json::as_u64), Some(1));
    let arr = frames.get("frames").and_then(Json::as_array).unwrap();
    assert_eq!(arr.len(), 1);
    assert!(arr[0].as_str().unwrap().contains(r#""items":[]"#));

    tunnel.break_connection(epoch, "protocol test".into());
    let err = recv_until(&rx, |v| {
        v.get("status")
            .and_then(|s| s.get("kind"))
            .and_then(Json::as_str)
            == Some("error")
    });
    assert_eq!(
        err.get("status")
            .and_then(|s| s.get("reason"))
            .and_then(Json::as_str),
        Some("protocol test")
    );
    tunnel.stop();
    let _ = stub_thread.join();
}

#[test]
fn pairing_saves_key_before_connected_and_reconnects_as_paired() {
    let (pub_tx, pub_rx) = channel();
    let pin = stub::pin();
    let pair_pin = pin.clone();
    let (port, pair_stub) = stub::tls_one(move |mut ws| {
        let public_key = stub::pairing(&mut ws, "boot-tok", &pair_pin, "phone");
        let _ = pub_tx.send(public_key);
        let _ = ws.read();
    });
    let storage = Arc::new(MemoryStorage::default());
    let (tx, rx) = channel();
    // Point the link's primary port at a closed loopback port so pairing must
    // use the supplied fallback route to reach the live TLS stub.
    let closed_port = std::net::TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let link = stub::link_text(closed_port, "phone", "boot-tok");
    let tunnel = Tunnel::new_pair(
        link,
        vec![Route {
            host: "127.0.0.1".into(),
            port,
        }],
        storage.clone(),
        Arc::new(ChannelListener(tx)),
    )
    .expect("starts pairing tunnel with fallback route");

    recv_until(&rx, |v| {
        v.get("status")
            .and_then(|s| s.get("kind"))
            .and_then(Json::as_str)
            == Some("connected")
    });
    let public_key = pub_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    let saved = storage
        .0
        .lock()
        .unwrap()
        .get("phone")
        .cloned()
        .expect("saved pairing state before connected");
    tunnel.stop();
    let _ = pair_stub.join();

    // Start a fresh TLS stub on a new port and connect using the saved state + fallback route.
    let pin = stub::pin();
    let (port2, paired_stub) = stub::tls_one(move |mut ws| {
        stub::paired(&mut ws, &pin, "phone", &public_key);
        let _ = ws.read();
    });
    let (tx2, rx2) = channel();
    let paired_tunnel = Tunnel::new_paired(
        saved,
        vec![
            // Invalid or legacy saved fallbacks must be skipped rather than blocking reconnect.
            Route {
                host: "224.0.0.1".into(),
                port: 7878,
            },
            Route {
                host: "127.0.0.1".into(),
                port: port2,
            },
        ],
        Arc::new(ChannelListener(tx2)),
    )
    .expect("starts paired tunnel");
    recv_until(&rx2, |v| {
        v.get("status")
            .and_then(|s| s.get("kind"))
            .and_then(Json::as_str)
            == Some("connected")
    });
    paired_tunnel.stop();
    let _ = paired_stub.join();
}

#[test]
fn dropping_tunnel_inside_listener_callback_does_not_deadlock() {
    let (gate_tx, gate_rx) = channel();
    let (server, stub_thread) = stub::one(move |mut ws| {
        // Hold welcome until the test has stored the tunnel in `slot`, so the
        // `connected` callback deterministically owns and drops the last handle.
        gate_rx.recv().unwrap();
        stub::welcome(&mut ws, "tok-q4");
        let _ = ws.read();
    });
    let (_, port, token) = server.local_parts().unwrap();
    let slot: Arc<Mutex<Option<Arc<Tunnel>>>> = Arc::new(Mutex::new(None));
    let (done_tx, done_rx) = channel();

    struct SelfDropListener {
        slot: Arc<Mutex<Option<Arc<Tunnel>>>>,
        done: Sender<bool>,
    }
    impl TunnelListener for SelfDropListener {
        fn on_event(&self, event_json: String) -> Result<(), NetError> {
            let val = decode(&event_json).unwrap();
            if val
                .get("status")
                .and_then(|s| s.get("kind"))
                .and_then(Json::as_str)
                == Some("connected")
            {
                let taken = self.slot.lock().unwrap().take();
                let had_tunnel = taken.is_some();
                drop(taken);
                let _ = self.done.send(had_tunnel);
            }
            Ok(())
        }
    }

    let tunnel = Tunnel::new_local(
        "127.0.0.1".into(),
        port,
        token.to_owned(),
        vec![],
        Arc::new(SelfDropListener {
            slot: slot.clone(),
            done: done_tx,
        }),
    )
    .expect("starts tunnel");
    *slot.lock().unwrap() = Some(tunnel);
    gate_tx.send(()).unwrap();
    let dropped_on_callback = done_rx
        .recv_timeout(Duration::from_secs(5))
        .expect("dropped on callback thread without deadlock");
    assert!(
        dropped_on_callback,
        "callback must actually drop the tunnel"
    );
    let _ = stub_thread.join();
}
