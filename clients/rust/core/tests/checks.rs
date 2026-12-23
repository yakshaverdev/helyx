//! The checks of the schema at their bounds, which the fixtures do not hold.

use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use helyx_client_core::event::parse_event;
use helyx_client_core::frame::{self, Sent};
use helyx_client_core::handshake::{Credential, Handshake, PROTOCOL, Step};
use helyx_client_core::json::decode;
use helyx_client_core::message::{Ask, Block, Message, Snapshot};
use helyx_client_core::ui_block::{MAX_BYTES, Shown, block, envelope};
use serde_json::{Value, json};

mod common;
use common::{j, snapshot_json};

fn challenge(bytes: usize) -> Value {
    json!({"type": "challenge", "nonce": STANDARD.encode(vec![0u8; bytes])})
}

#[test]
fn handshake_nonce_and_protocol_refusal_bounds() {
    for n in [0, 31, 32, 33] {
        let step = Handshake::new(Credential::none()).step(&j(&challenge(n)));
        assert_eq!(matches!(step, Ok(Step::Send(_))), n == 32, "{n}");
    }
    for p in [PROTOCOL - 2, PROTOCOL - 1, PROTOCOL, PROTOCOL + 1] {
        let mut hs = Handshake::new(Credential::none());
        hs.step(&j(&challenge(32))).unwrap();
        let refused = json!({"type": "refused", "code": "protocol", "server_protocol": p});
        assert_eq!(hs.step(&j(&refused)).is_ok(), p != PROTOCOL, "{p}");
    }
}

#[test]
fn res_id_and_subscribe_exclusivity_bounds() {
    let steer = |_: &str| Some(Sent::Known("steer"));
    let ok_res = |id: &str| {
        let frame = json!({"type": "res", "id": id, "ok": true, "result": {}});
        frame::parse(&j(&frame), steer).is_ok()
    };
    // 32 two-byte UTF-8 characters are 64 bytes; one more byte is over.
    for (label, id, valid) in [
        ("empty", String::new(), false),
        ("64 ascii", "a".repeat(64), true),
        ("65 ascii", "a".repeat(65), false),
        ("64 utf8", "é".repeat(32), true),
        ("65 utf8", format!("{}a", "é".repeat(32)), false),
    ] {
        assert_eq!(ok_res(&id), valid, "{label}");
    }

    let sub = |_: &str| Some(Sent::Known("subscribe"));
    for result in [
        json!({"sub": "0", "snapshot": null, "replay": []}),
        json!({"sub": "0", "snapshot": null}),
        json!({"sub": "0", "replay": null}),
        json!({"sub": "0"}),
    ] {
        let frame = json!({"type": "res", "id": "1", "ok": true, "result": result});
        assert!(frame::parse(&j(&frame), sub).is_err(), "{result}");
    }
}

#[test]
fn numeric_bounds_for_u64_and_signed_zero_cost() {
    let notice_ok = |seq: &str| {
        let text = format!(
            r#"{{"type":"notice","session_id":"s1","instance_id":"i1","turn_id":null,"seq":{seq},"data":{{"text":"n"}}}}"#
        );
        parse_event(&decode(&text).unwrap()).is_ok()
    };
    for seq in ["0", "18446744073709551615"] {
        assert!(notice_ok(seq), "seq {seq}");
    }
    for seq in ["-1", "1.0", "1e3"] {
        assert!(!notice_ok(seq), "seq {seq}");
    }

    let cost_ok = |cost: &str| {
        let text = format!(
            r#"{{"id":"a1","role":"assistant","content":[],"usage":{{"input":0,"output":0,"cache_read":0,"cache_write":0,"cost":{cost},"cost_kind":"billed"}}}}"#
        );
        Message::parse(&decode(&text).unwrap()).is_ok()
    };
    for cost in ["-0.0", "0.0", "-1e-400"] {
        assert!(cost_ok(cost), "cost {cost}");
    }
    assert!(!cost_ok("-0.5"));
}

