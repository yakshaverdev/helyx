//! The watchdog thread of a connection ends within its poll of the end of
//! the connection. Its own test binary: the count of live watchdogs is
//! global.

use helyx_client_net as net;
use net::socket::{WAITS, Waits, live_watchdogs};
use net::stub;
use std::sync::mpsc::channel;
use std::time::{Duration, Instant};

/// A margin for load: other worktrees run tests on this machine.
const LOAD_MARGIN: Duration = Duration::from_secs(2);

#[test]
fn the_watchdog_ends_with_its_connection() {
    let (server, stub) = stub::one(|mut ws| {
        stub::welcome(&mut ws, "tok-q4");
        let _ = ws.close(None);
        let _ = ws.flush();
    });
    let waits = Waits {
        pause: Duration::ZERO,
        poll: Duration::from_millis(100),
        ..WAITS
    };
    let (tx, rx) = channel::<net::TunnelCommand>();
    net::run_tunnel_with(
        &stub::fixed(&server),
        None,
        &rx,
        &|ev| {
            if matches!(
                ev,
                net::TunnelEvent::Status {
                    status: net::TunnelStatus::Reconnecting,
                    ..
                }
            ) {
                let _ = tx.send(net::TunnelCommand::Stop);
            }
        },
        waits,
    );
    let ended = Instant::now();
    stub.join().unwrap();
    while live_watchdogs() > 0 {
        assert!(
            ended.elapsed() < waits.poll + LOAD_MARGIN,
            "a tunnel watchdog outlived its connection"
        );
        std::thread::sleep(Duration::from_millis(10));
    }
}
