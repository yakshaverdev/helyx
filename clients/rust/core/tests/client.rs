//! The wire client over a scripted server: the folds of `folds.json` through
//! connections, closes, and reconnects; parts; and the rules of slice 3 of
//! `docs/features/client-kit.md`.

#[allow(unused)]
mod common;
use base64::Engine;
use base64::engine::general_purpose::STANDARD;
use common::{at, j, load, matches, observe, snapshot_json};
use helyx_client_core::Broken;
use helyx_client_core::client::{Client, Follow, Hold, MAX_IN_FLIGHT, Next, Output, Refusal, Wait};
use helyx_client_core::handshake::{Credential, PROTOCOL, proof};
use helyx_client_core::json::{Json, Limits, WIRE, decode};
use helyx_client_core::operation::Operation;
use helyx_client_core::parts::{self, FRAME_BYTES, PART_BYTES, REQUEST_BYTES, TooLarge};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::ops::{Deref, DerefMut};

const CHALLENGE: &str =
    r#"{"type":"challenge","nonce":"AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}"#;
const WELCOME: &str = r#"{"type":"welcome","protocol":20}"#;
const REFUSED_13: &str = r#"{"type":"refused","code":"protocol","server_protocol":13}"#;
const RECORD_CHANGE: &str = r#"{"type":"record","change":{"kind":"removed","session":"s1"}}"#;

/// Scripted-server test wrapper over `Client` for concise wire interactions.
struct Peer(Client);

impl Deref for Peer {
    type Target = Client;
    fn deref(&self) -> &Client {
        &self.0
    }
}

impl DerefMut for Peer {
    fn deref_mut(&mut self) -> &mut Client {
        &mut self.0
    }
}

impl Peer {
    fn challenged() -> Self {
        let mut p = Self(Client::new());
        p.challenge();
        p
    }

    fn welcomed() -> Self {
        let mut p = Self(Client::new());
        p.handshake();
        p
    }

    /// A client following `s1` at `seq` on sub `"0"`.
    fn following(seq: u64) -> Self {
        let mut p = Self::welcomed();
        p.subscribe("s1").unwrap();
        assert_eq!(p.recv(&snap_res("0", "0", "i1", seq)), [changed()]);
        p
    }

    fn challenge(&mut self) {
        self.connect(Credential::none());
        let hello = self.recv(CHALLENGE);
        assert_eq!(sent(&hello), [json!({"type": "hello", "protocol": 20})]);
    }

    /// Drive `self` through the handshake and return the welcome outputs.
    fn handshake(&mut self) -> Vec<Output> {
        self.challenge();
        let outputs = self.recv(WELCOME);
        assert_eq!(outputs[0], Output::Welcome);
        outputs
    }

    #[track_caller]
    fn recv(&mut self, frame: &str) -> Vec<Output> {
        self.receive(frame).unwrap()
    }

    #[track_caller]
    fn recv_sent(&mut self, frame: &str) -> Vec<Value> {
        sent(&self.recv(frame))
    }

    #[track_caller]
    fn broken(&mut self, frame: &str, why: &'static str) {
        assert_eq!(self.receive(frame), Err(Broken(why)));
    }

    #[track_caller]
    fn sub(&mut self, session: &str) -> String {
        id_of(&self.subscribe(session).unwrap())
    }

    #[track_caller]
    fn unsub(&mut self, session: &str) -> String {
        id_of(&self.unsubscribe(session))
    }

    #[track_caller]
    fn history(&mut self, instance: &str) -> String {
        let v = json!({"session": "s1", "instance_id": instance, "before": "m1"});
        self.request("history", j(&v)).unwrap().0
    }

    #[track_caller]
    fn aborts(&mut self, count: usize) {
        for _ in 0..count {
            self.request("abort", json_params()).unwrap();
        }
    }
}

fn sent(outputs: &[Output]) -> Vec<Value> {
    outputs
        .iter()
        .filter_map(|o| match o {
            Output::Send(text) => Some(serde_json::from_str(text).unwrap()),
            _ => None,
        })
        .collect()
}

/// Outgoing frames decoded by core so `seq` values past 2^64 - 1 keep all digits.
fn sent_frames(outputs: &[Output]) -> Vec<Json> {
    outputs
        .iter()
        .filter_map(|o| match o {
            Output::Send(text) => Some(decode(text).unwrap()),
            _ => None,
        })
        .collect()
}

fn frame_id(frame: &Value) -> &str {
    frame["id"].as_str().unwrap()
}

#[track_caller]
fn sent_id(outputs: &[Output]) -> String {
    frame_id(&sent(outputs)[0]).to_owned()
}

#[track_caller]
fn id_of(frames: &[String]) -> String {
    let frame: Value = serde_json::from_str(&frames[0]).unwrap();
    frame_id(&frame).to_owned()
}

fn with_id(frame: &Json, ids: &HashMap<String, String>) -> Json {
    match frame {
        Json::Object(pairs) => Json::Object(
            pairs
                .iter()
                .map(|(key, value)| match (key.as_str(), value.as_str()) {
                    ("id", Some(id)) => (key.clone(), Json::String(ids[id].clone())),
                    _ => (key.clone(), value.clone()),
                })
                .collect(),
        ),
        other => other.clone(),
    }
}

fn snapshot_at(instance: &str, seq: u64) -> Value {
    let mut s = snapshot_json(instance, Value::Null);
    s["seq"] = json!(seq);
    s["older"] = json!(0);
    s
}

fn res(id: &str, result: Value) -> String {
    json!({"type": "res", "id": id, "ok": true, "result": result}).to_string()
}

