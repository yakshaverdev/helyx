//! The surface of the bindings, proven without Swift against the stub server:
//! connecting, listing live sessions and the records feed, sending ops/replies,
//! reporting refused ops, coalescing streaming deltas, and dropping cleanly.

use helyx_client_core::json::{Json, decode};
use helyx_client_ffi::{
    AskAnswer, Block, Connection, NetError, NetListener, Outcome, RequestState, SendOutcome,
    Snapshot, Status, WireReply,
};
use helyx_client_net::stub;
use std::net::TcpStream;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use tungstenite::{Message, WebSocket};

const LOAD_MARGIN: Duration = Duration::from_secs(10);

const LIVE_RESULT: &str = r#"{"sessions":[{"id":"s1","instance_id":"i1","cwd":"/r","model":"fake/echo","status":"idle"}]}"#;

const SUB_SNAPSHOT: &str = r#"{"sub":"0","snapshot":{"instance_id":"i1","seq":1,"messages":[],"older":0,"turn":null,"model":"fake/echo","queue":{"steers":0,"follow_ups":0,"running":0,"held":0,"waiting":0},"persisting":false,"usage":{"input":0,"output":0,"cache_read":0,"cache_write":0,"cost":null,"unknown":false,"list":false},"context":null,"asks":[],"ui_blocks":[],"activated":[]}}"#;

struct Collect(Mutex<Sender<Snapshot>>);

impl NetListener for Collect {
    fn on_snapshot(&self, snapshot: Snapshot) -> Result<(), NetError> {
        let _ = self.0.lock().unwrap().send(snapshot);
        Ok(())
    }
}

struct Watch(Receiver<Snapshot>);

impl Watch {
    fn pair() -> (Arc<Collect>, Self) {
        let (tx, rx) = channel();
        (Arc::new(Collect(Mutex::new(tx))), Self(rx))
    }

    #[track_caller]
    fn until(&self, mut done: impl FnMut(&Snapshot) -> bool) -> Snapshot {
        let deadline = Instant::now() + LOAD_MARGIN;
        loop {
            let rem = deadline.saturating_duration_since(Instant::now());
            match self.0.recv_timeout(rem) {
                Ok(snap) if done(&snap) => return snap,
                Ok(_) => {}
                Err(e) => panic!("timed out waiting for snapshot: {e}"),
            }
        }
    }
}

#[track_caller]
fn connect_stub(
    serve: impl FnOnce(WebSocket<TcpStream>) + Send + 'static,
) -> (Arc<Connection>, Watch, JoinHandle<()>) {
    let (listener, watch) = Watch::pair();
    let (server, stub) = stub::one(serve);
    let (address, port, token) = server.local_parts().unwrap();
    let conn = Connection::new(address.to_string(), port, token.to_owned(), listener).unwrap();
    (conn, watch, stub)
}

fn ok(ws: &mut WebSocket<TcpStream>, id: &str, result: &str) {
    ws.send(Message::text(format!(
        r#"{{"type":"res","id":"{id}","ok":true,"result":{result}}}"#
    )))
    .unwrap();
}

fn error(ws: &mut WebSocket<TcpStream>, id: &str, code: &str) {
    ws.send(Message::text(format!(
        r#"{{"type":"res","id":"{id}","ok":false,"error":{{"code":"{code}","text":"x"}}}}"#
    )))
    .unwrap();
}

#[track_caller]
fn expect_req(ws: &mut WebSocket<TcpStream>, op: &str) -> (String, Json) {
    let frame = decode(&stub::next_text(ws)).unwrap();
    assert_eq!(frame.get("op").and_then(Json::as_str), Some(op));
    let id = frame.get("id").and_then(Json::as_str).unwrap().to_owned();
    (id, frame)
}

#[track_caller]
fn expect_req_params(ws: &mut WebSocket<TcpStream>, op: &str, params: &str) -> String {
    let (id, frame) = expect_req(ws, op);
    assert_eq!(frame.get("params"), Some(&decode(params).unwrap()));
    id
}

