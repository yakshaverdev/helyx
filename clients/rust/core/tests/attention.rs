//! The attention of a change of the followed session: an ask that blocks the
//! turn first, then a turn that ended badly, then one that ended well.

mod common;
use common::{j, snapshot_json};
use helyx_client_core::attention::{Attention, MAX_ATTENTION_BYTES, Seen, attention};
use helyx_client_core::event::{Event, parse_event};
use helyx_client_core::fold::State;
use helyx_client_core::frame::Subscribed;
use helyx_client_core::message::Snapshot;
use serde_json::{Value, json};

#[track_caller]
fn snapshot(instance_id: &str, turn: Value) -> Subscribed {
    Subscribed::Snapshot(Box::new(
        Snapshot::parse(&j(&snapshot_json(instance_id, turn))).unwrap(),
    ))
}

#[track_caller]
fn event(instance_id: &str, seq: u64, kind: &str, data: Value) -> Event {
    let raw = json!({"type": kind, "session_id": "s1", "instance_id": instance_id,
                     "turn_id": "t1", "seq": seq, "data": data});
    parse_event(&j(&raw)).unwrap()
}

/// A state after its snapshot: a running turn when `running`.
#[track_caller]
fn subscribed(instance_id: &str, running: bool) -> State {
    let turn = if running {
        json!({"id": "t1", "partial": null, "elapsed_ms": 0})
    } else {
        Value::Null
    };
    let mut state = State::default();
    state.subscribed(snapshot(instance_id, turn)).unwrap();
    state
}

/// Applies `pre` events to a fresh snapshot, captures `Seen`, then applies
/// `events` and returns the resulting `Attention`.
#[track_caller]
fn after(running: bool, pre: &[(&str, Value)], events: &[(&str, Value)]) -> Option<Attention> {
    let mut state = subscribed("i1", running);
    let mut seq = 5;
    for (kind, data) in pre {
        let ev = event("i1", seq, kind, data.clone());
        state.apply(ev).unwrap();
        seq += 1;
    }
    let before = Seen::of(&state);
    for (kind, data) in events {
        let ev = event("i1", seq, kind, data.clone());
        state.apply(ev).unwrap();
        seq += 1;
    }
    attention(&before, &state)
}

fn ask(tool: &str, request: Value) -> (&'static str, Value) {
    let data = json!({"ask_id": "k1", "call_id": "c1", "tool": tool, "request": request});
    ("ask", data)
}

fn form(text: &str) -> (&'static str, Value) {
    ask("question", json!({"kind": "form", "text": text}))
}

fn end(outcome: &str) -> (&'static str, Value) {
    ("turn_end", json!({"outcome": outcome}))
}

#[test]
fn turn_end_and_ask_transitions() {
    use Attention::{Done, Failed, Waiting};

    let reply = json!({"message": {"id": "a1", "role": "assistant",
                       "content": [{"type": "text", "text": "first line\nsecond line"}]}});
    let posted = after(
        false,
        &[("turn_start", json!({})), ("message_end", reply)],
        &[end("done")],
    );
    assert_eq!(posted, Some(Done("first line".into())));

    let q = "which file?";
    let stopped = "stopped by another client";
    let err = (
        "turn_end",
        json!({"outcome": "error", "error": "the provider vanished"}),
    );
    let notice = ("notice", json!({"text": stopped}));
    let approval = json!({"kind": "approval", "text": "allow bash?", "tool": "bash",
                          "provider": null, "arguments": "{}"});
    let other_kind = ask("question", json!({"kind": "question", "text": "Go?"}));
    let no_kind = ask("question", json!({"question": "Go?"}));

    for (label, events, expected) in [
        (
            "done without text",
            vec![end("done")],
            Some(Done("turn ended".into())),
        ),
        (
            "failed with error",
            vec![err],
            Some(Failed("the provider vanished".into())),
        ),
        (
            "aborted with notice",
            vec![notice, end("aborted")],
            Some(Failed(stopped.into())),
        ),
        (
            "aborted without notice",
            vec![end("aborted")],
            Some(Failed("turn aborted".into())),
        ),
        (
            "form ask while running",
            vec![form(q)],
            Some(Waiting(q.into())),
        ),
        (
            "approval ask",
            vec![ask("bash", approval)],
            Some(Waiting("allow bash?".into())),
        ),
        ("ask of another kind", vec![other_kind], None),
        ("ask with no kind", vec![no_kind], None),
        (
            "ask wins over turn_end",
            vec![form(q), end("done")],
            Some(Waiting(q.into())),
        ),
    ] {
        assert_eq!(after(true, &[], &events), expected, "{label}");
    }

    let idle_ask = after(false, &[], &[form(q)]);
    assert_eq!(idle_ask, Some(Waiting(q.into())));

    for (item, expected) in [
        (Done("first line".into()), "done: first line"),
        (
            Failed("the provider vanished".into()),
            "failed: the provider vanished",
        ),
        (Waiting(q.into()), "waiting for your answer: which file?"),
    ] {
        assert_eq!(item.line(), expected, "{expected}");
    }
}

#[test]
fn snapshot_and_other_instance_give_none() {
    let mut first = subscribed("i1", true);
    let mut second = subscribed("i2", true);
    for (state, id) in [(&mut first, "i1"), (&mut second, "i2")] {
        let ev = event(id, 5, "notice", json!({"text": "n"}));
        state.apply(ev).unwrap();
    }

    let before = Seen::of(&first);
    assert_eq!(attention(&before, &second), None);

    // A follow-up snapshot of the same instance ends the turn, but a snapshot
    // is history, and the first snapshot has no prior state.
    first.subscribed(snapshot("i1", Value::Null)).unwrap();
    assert_eq!(attention(&before, &first), None);
    assert_eq!(attention(&Seen::of(&State::default()), &first), None);
}

#[test]
fn text_is_cleaned_and_bounded_at_char_boundary() {
    let full = "a".repeat(MAX_ATTENTION_BYTES);
    // 199 bytes and a two-byte character: the cut goes back to the boundary
    // and the ellipsis follows.
    let prefix = "a".repeat(MAX_ATTENTION_BYTES - 1);
    let over = format!("{prefix}é");
    for (label, input, expected) in [
        ("exact byte bound", full.as_str(), full.clone()),
        (
            "utf8 char boundary cut",
            over.as_str(),
            format!("{prefix}…"),
        ),
        (
            "control chars and whitespace",
            "  a\u{7}\u{7}b\nc\t d  ",
            "a b c d".into(),
        ),
    ] {
        let got = after(true, &[], &[form(input)]);
        assert_eq!(got, Some(Attention::Waiting(expected)), "{label}");
    }
}
