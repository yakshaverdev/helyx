//! The network thread against a live Elixir server, not a stub: the custom
//! ops of `Operation::custom` as a real `Helyx.Transport.WebSocket.Extension`
//! answers them, under a real Hub. The Elixir test
//! `plugins/bundled/test/helyx/transport/web_socket_cross_stack_test.exs`
//! starts the server and runs these tests with its port and its token in
//! `HELYX_LIVE_PORT` and `HELYX_LIVE_TOKEN`, so they are ignored in a plain
//! `cargo test`, which has no server. Run them through that test:
//! `cd plugins/bundled && mix test test/helyx/transport/web_socket_cross_stack_test.exs`.

use helyx_client_core::frame::Reply;
use helyx_client_core::json::Json;
use helyx_client_core::operation::Operation;
use helyx_client_net as net;
use net::send::SendOutcome;
use net::{Command, RequestState, Server, Shared, stub};
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender, channel};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};

/// The cap of each wait: far above any delay of a loaded machine, so only a
/// failing test waits this long.
const WAIT: Duration = Duration::from_secs(60);

/// The live server of the Elixir test, with `token`.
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

/// A network thread with the server token, and the state that it fills.
struct Live {
    commands: Sender<Command>,
    changes: Receiver<()>,
    shared: Arc<Mutex<Shared>>,
    thread: Option<JoinHandle<String>>,
}

impl Drop for Live {
    fn drop(&mut self) {
        net::stop(&self.commands);
        if let Some(thread) = self.thread.take() {
            let _ = thread.join();
        }
    }
}

impl Live {
    fn connect() -> Live {
        let shared = Arc::new(Mutex::new(Shared::new()));
        let (commands, receive) = channel();
        let (changed, changes) = channel();
        let server = server(&token());
        let thread_shared = shared.clone();
        let thread = std::thread::spawn(move || {
            net::run(
                &stub::fixed(&server),
                None,
                &thread_shared,
                &receive,
                &|| {
                    let _ = changed.send(());
                },
            )
        });
        let live = Live {
            commands,
            changes,
            shared,
            thread: Some(thread),
        };
        // A Hub answers `records.subscribe`: the connection is past its welcome.
        live.until("the records feed", |shared| shared.records);
        live
    }

    /// Waits until the state passes `done`, on the changes of the thread.
    fn until(&self, what: &str, done: impl Fn(&Shared) -> bool) {
        let deadline = Instant::now() + WAIT;
        loop {
            {
                let shared = self.shared.lock().unwrap();
                if done(&shared) {
                    return;
                }
                assert!(
                    Instant::now() < deadline,
                    "no {what}: line {:?}, outcomes {:?}, requests {:?}",
                    shared.line,
                    shared.outcomes,
                    shared.requests
                );
            }
            match self.changes.recv_timeout(Duration::from_millis(100)) {
                Ok(()) | Err(RecvTimeoutError::Timeout) => {}
                Err(RecvTimeoutError::Disconnected) => {
                    let shared = self.shared.lock().unwrap();
                    if done(&shared) {
                        return;
                    }
                    panic!(
                        "network thread exited before {what}: line {:?}, outcomes {:?}, requests {:?}",
                        shared.line, shared.outcomes, shared.requests
                    );
                }
            }
        }
    }

    /// Sends the custom op as the send `send` and gives its outcome, and its
    /// result when the server answered `ok`.
    fn call(&self, send: u64, op: &str, params: &str) -> (SendOutcome, Option<Json>) {
        self.commands
            .send(Command::Operation {
                send: Some(send),
                operation: Operation::custom_json(op, params).unwrap(),
            })
            .unwrap();
        self.until(op, |shared| {
            (shared.outcomes.iter())
                .any(|(id, outcome)| *id == send && *outcome != SendOutcome::Pending)
        });
        let mut shared = self.shared.lock().unwrap();
        let outcome = (shared.outcomes.iter().rev())
            .find(|(id, _)| *id == send)
            .map(|(_, outcome)| outcome.clone())
            .unwrap();
        let result = match shared.replies.pop() {
            Some((id, Reply::Custom { op: name, result })) => {
                assert_eq!((id, name.as_str()), (Some(send), op));
                Some(result)
            }
            None => None,
            other => panic!("not the reply of a custom op: {other:?}"),
        };
        assert!(shared.replies.is_empty());
        (outcome, result)
    }

