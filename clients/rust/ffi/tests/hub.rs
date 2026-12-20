//! The Hub surface of the bindings, proven without Swift against the stub
//! server of the network layer: the inbox of each record, the providers with
//! the test provider hidden, the worktrees, each operation of the desktop app
//! on the wire with its params, the replies of the git and helper ops taken
//! once, and the fallback routes of a connection.

use helyx_client_core::json::{Json, decode};
use helyx_client_ffi::{
    Checkpoint, Connection, DiffScope, GitFile, Inbox, InboxState, InteractionMode, NetError,
    NetListener, NewWorktree, OrganizeAction, ParentKind, PermissionMode, Route, SearchHit,
    SendOutcome, Snapshot, Transcribe, WireReply, Worktree,
};
use helyx_client_net::stub;
use std::collections::HashMap;
use std::net::{TcpListener, TcpStream};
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

fn listener() -> (Arc<Collect>, Receiver<Snapshot>) {
    let (changes, snapshots) = channel();
    let listener = Arc::new(Collect {
        changes: Mutex::new(changes),
    });
    (listener, snapshots)
}

/// The next snapshot that passes `done`; each snapshot before it goes to
/// `seen` first, so a test keeps the replies that it drained.
fn until(
    changes: &Receiver<Snapshot>,
    seen: &mut impl FnMut(&Snapshot),
    done: impl Fn(&Snapshot) -> bool,
) -> Snapshot {
    loop {
        let snapshot = changes
            .recv_timeout(LOAD_MARGIN)
            .expect("the snapshot of the change");
        seen(&snapshot);
        if done(&snapshot) {
            return snapshot;
        }
    }
}

/// The next request of the client, `providers.list` included, which
/// `stub::next_text` passes over.
fn next_request(ws: &mut WebSocket<TcpStream>) -> Option<Json> {
    loop {
        match ws.read() {
            Ok(Message::Text(text)) => return Some(decode(&text).unwrap()),
            Ok(_) => continue,
            Err(_) => return None,
        }
    }
}

fn text<'a>(frame: &'a Json, key: &str) -> &'a str {
    frame.get(key).and_then(Json::as_str).unwrap()
}

/// The record of `s1` under a Hub: a thread of `p0` in a project, pinned,
/// snoozed, and unread.
const RECORD: &str = r#"{"session":"s1","owner":{"id":"u1","name":"ada"},"project":"helyx","title":"fix the build","labels":["ci","urgent"],"visibility":"hub","archived":false,"created_at":5,"updated_at":9,"cwd":"/r","model":"anthropic/opus","prompt":"the prompt","active_at":8,"parent":{"session":"p0","kind":"thread"},"status":"running","pinned":true,"snoozed_until":100,"settled_at":null,"archived_at":null,"last_read_seq":7,"inbox":"working","unread":true}"#;

const PROVIDERS: &str = r#"{"providers":[{"id":"fake","kind":"api","available":true,"models":["echo"]},{"id":"anthropic","kind":"harness","available":true,"models":["opus"],"model_info":[{"id":"opus","display_name":"Opus","billing":"subscription","context_window":200000,"effort_levels":["low","high"],"default_effort":"high"}]}]}"#;

