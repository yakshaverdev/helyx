//! Client pairing over TLS with certificate pinning, paired connections,
//! refusals, and TLS connection deadlines.

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use helyx_client_core::key::Key;
use helyx_client_core::link::Link;
use helyx_client_net as net;
use net::Server;
use net::socket::{WAITS, Waits};
use net::state::{State, Store};
use net::tunnel::{
    TunnelCommand, TunnelEvent, TunnelStatus, run_tunnel_pair_with, run_tunnel_with,
    spawn_tunnel_pair_with, spawn_tunnel_with,
};
use std::io::Read;
use std::net::TcpListener;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::channel;
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use tungstenite::Message;
use tungstenite::protocol::CloseFrame;
use tungstenite::protocol::frame::coding::CloseCode;

/// A margin for load: other worktrees run tests on this machine.
const LOAD_MARGIN: Duration = Duration::from_secs(3);

/// A store that keeps the state in memory and records whether it saved.
#[derive(Default, Clone)]
struct Memory {
    state: Arc<Mutex<Option<State>>>,
    saved: Arc<AtomicBool>,
}

impl Store for Memory {
    fn save(&self, state: &State, _replace: bool) -> Result<(), String> {
        *self.state.lock().unwrap() = Some(state.clone());
        self.saved.store(true, Ordering::SeqCst);
        Ok(())
    }

    fn load(&self, name: &str) -> Result<Option<State>, String> {
        Ok(self
            .state
            .lock()
            .unwrap()
            .clone()
            .filter(|state| state.name == name))
    }
}

/// A paired server at `port` with `name` and `key`.
fn paired(port: u16, name: &str, key: Key) -> Server {
    Server::paired(net::stub::state(port, name, key))
}

/// The waits of a test that reconnects at once.
fn fast() -> Waits {
    Waits {
        pause: Duration::from_millis(10),
        poll: Duration::from_millis(20),
        ..WAITS
    }
}

#[track_caller]
fn run_once(server: &Server, waits: Waits) -> String {
    let (_commands, receive) = channel::<TunnelCommand>();
    run_tunnel_with(&net::stub::fixed(server), None, &receive, &|_| {}, waits)
}

#[track_caller]
fn run_pair_once(link: &Link, store: &dyn Store) -> String {
    let (_commands, receive) = channel::<TunnelCommand>();
    run_tunnel_pair_with(link, store, &receive, &|_| {}, fast())
}

/// A TLS stub that sends a challenge, reads the client hello, and closes with 4401.
fn reject_with_4401() -> (u16, JoinHandle<()>) {
    net::stub::tls_one(|mut ws| {
        net::stub::challenge(&mut ws);
        let _hello = net::stub::next_text(&mut ws);
        ws.close(Some(CloseFrame {
            code: CloseCode::from(4401),
            reason: "".into(),
        }))
        .unwrap();
        let _ = ws.flush();
        let _ = ws.read();
    })
}

/// A TCP stub that attempts a TLS handshake with `version` and asserts it fails.
fn tls_handshake_fails(
    version: &'static rustls::SupportedProtocolVersion,
    assert_no_frame: bool,
) -> (u16, JoinHandle<()>) {
    net::stub::tcp_one(move |mut stream| {
        let config = net::stub::tls_config(&[version]);
        let mut tls = rustls::StreamOwned::new(
            rustls::ServerConnection::new(config).unwrap(),
            stream.try_clone().unwrap(),
        );
        let mut failed = false;
        while tls.conn.is_handshaking() {
            if tls.conn.complete_io(&mut tls.sock).is_err() {
                failed = true;
                break;
            }
        }
        if assert_no_frame {
            assert!(
                tls.conn.is_handshaking(),
                "wrong-pin: handshake should fail"
            );
            let mut first = [0u8; 1];
            stream
                .set_read_timeout(Some(Duration::from_millis(500)))
                .unwrap();
            assert_eq!(
                stream.read(&mut first).unwrap_or(0),
                0,
                "wrong-pin: a frame reached the stub"
            );
        } else {
            assert!(
                failed || tls.conn.is_handshaking(),
                "tls12: handshake should fail"
            );
        }
    })
}

#[track_caller]
fn assert_upgrade_timeout(label: &str, port: u16, stub: JoinHandle<()>, waits: Waits) {
    let started = Instant::now();
    let line = run_once(&paired(port, "phone", Key::generate()), waits);
    let elapsed = started.elapsed();
    stub.join().unwrap();
    assert!(
        line.ends_with("the upgrade took over 500 ms"),
        "{label}: {line}"
    );
    assert!(elapsed >= waits.welcome, "{label}: {elapsed:?}");
    assert!(
        elapsed < waits.welcome + LOAD_MARGIN,
        "{label}: {elapsed:?}"
    );
}

