//! The operations of a host (`operation`): builder validation, schema params,
//! deadlines, in-flight request tracking, typed and custom reply decoding, and
//! lost replies (`docs/features/client-kit.md`, slice 2).

#[allow(unused)]
mod common;

use helyx_client_core::client::{Client, Next, Output, Refusal};
use helyx_client_core::frame::{
    Billing, CheckpointInfo, GitFile, ModelInfo, PairedPeer, Provider, ProviderReason, Reply,
    SearchHit, StartedWorktree, Worktree,
};
use helyx_client_core::handshake::Credential;
use helyx_client_core::json::{self, Json, REQUEST_BYTES, decode};
use helyx_client_core::operation::{
    DiffScope, FormAnswer, InteractionMode, Invalid, MAX_ANSWER_BYTES, MAX_ASIDE_BYTES,
    MAX_AUDIO_BASE64_BYTES, MAX_CUSTOM_DEADLINE, MAX_CWD_BYTES, MAX_EFFORT_BYTES, MAX_LIMIT,
    MAX_MODEL_BYTES, MAX_OP_BYTES, MAX_PARAMS_DEPTH, MAX_PARAMS_VALUES, MAX_PEER_NAME_BYTES,
    MAX_QUERY_BYTES, MAX_SEARCH_LIMIT, MAX_TEXT_BYTES, NewWorktree, Operation, Organize,
    PermissionMode, Saved, Transcribe, approval_answer, deadline, form_answer,
};
use serde_json::{Value, json};
use std::time::Duration;

const CHALLENGE: &str =
    r#"{"type":"challenge","nonce":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}"#;
const WELCOME: &str = r#"{"type":"welcome","protocol":1}"#;

/// Decoded outbound frames among `outputs`.
fn sent(outputs: &[Output]) -> Vec<Json> {
    outputs
        .iter()
        .filter_map(|o| match o {
            Output::Send(text) => Some(decode(text).unwrap()),
            _ => None,
        })
        .collect()
}

/// Complete the handshake of a new connection on `client`.
fn welcomed(client: &mut Client) -> Vec<Output> {
    client.connect(Credential::none());
    let hello = client.receive(CHALLENGE).unwrap();
    assert_eq!(
        sent(&hello)[0].get("type").and_then(Json::as_str),
        Some("hello")
    );
    let outputs = client.receive(WELCOME).unwrap();
    assert_eq!(outputs[0], Output::Welcome);
    outputs
}

/// A fresh client past the handshake.
fn ready_client() -> Client {
    let mut client = Client::new();
    welcomed(&mut client);
    client
}

/// Perform `op` on `client` and decode the matching reply frame.
#[track_caller]
fn exchange_on(
    client: &mut Client,
    op: Operation,
    mut frame: Value,
) -> Result<Reply, (String, String)> {
    let op_name = op.name().to_owned();
    let (id, _) = client.perform(op).unwrap();
    frame["type"] = json!("res");
    frame["id"] = json!(id);
    let mut outputs = client
        .receive(&frame.to_string())
        .unwrap_or_else(|e| panic!("{op_name} ({id}): {e:?}"));
    assert!(client.outstanding().is_empty(), "{op_name} ({id})");
    assert_eq!(outputs.len(), 1, "{op_name} ({id}): {outputs:?}");
    match outputs.pop().unwrap() {
        Output::Reply { id: got, result } => {
            assert_eq!(got, id, "{op_name}");
            result
        }
        other => panic!("{op_name} ({id}): expected reply, got {other:?}"),
    }
}

#[track_caller]
fn reply_ok(client: &mut Client, op: Operation, result: Value) -> Reply {
    exchange_on(client, op, json!({"ok": true, "result": result})).unwrap()
}

#[track_caller]
fn reply_err(client: &mut Client, op: Operation, code: &str, text: &str) -> (String, String) {
    let frame = json!({"ok": false, "error": {"code": code, "text": text}});
    exchange_on(client, op, frame).unwrap_err()
}

/// Perform `op` on a fresh welcomed client and assert `frame` breaks the wire.
#[track_caller]
fn reply_break(op: Operation, mut frame: Value) {
    let mut client = ready_client();
    let (id, _) = client.perform(op).unwrap();
    frame["type"] = json!("res");
    frame["id"] = json!(id);
    assert!(client.receive(&frame.to_string()).is_err(), "{frame}");
}

/// A JSON object nested `depth` levels deep, counting the outer object.
fn nested_object(depth: usize) -> Json {
    (1..depth).fold(Json::Object(vec![]), |inner, _| {
        Json::Object(vec![("k".into(), inner)])
    })
}

