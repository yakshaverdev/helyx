//! The thin Rust transport tunnel against a live Elixir server, not a stub:
//! custom ops of a real `Helyx.Transport.WebSocket.Extension` under a real Hub.
//! The Elixir test
//! `plugins/bundled/test/helyx/transport/web_socket_cross_stack_test.exs`
//! starts the server and runs these tests with `HELYX_LIVE_PORT` and
//! `HELYX_LIVE_TOKEN`, so they are ignored in a plain `cargo test`.

use helyx_client_core::json::{Json, decode};
use helyx_client_net::Server;
use helyx_client_net::tunnel::{TunnelEvent, TunnelHandle, TunnelStatus, spawn_tunnel};
use std::sync::mpsc::{Receiver, RecvTimeoutError, channel};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

const WAIT: Duration = Duration::from_secs(60);

fn server(token: &str) -> Server {
    let port = std::env::var("HELYX_LIVE_PORT")
        .expect("HELYX_LIVE_PORT: the Elixir cross-stack test runs this test")
        .parse()
        .unwrap();
    Server::local("127.0.0.1".parse().unwrap(), port, token)
}

fn token() -> String {
    std::env::var("HELYX_LIVE_TOKEN").expect("HELYX_LIVE_TOKEN")
}

struct LiveTunnel {
    handle: TunnelHandle,
    events: Receiver<TunnelEvent>,
    epoch: u64,
    extensions: Vec<String>,
    thread: Option<JoinHandle<String>>,
}

impl Drop for LiveTunnel {
    fn drop(&mut self) {
        self.handle.stop();
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

impl LiveTunnel {
    fn connect() -> Self {
        let srv = server(&token());
        let (tx, events) = channel();
        let (handle, thread) =
            spawn_tunnel(Box::new(move || Ok(srv.clone())), None, move |event| {
                let _ = tx.send(event);
            });
        let deadline = Instant::now() + WAIT;
        loop {
            assert!(Instant::now() < deadline, "timed out waiting for Connected");
            match events.recv_timeout(Duration::from_millis(100)) {
                Ok(TunnelEvent::Status {
                    epoch,
                    status: TunnelStatus::Connected { extensions, .. },
                }) => {
                    return Self {
                        handle,
                        events,
                        epoch,
                        extensions,
                        thread: Some(thread),
                    };
                }
                Ok(TunnelEvent::Status {
                    status: TunnelStatus::Error { reason },
                    ..
                }) => panic!("live tunnel failed before connected: {reason}"),
                Ok(_) | Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => panic!("tunnel exited before connected"),
            }
        }
    }

    fn call(&self, id: u64, op: &str, params: &str) -> Result<Json, (String, String)> {
        let req = format!(r#"{{"type":"req","id":"{id}","op":"{op}","params":{params}}}"#);
        self.handle.send(self.epoch, vec![req]);
        let want_id = id.to_string();
        let deadline = Instant::now() + WAIT;
        loop {
            assert!(Instant::now() < deadline, "timed out waiting for {op}");
            match self.events.recv_timeout(Duration::from_millis(100)) {
                Ok(TunnelEvent::Frames { epoch, frames }) => {
                    assert_eq!(epoch, self.epoch);
                    for frame in frames {
                        let value = decode(&frame).unwrap();
                        if value.get("type").and_then(Json::as_str) == Some("res")
                            && value.get("id").and_then(Json::as_str) == Some(want_id.as_str())
                        {
                            if value.get("ok").and_then(Json::as_bool) == Some(true) {
                                return Ok(value.get("result").unwrap().clone());
                            }
                            let err = value.get("error").unwrap();
                            return Err((
                                err.get("code").and_then(Json::as_str).unwrap().to_owned(),
                                err.get("text").and_then(Json::as_str).unwrap().to_owned(),
                            ));
                        }
                    }
                }
                Ok(TunnelEvent::Status { status, .. }) => {
                    panic!("unexpected status during {op}: {status:?}");
                }
                Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => panic!("tunnel exited during {op}"),
            }
        }
    }

    fn ok(&self, id: u64, op: &str, params: &str) -> Json {
        self.call(id, op, params)
            .unwrap_or_else(|e| panic!("{op} failed: {e:?}"))
    }

    fn error(&self, id: u64, op: &str, params: &str) -> (String, String) {
        self.call(id, op, params)
            .expect_err(&format!("{op} unexpectedly succeeded"))
    }
}

fn pair(code: &str, text: &str) -> (String, String) {
    (code.to_owned(), text.to_owned())
}

#[test]
#[ignore = "needs the live server of the Elixir cross-stack test"]
fn custom_ops_reach_the_extension_of_a_live_server() {
    let live = LiveTunnel::connect();
    assert_eq!(live.extensions, vec!["todo"]);

    let milk = live.ok(1, "todo.add", r#"{"title":"milk","tags":["a","b"]}"#);
    assert_eq!(milk.get("id").and_then(Json::as_u64), Some(1));
    assert_eq!(milk.get("title").and_then(Json::as_str), Some("milk"));
    assert_eq!(
        milk.get("tags").map(Json::encode).as_deref(),
        Some(r#"["a","b"]"#)
    );
    let found = live.ok(2, "todo.get", r#"{"id":1}"#);
    assert_eq!(found.get("title").and_then(Json::as_str), Some("milk"));
    live.ok(3, "todo.add", r#"{"title":"eggs"}"#);

    assert_eq!(
        live.error(4, "todo.add", r#"{"title":"tea"}"#),
        pair("todo.full", "the list holds 2 todos")
    );
    assert_eq!(
        live.error(5, "todo.get", r#"{"id":9}"#),
        pair("not-found", "no todo 9")
    );

    let bad = "a param is missing, of the wrong type, or unknown";
    for (id, params) in [
        (6, r#"{"title":5}"#),
        (7, "{}"),
        (8, r#"{"title":"x","extra":1}"#),
    ] {
        assert_eq!(live.error(id, "todo.add", params), pair("bad_params", bad));
    }
    assert_eq!(
        live.error(9, "todo.nope", "{}"),
        pair("unknown_op", "unknown operation")
    );

    assert_eq!(live.ok(10, "todo.clear", "{}").encode(), "{}");

    assert_eq!(
        live.error(11, "todo.slow", "{}"),
        pair("timeout", "the operation passed its deadline")
    );
    let bread = live.ok(12, "todo.add", r#"{"title":"bread"}"#);
    assert_eq!(bread.get("id").and_then(Json::as_u64), Some(1));
    assert!(matches!(
        live.handle.snapshot().status,
        TunnelStatus::Connected { .. }
    ));
}

#[test]
#[ignore = "needs the live server of the Elixir cross-stack test"]
fn a_live_hub_refuses_a_wrong_token() {
    let srv = server("not the token");
    let (tx, events) = channel();
    let (_handle, thread) = spawn_tunnel(Box::new(move || Ok(srv.clone())), None, move |event| {
        let _ = tx.send(event);
    });
    let line = thread.join().unwrap();
    assert_eq!(line, "the server refused the token");
    let got: Vec<TunnelEvent> = events.try_iter().collect();
    assert!(got.iter().any(|e| matches!(
        e,
        TunnelEvent::Status {
            status: TunnelStatus::Error { reason },
            ..
        } if reason == "the server refused the token"
    )));
}
