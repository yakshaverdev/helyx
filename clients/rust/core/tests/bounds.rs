//! The constants of the client equal `test/fixtures/wire/bounds.json`, the one
//! file that holds the numbers of the wire; the server reads the same file.

use helyx_client_core::json::{Json, WIRE, decode};
use helyx_client_core::{frame, handshake, operation, parts, records};

#[test]
fn the_client_has_the_bounds_of_the_file() {
    let bounds = decode(include_str!("../../../../test/fixtures/wire/bounds.json")).unwrap();
    let int = |v: &Json, key: &str| v.get(key).and_then(Json::as_u64).unwrap();

    assert_eq!(handshake::PROTOCOL, int(&bounds, "protocol"));
    assert_eq!(parts::FRAME_BYTES as u64, int(&bounds, "frame_bytes"));
    assert_eq!(parts::PART_BYTES as u64, int(&bounds, "part_bytes"));
    assert_eq!(parts::REQUEST_BYTES as u64, int(&bounds, "request_bytes"));
    assert_eq!(WIRE.frame_bytes as u64, int(&bounds, "server_frame_bytes"));
    assert_eq!(WIRE.values as u64, int(&bounds, "server_frame_values"));
    assert_eq!(WIRE.integer_chars as u64, int(&bounds, "integer_chars"));
    assert_eq!(records::MAX_ROWS as u64, int(&bounds, "record_rows"));
    assert_eq!(
        operation::MAX_EFFORT_BYTES as u64,
        int(&bounds, "effort_bytes")
    );

    let deadlines = match bounds.get("deadlines_ms") {
        Some(Json::Object(entries)) => entries,
        other => panic!("expected deadlines_ms object, got {other:?}"),
    };
    assert!(!deadlines.is_empty(), "deadlines_ms must not be empty");
    let mut saw_default = false;
    for (key, value) in deadlines {
        let bound_ms = value.as_u64().unwrap();
        match key.as_str() {
            "default" => {
                saw_default = true;
                let ms = operation::deadline("prompt").unwrap().as_millis() as u64;
                assert_eq!(ms, bound_ms, "default");
            }
            // Under a Hub, `sessions.saved` runs the scan plus one Hub call (+5,000 ms),
            // so the client knows the larger bound (`operation::deadline`).
            "sessions.saved" => {
                let ms = operation::deadline("sessions.saved").unwrap().as_millis() as u64;
                assert_eq!(ms, bound_ms + 5_000, "sessions.saved");
            }
            // Extension ops sent via `Request::Custom` do not have built-in arms in
            // `operation::deadline`; verify they stay within `MAX_CUSTOM_DEADLINE`.
            "files.tree" | "files.read" => {
                assert!(
                    bound_ms > 0 && bound_ms <= operation::MAX_CUSTOM_DEADLINE.as_millis() as u64,
                    "{key}"
                );
            }
            "abort"
            | "stop"
            | "subscribe"
            | "worktrees.list"
            | "worktrees.remove"
            | "git.diff"
            | "git.commit"
            | "git.push"
            | "checkpoints.list"
            | "checkpoints.diff"
            | "checkpoints.restore"
            | "voice.transcribe"
            | "session.aside"
            | "session.handoff" => {
                let ms = operation::deadline(key).unwrap().as_millis() as u64;
                assert_eq!(ms, bound_ms, "{key}");
            }
            other => panic!("unhandled deadlines_ms key in bounds.json: {other}"),
        }
    }
    assert!(saw_default, "deadlines_ms must include default");

    let codes: Vec<&str> = bounds
        .get("error_codes")
        .and_then(Json::as_array)
        .unwrap()
        .iter()
        .map(|code| code.as_str().unwrap())
        .collect();
    assert_eq!(frame::ERROR_CODES, codes.as_slice());
}
