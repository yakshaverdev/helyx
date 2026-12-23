//! The rows of a transcript: each result with its call, derived on read.

mod common;
use common::j;
use helyx_client_core::message::{Block, Message};
use helyx_client_core::transcript::{Row, open_calls, rows};
use serde_json::json;

#[track_caller]
fn msg(id: &str, role: &str, calls: &[&str]) -> Message {
    let content: Vec<_> = calls
        .iter()
        .map(|c| json!({"type": "tool_call", "id": c, "name": "bash", "arguments": {}}))
        .collect();
    let raw = json!({"id": id, "role": role, "content": content});
    Message::parse(&j(&raw)).unwrap()
}

#[track_caller]
fn res(id: &str, call_id: Option<&str>) -> Message {
    let raw = json!({"id": id, "role": "tool_result", "content": [],
                     "is_error": false, "tool_call_id": call_id});
    Message::parse(&j(&raw)).unwrap()
}

/// Each row as text: `m:<id>`, `c:<call id>=<result id or ->`, `o:<id>`.
fn shape(messages: &[Message]) -> Vec<String> {
    rows(messages)
        .iter()
        .map(|row| match row {
            Row::Message(m) => format!("m:{}", m.id),
            Row::Call {
                call: Block::ToolCall { id, .. },
                result,
            } => format!("c:{id}={}", result.map_or("-", |r| r.id.as_str())),
            Row::Call { .. } => panic!("unexpected block in call row"),
            Row::Orphan(m) => format!("o:{}", m.id),
        })
        .collect()
}

#[test]
fn row_pairing_and_orphans() {
    let a = |id: &str, calls: &[&str]| msg(id, "assistant", calls);
    let oldest = [
        a("a1", &["c1", "c2"]),
        a("a2", &["c1", "c2"]),
        res("r1", Some("c1")),
        res("r2", Some("c1")),
        res("r3", Some("c2")),
    ];
    assert_eq!(
        shape(&oldest),
        ["m:a1", "c:c1=r1", "c:c2=r3", "m:a2", "c:c1=r2", "c:c2=-"]
    );

    let user = msg("u1", "user", &["c1"]);
    let user_call = [user, a("a1", &["c1"]), res("r1", Some("c1"))];
    assert_eq!(shape(&user_call), ["m:u1", "m:a1", "c:c1=r1"]);

    let orphans = [
        res("r0", Some("c1")),
        a("a1", &["c1"]),
        res("r1", Some("c1")),
        res("r2", Some("c1")),
        res("r3", None),
        res("r4", Some("c9")),
    ];
    assert_eq!(
        shape(&orphans),
        ["o:r0", "m:a1", "c:c1=r1", "o:r2", "o:r3", "o:r4"]
    );
}

#[test]
fn open_calls_tracks_oldest_open_row_per_id() {
    let a = |id: &str| msg(id, "assistant", &["c1", "c2"]);
    let messages = [a("a1"), res("r1", Some("c1")), a("a2"), a("a3")];
    // m:a1 c:c1=r1 c:c2=- m:a2 c:c1=- c:c2=- m:a3 c:c1=- c:c2=-
    let open = open_calls(&rows(&messages));
    for (id, expected) in [("c1", Some(&4)), ("c2", Some(&2)), ("c9", None)] {
        assert_eq!(open.get(id), expected, "open_calls({id})");
    }
}