fn res_ok(id: &str) -> String {
    res(id, json!({}))
}

fn res_error(id: &str, code: &str) -> String {
    json!({"type": "res", "id": id, "ok": false, "error": {"code": code, "text": "x"}}).to_string()
}

fn snap_res(id: &str, sub: &str, instance: &str, seq: u64) -> String {
    let snap = snapshot_at(instance, seq);
    res(id, json!({"sub": sub, "snapshot": snap}))
}

fn stopped(sub: &str) -> String {
    json!({"type": "session_end", "sub": sub, "reason": "stopped"}).to_string()
}

fn instance_changed(id: &str) -> String {
    res_error(id, "instance_changed")
}

fn notice(seq: u64) -> String {
    let event = json!({"type": "notice", "session_id": "s1", "instance_id": "i1",
                       "turn_id": null, "seq": seq, "data": {"text": "n"}});
    json!({"type": "event", "sub": "0", "event": event}).to_string()
}

fn json_params() -> Json {
    j(&json!({"session": "s1"}))
}

fn sub_params(session: &str) -> Value {
    json!({"session": session, "answers": true})
}

fn after_params(seq: u64) -> Value {
    json!({"session": "s1", "after": {"instance_id": "i1", "seq": seq}, "answers": true})
}

fn changed() -> Output {
    Output::Changed("s1".into())
}

fn part_frame(n: u64, last: bool, data: &str) -> String {
    json!({"type": "part", "n": n, "last": last, "data": data}).to_string()
}

fn parts_of(text: &str) -> Vec<String> {
    let pieces: Vec<&[u8]> = text.as_bytes().chunks(PART_BYTES).collect();
    let last = pieces.len() - 1;
    pieces
        .iter()
        .enumerate()
        .map(|(n, piece)| part_frame(n as u64, n == last, &STANDARD.encode(piece)))
        .collect()
}

/// Each fold of `folds.json` through the client across closes and reconnects.
#[test]
fn the_folds_through_connections() {
    let fixture = load("folds.json");
    for case in at(&fixture, "cases").as_array().unwrap() {
        let name = at(case, "name").as_str().unwrap();
        let mut p = Peer(Client::new());
        let mut unsent = sent_frames(&p.handshake());
        let mut ids: HashMap<String, String> = HashMap::new();
        for step in at(case, "steps").as_array().unwrap() {
            if let Some(request) = step.get("client") {
                let params = at(request, "params");
                if unsent.is_empty() {
                    let frames = p.subscribe(at(params, "session").as_str().unwrap());
                    unsent = frames.unwrap().iter().map(|t| decode(t).unwrap()).collect();
                }
                let frame = unsent.remove(0);
                let sent_params = at(&frame, "params");
                assert!(
                    matches(params, sent_params) && matches(sent_params, params),
                    "{name}: {} against {}",
                    sent_params.encode(),
                    params.encode()
                );
                assert_eq!(at(&frame, "op"), at(request, "op"), "{name}");
                ids.insert(
                    at(request, "id").as_str().unwrap().into(),
                    at(&frame, "id").as_str().unwrap().into(),
                );
            } else if let Some(server) = step.get("server") {
                let outputs = p
                    .receive(&with_id(server, &ids).encode())
                    .unwrap_or_else(|broken| panic!("{name}: {broken:?}"));
                // At most one ack of the held seq (only the fold past 2^64 - 1 crosses 1,024).
                let held = &observe(p.state("s1").unwrap());
                for frame in sent_frames(&outputs) {
                    assert_eq!(at(&frame, "type").as_str(), Some("ack"), "{name}");
                    assert_eq!(at(&frame, "seq"), at(held, "seq"), "{name}");
                }
            } else if let Some(close) = step.get("close") {
                let code = close.as_u64().map(|c| c as u16);
                assert_eq!(p.closed(code).next, Next::Reconnect, "{name}");
                unsent = sent_frames(&p.handshake());
            } else {
                let (expect, held) = (at(step, "expect"), observe(p.state("s1").unwrap()));
                assert!(
                    matches(expect, &held),
                    "{name}: {} against {}",
                    expect.encode(),
                    held.encode()
                );
            }
        }
        assert!(unsent.is_empty(), "{name}");
    }
}

/// Handshake auth (Debug token redaction, per-connection HMAC proof) and O1 ordering.
#[test]
fn handshake_auth_and_order() {
    // Debug form never leaks the credential token.
    let mut client = Client::new();
    assert!(!format!("{client:?}").contains("tok-7f3a9"));
    client.connect(Credential::token("tok-7f3a9"));
    assert!(!format!("{client:?}").contains("tok-7f3a9"));

    // Each connection proves the token given to it.
    let mut p = Peer(Client::new());
    for token in ["tok-first", "tok-second"] {
        p.connect(Credential::token(token));
        let hello = p.recv_sent(CHALLENGE);
        let mac = proof(token, &[0; 32]);
        let expected = json!({"type": "hello", "protocol": PROTOCOL, "proof": mac});
        assert_eq!(hello, [expected]);
        p.recv(WELCOME);
        assert_eq!(p.closed(None).next, Next::Reconnect);
    }

    // After welcome, a handshake frame is rejected as an invalid post-handshake frame type.
    Peer::following(4).broken(WELCOME, "frame type");

    // Advertised welcome.extensions are exposed until the connection closes; absent defaults empty.
    assert!(Peer::welcomed().extensions().is_empty());
    let mut p = Peer::challenged();
    let welcome_ext = r#"{"type":"welcome","protocol":20,"extensions":["coding","voice"]}"#;
    assert_eq!(p.recv(welcome_ext), [Output::Welcome]);
    assert_eq!(p.extensions(), &["coding", "voice"]);
    assert!(p.has_extension("coding") && !p.has_extension("push"));
    assert_eq!(p.closed(None).next, Next::Reconnect);
    assert!(p.extensions().is_empty());

    // Refused handshake, duplicate challenge, and wrong-size nonce all end the connection.
    let mut p = Peer::challenged();
    assert_eq!(p.recv(REFUSED_13), [Output::Refused(13)]);
    p.broken(WELCOME, "no connection");

    let mut p = Peer::challenged();
    assert!(p.receive(CHALLENGE).is_err());
    p.broken(WELCOME, "no connection");

    let mut p = Peer(Client::new());
    p.connect(Credential::none());
    let bad_nonce = r#"{"type":"challenge","nonce":"AAAA"}"#;
    assert!(p.receive(bad_nonce).is_err());
    p.broken(WELCOME, "no connection");
}