#[test]
fn pairing_saves_state_before_connected_and_reconnect_signs_new_nonce() {
    // 1. Pairing saves state at welcome, before Connected is delivered to the host.
    let token = "boot-1";
    let name = "phone";
    let pin = net::stub::pin();
    let store = Memory::default();
    let check_store = store.clone();
    let stub_pin = pin.clone();
    let (at_public, public) = channel();
    let (port, stub) = net::stub::tls_one(move |mut ws| {
        let public = net::stub::pairing(&mut ws, token, &stub_pin, name);
        at_public.send(public).unwrap();
        let _ = ws.read();
    });
    let link = net::stub::link(port, name, token);
    let (ev_tx, ev_rx) = channel();
    let saw_saved_before_connected = Arc::new(AtomicBool::new(false));
    let saw_flag = saw_saved_before_connected.clone();
    let cb_store = store.clone();
    let (handle, thread) = spawn_tunnel_pair_with(
        &link,
        Box::new(store),
        move |ev| {
            if matches!(
                ev,
                TunnelEvent::Status {
                    status: TunnelStatus::Connected { .. },
                    ..
                }
            ) {
                saw_flag.store(cb_store.saved.load(Ordering::SeqCst), Ordering::SeqCst);
            }
            let _ = ev_tx.send(ev);
        },
        fast(),
    )
    .unwrap();
    let public = public.recv().unwrap();
    loop {
        if matches!(
            ev_rx.recv_timeout(Duration::from_secs(5)).unwrap(),
            TunnelEvent::Status {
                status: TunnelStatus::Connected { .. },
                ..
            }
        ) {
            break;
        }
    }
    assert!(
        saw_saved_before_connected.load(Ordering::SeqCst),
        "pairing: state must be saved before Connected is delivered"
    );
    handle.stop();
    let _ = thread.join().unwrap();
    stub.join().unwrap();
    let state = check_store
        .state
        .lock()
        .unwrap()
        .clone()
        .expect("pairing: saved state");
    assert_eq!(
        (state.host.as_str(), state.port, state.pin.as_str()),
        ("127.0.0.1", port, pin.as_str()),
        "pairing: saved endpoint"
    );
    assert_eq!(state.name, name, "pairing: saved name");
    assert_eq!(state.key.public_key(), public, "pairing: saved key");

    // 2. A paired connection signs the new nonce on reconnect.
    let key = Key::generate();
    let expected_pub = key.public_key();
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let stub = std::thread::spawn(move || {
        let config = net::stub::tls_config(&[&rustls::version::TLS13]);
        let mut ws = net::stub::tls_accept(listener.accept().unwrap().0, config.clone()).unwrap();
        let first = net::stub::paired(&mut ws, &pin, name, &expected_pub);
        drop(ws);
        let mut ws = net::stub::tls_accept(listener.accept().unwrap().0, config).unwrap();
        let mut nonce = [0u8; 32];
        nonce[0] = 1;
        let second = net::stub::paired_with(&mut ws, &nonce, &pin, name, &expected_pub);
        (first, second)
    });
    let server = paired(port, name, key);
    let (handle, thread) =
        spawn_tunnel_with(Box::new(net::stub::fixed(&server)), None, |_| {}, fast());
    let (first, second) = stub.join().unwrap();
    assert_ne!(
        first, second,
        "paired reconnect: signature must change with nonce"
    );
    handle.stop();
    let _ = thread.join().unwrap();

    // 3. Pairing through a fallback route persists routes to State so reload reconnects via fallback.
    let dead_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let dead_port = dead_listener.local_addr().unwrap().port();
    drop(dead_listener);

    let fb_listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let fb_port = fb_listener.local_addr().unwrap().port();
    let fb_pin = net::stub::pin();
    let fb_stub = std::thread::spawn(move || {
        let config = net::stub::tls_config(&[&rustls::version::TLS13]);
        let mut ws =
            net::stub::tls_accept(fb_listener.accept().unwrap().0, config.clone()).unwrap();
        let paired_pub = net::stub::pairing(&mut ws, "boot-fb", &fb_pin, "laptop");
        drop(ws);
        let mut ws = net::stub::tls_accept(fb_listener.accept().unwrap().0, config).unwrap();
        let _sig = net::stub::paired(&mut ws, &fb_pin, "laptop", &paired_pub);
    });
    let mut fb_link = net::stub::link(dead_port, "laptop", "boot-fb");
    fb_link.routes = vec![("127.0.0.1".into(), fb_port)];
    let store_dir = std::env::temp_dir().join(format!("helyx-fb-persist-{}", std::process::id()));
    let _ = std::fs::remove_dir_all(&store_dir);
    let file_store = net::state::FileStore::new(&store_dir);
    let server = Server::pair(&fb_link, &file_store).unwrap();
    let (connected_tx, connected_rx) = channel();
    let (handle, thread) = spawn_tunnel_with(
        Box::new(net::stub::fixed(&server)),
        Some(Box::new(file_store.clone())),
        move |event| {
            if matches!(
                event,
                TunnelEvent::Status {
                    status: TunnelStatus::Connected { .. },
                    ..
                }
            ) {
                let _ = connected_tx.send(());
            }
        },
        fast(),
    );
    connected_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    handle.stop();
    let _ = thread.join().unwrap();

    // Reload from disk and reconnect through Server::paired (primary is dead; fallback must be used).
    let reloaded = file_store.load("laptop").unwrap().expect("saved state");
    assert_eq!(reloaded.routes, vec![("127.0.0.1".to_owned(), fb_port)]);
    let (re_tx, re_rx) = channel();
    let (handle, thread) = spawn_tunnel_with(
        Box::new(net::stub::fixed(&Server::paired(reloaded))),
        None,
        move |event| {
            if matches!(
                event,
                TunnelEvent::Status {
                    status: TunnelStatus::Connected { .. },
                    ..
                }
            ) {
                let _ = re_tx.send(());
            }
        },
        fast(),
    );
    re_rx.recv_timeout(Duration::from_secs(5)).unwrap();
    handle.stop();
    let _ = thread.join().unwrap();
    fb_stub.join().unwrap();
    let _ = std::fs::remove_dir_all(&store_dir);
}

