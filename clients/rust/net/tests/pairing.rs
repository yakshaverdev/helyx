//! The pairing of a client over TLS with the pin, the paired connection, the
//! refusals, and the deadline of a TLS connection
//! (`docs/features/client-kit.md`, "A remote server").

use base64::Engine;
use base64::engine::general_purpose::URL_SAFE_NO_PAD;
use helyx_client_core::frame::Reply;
use helyx_client_core::json::{Json, decode};
use helyx_client_core::key::Key;
use helyx_client_core::link::Link;
use helyx_client_core::operation::Operation;
use helyx_client_net as net;
use net::send::{SendId, SendOutcome};
use net::socket::{WAITS, Waits};
use net::state::{State, Store};
use net::{Server, Shared};
use ring::signature::{Ed25519KeyPair, KeyPair};
use std::io::Read;
use std::net::TcpListener;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use tungstenite::Message;
use tungstenite::protocol::CloseFrame;
use tungstenite::protocol::frame::coding::CloseCode;

/// A margin for load: other worktrees run tests on this machine.
const LOAD_MARGIN: Duration = Duration::from_secs(3);

/// A store that keeps the state in memory and records whether it saved.
#[derive(Default)]
struct Memory {
    state: Mutex<Option<State>>,
    saved: AtomicBool,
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
    let shared = Mutex::new(Shared::new());
    let (_commands, receive) = channel();
    net::run_with(
        &net::stub::fixed(server),
        None,
        &shared,
        &receive,
        &|| {},
        waits,
    )
}