/// Close policy: pre-welcome, post-break, protocol refusal, and `4401` stop;
/// once welcomed, failed opens and pre-welcome closes reconnect.
#[test]
fn close_stop_and_reconnect_policy() {
    assert_eq!(Client::new().closed(None).next, Next::Stop);
    assert_eq!(Peer::challenged().closed(None).next, Next::Stop);
    let mut p = Peer::challenged();
    let refused = r#"{"type":"refused","code":"protocol","server_protocol":4}"#;
    assert_eq!(p.recv(refused), [Output::Refused(4)]);
    assert_eq!(p.closed(Some(4426)).next, Next::Stop);

    // After a break, the connection takes no frame/request and stops regardless of close code.
    for code in [Some(1000), None] {
        let mut p = Peer::following(4);
        assert!(p.receive(&notice(9)).is_err());
        p.broken(&notice(5), "no connection");
        assert_eq!(p.request("abort", json_params()), Err(Refusal::NotReady));
        assert_eq!(p.closed(code).next, Next::Stop);
    }

    // A refused token (`4401`) stops even after an earlier welcome.
    let mut p = Peer::following(4);
    assert_eq!(p.closed(None).next, Next::Reconnect);
    p.connect(Credential::none());
    assert_eq!(p.closed(Some(4401)).next, Next::Stop);

    // After a welcome, failed opens and pre-welcome closes reconnect; protocol refusal stops.
    let mut p = Peer::following(4);
    for _ in 0..3 {
        assert_eq!(p.closed(None).next, Next::Reconnect);
    }
    p.challenge();
    assert_eq!(p.closed(None).next, Next::Reconnect);
    p.challenge();
    assert_eq!(p.recv(REFUSED_13), [Output::Refused(13)]);
    assert_eq!(p.closed(Some(4426)).next, Next::Stop);
}

/// Snapshot credit base, mode reporting vs replay, 1,024-event ack cadence, and reconnect replay.
#[test]
fn snapshot_modes_ack_cadence_and_replay() {
    let ack = |seq: u64| json!({"type": "ack", "sub": "0", "seq": seq});

    // A snapshot is the credit base: no ack even on a multiple of 1,024.
    let mut p = Peer::welcomed();
    let id = p.sub("s1");
    assert!(p.recv_sent(&snap_res(&id, "0", "i1", 2_048)).is_empty());

    // A snapshot reports server modes; a replay clears them rather than guessing.
    let mut p = Peer::welcomed();
    p.subscribe("s1").unwrap();
    let mut value = snapshot_at("i1", 1);
    value["permission_mode"] = json!("full_access");
    value["interaction_mode"] = json!("plan");
    p.recv(&res("0", json!({"sub": "0", "snapshot": value})));
    let state = p.state("s1").unwrap();
    assert_eq!(state.permission_mode.as_deref(), Some("full_access"));
    assert_eq!(state.interaction_mode.as_deref(), Some("plan"));
    p.closed(Some(4408));
    p.handshake();
    p.recv(&res("0", json!({"sub": "0", "replay": []})));
    let after_replay = p.state("s1").unwrap();
    assert!(after_replay.permission_mode.is_none());
    assert!(after_replay.interaction_mode.is_none());

    // An event crossing the 1,024 cadence sends an ack.
    let mut p = Peer::following(1_022);
    assert!(p.recv_sent(&notice(1_023)).is_empty());
    assert_eq!(p.recv_sent(&notice(1_024)), [ack(1_024)]);

    // A slow close (4408) resubscribes with `after`; a replay crossing 1,024 acks its last seq.
    let mut p = Peer::following(4);
    p.recv(&notice(5));
    assert_eq!(p.closed(Some(4408)).next, Next::Reconnect);
    let req = json!({"type": "req", "id": "0", "op": "subscribe", "params": after_params(5)});
    assert_eq!(sent(&p.handshake()), [req]);
    let replay: Vec<Value> = (6..=1_030)
        .map(|seq| serde_json::from_str::<Value>(&notice(seq)).unwrap()["event"].clone())
        .collect();
    let reply = res("0", json!({"sub": "0", "replay": replay}));
    assert_eq!(p.recv_sent(&reply), [ack(1_030)]);
    assert_eq!(p.state("s1").unwrap().seq, 1_030);
}

