//! Minimal value checks for wire protocol 1 handshake frames.

use crate::json::Json;

/// A frame that breaks the contract of the wire: the client ends the connection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Broken(pub &'static str);

pub type Checked<T> = Result<T, Broken>;

/// `value` when it is an object; the other checks read its keys.
pub(crate) fn object<'a>(value: &'a Json, what: &'static str) -> Checked<&'a Json> {
    matches!(value, Json::Object(_))
        .then_some(value)
        .ok_or(Broken(what))
}

/// The value of an optional key: absent and null are the same.
pub(crate) fn optional<'a>(map: &'a Json, key: &str) -> Option<&'a Json> {
    map.get(key).filter(|value| !value.is_null())
}

pub(crate) fn field<'a>(map: &'a Json, key: &str, what: &'static str) -> Checked<&'a Json> {
    map.get(key).ok_or(Broken(what))
}

pub(crate) fn string<'a>(map: &'a Json, key: &str, what: &'static str) -> Checked<&'a str> {
    field(map, key, what)?.as_str().ok_or(Broken(what))
}

pub(crate) fn int(value: &Json, what: &'static str) -> Checked<u64> {
    value.as_u64().ok_or(Broken(what))
}

pub(crate) fn int_key(map: &Json, key: &str, what: &'static str) -> Checked<u64> {
    int(field(map, key, what)?, what)
}

pub(crate) fn one_of<'a>(
    map: &'a Json,
    key: &str,
    allowed: &[&str],
    what: &'static str,
) -> Checked<&'a str> {
    let text = string(map, key, what)?;
    allowed.contains(&text).then_some(text).ok_or(Broken(what))
}
