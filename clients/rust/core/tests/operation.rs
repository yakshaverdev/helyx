//! The operations of a host (`operation`): the checks of each builder, the
//! params of the schema, the deadline of each op, the requests in flight, the
//! reply that matches one by id, and the lost reply (`docs/features/
//! client-kit.md`, slice 2).

#[allow(unused)]
mod common;

use helyx_client_core::client::{Client, Next, Output, Refusal};
use helyx_client_core::frame::{
    CheckpointInfo, GitFile, ModelInfo, PairedPeer, Provider, Reply, SearchHit, StartedWorktree,
    Worktree,
};
use helyx_client_core::handshake::Credential;
use helyx_client_core::json::{Json, decode};
use helyx_client_core::operation::{
    DiffScope, FormAnswer, InteractionMode, Invalid, MAX_ANSWER_BYTES, MAX_ASIDE_BYTES,
    MAX_AUDIO_BASE64_BYTES, MAX_CUSTOM_DEADLINE, MAX_CWD_BYTES, MAX_EFFORT_BYTES, MAX_LIMIT,
    MAX_MODEL_BYTES, MAX_OP_BYTES, MAX_PARAMS_DEPTH, MAX_PARAMS_VALUES, MAX_PEER_NAME_BYTES,
    MAX_QUERY_BYTES, MAX_SEARCH_LIMIT, MAX_TEXT_BYTES, NewWorktree, Operation, Organize,
    PermissionMode, Saved, Transcribe, approval_answer, deadline, form_answer,
};
use helyx_client_core::parts::REQUEST_BYTES;
use serde_json::json;
use std::time::Duration;

const CHALLENGE: &str =
    r#"{"type":"challenge","nonce":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}"#;
const WELCOME: &str = r#"{"type":"welcome","protocol":18}"#;

/// The frames that the client sends among `outputs`, decoded.
fn sent(outputs: &[Output]) -> Vec<Json> {
    outputs
        .iter()
        .filter_map(|o| match o {
            Output::Send(text) => Some(decode(text).unwrap()),
            _ => None,
        })
        .collect()
}

/// A client past the handshake of a new connection.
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

