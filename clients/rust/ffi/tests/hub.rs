//! The Hub surface of the bindings, proven without Swift against the stub
//! server of the network layer: inbox, providers, worktrees, wire ops/replies,
//! input validation, and fallback routes.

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
use std::thread::JoinHandle;
use std::time::{Duration, Instant};
use tungstenite::{Message, WebSocket};

const LOAD_MARGIN: Duration = Duration::from_secs(10);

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

type HubConn = (
    Arc<Connection>,
    Watch,
    Receiver<(String, Json)>,
    JoinHandle<()>,
);

#[track_caller]
fn connect_hub() -> HubConn {
    let (listener, watch) = Watch::pair();
    let (requests, seen) = channel();
    let (server, stub) = hub(requests);
    let (address, port, token) = server.local_parts().unwrap();
    let conn = Connection::new(address.to_string(), port, token.to_owned(), listener).unwrap();
    (conn, watch, seen, stub)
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

fn json(raw: &str) -> Json {
    decode(raw).unwrap()
}

fn closed_port() -> u16 {
    TcpListener::bind("127.0.0.1:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

const RECORD: &str = r#"{"session":"s1","owner":{"id":"u1","name":"ada"},"project":"helyx","title":"fix the build","labels":["ci","urgent"],"visibility":"hub","archived":false,"created_at":5,"updated_at":9,"cwd":"/r","model":"anthropic/opus","prompt":"the prompt","active_at":8,"parent":{"session":"p0","kind":"thread"},"status":"running","pinned":true,"snoozed_until":100,"settled_at":null,"archived_at":null,"last_read_seq":7,"inbox":"working","unread":true}"#;

const PROVIDERS: &str = r#"{"providers":[{"id":"fake","kind":"api","available":true,"models":["echo"]},{"id":"anthropic","kind":"harness","available":true,"models":["opus"],"model_info":[{"id":"opus","display_name":"Opus","billing":"unknown","context_window":200000,"effort_levels":["low","high"],"default_effort":"high"}]}]}"#;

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

fn hub(requests: Sender<(String, Json)>) -> (helyx_client_net::Server, JoinHandle<()>) {
    stub::one(move |mut ws| {
        stub::welcome(&mut ws, "tok-q4");
        while let Some(frame) = next_request(&mut ws) {
            let id = text(&frame, "id").to_owned();
            let op = text(&frame, "op").to_owned();
            let params = frame.get("params").cloned().unwrap_or(Json::Null);
            let reply = match result(&op, &params) {
                Ok(body) => format!(r#"{{"type":"res","id":"{id}","ok":true,"result":{body}}}"#),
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

#[test]
fn snapshot_inbox_providers_worktrees_and_start() {
    let (conn, watch, seen, stub) = connect_hub();
    let first = watch.until(|snap| !snap.records.is_empty() && !snap.providers.is_empty());

    let r = &first.records[0];
    assert_eq!(
        (
            r.project.as_deref(),
            r.archived,
            r.created_at,
            r.updated_at,
            r.owner.as_str(),
            r.parent.as_deref(),
            r.parent_kind,
        ),
        (
            Some("helyx"),
            false,
            5,
            9,
            "ada",
            Some("p0"),
            Some(ParentKind::Thread),
        )
    );
    assert_eq!(r.labels, ["ci", "urgent"]);
    assert_eq!(
        r.inbox,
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

    // The test provider is hidden; the remaining provider keeps its model info.
    let ids: Vec<&str> = first.providers.iter().map(|p| p.id.as_str()).collect();
    assert_eq!(ids, ["anthropic"]);
    let provider = &first.providers[0];
    assert!(provider.harness && provider.available);
    assert_eq!(provider.models, ["opus"]);
    let info = &provider.model_info[0];
    assert_eq!(
        (
            info.id.as_str(),
            info.display_name.as_str(),
            info.billing,
            info.context_window,
            info.default_effort.as_deref(),
            info.legacy,
        ),
        (
            "opus",
            "Opus",
            helyx_client_ffi::Billing::Unknown,
            Some(200_000),
            Some("high"),
            false
        )
    );
    assert_eq!(info.effort_levels, ["low", "high"]);

    // Worktrees list arrives with no request line.
    conn.list_worktrees("/r".into()).unwrap();
    let listed = watch.until(|snap| snap.worktrees.len() == 2);
    assert_eq!(
        listed.worktrees,
        [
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
        listed
            .requests
            .iter()
            .all(|line| line.op != "worktrees.list"),
        "a worktrees list has no request line"
    );

    // Starting a session with a new worktree sends its branch and base.
    let send = conn
        .start_session_with(
            Some("/r".into()),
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
    watch.until(|snap| {
        snap.outcomes
            .iter()
            .any(|o| o.send == send && o.outcome != SendOutcome::Pending)
    });
    let start = seen
        .try_iter()
        .find(|(op, _)| op == "start")
        .map(|(_, params)| params)
        .unwrap();
    assert_eq!(
        start,
        json(
            r#"{"cwd":"/r","model":"anthropic/opus","permission_mode":"supervised","effort":"high","worktree":{"branch":"fix-ci","base":"main"}}"#
        )
    );
    drop(conn);
    stub.join().unwrap();
}

#[test]
fn each_operation_goes_on_the_wire_and_each_reply_comes_once() {
    let (conn, watch, seen, stub) = connect_hub();
    let mut replies: Vec<WireReply> = Vec::new();
    let mut outcomes: HashMap<u64, SendOutcome> = HashMap::new();
    // Wait for welcome replies so startup requests do not displace the 15-op batch.
    watch.until(|snap| {
        replies.extend(snap.replies.iter().cloned());
        !snap.records.is_empty() && !snap.providers.is_empty()
    });

    let sends = [
        conn.set_model_with_effort("s1".into(), "anthropic/opus".into(), Some("high".into()))
            .unwrap(),
        conn.set_mode(
            "s1".into(),
            Some(PermissionMode::AutoAcceptEdits),
            Some(InteractionMode::Plan),
        )
        .unwrap(),
        conn.organize_session("s1".into(), OrganizeAction::Snooze { until: 100 })
            .unwrap(),
        conn.organize_session("s1".into(), OrganizeAction::MarkRead { seq: Some(7) })
            .unwrap(),
        conn.git_diff("/r".into(), DiffScope::Branch, Some("main".into()))
            .unwrap(),
        conn.git_commit("/r".into(), "fix".into(), Some(vec!["a".into()]))
            .unwrap(),
        conn.git_push("/r".into()).unwrap(),
        conn.search_sessions("the hit".into(), None, Some(5))
            .unwrap(),
        conn.aside("s1".into(), "why?".into(), None).unwrap(),
        conn.handoff(
            "s1".into(),
            Some("ship it".into()),
            Some("anthropic/opus".into()),
        )
        .unwrap(),
        conn.checkpoints_list("s1".into()).unwrap(),
        conn.checkpoints_diff("s1".into(), "t1".into(), None)
            .unwrap(),
        conn.checkpoints_restore("s1".into(), "t1".into()).unwrap(),
        conn.voice_transcribe(
            "AAAA".into(),
            Transcribe {
                mime: Some("audio/mp4".into()),
                ..Transcribe::default()
            },
        )
        .unwrap(),
    ];
    let failed = conn.git_push("/bad".into()).unwrap();
    assert!(sends.iter().copied().eq(1..=14), "sends={sends:?}");
    assert_eq!(failed, 15);

    watch.until(|snap| {
        replies.extend(snap.replies.iter().cloned());
        for o in &snap.outcomes {
            outcomes.insert(o.send, o.outcome.clone());
        }
        (1..=15).all(|id| matches!(outcomes.get(&id), Some(o) if *o != SendOutcome::Pending))
    });

    for send in sends {
        assert_eq!(outcomes[&send], SendOutcome::Ok, "send {send}");
    }
    assert!(matches!(outcomes[&failed], SendOutcome::Failed { .. }));

    // The ten replies of the git and helper ops, each once; the failed push gives none.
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
                cwd: Some("/r".into()),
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
    conn.list_worktrees("/r".into()).unwrap();
    let next = watch.until(|snap| !snap.worktrees.is_empty());
    assert!(next.replies.is_empty());

    let wire: Vec<(String, Json)> = seen.try_iter().collect();
    let expected_wire: &[(&str, &[&str])] = &[
        (
            "set_model",
            &[r#"{"session":"s1","model":"anthropic/opus","effort":"high"}"#],
        ),
        (
            "set_mode",
            &[
                r#"{"session":"s1","permission_mode":"auto_accept_edits","interaction_mode":"plan"}"#,
            ],
        ),
        (
            "session.organize",
            &[
                r#"{"session":"s1","action":"snooze","snoozed_until":100}"#,
                r#"{"session":"s1","action":"mark_read","seq":7}"#,
            ],
        ),
        (
            "git.diff",
            &[r#"{"cwd":"/r","scope":"branch","base":"main"}"#],
        ),
        (
            "git.commit",
            &[r#"{"cwd":"/r","message":"fix","paths":["a"]}"#],
        ),
        ("git.push", &[r#"{"cwd":"/r"}"#, r#"{"cwd":"/bad"}"#]),
        ("sessions.search", &[r#"{"query":"the hit","limit":5}"#]),
        ("session.aside", &[r#"{"session":"s1","text":"why?"}"#]),
        (
            "session.handoff",
            &[r#"{"session":"s1","goal":"ship it","model":"anthropic/opus"}"#],
        ),
        ("checkpoints.diff", &[r#"{"session":"s1","from":"t1"}"#]),
        (
            "checkpoints.restore",
            &[r#"{"session":"s1","turn_id":"t1"}"#],
        ),
        (
            "voice.transcribe",
            &[r#"{"audio":"AAAA","mime":"audio/mp4"}"#],
        ),
    ];
    for &(op, expected_params) in expected_wire {
        let got: Vec<Json> = wire
            .iter()
            .filter(|(name, _)| name == op)
            .map(|(_, params)| params.clone())
            .collect();
        let want: Vec<Json> = expected_params.iter().copied().map(json).collect();
        assert_eq!(got, want, "wire params for {op}");
    }
    drop(conn);
    stub.join().unwrap();
}

#[test]
fn invalid_inputs_and_empty_fallback_host_are_refused() {
    let (listener, _watch) = Watch::pair();
    let refused = Connection::new_with_fallbacks(
        "127.0.0.1".into(),
        1,
        "tok".into(),
        vec![Route {
            host: " ".into(),
            port: 2,
        }],
        listener.clone(),
    )
    .err()
    .unwrap();
    assert_eq!(refused.to_string(), "a fallback route has no host");

    // No connection opens: the port is closed.
    let conn = Connection::new("127.0.0.1".into(), closed_port(), "tok".into(), listener).unwrap();
    let effort_err = conn
        .set_model_with_effort(
            "s1".into(),
            "anthropic/opus".into(),
            Some("NOT AN EFFORT".into()),
        )
        .unwrap_err();
    assert_eq!(
        effort_err.to_string(),
        "the effort must be 1 to 32 bytes of a-z, 0-9, '_', and '-'"
    );
    let refused_ops: [Result<u64, NetError>; 6] = [
        conn.git_diff("/r".into(), DiffScope::Uncommitted, Some("main".into())),
        conn.git_commit("/r".into(), " ".into(), None),
        conn.search_sessions(" ".into(), None, None),
        conn.search_sessions("q".into(), None, Some(1_000)),
        conn.voice_transcribe(String::new(), Transcribe::default()),
        conn.checkpoints_diff("s1".into(), "refs/helyx/checkpoints/s2/t1".into(), None),
    ];
    for (i, res) in refused_ops.into_iter().enumerate() {
        assert!(res.is_err(), "invalid input case {i} should be refused");
    }
}

#[test]
fn local_and_paired_connections_try_fallback_routes() {
    // Local connection: primary port is closed; fallback reaches the Hub stub.
    let (listener, watch) = Watch::pair();
    let (requests, _seen) = channel();
    let (server, stub) = hub(requests);
    let (_, port, token) = server.local_parts().unwrap();
    let conn = Connection::new_with_fallbacks(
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
    let first = watch.until(|s| !s.records.is_empty());
    assert_eq!(first.line, "connected");
    drop(conn);
    stub.join().unwrap();

    // Paired connection: saved state names a closed port; fallback reaches the TLS stub.
    let name = "phone";
    let key = helyx_client_core::key::Key::generate();
    let public = key.public_key();
    let pin = stub::pin();
    let (listener, watch) = Watch::pair();
    let (port, stub_thread) = stub::tls_one(move |mut ws| {
        stub::paired(&mut ws, &pin, name, &public);
        let id = text(&json(&stub::next_text(&mut ws)), "id").to_owned();
        ws.send(Message::text(format!(
            r#"{{"type":"res","id":"{id}","ok":false,"error":{{"code":"unknown_op","text":"no Hub"}}}}"#
        )))
        .unwrap();
        while ws.read().is_ok() {}
    });
    let state = stub::state(closed_port(), name, key);
    let conn = Connection::paired_with_fallbacks(
        state.to_bytes(),
        vec![Route {
            host: "127.0.0.1".into(),
            port,
        }],
        listener,
    )
    .unwrap();
    watch.until(|s| s.line == "connected");
    drop(conn);
    stub_thread.join().unwrap();
}
