//! The deadlines of a connection with short waits, against a stub server on
//! the loopback: the silence after the welcome while sends stall, the
//! deadline of a batch of sends, and the TCP connect.

use net::stub;

use helyx_client_net as net;
use net::socket::{WAITS, Waits};
use net::{Command, Shared};
use std::net::{TcpListener, TcpStream};
use std::sync::mpsc::{Receiver, channel};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};
use stub::{next_text, welcome};
use tungstenite::WebSocket;

/// A margin for load in a bound of elapsed time: other worktrees run tests
/// on this machine.
const LOAD_MARGIN: Duration = Duration::from_secs(3);

/// The send buffer of the socket of the host: the OS can buffer a batch of
/// several MiB whole, and then no write waits on its peer, so a test whose
/// batch must outlast its deadline caps the buffer here. The batch is 3 MB,
/// far over it.
const SEND_BUFFER: usize = 16_384;

/// Runs the network thread with `waits` against a stub that welcomes it and
/// takes the first request of the welcome, then runs `serve`, whose receiver
/// gets a message once the thread has ended. Sends `commands` at the welcome,
/// checks that the thread ends at the refused reconnect, and gives its time
/// from its start and from the commands.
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
    let (send, receive) = channel();
    let thread = std::thread::spawn(move || {
        let started = Instant::now();
        let shared = Mutex::new(Shared::new());
        let line = net::run_with(
            &stub::fixed(&server),
            None,
            &shared,
            &receive,
            &|| {},
            waits,
        );
        (line, started.elapsed())
    });
    at_welcome.recv().unwrap();
    let sent = Instant::now();
    for command in commands {
        send.send(command).unwrap();
    }
    // The window is gone: the thread ends at the end of the connection.
    drop(send);
    let (line, elapsed) = thread.join().unwrap();
    let from_commands = sent.elapsed();
    stop.send(()).unwrap();
    stub.join().unwrap();
    assert_eq!(line, "reconnecting");
    (elapsed, from_commands)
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
    // Frames of several MiB, which the socket cannot take.
    let commands = (0..8)
        .map(|n| Command::Follow(format!("{n}{}", "x".repeat(3_000_000))))
        .collect();
    // Reads nothing more, sends nothing more.
    let (elapsed, _) = after_welcome(waits, commands, |_, stopped| {
        let _ = stopped.recv();
    });
    // Ends at the silence after the welcome, not at the send wait. A loaded
    // machine passes any margin near the silence, so the bound is the send
    // wait, which the wrong rule would reach.
    assert!(elapsed >= waits.silence, "{elapsed:?}");
    assert!(elapsed < waits.send, "{elapsed:?}");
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
            // The slow reader takes 3 MB in seconds, and the buffer keeps
            // the whole batch from the socket, so no write returns at once.
            send_buffer: Some(SEND_BUFFER),
            ..WAITS
        };
        let session = if slow {
            "x".repeat(3_000_000)
        } else {
            "s1".into()
        };
        let commands = vec![Command::Follow(session)];
        let (_, elapsed) = after_welcome(waits, commands, move |ws, stopped| {
            if !slow {
                let _subscribe = next_text(ws);
                let _ = stopped.recv();
                return;
            }
            // 16 KiB each 20 ms: each write of the app goes on, the batch
            // of 3 MB takes seconds.
            use std::io::Read;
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
            assert!(elapsed >= waits.send, "{elapsed:?}");
            // Far below the silence of 8 s, which ends it with no send
            // deadline.
            assert!(elapsed < waits.send + LOAD_MARGIN, "{elapsed:?}");
        } else {
            // Not at the send wait: at the silence after the welcome.
            assert!(
                elapsed >= waits.silence - Duration::from_millis(200),
                "{elapsed:?}"
            );
        }
    }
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
    assert!(line.starts_with("could not connect"), "{line}");
    assert!(started.elapsed() >= waits.connect);
    assert!(started.elapsed() < waits.connect + LOAD_MARGIN);
    drop(listener);
}

