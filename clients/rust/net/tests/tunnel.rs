//! Unit and integration tests for `helyx_client_net::tunnel` (ADR 0019).

use helyx_client_core::json::REQUEST_BYTES;
use helyx_client_net::socket::Waits;
use helyx_client_net::state::{State, Store};
use helyx_client_net::tunnel::{
    TunnelEvent, TunnelStatus, spawn_tunnel_pair_with, spawn_tunnel_with,
};
use helyx_client_net::{Server, stub, tls};
use std::collections::HashMap;
use std::io::Write;
use std::net::TcpListener;
use std::sync::atomic::{AtomicBool, AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, RecvTimeoutError, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use tungstenite::Message;
use tungstenite::protocol::CloseFrame;
use tungstenite::protocol::frame::coding::CloseCode;

const FAST: Waits = Waits {
    connect: Duration::from_secs(2),
    welcome: Duration::from_millis(500),
    silence: Duration::from_millis(500),
    send: Duration::from_millis(500),
    pause: Duration::from_millis(40),
    poll: Duration::from_millis(10),
    send_buffer: None,
};

const WAIT: Duration = Duration::from_secs(5);

#[derive(Default, Clone)]
struct MemStore {
    inner: Arc<Mutex<HashMap<String, State>>>,
    fail_save: bool,
}

impl Store for MemStore {
    fn load(&self, name: &str) -> Result<Option<State>, String> {
        Ok(self.inner.lock().unwrap().get(name).cloned())
    }

    fn save(&self, state: &State, _replace: bool) -> Result<(), String> {
        if self.fail_save {
            return Err("disk full".into());
        }
        self.inner
            .lock()
            .unwrap()
            .insert(state.name.clone(), state.clone());
        Ok(())
    }
}

fn wait_for<T>(rx: &Receiver<TunnelEvent>, mut pred: impl FnMut(TunnelEvent) -> Option<T>) -> T {
    let deadline = Instant::now() + WAIT;
    loop {
        assert!(Instant::now() < deadline, "timed out waiting for event");
        match rx.recv_timeout(Duration::from_millis(50)) {
            Ok(ev) => {
                if let Some(found) = pred(ev) {
                    return found;
                }
            }
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => panic!("event channel disconnected"),
        }
    }
}

#[test]
fn handshake_batching_byte_cap_close_ack_stale_epoch_and_break() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let clean_close = Arc::new(AtomicBool::new(false));
    let clean_close_srv = clean_close.clone();

    let srv_thread = std::thread::spawn(move || {
        // Epoch 1: welcome with extensions, send burst of 20 small frames (exercises batching),
        // then two 600 KB frames (must split to respect 1 MiB batch cap), then one 1.2 MB frame
        // (valid individually oversized frame delivered alone), read client echo, then close cleanly
        // and verify peer receives close ACK (not ResetWithoutClosingHandshake).
        let (stream, _) = listener.accept().unwrap();
        let mut ws = tungstenite::accept(stream).unwrap();
        stub::challenge(&mut ws);
        let hello = ws.read().unwrap().into_text().unwrap();
        assert!(hello.contains(r#""protocol":1"#));
        ws.send(Message::text(
            r#"{"type":"welcome","protocol":1,"extensions":["coding"]}"#,
        ))
        .unwrap();
        for i in 0..20 {
            ws.send(Message::text(format!(r#"{{"n":{i}}}"#))).unwrap();
        }
        let big600 = format!(r#"{{"b":"{}"}}"#, "x".repeat(600_000));
        let big1200 = format!(r#"{{"b":"{}"}}"#, "y".repeat(1_200_000));
        ws.send(Message::text(big600.clone())).unwrap();
        ws.send(Message::text(big600)).unwrap();
        ws.send(Message::text(big1200)).unwrap();

        let echoed = ws.read().unwrap().into_text().unwrap();
        assert_eq!(echoed, r#"{"ping":1}"#);
        ws.close(None).unwrap();
        ws.flush().unwrap();
        // Peer should receive the client's close ACK frame cleanly.
        if let Ok(Message::Close(_)) = ws.read() {
            clean_close_srv.store(true, Ordering::SeqCst);
        }
        drop(ws);

        // Epoch 2: reconnect, ensure stale epoch-1 frame is NOT received, accept epoch-2 frame,
        // wait for client protocol-break close.
        let (stream2, _) = listener.accept().unwrap();
        let mut ws2 = tungstenite::accept(stream2).unwrap();
        stub::welcome(&mut ws2, "secret");
        let msg = ws2.read().unwrap().into_text().unwrap();
        assert_eq!(msg, r#"{"ping":2}"#);
        let _ = ws2.read();
    });

    let server = Server::local("127.0.0.1".parse().unwrap(), port, "secret");
    let (tx, rx) = channel();
    let (handle, thread) = spawn_tunnel_with(
        Box::new(move || Ok(server.clone())),
        None,
        move |ev| {
            let _ = tx.send(ev);
        },
        FAST,
    );

    let (epoch1, exts) = wait_for(&rx, |ev| match ev {
        TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Connected { extensions, remote },
        } => {
            assert_eq!(remote, None);
            Some((epoch, extensions))
        }
        _ => None,
    });
    assert_eq!(epoch1, 1);
    assert_eq!(exts, vec!["coding"]);

    let mut received = vec![];
    let mut max_batch_len = 0usize;
    while received.len() < 23 {
        let frames = wait_for(&rx, |ev| match ev {
            TunnelEvent::Frames { epoch, frames } => {
                assert_eq!(epoch, epoch1);
                Some(frames)
            }
            _ => None,
        });
        max_batch_len = max_batch_len.max(frames.len());
        // Multi-frame batches must strictly stay within the 1 MiB cap.
        if frames.len() > 1 {
            let bytes: usize = frames.iter().map(String::len).sum();
            assert!(
                bytes <= 1_048_576,
                "multi-frame batch exceeded 1 MiB: {bytes} bytes across {} frames",
                frames.len()
            );
        }
        received.extend(frames);
    }
    assert!(
        max_batch_len > 1,
        "expected inbound frame batching to deliver >1 frame in a batch"
    );
    for (i, frame) in received.iter().take(20).enumerate() {
        assert_eq!(frame, &format!(r#"{{"n":{i}}}"#));
    }
    assert_eq!(received[20].len(), 600_008);
    assert_eq!(received[21].len(), 600_008);
    assert_eq!(received[22].len(), 1_200_008);

    handle.send(epoch1, vec![r#"{"ping":1}"#.into()]);

    // Wait for reconnect on epoch 2.
    let epoch2 = wait_for(&rx, |ev| match ev {
        TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Connected { .. },
        } if epoch > epoch1 => Some(epoch),
        _ => None,
    });
    assert_eq!(epoch2, 2);
    assert!(
        clean_close.load(Ordering::SeqCst),
        "expected peer to receive clean WebSocket close ACK"
    );

    // Stale send & stale break for epoch 1 must be silently dropped.
    handle.send(epoch1, vec![r#"{"stale":true}"#.into()]);
    handle.break_connection(epoch1, "stale break");
    handle.send(epoch2, vec![r#"{"ping":2}"#.into()]);

    // Active break on epoch 2 closes socket and stops reconnecting.
    handle.break_connection(epoch2, "bad frame");
    let final_line = thread.join().unwrap();
    assert_eq!(final_line, "bad frame");
    srv_thread.join().unwrap();
}

#[test]
fn protocol_refused_and_unauthorized_stop_without_reconnecting() {
    for (label, response, expected_status_is_refused) in [
        (
            "refused",
            Message::text(r#"{"type":"refused","code":"protocol","server_protocol":2}"#),
            true,
        ),
        (
            "unauthorized",
            Message::Close(Some(CloseFrame {
                code: CloseCode::Library(4401),
                reason: "bad token".into(),
            })),
            false,
        ),
    ] {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            stub::challenge(&mut ws);
            let _ = ws.read().unwrap();
            ws.send(response).unwrap();
        });

        let server = Server::local("127.0.0.1".parse().unwrap(), port, "secret");
        let (tx, rx) = channel();
        let (_handle, thread) = spawn_tunnel_with(
            Box::new(move || Ok(server.clone())),
            None,
            move |ev| {
                let _ = tx.send(ev);
            },
            FAST,
        );
        let line = thread.join().unwrap();
        srv.join().unwrap();
        let events: Vec<_> = rx.try_iter().collect();
        if expected_status_is_refused {
            assert!(line.contains("protocol 2"), "{label}: {line}");
            assert!(events.iter().any(|e| matches!(
                e,
                TunnelEvent::Status {
                    status: TunnelStatus::Refused { server_protocol: 2 },
                    ..
                }
            )));
        } else {
            assert_eq!(line, "the server refused the token", "{label}");
            assert!(events.iter().any(|e| matches!(
                e,
                TunnelEvent::Status {
                    status: TunnelStatus::Error { reason },
                    ..
                } if reason == "the server refused the token"
            )));
        }
    }
}

#[test]
fn route_fallback_pre_welcome_wake_ignored_and_post_welcome_wake_skips_pause() {
    let dead_port = TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port();
    let live = TcpListener::bind("127.0.0.1:0").unwrap();
    let live_port = live.local_addr().unwrap().port();
    let (hello_seen_tx, hello_seen_rx) = channel();
    let (send_welcome_tx, send_welcome_rx) = channel();

    let srv = std::thread::spawn(move || {
        // Epoch 1: hold after receiving `hello` until test sends pre-welcome `BecameActive`.
        let (stream1, _) = live.accept().unwrap();
        let mut ws1 = tungstenite::accept(stream1).unwrap();
        stub::challenge(&mut ws1);
        let _hello = ws1.read().unwrap();
        hello_seen_tx.send(()).unwrap();
        send_welcome_rx.recv().unwrap();
        stub::welcome_frame(&mut ws1);
        let _ = ws1.read();

        // Epoch 2: post-welcome `BecameActive` reconnects immediately.
        let (stream2, _) = live.accept().unwrap();
        let mut ws2 = tungstenite::accept(stream2).unwrap();
        stub::welcome(&mut ws2, "tok");
        let _ = ws2.read();
    });

    // Long pause (5s) proves post-welcome BecameActive takes ReconnectImmediate.
    let long_pause = Waits {
        pause: Duration::from_secs(5),
        welcome: Duration::from_secs(2),
        ..FAST
    };
    let server = Server::local("127.0.0.1".parse().unwrap(), dead_port, "tok")
        .with_fallbacks([("127.0.0.1".to_owned(), live_port)]);
    let (tx, rx) = channel();
    let (handle, thread) = spawn_tunnel_with(
        Box::new(move || Ok(server.clone())),
        None,
        move |ev| {
            let _ = tx.send(ev);
        },
        long_pause,
    );

    // Send `BecameActive` right as `welcome` is sent (with zero sleep so it can race
    // with the blocking read of `welcome`): MUST be ignored and MUST NOT reconnect!
    hello_seen_rx.recv_timeout(WAIT).unwrap();
    handle.became_active();
    send_welcome_tx.send(()).unwrap();

    let epoch1 = wait_for(&rx, |ev| match ev {
        TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Connected { .. },
        } => Some(epoch),
        _ => None,
    });
    assert_eq!(epoch1, 1);
    // Confirm the pre-welcome wake did not trigger a spurious reconnect after Connected(1).
    assert!(
        rx.recv_timeout(Duration::from_millis(80)).is_err(),
        "pre-welcome BecameActive triggered a spurious reconnect"
    );

    // Post-welcome `BecameActive` reconnects immediately, far faster than the 5s pause.
    let started = Instant::now();
    handle.became_active();
    let epoch2 = wait_for(&rx, |ev| match ev {
        TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Connected { .. },
        } if epoch > epoch1 => Some(epoch),
        _ => None,
    });
    assert_eq!(epoch2, 2);
    assert!(
        started.elapsed() < Duration::from_secs(2),
        "BecameActive did not bypass the 5s pause: {:?}",
        started.elapsed()
    );

    handle.stop();
    let _ = thread.join().unwrap();
    srv.join().unwrap();
}

#[test]
fn tls_pinning_pairing_persistence_and_paired_reconnect() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let config = stub::tls_config(&[&rustls::version::TLS13]);
    let pin = stub::pin();
    let pin_srv = pin.clone();
    let srv = std::thread::spawn(move || {
        // Epoch 1: pairing handshake with bootstrap token, burst of 3 TLS frames, then drop.
        let (stream1, _) = listener.accept().unwrap();
        let mut ws1 = stub::tls_accept(stream1, config.clone()).unwrap();
        let pub_key = stub::pairing(&mut ws1, "boot-tok", &pin_srv, "phone");
        for i in 0..3 {
            ws1.send(Message::text(format!(r#"{{"tls":{i}}}"#)))
                .unwrap();
        }
        let _ = ws1.close(None);
        drop(ws1);

        // Epoch 2: reconnect MUST use paired Ed25519 signature (no bootstrap token!).
        let (stream2, _) = listener.accept().unwrap();
        let mut ws2 = stub::tls_accept(stream2, config).unwrap();
        let _sig = stub::paired(&mut ws2, &pin_srv, "phone", &pub_key);
        ws2.send(Message::text(r#"{"paired":true}"#)).unwrap();
        let _ = ws2.read();
    });

    let link = stub::link(port, "phone", "boot-tok");
    let store = MemStore::default();
    let store_check = store.clone();
    let (tx, rx) = channel();
    let (handle, thread) = spawn_tunnel_pair_with(
        &link,
        Box::new(store),
        move |ev| {
            let _ = tx.send(ev);
        },
        FAST,
    )
    .unwrap();

    let (epoch1, remote) = wait_for(&rx, |ev| match ev {
        TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Connected { remote, .. },
        } => Some((epoch, remote)),
        _ => None,
    });
    assert_eq!(epoch1, 1);
    assert_eq!(remote, Some(format!("127.0.0.1:{port}")));
    assert!(handle.snapshot().pairing_saved);
    assert!(store_check.load("phone").unwrap().is_some());

    let mut tls_frames = vec![];
    while tls_frames.len() < 3 {
        let batch = wait_for(&rx, |ev| match ev {
            TunnelEvent::Frames { epoch, frames } if epoch == epoch1 => Some(frames),
            _ => None,
        });
        tls_frames.extend(batch);
    }
    assert_eq!(
        tls_frames,
        vec![r#"{"tls":0}"#, r#"{"tls":1}"#, r#"{"tls":2}"#]
    );

    let epoch2 = wait_for(&rx, |ev| match ev {
        TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Connected { .. },
        } if epoch > epoch1 => Some(epoch),
        _ => None,
    });
    assert_eq!(epoch2, 2);
    let paired_frames = wait_for(&rx, |ev| match ev {
        TunnelEvent::Frames { epoch, frames } if epoch == epoch2 => Some(frames),
        _ => None,
    });
    assert_eq!(paired_frames, vec![r#"{"paired":true}"#]);

    handle.stop();
    let _ = thread.join().unwrap();
    srv.join().unwrap();

    // Wrong SPKI pin fails with tls::MISMATCH without connecting.
    let bad_config = stub::tls_config(&[&rustls::version::TLS13]);
    let (bad_port, bad_srv) = stub::tcp_one(move |stream| {
        let _ = stub::tls_accept(stream, bad_config);
    });
    let mut bad_link = stub::link(bad_port, "phone2", "boot-tok");
    bad_link.pin = "A".repeat(43);
    let (tx2, _rx2) = channel();
    let (_h2, t2) = spawn_tunnel_pair_with(
        &bad_link,
        Box::new(MemStore::default()),
        move |ev| {
            let _ = tx2.send(ev);
        },
        FAST,
    )
    .unwrap();
    let err = t2.join().unwrap();
    assert!(err.contains(tls::MISMATCH), "unexpected error: {err}");
    let _ = bad_srv.join();
}

#[test]
fn late_break_during_second_upgrade_source_errors_and_failed_pairing_save() {
    // 1a. Break(1) arriving during the blocking read of epoch 2's `welcome` MUST stop
    // without emitting Connected(2) and emit monotonic Error(epoch >= 2).
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let (hello2_tx, hello2_rx) = channel();
    let (release2_tx, release2_rx) = channel();
    let srv = std::thread::spawn(move || {
        let (stream1, _) = listener.accept().unwrap();
        let mut ws1 = tungstenite::accept(stream1).unwrap();
        stub::welcome(&mut ws1, "tok");
        ws1.send(Message::text(r#"{"bad":true}"#)).unwrap();
        let _ = ws1.close(None);
        drop(ws1);

        // Second connection: complete upgrade + challenge/hello, then hold before welcome
        // so Break(1) arrives during the blocking read of `welcome`.
        let (stream2, _) = listener.accept().unwrap();
        let mut ws2 = tungstenite::accept(stream2).unwrap();
        stub::challenge(&mut ws2);
        let _ = ws2.read().unwrap();
        hello2_tx.send(()).unwrap();
        release2_rx.recv().unwrap();
        stub::welcome_frame(&mut ws2);
        let _ = ws2.read();
    });

    let server = Server::local("127.0.0.1".parse().unwrap(), port, "tok");
    let (tx, rx) = channel();
    let (handle, thread) = spawn_tunnel_with(
        Box::new(move || Ok(server.clone())),
        None,
        move |ev| {
            let _ = tx.send(ev);
        },
        FAST,
    );

    let epoch1 = wait_for(&rx, |ev| match ev {
        TunnelEvent::Frames { epoch, .. } => Some(epoch),
        _ => None,
    });
    hello2_rx.recv_timeout(WAIT).unwrap();
    handle.break_connection(epoch1, "late break during welcome");
    release2_tx.send(()).unwrap();
    let err_epoch = wait_for(&rx, |ev| match ev {
        TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Error { reason },
        } if reason == "late break during welcome" => Some(epoch),
        TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Connected { .. },
        } if epoch > epoch1 => panic!("must not emit Connected(2) after Break(1)"),
        _ => None,
    });
    assert!(
        err_epoch >= 2,
        "emitted epoch must stay monotonic: {err_epoch}"
    );
    let line = thread.join().unwrap();
    assert_eq!(line, "late break during welcome");
    srv.join().unwrap();

    // 1b. Second handshake fails (Reconnecting(2)), then late Break(1) arrives during pause:
    // emitted Error epoch must stay monotonic (>= 2), never going back to 1.
    let listener_m = TcpListener::bind("127.0.0.1:0").unwrap();
    let port_m = listener_m.local_addr().unwrap().port();
    let srv_m = std::thread::spawn(move || {
        let (stream1, _) = listener_m.accept().unwrap();
        let mut ws1 = tungstenite::accept(stream1).unwrap();
        stub::welcome(&mut ws1, "tok");
        ws1.send(Message::text(r#"{"bad":true}"#)).unwrap();
        let _ = ws1.close(None);
        drop(ws1);

        // Drop epoch 2 during handshake before welcome -> tunnel emits Reconnecting(2).
        let (stream2, _) = listener_m.accept().unwrap();
        let ws2 = tungstenite::accept(stream2).unwrap();
        drop(ws2);
    });
    let pause_m = Waits {
        pause: Duration::from_millis(300),
        ..FAST
    };
    let server_m = Server::local("127.0.0.1".parse().unwrap(), port_m, "tok");
    let (tx_m, rx_m) = channel();
    let (handle_m, thread_m) = spawn_tunnel_with(
        Box::new(move || Ok(server_m.clone())),
        None,
        move |ev| {
            let _ = tx_m.send(ev);
        },
        pause_m,
    );
    let recon2 = wait_for(&rx_m, |ev| match ev {
        TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Reconnecting,
        } if epoch == 2 => Some(epoch),
        _ => None,
    });
    assert_eq!(recon2, 2);
    handle_m.break_connection(1, "late break after failed epoch 2");
    let mono_epoch = wait_for(&rx_m, |ev| match ev {
        TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Error { reason },
        } if reason == "late break after failed epoch 2" => Some(epoch),
        _ => None,
    });
    assert!(mono_epoch >= 2, "epoch regressed from 2 to {mono_epoch}");
    assert_eq!(thread_m.join().unwrap(), "late break after failed epoch 2");
    srv_m.join().unwrap();

    // 2. Failing source() before first welcome emits retryable Error at epoch >= 1,
    // and Stop emits Closed at epoch >= 1 (visible to WireClient).
    let (tx_s, rx_s) = channel();
    let (h_s, t_s) = spawn_tunnel_with(
        Box::new(|| Err("local server not running".into())),
        None,
        move |ev| {
            let _ = tx_s.send(ev);
        },
        FAST,
    );
    let err_epoch = wait_for(&rx_s, |ev| match ev {
        TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Error { reason },
        } if reason == "local server not running" => Some(epoch),
        _ => None,
    });
    assert!(err_epoch >= 1);
    h_s.stop();
    let _ = t_s.join().unwrap();
    let closed_epoch = wait_for(&rx_s, |ev| match ev {
        TunnelEvent::Status {
            epoch,
            status:
                TunnelStatus::Closed {
                    will_reconnect: false,
                    ..
                },
        } => Some(epoch),
        _ => None,
    });
    assert!(closed_epoch >= 1);

    // 3. Pairing Store::save failure stops without emitting Connected.
    let pin = stub::pin();
    let (tls_port, tls_srv) = stub::tls_one(move |mut ws| {
        let _ = stub::pairing(&mut ws, "boot", &pin, "broken-disk");
        let _ = ws.read();
    });
    let link = stub::link(tls_port, "broken-disk", "boot");
    let failing_store = MemStore {
        fail_save: true,
        ..Default::default()
    };
    let (tx2, rx2) = channel();
    let (_h2, t2) = spawn_tunnel_pair_with(
        &link,
        Box::new(failing_store),
        move |ev| {
            let _ = tx2.send(ev);
        },
        FAST,
    )
    .unwrap();
    let err = t2.join().unwrap();
    assert!(err.contains("disk full"), "unexpected error: {err}");
    let events: Vec<_> = rx2.try_iter().collect();
    assert!(
        !events.iter().any(|e| matches!(
            e,
            TunnelEvent::Status {
                status: TunnelStatus::Connected { .. },
                ..
            }
        )),
        "must not emit Connected when Store::save fails"
    );
    tls_srv.join().unwrap();
}

#[test]
fn wire_breaks_pre_welcome_limit_binary_utf8_and_outbound_limit() {
    // 1. Pre-welcome frame > 64 KiB stops with a wire contract break and never reconnects.
    {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            let oversized = format!(r#"{{"type":"challenge","nonce":"{}"}}"#, "A".repeat(70_000));
            let _ = ws.send(Message::text(oversized));
            let _ = ws.read();
        });
        let server = Server::local("127.0.0.1".parse().unwrap(), port, "tok");
        let (_h, t) = spawn_tunnel_with(Box::new(move || Ok(server.clone())), None, |_| {}, FAST);
        assert_eq!(t.join().unwrap(), "the server broke the wire contract");
        srv.join().unwrap();
    }

    // 2. Valid text frame immediately before a binary frame delivers the text frame,
    // then stops with a wire contract break.
    {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            stub::welcome(&mut ws, "tok");
            ws.send(Message::text(r#"{"before":true}"#)).unwrap();
            ws.send(Message::Binary(vec![0xde, 0xad].into())).unwrap();
            let _ = ws.read();
        });
        let server = Server::local("127.0.0.1".parse().unwrap(), port, "tok");
        let (tx, rx) = channel();
        let (_h, t) = spawn_tunnel_with(
            Box::new(move || Ok(server.clone())),
            None,
            move |ev| {
                let _ = tx.send(ev);
            },
            FAST,
        );
        assert_eq!(t.join().unwrap(), "the server broke the wire contract");
        srv.join().unwrap();
        let events: Vec<_> = rx.try_iter().collect();
        assert!(events.iter().any(|e| matches!(
            e,
            TunnelEvent::Frames { frames, .. } if frames.iter().any(|f| f == r#"{"before":true}"#)
        )));
    }

    // 3. Invalid UTF-8 text frame stops with a wire contract break.
    {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            stub::welcome(&mut ws, "tok");
            // Raw unmasked server text frame containing invalid UTF-8 bytes 0xff, 0xfe.
            let _ = ws.get_mut().write_all(&[0x81, 0x02, 0xff, 0xfe]);
            let _ = ws.get_mut().flush();
            let _ = ws.read();
        });
        let server = Server::local("127.0.0.1".parse().unwrap(), port, "tok");
        let (_h, t) = spawn_tunnel_with(Box::new(move || Ok(server.clone())), None, |_| {}, FAST);
        assert_eq!(t.join().unwrap(), "the server broke the wire contract");
        srv.join().unwrap();
    }

    // 4. Outbound frame exceeding REQUEST_BYTES stops with an error without sending it.
    {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let srv = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            stub::welcome(&mut ws, "tok");
            let msg = ws.read();
            assert!(
                !matches!(msg, Ok(Message::Text(_))),
                "oversized outbound frame must not reach server"
            );
        });
        let server = Server::local("127.0.0.1".parse().unwrap(), port, "tok");
        let (tx, rx) = channel();
        let (h, t) = spawn_tunnel_with(
            Box::new(move || Ok(server.clone())),
            None,
            move |ev| {
                let _ = tx.send(ev);
            },
            FAST,
        );
        let epoch = wait_for(&rx, |ev| match ev {
            TunnelEvent::Status {
                epoch,
                status: TunnelStatus::Connected { .. },
            } => Some(epoch),
            _ => None,
        });
        h.send(epoch, vec!["x".repeat(REQUEST_BYTES + 1)]);
        assert_eq!(
            t.join().unwrap(),
            "outbound frame exceeds request byte limit"
        );
        srv.join().unwrap();
    }
}

#[test]
fn source_recovers_switches_port_and_token_and_stops_on_post_welcome_4401() {
    let l1 = TcpListener::bind("127.0.0.1:0").unwrap();
    let p1 = l1.local_addr().unwrap().port();
    let l2 = TcpListener::bind("127.0.0.1:0").unwrap();
    let p2 = l2.local_addr().unwrap().port();

    let srv = std::thread::spawn(move || {
        // First server (port 1, tok-1): welcomes then drops to simulate restart.
        let (s1, _) = l1.accept().unwrap();
        let mut ws1 = tungstenite::accept(s1).unwrap();
        stub::welcome(&mut ws1, "tok-1");
        let _ = ws1.close(None);
        drop(ws1);

        // Second server (port 2, tok-2): welcomes on new token, sends frame, then closes 4401.
        let (s2, _) = l2.accept().unwrap();
        let mut ws2 = tungstenite::accept(s2).unwrap();
        stub::welcome(&mut ws2, "tok-2");
        ws2.send(Message::text(r#"{"server":2}"#)).unwrap();
        ws2.send(Message::Close(Some(CloseFrame {
            code: CloseCode::Library(4401),
            reason: "revoked".into(),
        })))
        .unwrap();
        let _ = ws2.flush();
        let _ = ws2.read();
    });

    let calls = Arc::new(AtomicUsize::new(0));
    let calls_src = calls.clone();
    let (tx, rx) = channel();
    let (_h, t) = spawn_tunnel_with(
        Box::new(move || match calls_src.fetch_add(1, Ordering::SeqCst) {
            0 => Err("starting up".into()),
            1 => Ok(Server::local("127.0.0.1".parse().unwrap(), p1, "tok-1")),
            _ => Ok(Server::local("127.0.0.1".parse().unwrap(), p2, "tok-2")),
        }),
        None,
        move |ev| {
            let _ = tx.send(ev);
        },
        FAST,
    );

    let line = t.join().unwrap();
    srv.join().unwrap();
    assert_eq!(line, "the server refused the token");
    let events: Vec<_> = rx.try_iter().collect();
    assert!(events.iter().any(|e| matches!(
        e,
        TunnelEvent::Status {
            status: TunnelStatus::Error { reason },
            ..
        } if reason == "starting up"
    )));
    assert!(events.iter().any(|e| matches!(
        e,
        TunnelEvent::Frames { frames, .. } if frames.iter().any(|f| f == r#"{"server":2}"#)
    )));
}
