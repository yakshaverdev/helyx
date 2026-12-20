//! The rules of the fold that the fixtures do not pin down.

use helyx_client_core::Broken;
use helyx_client_core::event::{Event, parse_event};
use helyx_client_core::fold::{ACK_EVERY, MAX_MESSAGES, MAX_NOTICES, State, ack};
use helyx_client_core::frame::Subscribed;
use helyx_client_core::message::{Block, Role, Snapshot};
use serde_json::{Value, json};

mod common;
use common::{j, s, snapshot_json};

fn snapshot(instance_id: &str, turn: Value) -> Subscribed {
    Subscribed::Snapshot(Box::new(
        Snapshot::parse(&j(&snapshot_json(instance_id, turn))).unwrap(),
    ))
}

fn event(instance_id: &str, seq: u64, kind: &str, data: Value) -> Event {
    parse_event(&j(
        &json!({"type": kind, "session_id": "s1", "instance_id": instance_id,
                        "turn_id": "t1", "seq": seq, "data": data}),
    ))
    .unwrap()
}

fn subscribed(instance_id: &str, turn: Value) -> State {
    let mut state = State::default();
    state.subscribed(snapshot(instance_id, turn)).unwrap();
    state
}

#[test]
fn an_event_before_a_snapshot_or_of_another_instance_is_a_break() {
    let mut state = State::default();
    let broken = Err(Broken("event instance"));
    assert_eq!(state.apply(event("i1", 1, "turn_start", json!({}))), broken);
    assert_eq!(state, State::default());
    let mut state = subscribed("i1", Value::Null);
    let before = state.clone();
    assert_eq!(state.apply(event("i2", 5, "turn_start", json!({}))), broken);
    assert_eq!(state, before);
    // Inside a replay too.
    let replay = vec![event("i2", 5, "turn_start", json!({}))];
    assert_eq!(state.subscribed(Subscribed::Replay(replay)), broken);
    assert_eq!(state, before);
}

#[test]
fn a_replay_to_a_state_with_no_snapshot_is_a_break() {
    let mut state = State::default();
    assert_eq!(
        state.subscribed(Subscribed::Replay(vec![])),
        Err(Broken("replay"))
    );
    let replay = vec![event("i1", 1, "turn_start", json!({}))];
    assert_eq!(
        state.subscribed(Subscribed::Replay(replay)),
        Err(Broken("replay"))
    );
    assert_eq!(state, State::default());
}

#[test]
fn an_event_that_is_not_the_next_seq_is_a_break_and_changes_nothing() {
    let notice = |seq| event("i1", seq, "notice", json!({"text": "n"}));
    let mut state = subscribed("i1", Value::Null);
    let before = state.clone();
    // A duplicate of the snapshot seq, an older one, and a gap.
    for seq in [4, 3, 0, 6, u64::MAX] {
        assert_eq!(state.apply(notice(seq)), Err(Broken("event seq")), "{seq}");
        assert_eq!(state, before);
    }
    assert_eq!(state.apply(notice(5)), Ok(()));
    assert_eq!(state.apply(notice(5)), Err(Broken("event seq")));
    assert_eq!((state.seq.to_u64(), state.notices.len()), (Some(5), 1));
}

#[test]
fn a_replay_out_of_order_stops_at_the_broken_event() {
    let mut state = subscribed("i1", Value::Null);
    let replay = [5, 6, 6, 7].map(|seq| event("i1", seq, "notice", json!({"text": "n"})));
    let result = state.subscribed(Subscribed::Replay(replay.into()));
    assert_eq!(result, Err(Broken("event seq")));
    assert_eq!((state.seq.to_u64(), state.notices.len()), (Some(6), 2));
}

