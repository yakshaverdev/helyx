//! The rules of the fold that the fixtures do not pin down.

use helyx_client_core::Broken;
use helyx_client_core::event::{Event, parse_event};
use helyx_client_core::fold::{ACK_EVERY, MAX_MESSAGES, MAX_NOTICES, State, ack};
use helyx_client_core::frame::Subscribed;
use helyx_client_core::message::{Block, Role, Snapshot};
use serde_json::{Value, json};

mod common;
use common::{j, s, snapshot_json};

#[track_caller]
fn event(instance_id: &str, seq: u64, kind: &str, data: Value) -> Event {
    parse_event(&j(
        &json!({"type": kind, "session_id": "s1", "instance_id": instance_id,
                "turn_id": "t1", "seq": seq, "data": data}),
    ))
    .unwrap()
}

#[track_caller]
fn subscribed_with(configure: impl FnOnce(&mut Value)) -> State {
    let mut value = snapshot_json("i1", Value::Null);
    configure(&mut value);
    let mut state = State::default();
    state
        .subscribed(Subscribed::Snapshot(Box::new(
            Snapshot::parse(&j(&value)).unwrap(),
        )))
        .unwrap();
    state
}

#[track_caller]
fn subscribed() -> State {
    subscribed_with(|_| {})
}

#[track_caller]
fn subscribed_messages(messages: Vec<Value>) -> State {
    subscribed_with(|v| {
        v["older"] = json!(0);
        v["messages"] = json!(messages);
    })
}

#[track_caller]
fn apply(state: &mut State, seq: u64, kind: &str, data: Value) {
    state.apply(event("i1", seq, kind, data)).unwrap();
}

#[track_caller]
fn apply_msg_end(state: &mut State, seq: u64, message: Value) {
    apply(state, seq, "message_end", json!({"message": message}));
}

fn msg(id: &str, role: &str, content: Value) -> Value {
    json!({"id": id, "role": role, "content": content})
}

fn tool_call_msg(id: &str, call_id: &str) -> Value {
    msg(
        id,
        "assistant",
        json!([{"type": "tool_call", "id": call_id, "name": "bash", "arguments": {}}]),
    )
}

fn tool_result_msg(id: &str, call_id: &str) -> Value {
    json!({"id": id, "role": "tool_result", "content": [],
           "tool_call_id": call_id, "is_error": false})
}

fn context_json(tokens: u64, bytes: u64) -> Value {
    json!({"tokens": tokens, "window": 10_000, "model": "fake/echo", "bytes": bytes})
}

fn assistant_msg(id: &str, input: u64, output: u64, cost: Option<f64>) -> Value {
    let mut usage = json!({"input": input, "output": output, "cache_read": 0, "cache_write": 0});
    if let Some(c) = cost {
        usage["cost"] = json!(c);
    }
    json!({"id": id, "role": "assistant", "content": [], "usage": usage})
}

#[track_caller]
fn assert_window(state: &State, len: usize, first_id: &str) {
    assert!(state.more);
    assert_eq!(state.messages.len(), len);
    let first = state.messages.first().unwrap();
    assert_eq!(first.id, first_id);
    assert_ne!(first.role, Role::ToolResult);
}

#[test]
fn rejects_bad_instance_or_unprimed_replay() {
    let turn = |inst: &str, seq: u64| event(inst, seq, "turn_start", json!({}));
    let broken_inst = Err(Broken("event instance"));
    let mut state = State::default();
    assert_eq!(state.apply(turn("i1", 1)), broken_inst);
    assert_eq!(state, State::default());

    for (case, replay) in [
        ("empty replay", vec![]),
        ("non-empty replay", vec![turn("i1", 1)]),
    ] {
        let mut unprimed = State::default();
        assert_eq!(
            unprimed.subscribed(Subscribed::Replay(replay)),
            Err(Broken("replay")),
            "{case}"
        );
        assert_eq!(unprimed, State::default(), "{case}");
    }

    let mut state = subscribed();
    let before = state.clone();
    assert_eq!(state.apply(turn("i2", 5)), broken_inst);
    assert_eq!(state, before);
    let replay = vec![turn("i2", 5)];
    assert_eq!(state.subscribed(Subscribed::Replay(replay)), broken_inst);
    assert_eq!(state, before);
}

#[test]
fn rejects_out_of_order_seq_live_and_in_replay() {
    let notice = |seq: u64| event("i1", seq, "notice", json!({"text": "n"}));
    let mut state = subscribed();
    let before = state.clone();
    for seq in [4, 3, 0, 6, u64::MAX] {
        assert_eq!(state.apply(notice(seq)), Err(Broken("event seq")), "{seq}");
        assert_eq!(state, before, "{seq}");
    }
    assert_eq!(state.apply(notice(5)), Ok(()));
    assert_eq!(state.apply(notice(5)), Err(Broken("event seq")));
    assert_eq!((state.seq.to_u64(), state.notices.len()), (Some(5), 1));

    let mut state = subscribed();
    let replay = [5, 6, 6, 7].map(notice);
    assert_eq!(
        state.subscribed(Subscribed::Replay(replay.into())),
        Err(Broken("event seq"))
    );
    assert_eq!((state.seq.to_u64(), state.notices.len()), (Some(6), 2));
}