/// Outbound `parts::split` and inbound multi-part frame reassembly.
#[test]
fn parts_split_and_join() {
    assert_eq!(parts::split("a".repeat(FRAME_BYTES)).unwrap().len(), 1);
    let text = format!("\"{}\"", "a".repeat(FRAME_BYTES));
    let pieces = parts::split(text.clone()).unwrap();
    assert_eq!(pieces.len(), text.len().div_ceil(PART_BYTES));
    let joined: Vec<u8> = pieces
        .iter()
        .enumerate()
        .flat_map(|(n, part)| {
            let part: Value = serde_json::from_str(part).unwrap();
            assert_eq!(part["n"], json!(n));
            assert_eq!(part["last"], json!(n == pieces.len() - 1));
            STANDARD.decode(part["data"].as_str().unwrap()).unwrap()
        })
        .collect();
    assert_eq!(String::from_utf8(joined).unwrap(), text);
    assert!(parts::split("a".repeat(REQUEST_BYTES)).is_ok());
    assert_eq!(parts::split("a".repeat(REQUEST_BYTES + 1)), Err(TooLarge));

    let mut p = Peer::following(4);
    let big = "x".repeat(2 * FRAME_BYTES);
    let inner = json!({"type": "notice", "session_id": "s1", "instance_id": "i1",
                       "turn_id": null, "seq": 5, "data": {"text": big}});
    let event = json!({"type": "event", "sub": "0", "event": inner}).to_string();
    let parts = parts_of(&event);
    assert_eq!(parts.len(), event.len().div_ceil(PART_BYTES));
    for part in &parts[..parts.len() - 1] {
        assert!(p.recv(part).is_empty());
    }
    assert_eq!(p.recv(parts.last().unwrap()), [changed()]);
    assert_eq!(p.state("s1").unwrap().notices[0].len(), 2 * FRAME_BYTES);
}

/// Malformed part sequences and joined-bytes cap enforcement.
#[test]
fn parts_reject_invalid_and_oversized_sequences() {
    let ok = "eyJ0eXBlIjoic2Vzc2lvbl9lbmQiLCJzdWIiOiIwIiwicmVhc29uIjoic3RvcHBlZCJ9";
    let nested = STANDARD.encode(part_frame(0, true, ok));
    let cases = [
        vec![part_frame(1, true, ok)],
        vec![part_frame(0, false, "e30="), part_frame(2, true, "e30=")],
        vec![part_frame(0, true, "!!")],
        vec![json!({"type": "part", "n": 0, "last": true, "data": ok, "x": 1}).to_string()],
        vec![part_frame(0, false, "e30="), notice(5)],
        vec![part_frame(0, true, &nested)],
        vec![part_frame(0, true, &STANDARD.encode([0xff, 0xfe]))],
    ];
    for frames in cases {
        let mut p = Peer::following(4);
        let (last, prefix) = frames.split_last().unwrap();
        for frame in prefix {
            p.recv(frame);
        }
        assert!(p.receive(last).is_err(), "{frames:?}");
    }
    assert_eq!(Peer::following(4).recv(&part_frame(0, true, ok)).len(), 1);

    let small = Limits {
        frame_bytes: 1_000,
        ..WIRE
    };
    let piece = STANDARD.encode("a".repeat(600));
    // 1,000 joined `a` bytes pass the cap and fail JSON decode; 1,001 fail on parts size.
    for (second, expected) in [(400, "json"), (401, "parts size")] {
        let mut p = Peer(Client::with_limits(small));
        p.handshake();
        p.recv(&part_frame(0, false, &piece));
        let last = part_frame(1, true, &STANDARD.encode("a".repeat(second)));
        p.broken(&last, expected);
    }
}

/// In-flight request cap (`MAX_IN_FLIGHT`) and 16-session follow cap.
#[test]
fn in_flight_request_and_subscription_caps() {
    let mut p = Peer(Client::new());
    // Before welcome, subscribe queues; restating the same intent is a no-op.
    assert_eq!(p.subscribe("s1"), Ok(vec![]));
    assert_eq!(sent(&p.handshake())[0]["op"], json!("subscribe"));
    assert_eq!(p.subscribe("s1"), Ok(vec![]));
    let sub_req = p.request("subscribe", json_params());
    assert_eq!(sub_req, Err(Refusal::Subscription));
    p.aborts(MAX_IN_FLIGHT - 1);
    assert_eq!(p.request("abort", json_params()), Err(Refusal::Busy));
    assert_eq!(p.subscribe("s2"), Ok(vec![]));
    assert_eq!(p.recv_sent(&res_ok("1"))[0]["params"], sub_params("s2"));
    assert_eq!(p.request("abort", json_params()), Err(Refusal::Busy));
    // A reply for no request in flight is a break.
    assert!(p.receive(&res_ok("1")).is_err());

    // At most 16 sessions are followed; restating at the cap succeeds, a 17th is refused.
    let mut p = Peer::welcomed();
    for n in 0..MAX_IN_FLIGHT {
        p.subscribe(&format!("s{n}")).unwrap();
    }
    assert_eq!(p.subscribe("s0"), Ok(vec![]));
    assert_eq!(p.subscribe("s99"), Err(Refusal::TooManySubscriptions));
    assert_eq!(p.closed(None).next, Next::Reconnect);
    assert_eq!(sent(&p.handshake()).len(), MAX_IN_FLIGHT);
    // A refused subscribe keeps its slot until the host unsubscribes it.
    p.recv(&res_error("0", "session_not_found"));
    assert_eq!(p.subscribe("s99"), Err(Refusal::TooManySubscriptions));
    p.unsubscribe("s0");
    assert!(p.subscribe("s99").is_ok());
}