    /// The error of the custom op, as the code and the text of the server.
    fn error(&self, send: u64, op: &str, params: &str) -> (String, String) {
        let (outcome, result) = self.call(send, op, params);
        assert_eq!(result, None);
        let shared = self.shared.lock().unwrap();
        let line = (shared.requests.iter().rev())
            .find(|line| line.op == op)
            .unwrap();
        let RequestState::Error { code, text } = &line.state else {
            panic!("{op} has no error: {:?}", line.state);
        };
        assert_eq!(outcome, SendOutcome::Failed(format!("{code}: {text}")));
        (code.clone(), text.clone())
    }

    /// The result of the custom op, which the server answered `ok`.
    fn ok(&self, send: u64, op: &str, params: &str) -> Json {
        let (outcome, result) = self.call(send, op, params);
        assert_eq!(outcome, SendOutcome::Ok, "{op}");
        result.unwrap()
    }
}

fn pair(code: &str, text: &str) -> (String, String) {
    (code.to_owned(), text.to_owned())
}

#[test]
#[ignore = "needs the live server of the Elixir cross-stack test"]
fn custom_ops_reach_the_extension_of_a_live_server() {
    let live = Live::connect();
    assert_eq!(live.shared.lock().unwrap().extensions, vec!["todo"]);

    // An `ok` result is the object of the extension, with its typed params.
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

    // The codes of the extension come as it gave them: a `.` and a `-` too.
    assert_eq!(
        live.error(4, "todo.add", r#"{"title":"tea"}"#),
        pair("todo.full", "the list holds 2 todos")
    );
    assert_eq!(
        live.error(5, "todo.get", r#"{"id":9}"#),
        pair("not-found", "no todo 9")
    );

    // The server checks the params against the declared types, and names
    // an op that no extension declares.
    let bad = "a param is missing, of the wrong type, or unknown";
    for (send, params) in [
        (6, r#"{"title":5}"#),
        (7, "{}"),
        (8, r#"{"title":"x","extra":1}"#),
    ] {
        assert_eq!(
            live.error(send, "todo.add", params),
            pair("bad_params", bad)
        );
    }
    assert_eq!(
        live.error(9, "todo.nope", "{}"),
        pair("unknown_op", "unknown operation")
    );

    // The server token is the operator of the Hub: an `:operator` op runs,
    // and a result with no field is the empty object.
    assert_eq!(live.ok(10, "todo.clear", "{}").encode(), "{}");

    // An op past the deadline of its extension answers `timeout`, and the
    // connection goes on.
    assert_eq!(
        live.error(11, "todo.slow", "{}"),
        pair("timeout", "the operation passed its deadline")
    );
    let bread = live.ok(12, "todo.add", r#"{"title":"bread"}"#);
    assert_eq!(bread.get("id").and_then(Json::as_u64), Some(1));
    assert_eq!(live.shared.lock().unwrap().line, "connected");
}

#[test]
#[ignore = "needs the live server of the Elixir cross-stack test"]
fn a_live_hub_refuses_a_wrong_token() {
    let shared = Arc::new(Mutex::new(Shared::new()));
    let (commands, receive) = channel();
    let (changed, changes) = channel();
    let server = server("not the token");
    let thread_shared = shared.clone();
    let thread = std::thread::spawn(move || {
        net::run(
            &stub::fixed(&server),
            None,
            &thread_shared,
            &receive,
            &|| {
                let _ = changed.send(());
            },
        )
    });

    let deadline = Instant::now() + Duration::from_secs(10);
    let exited = loop {
        let Some(remaining) = deadline.checked_duration_since(Instant::now()) else {
            break false;
        };
        match changes.recv_timeout(remaining) {
            Ok(()) => {}
            Err(RecvTimeoutError::Disconnected) => break true,
            Err(RecvTimeoutError::Timeout) => break false,
        }
    };

    net::stop(&commands);
    let line = thread.join().unwrap();
    assert!(
        exited,
        "network thread did not exit on wrong token: line {:?}",
        shared.lock().unwrap().line
    );
    assert_eq!(line, "the server refused the token");
    assert!(!shared.lock().unwrap().records);
}
