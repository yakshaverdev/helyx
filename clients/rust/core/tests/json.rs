use helyx_client_core::Broken;
use helyx_client_core::json::{Json, Limits, WIRE, decode, decode_within};

#[test]
fn decodes_and_encodes_json_values() {
    let value = decode(r#"{"a":1,"b":"hi","c":[true,null,false]}"#).unwrap();
    assert_eq!(value.get("a").and_then(Json::as_u64), Some(1));
    assert_eq!(value.get("b").and_then(Json::as_str), Some("hi"));
    assert_eq!(
        value.get("c").and_then(Json::as_array).map(|a| a.len()),
        Some(3)
    );
    assert_eq!(decode(&value.encode()).unwrap(), value);
}

#[test]
fn enforces_frame_byte_limit_and_rejects_malformed_json() {
    let small = Limits {
        frame_bytes: 16,
        ..WIRE
    };
    assert!(decode_within(r#"{"a":1}"#, small).is_ok());
    assert!(decode_within(&"a".repeat(17), small).is_err());
    assert!(decode("{not json").is_err());
}

#[test]
fn rejects_oversized_wire_integers_cleanly_at_serde_json_f64_bound() {
    // Core-admitted integers (u64::MAX and 100-digit tool-call/UI-block cap) decode cleanly
    // (note: serde_json reads integers > u64::MAX via IEEE 754 f64).
    assert!(decode(&format!(r#"{{"n":{}}}"#, u64::MAX)).is_ok());
    assert!(decode(&format!(r#"{{"n":{}}}"#, "9".repeat(100))).is_ok());

    // 310, 311, 1,024, and 1,025-digit integers all exceed f64::MAX (~1.8e308, 309 digits)
    // and fail cleanly as Broken("json").
    for digits in [310, 311, WIRE.integer_chars, WIRE.integer_chars + 1] {
        let raw = "9".repeat(digits);
        assert_eq!(
            decode(&format!(r#"{{"n":{raw}}}"#)),
            Err(Broken("json")),
            "{digits}"
        );
        assert_eq!(
            decode(&format!(r#"{{"n":-{raw}}}"#)),
            Err(Broken("json")),
            "-{digits}"
        );
    }
}