#[test]
fn each_operation_gives_the_params_of_the_schema() {
    let cases = [
        (
            Operation::prompt("s1", "hi").unwrap(),
            "prompt",
            r#"{"session":"s1","text":"hi"}"#,
        ),
        (
            Operation::steer("s1", "hi").unwrap(),
            "steer",
            r#"{"session":"s1","text":"hi"}"#,
        ),
        (
            Operation::follow_up("s1", "hi").unwrap(),
            "follow_up",
            r#"{"session":"s1","text":"hi"}"#,
        ),
        (Operation::abort("s1"), "abort", r#"{"session":"s1"}"#),
        (Operation::stop("s1"), "stop", r#"{"session":"s1"}"#),
        (
            Operation::set_model("s1", "fake/echo").unwrap(),
            "set_model",
            r#"{"session":"s1","model":"fake/echo"}"#,
        ),
        (
            Operation::set_model_with_effort("s1", "fake/echo", Some("high")).unwrap(),
            "set_model",
            r#"{"session":"s1","model":"fake/echo","effort":"high"}"#,
        ),
        (
            Operation::set_mode(
                "s1",
                Some(PermissionMode::AutoAcceptEdits),
                Some(InteractionMode::Plan),
            ),
            "set_mode",
            r#"{"session":"s1","permission_mode":"auto_accept_edits","interaction_mode":"plan"}"#,
        ),
        (
            // An absent mode stays as it is on the server.
            Operation::set_mode("s1", None, Some(InteractionMode::Default)),
            "set_mode",
            r#"{"session":"s1","interaction_mode":"default"}"#,
        ),
        (
            Operation::compact("s1", "trim").unwrap(),
            "compact",
            r#"{"session":"s1","text":"trim"}"#,
        ),
        (
            // An empty text sends none, so the default of the server holds.
            Operation::compact("s1", "").unwrap(),
            "compact",
            r#"{"session":"s1"}"#,
        ),
        (
            Operation::answer("s1", "a1", approval_answer(true)).unwrap(),
            "answer",
            r#"{"session":"s1","ask_id":"a1","answer":{"decision":"allow"}}"#,
        ),
        (
            Operation::start("/r", None).unwrap(),
            "start",
            r#"{"cwd":"/r"}"#,
        ),
        (
            Operation::start("/r", Some("fake/echo")).unwrap(),
            "start",
            r#"{"cwd":"/r","model":"fake/echo"}"#,
        ),
        (Operation::resume("abc"), "resume", r#"{"id":"abc"}"#),
        (
            Operation::resume_folder("/r").unwrap(),
            "resume",
            r#"{"cwd":"/r"}"#,
        ),
        (
            Operation::saved(Saved {
                cwd: Some("/r".into()),
                after: Some("c1".into()),
                limit: Some(50),
            })
            .unwrap(),
            "sessions.saved",
            r#"{"cwd":"/r","after":"c1","limit":50}"#,
        ),
        (
            Operation::saved(Saved::default()).unwrap(),
            "sessions.saved",
            "{}",
        ),
        (Operation::providers_list(), "providers.list", "{}"),
        (
            Operation::voice_transcribe("AAAA", Transcribe::default()).unwrap(),
            "voice.transcribe",
            r#"{"audio":"AAAA"}"#,
        ),
        (
            Operation::voice_transcribe(
                "AAAA",
                Transcribe {
                    mime: Some("audio/webm".into()),
                    language: Some("en".into()),
                    draft: Some("hi".into()),
                    cleanup_model: Some("openai/gpt-5-mini".into()),
                },
            )
            .unwrap(),
            "voice.transcribe",
            r#"{"audio":"AAAA","mime":"audio/webm","language":"en","draft":"hi",
                "cleanup_model":"openai/gpt-5-mini"}"#,
        ),
        (
            Operation::start_worktree(
                "/r",
                None,
                NewWorktree {
                    branch: "one".into(),
                    ..NewWorktree::default()
                },
            )
            .unwrap(),
            "start",
            r#"{"cwd":"/r","worktree":{"branch":"one"}}"#,
        ),
        (
            Operation::start_worktree(
                "/r",
                Some("fake/echo"),
                NewWorktree {
                    branch: "one".into(),
                    base: Some("main".into()),
                    start_from_origin: true,
                },
            )
            .unwrap(),
            "start",
            r#"{"cwd":"/r","model":"fake/echo",
                "worktree":{"branch":"one","base":"main","start_from_origin":true}}"#,
        ),
        (
            Operation::worktrees_list("/r").unwrap(),
            "worktrees.list",
            r#"{"cwd":"/r"}"#,
        ),
        (
            Operation::worktrees_remove("/w", false).unwrap(),
            "worktrees.remove",
            r#"{"path":"/w"}"#,
        ),
        (
            Operation::worktrees_remove("/w", true).unwrap(),
            "worktrees.remove",
            r#"{"path":"/w","force":true}"#,
        ),
        (
            Operation::git_diff("/r", DiffScope::Uncommitted, None).unwrap(),
            "git.diff",
            r#"{"cwd":"/r","scope":"uncommitted"}"#,
        ),
        (
            Operation::git_diff("/r", DiffScope::Branch, Some("main")).unwrap(),
            "git.diff",
            r#"{"cwd":"/r","scope":"branch","base":"main"}"#,
        ),
        (
            Operation::git_commit("/r", "fix", None).unwrap(),
            "git.commit",
            r#"{"cwd":"/r","message":"fix"}"#,
        ),
        (
            Operation::git_commit("/r", "fix", Some(vec!["a.rs".into()])).unwrap(),
            "git.commit",
            r#"{"cwd":"/r","message":"fix","paths":["a.rs"]}"#,
        ),
        (
            Operation::git_push("/r").unwrap(),
            "git.push",
            r#"{"cwd":"/r"}"#,
        ),
        (
            Operation::checkpoints_list("s1"),
            "checkpoints.list",
            r#"{"session":"s1"}"#,
        ),
        (
            Operation::checkpoints_diff("s1", "t1", None).unwrap(),
            "checkpoints.diff",
            r#"{"session":"s1","from":"t1"}"#,
        ),
        (
            Operation::checkpoints_diff("s1", "refs/helyx/checkpoints/s1/t1", Some("t2")).unwrap(),
            "checkpoints.diff",
            r#"{"session":"s1","from":"refs/helyx/checkpoints/s1/t1","to":"t2"}"#,
        ),
        (
            Operation::checkpoints_restore("s1", "t1"),
            "checkpoints.restore",
            r#"{"session":"s1","turn_id":"t1"}"#,
        ),
        (
            Operation::session_organize("s1", Organize::Pin),
            "session.organize",
            r#"{"session":"s1","action":"pin"}"#,
        ),
        (
            Operation::session_organize("s1", Organize::Snooze(4_000_000_000)),
            "session.organize",
            r#"{"session":"s1","action":"snooze","snoozed_until":4000000000}"#,
        ),
        (
            Operation::session_organize("s1", Organize::MarkRead(Some(7))),
            "session.organize",
            r#"{"session":"s1","action":"mark_read","seq":7}"#,
        ),
        (
            Operation::session_organize("s1", Organize::MarkRead(None)),
            "session.organize",
            r#"{"session":"s1","action":"mark_read"}"#,
        ),
    ];
    for (operation, name, params) in cases {
        assert_eq!(operation.name(), name);
        let got: serde_json::Value = serde_json::from_str(&operation.params().encode()).unwrap();
        let want: serde_json::Value = serde_json::from_str(params).unwrap();
        assert_eq!(got, want, "{name}");
    }
    // Only a session operation names a session.
    for operation in [
        Operation::abort("s1"),
        Operation::stop("s1"),
        Operation::set_model("s1", "fake/echo").unwrap(),
        Operation::set_mode("s1", Some(PermissionMode::Supervised), None),
        Operation::compact("s1", "").unwrap(),
        Operation::session_organize("s1", Organize::Archive),
    ] {
        assert_eq!(operation.session(), Some("s1"), "{}", operation.name());
    }
    for other in [
        Operation::start("/r", None).unwrap(),
        Operation::resume("abc"),
        Operation::resume_folder("/r").unwrap(),
        Operation::saved(Saved::default()).unwrap(),
        Operation::providers_list(),
    ] {
        assert_eq!(other.session(), None, "{}", other.name());
    }
}

#[test]
fn a_text_is_checked_by_its_bytes() {
    let at = "a".repeat(MAX_TEXT_BYTES);
    assert!(Operation::prompt("s1", &at).is_ok());
    assert!(Operation::steer("s1", &at).is_ok());
    assert!(Operation::follow_up("s1", &at).is_ok());
    let over = "a".repeat(MAX_TEXT_BYTES + 1);
    for operation in [
        Operation::prompt("s1", &over),
        Operation::steer("s1", &over),
        Operation::follow_up("s1", &over),
    ] {
        assert_eq!(operation, Err(Invalid::TextTooLarge));
    }
    // A character of two bytes counts its bytes: 2,097,152 of them are at the
    // bound, and one more character is over it.
    let text = "é".repeat(MAX_TEXT_BYTES / 2);
    assert_eq!(text.len(), MAX_TEXT_BYTES);
    assert!(Operation::prompt("s1", &text).is_ok());
    assert_eq!(
        Operation::prompt("s1", &format!("{text}é")),
        Err(Invalid::TextTooLarge)
    );
    assert_eq!(Invalid::TextTooLarge.text(), "the text is over 4 MiB");
}

#[test]
fn an_effort_is_checked_by_its_bytes_and_its_characters() {
    let at = "x".repeat(MAX_EFFORT_BYTES);
    assert!(Operation::set_model_with_effort("s1", "p/m", Some(&at)).is_ok());
    assert!(Operation::set_model_with_effort("s1", "p/m", Some("x_high-2")).is_ok());
    assert_eq!(
        Operation::set_model_with_effort("s1", "p/m", None),
        Operation::set_model("s1", "p/m")
    );
    let over = format!("{at}x");
    for bad in [over.as_str(), "", "High", "lo w", "é"] {
        assert_eq!(
            Operation::set_model_with_effort("s1", "p/m", Some(bad)),
            Err(Invalid::Effort),
            "{bad:?}"
        );
    }
    // The model ref is checked as at `set_model`.
    assert_eq!(
        Operation::set_model_with_effort("s1", "pm", Some("high")),
        Err(Invalid::ModelRef)
    );
}

#[test]
fn a_model_ref_is_checked_by_its_bytes_and_its_slash() {
    // A ref of exactly the bound is accepted, and one byte more is refused.
    let at = format!("p/{}", "a".repeat(MAX_MODEL_BYTES - 2));
    assert_eq!(at.len(), MAX_MODEL_BYTES);
    assert!(Operation::set_model("s1", &at).is_ok());
    let over = format!("{at}a");
    assert_eq!(Operation::set_model("s1", &over), Err(Invalid::ModelRef));
    // The bound counts bytes: 127 characters of two bytes fill it.
    let multibyte = format!("p/{}", "é".repeat((MAX_MODEL_BYTES - 2) / 2));
    assert_eq!(multibyte.len(), MAX_MODEL_BYTES);
    assert!(Operation::set_model("s1", &multibyte).is_ok());
    // A space, a tab, a control character, no slash, and an empty part on
    // either side of the slash are refused.
    for bad in ["p/m x", "p/m\tx", "p/m\u{7}", "pm", "/m", "p/"] {
        assert_eq!(
            Operation::set_model("s1", bad),
            Err(Invalid::ModelRef),
            "{bad:?}"
        );
    }
    assert_eq!(
        Invalid::ModelRef.text(),
        "not a model ref: use provider/model"
    );
}

#[test]
fn compact_takes_the_bound_of_a_message_and_no_text_when_it_is_empty() {
    let empty = Operation::compact("s1", "").unwrap();
    assert_eq!(empty.text(), None);
    let instructions = Operation::compact("s1", "trim").unwrap();
    assert_eq!(instructions.text(), Some("trim"));
    // The text is the message bound of a prompt.
    let at = "a".repeat(MAX_TEXT_BYTES);
    assert!(Operation::compact("s1", &at).is_ok());
    assert_eq!(
        Operation::compact("s1", &format!("{at}a")),
        Err(Invalid::TextTooLarge)
    );
}

#[test]
fn a_folder_and_a_page_limit_are_checked() {
    let at = "/".repeat(MAX_CWD_BYTES);
    assert!(Operation::start(&at, None).is_ok());
    assert_eq!(
        Operation::start(&format!("{at}/"), None),
        Err(Invalid::CwdTooLarge)
    );
    assert_eq!(
        Operation::resume_folder(&format!("{at}/")),
        Err(Invalid::CwdTooLarge)
    );
    assert_eq!(
        Operation::saved(Saved {
            cwd: Some(format!("{at}/")),
            ..Saved::default()
        }),
        Err(Invalid::CwdTooLarge)
    );
    assert!(
        Operation::saved(Saved {
            limit: Some(1),
            ..Saved::default()
        })
        .is_ok()
    );
    assert!(
        Operation::saved(Saved {
            limit: Some(MAX_LIMIT),
            ..Saved::default()
        })
        .is_ok()
    );
    for limit in [0, MAX_LIMIT + 1] {
        assert_eq!(
            Operation::saved(Saved {
                limit: Some(limit),
                ..Saved::default()
            }),
            Err(Invalid::Limit)
        );
    }
}

#[test]
fn an_answer_is_an_object_within_its_bound() {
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
    assert!(Operation::answer("s1", "a1", answer).is_ok());
    assert_eq!(
        Operation::answer("s1", "a1", Json::Array(vec![])),
        Err(Invalid::AnswerNotObject)
    );
    // `{"text":"…"}` is 11 bytes around its string.
    let at = common::j(&json!({"text": "a".repeat(MAX_ANSWER_BYTES - 11)}));
    assert_eq!(at.encode().len(), MAX_ANSWER_BYTES);
    assert!(Operation::answer("s1", "a1", at).is_ok());
    let over = common::j(&json!({"text": "a".repeat(MAX_ANSWER_BYTES - 10)}));
    assert_eq!(over.encode().len(), MAX_ANSWER_BYTES + 1);
    assert_eq!(
        Operation::answer("s1", "a1", over),
        Err(Invalid::AnswerTooLarge)
    );
    assert_eq!(
        Operation::answer("s1", "a1", Json::Null),
        Err(Invalid::AnswerNotObject)
    );
}

#[test]
fn an_answer_is_checked_by_its_raw_texts_and_its_integers() {
    let answer = |value: Json| Operation::answer("s1", "a1", value);
    let nan = helyx_client_core::json::object([("n", Json::Number("NaN".into()))]);
    assert_eq!(answer(nan), Err(Invalid::AnswerNotJson));
    for text in ["1e2", "1.5", "1E-7"] {
        assert_eq!(
            answer(helyx_client_core::json::object([(
                "n",
                Json::Number(text.into()),
            )])),
            Err(Invalid::AnswerNumber),
            "{text}"
        );
    }
    assert!(
        answer(helyx_client_core::json::object([(
            "n",
            Json::Number("-12".into()),
        )]))
        .is_ok()
    );
}

#[test]
fn the_deadline_is_the_table_of_the_wire() {
    let ms = |ms| Some(Duration::from_millis(ms));
    assert_eq!(deadline("prompt"), ms(6_000));
    assert_eq!(deadline("steer"), ms(6_000));
    assert_eq!(deadline("follow_up"), ms(6_000));
    assert_eq!(deadline("answer"), ms(6_000));
    assert_eq!(deadline("history"), ms(6_000));
    assert_eq!(deadline("abort"), ms(46_000));
    assert_eq!(deadline("stop"), ms(77_000));
    // A model switch and a compaction take the default of the table.
    assert_eq!(deadline("set_model"), ms(6_000));
    assert_eq!(deadline("compact"), ms(6_000));
    // 10,000 ms, or 15,000 ms under a Hub: the client knows the larger.
    assert_eq!(deadline("sessions.saved"), ms(15_000));
    assert_eq!(deadline("subscribe"), ms(5_000));
    // A list runs a git status of each worktree; a removal three git commands.
    assert_eq!(deadline("worktrees.list"), ms(30_000));
    assert_eq!(deadline("worktrees.remove"), ms(95_000));
    // At most four git commands of 15 s; a commit and a push run 60 s.
    assert_eq!(deadline("git.diff"), ms(65_000));
    assert_eq!(deadline("git.commit"), ms(95_000));
    assert_eq!(deadline("git.push"), ms(80_000));
    // Git commands of 30 s: two to list, five to diff, seven to restore.
    assert_eq!(deadline("checkpoints.list"), ms(70_000));
    assert_eq!(deadline("checkpoints.diff"), ms(160_000));
    assert_eq!(deadline("checkpoints.restore"), ms(220_000));
    // The server bounds the open of a session itself.
    assert_eq!(deadline("start"), None);
    assert_eq!(deadline("resume"), None);
}

#[test]
fn a_request_is_in_flight_until_its_reply_matches_it() {
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, frames) = client
        .perform(Operation::prompt("s1", "hi").unwrap())
        .unwrap();
    assert_eq!(
        sent(&[Output::Send(frames[0].clone())])[0]
            .get("op")
            .and_then(Json::as_str),
        Some("prompt")
    );
    // A `start` has no deadline, which the request keeps with it.
    let (start, _) = client
        .perform(Operation::start("/r", None).unwrap())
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
            id: id.clone(),
            result: Ok(Reply::Empty)
        }]
    );
    assert_eq!(client.outstanding(), [(start.as_str(), "start", None)]);
    // A reply of no request in flight is a break.
    let mut client = Client::new();
    welcomed(&mut client);
    let reply = json!({"type": "res", "id": "0", "ok": true, "result": {}}).to_string();
    assert!(client.receive(&reply).is_err());
}