/// Frame/request size boundaries, pre-welcome gating, and sub-id contract breaks.
#[test]
fn frame_size_and_subscription_contract_breaks() {
    // At FRAME_BYTES the array decodes as an invalid frame; 1 byte over breaks on frame size.
    for (pad, why) in [(4, "frame"), (3, "frame size")] {
        let text = format!("[\"{}\"]", "a".repeat(FRAME_BYTES - pad));
        Peer::following(4).broken(&text, why);
    }

    // Oversized requests and session ids are refused without consuming an in-flight slot.
    let mut p = Peer::following(4);
    let big = json!({"session": "s1", "text": "a".repeat(REQUEST_BYTES)});
    assert_eq!(p.request("prompt", j(&big)), Err(Refusal::TooLarge));
    p.aborts(MAX_IN_FLIGHT);
    let mut p = Peer::welcomed();
    let huge = "s".repeat(REQUEST_BYTES);
    assert_eq!(p.subscribe(&huge), Err(Refusal::TooLarge));
    assert_eq!(p.state(&huge), None);

    // Requests and unsubscribes do not send before welcome.
    let mut p = Peer::challenged();
    assert_eq!(p.request("abort", json_params()), Err(Refusal::NotReady));
    assert!(p.unsubscribe("s1").is_empty());

    // Reused live sub id, unknown session_end sub, and reused gone (`unknown_sub`) sub id break.
    let mut p = Peer::following(4);
    let id = p.sub("s2");
    p.broken(&snap_res(&id, "0", "i1", 1), "subscribe sub");

    let mut p = Peer::following(4);
    p.broken(&stopped("7"), "end of no subscription");

    let mut p = Peer::following(4);
    let unsub = p.unsub("s1");
    p.recv(&res_error(&unsub, "unknown_sub"));
    let sub = p.sub("s1");
    p.broken(&snap_res(&sub, "0", "i1", 10), "subscribe sub");

    // A server reusing an ended sub id while its unsubscribe is in flight breaks on next event.
    let mut p = Peer::following(4);
    let unsub = p.unsub("s1");
    p.recv(&stopped("0"));
    let s2 = p.sub("s2");
    p.recv(&snap_res(&s2, "0", "i1", 1));
    p.recv(&res_ok(&unsub));
    assert!(!p.subscribed("s2"));
    p.broken(&notice(2), "event of no subscription");
}

/// `session_end` holds, `unsubscribe` replies, offline unsubscribe, and re-subscribe waits.
#[test]
fn session_end_and_unsubscribe_lifecycle() {
    let crashed = r#"{"type":"session_end","sub":"0","reason":"crashed"}"#;
    let crashed_out = Output::Ended {
        session: "s1".into(),
        crashed: true,
    };

    // `session_end` holds on this connection, survives reconnect, and forgets only after unfollow.
    let mut p = Peer::following(4);
    assert_eq!(p.recv(crashed), std::slice::from_ref(&crashed_out));
    let other = p.sub("s2");
    assert!(p.recv_sent(&snap_res(&other, "1", "i1", 1)).is_empty());
    assert_eq!(p.closed(None).next, Next::Reconnect);
    let again = sent(&p.handshake());
    assert_eq!(again[0]["params"]["session"], json!("s1"));
    assert_eq!(p.state("s1").unwrap().seq, 4);
    assert!(!p.forget("s1"));
    p.recv(&res_error(frame_id(&again[0]), "session_not_found"));
    p.unsubscribe("s1");
    assert!(p.forget("s1"));
    assert_eq!(p.state("s1"), None);

    // An event on an ended sub breaks; a followed session cannot be forgotten.
    let mut p = Peer::following(4);
    p.recv(&stopped("0"));
    assert!(p.receive(&notice(5)).is_err());
    let mut p = Peer::following(4);
    assert!(!p.forget("s1"));
    assert!(p.state("s1").is_some());

    // `unsubscribe` ends the subscription at its ok reply; prior events still apply.
    let mut p = Peer::following(4);
    let frames = p.unsubscribe("s1");
    let frame: Value = serde_json::from_str(&frames[0]).unwrap();
    assert_eq!(frame["params"], json!({"sub": "0"}));
    p.recv(&notice(5));
    p.recv(&res_ok(frame_id(&frame)));
    assert!(p.receive(&notice(6)).is_err());
    assert_eq!(p.state("s1").unwrap().seq, 5);

    // Unsubscribing while disconnected clears intent before the next welcome.
    let mut p = Peer::following(4);
    assert_eq!(p.closed(None).next, Next::Reconnect);
    assert!(p.unsubscribe("s1").is_empty());
    assert!(sent(&p.handshake()).is_empty());
    assert!(p.forget("s1"));

    // A subscribe waiting on its old unsubscribe sends at ok reply, or holds on `session_end`
    // until restated and then sends at the `unknown_sub` reply.
    for with_crash in [false, true] {
        let mut p = Peer::following(4);
        let unsub = p.unsub("s1");
        assert_eq!(p.subscribe("s1"), Ok(vec![]));
        let reply = if with_crash {
            assert_eq!(p.recv(crashed), std::slice::from_ref(&crashed_out));
            assert_eq!(p.subscribe("s1"), Ok(vec![]));
            res_error(&unsub, "unknown_sub")
        } else {
            res_ok(&unsub)
        };
        assert_eq!(p.recv_sent(&reply)[0]["params"], after_params(4));
    }
}

