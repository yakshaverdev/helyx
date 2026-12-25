//! The deadlines of a connection with short waits, against a stub server on
//! the loopback: the silence after the welcome while sends stall, the
//! deadline of a batch of sends, slow upgrades/frames/pings during welcome,
//! the TCP connect wait, and prompt stopping during handshake or reconnect.

use helyx_client_net as net;
use net::Server;
use net::socket::{WAITS, Waits};
use net::stub::{self, challenge, next_text, welcome};
use net::tunnel::{
    TunnelCommand, TunnelEvent, TunnelHandle, TunnelStatus, run_tunnel_with, spawn_tunnel_with,
};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Arc;
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::mpsc::{Receiver, channel};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use tungstenite::{Message, WebSocket};

/// A margin for load in a bound of elapsed time: other worktrees run tests
/// on this machine.
const LOAD_MARGIN: Duration = Duration::from_secs(3);

/// The send buffer of the socket of the host: the OS can buffer a batch of
/// several MiB whole, and then no write waits on its peer, so a test whose
/// batch must outlast its deadline caps the buffer here. The batch is 3 MB,
/// far over it.
const SEND_BUFFER: usize = 16_384;

/// Runs the tunnel thread with `waits` against a welcoming stub, sends `frames`
/// at welcome, stops on reconnect, verifies the thread exits with `"stopped"`,
/// and returns `(elapsed_from_start, elapsed_from_frames)`.
#[track_caller]
fn after_welcome(
    waits: Waits,
    frames: Vec<String>,
    serve: impl FnOnce(&mut WebSocket<TcpStream>, Receiver<()>) + Send + 'static,
) -> (Duration, Duration) {
    let (stop, stopped) = channel();
    let (welcomed, at_welcome) = channel();
    let (server, stub) = stub::one(move |mut ws| {
        welcome(&mut ws, "tok-q4");
        welcomed.send(()).unwrap();
        serve(&mut ws, stopped);
    });
    let started = Instant::now();
    let (ev_tx, ev_rx) = channel();
    let (handle, thread) = spawn_tunnel_with(
        Box::new(stub::fixed(&server)),
        None,
        move |ev| {
            let _ = ev_tx.send(ev);
        },
        waits,
    );
    at_welcome.recv().unwrap();
    let epoch = loop {
        if let TunnelEvent::Status {
            epoch,
            status: TunnelStatus::Connected { .. },
        } = ev_rx.recv_timeout(Duration::from_secs(5)).unwrap()
        {
            break epoch;
        }
    };
    let sent = Instant::now();
    if !frames.is_empty() {
        handle.send(epoch, frames);
    }
    // Wait until the socket drops and the tunnel enters Reconnecting, then stop.
    loop {
        if matches!(
            ev_rx.recv_timeout(Duration::from_secs(15)).unwrap(),
            TunnelEvent::Status {
                status: TunnelStatus::Reconnecting,
                ..
            }
        ) {
            break;
        }
    }
    let elapsed = started.elapsed();
    let from_frames = sent.elapsed();
    handle.stop();
    let line = thread.join().unwrap();
    let _ = stop.send(());
    stub.join().unwrap();
    assert_eq!(line, "stopped");
    (elapsed, from_frames)
}

#[track_caller]
fn spawn_client(server: Server, waits: Waits) -> (TunnelHandle, JoinHandle<String>) {
    spawn_tunnel_with(Box::new(stub::fixed(&server)), None, |_| {}, waits)
}

fn keep_alive_pings(ws: &mut WebSocket<TcpStream>, count: usize) {
    for _ in 0..count {
        if ws.send(Message::Ping(vec![].into())).is_err() {
            break;
        }
        std::thread::sleep(Duration::from_millis(50));
    }
}

#[track_caller]
fn assert_stops_within_1s(label: &str, thread: JoinHandle<String>) {
    let started = Instant::now();
    let _line = thread.join().unwrap();
    let elapsed = started.elapsed();
    assert!(
        elapsed < Duration::from_secs(1),
        "{label}: network thread hung ({elapsed:?})"
    );
}