#[test]
fn a_providers_list_reply_gives_each_provider() {
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, _) = client.perform(Operation::providers_list()).unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"providers": [
        {"id": "openai", "kind": "api", "available": false, "models": ["gpt-5", "o3"]},
        {"id": "codex", "kind": "harness", "available": true, "models": ["gpt-5"],
         "model_info": [{"id": "gpt-5", "display_name": "gpt-5", "billing": "subscription",
                         "context_window": 400000, "effort_levels": ["low", "high"],
                         "default_effort": "low", "legacy": true}]}
    ]}})
    .to_string();
    assert_eq!(
        client.receive(&reply).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::Providers(vec![
                Provider {
                    id: "openai".into(),
                    harness: false,
                    available: false,
                    models: vec!["gpt-5".into(), "o3".into()],
                    model_info: vec![],
                },
                Provider {
                    id: "codex".into(),
                    harness: true,
                    available: true,
                    models: vec!["gpt-5".into()],
                    model_info: vec![ModelInfo {
                        id: "gpt-5".into(),
                        display_name: "gpt-5".into(),
                        subscription: true,
                        context_window: Some(400_000),
                        effort_levels: vec!["low".into(), "high".into()],
                        default_effort: Some("low".into()),
                        legacy: true,
                    }],
                },
            ]))
        }]
    );
    // A kind that the schema does not name is a break.
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, _) = client.perform(Operation::providers_list()).unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"providers": [
        {"id": "x", "kind": "local", "available": true, "models": []}
    ]}})
    .to_string();
    assert!(client.receive(&reply).is_err());
    // A billing that the schema does not name is a break.
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, _) = client.perform(Operation::providers_list()).unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"providers": [
        {"id": "x", "kind": "api", "available": true, "models": ["m"],
         "model_info": [{"id": "m", "display_name": "m", "billing": "free",
                         "context_window": null, "effort_levels": [], "default_effort": null}]}
    ]}})
    .to_string();
    assert!(client.receive(&reply).is_err());
    // A `legacy` that is not a boolean is a break.
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, _) = client.perform(Operation::providers_list()).unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"providers": [
        {"id": "x", "kind": "api", "available": true, "models": ["m"],
         "model_info": [{"id": "m", "display_name": "m", "billing": "api",
                         "context_window": null, "effort_levels": [], "default_effort": null,
                         "legacy": "yes"}]}
    ]}})
    .to_string();
    assert!(client.receive(&reply).is_err());
}

