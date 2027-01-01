//! The fallback routes of a server: a connection that does not open at the
//! address of the server tries each fallback in turn before the pause, a
//! wake-up starts again at the first route, and a pairing saves the address
//! of the server, not the route that reached it.

use helyx_client_core::key::Key;
use helyx_client_net as net;
use net::Server;
use net::socket::{WAITS, Waits};
use net::state::{State, Store};
use net::tunnel::{TunnelCommand, TunnelEvent, TunnelStatus, run_tunnel_with, spawn_tunnel_with};
use std::net::TcpListener;
use std::sync::Mutex;
use std::sync::mpsc::channel;
use std::time::Duration;
use tungstenite::accept;

/// A port of the loopback where nothing listens.
fn dead_port() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.local_addr().unwrap().port()
}

fn fast() -> Waits {
    Waits {
        pause: Duration::from_millis(10),
        poll: Duration::from_millis(20),
        ..WAITS
    }
}

#[test]
fn the_routes_are_the_address_then_each_fallback_once() {
    let server = Server::local("::1".parse().unwrap(), 4000, "tok").with_fallbacks([
        ("100.64.0.1".to_owned(), 4000),
        ("::1".to_owned(), 4000),
        ("box.tail.ts.net".to_owned(), 4001),
        ("100.64.0.1".to_owned(), 4000),
    ]);
    assert_eq!(
        server.routes(),
        [
            ("::1".to_owned(), 4000),
            ("100.64.0.1".to_owned(), 4000),
            ("box.tail.ts.net".to_owned(), 4001),
        ]
    );
    assert_eq!(server.url(), "ws://[::1]:4000");
    assert_eq!(
        server.url_at("box.tail.ts.net", 4001),
        "ws://box.tail.ts.net:4001"
    );
    let paired = Server::paired(net::stub::state(4000, "phone", Key::generate()));
    assert_eq!(paired.url_at("fd7a::1", 9), "wss://[fd7a::1]:9");
}

#[test]
fn a_dead_address_falls_back_to_the_next_route_and_a_wake_up_starts_again() {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    let port = listener.local_addr().unwrap().port();
    let server = net::stub::local(dead_port()).with_fallbacks([("127.0.0.1".to_owned(), port)]);
    let (tx, rx) = channel();
    let (handle, thread) = spawn_tunnel_with(
        Box::new(net::stub::fixed(&server)),
        None,
        move |ev| {
            let _ = tx.send(ev);
        },
        fast(),
    );

    let mut ws = accept(listener.accept().unwrap().0).unwrap();
    net::stub::welcome(&mut ws, "tok-q4");
    loop {
        if matches!(
            rx.recv_timeout(Duration::from_secs(5)).unwrap(),
            TunnelEvent::Status {
                epoch: 1,
                status: TunnelStatus::Connected { .. },
            }
        ) {
            break;
        }
    }

    // A wake-up drops the socket; the next connection tries the dead
    // address again, then reaches the fallback.
    handle.became_active();
    let mut ws = accept(listener.accept().unwrap().0).unwrap();
    net::stub::welcome(&mut ws, "tok-q4");
    loop {
        if matches!(
            rx.recv_timeout(Duration::from_secs(5)).unwrap(),
            TunnelEvent::Status {
                epoch: 2,
                status: TunnelStatus::Connected { .. },
            }
        ) {
            break;
        }
    }

    handle.stop();
    drop(ws);
    let _ = thread.join().unwrap();
}

#[test]
fn when_no_route_opens_the_line_names_each_one() {
    let (first, second) = (dead_port(), dead_port());
    let server = net::stub::local(first).with_fallbacks([("127.0.0.1".to_owned(), second)]);
    let (_commands, receive) = channel::<TunnelCommand>();
    let line = run_tunnel_with(&net::stub::fixed(&server), None, &receive, &|_| {}, fast());
    let (a, b) = line.split_once("; ").expect(&line);
    assert!(
        a.starts_with(&format!("could not connect to ws://127.0.0.1:{first}: ")),
        "{a}"
    );
    assert!(
        b.starts_with(&format!("could not connect to ws://127.0.0.1:{second}: ")),
        "{b}"
    );
}

/// A store that keeps the state in memory.
#[derive(Default)]
struct Memory(Mutex<Option<State>>);

impl Store for Memory {
    fn save(&self, state: &State, _replace: bool) -> Result<(), String> {
        *self.0.lock().unwrap() = Some(state.clone());
        Ok(())
    }

    fn load(&self, _name: &str) -> Result<Option<State>, String> {
        Ok(self.0.lock().unwrap().clone())
    }
}

#[test]
fn a_pairing_over_a_fallback_saves_the_address_of_the_server() {
    let (token, name, pin) = ("boot-r", "phone", net::stub::pin());
    let stub_pin = pin.clone();
    let (port, stub) = net::stub::tls_one(move |mut ws| {
        net::stub::pairing(&mut ws, token, &stub_pin, name);
        let _ = ws.read();
    });
    let dead = dead_port();
    let link = net::stub::link(dead, name, token);
    let server =
        Server::pairing(&link, Key::generate()).with_fallbacks([("localhost".to_owned(), port)]);
    let store = Memory::default();
    let (commands, receive) = channel::<TunnelCommand>();
    let (server, store_ref) = (&server, &store);
    std::thread::scope(|scope| {
        let thread = scope.spawn(move || {
            run_tunnel_with(
                &net::stub::fixed(server),
                Some(store_ref),
                &receive,
                &|ev| {
                    if matches!(
                        ev,
                        TunnelEvent::Status {
                            status: TunnelStatus::Connected { .. },
                            ..
                        }
                    ) {
                        let _ = commands.send(TunnelCommand::Stop);
                    }
                },
                fast(),
            )
        });
        stub.join().unwrap();
        let _ = thread.join().unwrap();
    });
    let state = store.0.lock().unwrap().clone().expect("the saved state");
    assert_eq!((state.host.as_str(), state.port), ("127.0.0.1", dead));
    assert_eq!(state.routes, vec![("localhost".to_owned(), port)]);
    assert_eq!(state.pin, pin);
}
