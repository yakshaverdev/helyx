//! The surface of the bindings, proven without Swift: the object of the
//! bindings against the stub server of the network layer, with a listener
//! implemented in Rust. It connects, lists the live sessions and the records
//! of the feed, sends a prompt and takes its reply and the failed outcome of a
//! refused one, and ends the connection at its drop, also when the listener
//! releases it.

use helyx_client_core::json::{Json, decode};
use helyx_client_ffi::{
    AskAnswer, Block, Connection, NetError, NetListener, Outcome, RequestState, SendOutcome,
    Snapshot, Status, WireReply,
};
use helyx_client_net::stub;
use std::net::TcpStream;
use std::sync::mpsc::{Receiver, Sender, channel};
use std::sync::{Arc, Mutex};
use std::time::Duration;
use tungstenite::{Message, WebSocket};

/// A margin for the reply of a stub on the loopback, in a test that other
/// worktrees load.
const LOAD_MARGIN: Duration = Duration::from_secs(10);

/// The listener of the test: it hands each snapshot to the test thread.
struct Collect {
    changes: Mutex<Sender<Snapshot>>,
}

impl NetListener for Collect {
    fn on_snapshot(&self, snapshot: Snapshot) -> Result<(), NetError> {
        let _ = self.changes.lock().unwrap().send(snapshot);
        Ok(())
    }
}

/// The next snapshot that passes `done`.
fn until(changes: &Receiver<Snapshot>, mut done: impl FnMut(&Snapshot) -> bool) -> Snapshot {
    loop {
        let snapshot = changes
            .recv_timeout(LOAD_MARGIN)
            .expect("the snapshot of the change");
        if done(&snapshot) {
            return snapshot;
        }
    }
}