#[test]
fn voice_audio_is_checked_by_its_base64_bytes() {
    let at = "A".repeat(MAX_AUDIO_BASE64_BYTES);
    assert!(Operation::voice_transcribe(&at, Transcribe::default()).is_ok());
    let over = "A".repeat(MAX_AUDIO_BASE64_BYTES + 1);
    for audio in ["", over.as_str()] {
        assert_eq!(
            Operation::voice_transcribe(audio, Transcribe::default()),
            Err(Invalid::Audio)
        );
    }
    assert_eq!(MAX_AUDIO_BASE64_BYTES, 34_952_536);
    assert_eq!(
        deadline("voice.transcribe"),
        Some(Duration::from_millis(155_000))
    );
}

#[test]
fn a_voice_transcribe_reply_gives_the_transcript() {
    let mut client = Client::new();
    welcomed(&mut client);
    let operation = Operation::voice_transcribe("AAAA", Transcribe::default()).unwrap();
    assert_eq!(operation.session(), None);
    let (id, _) = client.perform(operation).unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"text": "hello"}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::Transcript("hello".into()))
        }]
    );
    // A server with no transcriber answers `unavailable`.
    let (id, _) = client
        .perform(Operation::voice_transcribe("AAAA", Transcribe::default()).unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": false,
        "error": {"code": "unavailable", "text": "no voice transcriber is configured"}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Err((
                "unavailable".into(),
                "no voice transcriber is configured".into()
            ))
        }]
    );
    // A result with no text is a break.
    let (id, _) = client
        .perform(Operation::voice_transcribe("AAAA", Transcribe::default()).unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {}});
    assert!(client.receive(&reply.to_string()).is_err());
}

#[test]
fn a_worktree_branch_and_base_are_checked_as_the_server_checks_them() {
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
    assert_eq!(
        Operation::worktrees_list(&"a".repeat(MAX_CWD_BYTES + 1)),
        Err(Invalid::CwdTooLarge)
    );
}

#[test]
fn the_worktree_replies_give_the_worktree_and_the_list() {
    let mut client = Client::new();
    welcomed(&mut client);
    let new = NewWorktree {
        branch: "one".into(),
        ..NewWorktree::default()
    };
    let (id, _) = client
        .perform(Operation::start_worktree("/r", None, new).unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {
        "session": "AAAAAAAAAAAA",
        "worktree": {"path": "/w/one", "branch": "helyx/one"}
    }})
    .to_string();
    assert_eq!(
        client.receive(&reply).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::WorktreeSession {
                session: "AAAAAAAAAAAA".into(),
                worktree: StartedWorktree {
                    path: "/w/one".into(),
                    branch: "helyx/one".into(),
                },
            })
        }]
    );

    let (id, _) = client
        .perform(Operation::worktrees_list("/r").unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"worktrees": [
        {"path": "/r", "branch": "main", "head": "abc", "dirty": 0, "ahead": 1, "behind": 2},
        {"path": "/w/one", "branch": null, "head": null, "dirty": 3, "ahead": null, "behind": null}
    ]}})
    .to_string();
    assert_eq!(
        client.receive(&reply).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::Worktrees(vec![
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
            ]))
        }]
    );

    let (id, _) = client
        .perform(Operation::worktrees_remove("/w/one", false).unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": false,
        "error": {"code": "dirty_worktree", "text": "the worktree has changes"}})
    .to_string();
    assert_eq!(
        client.receive(&reply).unwrap(),
        [Output::Reply {
            id,
            result: Err(("dirty_worktree".into(), "the worktree has changes".into()))
        }]
    );

    // A dirty count that is not an integer is a break.
    let (id, _) = client
        .perform(Operation::worktrees_list("/r").unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"worktrees": [
        {"path": "/r", "branch": "main", "head": "abc", "dirty": "0", "ahead": null, "behind": null}
    ]}})
    .to_string();
    assert!(client.receive(&reply).is_err());
}