fn welcome_no_hub(ws: &mut WebSocket<TcpStream>) {
    stub::welcome(ws, "tok-q4");
    let (id, _) = expect_req(ws, "records.subscribe");
    error(ws, &id, "unknown_op");
    let (id, _) = expect_req(ws, "sessions.saved");
    ok(ws, &id, r#"{"items":[],"next":null}"#);
    let (id, _) = expect_req(ws, "sessions.live");
    ok(ws, &id, LIVE_RESULT);
}

fn record(session: &str, title: &str, status: &str, parent: Option<&str>) -> String {
    let parent = match parent {
        None => "null".to_owned(),
        Some(id) => format!(r#"{{"session":"{id}","kind":"child"}}"#),
    };
    format!(
        r#"{{"session":"{session}","owner":{{"id":"u1","name":"ada"}},"project":null,"title":"{title}","labels":[],"visibility":"private","archived":false,"created_at":1,"updated_at":1,"cwd":"/r/{session}","model":"fake/echo","prompt":"the prompt","active_at":1,"parent":{parent},"status":"{status}","pinned":false,"snoozed_until":null,"settled_at":null,"archived_at":null,"last_read_seq":0,"inbox":"active","unread":false}}"#
    )
}

#[test]
fn surface_connects_lists_sends_and_reports_refused_ops() {
    let (conn, watch, stub) = connect_stub(|mut ws| {
        welcome_no_hub(&mut ws);
        let (id, _) = expect_req(&mut ws, "sessions.live");
        ok(&mut ws, &id, LIVE_RESULT);
        let id = expect_req_params(&mut ws, "prompt", r#"{"session":"s1","text":"a text"}"#);
        ok(&mut ws, &id, "{}");
        let id = expect_req_params(
            &mut ws,
            "answer",
            r#"{"session":"s1","ask_id":"a1","answer":{"decision":"allow"}}"#,
        );
        ok(&mut ws, &id, "{}");
        let id = expect_req_params(&mut ws, "todo.add", r#"{"title":"milk","tags":["a"]}"#);
        ok(&mut ws, &id, r#"{"id":4,"done":false}"#);
        let (id, _) = expect_req(&mut ws, "todo.add");
        error(&mut ws, &id, "todo_list_full");
        // Drop ends the connection; none of the refused calls went on the wire.
        assert!(ws.read().is_err());
    });

    // Welcome on a server with no Hub populates the live list, not the records feed.
    let first = watch.until(|s| !s.live.is_empty());
    assert_eq!(first.live[0].id, "s1");
    assert_eq!(first.line, "connected");
    assert!(!first.records_feed);
    assert!(first.records.is_empty());
    assert!(!first.records_more);

    // Oversized operation is refused locally with its send number before hitting the wire.
    let huge = "x".repeat(helyx_client_core::parts::REQUEST_BYTES);
    let refused_send = conn.prompt(huge, "a text".into()).unwrap();
    assert_eq!(refused_send, 1);
    conn.live_sessions().unwrap();
    let refused = watch.until(|s| s.outcomes.iter().any(|o| o.send == refused_send));
    let outcome = refused
        .outcomes
        .iter()
        .find(|o| o.send == refused_send)
        .unwrap();
    assert_eq!(
        outcome.outcome,
        SendOutcome::Failed {
            reason: "the request is over its size".into(),
        }
    );
    let two_live = |s: &Snapshot| {
        s.requests
            .iter()
            .filter(|l| l.op == "sessions.live" && l.state == RequestState::Ok)
            .count()
            >= 2
    };
    if !two_live(&refused) {
        watch.until(two_live);
    }

    // Prompt and typed approval answer go on the wire and resolve cleanly.
    conn.prompt("s1".into(), "a text".into()).unwrap();
    let answered = watch.until(|s| {
        s.requests
            .iter()
            .any(|l| l.op == "prompt" && l.state == RequestState::Ok)
    });
    let line = answered
        .requests
        .iter()
        .find(|l| l.op == "prompt" && l.state == RequestState::Ok)
        .unwrap();
    assert_eq!(line.label, "prompt \"a text\"");
    conn.answer(
        "s1".into(),
        "a1".into(),
        AskAnswer::Approval { allow: true },
    )
    .unwrap();
    watch.until(|s| {
        s.requests
            .iter()
            .any(|l| l.op == "answer" && l.state == RequestState::Ok)
    });

    // Inputs rejected before hitting the wire.
    let over = "a".repeat(helyx_client_core::operation::MAX_TEXT_BYTES + 1);
    assert_eq!(
        conn.prompt("s1".into(), over).unwrap_err().to_string(),
        "the text is over 4 MiB"
    );
    assert_eq!(
        conn.set_model("s1".into(), "nope".into())
            .unwrap_err()
            .to_string(),
        "not a model ref: use provider/model"
    );
    for (op, params, expected_err) in [
        (
            "todo add",
            "{}",
            "the op must be 1 to 128 bytes of letters, 0-9, '.', '_', and '-'",
        ),
        (
            "subscribe",
            r#"{"session":"s1"}"#,
            "a subscription does not go as a custom op",
        ),
        ("todo.add", "[1]", "the params are not a JSON object"),
        ("todo.add", "{", "the params are not JSON"),
    ] {
        let err = match conn.invoke_op(op.into(), params.into()) {
            Err(err) => err.to_string(),
            Ok(id) => panic!("invoke_op({op:?}, {params:?}): expected error, got send {id}"),
        };
        assert_eq!(err, expected_err, "invoke_op({op:?}, {params:?})");
    }

    // Custom op round-trip returns its reply once with its send number; errors report as outcome.
    let send = conn
        .invoke_op("todo.add".into(), r#"{"title":"milk","tags":["a"]}"#.into())
        .unwrap();
    let answered = watch.until(|s| !s.replies.is_empty());
    assert_eq!(
        answered.replies,
        [WireReply::Custom {
            send,
            op: "todo.add".into(),
            json: r#"{"done":false,"id":4}"#.into(),
        }]
    );
    let send = conn.invoke_op("todo.add".into(), "{}".into()).unwrap();
    let failed = Outcome {
        send,
        outcome: SendOutcome::Failed {
            reason: "todo_list_full: x".into(),
        },
    };
    let refused = watch.until(|s| s.outcomes.contains(&failed));
    assert!(refused.replies.is_empty());

    drop(conn);
    stub.join().unwrap();
}

#[test]
fn the_snapshot_carries_the_records_feed() {
    let (conn, watch, stub) = connect_stub(|mut ws| {
        stub::welcome(&mut ws, "tok-q4");
        let (id, _) = expect_req(&mut ws, "records.subscribe");
        let waiting = record("s1", "fix the build", "waiting", Some("p0"));
        let idle = record("s2", "", "idle", None);
        ok(
            &mut ws,
            &id,
            &format!(r#"{{"records":[{waiting}],"more":true}}"#),
        );
        ws.send(Message::text(format!(
            r#"{{"type":"record","change":{{"kind":"new","record":{idle}}}}}"#
        )))
        .unwrap();
        while ws.read().is_ok() {}
    });
    let snap = watch.until(|s| s.records.len() == 2);
    assert!(snap.records_feed && snap.records_more);
    let r0 = &snap.records[0];
    assert_eq!(
        (
            r0.session.as_str(),
            r0.title.as_str(),
            r0.prompt.as_str(),
            r0.cwd.as_deref(),
            r0.model.as_str(),
            r0.status,
            r0.parent.as_deref(),
            r0.active_at,
        ),
        (
            "s1",
            "fix the build",
            "the prompt",
            Some("/r/s1"),
            "fake/echo",
            Status::Waiting,
            Some("p0"),
            1,
        )
    );
    let r1 = &snap.records[1];
    assert_eq!(
        (r1.session.as_str(), r1.status, r1.parent.as_deref()),
        ("s2", Status::Idle, None)
    );
    drop(conn);
    stub.join().unwrap();
}

/// Listener that releases the last `Connection` handle from its `on_snapshot` callback on the emitter thread.
struct Releaser {
    connection: Mutex<Option<Arc<Connection>>>,
    dropped: Sender<()>,
}

impl NetListener for Releaser {
    fn on_snapshot(&self, _snapshot: Snapshot) -> Result<(), NetError> {
        if let Some(connection) = self.connection.lock().unwrap().take() {
            drop(connection);
            let _ = self.dropped.send(());
        }
        Ok(())
    }
}

#[test]
fn a_drop_on_the_network_thread_returns() {
    let (dropped, at_drop) = channel();
    let (go, at_go) = channel();
    let listener = Arc::new(Releaser {
        connection: Mutex::new(None),
        dropped,
    });
    let (server, stub) = stub::one(move |mut ws| {
        at_go.recv().unwrap();
        stub::challenge(&mut ws);
        while ws.read().is_ok() {}
    });
    let (address, port, token) = server.local_parts().unwrap();
    let connection = Connection::new(
        address.to_string(),
        port,
        token.to_owned(),
        listener.clone(),
    )
    .unwrap();
    *listener.connection.lock().unwrap() = Some(connection);
    go.send(()).unwrap();
    at_drop
        .recv_timeout(LOAD_MARGIN)
        .expect("the drop on the network thread returns");
    stub.join().unwrap();
}

#[test]
fn rapid_streaming_deltas_are_coalesced_and_flush_final_state() {
    let (send_rest, at_send_rest) = channel();
    let (conn, watch, stub) = connect_stub(move |mut ws| {
        welcome_no_hub(&mut ws);
        let (id, _) = expect_req(&mut ws, "subscribe");
        ok(&mut ws, &id, SUB_SNAPSHOT);
        let mut seq = 2u64;
        let mut send_event = |kind: &str, data: &str| {
            ws.send(Message::text(format!(
                r#"{{"type":"event","sub":"0","event":{{"type":"{kind}","session_id":"s1","instance_id":"i1","turn_id":"t1","seq":{seq},"data":{data}}}}}"#
            )))
            .unwrap();
            seq += 1;
        };
        send_event("turn_start", "{}");
        send_event(
            "message_start",
            r#"{"message":{"id":"a1","role":"assistant","content":[]}}"#,
        );
        for _ in 0..60 {
            send_event("message_update", r#"{"text_delta":"x"}"#);
        }
        at_send_rest.recv().unwrap();
        for _ in 0..40 {
            send_event("message_update", r#"{"text_delta":"y"}"#);
        }
        let full = format!("{}{}", "x".repeat(60), "y".repeat(40));
        send_event(
            "message_end",
            &format!(
                r#"{{"message":{{"id":"a1","role":"assistant","content":[{{"type":"text","text":"{full}"}}]}}}}"#
            ),
        );
        send_event("turn_end", r#"{"outcome":"done"}"#);
        while ws.read().is_ok() {}
    });
    watch.until(|s| !s.live.is_empty());
    conn.follow("s1".into()).unwrap();

    // First burst: trailing flush delivers all 60 "x" chars while running, with < 60 callbacks.
    let mut streaming_callbacks = 0usize;
    let expected_mid = Block::Text {
        text: "x".repeat(60),
    };
    let mid = watch.until(|s| {
        if s.session.as_ref().is_some_and(|s| s.running) {
            streaming_callbacks += 1;
        }
        s.session
            .as_ref()
            .and_then(|s| s.partial.as_ref())
            .and_then(|m| m.content.first())
            == Some(&expected_mid)
    });
    assert!(mid.session.as_ref().unwrap().running);
    assert!(
        streaming_callbacks < 60,
        "expected coalesced streaming callbacks, got {streaming_callbacks}"
    );

    // Second burst + turn_end flushes the completed state cleanly.
    send_rest.send(()).unwrap();
    let done = watch.until(|s| {
        s.session
            .as_ref()
            .is_some_and(|s| !s.running && !s.rows.is_empty())
    });
    assert_eq!(done.session.as_ref().unwrap().partial, None);
    drop(conn);
    stub.join().unwrap();
}
