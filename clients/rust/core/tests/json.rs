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