#[test]
fn the_git_operations_check_their_input() {
    let diff = |scope, base| Operation::git_diff("/r", scope, base);
    assert_eq!(
        diff(DiffScope::Uncommitted, Some("main")),
        Err(Invalid::Base)
    );
    assert_eq!(diff(DiffScope::Branch, Some("-x")), Err(Invalid::Base));
    for message in ["", " \n", "a\0b"] {
        assert_eq!(
            Operation::git_commit("/r", message, None),
            Err(Invalid::Message),
            "{message:?}"
        );
    }
    for paths in [vec![], vec![String::new()], vec!["a\0".to_owned()]] {
        assert_eq!(
            Operation::git_commit("/r", "m", Some(paths)),
            Err(Invalid::Paths)
        );
    }
    assert_eq!(
        Operation::git_push(&"a".repeat(MAX_CWD_BYTES + 1)),
        Err(Invalid::CwdTooLarge)
    );
}

#[test]
fn the_git_replies_give_the_diff_the_sha_and_the_output() {
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, _) = client
        .perform(Operation::git_diff("/r", DiffScope::Uncommitted, None).unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {
    "diff": "diff --git a/a b/a\n", "truncated": false, "files": [
        {"path": "a", "status": "modified", "added": 1, "removed": 2},
        {"path": "n", "status": "untracked", "added": null, "removed": null}
    ]}})
    .to_string();
    assert_eq!(
        client.receive(&reply).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::GitDiff {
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
            })
        }]
    );

    let (id, _) = client
        .perform(Operation::git_commit("/r", "m", None).unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"sha": "abc"}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::GitCommit("abc".into()))
        }]
    );

    let (id, _) = client.perform(Operation::git_push("/r").unwrap()).unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"output": "done"}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::GitPush("done".into()))
        }]
    );

    // A status that the schema does not name is a break.
    let (id, _) = client
        .perform(Operation::git_diff("/r", DiffScope::Branch, None).unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {
    "diff": "", "truncated": false, "files": [
        {"path": "a", "status": "renamed", "added": 1, "removed": 2}
    ]}})
    .to_string();
    assert!(client.receive(&reply).is_err());
}

#[test]
fn a_checkpoints_diff_takes_only_checkpoints_of_its_session() {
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
    let operation = Operation::checkpoints_diff("s1", "t1", None).unwrap();
    assert_eq!(operation.session(), Some("s1"));
    assert_eq!(
        Operation::checkpoints_restore("s1", "t1").session(),
        Some("s1")
    );
}

#[test]
fn the_checkpoint_replies_give_the_list_the_diff_and_the_restore() {
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, _) = client.perform(Operation::checkpoints_list("s1")).unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"checkpoints": [
        {"turn_id": "t2", "ref": "refs/helyx/checkpoints/s1/t2", "sha": "b", "created_at": 2},
        {"turn_id": "t1", "ref": "refs/helyx/checkpoints/s1/t1", "sha": "a", "created_at": 1}
    ]}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::CheckpointsList(vec![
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
            ]))
        }]
    );

    let (id, _) = client
        .perform(Operation::checkpoints_diff("s1", "t1", Some("t2")).unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true,
        "result": {"diff": "-a\n+b\n", "truncated": true}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::CheckpointsDiff {
                diff: "-a\n+b\n".into(),
                truncated: true
            })
        }]
    );

    let (id, _) = client
        .perform(Operation::checkpoints_restore("s1", "t1"))
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true,
        "result": {"restored": true, "turn_id": "t1"}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::CheckpointsRestore {
                turn_id: "t1".into()
            })
        }]
    );

    // A checkpoint with no created_at is a break.
    let (id, _) = client.perform(Operation::checkpoints_list("s1")).unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"checkpoints": [
        {"turn_id": "t1", "ref": "r", "sha": "a"}
    ]}});
    assert!(client.receive(&reply.to_string()).is_err());
}

#[test]
fn a_session_organize_reply_gives_the_record() {
    let record = json!({"session": "s1", "owner": {"id": "u1", "name": "ada"},
        "project": null, "title": "", "labels": [], "visibility": "private",
        "archived": false, "created_at": 1, "updated_at": 1, "cwd": "/r",
        "model": "fake/echo", "prompt": "", "active_at": 1, "parent": null,
        "status": "idle", "pinned": true, "snoozed_until": null, "settled_at": null,
        "archived_at": null, "last_read_seq": 0, "inbox": "active", "unread": false});
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, _) = client
        .perform(Operation::session_organize("s1", Organize::Pin))
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"record": record}});
    let outputs = client.receive(&reply.to_string()).unwrap();
    let [
        Output::Reply {
            result: Ok(Reply::Record(record)),
            ..
        },
    ] = outputs.as_slice()
    else {
        panic!("{outputs:?}")
    };
    assert!(record.inbox.pinned);
    assert_eq!(record.session, "s1");
}

#[test]
fn a_request_waits_for_the_welcome_and_is_not_queued() {
    let mut client = Client::new();
    client.connect(Credential::none());
    client.receive(CHALLENGE).unwrap();
    assert_eq!(
        client.perform(Operation::abort("s1")),
        Err(Refusal::NotReady)
    );
    assert!(client.outstanding().is_empty());
    // After a close, nothing of the old connection waits for the next one.
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, _) = client.perform(Operation::abort("s1")).unwrap();
    assert_eq!(client.closed(None).unknown, [(id, "abort".to_owned())]);
    assert_eq!(
        client.perform(Operation::abort("s1")),
        Err(Refusal::NotReady)
    );
}

