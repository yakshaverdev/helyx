//! Runs the wire conformance fixtures of `test/fixtures/wire/` against the
//! client core: `server_frames.json` and `folds.json`.

use helyx_client_core::Broken;
use helyx_client_core::fold::State;
use helyx_client_core::frame::{self, OPS, Reply, Sent, ServerFrame};
use helyx_client_core::handshake::{Credential, Handshake, Step};
use helyx_client_core::json::{self, Json, object};
use serde_json::json;

mod common;
use common::{at, j, load, matches, observe, s};

#[track_caller]
fn text(value: &Json) -> &str {
    value.as_str().unwrap()
}

#[track_caller]
fn frame(value: &Json) -> Json {
    json::decode(&value.encode()).unwrap()
}

#[track_caller]
fn cases<'a>(fixture: &'a Json, key: &str) -> &'a [Json] {
    let cases = at(fixture, key).as_array().unwrap();
    assert!(!cases.is_empty(), "{key}");
    cases
}

#[track_caller]
fn op(name: &str) -> &'static str {
    OPS.iter().find(|op| **op == name).unwrap()
}

#[test]
fn server_frames() {
    use ServerFrame::{Event, SessionEnd};

    let fixture = load("server_frames.json");
    for case in cases(&fixture, "handshake") {
        let mut handshake = Handshake::new(Credential::none());
        let mut outcome = Ok(None);
        for sent in at(case, "frames").as_array().unwrap() {
            outcome = handshake.step(&frame(sent)).map(Some);
            if !matches!(outcome, Ok(Some(Step::Send(_)))) {
                break;
            }
        }
        let got = match outcome {
            Ok(Some(Step::Welcome(_))) => "welcome".into(),
            Ok(Some(Step::Refused(n))) => object([("refused", n.into())]),
            Err(Broken(_)) => "broken".into(),
            other => panic!("{}: {other:?}", text(at(case, "name"))),
        };
        assert_eq!(&got, at(case, "expect"), "{}", text(at(case, "name")));
    }

    for case in cases(&fixture, "res") {
        let request_op = op(text(at(case, "op")));
        let parsed = frame::parse(&frame(at(case, "frame")), |id| {
            (id == "1").then_some(Sent::Known(request_op))
        });
        let got = if parsed.is_ok() { "valid" } else { "broken" };
        let name = text(at(case, "name"));
        assert_eq!(&Json::from(got), at(case, "expect"), "{name}: {parsed:?}");
    }
    let orphan = json!({"type": "res", "id": "9", "ok": true, "result": {}});
    assert!(frame::parse(&j(&orphan), |_| None).is_err());

    for section in ["event", "session_end"] {
        for case in cases(&fixture, section) {
            let name = text(at(case, "name"));
            let parsed = frame::parse(&frame(at(case, "frame")), |_| None);
            let got = match (section, parsed) {
                ("event", Ok(Event { event, .. })) if event.data.is_none() => "ignored",
                ("event", Ok(Event { .. })) | ("session_end", Ok(SessionEnd { .. })) => "valid",
                (_, Ok(other)) => panic!("{section}/{name}: {other:?}"),
                (_, Err(_)) => "broken",
            };
            assert_eq!(&Json::from(got), at(case, "expect"), "{section}/{name}");
        }
    }
}

#[test]
fn handshake_token_proof_and_second_challenge() {
    // base64(HMAC-SHA256(SHA-256("secret"), 32 zero bytes)), computed with Python.
    let challenge =
        j(&json!({"type": "challenge", "nonce": "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA="}));
    let proof = "4S4uSYUrpAhYdX9/8bK9oHO08/6IFKJIHMUaRdEiUyQ=";
    let mut authed = Handshake::new(Credential::token("secret"));
    let Ok(Step::Send(hello)) = authed.step(&challenge) else {
        panic!("expected hello")
    };
    assert_eq!(
        s(&hello),
        json!({"type": "hello", "protocol": 19, "proof": proof})
    );
    assert!(!hello.encode().contains("secret") && authed.step(&challenge).is_err());
}

#[test]
fn folds() {
    for case in cases(&load("folds.json"), "cases") {
        let name = text(at(case, "name"));
        let mut state = State::default();
        let mut in_flight: Option<(String, &'static str)> = None;
        for step in at(case, "steps").as_array().unwrap() {
            if let Some(request) = step.get("client") {
                let params = at(request, "params");
                let sent = state.subscribe_params(text(at(params, "session")));
                assert!(
                    matches(params, &sent) && matches(&sent, params),
                    "{name}: {} against {}",
                    sent.encode(),
                    params.encode()
                );
                in_flight = Some((
                    text(at(request, "id")).to_owned(),
                    op(text(at(request, "op"))),
                ));
            } else if let Some(server) = step.get("server") {
                let parsed = frame::parse(&frame(server), |id| {
                    in_flight
                        .as_ref()
                        .filter(|(req, _)| req == id)
                        .map(|(_, op)| Sent::Known(op))
                });
                let applied = match parsed.unwrap_or_else(|e| panic!("{name}: {e:?}")) {
                    ServerFrame::Res {
                        result: Ok(Reply::Subscribe { subscribed, .. }),
                        ..
                    } => state.subscribed(subscribed),
                    ServerFrame::Event { event, .. } => state.apply(*event),
                    ServerFrame::Res { .. }
                    | ServerFrame::SessionEnd { .. }
                    | ServerFrame::Record(_)
                    | ServerFrame::RecordsEnd => Ok(()),
                };
                applied.unwrap_or_else(|e| panic!("{name}: {e:?}"));
            } else if let Some(expect) = step.get("expect") {
                let held = observe(&state);
                assert!(
                    matches(expect, &held),
                    "{name}: {} against {}",
                    expect.encode(),
                    held.encode()
                );
            } else {
                assert!(step.get("close").is_some(), "{name}: {}", step.encode());
            }
        }
    }
}