/// Dropping the command sender while waiting for `welcome` (even right after
/// sending `BecameActive`, as `Network::switch` does) stops the network thread
/// promptly instead of hanging forever after `welcome` arrives.
#[test]
fn dropping_commands_during_handshake_stops_the_thread() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = stub::local(port);
    let shared = Arc::new(Mutex::new(Shared::new()));
    let (commands, receive) = channel();
    let (accepted_tx, accepted_rx) = channel();
    let (dropped_tx, dropped_rx) = channel();

    let peer = std::thread::spawn(move || {
        let (stream, _) = listener.accept().unwrap();
        let mut ws = tungstenite::accept(stream).unwrap();
        let _ = accepted_tx.send(());
        // Wait until the host drops `commands` during the handshake, then finish
        // the handshake and send keep-alive pings to prove the thread did not hang.
        let _ = dropped_rx.recv_timeout(Duration::from_secs(2));
        let _ = ws.send(tungstenite::Message::Text(
            r#"{"type":"welcome","protocol":17}"#.into(),
        ));
        for _ in 0..20 {
            if ws.send(tungstenite::Message::Ping(vec![].into())).is_err() {
                break;
            }
            std::thread::sleep(Duration::from_millis(50));
        }
    });

    let thread_shared = shared.clone();
    let waits = Waits {
        welcome: Duration::from_secs(5),
        silence: Duration::from_secs(5),
        poll: Duration::from_millis(50),
        ..WAITS
    };
    let thread = std::thread::spawn(move || {
        net::run_with(
            &stub::fixed(&server),
            None,
            &thread_shared,
            &receive,
            &|| {},
            waits,
        )
    });

    accepted_rx.recv_timeout(Duration::from_secs(2)).unwrap();
    // Simulate `Network::switch`: send `Stop` before `welcome` (even before dropping `commands`).
    net::stop(&commands);
    let _ = dropped_tx.send(());

    let started = Instant::now();
    let _line = thread.join().unwrap();
    drop(commands);
    assert!(
        started.elapsed() < Duration::from_secs(1),
        "network thread hung during handshake disconnect: {:?}",
        started.elapsed()
    );
    let _ = peer.join();
}

/// Stopping the network thread during the reconnect pause — even when a
/// `BecameActive` wake-up races with `stop()` and a healthy peer accepts a
/// reconnect — stops the thread promptly instead of hanging forever.
#[test]
fn stopping_during_reconnect_pause_or_active_race_stops_the_thread() {
    for wake_first in [false, true] {
        let listener = TcpListener::bind("127.0.0.1:0").unwrap();
        let port = listener.local_addr().unwrap().port();
        let server = stub::local(port);
        let shared = Arc::new(Mutex::new(Shared::new()));
        let (commands, receive) = channel();
        let (closed_tx, closed_rx) = channel();
        let (reconnected_tx, reconnected_rx) = channel();

        let peer = std::thread::spawn(move || {
            // First connection: complete welcome, then drop socket so client enters reconnect pause.
            let (stream, _) = listener.accept().unwrap();
            let mut ws = tungstenite::accept(stream).unwrap();
            welcome(&mut ws, "tok-q4");
            drop(ws);
            let _ = closed_tx.send(());
            // Keep listener open so a reconnect race gets a healthy peer that keeps the socket alive.
            listener.set_nonblocking(true).unwrap();
            for _ in 0..80 {
                if let Ok((stream, _)) = listener.accept() {
                    if let Ok(mut ws) = tungstenite::accept(stream) {
                        welcome(&mut ws, "tok-q4");
                        let _ = reconnected_tx.send(());
                        for _ in 0..40 {
                            if ws.send(tungstenite::Message::Ping(vec![].into())).is_err() {
                                break;
                            }
                            std::thread::sleep(Duration::from_millis(50));
                        }
                    }
                    break;
                }
                std::thread::sleep(Duration::from_millis(25));
            }
        });

        let thread_shared = shared.clone();
        let waits = Waits {
            pause: Duration::from_secs(5),
            silence: Duration::from_secs(5),
            poll: Duration::from_millis(50),
            ..WAITS
        };
        let thread = std::thread::spawn(move || {
            net::run_with(
                &stub::fixed(&server),
                None,
                &thread_shared,
                &receive,
                &|| {},
                waits,
            )
        });

        closed_rx.recv_timeout(Duration::from_secs(2)).unwrap();
        // Let the client enter `recv_timeout(waits.pause)`.
        std::thread::sleep(Duration::from_millis(100));
        if wake_first {
            // Simulate a wake-up processed right before switch/stop, even letting
            // the new connection complete its handshake with a healthy peer.
            let _ = commands.send(Command::BecameActive);
            let _ = reconnected_rx.recv_timeout(Duration::from_secs(1));
        }
        net::stop(&commands);
        drop(commands);

        let started = Instant::now();
        let _line = thread.join().unwrap();
        assert!(
            started.elapsed() < Duration::from_secs(1),
            "network thread hung (wake_first={wake_first}): {:?}",
            started.elapsed()
        );
        let _ = peer.join();
    }
}