#[test]
fn deltas_stream_into_the_partial_of_the_snapshot() {
    let partial =
        json!({"id": "a2", "role": "assistant", "content": [{"type": "text", "text": "wor"}]});
    let mut state = subscribed(
        "i1",
        json!({"id": "t1", "partial": partial, "elapsed_ms": 0}),
    );
    let deltas = [json!({"text_delta": "ld"}), json!({"thinking_delta": "hm"})];
    for (seq, delta) in (5..).zip(deltas) {
        state
            .apply(event("i1", seq, "message_update", delta))
            .unwrap();
    }
    let content = &state.partial.as_ref().unwrap().content;
    assert_eq!(
        content,
        &[Block::Text("world".into()), Block::Thinking("hm".into())]
    );
    assert!(state.more && state.running);
}

#[test]
fn only_an_assistant_message_streams() {
    let mut state = subscribed("i1", Value::Null);
    let user = json!({"id": "u2", "role": "user", "content": [{"type": "text", "text": "hi"}]});
    state
        .apply(event("i1", 5, "message_start", json!({"message": user})))
        .unwrap();
    state
        .apply(event("i1", 6, "message_update", json!({"text_delta": "x"})))
        .unwrap();
    assert_eq!(state.partial, None);
}

#[test]
fn a_block_of_an_unknown_kind_keeps_its_kind() {
    let mut state = subscribed("i1", Value::Null);
    let message = json!({"id": "a1", "role": "assistant", "content": [{"type": "chart", "x": 1}]});
    state
        .apply(event("i1", 5, "message_end", json!({"message": message})))
        .unwrap();
    assert_eq!(state.messages[0].content, [Block::Unknown("chart".into())]);
}

#[test]
fn an_ack_goes_when_a_frame_passes_a_multiple_of_the_cadence() {
    let frame = |seq| Some(json!({"type": "ack", "sub": "0", "seq": seq}));
    let ack = |sub, from: u64, to: u64| ack(sub, &from.into(), &to.into()).map(|frame| s(&frame));
    assert_eq!(ack("0", 0, 0), None);
    assert_eq!(ack("0", 0, ACK_EVERY - 1), None);
    assert_eq!(ack("0", ACK_EVERY - 1, ACK_EVERY), frame(ACK_EVERY));
    assert_eq!(ack("0", ACK_EVERY, ACK_EVERY + 1), None);
    // A replay from 1,020 to 1,029 passes 1,024: it acks its last seq.
    assert_eq!(ack("0", 1_020, 1_029), frame(1_029));
    // A snapshot is the credit base: no ack for it.
    assert_eq!(ack("0", 2 * ACK_EVERY, 2 * ACK_EVERY), None);
}

#[test]
fn message_end_adds_a_user_or_assistant_message_and_not_a_tool_result() {
    let partial = json!({"id": "a2", "role": "assistant", "content": []});
    let mut state = subscribed(
        "i1",
        json!({"id": "t1", "partial": partial, "elapsed_ms": 0}),
    );
    let message =
        |id: &str, role: &str| json!({"message": {"id": id, "role": role, "content": []}});
    state
        .apply(event("i1", 5, "message_end", message("u2", "user")))
        .unwrap();
    assert!(state.partial.is_some());
    let result = json!({"message": {"id": "r1", "role": "tool_result", "content": [],
                                    "tool_call_id": "c1", "is_error": false}});
    state.apply(event("i1", 6, "message_end", result)).unwrap();
    state
        .apply(event("i1", 7, "message_end", message("a3", "assistant")))
        .unwrap();
    let ids: Vec<_> = state.messages.iter().map(|m| m.id.as_str()).collect();
    assert_eq!(ids, ["u2", "a3"]);
    assert_eq!(state.partial, None);
}

/// The totals of a snapshot with no usage counted.
fn no_totals() -> Value {
    json!({"input": 0, "output": 0, "cache_read": 0, "cache_write": 0,
           "cost": null, "unknown": false, "list": false})
}

/// A snapshot of `instance_id` with `usage` and `context`.
fn snapshot_with(instance_id: &str, usage: Value, context: Value) -> Subscribed {
    let mut value = snapshot_json(instance_id, Value::Null);
    value["usage"] = usage;
    value["context"] = context;
    Subscribed::Snapshot(Box::new(Snapshot::parse(&j(&value)).unwrap()))
}