#[track_caller]
fn run_pair_once(link: &Link, store: &dyn Store) -> String {
    let shared = Mutex::new(Shared::new());
    let (_commands, receive) = channel();
    net::run_pair_with(link, store, &shared, &receive, &|| {}, fast())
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

fn signed_manifest(seed: u8, version: &str) -> (String, String) {
    let kp = Ed25519KeyPair::from_seed_unchecked(&[seed; 32]).unwrap();
    let hash = "ab".repeat(32);
    let sig = kp.sign(format!("{version}|1|ios|{hash}").as_bytes());
    let pub_b64 = URL_SAFE_NO_PAD.encode(kp.public_key());
    let sig_b64 = URL_SAFE_NO_PAD.encode(sig);
    let body = format!(
        r#"{{"version":"{version}","runtimeVersion":"1","platform":"ios","sha256":"{hash}","publicKey":"{pub_b64}","signature":"{sig_b64}"}}"#
    );
    (pub_b64, body)
}

fn serve_manifests(
    ws: &mut tungstenite::WebSocket<net::stub::TlsStream>,
    manifests: Vec<String>,
    close_after: bool,
) {
    let mut manifests = manifests.into_iter();
    while let Ok(Message::Text(text)) = ws.read() {
        let value = decode(text.as_str()).unwrap();
        let op = value.get("op").and_then(Json::as_str).unwrap_or("");
        let id = value.get("id").and_then(Json::as_str).unwrap_or("");
        match op {
            "mobile.manifest" => {
                let Some(body) = manifests.next() else {
                    break;
                };
                let frame = format!(r#"{{"type":"res","id":"{id}","ok":true,"result":{body}}}"#);
                ws.send(Message::text(frame)).unwrap();
                if close_after && manifests.as_slice().is_empty() {
                    break;
                }
            }
            "records.subscribe" => {
                let frame = format!(
                    r#"{{"type":"res","id":"{id}","ok":false,"error":{{"code":"unknown_op","text":"no hub"}}}}"#
                );
                ws.send(Message::text(frame)).unwrap();
            }
            _ => {}
        }
    }
}

#[track_caller]
fn request_manifest(commands: &Sender<net::Command>, id: SendId) {
    commands
        .send(net::Command::Operation {
            send: Some(id),
            operation: Operation::mobile_manifest("ios".into()),
        })
        .unwrap();
}

#[track_caller]
fn wait_shared(
    shared: &Mutex<Shared>,
    changes: &Receiver<()>,
    label: &str,
    pred: impl Fn(&Shared) -> bool,
) {
    let deadline = Instant::now() + Duration::from_secs(2);
    while !pred(&shared.lock().unwrap()) {
        let left = deadline.saturating_duration_since(Instant::now());
        if left.is_zero() {
            panic!("{label}: timed out waiting for shared state");
        }
        match changes.recv_timeout(left) {
            Ok(()) => {}
            Err(e) => panic!("{label}: timed out waiting for shared state ({e})"),
        }
    }
}

#[test]
fn pairing_saves_state_before_first_frame_and_reconnect_signs_new_nonce() {
    // 1. Pairing saves state at welcome, before sending the first request frame.
    let token = "boot-1";
    let name = "phone";
    let pin = net::stub::pin();
    let store = Arc::new(Memory::default());
    let stub_store = store.clone();
    let read_store = store.clone();
    let stub_pin = pin.clone();
    let (at_public, public) = channel();
    let (port, stub) = net::stub::tls_one(move |mut ws| {
        let public = net::stub::pairing(&mut ws, token, &stub_pin, name);
        let records = net::stub::next_text(&mut ws);
        assert!(records.contains("records.subscribe"), "pairing: {records}");
        assert!(
            stub_store.saved.load(Ordering::SeqCst),
            "pairing: state must be saved before the first request"
        );
        at_public.send(public).unwrap();
        let saved = net::stub::next_text(&mut ws);
        assert!(saved.contains("sessions.saved"), "pairing: {saved}");
    });
    let link = net::stub::link(port, name, token);
    let (commands, receive) = channel();
    let thread = std::thread::spawn(move || {
        let shared = Mutex::new(Shared::new());
        net::run_pair_with(&link, store.as_ref(), &shared, &receive, &|| {}, fast())
    });
    let public = public.recv().unwrap();
    drop(commands);
    let _ = thread.join().unwrap();
    stub.join().unwrap();
    let state = read_store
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
    assert!(
        read_store.saved.load(Ordering::SeqCst),
        "pairing: saved flag"
    );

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
    let (commands, receive) = channel();
    let thread = std::thread::spawn(move || {
        let shared = Mutex::new(Shared::new());
        net::run_with(
            &net::stub::fixed(&server),
            None,
            &shared,
            &receive,
            &|| {},
            fast(),
        )
    });
    let (first, second) = stub.join().unwrap();
    assert_ne!(
        first, second,
        "paired reconnect: signature must change with nonce"
    );
    drop(commands);
    let _ = thread.join().unwrap();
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
    // 1. Pairing refuses to overwrite another server already stored under the same name.
    let old = net::stub::state(1, "phone", Key::generate());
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

    // 4. A failed pairing save closes cleanly and clears advertised extensions on both client and Shared.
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
        let welcome = r#"{"type":"welcome","protocol":19,"extensions":["coding"]}"#;
        ws.send(Message::text(welcome)).unwrap();
    });
    let shared = Mutex::new(Shared::new());
    let (_commands, receive) = channel();
    let line = net::run_pair_with(
        &net::stub::link(port, "phone", "boot-1"),
        &FailingStore,
        &shared,
        &receive,
        &|| {},
        fast(),
    );
    stub.join().unwrap();
    assert!(line.contains("disk full"), "failed-save: {line}");
    let guard = shared.lock().unwrap();
    assert!(guard.extensions.is_empty());
    assert!(guard.client.extensions().is_empty());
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
    let shared = Shared::new();
    let seed = URL_SAFE_NO_PAD.encode(key.seed());
    for (label, shown) in [
        ("Server::pairing", format!("{server:?}")),
        ("State", format!("{state:?}")),
        ("Shared", format!("{shared:?}")),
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

#[test]
fn mobile_manifest_pins_signing_key_and_rejects_rotated_key_across_reconnect() {
    for reconnect in [false, true] {
        let case = if reconnect { "reconnect" } else { "same-conn" };
        let (key_a, manifest_a) = signed_manifest(if reconnect { 3 } else { 1 }, "1.0.0");
        let (_key_b, manifest_b) = signed_manifest(if reconnect { 4 } else { 2 }, "1.1.0");
        let client_key = Key::generate();
        let expected_pub = client_key.public_key();
        let pin = net::stub::pin();

        let (reconnected_tx, reconnected_rx) = channel();
        let (port, stub) = if reconnect {
            let listener = TcpListener::bind("127.0.0.1:0").unwrap();
            let port = listener.local_addr().unwrap().port();
            let stub = std::thread::spawn(move || {
                let config = net::stub::tls_config(&[&rustls::version::TLS13]);
                for (i, manifest) in [manifest_a, manifest_b].into_iter().enumerate() {
                    let mut ws =
                        net::stub::tls_accept(listener.accept().unwrap().0, config.clone())
                            .unwrap();
                    net::stub::paired(&mut ws, &pin, "phone", &expected_pub);
                    if i == 1 {
                        let _ = reconnected_tx.send(());
                    }
                    serve_manifests(&mut ws, vec![manifest], true);
                    drop(ws);
                }
            });
            (port, stub)
        } else {
            net::stub::tls_one(move |mut ws| {
                net::stub::paired(&mut ws, &pin, "phone", &expected_pub);
                serve_manifests(&mut ws, vec![manifest_a, manifest_b], false);
            })
        };

        // `fixed` clones the initial `Server` (with `bundle_key: None`) across reconnects.
        let state = net::stub::state(port, "phone", client_key);
        let store = Arc::new(Memory::default());
        *store.state.lock().unwrap() = Some(state.clone());
        let shared = Arc::new(Mutex::new(Shared::new()));
        let (commands, receive) = channel();
        let (changed, changes) = channel();
        let thread_shared = shared.clone();
        let thread_store = store.clone();
        let thread = std::thread::spawn(move || {
            net::run_with(
                &net::stub::fixed(&Server::paired(state)),
                Some(thread_store.as_ref()),
                &thread_shared,
                &receive,
                &|| {
                    let _ = changed.send(());
                },
                fast(),
            )
        });

        wait_shared(&shared, &changes, &format!("{case}: connected"), |s| {
            s.line == "connected"
        });
        request_manifest(&commands, 1);
        wait_shared(&shared, &changes, &format!("{case}: manifest 1 ok"), |s| {
            s.outcomes
                .iter()
                .any(|(id, o)| *id == 1 && matches!(o, SendOutcome::Ok))
        });
        assert_eq!(
            store
                .state
                .lock()
                .unwrap()
                .as_ref()
                .unwrap()
                .bundle_key
                .as_deref(),
            Some(key_a.as_str()),
            "{case}: signing key should be pinned in store"
        );
        assert!(
            shared
                .lock()
                .unwrap()
                .replies
                .iter()
                .any(|(id, r)| *id == Some(1) && matches!(r, Reply::MobileManifest(_))),
            "{case}: first manifest reply should be delivered"
        );

        if reconnect {
            reconnected_rx
                .recv_timeout(Duration::from_secs(2))
                .expect("reconnect: second TLS connection did not complete");
            wait_shared(&shared, &changes, &format!("{case}: reconnected"), |s| {
                s.line == "connected"
            });
        }

        request_manifest(&commands, 2);
        wait_shared(
            &shared,
            &changes,
            &format!("{case}: manifest 2 rejected with invalid_key"),
            |s| {
                s.outcomes.iter().any(|(id, o)| {
                    *id == 2
                        && matches!(o, SendOutcome::Failed(msg) if msg.starts_with("invalid_key:"))
                })
            },
        );
        assert!(
            !shared
                .lock()
                .unwrap()
                .replies
                .iter()
                .any(|(id, _)| *id == Some(2)),
            "{case}: rotated key manifest must not produce a reply"
        );

        net::became_active(&commands);
        drop(commands);
        let _ = thread.join().unwrap();
        stub.join().unwrap();
    }
}