/// The `id` of a request of the client.
fn id_of(frame: &Json) -> String {
    frame.get("id").and_then(Json::as_str).unwrap().to_owned()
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

/// One `record` of the records feed, as the server sends it.
fn record(session: &str, title: &str, status: &str, parent: Option<&str>) -> String {
    let parent = match parent {
        None => "null".to_owned(),
        Some(id) => format!(r#"{{"session":"{id}","kind":"child"}}"#),
    };
    format!(
        r#"{{"session":"{session}","owner":{{"id":"u1","name":"ada"}},"project":null,"title":"{title}","labels":[],"visibility":"private","archived":false,"created_at":1,"updated_at":1,"cwd":"/r/{session}","model":"fake/echo","prompt":"the prompt","active_at":1,"parent":{parent},"status":"{status}","pinned":false,"snoozed_until":null,"settled_at":null,"archived_at":null,"last_read_seq":0,"inbox":"active","unread":false}}"#
    )
}

/// The reply of the server to `sessions.live`: one session, `s1`.
fn live(id: &str) -> String {
    format!(
        r#"{{"type":"res","id":"{id}","ok":true,"result":{{"sessions":[{{"id":"s1","instance_id":"i1","cwd":"/r","model":"fake/echo","status":"idle"}}]}}}}"#
    )
}

/// The request of the client, as its frame.
fn request(ws: &mut WebSocket<TcpStream>) -> Json {
    let text = stub::next_text(ws);
    decode(&text).unwrap()
}

#[test]
fn the_surface_connects_lists_and_takes_a_result() {
    let (changes, snapshots) = channel();
    let listener = Arc::new(Collect {
        changes: Mutex::new(changes),
    });
    let (server, stub) = stub::one(|mut ws| {
        stub::welcome(&mut ws, "tok-q4");
        // The requests of the welcome: the records subscription, refused on
        // a server with no Hub, then the first page of the saved sessions,
        // and the live sessions that the refusal allows.
        let records = request(&mut ws);
        assert_eq!(
            records.get("op").and_then(Json::as_str),
            Some("records.subscribe")
        );
        error(&mut ws, &id_of(&records), "unknown_op");
        let saved = request(&mut ws);
        assert_eq!(
            saved.get("op").and_then(Json::as_str),
            Some("sessions.saved")
        );
        ok(&mut ws, &id_of(&saved), r#"{"items":[],"next":null}"#);
        let asked = request(&mut ws);
        assert_eq!(
            asked.get("op").and_then(Json::as_str),
            Some("sessions.live")
        );
        ws.send(Message::text(live(&id_of(&asked)))).unwrap();
        // The live list that the host asks for again.
        let asked = request(&mut ws);
        assert_eq!(
            asked.get("op").and_then(Json::as_str),
            Some("sessions.live")
        );
        ws.send(Message::text(live(&id_of(&asked)))).unwrap();
        // The prompt of the host, answered `ok`.
        let prompt = request(&mut ws);
        assert_eq!(prompt.get("op").and_then(Json::as_str), Some("prompt"));
        assert_eq!(
            prompt.get("params"),
            Some(&decode(r#"{"session":"s1","text":"a text"}"#).unwrap())
        );
        ok(&mut ws, &id_of(&prompt), "{}");
        // A typed approval answer sent directly without JSON string ping-pong.
        let answer = request(&mut ws);
        assert_eq!(answer.get("op").and_then(Json::as_str), Some("answer"));
        assert_eq!(
            answer.get("params"),
            Some(
                &decode(r#"{"session":"s1","ask_id":"a1","answer":{"decision":"allow"}}"#).unwrap()
            )
        );
        ok(&mut ws, &id_of(&answer), "{}");
        // The drop of the object ends the connection: the socket goes.
        assert!(ws.read().is_err());
    });
    let (address, port, token) = server.local_parts().unwrap();
    let connection = Connection::new(
        address.to_string(),
        port,
        token.to_owned(),
        listener.clone(),
    )
    .unwrap();
    // Connect and list the live sessions: the reply of the welcome. The
    // server has no Hub, so its list is the live one.
    let first = until(&snapshots, |snapshot| !snapshot.live.is_empty());
    assert_eq!(first.live[0].id, "s1");
    assert_eq!(first.line, "connected");
    assert!(!first.records_feed);
    assert!(first.records.is_empty());
    assert!(!first.records_more);
    // The method of the live list, and its result.
    connection.live_sessions().unwrap();
    until(&snapshots, |snapshot| {
        (snapshot.requests.iter())
            .filter(|line| line.op == "sessions.live" && line.state == RequestState::Ok)
            .count()
            >= 2
    });
    // An operation of the host, with its reply.
    connection.prompt("s1".into(), "a text".into()).unwrap();
    let answered = until(&snapshots, |snapshot| {
        (snapshot.requests.iter()).any(|line| line.op == "prompt" && line.state == RequestState::Ok)
    });
    let line = (answered.requests.iter())
        .find(|line| line.op == "prompt")
        .unwrap();
    assert_eq!(line.label, "prompt \"a text\"");
    // A typed approval answer goes directly on the wire.
    connection
        .answer(
            "s1".into(),
            "a1".into(),
            AskAnswer::Approval { allow: true },
        )
        .unwrap();
    until(&snapshots, |snapshot| {
        (snapshot.requests.iter()).any(|line| line.op == "answer" && line.state == RequestState::Ok)
    });
    // A prompt over its bound is refused before it goes.
    let over = "a".repeat(helyx_client_core::operation::MAX_TEXT_BYTES + 1);
    let refused = connection.prompt("s1".into(), over).unwrap_err();
    assert_eq!(refused.to_string(), "the text is over 4 MiB");
    // A model ref that is not one is refused before it goes.
    let refused = connection
        .set_model("s1".into(), "nope".into())
        .unwrap_err();
    assert_eq!(refused.to_string(), "not a model ref: use provider/model");
    // The drop ends the network thread, and the stub sees the end.
    drop(connection);
    stub.join().unwrap();
}

#[test]
fn the_snapshot_carries_the_records_feed() {
    let (changes, snapshots) = channel();
    let listener = Arc::new(Collect {
        changes: Mutex::new(changes),
    });
    let (server, stub) = stub::one(|mut ws| {
        stub::welcome(&mut ws, "tok-q4");
        let records = request(&mut ws);
        assert_eq!(
            records.get("op").and_then(Json::as_str),
            Some("records.subscribe")
        );
        let waiting = record("s1", "fix the build", "waiting", Some("p0"));
        let idle = record("s2", "", "idle", None);
        ok(
            &mut ws,
            &id_of(&records),
            &format!(r#"{{"records":[{waiting}],"more":true}}"#),
        );
        // A change: the idle session joins the list after the waiting one.
        ws.send(Message::text(format!(
            r#"{{"type":"record","change":{{"kind":"new","record":{idle}}}}}"#
        )))
        .unwrap();
        // The drop of the object ends the connection: the socket goes. The
        // saved page of the welcome is still on its way, so read until the
        // socket ends.
        while ws.read().is_ok() {}
    });
    let (address, port, token) = server.local_parts().expect("a local server");
    let connection = Connection::new(
        address.to_string(),
        port,
        token.to_owned(),
        listener.clone(),
    )
    .unwrap();
    let snapshot = until(&snapshots, |snapshot| snapshot.records.len() == 2);
    assert!(snapshot.records_feed);
    assert!(snapshot.records_more);
    assert_eq!(snapshot.records[0].session, "s1");
    assert_eq!(snapshot.records[0].title, "fix the build");
    assert_eq!(snapshot.records[0].prompt, "the prompt");
    assert_eq!(snapshot.records[0].cwd, "/r/s1");
    assert_eq!(snapshot.records[0].model, "fake/echo");
    assert_eq!(snapshot.records[0].status, Status::Waiting);
    assert_eq!(snapshot.records[0].parent, Some("p0".into()));
    assert_eq!(snapshot.records[0].active_at, 1);
    assert_eq!(snapshot.records[1].session, "s2");
    assert_eq!(snapshot.records[1].status, Status::Idle);
    assert_eq!(snapshot.records[1].parent, None);
    drop(connection);
    stub.join().unwrap();
}

#[test]
fn a_custom_op_goes_as_it_is_and_gives_its_result_by_its_send() {
    let (changes, snapshots) = channel();
    let listener = Arc::new(Collect {
        changes: Mutex::new(changes),
    });
    let (server, stub) = stub::one(|mut ws| {
        stub::welcome(&mut ws, "tok-q4");
        let records = request(&mut ws);
        error(&mut ws, &id_of(&records), "unknown_op");
        let saved = request(&mut ws);
        ok(&mut ws, &id_of(&saved), r#"{"items":[],"next":null}"#);
        let asked = request(&mut ws);
        ws.send(Message::text(live(&id_of(&asked)))).unwrap();
        // The op of a product extension, with its params as the host gave
        // them, answered with an object that no schema of the client names.
        let add = request(&mut ws);
        assert_eq!(add.get("op").and_then(Json::as_str), Some("todo.add"));
        assert_eq!(
            add.get("params"),
            Some(&decode(r#"{"title":"milk","tags":["a"]}"#).unwrap())
        );
        ok(&mut ws, &id_of(&add), r#"{"id":4,"done":false}"#);
        // The next one gets an error code of the extension.
        let add = request(&mut ws);
        error(&mut ws, &id_of(&add), "todo_list_full");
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
    until(&snapshots, |snapshot| !snapshot.live.is_empty());
    // A name or params that are not valid are refused before they go.
    let invoke = |op: &str, params: &str| connection.invoke_op(op.into(), params.into());
    let refused = invoke("todo add", "{}").unwrap_err();
    assert_eq!(
        refused.to_string(),
        "the op must be 1 to 128 bytes of letters, 0-9, '.', '_', and '-'"
    );
    let refused = invoke("subscribe", r#"{"session":"s1"}"#).unwrap_err();
    assert_eq!(
        refused.to_string(),
        "a subscription does not go as a custom op"
    );
    let refused = invoke("todo.add", "[1]").unwrap_err();
    assert_eq!(refused.to_string(), "the params are not a JSON object");
    let refused = invoke("todo.add", "{").unwrap_err();
    assert_eq!(refused.to_string(), "the params are not JSON");
    // The result comes once, with the number of its send.
    let send = invoke("todo.add", r#"{"title":"milk","tags":["a"]}"#).unwrap();
    let answered = until(&snapshots, |snapshot| !snapshot.replies.is_empty());
    assert_eq!(
        answered.replies,
        [WireReply::Custom {
            send,
            op: "todo.add".into(),
            // The decode of a frame keeps no key order: the keys are sorted.
            json: r#"{"done":false,"id":4}"#.into(),
        }]
    );
    // The error of the extension is the outcome of its send, with its code.
    let send = invoke("todo.add", "{}").unwrap();
    let failed = Outcome {
        send,
        outcome: SendOutcome::Failed {
            reason: "todo_list_full: x".into(),
        },
    };
    let refused = until(&snapshots, |snapshot| snapshot.outcomes.contains(&failed));
    assert!(refused.replies.is_empty());
    drop(connection);
    stub.join().unwrap();
}

/// The listener of a test that releases the last handle of the connection in
/// its callback, which runs on the thread of the network layer.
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
        // The host holds its handle before the first snapshot comes.
        at_go.recv().unwrap();
        stub::challenge(&mut ws);
        // The listener drops the connection on the first snapshot, so the
        // network thread ends and closes the socket on its own.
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
    // From here the listener holds the only handle of the connection.
    *listener.connection.lock().unwrap() = Some(connection.clone());
    drop(connection);
    go.send(()).unwrap();
    // The callback drops the connection on the network thread: its drop must
    // return there, not wait for the thread that runs it.
    at_drop
        .recv_timeout(LOAD_MARGIN)
        .expect("the drop on the network thread returns");
    stub.join().unwrap();
}

#[test]
fn a_refused_operation_reports_a_failed_outcome_with_its_number() {
    let (changes, snapshots) = channel();
    let listener = Arc::new(Collect {
        changes: Mutex::new(changes),
    });
    let (server, stub) = stub::one(|mut ws| {
        stub::welcome(&mut ws, "tok-q4");
        // The requests of the welcome: the records subscription, refused on
        // a server with no Hub, then the first page of the saved sessions,
        // and the live sessions that the refusal allows.
        let records = request(&mut ws);
        assert_eq!(
            records.get("op").and_then(Json::as_str),
            Some("records.subscribe")
        );
        error(&mut ws, &id_of(&records), "unknown_op");
        let saved = request(&mut ws);
        ok(&mut ws, &id_of(&saved), r#"{"items":[],"next":null}"#);
        let asked = request(&mut ws);
        ws.send(Message::text(live(&id_of(&asked)))).unwrap();
        // The live list after the refused operation carries its outcome.
        let asked = request(&mut ws);
        ws.send(Message::text(live(&id_of(&asked)))).unwrap();
        assert!(ws.read().is_err());
    });
    let (address, port, token) = server.local_parts().unwrap();
    let connection = Connection::new(
        address.to_string(),
        port,
        token.to_owned(),
        listener.clone(),
    )
    .unwrap();
    until(&snapshots, |snapshot| !snapshot.live.is_empty());
    // A session id that no request takes: the client refuses it before it
    // goes, and the snapshot reports the failed outcome of its number.
    let huge = "x".repeat(helyx_client_core::parts::REQUEST_BYTES);
    let send = connection.prompt(huge, "a text".into()).unwrap();
    assert_eq!(send, 1);
    connection.live_sessions().unwrap();
    let snapshot = until(&snapshots, |snapshot| {
        (snapshot.outcomes.iter()).any(|outcome| outcome.send == send)
    });
    let outcome = (snapshot.outcomes.iter())
        .find(|outcome| outcome.send == send)
        .unwrap();
    assert_eq!(
        outcome.outcome,
        SendOutcome::Failed {
            reason: "the request is over its size".into()
        }
    );
    drop(connection);
    stub.join().unwrap();
}

#[test]
fn rapid_streaming_deltas_are_coalesced_and_flush_final_state() {
    let (changes, snapshots) = channel();
    let listener = Arc::new(Collect {
        changes: Mutex::new(changes),
    });
    let (send_rest, at_send_rest) = channel();
    let (server, stub) = stub::one(move |mut ws| {
        stub::welcome(&mut ws, "tok-q4");
        let records = request(&mut ws);
        error(&mut ws, &id_of(&records), "unknown_op");
        let saved = request(&mut ws);
        ok(&mut ws, &id_of(&saved), r#"{"items":[],"next":null}"#);
        let asked = request(&mut ws);
        ws.send(Message::text(live(&id_of(&asked)))).unwrap();
        let sub = request(&mut ws);
        assert_eq!(sub.get("op").and_then(Json::as_str), Some("subscribe"));
        ok(
            &mut ws,
            &id_of(&sub),
            r#"{"sub":"0","snapshot":{"instance_id":"i1","seq":1,"messages":[],"older":0,"turn":null,"model":"fake/echo","queue":{"steers":0,"follow_ups":0,"running":0,"held":0,"waiting":0},"persisting":false,"usage":{"input":0,"output":0,"cache_read":0,"cache_write":0,"cost":null,"unknown":false,"list":false},"context":null,"asks":[],"ui_blocks":[],"activated":[]}}"#,
        );
        // Start a turn and stream a burst of 60 deltas without turn_end first.
        let mut seq = 2u64;
        let send_event = |ws: &mut WebSocket<TcpStream>, seq: &mut u64, kind: &str, data: &str| {
            ws.send(Message::text(format!(
                r#"{{"type":"event","sub":"0","event":{{"type":"{kind}","session_id":"s1","instance_id":"i1","turn_id":"t1","seq":{seq},"data":{data}}}}}"#
            )))
            .unwrap();
            *seq += 1;
        };
        send_event(&mut ws, &mut seq, "turn_start", "{}");
        send_event(
            &mut ws,
            &mut seq,
            "message_start",
            r#"{"message":{"id":"a1","role":"assistant","content":[]}}"#,
        );
        for _ in 0..60 {
            send_event(&mut ws, &mut seq, "message_update", r#"{"text_delta":"x"}"#);
        }
        // Wait for the host to observe the trailing flush of the partial, then
        // send another burst followed by message_end and turn_end.
        at_send_rest.recv().unwrap();
        for _ in 0..40 {
            send_event(&mut ws, &mut seq, "message_update", r#"{"text_delta":"y"}"#);
        }
        let full = format!("{}{}", "x".repeat(60), "y".repeat(40));
        send_event(
            &mut ws,
            &mut seq,
            "message_end",
            &format!(
                r#"{{"message":{{"id":"a1","role":"assistant","content":[{{"type":"text","text":"{full}"}}]}}}}"#
            ),
        );
        send_event(&mut ws, &mut seq, "turn_end", r#"{"outcome":"done"}"#);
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
    until(&snapshots, |snapshot| !snapshot.live.is_empty());
    connection.follow("s1".into()).unwrap();

    // First burst: trailing flush must deliver all 60 "x" chars while running,
    // with far fewer than 60 callbacks.
    let mut streaming_callbacks = 0usize;
    let mid = until(&snapshots, |snapshot| {
        if snapshot.session.as_ref().is_some_and(|s| s.running) {
            streaming_callbacks += 1;
        }
        snapshot
            .session
            .as_ref()
            .and_then(|s| s.partial.as_ref())
            .and_then(|m| m.content.first())
            == Some(&Block::Text {
                text: "x".repeat(60),
            })
    });
    assert!(mid.session.as_ref().unwrap().running);
    assert!(
        streaming_callbacks < 60,
        "expected coalesced streaming callbacks, got {streaming_callbacks}"
    );

    // Second burst + turn_end: must flush the completed state cleanly.
    send_rest.send(()).unwrap();
    let done = until(&snapshots, |snapshot| {
        snapshot
            .session
            .as_ref()
            .is_some_and(|s| !s.running && !s.rows.is_empty())
    });
    assert_eq!(done.session.as_ref().unwrap().partial, None);
    drop(connection);
    stub.join().unwrap();
}