#[test]
fn a_lost_reply_is_unknown_and_never_sent_again() {
    let mut client = Client::new();
    welcomed(&mut client);
    let (prompt, _) = client
        .perform(Operation::prompt("s1", "hi").unwrap())
        .unwrap();
    let (abort, _) = client.perform(Operation::abort("s1")).unwrap();
    let closed = client.closed(None);
    assert_eq!(closed.next, Next::Reconnect);
    assert_eq!(
        closed.unknown,
        [(prompt, "prompt".to_owned()), (abort, "abort".to_owned())]
    );
    // The next connection states no intent of its own: neither goes again.
    client.connect(Credential::none());
    client.receive(CHALLENGE).unwrap();
    assert_eq!(client.receive(WELCOME).unwrap(), [Output::Welcome]);
    assert!(client.outstanding().is_empty());
    // A `start` and a `resume` have no session, and a lost reply of one is
    // unknown too.
    let mut client = Client::new();
    welcomed(&mut client);
    let (start, _) = client
        .perform(Operation::start("/r", None).unwrap())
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
}

#[test]
fn a_reconciling_request_is_not_a_lost_reply() {
    let mut client = Client::new();
    // The subscribe waits for the welcome, so the intent outlives it.
    client.subscribe("s1").unwrap();
    welcomed(&mut client);
    // Its subscribe is in flight: the intent of the host, not one of its
    // operations.
    assert!(client.outstanding().is_empty());
    let closed = client.closed(None);
    assert!(closed.unknown.is_empty());
    assert_eq!(closed.next, Next::Reconnect);
    // The next connection states the intent again.
    let outputs = {
        client.connect(Credential::none());
        client.receive(CHALLENGE).unwrap();
        client.receive(WELCOME).unwrap()
    };
    assert_eq!(outputs.len(), 2, "{outputs:?}");
    assert_eq!(
        sent(&outputs)[0].get("op").and_then(Json::as_str),
        Some("subscribe")
    );
}

#[test]
fn a_break_ends_the_connection_and_its_requests() {
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, _) = client.perform(Operation::abort("s1")).unwrap();
    // A frame that is not a server frame after the welcome.
    assert!(client.receive(r#"{"type":"nope"}"#).is_err());
    let closed = client.closed(None);
    assert_eq!(closed.next, Next::Stop);
    assert_eq!(closed.unknown, [(id, "abort".to_owned())]);
}

/// The params of `operation` as JSON, to compare with `json!`.
fn params(operation: &Operation) -> serde_json::Value {
    serde_json::from_str(&operation.params().encode()).unwrap()
}

#[test]
fn a_sessions_search_checks_its_query_limit_and_folder() {
    let search = Operation::sessions_search("flaky test", Some("/repo"), Some(5)).unwrap();
    assert_eq!(search.name(), "sessions.search");
    assert_eq!(search.session(), None);
    assert_eq!(
        params(&search),
        json!({"query": "flaky test", "cwd": "/repo", "limit": 5})
    );
    assert_eq!(
        params(&Operation::sessions_search("x", None, None).unwrap()),
        json!({"query": "x"})
    );
    let long = "a".repeat(MAX_QUERY_BYTES + 1);
    for query in ["", " \t", long.as_str()] {
        assert_eq!(
            Operation::sessions_search(query, None, None),
            Err(Invalid::Query)
        );
    }
    for limit in [0, MAX_SEARCH_LIMIT + 1] {
        assert_eq!(
            Operation::sessions_search("x", None, Some(limit)),
            Err(Invalid::SearchLimit)
        );
    }
    let cwd = "a".repeat(MAX_CWD_BYTES + 1);
    assert_eq!(
        Operation::sessions_search("x", Some(&cwd), None),
        Err(Invalid::CwdTooLarge)
    );
    assert_eq!(
        deadline("sessions.search"),
        Some(Duration::from_millis(6_000))
    );
}

#[test]
fn a_session_aside_and_a_handoff_check_their_text_and_model() {
    let aside = Operation::session_aside("s1", "why?", Some("fake/echo")).unwrap();
    assert_eq!(aside.name(), "session.aside");
    assert_eq!(aside.session(), Some("s1"));
    assert_eq!(
        params(&aside),
        json!({"session": "s1", "text": "why?", "model": "fake/echo"})
    );
    let handoff = Operation::session_handoff("s1", Some("the tests"), None).unwrap();
    assert_eq!(handoff.name(), "session.handoff");
    assert_eq!(handoff.session(), Some("s1"));
    assert_eq!(
        params(&handoff),
        json!({"session": "s1", "goal": "the tests"})
    );
    assert_eq!(
        params(&Operation::session_handoff("s1", None, None).unwrap()),
        json!({"session": "s1"})
    );

    let at = "a".repeat(MAX_ASIDE_BYTES);
    let over = "a".repeat(MAX_ASIDE_BYTES + 1);
    assert!(Operation::session_aside("s1", &at, None).is_ok());
    assert_eq!(
        Operation::session_aside("s1", &over, None),
        Err(Invalid::AsideTooLarge)
    );
    assert_eq!(
        Operation::session_handoff("s1", Some(&over), None),
        Err(Invalid::AsideTooLarge)
    );
    assert_eq!(
        Operation::session_aside("s1", "why?", Some("no ref")),
        Err(Invalid::ModelRef)
    );
    assert_eq!(
        Operation::session_handoff("s1", None, Some("no ref")),
        Err(Invalid::ModelRef)
    );
    for op in ["session.aside", "session.handoff"] {
        assert_eq!(deadline(op), Some(Duration::from_millis(35_000)));
    }
}

#[test]
fn the_replies_of_search_aside_and_handoff_are_typed() {
    let mut client = Client::new();
    welcomed(&mut client);

    let (id, _) = client
        .perform(Operation::sessions_search("flaky", None, None).unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"items": [
        {"id": "s1", "cwd": "/repo", "model": "fake/echo", "mtime": 7, "snippet": "the flaky test"}
    ]}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::SessionsSearch(vec![SearchHit {
                id: "s1".into(),
                cwd: "/repo".into(),
                model: "fake/echo".into(),
                mtime: 7,
                snippet: "the flaky test".into(),
            }]))
        }]
    );

    let (id, _) = client
        .perform(Operation::session_aside("s1", "why?", None).unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"text": "because"}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::Aside("because".into()))
        }]
    );

    let (id, _) = client
        .perform(Operation::session_handoff("s1", None, None).unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true,
        "result": {"prompt": "Continue.", "source_session": "s1"}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::Handoff {
                prompt: "Continue.".into(),
                source_session: "s1".into()
            })
        }]
    );
}