#[test]
fn streaming_message_end_and_unknown_blocks() {
    let turn = |partial: Value| json!({"id": "t1", "partial": partial, "elapsed_ms": 0});

    // Deltas stream into the partial of the snapshot.
    let partial = msg("a2", "assistant", json!([{"type": "text", "text": "wor"}]));
    let mut state = subscribed_with(|v| v["turn"] = turn(partial));
    let deltas = [json!({"text_delta": "ld"}), json!({"thinking_delta": "hm"})];
    for (seq, delta) in (5..).zip(deltas) {
        apply(&mut state, seq, "message_update", delta);
    }
    assert_eq!(
        state.partial.as_ref().unwrap().content,
        [Block::Text("world".into()), Block::Thinking("hm".into())]
    );
    assert!(state.more && state.running);

    // Only an assistant message streams.
    let mut state = subscribed();
    let user = msg("u2", "user", json!([{"type": "text", "text": "hi"}]));
    apply(&mut state, 5, "message_start", json!({"message": user}));
    apply(&mut state, 6, "message_update", json!({"text_delta": "x"}));
    assert_eq!(state.partial, None);

    // A block of an unknown kind keeps its kind.
    let mut state = subscribed();
    let unknown = msg("a1", "assistant", json!([{"type": "chart", "x": 1}]));
    apply_msg_end(&mut state, 5, unknown);
    assert_eq!(state.messages[0].content, [Block::Unknown("chart".into())]);

    // message_end adds user/assistant, skips tool_result, clears partial on assistant only.
    let mut state = subscribed_with(|v| v["turn"] = turn(msg("a2", "assistant", json!([]))));
    apply_msg_end(&mut state, 5, msg("u2", "user", json!([])));
    assert!(state.partial.is_some());
    apply_msg_end(&mut state, 6, tool_result_msg("r1", "c1"));
    apply_msg_end(&mut state, 7, msg("a3", "assistant", json!([])));
    let ids: Vec<_> = state.messages.iter().map(|m| m.id.as_str()).collect();
    assert_eq!(ids, ["u2", "a3"]);
    assert_eq!(state.partial, None);
}

#[test]
fn ack_cadence() {
    for (case, from, to, want) in [
        ("zero to zero", 0, 0, None),
        ("before cadence", 0, ACK_EVERY - 1, None),
        ("crosses cadence", ACK_EVERY - 1, ACK_EVERY, Some(ACK_EVERY)),
        ("after cadence", ACK_EVERY, ACK_EVERY + 1, None),
        ("replay across cadence", 1_020, 1_029, Some(1_029)),
        ("snapshot credit base", 2 * ACK_EVERY, 2 * ACK_EVERY, None),
    ] {
        let got = ack("0", &from.into(), &to.into()).map(|f| s(&f));
        let expected = want.map(|seq| json!({"type": "ack", "sub": "0", "seq": seq}));
        assert_eq!(got, expected, "{case}");
    }
}

