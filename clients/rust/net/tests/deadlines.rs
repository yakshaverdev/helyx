//! The deadlines of a connection with short waits, against a stub server on
//! the loopback: the silence after the welcome while sends stall, the
//! deadline of a batch of sends, and the TCP connect.

use helyx_client_net as net;
use net::socket::{WAITS, Waits};
use net::stub::{self, next_text, welcome};
use net::{Command, Server, Shared};
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use std::sync::Mutex;
use std::sync::mpsc::{Receiver, Sender, channel};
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

/// Runs the network thread with `waits` against a welcoming stub, sends `commands`
/// at welcome, verifies the thread exits with `"reconnecting"`, and returns
/// `(elapsed_from_start, elapsed_from_commands)`.
#[track_caller]
fn after_welcome(
    waits: Waits,
    commands: Vec<Command>,
    serve: impl FnOnce(&mut WebSocket<TcpStream>, Receiver<()>) + Send + 'static,
) -> (Duration, Duration) {
    let (stop, stopped) = channel();
    let (welcomed, at_welcome) = channel();
    let (server, stub) = stub::one(move |mut ws| {
        welcome(&mut ws, "tok-q4");
        let _live = next_text(&mut ws);
        welcomed.send(()).unwrap();
        serve(&mut ws, stopped);
    });
    let started = Instant::now();
    let (send, thread) = spawn_client(server, waits);
    at_welcome.recv().unwrap();
    let sent = Instant::now();
    for command in commands {
        send.send(command).unwrap();
    }
    drop(send);
    let line = thread.join().unwrap();
    let elapsed = started.elapsed();
    let from_commands = sent.elapsed();
    stop.send(()).unwrap();
    stub.join().unwrap();
    assert_eq!(line, "reconnecting");
    (elapsed, from_commands)
}

#[track_caller]
fn spawn_client(server: Server, waits: Waits) -> (Sender<Command>, JoinHandle<String>) {
    let (commands, receive) = channel();
    let thread = std::thread::spawn(move || {
        let shared = Mutex::new(Shared::new());
        net::run_with(
            &stub::fixed(&server),
            None,
            &shared,
            &receive,
            &|| {},
            waits,
        )
    });
    (commands, thread)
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
    let commands = (0..8)
        .map(|n| Command::Follow(format!("{n}{}", "x".repeat(3_000_000))))
        .collect();
    let (elapsed, _) = after_welcome(waits, commands, |_, stopped| {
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
        let session = if slow {
            "x".repeat(3_000_000)
        } else {
            "s1".into()
        };
        let (_, elapsed) =
            after_welcome(waits, vec![Command::Follow(session)], move |ws, stopped| {
                if !slow {
                    let _subscribe = next_text(ws);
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
        // Read `records.subscribe` (id "0") and trickle a valid error reply over ~1.2 s
        // (longer than the 700 ms silence), then stay silent so silence ends it after ~1.9 s.
        let _req = next_text(ws);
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
    let shared = Mutex::new(Shared::new());
    let (_commands, receive) = channel();
    let started = Instant::now();
    let line = net::run_with(
        &stub::fixed(&stub::local(address.port())),
        None,
        &shared,
        &receive,
        &|| {},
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
/// (including a `BecameActive` wake-up race against a healthy peer) stops
/// the thread promptly instead of hanging.
#[test]
fn stopping_during_handshake_or_reconnect_stops_promptly() {
    // 1. `stop()` during handshake (before `welcome` and even before dropping `commands`).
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
    let (commands, thread) = spawn_client(
        stub::local(port),
        Waits {
            welcome: Duration::from_secs(5),
            silence: Duration::from_secs(5),
            poll: Duration::from_millis(50),
            ..WAITS
        },
    );
    accepted_rx.recv_timeout(Duration::from_secs(2)).unwrap();
    net::stop(&commands);
    let _ = dropped_tx.send(());
    assert_stops_within_1s("handshake", thread);
    drop(commands);
    let _ = peer.join();

    // 2. `stop()` during reconnect pause, with and without a racing `BecameActive` wake-up.
    for wake_first in [false, true] {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let (closed_tx, closed_rx) = channel();
        let (reconnected_tx, reconnected_rx) = channel();
        let peer = std::thread::spawn(move || {
            let (stream, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            welcome(&mut ws, "tok-q4");
            drop(ws);
            let _ = closed_tx.send(());
            listener.set_nonblocking(true).unwrap();
            for _ in 0..80 {
                if let Ok((stream, _)) = listener.accept() {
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
        let (commands, thread) = spawn_client(
            stub::local(port),
            Waits {
                pause: Duration::from_secs(5),
                silence: Duration::from_secs(5),
                poll: Duration::from_millis(50),
                ..WAITS
            },
        );
        closed_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        // Let the client enter `recv_timeout(waits.pause)`.
        std::thread::sleep(Duration::from_millis(100));
        if wake_first {
            let _ = commands.send(Command::BecameActive);
            let _ = reconnected_rx.recv_timeout(Duration::from_secs(1));
        }
        net::stop(&commands);
        drop(commands);
        assert_stops_within_1s(&format!("reconnect wake_first={wake_first}"), thread);
        let _ = peer.join();
    }
}