#[test]
fn the_pair_ops_check_their_kind_and_name() {
    let create = Operation::pair_create("client", "iphone_2").unwrap();
    assert_eq!(create.name(), "pair.create");
    assert_eq!(create.session(), None);
    assert_eq!(
        params(&create),
        json!({"kind": "client", "name": "iphone_2"})
    );

    let revoke = Operation::pair_revoke("client", "box").unwrap();
    assert_eq!(revoke.name(), "pair.revoke");
    assert_eq!(params(&revoke), json!({"kind": "client", "name": "box"}));

    let list = Operation::pair_list();
    assert_eq!(list.name(), "pair.list");
    assert_eq!(params(&list), json!({}));

    assert_eq!(
        Operation::pair_create("owner", "phone"),
        Err(Invalid::PeerKind)
    );
    assert_eq!(
        Operation::pair_create("hands", "box"),
        Err(Invalid::PeerKind)
    );
    assert_eq!(
        Operation::pair_revoke("hands", "box"),
        Err(Invalid::PeerKind)
    );
    assert_eq!(Operation::pair_revoke("", "phone"), Err(Invalid::PeerKind));
    let at = "a".repeat(MAX_PEER_NAME_BYTES);
    let over = "a".repeat(MAX_PEER_NAME_BYTES + 1);
    assert!(Operation::pair_create("client", &at).is_ok());
    for name in ["", over.as_str(), "iPhone", "my-phone", "my phone", "telé"] {
        assert_eq!(
            Operation::pair_create("client", name),
            Err(Invalid::PeerName),
            "{name}"
        );
        assert_eq!(
            Operation::pair_revoke("client", name),
            Err(Invalid::PeerName),
            "{name}"
        );
    }
    for op in ["pair.create", "pair.list", "pair.revoke"] {
        assert_eq!(deadline(op), Some(Duration::from_millis(6_000)));
    }
}

#[test]
fn the_replies_of_the_pair_ops_are_typed() {
    let mut client = Client::new();
    welcomed(&mut client);

    let (id, _) = client
        .perform(Operation::pair_create("client", "iphone").unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {
        "link": "helyx-pair:1:eyJhIjoiaG9zdDo0MzE3In0", "expires_ms": 600_000
    }});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::PairCreated {
                link: "helyx-pair:1:eyJhIjoiaG9zdDo0MzE3In0".into(),
                expires_ms: 600_000,
            })
        }]
    );

    let (id, _) = client.perform(Operation::pair_list()).unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"peers": [
        {"kind": "client", "name": "iphone", "created_at": 1_765_000_000, "connected": true},
        {"kind": "client", "name": "macbook", "created_at": 1_764_000_000, "connected": false}
    ]}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::PairList {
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
                ]
            })
        }]
    );

    let (id, _) = client
        .perform(Operation::pair_revoke("client", "iphone").unwrap())
        .unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {}});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Ok(Reply::PairRevoked)
        }]
    );

    let (id, _) = client.perform(Operation::pair_list()).unwrap();
    let reply = json!({"type": "res", "id": id, "ok": false, "error": {
        "code": "no_public_listener", "text": "the server has no public listener"
    }});
    assert_eq!(
        client.receive(&reply.to_string()).unwrap(),
        [Output::Reply {
            id,
            result: Err((
                "no_public_listener".into(),
                "the server has no public listener".into()
            ))
        }]
    );

    let (id, _) = client.perform(Operation::pair_list()).unwrap();
    let reply = json!({"type": "res", "id": id, "ok": true, "result": {"peers": [
        {"kind": "owner", "name": "x", "created_at": 1, "connected": false}
    ]}});
    assert!(client.receive(&reply.to_string()).is_err());
}

/// The JSON object `text` as params.
fn object_params(text: &str) -> Json {
    decode(text).unwrap()
}

#[test]
fn a_custom_op_carries_its_name_and_params_as_they_are() {
    let operation = Operation::custom_json("todo.add", r#"{"title":"milk","n":1.5}"#).unwrap();
    assert_eq!(operation.name(), "todo.add");
    assert_eq!(operation.session(), None);
    assert_eq!(params(&operation), json!({"title": "milk", "n": 1.5}));
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, frames) = client.perform(operation).unwrap();
    let frame: serde_json::Value = serde_json::from_str(&frames[0]).unwrap();
    assert_eq!(
        frame,
        json!({"type": "req", "id": id, "op": "todo.add", "params": {"title": "milk", "n": 1.5}})
    );
    // Custom ops record the server's max extension deadline (300 s).
    assert_eq!(
        client.outstanding(),
        [(id.as_str(), "todo.add", Some(MAX_CUSTOM_DEADLINE))]
    );
    assert_eq!(client.closed(None).unknown, [(id, "todo.add".to_owned())]);
}

#[test]
fn a_custom_op_checks_its_name() {
    let empty = || object_params("{}");
    for op in ["a", "todo.add", "Todo_Add-2", &"a".repeat(MAX_OP_BYTES)] {
        assert!(Operation::custom(op, empty()).is_ok(), "{op}");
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
        assert_eq!(Operation::custom(op, empty()), Err(Invalid::Op), "{op:?}");
    }
    // The client keeps the state of a subscription: it does not go blind.
    for op in [
        "subscribe",
        "unsubscribe",
        "records.subscribe",
        "records.unsubscribe",
    ] {
        assert_eq!(
            Operation::custom(op, empty()),
            Err(Invalid::OpSubscription),
            "{op}"
        );
    }
}