/// The data of a `message_end` of an assistant message that used `input`
/// prompt tokens.
fn assistant_end(id: &str, input: u64) -> Value {
    json!({"message": {"id": id, "role": "assistant", "content": [],
                       "usage": {"input": input, "output": 0,
                                 "cache_read": 0, "cache_write": 0}}})
}

#[test]
fn a_snapshot_and_two_assistant_messages_sum_the_totals() {
    let totals = json!({"input": 100, "output": 10, "cache_read": 50, "cache_write": 5,
                        "cost": 0.5, "unknown": false, "list": false});
    let context = json!({"tokens": 1_000, "window": 10_000, "model": "fake/echo", "bytes": 0});
    let usage = |input: u64| {
        json!({"message": {"id": format!("a{input}"), "role": "assistant", "content": [],
                           "usage": {"input": input, "output": 1,
                                     "cache_read": 0, "cache_write": 0, "cost": 0.25}}})
    };
    let mut state = State::default();
    state
        .subscribed(snapshot_with("i1", totals, context))
        .unwrap();
    state
        .apply(event("i1", 5, "message_end", usage(10)))
        .unwrap();
    state
        .apply(event("i1", 6, "message_end", usage(20)))
        .unwrap();
    assert_eq!(state.usage.input, 130);
    assert_eq!(state.usage.output, 12);
    assert_eq!(state.usage.cache_read, 50);
    assert_eq!(state.usage.cache_write, 5);
    assert_eq!(state.usage.cost, Some(1.0));
    assert!(!state.usage.unknown);
}

#[test]
fn a_compaction_resets_the_context_tokens_and_bytes() {
    let context = json!({"tokens": 1_000, "window": 10_000, "model": "fake/echo", "bytes": 400});
    let mut state = State::default();
    state
        .subscribed(snapshot_with("i1", no_totals(), context))
        .unwrap();
    let data = json!({"trigger": "manual", "tokens_before": 1_000, "tokens_after": 200});
    state.apply(event("i1", 5, "compaction", data)).unwrap();
    let context = state.context.as_ref().unwrap();
    assert_eq!(context.tokens, Some(200));
    assert_eq!(context.bytes, 0);
    assert_eq!(context.window, Some(10_000));
    assert_eq!(context.model.as_deref(), Some("fake/echo"));
}

#[test]
fn a_compaction_with_no_tokens_leaves_no_percent() {
    let context = json!({"tokens": 1_000, "window": 10_000, "model": "fake/echo", "bytes": 0});
    let mut state = State::default();
    state
        .subscribed(snapshot_with("i1", no_totals(), context))
        .unwrap();
    let data = json!({"trigger": "auto", "tokens_before": 1_000, "tokens_after": null});
    state.apply(event("i1", 5, "compaction", data)).unwrap();
    assert_eq!(state.context.as_ref().unwrap().tokens, None);
}

#[test]
fn a_user_message_adds_bytes_to_the_context_and_no_tokens() {
    let context = json!({"tokens": 500, "window": 10_000, "model": "fake/echo", "bytes": 0});
    let mut state = State::default();
    state
        .subscribed(snapshot_with("i1", no_totals(), context))
        .unwrap();
    let message = json!({"message": {"id": "u1", "role": "user",
                                     "content": [{"type": "text", "text": "hello"}]}});
    state.apply(event("i1", 5, "message_end", message)).unwrap();
    let context = state.context.as_ref().unwrap();
    assert_eq!(context.tokens, Some(500));
    assert_eq!(context.bytes, 5);
    assert_eq!(state.usage.input, 0);
    assert_eq!(state.usage.output, 0);
}