#[test]
fn usage_totals_across_live_and_replayed_events() {
    let mut state = subscribed_with(|v| {
        v["usage"] = json!({
            "input": 100, "output": 10, "cache_read": 50, "cache_write": 5,
            "cost": 0.5, "unknown": false, "list": false
        });
        v["context"] = context_json(1_000, 0);
    });
    apply_msg_end(&mut state, 5, assistant_msg("a10", 10, 1, Some(0.25)));
    apply_msg_end(&mut state, 6, assistant_msg("a20", 20, 1, Some(0.25)));
    let u = &state.usage;
    assert_eq!(
        (u.input, u.output, u.cache_read, u.cache_write),
        (130, 12, 50, 5)
    );
    assert_eq!((u.cost, u.unknown), (Some(1.0), false));

    // Reconnect replay preserves totals and advances subscribe_params seq.
    let mut state = subscribed_with(|v| v["usage"]["input"] = json!(10));
    apply_msg_end(&mut state, 5, assistant_msg("a1", 5, 0, None));
    assert_eq!(state.usage.input, 15);
    let end = json!({"message": assistant_msg("a2", 7, 0, None)});
    let replay = vec![event("i1", 6, "message_end", end)];
    state.subscribed(Subscribed::Replay(replay)).unwrap();
    assert_eq!(state.usage.input, 22);
    assert!(state.subscribe_params("s1").encode().contains(r#""seq":6"#));
}

#[test]
fn context_compaction_and_user_message_bytes() {
    for (case, bytes, trigger, after, want_tokens) in [
        (
            "manual resets tokens and bytes",
            400,
            "manual",
            json!(200),
            Some(200),
        ),
        ("auto with null clears tokens", 0, "auto", Value::Null, None),
    ] {
        let mut state = subscribed_with(|v| v["context"] = context_json(1_000, bytes));
        let data = json!({"trigger": trigger, "tokens_before": 1_000, "tokens_after": after});
        apply(&mut state, 5, "compaction", data);
        let ctx = state.context.as_ref().unwrap();
        assert_eq!((ctx.tokens, ctx.bytes), (want_tokens, 0), "{case}");
        assert_eq!(ctx.window, Some(10_000), "{case}");
        assert_eq!(ctx.model.as_deref(), Some("fake/echo"), "{case}");
    }

    let mut state = subscribed_with(|v| v["context"] = context_json(500, 0));
    let user = msg("u1", "user", json!([{"type": "text", "text": "hello"}]));
    apply_msg_end(&mut state, 5, user);
    let ctx = state.context.as_ref().unwrap();
    assert_eq!((ctx.tokens, ctx.bytes), (Some(500), 5));
    assert_eq!((state.usage.input, state.usage.output), (0, 0));
}

#[test]
fn notices_and_messages_are_capped_dropping_oldest() {
    // Notices cap across both `notice` and error `turn_end` events.
    let mut state = subscribed();
    let total = MAX_NOTICES + 10;
    for i in 0..total {
        let seq = 5 + i as u64;
        let (kind, data) = if i % 2 == 0 {
            ("notice", json!({"text": format!("n{i}")}))
        } else {
            (
                "turn_end",
                json!({"outcome": "error", "error": format!("n{i}")}),
            )
        };
        apply(&mut state, seq, kind, data);
    }
    assert_eq!(state.notices.len(), MAX_NOTICES);
    assert_eq!(state.notices.first().map(String::as_str), Some("n10"));
    assert_eq!(
        state.notices.last().map(String::as_str),
        Some(format!("n{}", total - 1).as_str())
    );

    // Live messages trim and flip `more` from false to true.
    let mut state = subscribed_with(|v| v["older"] = json!(0));
    assert!(!state.more);
    let total = MAX_MESSAGES + 15;
    for i in 0..total {
        let m = msg(&format!("m{i}"), "user", json!([]));
        apply_msg_end(&mut state, 5 + i as u64, m);
    }
    assert_window(&state, MAX_MESSAGES, "m15");
    assert_eq!(state.messages.last().unwrap().id, format!("m{}", total - 1));

    // Over-cap snapshot trims on subscribe and marks `more`.
    let msgs = (0..(MAX_MESSAGES + 5))
        .map(|i| msg(&format!("s{i}"), "user", json!([])))
        .collect();
    let state = subscribed_messages(msgs);
    assert_window(&state, MAX_MESSAGES, "s5");
    assert_eq!(
        state.messages.last().unwrap().id,
        format!("s{}", MAX_MESSAGES + 4)
    );
}

#[test]
fn trimming_never_orphans_tool_results() {
    // 101 4-message turns (404 messages): User -> Assistant(tool_call) -> ToolResult -> Assistant.
    let mut turns = Vec::new();
    for t in 0..101usize {
        let call = format!("c{t}");
        turns.push(msg(&format!("u{t}"), "user", json!([])));
        turns.push(tool_call_msg(&format!("a{t}_call"), &call));
        turns.push(tool_result_msg(&format!("r{t}"), &call));
        turns.push(msg(&format!("a{t}_end"), "assistant", json!([])));
    }
    assert_eq!(turns.len(), 404);

    let mut state = subscribed_messages(turns);
    assert_window(&state, MAX_MESSAGES, "u1");
    // Landing on a1_call keeps MAX_MESSAGES without wiping turn 1.
    apply_msg_end(&mut state, 5, msg("u_extra", "user", json!([])));
    assert_window(&state, MAX_MESSAGES, "a1_call");
    // Landing on r1 (ToolResult) skips the orphan and starts at a1_end.
    apply_msg_end(&mut state, 6, msg("a_extra", "assistant", json!([])));
    assert_window(&state, MAX_MESSAGES - 1, "a1_end");

    // 1 user + 399 (tool_call, tool_result) pairs (799 messages) followed by a new user message.
    let mut long_turn = vec![msg("u0", "user", json!([]))];
    for step in 0..399usize {
        let call = format!("c{step}");
        long_turn.push(tool_call_msg(&format!("a{step}"), &call));
        long_turn.push(tool_result_msg(&format!("r{step}"), &call));
    }
    let mut state = subscribed_messages(long_turn);
    assert_window(&state, MAX_MESSAGES, "a199");
    apply_msg_end(&mut state, 5, msg("u1", "user", json!([])));
    assert_window(&state, MAX_MESSAGES - 1, "a200");
    assert_eq!(state.messages.last().unwrap().id, "u1");
}