#[test]
fn a_custom_op_checks_its_params_at_the_bounds_of_a_request() {
    for text in ["[]", "null", "1", r#""x""#] {
        assert_eq!(
            Operation::custom_json("x.y", text),
            Err(Invalid::ParamsNotObject),
            "{text}"
        );
    }
    assert_eq!(
        Operation::custom_json("x.y", "{"),
        Err(Invalid::ParamsNotJson)
    );
    // A number that the host made and that is not JSON never goes.
    let nan = Json::Object(vec![("n".into(), Json::Number("NaN".into()))]);
    assert_eq!(Operation::custom("x.y", nan), Err(Invalid::ParamsNotJson));
    // The depth counts the object of the params.
    let nested = |depth: usize| {
        (1..depth).fold(Json::Object(vec![]), |inner, _| {
            Json::Object(vec![("k".into(), inner)])
        })
    };
    assert!(Operation::custom("x.y", nested(MAX_PARAMS_DEPTH)).is_ok());
    assert_eq!(
        Operation::custom("x.y", nested(MAX_PARAMS_DEPTH + 1)),
        Err(Invalid::ParamsTooLarge)
    );
    // The values: the object, its key, the array, and each item.
    let items = |n: usize| Json::Object(vec![("k".into(), Json::Array(vec![Json::Null; n]))]);
    assert!(Operation::custom("x.y", items(MAX_PARAMS_VALUES - 3)).is_ok());
    assert_eq!(
        Operation::custom("x.y", items(MAX_PARAMS_VALUES - 2)),
        Err(Invalid::ParamsTooLarge)
    );
    // `custom_json` enforces byte, value, and depth bounds during decode.
    let huge_text = format!(r#"{{"k":"{}"}}"#, "a".repeat(REQUEST_BYTES));
    assert_eq!(
        Operation::custom_json("x.y", &huge_text),
        Err(Invalid::ParamsTooLarge)
    );
    let dense_array = format!(
        r#"{{"k":[{}]}}"#,
        std::iter::repeat_n("0", MAX_PARAMS_VALUES - 2)
            .collect::<Vec<_>>()
            .join(",")
    );
    assert_eq!(
        Operation::custom_json("x.y", &dense_array),
        Err(Invalid::ParamsTooLarge)
    );
    let deep_json = format!(
        "{}{}",
        r#"{"k":"#.repeat(MAX_PARAMS_DEPTH),
        "{}".to_owned() + &"}".repeat(MAX_PARAMS_DEPTH)
    );
    assert_eq!(
        Operation::custom_json("x.y", &deep_json),
        Err(Invalid::ParamsTooLarge)
    );
}

#[test]
fn a_custom_op_at_the_depth_limit_round_trips_through_wire_decode() {
    let nested = (1..MAX_PARAMS_DEPTH).fold(Json::Object(vec![]), |inner, _| {
        Json::Object(vec![("k".into(), inner)])
    });
    let op = Operation::custom("todo.echo", nested.clone()).unwrap();
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, _) = client.perform(op).unwrap();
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
}

#[test]
fn the_largest_params_of_a_custom_op_fit_the_request_of_the_longest_id() {
    // `{"type":"req","id":"<20 digits>","op":"x.y","params":{"k":"..."}}`.
    let around = r#"{"type":"req","id":"","op":"x.y","params":{"k":""}}"#.len() + 20;
    let text = |bytes: usize| Json::Object(vec![("k".into(), Json::String("a".repeat(bytes)))]);
    let fits = Operation::custom("x.y", text(REQUEST_BYTES - around)).unwrap();
    let mut client = Client::new();
    welcomed(&mut client);
    assert!(client.perform(fits).is_ok());
    assert_eq!(
        Operation::custom("x.y", text(REQUEST_BYTES - around + 1)),
        Err(Invalid::ParamsTooLarge)
    );
}

/// A client with the custom op `op` in flight, and the id of its request.
fn custom_in_flight(op: &str) -> (Client, String) {
    let mut client = Client::new();
    welcomed(&mut client);
    let (id, _) = client
        .perform(Operation::custom_json(op, "{}").unwrap())
        .unwrap();
    (client, id)
}

#[test]
fn the_reply_of_a_custom_op_is_its_result_object_as_it_came() {
    let (mut client, id) = custom_in_flight("todo.list");
    let res = json!({"type": "res", "id": id, "ok": true,
        "result": {"items": [{"id": 1, "done": false}], "next": null}});
    let outputs = client.receive(&res.to_string()).unwrap();
    assert_eq!(
        outputs,
        [Output::Reply {
            id,
            result: Ok(Reply::Custom {
                op: "todo.list".into(),
                result: decode(r#"{"items":[{"id":1,"done":false}],"next":null}"#).unwrap(),
            }),
        }]
    );
    assert!(client.outstanding().is_empty());
}

#[test]
fn a_custom_op_with_the_name_of_a_typed_op_is_read_with_no_schema() {
    // The result of a typed `worktrees.list` has `worktrees`: a custom one
    // takes any object, and the typed one stays strict.
    let (mut client, id) = custom_in_flight("worktrees.list");
    let res = json!({"type": "res", "id": id, "ok": true, "result": {"other": 1}});
    let outputs = client.receive(&res.to_string()).unwrap();
    assert_eq!(
        outputs,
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
    let res = json!({"type": "res", "id": typed, "ok": true, "result": {"other": 1}});
    assert!(client.receive(&res.to_string()).is_err());
}

#[test]
fn a_custom_op_takes_the_error_code_of_its_extension() {
    for code in ["todo_list_full", "not-found", "todo.full", &"a".repeat(64)] {
        let (mut client, id) = custom_in_flight("todo.add");
        let res = json!({"type": "res", "id": id, "ok": false,
            "error": {"code": code, "text": "100 items"}});
        assert_eq!(
            client.receive(&res.to_string()).unwrap(),
            [Output::Reply {
                id,
                result: Err((code.into(), "100 items".into())),
            }],
            "{code}"
        );
    }
    // Quirky string error codes from a custom extension degrade to "failed"
    // for that single request rather than breaking the whole connection.
    for quirky in ["", "Bad Code", "has:colon", &"a".repeat(65)] {
        let (mut client, id) = custom_in_flight("todo.add");
        let res = json!({"type": "res", "id": id, "ok": false,
            "error": {"code": quirky, "text": "detail"}});
        assert_eq!(
            client.receive(&res.to_string()).unwrap(),
            [Output::Reply {
                id,
                result: Err(("failed".into(), "detail".into())),
            }],
            "{quirky}"
        );
    }
    // A typed op takes only the codes of the wire.
    let (mut client, _) = custom_in_flight("todo.add");
    let (typed, _) = client.perform(Operation::abort("s1")).unwrap();
    let res = json!({"type": "res", "id": typed, "ok": false,
        "error": {"code": "todo_list_full", "text": "100 items"}});
    assert!(client.receive(&res.to_string()).is_err());
}

#[test]
fn a_custom_reply_that_is_not_of_the_wire_is_a_break() {
    let broken = [
        json!({"ok": true, "result": [1]}),
        json!({"ok": true, "result": "x"}),
        json!({"ok": true}),
        json!({"ok": false, "error": {"code": 7, "text": "t"}}),
        json!({"ok": false, "error": {"code": "failed"}}),
    ];
    for mut res in broken {
        let (mut client, id) = custom_in_flight("todo.add");
        res["type"] = json!("res");
        res["id"] = json!(id);
        assert!(client.receive(&res.to_string()).is_err(), "{res}");
    }
}

#[test]
fn expiring_a_custom_op_recovers_its_slot_and_ignores_a_late_reply() {
    let mut client = Client::new();
    welcomed(&mut client);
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
    // The connection still processes replies for active requests.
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