#[test]
fn a_replay_after_a_reconnect_keeps_the_totals() {
    let totals = json!({"input": 10, "output": 0, "cache_read": 0, "cache_write": 0,
                        "cost": null, "unknown": false, "list": false});
    let mut state = State::default();
    state
        .subscribed(snapshot_with("i1", totals, Value::Null))
        .unwrap();
    state
        .apply(event("i1", 5, "message_end", assistant_end("a1", 5)))
        .unwrap();
    assert_eq!(state.usage.input, 15);
    let replay = vec![event("i1", 6, "message_end", assistant_end("a2", 7))];
    state.subscribed(Subscribed::Replay(replay)).unwrap();
    assert_eq!(state.usage.input, 22);
    // The reconnect sends the seq of the last event that it applied.
    assert!(state.subscribe_params("s1").encode().contains(r#""seq":6"#));
}

#[test]
fn notices_are_capped_dropping_oldest() {
    let mut state = subscribed("i1", Value::Null);
    let total = MAX_NOTICES + 10;
    for i in 0..total {
        let seq = 5 + i as u64;
        if i % 2 == 0 {
            state
                .apply(event("i1", seq, "notice", json!({"text": format!("n{i}")})))
                .unwrap();
        } else {
            state
                .apply(event(
                    "i1",
                    seq,
                    "turn_end",
                    json!({"outcome": "error", "error": format!("n{i}")}),
                ))
                .unwrap();
        }
    }
    assert_eq!(state.notices.len(), MAX_NOTICES);
    assert_eq!(state.notices.first().map(String::as_str), Some("n10"));
    assert_eq!(
        state.notices.last().map(String::as_str),
        Some(format!("n{}", total - 1).as_str())
    );
}

#[test]
fn messages_are_capped_and_mark_more_true_when_trimmed() {
    let mut value = snapshot_json("i1", Value::Null);
    value["older"] = json!(0);
    let mut state = State::default();
    state
        .subscribed(Subscribed::Snapshot(Box::new(
            Snapshot::parse(&j(&value)).unwrap(),
        )))
        .unwrap();
    assert!(!state.more);

    let total = MAX_MESSAGES + 15;
    for i in 0..total {
        let seq = 5 + i as u64;
        let msg = json!({"message": {"id": format!("m{i}"), "role": "user", "content": []}});
        state.apply(event("i1", seq, "message_end", msg)).unwrap();
    }
    assert_eq!(state.messages.len(), MAX_MESSAGES);
    assert!(state.more);
    assert_eq!(state.messages.first().unwrap().id, "m15");
    assert_eq!(state.messages.last().unwrap().id, format!("m{}", total - 1));
}

#[test]
fn a_snapshot_with_more_than_max_messages_is_trimmed_and_marks_more() {
    let mut value = snapshot_json("i1", Value::Null);
    value["older"] = json!(0);
    value["messages"] = json!(
        (0..(MAX_MESSAGES + 5))
            .map(|i| json!({"id": format!("s{i}"), "role": "user", "content": []}))
            .collect::<Vec<_>>()
    );
    let mut state = State::default();
    state
        .subscribed(Subscribed::Snapshot(Box::new(
            Snapshot::parse(&j(&value)).unwrap(),
        )))
        .unwrap();
    assert_eq!(state.messages.len(), MAX_MESSAGES);
    assert!(state.more);
    assert_eq!(state.messages.first().unwrap().id, "s5");
    assert_eq!(
        state.messages.last().unwrap().id,
        format!("s{}", MAX_MESSAGES + 4)
    );
}

#[test]
fn trimming_never_orphans_tool_results() {
    // Build 101 4-message turns (404 messages total): each turn has
    // User -> Assistant(tool_call) -> ToolResult -> Assistant(reply).
    let mut messages = Vec::new();
    for turn in 0..101usize {
        let call_id = format!("c{turn}");
        messages.push(json!({"id": format!("u{turn}"), "role": "user", "content": []}));
        messages.push(json!({
            "id": format!("a{turn}_call"),
            "role": "assistant",
            "content": [{"type": "tool_call", "id": call_id, "name": "bash", "arguments": {}}]
        }));
        messages.push(json!({
            "id": format!("r{turn}"),
            "role": "tool_result",
            "content": [],
            "tool_call_id": call_id,
            "is_error": false
        }));
        messages.push(json!({"id": format!("a{turn}_end"), "role": "assistant", "content": []}));
    }
    assert_eq!(messages.len(), 404);

    // Trimming 404 -> over = 4, which lands directly on u1 (turn 1).
    let mut value = snapshot_json("i1", Value::Null);
    value["older"] = json!(0);
    value["messages"] = json!(messages);
    let mut state = State::default();
    state
        .subscribed(Subscribed::Snapshot(Box::new(
            Snapshot::parse(&j(&value)).unwrap(),
        )))
        .unwrap();
    assert!(state.more);
    assert_eq!(state.messages.len(), MAX_MESSAGES);
    assert_eq!(state.messages.first().unwrap().id, "u1");
    assert_ne!(state.messages.first().unwrap().role, Role::ToolResult);

    // Append one message (401 -> over = 1, landing on a1_call): retains MAX_MESSAGES
    // without wiping the rest of turn 1.
    state
        .apply(event(
            "i1",
            5,
            "message_end",
            json!({"message": {"id": "u_extra", "role": "user", "content": []}}),
        ))
        .unwrap();
    assert!(state.more);
    assert_eq!(state.messages.len(), MAX_MESSAGES);
    assert_eq!(state.messages.first().unwrap().id, "a1_call");
    assert_ne!(state.messages.first().unwrap().role, Role::ToolResult);

    // Append another message (401 -> over = 1, landing on r1 ToolResult): skips
    // the leading orphan ToolResult and starts at a1_end.
    state
        .apply(event(
            "i1",
            6,
            "message_end",
            json!({"message": {"id": "a_extra", "role": "assistant", "content": []}}),
        ))
        .unwrap();
    assert!(state.more);
    assert_eq!(state.messages.len(), MAX_MESSAGES - 1);
    assert_eq!(state.messages.first().unwrap().id, "a1_end");
    assert_ne!(state.messages.first().unwrap().role, Role::ToolResult);
}

#[test]
fn trimming_a_long_tool_turn_followed_by_a_user_message_retains_the_window() {
    // 1 user message u0 + 399 (assistant tool_call, tool_result) pairs (799 messages),
    // followed by a new user message u1. Trimming must keep the recent window (~399-400
    // messages) rather than wiping back to [u1], and must never start on a ToolResult.
    let mut messages = vec![json!({"id": "u0", "role": "user", "content": []})];
    for step in 0..399usize {
        let call_id = format!("c{step}");
        messages.push(json!({
            "id": format!("a{step}"),
            "role": "assistant",
            "content": [{"type": "tool_call", "id": call_id, "name": "bash", "arguments": {}}]
        }));
        messages.push(json!({
            "id": format!("r{step}"),
            "role": "tool_result",
            "content": [],
            "tool_call_id": call_id,
            "is_error": false
        }));
    }
    let mut value = snapshot_json("i1", Value::Null);
    value["older"] = json!(0);
    value["messages"] = json!(messages);
    let mut state = State::default();
    state
        .subscribed(Subscribed::Snapshot(Box::new(
            Snapshot::parse(&j(&value)).unwrap(),
        )))
        .unwrap();
    assert!(state.more);
    assert_eq!(state.messages.len(), MAX_MESSAGES);
    assert_eq!(state.messages.first().unwrap().id, "a199");
    assert_ne!(state.messages.first().unwrap().role, Role::ToolResult);

    // Appending u1 pushes length to 401; index 1 is r199 (ToolResult), so trimming
    // skips only r199 and keeps 399 messages starting at a200 through u1.
    state
        .apply(event(
            "i1",
            5,
            "message_end",
            json!({"message": {"id": "u1", "role": "user", "content": []}}),
        ))
        .unwrap();
    assert!(state.more);
    assert_eq!(state.messages.len(), MAX_MESSAGES - 1);
    assert_eq!(state.messages.first().unwrap().id, "a200");
    assert_ne!(state.messages.first().unwrap().role, Role::ToolResult);
    assert_eq!(state.messages.last().unwrap().id, "u1");
}