/// The silence counts from the last frame read, whatever the sends: a batch
/// that stalls on a server that reads nothing ends at the silence, not at
/// the longer send wait.
#[test]
fn the_silence_holds_while_sends_stall() {
    let waits = Waits {
        silence: Duration::from_millis(1_000),
        send: Duration::from_secs(20),
        pause: Duration::ZERO,
        poll: Duration::from_millis(50),
        send_buffer: Some(SEND_BUFFER),
        ..WAITS
    };
    let frames = (0..8)
        .map(|n| format!(r#"{{"n":{n},"pad":"{}"}}"#, "x".repeat(3_000_000)))
        .collect();
    let (elapsed, _) = after_welcome(waits, frames, |_, stopped| {
        let _ = stopped.recv();
    });
    assert!(elapsed >= waits.silence, "silence lower bound: {elapsed:?}");
    assert!(elapsed < waits.send, "silence upper bound: {elapsed:?}");
}

/// The deadline of a batch of sends: a batch that a slow reader takes
/// longer than it ends at it, though each write goes on; a batch that ends
/// clears it, and the connection lives on to the silence.
#[test]
fn a_batch_of_sends_has_a_deadline_of_its_own() {
    for slow in [true, false] {
        let waits = Waits {
            silence: Duration::from_millis(if slow { 8_000 } else { 2_000 }),
            send: Duration::from_millis(500),
            pause: Duration::ZERO,
            poll: Duration::from_millis(50),
            send_buffer: Some(SEND_BUFFER),
            ..WAITS
        };
        let frame = if slow {
            format!(r#"{{"pad":"{}"}}"#, "x".repeat(3_000_000))
        } else {
            r#"{"pad":"s1"}"#.into()
        };
        let (_, elapsed) = after_welcome(waits, vec![frame], move |ws, stopped| {
            if !slow {
                let _got = next_text(ws);
                let _ = stopped.recv();
                return;
            }
            // 16 KiB each 20 ms: each write of the app goes on, the batch of 3 MB takes seconds.
            let stream = ws.get_mut();
            let mut buf = vec![0; 16_384];
            while stopped.try_recv().is_err() {
                if matches!(stream.read(&mut buf), Ok(0) | Err(_)) {
                    let _ = stopped.recv();
                    return;
                }
                std::thread::sleep(Duration::from_millis(20));
            }
        });
        if slow {
            assert!(elapsed >= waits.send, "slow={slow}: {elapsed:?}");
            assert!(
                elapsed < waits.send + LOAD_MARGIN,
                "slow={slow}: {elapsed:?}"
            );
        } else {
            assert!(
                elapsed >= waits.silence - Duration::from_millis(200),
                "slow={slow}: {elapsed:?}"
            );
        }
    }
}

/// Inbound bytes arriving after `welcome` extend the silence deadline so a slow
/// multi-second frame completes instead of timing out mid-transfer.
#[test]
fn inbound_read_progress_extends_post_welcome_silence() {
    let waits = Waits {
        silence: Duration::from_millis(700),
        pause: Duration::ZERO,
        poll: Duration::from_millis(50),
        ..WAITS
    };
    let (_, elapsed) = after_welcome(waits, vec![], move |ws, stopped| {
        // Trickle a valid text frame over ~1.2 s (longer than the 700 ms silence),
        // then stay silent so silence ends it after ~1.9 s.
        let body = format!(
            r#"{{"type":"res","id":"0","ok":false,"error":{{"code":"unknown_op","text":"{}"}}}}"#,
            "a".repeat(45)
        );
        let len = body.len() as u8;
        let mut raw = Vec::with_capacity(2 + body.len());
        raw.push(0x81);
        raw.push(len);
        raw.extend_from_slice(body.as_bytes());
        let stream = ws.get_mut();
        for chunk in raw.chunks(10) {
            if stream.write_all(chunk).is_err() || stopped.try_recv().is_ok() {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        let _ = stopped.recv();
    });
    assert!(
        elapsed >= Duration::from_millis(1_500),
        "slow frame should outlive 700 ms silence and then wait for silence: {elapsed:?}"
    );
}

/// Pings, a slow upgrade, or a slow trickling frame during the handshake
/// cannot extend the fixed `welcome` deadline.
#[test]
fn pings_slow_upgrade_and_slow_frame_do_not_hold_welcome_open() {
    let waits = Waits {
        welcome: Duration::from_millis(500),
        poll: Duration::from_millis(50),
        pause: Duration::ZERO,
        ..WAITS
    };

    // 1. Pings before welcome.
    let (server, stub) = stub::one(move |mut ws| {
        challenge(&mut ws);
        let until = Instant::now() + waits.welcome + Duration::from_secs(1);
        while Instant::now() < until {
            if ws.send(Message::Ping(vec![].into())).is_err() {
                return;
            }
            std::thread::sleep(Duration::from_millis(40));
        }
    });
    let started = Instant::now();
    let (_tx, rx) = channel::<TunnelCommand>();
    let line = run_tunnel_with(&stub::fixed(&server), None, &rx, &|_| {}, waits);
    stub.join().unwrap();
    assert_eq!(line, "no welcome within 500 ms");
    assert!(started.elapsed() >= waits.welcome);

    // 2. Slow HTTP upgrade.
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let stub = std::thread::spawn(move || {
        let (mut stream, _) = listener.accept().unwrap();
        let mut buf = [0u8; 1024];
        let _ = stream.read(&mut buf);
        for byte in b"HTTP/1.1 101 Switching Protocols\r\nX-Slow: aaaaaaaaaaaaaaaaaaaaaaaa" {
            if stream.write_all(std::slice::from_ref(byte)).is_err() {
                return;
            }
            std::thread::sleep(Duration::from_millis(100));
        }
    });
    let (_tx, rx) = channel::<TunnelCommand>();
    let line = run_tunnel_with(&stub::fixed(&stub::local(port)), None, &rx, &|_| {}, waits);
    stub.join().unwrap();
    assert!(line.ends_with("the upgrade took over 500 ms"), "{line}");

    // 3. Trickling frame before welcome.
    let (server, stub) = stub::one(move |mut ws| {
        challenge(&mut ws);
        let _hello = next_text(&mut ws);
        let stream = ws.get_mut();
        if stream.write_all(&[0x81, 0x7e, 0x03, 0xe8]).is_err() {
            return;
        }
        for _ in 0..40 {
            if stream.write_all(b"a").is_err() {
                return;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    });
    let (_tx, rx) = channel::<TunnelCommand>();
    let line = run_tunnel_with(&stub::fixed(&server), None, &rx, &|_| {}, waits);
    stub.join().unwrap();
    assert_eq!(line, "no welcome within 500 ms");
}

/// The TCP connect ends at its wait: a listener whose backlog is full takes
/// no connection.
#[test]
fn the_tcp_connect_ends_at_its_wait() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let address = listener.local_addr().unwrap();
    let mut held = vec![];
    let full = (0..1_000).any(|_| {
        match TcpStream::connect_timeout(&address, Duration::from_millis(300)) {
            Ok(stream) => {
                held.push(stream);
                false
            }
            Err(_) => true,
        }
    });
    assert!(full, "the backlog never filled");
    let waits = Waits {
        connect: Duration::from_millis(500),
        ..WAITS
    };
    let (_commands, receive) = channel::<TunnelCommand>();
    let started = Instant::now();
    let line = run_tunnel_with(
        &stub::fixed(&stub::local(address.port())),
        None,
        &receive,
        &|_| {},
        waits,
    );
    let elapsed = started.elapsed();
    assert!(line.starts_with("could not connect"), "{line}");
    assert!(elapsed >= waits.connect, "connect lower bound: {elapsed:?}");
    assert!(
        elapsed < waits.connect + LOAD_MARGIN,
        "connect upper bound: {elapsed:?}"
    );
    drop(listener);
}

/// Stopping the network thread during handshake or during reconnect pause
/// (including a `BecameActive` wake-up race against a healthy peer or a failing
/// server source) stops the thread promptly instead of hanging or reconnecting.
#[test]
fn stopping_during_handshake_or_reconnect_stops_promptly() {
    // 1. `stop()` during handshake (before `welcome`).
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let (accepted_tx, accepted_rx) = channel();
    let (dropped_tx, dropped_rx) = channel();
    let peer = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut ws = tungstenite::accept(stream).unwrap();
        let _ = accepted_tx.send(());
        let _ = dropped_rx.recv_timeout(Duration::from_secs(2));
        let _ = ws.send(Message::Text(r#"{"type":"welcome","protocol":1}"#.into()));
        keep_alive_pings(&mut ws, 20);
    });
    let (handle, thread) = spawn_client(
        stub::local(port),
        Waits {
            welcome: Duration::from_secs(5),
            silence: Duration::from_secs(5),
            poll: Duration::from_millis(50),
            ..WAITS
        },
    );
    accepted_rx.recv_timeout(Duration::from_secs(2)).unwrap();
    handle.stop();
    let _ = dropped_tx.send(());
    assert_stops_within_1s("handshake", thread);
    let _ = peer.join();

    // 2. `stop()` during reconnect pause, with and without a racing `BecameActive` wake-up.
    for wake_first in [false, true] {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let (closed_tx, closed_rx) = channel();
        let (reconnected_tx, reconnected_rx) = channel();
        let accepted = Arc::new(AtomicUsize::new(0));
        let accepted_srv = accepted.clone();
        let peer = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            accepted_srv.fetch_add(1, Ordering::SeqCst);
            let mut ws = tungstenite::accept(stream).unwrap();
            welcome(&mut ws, "tok-q4");
            drop(ws);
            let _ = closed_tx.send(());
            listener.set_nonblocking(true).unwrap();
            for _ in 0..80 {
                if let Ok((stream, _)) = listener.accept() {
                    accepted_srv.fetch_add(1, Ordering::SeqCst);
                    if let Ok(mut ws) = tungstenite::accept(stream) {
                        welcome(&mut ws, "tok-q4");
                        let _ = reconnected_tx.send(());
                        keep_alive_pings(&mut ws, 40);
                    }
                    break;
                }
                std::thread::sleep(Duration::from_millis(25));
            }
        });
        let (handle, thread) = spawn_client(
            stub::local(port),
            Waits {
                pause: Duration::from_secs(5),
                silence: Duration::from_secs(5),
                poll: Duration::from_millis(50),
                ..WAITS
            },
        );
        closed_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        std::thread::sleep(Duration::from_millis(100));
        if wake_first {
            handle.became_active();
            reconnected_rx
                .recv_timeout(Duration::from_secs(2))
                .expect("BecameActive should reconnect immediately");
        }
        handle.stop();
        assert_stops_within_1s(&format!("reconnect wake_first={wake_first}"), thread);
        let _ = peer.join();
        assert_eq!(
            accepted.load(Ordering::SeqCst),
            if wake_first { 2 } else { 1 },
            "unexpected accepted connection count for wake_first={wake_first}"
        );
    }

    // 3. Stopping while the server source fails ends the pause immediately without waiting.
    let down = "no server runs for the data folder";
    let (ev_tx, ev_rx) = channel();
    let (handle, thread) = spawn_tunnel_with(
        Box::new(move || Err(down.into())),
        None,
        move |ev| {
            let _ = ev_tx.send(ev);
        },
        Waits {
            pause: Duration::from_secs(6),
            ..WAITS
        },
    );
    loop {
        if matches!(
            ev_rx.recv_timeout(Duration::from_secs(2)).unwrap(),
            TunnelEvent::Status {
                status: TunnelStatus::Error { .. },
                ..
            }
        ) {
            break;
        }
    }
    handle.stop();
    assert_stops_within_1s("source fail", thread);
}