/// Refused subscribe/unsubscribe replies and `unknown_sub` cleanup.
#[test]
fn subscribe_and_unsubscribe_refusals() {
    fn failed(op: &'static str, code: &str) -> Output {
        Output::Failed {
            session: "s1".into(),
            op,
            code: code.into(),
            text: "x".into(),
        }
    }

    // Refused subscribe reports failure, holds without retry, and reconciles on restate/reconnect.
    let mut p = Peer::welcomed();
    let id = p.sub("s1");
    let out = p.recv(&res_error(&id, "busy"));
    assert_eq!(out, [failed("subscribe", "busy")]);
    let other = p.sub("s2");
    assert!(p.recv_sent(&snap_res(&other, "0", "i1", 1)).is_empty());
    assert_eq!(p.subscribe("s1").unwrap().len(), 1);
    assert_eq!(p.closed(None).next, Next::Reconnect);
    assert_eq!(sent(&p.handshake()).len(), 2);

    // Refused unsubscribe (`busy`) leaves the subscription live and applying events.
    let mut p = Peer::following(4);
    let id = p.unsub("s1");
    let out = p.recv(&res_error(&id, "busy"));
    assert_eq!(out, [failed("unsubscribe", "busy")]);
    assert!(p.subscribed("s1"));
    assert!(!p.forget("s1"));
    assert!(p.recv_sent(&notice(5)).is_empty());
    assert_eq!(p.state("s1").unwrap().seq, 5);
    assert_eq!(p.unsubscribe("s1").len(), 1);

    // `unknown_sub` ends the subscription and silently drops trailing frames for that sub.
    let mut p = Peer::following(4);
    let id = p.unsub("s1");
    assert!(p.recv(&res_error(&id, "unknown_sub")).is_empty());
    assert!(!p.subscribed("s1"));
    assert!(p.forget("s1"));
    assert!(p.recv(&notice(5)).is_empty());
    assert!(p.recv(&stopped("0")).is_empty());
}

