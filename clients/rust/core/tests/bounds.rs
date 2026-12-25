//! The transport bounds of the Rust client match `test/fixtures/wire/bounds.json`.

use helyx_client_core::handshake;
use helyx_client_core::json::{Json, REQUEST_BYTES, WIRE, decode};

#[test]
fn the_client_has_the_bounds_of_the_file() {
    let bounds = decode(include_str!("../../../../test/fixtures/wire/bounds.json")).unwrap();
    let int = |v: &Json, key: &str| v.get(key).and_then(Json::as_u64).unwrap();

    assert_eq!(handshake::PROTOCOL, int(&bounds, "protocol"));
    assert_eq!(REQUEST_BYTES as u64, int(&bounds, "request_bytes"));
    assert_eq!(WIRE.frame_bytes as u64, int(&bounds, "server_frame_bytes"));
}