#[test]
fn tls_rejects_wrong_pin_before_any_frame_and_tls_12_only_server() {
    // Wrong pin fails during TLS handshake before any WebSocket frame is sent.
    let (port, stub) = tls_handshake_fails(&rustls::version::TLS13, true);
    let mut state = net::stub::state(port, "phone", Key::generate());
    state.pin = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB".into();
    let line = run_once(&Server::paired(state), fast());
    stub.join().unwrap();
    assert!(
        line.contains("the certificate is not the paired one"),
        "wrong-pin: {line}"
    );

    // TLS 1.2-only server is refused as a connection error, not a pin mismatch.
    let (port, stub) = tls_handshake_fails(&rustls::version::TLS12, false);
    let line = run_once(&paired(port, "phone", Key::generate()), fast());
    stub.join().unwrap();
    assert!(line.starts_with("could not connect"), "tls12: {line}");
    assert!(
        !line.contains("the certificate is not the paired one"),
        "tls12: {line}"
    );
}

#[test]
fn pairing_and_revocation_refusals_preserve_state() {
    // 1. Pairing refuses to overwrite another server (different pin) stored under the same name.
    let mut old = net::stub::state(1, "phone", Key::generate());
    old.pin = "BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB".into();
    let store = Memory::default();
    *store.state.lock().unwrap() = Some(old.clone());
    let line = run_pair_once(&net::stub::link(2, "phone", "boot-1"), &store);
    assert!(
        line.starts_with("the name phone is paired with"),
        "existing-name: {line}"
    );
    assert!(
        !store.saved.load(Ordering::SeqCst),
        "existing-name: should not save"
    );
    assert_eq!(
        *store.state.lock().unwrap(),
        Some(old),
        "existing-name: previous state must stay intact"
    );

    // 1b. Re-pairing the same server (matching pin) at a new host/port is accepted and preserves routes.
    let same_pin_old = net::stub::state(1, "phone", Key::generate());
    let same_store = Memory::default();
    *same_store.state.lock().unwrap() = Some(same_pin_old);
    let mut moved = net::stub::link(9999, "phone", "boot-2");
    moved.host = "192.168.1.42".into();
    moved.routes = vec![("100.64.1.9".into(), 9999)];
    let updated = Server::pair(&moved, &same_store)
        .expect("same pin should allow address update")
        .with_fallbacks([
            ("0.0.0.0".to_owned(), 9999),
            ("100.64.1.9".to_owned(), 9999),
            ("Box.Local".to_owned(), 9999),
            ("box.local".to_owned(), 9999),
            ("10.0.0.1".to_owned(), 9999),
            ("10.0.0.2".to_owned(), 9999),
            ("10.0.0.3".to_owned(), 9999),
            ("10.0.0.4".to_owned(), 9999),
            ("10.0.0.5".to_owned(), 9999),
            ("10.0.0.6".to_owned(), 9999),
            ("10.0.0.7".to_owned(), 9999),
            ("10.0.0.8".to_owned(), 9999),
        ]);
    // Primary + at most 8 validated, deduplicated fallbacks (wildcards and mixed-case duplicates dropped).
    assert_eq!(updated.routes().len(), 9);
    assert_eq!(
        &updated.routes()[..3],
        &[
            ("192.168.1.42".to_owned(), 9999),
            ("100.64.1.9".to_owned(), 9999),
            ("box.local".to_owned(), 9999),
        ]
    );

    // 2. A link refused with 4401 saves nothing.
    let (port, stub) = reject_with_4401();
    let store = Memory::default();
    let line = run_pair_once(&net::stub::link(port, "phone", "boot-1"), &store);
    stub.join().unwrap();
    assert_eq!(line, "the server refused the link", "refused-link");
    assert!(
        !store.saved.load(Ordering::SeqCst),
        "refused-link: should not save"
    );
    assert!(
        store.state.lock().unwrap().is_none(),
        "refused-link: store must stay empty"
    );

    // 3. A revoked paired app stops with the pair-again line.
    let (port, stub) = reject_with_4401();
    let line = run_once(&paired(port, "phone", Key::generate()), fast());
    stub.join().unwrap();
    assert_eq!(
        line, "the server closed this app: another connection uses its name, or it was revoked",
        "revoked-app"
    );

    // 4. A failed pairing save closes cleanly and never emits Connected.
    struct FailingStore;
    impl net::Store for FailingStore {
        fn load(&self, _name: &str) -> Result<Option<net::State>, String> {
            Ok(None)
        }
        fn save(&self, _state: &net::State, _replace: bool) -> Result<(), String> {
            Err("disk full".into())
        }
    }
    let (port, stub) = net::stub::tls_one(|mut ws| {
        let challenge =
            r#"{"type":"challenge","nonce":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}"#;
        ws.send(Message::text(challenge)).unwrap();
        let _hello = net::stub::next_text(&mut ws);
        let welcome = r#"{"type":"welcome","protocol":1,"extensions":["coding"]}"#;
        ws.send(Message::text(welcome)).unwrap();
    });
    let (_commands, receive) = channel::<TunnelCommand>();
    let saw_connected = AtomicBool::new(false);
    let line = run_tunnel_pair_with(
        &net::stub::link(port, "phone", "boot-1"),
        &FailingStore,
        &receive,
        &|ev| {
            if matches!(
                ev,
                TunnelEvent::Status {
                    status: TunnelStatus::Connected { .. },
                    ..
                }
            ) {
                saw_connected.store(true, Ordering::SeqCst);
            }
        },
        fast(),
    );
    stub.join().unwrap();
    assert!(line.contains("disk full"), "failed-save: {line}");
    assert!(!saw_connected.load(Ordering::SeqCst));
}