/// Late replies, statement-number isolation across `forget`, and in-flight subscribe unfollows.
#[test]
fn late_replies_and_forget_isolation() {
    let unsub_stopped = || {
        let mut p = Peer::following(4);
        let unsub = p.unsub("s1");
        p.recv(&stopped("0"));
        (p, unsub)
    };
    let no_fail_sent = |p: &mut Peer, frame: &str| {
        let out = p.recv(frame);
        assert!(!out.iter().any(|o| matches!(o, Output::Failed { .. })));
        sent(&out)
    };

    // A late unsubscribe ok reply ends only its own sub, not a newly subscribed one.
    let (mut p, unsub) = unsub_stopped();
    assert_eq!(p.subscribe("s1"), Ok(vec![]));
    let sub = sent_id(&p.recv(&res_ok(&unsub)));
    p.recv(&snap_res(&sub, "1", "i1", 10));
    assert!(p.subscribed("s1"));
    let ev = notice(11).replace(r#""sub":"0""#, r#""sub":"1""#);
    assert!(p.receive(&ev).is_ok());
    assert!(!p.forget("s1"));

    // `forget` keeps a session with an in-flight subscribe; its reply triggers unsubscribe.
    let (mut p, unsub) = unsub_stopped();
    p.recv(&res_error(&unsub, "unknown_sub"));
    let sub = p.sub("s1");
    assert!(p.unsubscribe("s1").is_empty());
    assert!(!p.forget("s1"));
    let out = p.recv_sent(&snap_res(&sub, "1", "i1", 10));
    assert_eq!(p.state("s1").unwrap().seq, 10);
    assert_eq!(out[0]["params"], json!({"sub": "1"}));

    // A late `busy` unsubscribe reply holds no follow stated after it (ended or live sub).
    let (mut p, unsub) = unsub_stopped();
    assert_eq!(p.subscribe("s1"), Ok(vec![]));
    assert_eq!(p.follow("s1"), Some(Follow::Waiting(Wait::Ending)));
    let out = no_fail_sent(&mut p, &res_error(&unsub, "busy"));
    assert_eq!(out[0]["params"], after_params(4));
    assert_eq!(p.follow("s1"), Some(Follow::Subscribing));

    let mut p = Peer::following(4);
    let unsub = p.unsub("s1");
    assert_eq!(p.subscribe("s1"), Ok(vec![]));
    let history = p.history("i1");
    assert!(p.recv(&res_error(&unsub, "busy")).is_empty());
    assert_eq!(p.follow("s1"), Some(Follow::Live));
    p.recv(&stopped("0"));
    assert_eq!(p.follow("s1"), Some(Follow::Held(Hold::Ended)));
    let out = p.recv_sent(&instance_changed(&history));
    assert_eq!(out[0]["params"], after_params(4));

    // A forgotten session gets no hold, and statement numbers do not collide after re-follow.
    let (mut p, unsub) = unsub_stopped();
    assert!(p.forget("s1"));
    assert!(p.recv(&res_error(&unsub, "busy")).is_empty());
    assert!(format!("{:?}", p.0).contains("answers: {}"));

    let mut p = Peer::following(4);
    assert_eq!(p.subscribe("s1"), Ok(vec![]));
    let unsub = p.unsub("s1");
    p.recv(&stopped("0"));
    assert!(p.forget("s1"));
    for _ in 0..3 {
        assert_eq!(p.subscribe("s1"), Ok(vec![]));
    }
    let out = no_fail_sent(&mut p, &res_error(&unsub, "busy"));
    assert_eq!(out[0]["params"], sub_params("s1"));
    assert_eq!(p.follow("s1"), Some(Follow::Subscribing));

    // A late refused subscribe of an older statement holds no later follow.
    let mut p = Peer::welcomed();
    let first = p.sub("s1");
    assert!(p.unsubscribe("s1").is_empty());
    assert_eq!(p.subscribe("s1"), Ok(vec![]));
    let out = no_fail_sent(&mut p, &res_error(&first, "busy"));
    assert_eq!(out[0]["params"], sub_params("s1"));
}

/// Oversized `instance_id` drops `after`; oversized `sub` id holds unwanted without a frame.
#[test]
fn oversized_wire_ids_in_subscribe_and_unsubscribe() {
    let feed = |p: &mut Peer, text: &str| {
        let mut out = vec![];
        for part in parts_of(text) {
            out = p.recv(&part);
        }
        out
    };

    let mut p = Peer::following(4);
    p.recv(&stopped("0"));
    let sub = p.sub("s1");
    feed(&mut p, &snap_res(&sub, "1", &"i".repeat(REQUEST_BYTES), 4));
    assert_eq!(p.closed(None).next, Next::Reconnect);
    assert_eq!(sent(&p.handshake())[0]["params"], sub_params("s1"));

    let mut p = Peer::welcomed();
    let id = p.sub("s1");
    let reply = snap_res(&id, &"s".repeat(REQUEST_BYTES), "i1", 1);
    assert_eq!(feed(&mut p, &reply), [changed()]);
    for _ in 0..2 {
        assert!(p.unsubscribe("s1").is_empty());
        assert!(p.subscribed("s1"));
        assert_eq!(p.follow("s1"), Some(Follow::Unwanted));
    }
}

/// `history` `instance_changed` renewal triggers, ignores, and slot waits.
#[test]
fn history_instance_changed_triggers_and_ignores_renewals() {
    // Current-instance `instance_changed` renews on `session_end`, or at once if already ended.
    for end_first in [false, true] {
        let mut p = Peer::following(4);
        let out = if end_first {
            p.recv(&stopped("0"));
            let id = p.history("i1");
            p.recv_sent(&instance_changed(&id))
        } else {
            let id = p.history("i1");
            assert!(p.recv_sent(&instance_changed(&id)).is_empty());
            p.recv_sent(&stopped("0"))
        };
        assert_eq!(out[0]["params"], after_params(4));
    }

    // Unfollowed session (before or after unsubscribe reply): renews nothing.
    let mut p = Peer::following(4);
    p.unsubscribe("s1");
    p.recv(&stopped("0"));
    let id = p.history("i1");
    assert!(p.recv_sent(&instance_changed(&id)).is_empty());

    let mut p = Peer::following(4);
    let history = p.history("i1");
    let unsub = p.unsub("s1");
    p.recv(&res_ok(&unsub));
    assert!(p.recv_sent(&instance_changed(&history)).is_empty());
    assert!(p.forget("s1"));

    // Page of a different instance than held state: renews nothing.
    let mut p = Peer::following(4);
    let id = p.history("i0");
    p.recv(&instance_changed(&id));
    assert!(p.recv_sent(&stopped("0")).is_empty());

    // Renewal does not lift a `Hold::Refused` hold.
    let mut p = Peer::following(4);
    assert_eq!(p.closed(None).next, Next::Reconnect);
    let sub = sent_id(&p.handshake());
    let history = p.history("i1");
    p.recv(&res_error(&sub, "busy"));
    assert!(p.recv_sent(&instance_changed(&history)).is_empty());
    assert_eq!(p.follow("s1"), Some(Follow::Held(Hold::Refused)));

    // Renewal waits when 16 requests are in flight and sends once a reply frees a slot.
    let mut p = Peer::following(4);
    let history = p.history("i1");
    p.aborts(MAX_IN_FLIGHT - 1);
    p.recv(&instance_changed(&history));
    p.request("abort", json_params()).unwrap();
    assert!(p.recv_sent(&stopped("0")).is_empty());
    assert_eq!(p.recv_sent(&res_ok("2"))[0]["params"], after_params(4));
}

/// Renewal lifecycle across reconnect, re-subscribe, older-instance replies, and replays.
#[test]
fn history_renewal_lifecycle_and_instance_tracking() {
    // Renewal applies only to the named instance: a new instance `i2` holds on end.
    for via_reconnect in [true, false] {
        let mut p = Peer::following(4);
        let id = p.history("i1");
        p.recv(&instance_changed(&id));
        let (req_id, sub, seq) = if via_reconnect {
            assert_eq!(p.closed(None).next, Next::Reconnect);
            (sent_id(&p.handshake()), "0", 1)
        } else {
            let unsub = p.unsub("s1");
            p.recv(&res_ok(&unsub));
            (p.sub("s1"), "1", 8)
        };
        p.recv(&snap_res(&req_id, sub, "i2", seq));
        assert!(p.recv_sent(&stopped(sub)).is_empty());
    }

    // Post-renewal subscription is live; ending the new instance holds and `forget` clears state.
    let mut p = Peer::following(4);
    let history = p.history("i1");
    p.recv(&stopped("0"));
    assert_eq!(p.follow("s1"), Some(Follow::Held(Hold::Ended)));
    let sub = sent_id(&p.recv(&instance_changed(&history)));
    p.recv(&snap_res(&sub, "1", "i2", 1));
    assert_eq!(p.follow("s1"), Some(Follow::Live));
    p.recv(&stopped("1"));
    assert_eq!(p.follow("s1"), Some(Follow::Held(Hold::Ended)));
    p.unsubscribe("s1");
    assert!(p.forget("s1"));
    let kept = format!("{:?}", p.0);
    assert!(
        kept.contains("answers: {}") && kept.contains("replaced: {}"),
        "{kept}"
    );

    // An older-instance `instance_changed` does not erase the replaced current instance.
    for end_first in [false, true] {
        let mut p = Peer::following(4);
        let current = p.history("i1");
        let old = p.history("i0");
        let out = if end_first {
            p.recv(&stopped("0"));
            let out = p.recv_sent(&instance_changed(&current));
            p.recv(&instance_changed(&old));
            out
        } else {
            p.recv(&instance_changed(&current));
            p.recv(&instance_changed(&old));
            p.recv_sent(&stopped("0"))
        };
        assert_eq!(out[0]["params"], after_params(4));
        assert_eq!(p.follow("s1"), Some(Follow::Subscribing));
    }

    // A replay of a replaced instance keeps it replaced so its end triggers a new subscribe.
    let mut p = Peer::following(4);
    assert_eq!(p.closed(None).next, Next::Reconnect);
    let sub = sent_id(&p.handshake());
    let history = p.history("i1");
    p.recv(&instance_changed(&history));
    p.recv(&res(&sub, json!({"sub": "1", "replay": []})));
    assert_eq!(p.recv_sent(&stopped("1"))[0]["op"], json!("subscribe"));
}

/// `Client::follow` state derivation and 16-subscription place accounting.
#[test]
fn follow_status_and_subscription_places() {
    let fill = |p: &mut Peer, range: std::ops::Range<usize>| {
        for n in range {
            let id = p.sub(&format!("s{n:02}"));
            p.recv(&snap_res(&id, &n.to_string(), "i1", 1));
        }
    };
    let places = |names: &[&str]| {
        let unwanted = names.iter().map(|s| (*s).to_owned()).collect();
        Some(Follow::Waiting(Wait::Places { unwanted }))
    };

    let mut p = Peer(Client::new());
    assert_eq!(p.follow("s00"), None);
    assert_eq!(p.subscribe("s00"), Ok(vec![]));
    assert_eq!(p.follow("s00"), Some(Follow::Waiting(Wait::Connection)));
    let sub = sent_id(&p.handshake());
    assert_eq!(p.follow("s00"), Some(Follow::Subscribing));
    p.recv(&snap_res(&sub, "0", "i1", 1));
    assert_eq!(p.follow("s00"), Some(Follow::Live));
    fill(&mut p, 1..MAX_IN_FLIGHT);
    // Refused unsubscribe keeps its live place; a new session waits on it.
    let unsub = p.unsub("s05");
    assert_eq!(p.follow("s05"), Some(Follow::Unwanted));
    let outputs = p.recv(&res_error(&unsub, "busy"));
    assert!(matches!(&outputs[..], [Output::Failed { .. }]));
    assert_eq!(p.subscribe("a"), Ok(vec![]));
    assert_eq!(p.follow("a"), places(&["s05"]));
    // Restating unsubscribe frees the place at its ok reply.
    let unsub = p.unsub("s05");
    let subscribe = p.recv_sent(&res_ok(&unsub)).remove(0);
    assert_eq!(subscribe["params"], sub_params("a"));
    // Refused subscribe holds; 16 requests in flight yield Wait::Requests.
    p.recv(&res_error(frame_id(&subscribe), "session_not_found"));
    assert_eq!(p.follow("a"), Some(Follow::Held(Hold::Refused)));
    p.unsubscribe("s01");
    p.aborts(MAX_IN_FLIGHT - 1);
    assert_eq!(p.subscribe("a"), Ok(vec![]));
    assert_eq!(p.follow("a"), Some(Follow::Waiting(Wait::Requests)));

    // Subscribe waits while an unsubscribe among 16 live subs is in flight, then sends on ok.
    let mut p = Peer::welcomed();
    fill(&mut p, 0..MAX_IN_FLIGHT);
    let unsub = p.unsub("s05");
    assert_eq!(p.subscribe("a"), Ok(vec![]));
    assert_eq!(p.recv_sent(&res_ok(&unsub))[0]["params"], sub_params("a"));

    // Unfollowed subscribes in flight count toward the 16 places and appear sorted.
    let mut p = Peer::welcomed();
    fill(&mut p, 0..MAX_IN_FLIGHT - 2);
    for session in ["y", "x"] {
        assert_eq!(p.subscribe(session).unwrap().len(), 1);
        assert!(p.unsubscribe(session).is_empty());
    }
    assert_eq!(p.subscribe("a"), Ok(vec![]));
    assert_eq!(p.follow("a"), places(&["x", "y"]));
}

/// Records feed framing (O7): record frames only between subscribe ok and unsubscribe ok / end.
#[test]
fn records_feed_lifecycle() {
    let subscribed = |more: bool| {
        let mut p = Peer::welcomed();
        let (sub, _) = p.perform(Operation::records_subscribe()).unwrap();
        let reply = res(&sub, json!({"more": more, "records": []}));
        assert_eq!(p.recv(&reply), [Output::RecordsChanged]);
        p
    };

    Peer::welcomed().broken(RECORD_CHANGE, "record frame");

    let mut p = subscribed(true);
    assert!(p.records().rows().is_empty());
    assert!(p.records().more());
    assert_eq!(p.recv(RECORD_CHANGE), [Output::RecordsChanged]);

    // Refused `records.unsubscribe` keeps the feed live; only an ok reply ends it.
    let (unsub, _) = p.perform(Operation::records_unsubscribe()).unwrap();
    let reply = p.recv(&res_error(&unsub, "busy"));
    assert!(matches!(reply.as_slice(), [Output::Reply { .. }]));
    assert_eq!(p.recv(RECORD_CHANGE), [Output::RecordsChanged]);

    let (unsub, _) = p.perform(Operation::records_unsubscribe()).unwrap();
    let reply = p.recv(&res_ok(&unsub));
    assert!(matches!(reply.as_slice(), [Output::Reply { .. }]));
    p.broken(RECORD_CHANGE, "record frame");

    // `records_end` marks the feed ended and subsequent record frames break.
    let mut p = subscribed(false);
    let out = p.recv(r#"{"type":"records_end"}"#);
    assert_eq!(out, [Output::RecordsEnded]);
    assert!(p.records().ended());
    p.broken(RECORD_CHANGE, "record frame");
}