#[test]
fn each_operation_gives_the_params_of_the_schema() {
    use Operation as Op;

    let check = |op: Operation, name: &str, params: &str| {
        assert_eq!(op.name(), name);
        let want: Value = serde_json::from_str(params).unwrap();
        // Only session-scoped operations expose `session()`.
        assert_eq!(
            op.session(),
            want.get("session").and_then(Value::as_str),
            "{name}"
        );
        assert_eq!(common::s(&op.params()), want, "{name}");
    };

    // Ops sharing identical wire param shapes.
    for (name, op) in [
        ("prompt", Op::prompt("s1", "hi")),
        ("steer", Op::steer("s1", "hi")),
        ("follow_up", Op::follow_up("s1", "hi")),
    ] {
        check(op.unwrap(), name, r#"{"session":"s1","text":"hi"}"#);
    }
    for (name, op) in [
        ("abort", Op::abort("s1")),
        ("stop", Op::stop("s1")),
        // Empty instructions omit `text`, so the server default holds.
        ("compact", Op::compact("s1", "").unwrap()),
        ("checkpoints.list", Op::checkpoints_list("s1")),
        (
            "session.handoff",
            Op::session_handoff("s1", None, None).unwrap(),
        ),
    ] {
        check(op, name, r#"{"session":"s1"}"#);
    }
    for (name, op) in [
        ("start", Op::start(Some("/r"), None)),
        ("resume", Op::resume_folder("/r")),
        ("worktrees.list", Op::worktrees_list("/r")),
        ("git.push", Op::git_push("/r")),
    ] {
        check(op.unwrap(), name, r#"{"cwd":"/r"}"#);
    }
    for (name, op) in [
        ("start", Op::start(None, None).unwrap()),
        ("sessions.saved", Op::saved(Saved::default()).unwrap()),
        ("providers.list", Op::providers_list()),
        ("pair.list", Op::pair_list()),
    ] {
        check(op, name, "{}");
    }

    // Absent modes stay unchanged on the server.
    for (perm, inter, want) in [
        (
            Some(PermissionMode::AutoAcceptEdits),
            Some(InteractionMode::Plan),
            r#"{"session":"s1","permission_mode":"auto_accept_edits","interaction_mode":"plan"}"#,
        ),
        (
            None,
            Some(InteractionMode::Default),
            r#"{"session":"s1","interaction_mode":"default"}"#,
        ),
        (
            Some(PermissionMode::Supervised),
            None,
            r#"{"session":"s1","permission_mode":"supervised"}"#,
        ),
    ] {
        check(Op::set_mode("s1", perm, inter), "set_mode", want);
    }

    for (action, tail) in [
        (Organize::Pin, r#""pin""#),
        (Organize::Archive, r#""archive""#),
        (Organize::MarkRead(None), r#""mark_read""#),
        (Organize::MarkRead(Some(7)), r#""mark_read","seq":7"#),
        (
            Organize::Snooze(4_000_000_000),
            r#""snooze","snoozed_until":4000000000"#,
        ),
    ] {
        let params = format!(r#"{{"session":"s1","action":{tail}}}"#);
        check(
            Operation::session_organize("s1", action),
            "session.organize",
            &params,
        );
    }

    for (force, want) in [
        (false, r#"{"path":"/w"}"#),
        (true, r#"{"path":"/w","force":true}"#),
    ] {
        check(
            Op::worktrees_remove("/w", force).unwrap(),
            "worktrees.remove",
            want,
        );
    }

    // Remaining operations as `(op, "name {params}")`.
    let cases = [
        (
            Op::set_model("s1", "fake/echo").unwrap(),
            r#"set_model {"session":"s1","model":"fake/echo"}"#,
        ),
        (
            Op::set_model_with_effort("s1", "fake/echo", Some("high")).unwrap(),
            r#"set_model {"session":"s1","model":"fake/echo","effort":"high"}"#,
        ),
        (
            Op::compact("s1", "trim").unwrap(),
            r#"compact {"session":"s1","text":"trim"}"#,
        ),
        (
            Op::answer("s1", "a1", approval_answer(true)).unwrap(),
            r#"answer {"session":"s1","ask_id":"a1","answer":{"decision":"allow"}}"#,
        ),
        (
            Op::start(Some("/r"), Some("fake/echo")).unwrap(),
            r#"start {"cwd":"/r","model":"fake/echo"}"#,
        ),
        (
            Op::start(None, Some("fake/echo")).unwrap(),
            r#"start {"model":"fake/echo"}"#,
        ),
        (Op::resume("abc"), r#"resume {"id":"abc"}"#),
        (
            Op::saved(Saved {
                cwd: Some("/r".into()),
                after: Some("c1".into()),
                limit: Some(50),
            })
            .unwrap(),
            r#"sessions.saved {"cwd":"/r","after":"c1","limit":50}"#,
        ),
        (
            Op::voice_transcribe("AAAA", Transcribe::default()).unwrap(),
            r#"voice.transcribe {"audio":"AAAA"}"#,
        ),
        (
            Op::voice_transcribe(
                "AAAA",
                Transcribe {
                    mime: Some("audio/webm".into()),
                    language: Some("en".into()),
                    draft: Some("hi".into()),
                    cleanup_model: Some("openai/gpt-5-mini".into()),
                },
            )
            .unwrap(),
            r#"voice.transcribe {"audio":"AAAA","mime":"audio/webm","language":"en","draft":"hi",
                "cleanup_model":"openai/gpt-5-mini"}"#,
        ),
        (
            Op::start_worktree(
                "/r",
                None,
                NewWorktree {
                    branch: "one".into(),
                    ..NewWorktree::default()
                },
            )
            .unwrap(),
            r#"start {"cwd":"/r","worktree":{"branch":"one"}}"#,
        ),
        (
            Op::start_worktree(
                "/r",
                Some("fake/echo"),
                NewWorktree {
                    branch: "one".into(),
                    base: Some("main".into()),
                    start_from_origin: true,
                },
            )
            .unwrap(),
            r#"start {"cwd":"/r","model":"fake/echo",
                "worktree":{"branch":"one","base":"main","start_from_origin":true}}"#,
        ),
        (
            Op::git_diff("/r", DiffScope::Uncommitted, None).unwrap(),
            r#"git.diff {"cwd":"/r","scope":"uncommitted"}"#,
        ),
        (
            Op::git_diff("/r", DiffScope::Branch, Some("main")).unwrap(),
            r#"git.diff {"cwd":"/r","scope":"branch","base":"main"}"#,
        ),
        (
            Op::git_commit("/r", "fix", None).unwrap(),
            r#"git.commit {"cwd":"/r","message":"fix"}"#,
        ),
        (
            Op::git_commit("/r", "fix", Some(vec!["a.rs".into()])).unwrap(),
            r#"git.commit {"cwd":"/r","message":"fix","paths":["a.rs"]}"#,
        ),
        (
            Op::checkpoints_diff("s1", "t1", None).unwrap(),
            r#"checkpoints.diff {"session":"s1","from":"t1"}"#,
        ),
        (
            Op::checkpoints_diff("s1", "refs/helyx/checkpoints/s1/t1", Some("t2")).unwrap(),
            r#"checkpoints.diff {"session":"s1","from":"refs/helyx/checkpoints/s1/t1","to":"t2"}"#,
        ),
        (
            Op::checkpoints_restore("s1", "t1"),
            r#"checkpoints.restore {"session":"s1","turn_id":"t1"}"#,
        ),
        (
            Op::sessions_search("flaky test", Some("/repo"), Some(5)).unwrap(),
            r#"sessions.search {"query":"flaky test","cwd":"/repo","limit":5}"#,
        ),
        (
            Op::sessions_search("x", None, None).unwrap(),
            r#"sessions.search {"query":"x"}"#,
        ),
        (
            Op::session_aside("s1", "why?", Some("fake/echo")).unwrap(),
            r#"session.aside {"session":"s1","text":"why?","model":"fake/echo"}"#,
        ),
        (
            Op::session_handoff("s1", Some("the tests"), None).unwrap(),
            r#"session.handoff {"session":"s1","goal":"the tests"}"#,
        ),
        (
            Op::pair_create("client", "iphone_2").unwrap(),
            r#"pair.create {"kind":"client","name":"iphone_2"}"#,
        ),
        (
            Op::pair_revoke("client", "box").unwrap(),
            r#"pair.revoke {"kind":"client","name":"box"}"#,
        ),
    ];
    for (op, spec) in cases {
        let (name, params) = spec.split_once(' ').unwrap();
        check(op, name, params);
    }
}

#[test]
fn the_deadline_is_the_table_of_the_wire() {
    let cases = [
        ("prompt", Some(6_000)),
        ("steer", Some(6_000)),
        ("follow_up", Some(6_000)),
        ("answer", Some(6_000)),
        ("history", Some(6_000)),
        ("set_model", Some(6_000)),
        ("compact", Some(6_000)),
        ("sessions.search", Some(6_000)),
        ("pair.create", Some(6_000)),
        ("pair.list", Some(6_000)),
        ("pair.revoke", Some(6_000)),
        ("subscribe", Some(5_000)),
        // 10 s standalone, 15 s under a Hub: the client tracks the larger bound.
        ("sessions.saved", Some(15_000)),
        ("worktrees.list", Some(30_000)),
        ("session.aside", Some(35_000)),
        ("session.handoff", Some(35_000)),
        ("abort", Some(46_000)),
        ("git.diff", Some(65_000)),
        ("checkpoints.list", Some(70_000)),
        ("stop", Some(77_000)),
        ("git.push", Some(80_000)),
        ("worktrees.remove", Some(95_000)),
        ("git.commit", Some(95_000)),
        ("voice.transcribe", Some(155_000)),
        ("checkpoints.diff", Some(160_000)),
        ("checkpoints.restore", Some(220_000)),
        // The server bounds session open itself.
        ("start", None),
        ("resume", None),
    ];
    for (op, ms) in cases {
        assert_eq!(deadline(op), ms.map(Duration::from_millis), "{op}");
    }
}

#[test]
fn text_compact_model_ref_and_effort_inputs_are_checked() {
    // Message byte bound across prompt, steer, follow_up, and compact.
    let at = "a".repeat(MAX_TEXT_BYTES);
    let over = "a".repeat(MAX_TEXT_BYTES + 1);
    for build in [
        Operation::prompt,
        Operation::steer,
        Operation::follow_up,
        Operation::compact,
    ] {
        assert!(build("s1", &at).is_ok());
        assert_eq!(build("s1", &over), Err(Invalid::TextTooLarge));
    }
    // Multibyte UTF-8 counts raw bytes: 2,097,152 two-byte chars hit the bound.
    let mb = "é".repeat(MAX_TEXT_BYTES / 2);
    assert_eq!(mb.len(), MAX_TEXT_BYTES);
    assert!(Operation::prompt("s1", &mb).is_ok());
    assert_eq!(
        Operation::prompt("s1", &format!("{mb}é")),
        Err(Invalid::TextTooLarge)
    );
    assert_eq!(Invalid::TextTooLarge.text(), "the text is over 4 MiB");

    // Empty compact text omits instructions.
    assert_eq!(Operation::compact("s1", "").unwrap().text(), None);
    assert_eq!(
        Operation::compact("s1", "trim").unwrap().text(),
        Some("trim")
    );

    // Model refs count bytes and require non-empty `provider/model` with no whitespace/control.
    let model = |m: &str| Operation::set_model("s1", m);
    let at_model = format!("p/{}", "a".repeat(MAX_MODEL_BYTES - 2));
    assert_eq!(at_model.len(), MAX_MODEL_BYTES);
    assert!(model(&at_model).is_ok());
    assert_eq!(model(&format!("{at_model}a")), Err(Invalid::ModelRef));
    let mb_model = format!("p/{}", "é".repeat((MAX_MODEL_BYTES - 2) / 2));
    assert_eq!(mb_model.len(), MAX_MODEL_BYTES);
    assert!(model(&mb_model).is_ok());
    for bad in ["p/m x", "p/m\tx", "p/m\u{7}", "pm", "/m", "p/"] {
        assert_eq!(model(bad), Err(Invalid::ModelRef), "{bad:?}");
    }
    assert_eq!(
        Invalid::ModelRef.text(),
        "not a model ref: use provider/model"
    );

    // Effort bounds and charset; `None` matches `set_model`.
    let eff = |m, e| Operation::set_model_with_effort("s1", m, e);
    let at_effort = "x".repeat(MAX_EFFORT_BYTES);
    assert!(eff("p/m", Some(&at_effort)).is_ok());
    assert!(eff("p/m", Some("x_high-2")).is_ok());
    assert_eq!(eff("p/m", None), model("p/m"));
    let over_effort = format!("{at_effort}x");
    for bad in [over_effort.as_str(), "", "High", "lo w", "é"] {
        assert_eq!(eff("p/m", Some(bad)), Err(Invalid::Effort), "{bad:?}");
    }
    assert_eq!(eff("pm", Some("high")), Err(Invalid::ModelRef));
}

#[test]
fn answer_helpers_and_bounds_are_checked() {
    let ans = |value| Operation::answer("s1", "a1", value);
    let answer = form_answer(&[
        FormAnswer {
            selected: vec!["Yes".into()],
            other: None,
        },
        FormAnswer {
            selected: vec![],
            other: Some("Other".into()),
        },
        FormAnswer::default(),
    ]);
    assert_eq!(
        answer,
        decode(r#"{"answers":[{"selected":["Yes"]},{"other":"Other"},{}]}"#).unwrap()
    );
    assert_eq!(
        approval_answer(false),
        decode(r#"{"decision":"deny"}"#).unwrap()
    );
    assert!(ans(answer).is_ok());
    for non_obj in [Json::Array(vec![]), Json::Null] {
        assert_eq!(ans(non_obj), Err(Invalid::AnswerNotObject));
    }

    // `{"text":"…"}` adds 11 framing bytes around its string payload.
    let at = common::j(&json!({"text": "a".repeat(MAX_ANSWER_BYTES - 11)}));
    assert_eq!(at.encode().len(), MAX_ANSWER_BYTES);
    assert!(ans(at).is_ok());
    let over = common::j(&json!({"text": "a".repeat(MAX_ANSWER_BYTES - 10)}));
    assert_eq!(over.encode().len(), MAX_ANSWER_BYTES + 1);
    assert_eq!(ans(over), Err(Invalid::AnswerTooLarge));

    // Raw JSON numbers in answers must be valid JSON integers (no floats/exponents/NaN).
    let num = |text: &str| ans(json::object([("n", Json::Number(text.into()))]));
    assert_eq!(num("NaN"), Err(Invalid::AnswerNotJson));
    for text in ["1e2", "1.5", "1E-7"] {
        assert_eq!(num(text), Err(Invalid::AnswerNumber), "{text}");
    }
    assert!(num("-12").is_ok());
}

#[test]
fn folder_limit_search_aside_voice_and_pair_inputs_are_checked() {
    use Operation as Op;

    // Folder length (`MAX_CWD_BYTES`) and `sessions.saved` limit (`1..=MAX_LIMIT`).
    let at_cwd = "/".repeat(MAX_CWD_BYTES);
    let over_cwd = format!("{at_cwd}/");
    assert!(Op::start(Some(&at_cwd), None).is_ok());
    for op in [
        Op::start(Some(&over_cwd), None),
        Op::resume_folder(&over_cwd),
        Op::saved(Saved {
            cwd: Some(over_cwd.clone()),
            ..Saved::default()
        }),
        Op::sessions_search("x", Some(&over_cwd), None),
        Op::worktrees_list(&over_cwd),
        Op::git_push(&over_cwd),
    ] {
        assert_eq!(op, Err(Invalid::CwdTooLarge));
    }
    let saved_limit = |limit| {
        Op::saved(Saved {
            limit: Some(limit),
            ..Saved::default()
        })
    };
    assert!(saved_limit(1).is_ok());
    assert!(saved_limit(MAX_LIMIT).is_ok());
    for limit in [0, MAX_LIMIT + 1] {
        assert_eq!(saved_limit(limit), Err(Invalid::Limit));
    }

    // Voice audio base64 bound (25 MiB encoded).
    assert_eq!(MAX_AUDIO_BASE64_BYTES, 34_952_536);
    let voice = |a: &str| Op::voice_transcribe(a, Transcribe::default());
    assert!(voice(&"A".repeat(MAX_AUDIO_BASE64_BYTES)).is_ok());
    let over_audio = "A".repeat(MAX_AUDIO_BASE64_BYTES + 1);
    for audio in ["", over_audio.as_str()] {
        assert_eq!(voice(audio), Err(Invalid::Audio));
    }

    // Search query and limit bounds.
    let search = |q, l| Op::sessions_search(q, None, l);
    let over_query = "a".repeat(MAX_QUERY_BYTES + 1);
    for query in ["", " \t", over_query.as_str()] {
        assert_eq!(search(query, None), Err(Invalid::Query));
    }
    for limit in [0, MAX_SEARCH_LIMIT + 1] {
        assert_eq!(search("x", Some(limit)), Err(Invalid::SearchLimit));
    }

    // Aside and handoff text/model bounds.
    let aside = |t: &str, m: Option<&str>| Op::session_aside("s1", t, m);
    let over_aside = "a".repeat(MAX_ASIDE_BYTES + 1);
    assert!(aside(&"a".repeat(MAX_ASIDE_BYTES), None).is_ok());
    assert_eq!(aside(&over_aside, None), Err(Invalid::AsideTooLarge));
    assert_eq!(
        Op::session_handoff("s1", Some(&over_aside), None),
        Err(Invalid::AsideTooLarge)
    );
    assert_eq!(aside("why?", Some("no ref")), Err(Invalid::ModelRef));
    assert_eq!(
        Op::session_handoff("s1", None, Some("no ref")),
        Err(Invalid::ModelRef)
    );

    // Pairing peer kind and name bounds.
    for op in [
        Op::pair_create("owner", "phone"),
        Op::pair_create("hands", "box"),
        Op::pair_revoke("hands", "box"),
        Op::pair_revoke("", "phone"),
    ] {
        assert_eq!(op, Err(Invalid::PeerKind));
    }
    let over_peer = "a".repeat(MAX_PEER_NAME_BYTES + 1);
    assert!(Op::pair_create("client", &"a".repeat(MAX_PEER_NAME_BYTES)).is_ok());
    for name in [
        "",
        over_peer.as_str(),
        "iPhone",
        "my-phone",
        "my phone",
        "telé",
    ] {
        for build in [Op::pair_create, Op::pair_revoke] {
            assert_eq!(build("client", name), Err(Invalid::PeerName), "{name}");
        }
    }
}

#[test]
fn worktree_git_and_checkpoint_inputs_are_checked() {
    let start = |branch: &str, base: Option<&str>| {
        Operation::start_worktree(
            "/r",
            None,
            NewWorktree {
                branch: branch.into(),
                base: base.map(str::to_owned),
                start_from_origin: false,
            },
        )
    };
    assert!(start(&"a".repeat(64), None).is_ok());
    assert!(start("feat/one-2.x_y", Some("origin/main")).is_ok());
    for name in ["", &"a".repeat(65), "Upper", "-lead", "a..b", "a b"] {
        assert_eq!(start(name, None), Err(Invalid::Branch), "{name}");
    }
    for base in ["", "-x", "a\0b", &"a".repeat(257)] {
        assert_eq!(start("one", Some(base)), Err(Invalid::Base), "{base}");
    }
    for bad_cwd in [None, Some(""), Some("   ")] {
        assert_eq!(
            Operation::start_with(
                bad_cwd,
                None,
                Some(NewWorktree {
                    branch: "one".into(),
                    base: None,
                    start_from_origin: false,
                }),
                None,
                None,
                None,
            ),
            Err(Invalid::WorktreeRequiresCwd),
            "{bad_cwd:?}"
        );
    }

    // `git.diff` forbids `base` outside `Branch` scope and invalid commit refs.
    let diff = |scope, base| Operation::git_diff("/r", scope, base);
    let commit = |msg, paths| Operation::git_commit("/r", msg, paths);
    for (scope, base) in [
        (DiffScope::Uncommitted, Some("main")),
        (DiffScope::Branch, Some("-x")),
    ] {
        assert_eq!(diff(scope, base), Err(Invalid::Base));
    }
    for msg in ["", " \n", "a\0b"] {
        assert_eq!(commit(msg, None), Err(Invalid::Message), "{msg:?}");
    }
    for paths in [vec![], vec![String::new()], vec!["a\0".to_owned()]] {
        assert_eq!(commit("m", Some(paths)), Err(Invalid::Paths));
    }

    // `checkpoints.diff` refuses empty refs or full refs belonging to another session.
    for (from, to) in [
        ("", None),
        ("t1", Some("")),
        ("refs/helyx/checkpoints/s2/t1", None),
        ("refs/helyx/checkpoints/s1x/t1", None),
        ("refs/helyx/checkpoints/s1", None),
        ("t1", Some("refs/helyx/checkpoints/other/t2")),
    ] {
        assert_eq!(
            Operation::checkpoints_diff("s1", from, to),
            Err(Invalid::Checkpoint),
            "{from:?} {to:?}"
        );
    }
}

#[test]
fn in_flight_lifecycle_close_and_protocol_breaks() {
    let abort_op = || Operation::abort("s1");

    // Requests track their deadlines until matched by reply id; `start` has no deadline.
    let mut client = ready_client();
    let (id, frames) = client
        .perform(Operation::prompt("s1", "hi").unwrap())
        .unwrap();
    let frame = decode(&frames[0]).unwrap();
    assert_eq!(frame.get("op").and_then(Json::as_str), Some("prompt"));
    let (start, _) = client
        .perform(Operation::start(Some("/r"), None).unwrap())
        .unwrap();
    assert_eq!(
        client.outstanding(),
        [
            (id.as_str(), "prompt", deadline("prompt")),
            (start.as_str(), "start", None)
        ]
    );
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {}}).to_string();
    assert_eq!(
        client.receive(&reply).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::Empty),
        }]
    );
    assert_eq!(client.outstanding(), [(start.as_str(), "start", None)]);

    // A reply matching no in-flight request breaks the connection.
    let stray = r#"{"type":"res","id":"0","ok":true,"result":{}}"#;
    assert!(ready_client().receive(stray).is_err());

    // Requests before welcome or after close are refused immediately, never queued.
    let mut client = Client::new();
    client.connect(Credential::none());
    client.receive(CHALLENGE).unwrap();
    assert_eq!(client.perform(abort_op()), Err(Refusal::NotReady));
    assert!(client.outstanding().is_empty());

    let mut client = ready_client();
    let (id, _) = client.perform(abort_op()).unwrap();
    assert_eq!(client.closed(None).unknown, [(id, "abort".to_owned())]);
    assert_eq!(client.perform(abort_op()), Err(Refusal::NotReady));

    // Lost replies surface in `unknown` and are never resent on reconnect (session & host ops).
    let mut client = ready_client();
    let (prompt, _) = client
        .perform(Operation::prompt("s1", "hi").unwrap())
        .unwrap();
    let (abort, _) = client.perform(abort_op()).unwrap();
    let closed = client.closed(None);
    assert_eq!(closed.next, Next::Reconnect);
    assert_eq!(
        closed.unknown,
        [(prompt, "prompt".to_owned()), (abort, "abort".to_owned())]
    );
    assert_eq!(welcomed(&mut client), [Output::Welcome]);
    assert!(client.outstanding().is_empty());

    let mut client = ready_client();
    let (start, _) = client
        .perform(Operation::start(Some("/r"), None).unwrap())
        .unwrap();
    let (saved, _) = client
        .perform(Operation::saved(Saved::default()).unwrap())
        .unwrap();
    assert_eq!(
        client.closed(None).unknown,
        [
            (start, "start".to_owned()),
            (saved, "sessions.saved".to_owned())
        ]
    );

    // Reconciling subscribes are host intent, not lost replies, and replay on reconnect.
    let mut client = Client::new();
    client.subscribe("s1").unwrap();
    welcomed(&mut client);
    assert!(client.outstanding().is_empty());
    let closed = client.closed(None);
    assert!(closed.unknown.is_empty());
    assert_eq!(closed.next, Next::Reconnect);
    let outputs = welcomed(&mut client);
    assert_eq!(outputs.len(), 2, "{outputs:?}");
    assert_eq!(
        sent(&outputs)[0].get("op").and_then(Json::as_str),
        Some("subscribe")
    );

    // A wire break ends the connection with `Next::Stop` and reports in-flight ops as unknown.
    let mut client = ready_client();
    let (id, _) = client.perform(abort_op()).unwrap();
    assert!(client.receive(r#"{"type":"nope"}"#).is_err());
    let closed = client.closed(None);
    assert_eq!(closed.next, Next::Stop);
    assert_eq!(closed.unknown, [(id, "abort".to_owned())]);
}

#[test]
fn typed_replies_decode_results_errors_and_breaks() {
    use Operation as Op;

    let new_wt = NewWorktree {
        branch: "one".into(),
        ..NewWorktree::default()
    };
    let ok_cases = [
        (
            Op::providers_list(),
            json!({"providers": [
                {"id": "openai", "kind": "api", "available": false, "models": ["gpt-5", "o3"],
                 "reason": "unauthenticated"},
                {"id": "codex", "kind": "harness", "available": true, "models": ["gpt-5", "o4"],
                 "model_info": [
                     {"id": "gpt-5", "display_name": "gpt-5", "billing": "unknown",
                      "context_window": 400000, "effort_levels": ["low", "high"],
                      "default_effort": "low", "legacy": true},
                     {"id": "o4", "display_name": "o4", "billing": "subscription",
                      "context_window": null, "effort_levels": [],
                      "default_effort": null}
                 ]}
            ]}),
            Reply::Providers(vec![
                Provider {
                    id: "openai".into(),
                    harness: false,
                    available: false,
                    models: vec!["gpt-5".into(), "o3".into()],
                    model_info: vec![],
                    reason: Some(ProviderReason::Unauthenticated),
                },
                Provider {
                    id: "codex".into(),
                    harness: true,
                    available: true,
                    models: vec!["gpt-5".into(), "o4".into()],
                    model_info: vec![
                        ModelInfo {
                            id: "gpt-5".into(),
                            display_name: "gpt-5".into(),
                            billing: Billing::Unknown,
                            context_window: Some(400_000),
                            effort_levels: vec!["low".into(), "high".into()],
                            default_effort: Some("low".into()),
                            legacy: true,
                        },
                        ModelInfo {
                            id: "o4".into(),
                            display_name: "o4".into(),
                            billing: Billing::Subscription,
                            context_window: None,
                            effort_levels: vec![],
                            default_effort: None,
                            legacy: false,
                        },
                    ],
                    reason: None,
                },
            ]),
        ),
        (
            Op::voice_transcribe("AAAA", Transcribe::default()).unwrap(),
            json!({"text": "hello"}),
            Reply::Transcript("hello".into()),
        ),
        (
            Op::sessions_search("flaky", None, None).unwrap(),
            json!({"items": [
                {"id": "s1", "cwd": "/repo", "model": "fake/echo", "mtime": 7,
                 "snippet": "the flaky test"},
                {"id": "s2", "cwd": null, "model": "fake/echo", "mtime": 8,
                 "snippet": "no cwd"}
            ]}),
            Reply::SessionsSearch(vec![
                SearchHit {
                    id: "s1".into(),
                    cwd: Some("/repo".into()),
                    model: "fake/echo".into(),
                    mtime: 7,
                    snippet: "the flaky test".into(),
                },
                SearchHit {
                    id: "s2".into(),
                    cwd: None,
                    model: "fake/echo".into(),
                    mtime: 8,
                    snippet: "no cwd".into(),
                },
            ]),
        ),
        (
            Op::session_aside("s1", "why?", None).unwrap(),
            json!({"text": "because"}),
            Reply::Aside("because".into()),
        ),
        (
            Op::session_handoff("s1", None, None).unwrap(),
            json!({"prompt": "Continue.", "source_session": "s1"}),
            Reply::Handoff {
                prompt: "Continue.".into(),
                source_session: "s1".into(),
            },
        ),
        (
            Op::pair_create("client", "iphone").unwrap(),
            json!({"link": "helyx-pair:1:eyJhIjoiaG9zdDo0MzE3In0", "expires_ms": 600_000}),
            Reply::PairCreated {
                link: "helyx-pair:1:eyJhIjoiaG9zdDo0MzE3In0".into(),
                expires_ms: 600_000,
            },
        ),
        (
            Op::pair_list(),
            json!({"peers": [
                {"kind": "client", "name": "iphone", "created_at": 1_765_000_000, "connected": true},
                {"kind": "client", "name": "macbook", "created_at": 1_764_000_000, "connected": false}
            ]}),
            Reply::PairList {
                peers: vec![
                    PairedPeer {
                        kind: "client".into(),
                        name: "iphone".into(),
                        created_at: 1_765_000_000,
                        connected: true,
                    },
                    PairedPeer {
                        kind: "client".into(),
                        name: "macbook".into(),
                        created_at: 1_764_000_000,
                        connected: false,
                    },
                ],
            },
        ),
        (
            Op::pair_revoke("client", "iphone").unwrap(),
            json!({}),
            Reply::PairRevoked,
        ),
        (
            Op::start_worktree("/r", None, new_wt).unwrap(),
            json!({"session": "AAAAAAAAAAAA",
                "worktree": {"path": "/w/one", "branch": "helyx/one"}}),
            Reply::WorktreeSession {
                session: "AAAAAAAAAAAA".into(),
                worktree: StartedWorktree {
                    path: "/w/one".into(),
                    branch: "helyx/one".into(),
                },
            },
        ),
        (
            Op::worktrees_list("/r").unwrap(),
            json!({"worktrees": [
                {"path": "/r", "branch": "main", "head": "abc", "dirty": 0, "ahead": 1, "behind": 2},
                {"path": "/w/one", "branch": null, "head": null, "dirty": 3, "ahead": null, "behind": null}
            ]}),
            Reply::Worktrees(vec![
                Worktree {
                    path: "/r".into(),
                    branch: Some("main".into()),
                    head: Some("abc".into()),
                    dirty: 0,
                    ahead: Some(1),
                    behind: Some(2),
                },
                Worktree {
                    path: "/w/one".into(),
                    branch: None,
                    head: None,
                    dirty: 3,
                    ahead: None,
                    behind: None,
                },
            ]),
        ),
        (
            Op::git_diff("/r", DiffScope::Uncommitted, None).unwrap(),
            json!({"diff": "diff --git a/a b/a\n", "truncated": false, "files": [
                {"path": "a", "status": "modified", "added": 1, "removed": 2},
                {"path": "n", "status": "untracked", "added": null, "removed": null}
            ]}),
            Reply::GitDiff {
                diff: "diff --git a/a b/a\n".into(),
                truncated: false,
                files: vec![
                    GitFile {
                        path: "a".into(),
                        status: "modified".into(),
                        added: Some(1),
                        removed: Some(2),
                    },
                    GitFile {
                        path: "n".into(),
                        status: "untracked".into(),
                        added: None,
                        removed: None,
                    },
                ],
            },
        ),
        (
            Op::git_commit("/r", "m", None).unwrap(),
            json!({"sha": "abc"}),
            Reply::GitCommit("abc".into()),
        ),
        (
            Op::git_push("/r").unwrap(),
            json!({"output": "done"}),
            Reply::GitPush("done".into()),
        ),
        (
            Op::checkpoints_list("s1"),
            json!({"checkpoints": [
                {"turn_id": "t2", "ref": "refs/helyx/checkpoints/s1/t2", "sha": "b", "created_at": 2},
                {"turn_id": "t1", "ref": "refs/helyx/checkpoints/s1/t1", "sha": "a", "created_at": 1}
            ]}),
            Reply::CheckpointsList(vec![
                CheckpointInfo {
                    turn_id: "t2".into(),
                    ref_name: "refs/helyx/checkpoints/s1/t2".into(),
                    sha: "b".into(),
                    created_at: 2,
                },
                CheckpointInfo {
                    turn_id: "t1".into(),
                    ref_name: "refs/helyx/checkpoints/s1/t1".into(),
                    sha: "a".into(),
                    created_at: 1,
                },
            ]),
        ),
        (
            Op::checkpoints_diff("s1", "t1", Some("t2")).unwrap(),
            json!({"diff": "-a\n+b\n", "truncated": true}),
            Reply::CheckpointsDiff {
                diff: "-a\n+b\n".into(),
                truncated: true,
            },
        ),
        (
            Op::checkpoints_restore("s1", "t1"),
            json!({"restored": true, "turn_id": "t1"}),
            Reply::CheckpointsRestore {
                turn_id: "t1".into(),
            },
        ),
    ];
    // Run sequential typed successes and errors on one client so non-zero IDs and liveness hold.
    let mut client = ready_client();
    for (op, result, want) in ok_cases {
        assert_eq!(reply_ok(&mut client, op, result), want);
    }

    // session.organize returns the updated record.
    let record = json!({"session": "s1", "owner": {"id": "u1", "name": "ada"},
        "project": null, "title": "", "labels": [], "visibility": "private",
        "archived": false, "created_at": 1, "updated_at": 1, "cwd": "/r",
        "model": "fake/echo", "prompt": "", "active_at": 1, "parent": null,
        "status": "idle", "pinned": true, "snoozed_until": null, "settled_at": null,
        "archived_at": null, "last_read_seq": 0, "inbox": "active", "unread": false});
    let reply = reply_ok(
        &mut client,
        Op::session_organize("s1", Organize::Pin),
        json!({"record": record}),
    );
    let Reply::Record(record) = reply else {
        panic!("expected Reply::Record, got {reply:?}");
    };
    assert!(record.inbox.pinned);
    assert_eq!(record.session, "s1");

    // Expected error replies decode into `Err((code, text))` with non-zero IDs and keep connection live.
    for (op, code, text) in [
        (
            Op::voice_transcribe("AAAA", Transcribe::default()).unwrap(),
            "unavailable",
            "no voice transcriber is configured",
        ),
        (
            Op::pair_list(),
            "no_public_listener",
            "the server has no public listener",
        ),
        (
            Op::worktrees_remove("/w/one", false).unwrap(),
            "dirty_worktree",
            "the worktree has changes",
        ),
    ] {
        assert_eq!(
            reply_err(&mut client, op, code, text),
            (code.into(), text.into())
        );
    }
    assert_eq!(
        reply_ok(&mut client, Op::providers_list(), json!({"providers": []})),
        Reply::Providers(vec![])
    );

    // Malformed fields in typed replies break the connection.
    let bad_model = |info: Value| {
        json!({"providers": [{"id": "x", "kind": "api", "available": true,
            "models": ["m"], "model_info": [info]}]})
    };
    for (op, result) in [
        (
            Op::providers_list(),
            json!({"providers": [{"id": "x", "kind": "local", "available": true, "models": []}]}),
        ),
        (
            Op::providers_list(),
            bad_model(json!({"id": "m", "display_name": "m", "billing": "free",
                "context_window": null, "effort_levels": [], "default_effort": null})),
        ),
        (
            Op::providers_list(),
            bad_model(json!({"id": "m", "display_name": "m", "billing": "api",
                "context_window": null, "effort_levels": [], "default_effort": null,
                "legacy": "yes"})),
        ),
        (
            Op::voice_transcribe("AAAA", Transcribe::default()).unwrap(),
            json!({}),
        ),
        (
            Op::pair_list(),
            json!({"peers": [{"kind": "owner", "name": "x", "created_at": 1, "connected": false}]}),
        ),
        (
            Op::worktrees_list("/r").unwrap(),
            json!({"worktrees": [
                {"path": "/r", "branch": "main", "head": "abc", "dirty": "0", "ahead": null, "behind": null}
            ]}),
        ),
        (
            Op::git_diff("/r", DiffScope::Branch, None).unwrap(),
            json!({"diff": "", "truncated": false,
                "files": [{"path": "a", "status": "renamed", "added": 1, "removed": 2}]}),
        ),
        (
            Op::checkpoints_list("s1"),
            json!({"checkpoints": [{"turn_id": "t1", "ref": "r", "sha": "a"}]}),
        ),
    ] {
        reply_break(op, json!({"ok": true, "result": result}));
    }
}

#[test]
fn custom_op_names_and_param_bounds_are_checked() {
    let empty = || decode("{}").unwrap();
    let c = |op: &str, p| Operation::custom(op, p);
    let cj = |p| Operation::custom_json("x.y", p);

    for op in ["a", "todo.add", "Todo_Add-2", &"a".repeat(MAX_OP_BYTES)] {
        assert!(c(op, empty()).is_ok(), "{op}");
    }
    let long = "a".repeat(MAX_OP_BYTES + 1);
    for op in [
        "",
        "todo add",
        "todo\nadd",
        "todo/add",
        "tödo",
        "a\u{0}",
        &long,
    ] {
        assert_eq!(c(op, empty()), Err(Invalid::Op), "{op:?}");
    }
    // Subscription ops are managed by the client and cannot be sent as custom ops.
    for op in [
        "subscribe",
        "unsubscribe",
        "records.subscribe",
        "records.unsubscribe",
    ] {
        assert_eq!(c(op, empty()), Err(Invalid::OpSubscription), "{op}");
    }

    // Params must be a valid JSON object within depth, value-count, and frame-size bounds.
    for text in ["[]", "null", "1", r#""x""#] {
        assert_eq!(cj(text), Err(Invalid::ParamsNotObject), "{text}");
    }
    assert_eq!(cj("{"), Err(Invalid::ParamsNotJson));
    let nan = Json::Object(vec![("n".into(), Json::Number("NaN".into()))]);
    assert_eq!(c("x.y", nan), Err(Invalid::ParamsNotJson));

    // Depth counts containers only (outer params object included); value count includes keys/items.
    assert!(c("x.y", nested_object(MAX_PARAMS_DEPTH)).is_ok());
    assert_eq!(
        c("x.y", nested_object(MAX_PARAMS_DEPTH + 1)),
        Err(Invalid::ParamsTooLarge)
    );
    // 63 nested containers with a scalar leaf fit; 64 nested containers with a scalar leaf do not.
    let deep_scalar_ok = format!(
        "{}0{}",
        r#"{"k":"#.repeat(MAX_PARAMS_DEPTH),
        "}".repeat(MAX_PARAMS_DEPTH)
    );
    let deep_scalar_over = format!(
        "{}0{}",
        r#"{"k":"#.repeat(MAX_PARAMS_DEPTH + 1),
        "}".repeat(MAX_PARAMS_DEPTH + 1)
    );
    assert!(cj(&deep_scalar_ok).is_ok());
    assert_eq!(cj(&deep_scalar_over), Err(Invalid::ParamsTooLarge));

    // Ask answers cap container nesting at 64 (`Helyx.Session.check_answer/1`).
    assert!(Operation::answer("s1", "a1", nested_object(64)).is_ok());
    assert_eq!(
        Operation::answer("s1", "a1", nested_object(65)),
        Err(Invalid::AnswerTooDeep)
    );
    let items = |n: usize| Json::Object(vec![("k".into(), Json::Array(vec![Json::Null; n]))]);
    assert!(c("x.y", items(MAX_PARAMS_VALUES - 3)).is_ok());
    assert_eq!(
        c("x.y", items(MAX_PARAMS_VALUES - 2)),
        Err(Invalid::ParamsTooLarge)
    );

    // `custom_json` enforces byte, value, and depth bounds during decode.
    let huge = format!(r#"{{"k":"{}"}}"#, "a".repeat(REQUEST_BYTES));
    let dense = format!(
        r#"{{"k":[{}]}}"#,
        std::iter::repeat_n("0", MAX_PARAMS_VALUES - 2)
            .collect::<Vec<_>>()
            .join(",")
    );
    let deep = format!(
        "{}{}",
        r#"{"k":"#.repeat(MAX_PARAMS_DEPTH),
        "{}".to_owned() + &"}".repeat(MAX_PARAMS_DEPTH)
    );
    for payload in [huge.as_str(), dense.as_str(), deep.as_str()] {
        assert_eq!(cj(payload), Err(Invalid::ParamsTooLarge));
    }

    // Exact request byte bound assuming the longest 20-digit request id.
    let around = r#"{"type":"req","id":"","op":"x.y","params":{"k":""}}"#.len() + 20;
    let sized = |bytes: usize| Json::Object(vec![("k".into(), Json::String("a".repeat(bytes)))]);
    let fits = c("x.y", sized(REQUEST_BYTES - around)).unwrap();
    assert!(ready_client().perform(fits).is_ok());
    assert_eq!(
        c("x.y", sized(REQUEST_BYTES - around + 1)),
        Err(Invalid::ParamsTooLarge)
    );
}

#[test]
fn custom_op_wire_round_trip_untyped_replies_and_error_codes() {
    // Custom op preserves name/params verbatim, uses MAX_CUSTOM_DEADLINE, and reports unknown.
    let op = Operation::custom_json("todo.add", r#"{"title":"milk","n":1.5}"#).unwrap();
    assert_eq!(op.name(), "todo.add");
    assert_eq!(op.session(), None);
    let p = common::s(&op.params());
    assert_eq!(p, json!({"title": "milk", "n": 1.5}));
    let mut client = ready_client();
    let (id, frames) = client.perform(op).unwrap();
    let frame: Value = serde_json::from_str(&frames[0]).unwrap();
    assert_eq!(
        frame,
        json!({"type": "req", "id": id, "op": "todo.add", "params": {"title": "milk", "n": 1.5}})
    );
    assert_eq!(
        client.outstanding(),
        [(id.as_str(), "todo.add", Some(MAX_CUSTOM_DEADLINE))]
    );
    assert_eq!(client.closed(None).unknown, [(id, "todo.add".to_owned())]);

    // Depth-limit params round-trip through wire decode as `Reply::Custom`.
    let nested = nested_object(MAX_PARAMS_DEPTH);
    let mut client = ready_client();
    let (id, _) = client
        .perform(Operation::custom("todo.echo", nested.clone()).unwrap())
        .unwrap();
    let res = format!(
        r#"{{"type":"res","id":"{id}","ok":true,"result":{}}}"#,
        nested.encode()
    );
    assert_eq!(
        client.receive(&res).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::Custom {
                op: "todo.echo".into(),
                result: nested,
            }),
        }]
    );

    // Arbitrary result object comes back unchanged and clears `outstanding()`.
    assert_eq!(
        reply_ok(
            &mut ready_client(),
            Operation::custom_json("todo.list", "{}").unwrap(),
            json!({"items": [{"id": 1, "done": false}], "next": null}),
        ),
        Reply::Custom {
            op: "todo.list".into(),
            result: decode(r#"{"items":[{"id":1,"done":false}],"next":null}"#).unwrap(),
        }
    );

    // A custom op sharing a typed op's name skips schema validation; the typed op stays strict.
    let mut client = ready_client();
    let (id, _) = client
        .perform(Operation::custom_json("worktrees.list", "{}").unwrap())
        .unwrap();
    let res = format!(r#"{{"type":"res","id":"{id}","ok":true,"result":{{"other":1}}}}"#);
    assert_eq!(
        client.receive(&res).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::Custom {
                op: "worktrees.list".into(),
                result: decode(r#"{"other":1}"#).unwrap(),
            }),
        }]
    );
    let (typed, _) = client
        .perform(Operation::worktrees_list("/r").unwrap())
        .unwrap();
    let res = format!(r#"{{"type":"res","id":"{typed}","ok":true,"result":{{"other":1}}}}"#);
    assert!(client.receive(&res).is_err());

    // Extension error codes pass through for custom AND known optional extension ops; core ops stay strict.
    let todo_add = || Operation::custom_json("todo.add", "{}").unwrap();
    let mut err_client = ready_client();
    for code in ["todo_list_full", "not-found", "todo.full", &"a".repeat(64)] {
        assert_eq!(
            reply_err(&mut err_client, todo_add(), code, "100 items"),
            (code.into(), "100 items".into()),
            "{code}"
        );
    }
    assert_eq!(
        reply_err(
            &mut err_client,
            Operation::git_diff("/r", DiffScope::Uncommitted, None).unwrap(),
            "git.custom",
            "new coding extension error"
        ),
        ("git.custom".into(), "new coding extension error".into())
    );
    for quirky in ["", "Bad Code", "has:colon", &"a".repeat(65)] {
        assert_eq!(
            reply_err(&mut err_client, todo_add(), quirky, "detail"),
            ("failed".into(), "detail".into()),
            "{quirky}"
        );
    }
    let mut client = ready_client();
    client.perform(todo_add()).unwrap();
    let (typed, _) = client.perform(Operation::abort("s1")).unwrap();
    let res = json!({"type": "res", "id": typed, "ok": false,
        "error": {"code": "todo_list_full", "text": "100 items"}});
    assert!(client.receive(&res.to_string()).is_err());

    // Non-object results or malformed error objects break the wire.
    for broken in [
        json!({"ok": true, "result": [1]}),
        json!({"ok": true, "result": "x"}),
        json!({"ok": true}),
        json!({"ok": false, "error": {"code": 7, "text": "t"}}),
        json!({"ok": false, "error": {"code": "failed"}}),
    ] {
        reply_break(todo_add(), broken);
    }
}

#[test]
fn expiring_a_custom_op_recovers_its_slot_and_ignores_a_late_reply() {
    let mut client = ready_client();
    let mut ids = vec![];
    for i in 0..16 {
        let (id, _) = client
            .perform(Operation::custom_json("todo.slow", &format!(r#"{{"i":{i}}}"#)).unwrap())
            .unwrap();
        ids.push(id);
    }
    assert_eq!(
        client.perform(Operation::custom_json("todo.next", "{}").unwrap()),
        Err(Refusal::Busy)
    );
    assert!(client.expire_custom(&ids[0]));
    // Slot recovered: a new custom op succeeds.
    let (next_id, _) = client
        .perform(Operation::custom_json("todo.next", "{}").unwrap())
        .unwrap();
    // Late reply for the expired id is ignored without breaking the connection.
    let late = json!({"type": "res", "id": ids[0], "ok": true, "result": {"stale": true}});
    assert_eq!(client.receive(&late.to_string()).unwrap(), []);
    // Replies for active requests continue to work.
    let ok = json!({"type": "res", "id": next_id, "ok": true, "result": {"fresh": true}});
    assert_eq!(
        client.receive(&ok.to_string()).unwrap(),
        [Output::Reply {
            id: next_id,
            result: Ok(Reply::Custom {
                op: "todo.next".into(),
                result: decode(r#"{"fresh":true}"#).unwrap(),
            }),
        }]
    );
}