#[test]
fn message_and_snapshot_edge_cases() {
    // The schema has `tool_call_id` optional; the transcript shows an orphan.
    let tool_end_ok = |message: Value| {
        let event = json!({"type": "tool_execution_end", "session_id": "s1",
            "instance_id": "i1", "turn_id": "t1", "seq": 1, "data": {"message": message}});
        parse_event(&j(&event)).is_ok()
    };
    let result = json!({"id": "r1", "role": "tool_result", "content": [], "is_error": false});
    assert!(tool_end_ok(result.clone()));
    let mut with_id = result;
    with_id["tool_call_id"] = json!("c1");
    assert!(tool_end_ok(with_id));

    // The key that `serde_json` with `arbitrary_precision` reads as a number.
    let key = r#"{"$serde_json::private::Number":"123"}"#;
    for arguments in [format!(r#"{{"n":{key}}}"#), key.to_owned()] {
        let text = format!(
            r#"{{"id":"a1","role":"assistant","content":[{{"type":"tool_call","id":"c1","name":"bash","arguments":{arguments}}}]}}"#
        );
        let message = Message::parse(&decode(&text).unwrap()).unwrap();
        let Block::ToolCall { arguments: got, .. } = &message.content[0] else {
            panic!("expected tool_call for {arguments}")
        };
        assert_eq!(got.encode(), arguments, "{arguments}");
    }

    for role in ["assistant", "user", "tool_result"] {
        let partial = json!({"id": "m1", "role": role, "content": []});
        let turn = json!({"id": "t1", "partial": partial, "elapsed_ms": 0});
        let ok = Snapshot::parse(&j(&snapshot_json("i1", turn))).is_ok();
        assert_eq!(ok, role == "assistant", "partial {role}");
    }
}

/// UI blocks (envelope, 65,536-byte limit as the server encodes it, kind),
/// their carriers (tool results, Shown, Ask), and the `hook` origin kind.
#[test]
fn ui_block_bounds_carriers_and_hook_origin() {
    let block_ok = |text: &str| block(&decode(text).unwrap()).is_ok();
    // `{"kind":"k","text":""}` is 22 bytes; `\u0001` is 6 bytes, `\n` is 2.
    for (unit, max) in [
        ("a", MAX_BYTES - 22),
        (r"\u0001", (MAX_BYTES - 22) / 6),
        (r"\n", (MAX_BYTES - 22) / 2),
    ] {
        let mk = |n: usize| format!(r#"{{"kind":"k","text":"{}"}}"#, unit.repeat(n));
        assert!(block_ok(&mk(max)), "{unit} at {max}");
        assert!(!block_ok(&mk(max + 1)), "{unit} at {}", max + 1);
    }
    let long_kind = "a".repeat(65);
    for kind in ["", "A", "a-b", &long_kind] {
        let raw = format!(r#"{{"kind":"{kind}","text":""}}"#);
        assert!(!block_ok(&raw), "kind {kind}");
    }
    assert!(block_ok(r#"{"kind":"a_1","text":"","cut":true}"#));
    assert!(!block_ok(r#"{"kind":"k","text":"","cut":null}"#));
    assert!(!block_ok(r#"{"kind":"k","text":1}"#));
    assert!(envelope(&decode(r#"{"kind":"form","text":"t","questions":[]}"#).unwrap()).is_ok());

    let item = json!({"kind": "progress", "text": "1 of 3"});
    let result = |n: usize, role: &str| {
        let message = json!({"id": "r1", "role": role, "content": [], "tool_call_id": "c1",
            "ui_blocks": vec![item.clone(); n]});
        Message::parse(&j(&message))
    };
    assert_eq!(result(8, "tool_result").unwrap().ui_blocks.len(), 8);
    assert!(result(9, "tool_result").is_err());
    assert!(result(1, "user").is_err());
    let none = json!({"id": "u1", "role": "user", "content": [], "ui_blocks": null});
    assert!(Message::parse(&j(&none)).unwrap().ui_blocks.is_empty());

    let shown_ok = |key: &str| {
        let value = json!({"call_id": null, "key": key, "block": item});
        Shown::parse(&j(&value)).is_ok()
    };
    assert!(shown_ok(&"k".repeat(64)));
    assert!(!shown_ok(&"k".repeat(65)) && !shown_ok(""));

    let ask_ok = |req: Value| {
        let ask = json!({"ask_id": "k1", "call_id": "c1", "tool": "t", "request": req});
        Ask::parse(&j(&ask)).is_ok()
    };
    assert!(ask_ok(json!({"anything": 1})) && ask_ok(json!({"kind": "form", "text": "t"})));
    assert!(!ask_ok(json!({"kind": "Form", "text": "t"})));

    for id in [json!("Acme.Hook.Check"), Value::Null] {
        let msg = json!({"id": "u1", "role": "user", "content": [],
            "origin": {"kind": "hook", "id": id}});
        assert!(Message::parse(&j(&msg)).is_ok(), "hook {id}");
    }
}