/// The result of the stub for one request, or the code of its error.
fn result(op: &str, params: &Json) -> Result<String, &'static str> {
    let cwd = params.get("cwd").and_then(Json::as_str);
    Ok(match op {
        "records.subscribe" => format!(r#"{{"records":[{RECORD}],"more":false}}"#),
        "sessions.saved" => r#"{"items":[],"next":null}"#.into(),
        "providers.list" => PROVIDERS.into(),
        "worktrees.list" => r#"{"worktrees":[{"path":"/r","branch":"main","head":"abc","dirty":2,"ahead":1,"behind":null},{"path":"/w","branch":null,"head":null,"dirty":0,"ahead":null,"behind":null}]}"#.into(),
        "git.diff" => r#"{"diff":"diff --git a b","truncated":false,"files":[{"path":"a","status":"modified","added":1,"removed":2}]}"#.into(),
        "git.commit" => r#"{"sha":"c0ffee"}"#.into(),
        "git.push" if cwd == Some("/bad") => return Err("failed"),
        "git.push" => r#"{"output":"pushed"}"#.into(),
        "sessions.search" => r#"{"items":[{"id":"s2","cwd":"/r","model":"m/x","mtime":3,"snippet":"the hit"}]}"#.into(),
        "session.aside" => r#"{"text":"by the way"}"#.into(),
        "session.handoff" => r#"{"prompt":"go on","source_session":"s1"}"#.into(),
        "checkpoints.list" => r#"{"checkpoints":[{"turn_id":"t1","ref":"refs/helyx/checkpoints/s1/t1","sha":"abc","created_at":42}]}"#.into(),
        "checkpoints.diff" => r#"{"diff":"d","truncated":true}"#.into(),
        "checkpoints.restore" => r#"{"restored":true,"turn_id":"t1"}"#.into(),
        "voice.transcribe" => r#"{"text":"hello"}"#.into(),
        "session.organize" => format!(r#"{{"record":{RECORD}}}"#),
        _ => "{}".into(),
    })
}

/// A Hub server: it answers each request with `result`, and hands the op and
/// the params of each to the test, until the socket ends.
fn hub(
    requests: Sender<(String, Json)>,
) -> (helyx_client_net::Server, std::thread::JoinHandle<()>) {
    stub::one(move |mut ws| {
        stub::welcome(&mut ws, "tok-q4");
        while let Some(frame) = next_request(&mut ws) {
            let id = text(&frame, "id").to_owned();
            let op = text(&frame, "op").to_owned();
            let params = frame.get("params").cloned().unwrap_or(Json::Null);
            let reply = match result(&op, &params) {
                Ok(result) => {
                    format!(r#"{{"type":"res","id":"{id}","ok":true,"result":{result}}}"#)
                }
                Err(code) => format!(
                    r#"{{"type":"res","id":"{id}","ok":false,"error":{{"code":"{code}","text":"no"}}}}"#
                ),
            };
            let _ = requests.send((op, params));
            if ws.send(Message::text(reply)).is_err() {
                return;
            }
        }
    })
}

fn connect(server: &helyx_client_net::Server, listener: Arc<Collect>) -> Arc<Connection> {
    let (address, port, token) = server.local_parts().unwrap();
    Connection::new(address.to_string(), port, token.to_owned(), listener).unwrap()
}

fn json(text: &str) -> Json {
    decode(text).unwrap()
}

#[test]
fn the_snapshot_carries_the_inbox_the_providers_and_the_worktrees() {
    let (listener, snapshots) = listener();
    let (requests, _seen) = channel();
    let (server, stub) = hub(requests);
    let connection = connect(&server, listener);
    let mut ignore = |_: &Snapshot| {};
    let first = until(&snapshots, &mut ignore, |snapshot| {
        !snapshot.records.is_empty() && !snapshot.providers.is_empty()
    });
    // The record keeps its Hub fields and its inbox.
    let record = &first.records[0];
    assert_eq!(record.project, Some("helyx".into()));
    assert_eq!(record.labels, vec!["ci".to_owned(), "urgent".to_owned()]);
    assert!(!record.archived);
    assert_eq!((record.created_at, record.updated_at), (5, 9));
    assert_eq!(record.owner, "ada");
    assert_eq!(record.parent, Some("p0".into()));
    assert_eq!(record.parent_kind, Some(ParentKind::Thread));
    assert_eq!(
        record.inbox,
        Inbox {
            pinned: true,
            snoozed_until: Some(100),
            settled_at: None,
            archived_at: None,
            last_read_seq: 7,
            state: InboxState::Working,
            unread: true,
        }
    );
    // The test provider is never offered; the other keeps its model info.
    let ids: Vec<&str> = first.providers.iter().map(|p| p.id.as_str()).collect();
    assert_eq!(ids, vec!["anthropic"]);
    let provider = &first.providers[0];
    assert!(provider.harness && provider.available);
    assert_eq!(provider.models, vec!["opus".to_owned()]);
    let info = &provider.model_info[0];
    assert_eq!(
        (
            info.id.as_str(),
            info.display_name.as_str(),
            info.subscription
        ),
        ("opus", "Opus", true)
    );
    assert_eq!(info.context_window, Some(200_000));
    assert_eq!(
        info.effort_levels,
        vec!["low".to_owned(), "high".to_owned()]
    );
    assert_eq!(info.default_effort, Some("high".into()));
    // A server that sends no `legacy` gives a current model.
    assert!(!info.legacy);
    // The worktrees of a folder, with no request line.
    connection.list_worktrees("/r".into()).unwrap();
    let listed = until(&snapshots, &mut ignore, |snapshot| {
        snapshot.worktrees.len() == 2
    });
    assert_eq!(
        listed.worktrees,
        vec![
            Worktree {
                path: "/r".into(),
                branch: Some("main".into()),
                head: Some("abc".into()),
                dirty: 2,
                ahead: Some(1),
                behind: None,
            },
            Worktree {
                path: "/w".into(),
                branch: None,
                head: None,
                dirty: 0,
                ahead: None,
                behind: None,
            },
        ]
    );
    assert!(
        (listed.requests.iter()).all(|line| line.op != "worktrees.list"),
        "a worktrees list has no request line"
    );
    drop(connection);
    stub.join().unwrap();
}

#[test]
fn each_operation_goes_on_the_wire_and_each_reply_comes_once() {
    let (listener, snapshots) = listener();
    let (requests, seen) = channel();
    let (server, stub) = hub(requests);
    let connection = connect(&server, listener);
    let mut replies: Vec<WireReply> = vec![];
    let mut outcomes: HashMap<u64, SendOutcome> = HashMap::new();
    let mut keep = |snapshot: &Snapshot| replies.extend(snapshot.replies.iter().cloned());
    // The batch uses 15 of the 16 request slots. Wait for the last
    // welcome reply so neither startup request can displace the last push.
    until(&snapshots, &mut keep, |snapshot| {
        !snapshot.records.is_empty() && !snapshot.providers.is_empty()
    });

    let c = &connection;
    let sends = vec![
        c.set_model_with_effort("s1".into(), "anthropic/opus".into(), Some("high".into()))
            .unwrap(),
        c.set_mode(
            "s1".into(),
            Some(PermissionMode::AutoAcceptEdits),
            Some(InteractionMode::Plan),
        )
        .unwrap(),
        c.organize_session("s1".into(), OrganizeAction::Snooze { until: 100 })
            .unwrap(),
        c.organize_session("s1".into(), OrganizeAction::MarkRead { seq: Some(7) })
            .unwrap(),
        c.git_diff("/r".into(), DiffScope::Branch, Some("main".into()))
            .unwrap(),
        c.git_commit("/r".into(), "fix".into(), Some(vec!["a".into()]))
            .unwrap(),
        c.git_push("/r".into()).unwrap(),
        c.search_sessions("the hit".into(), None, Some(5)).unwrap(),
        c.aside("s1".into(), "why?".into(), None).unwrap(),
        c.handoff(
            "s1".into(),
            Some("ship it".into()),
            Some("anthropic/opus".into()),
        )
        .unwrap(),
        c.checkpoints_list("s1".into()).unwrap(),
        c.checkpoints_diff("s1".into(), "t1".into(), None).unwrap(),
        c.checkpoints_restore("s1".into(), "t1".into()).unwrap(),
        c.voice_transcribe(
            "AAAA".into(),
            Transcribe {
                mime: Some("audio/mp4".into()),
                ..Transcribe::default()
            },
        )
        .unwrap(),
    ];
    let failed = c.git_push("/bad".into()).unwrap();
    // Each send has its own number, in order.
    assert_eq!(sends, (1..=14).collect::<Vec<u64>>());
    assert_eq!(failed, 15);
    while !settled(&outcomes, 15) {
        let snapshot = snapshots
            .recv_timeout(LOAD_MARGIN)
            .expect("the snapshot of the change");
        replies.extend(snapshot.replies.iter().cloned());
        for outcome in snapshot.outcomes {
            outcomes.insert(outcome.send, outcome.outcome);
        }
    }

    // Every send but the refused push is `ok`.
    for send in &sends {
        assert_eq!(outcomes[send], SendOutcome::Ok, "send {send}");
    }
    assert!(matches!(outcomes[&failed], SendOutcome::Failed { .. }));

    // The ten replies of the git and helper ops, each once; the failed push
    // gives none.
    let expected = [
        WireReply::GitDiff {
            send: 5,
            diff: "diff --git a b".into(),
            truncated: false,
            files: vec![GitFile {
                path: "a".into(),
                status: "modified".into(),
                added: Some(1),
                removed: Some(2),
            }],
        },
        WireReply::GitCommit {
            sha: "c0ffee".into(),
        },
        WireReply::GitPush {
            output: "pushed".into(),
        },
        WireReply::SessionsSearch {
            hits: vec![SearchHit {
                id: "s2".into(),
                cwd: "/r".into(),
                model: "m/x".into(),
                mtime: 3,
                snippet: "the hit".into(),
            }],
        },
        WireReply::Aside {
            text: "by the way".into(),
        },
        WireReply::Handoff {
            prompt: "go on".into(),
            source_session: "s1".into(),
        },
        WireReply::CheckpointsList {
            send: 11,
            checkpoints: vec![Checkpoint {
                turn_id: "t1".into(),
                ref_name: "refs/helyx/checkpoints/s1/t1".into(),
                sha: "abc".into(),
                created_at: 42,
            }],
        },
        WireReply::CheckpointsDiff {
            send: 12,
            diff: "d".into(),
            truncated: true,
        },
        WireReply::CheckpointsRestore {
            turn_id: "t1".into(),
        },
        WireReply::Transcript {
            text: "hello".into(),
        },
    ];
    assert_eq!(replies.len(), expected.len(), "{replies:?}");
    for reply in &expected {
        assert!(replies.contains(reply), "{reply:?} in {replies:?}");
    }

    // A later change carries no reply again.
    connection.list_worktrees("/r".into()).unwrap();
    let next = until(&snapshots, &mut |_| {}, |snapshot| {
        !snapshot.worktrees.is_empty()
    });
    assert!(next.replies.is_empty());

    // The params that went on the wire.
    let wire: Vec<(String, Json)> = seen.try_iter().collect();
    let params = |op: &str| -> Vec<Json> {
        (wire.iter())
            .filter(|(name, _)| name == op)
            .map(|(_, params)| params.clone())
            .collect()
    };
    assert_eq!(
        params("set_model"),
        vec![json(
            r#"{"session":"s1","model":"anthropic/opus","effort":"high"}"#
        )]
    );
    assert_eq!(
        params("set_mode"),
        vec![json(
            r#"{"session":"s1","permission_mode":"auto_accept_edits","interaction_mode":"plan"}"#
        )]
    );
    assert_eq!(
        params("session.organize"),
        vec![
            json(r#"{"session":"s1","action":"snooze","snoozed_until":100}"#),
            json(r#"{"session":"s1","action":"mark_read","seq":7}"#),
        ]
    );
    assert_eq!(
        params("git.diff"),
        vec![json(r#"{"cwd":"/r","scope":"branch","base":"main"}"#)]
    );
    assert_eq!(
        params("git.commit"),
        vec![json(r#"{"cwd":"/r","message":"fix","paths":["a"]}"#)]
    );
    assert_eq!(
        params("git.push"),
        vec![json(r#"{"cwd":"/r"}"#), json(r#"{"cwd":"/bad"}"#)]
    );
    assert_eq!(
        params("sessions.search"),
        vec![json(r#"{"query":"the hit","limit":5}"#)]
    );
    assert_eq!(
        params("session.aside"),
        vec![json(r#"{"session":"s1","text":"why?"}"#)]
    );
    assert_eq!(
        params("session.handoff"),
        vec![json(
            r#"{"session":"s1","goal":"ship it","model":"anthropic/opus"}"#
        )]
    );
    assert_eq!(
        params("checkpoints.diff"),
        vec![json(r#"{"session":"s1","from":"t1"}"#)]
    );
    assert_eq!(
        params("checkpoints.restore"),
        vec![json(r#"{"session":"s1","turn_id":"t1"}"#)]
    );
    assert_eq!(
        params("voice.transcribe"),
        vec![json(r#"{"audio":"AAAA","mime":"audio/mp4"}"#)]
    );
    drop(connection);
    stub.join().unwrap();
}

/// Whether `outcomes` holds a settled outcome of each send from 1 to `last`.
fn settled(outcomes: &HashMap<u64, SendOutcome>, last: u64) -> bool {
    (1..=last).all(|send| matches!(outcomes.get(&send), Some(o) if *o != SendOutcome::Pending))
}

#[test]
fn a_start_with_a_worktree_sends_its_branch_and_base() {
    let (listener, snapshots) = listener();
    let (requests, seen) = channel();
    let (server, stub) = hub(requests);
    let connection = connect(&server, listener);
    until(&snapshots, &mut |_| {}, |snapshot| {
        !snapshot.records.is_empty()
    });
    let send = connection
        .start_session_with(
            "/r".into(),
            Some("anthropic/opus".into()),
            Some(NewWorktree {
                branch: "fix-ci".into(),
                base: Some("main".into()),
                start_from_origin: false,
            }),
            PermissionMode::Supervised,
            Some("high".into()),
        )
        .unwrap();
    until(&snapshots, &mut |_| {}, |snapshot| {
        (snapshot.outcomes.iter()).any(|o| o.send == send && o.outcome != SendOutcome::Pending)
    });
    let start = (seen.try_iter())
        .find(|(op, _)| op == "start")
        .map(|(_, params)| params)
        .unwrap();
    assert_eq!(
        start,
        json(
            r#"{"cwd":"/r","model":"anthropic/opus","permission_mode":"supervised","effort":"high","worktree":{"branch":"fix-ci","base":"main"}}"#
        )
    );
    drop(connection);
    stub.join().unwrap();
}

#[test]
fn an_input_that_the_server_does_not_take_is_refused_before_it_goes() {
    let (listener, _snapshots) = listener();
    // No connection opens: the port is closed.
    let connection =
        Connection::new("127.0.0.1".into(), closed_port(), "tok".into(), listener).unwrap();
    let refused = |result: Result<u64, NetError>| result.unwrap_err().to_string();
    assert_eq!(
        refused(connection.set_model_with_effort(
            "s1".into(),
            "anthropic/opus".into(),
            Some("NOT AN EFFORT".into())
        )),
        "the effort must be 1 to 32 bytes of a-z, 0-9, '_', and '-'"
    );
    assert!(
        connection
            .git_diff("/r".into(), DiffScope::Uncommitted, Some("main".into()))
            .is_err()
    );
    assert!(
        connection
            .git_commit("/r".into(), " ".into(), None)
            .is_err()
    );
    assert!(connection.search_sessions(" ".into(), None, None).is_err());
    assert!(
        connection
            .search_sessions("q".into(), None, Some(1_000))
            .is_err()
    );
    assert!(
        connection
            .voice_transcribe(String::new(), Transcribe::default())
            .is_err()
    );
    assert!(
        connection
            .checkpoints_diff("s1".into(), "refs/helyx/checkpoints/s2/t1".into(), None)
            .is_err()
    );
}

/// A port of the loopback with no listener.
fn closed_port() -> u16 {
    let listener = TcpListener::bind("127.0.0.1:0").unwrap();
    listener.local_addr().unwrap().port()
}

#[test]
fn a_local_connection_tries_its_fallback_route() {
    let (listener, snapshots) = listener();
    let (requests, _seen) = channel();
    let (server, stub) = hub(requests);
    let (_, port, token) = server.local_parts().unwrap();
    // The address of the server is closed; its fallback is the stub.
    let connection = Connection::new_with_fallbacks(
        "127.0.0.1".into(),
        closed_port(),
        token.to_owned(),
        vec![Route {
            host: "127.0.0.1".into(),
            port,
        }],
        listener,
    )
    .unwrap();
    let first = until(&snapshots, &mut |_| {}, |snapshot| {
        !snapshot.records.is_empty()
    });
    assert_eq!(first.line, "connected");
    drop(connection);
    stub.join().unwrap();
}

#[test]
fn a_paired_connection_tries_its_fallback_route() {
    let name = "phone";
    let key = helyx_client_core::key::Key::generate();
    let public = key.public_key();
    let pin = stub::pin();
    let (listener, snapshots) = listener();
    let (port, stub_thread) = stub::tls_one(move |mut ws| {
        stub::paired(&mut ws, &pin, name, &public);
        // The records subscription of the welcome, refused as on a server
        // with no Hub, then read until the socket ends.
        let records = stub::next_text(&mut ws);
        let id = text(&decode(&records).unwrap(), "id").to_owned();
        ws.send(Message::text(format!(
            r#"{{"type":"res","id":"{id}","ok":false,"error":{{"code":"unknown_op","text":"no Hub"}}}}"#
        )))
        .unwrap();
        while ws.read().is_ok() {}
    });
    // The saved state names a closed port; the fallback is the stub.
    let state = stub::state(closed_port(), name, key);
    let connection = Connection::paired_with_fallbacks(
        state.to_bytes(),
        vec![Route {
            host: "127.0.0.1".into(),
            port,
        }],
        listener,
    )
    .unwrap();
    until(&snapshots, &mut |_| {}, |snapshot| {
        snapshot.line == "connected"
    });
    drop(connection);
    stub_thread.join().unwrap();
}

#[test]
fn a_fallback_route_with_no_host_is_refused() {
    let (listener, _snapshots) = listener();
    let refused = Connection::new_with_fallbacks(
        "127.0.0.1".into(),
        1,
        "tok".into(),
        vec![Route {
            host: " ".into(),
            port: 2,
        }],
        listener,
    )
    .err()
    .unwrap();
    assert_eq!(refused.to_string(), "a fallback route has no host");
}