#[test]
fn the_welcome_deadline_covers_the_tls_handshake_and_the_upgrade() {
    let waits = Waits {
        welcome: Duration::from_millis(500),
        poll: Duration::from_millis(50),
        pause: Duration::ZERO,
        ..WAITS
    };

    // Server completes TLS 1.3 handshake and then says nothing.
    let (port, stub) =
        net::stub::tls_one_with(net::stub::tls_config(&[&rustls::version::TLS13]), |_tls| {
            std::thread::sleep(Duration::from_secs(2));
        });
    assert_upgrade_timeout("post-tls", port, stub, waits);

    // Server sends no ClientHello answer: the same deadline ends the TLS handshake.
    let (port, stub) = net::stub::tcp_one(|mut stream| {
        stream
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let mut buf = [0u8; 1_024];
        let _ = stream.read(&mut buf);
        std::thread::sleep(Duration::from_secs(1));
    });
    assert_upgrade_timeout("pre-tls", port, stub, waits);
}

#[test]
fn no_debug_form_holds_the_token_or_the_key() {
    let token = "boot-9d2c";
    let key = Key::generate();
    let link = net::stub::link(1, "phone", token);
    let server = Server::pairing(&link, key.clone());
    let state = net::stub::state(1, "phone", key.clone());
    let seed = URL_SAFE_NO_PAD.encode(key.seed());
    for (label, shown) in [
        ("Server::pairing", format!("{server:?}")),
        ("State", format!("{state:?}")),
        ("Link", format!("{link:?}")),
    ] {
        assert!(!shown.contains(token), "{label} leaked token: {shown}");
        assert!(!shown.contains(&seed), "{label} leaked seed: {shown}");
        assert!(
            !shown.contains(&key.public_key()),
            "{label} leaked public key: {shown}"
        );
    }
    let local = Server::local("127.0.0.1".parse().unwrap(), 1, token);
    assert!(
        !format!("{local:?}").contains(token),
        "Server::local leaked token"
    );
}
