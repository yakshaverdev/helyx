//! Typed UI block envelope checks (`docs/features/ui-blocks.md`).

use crate::check::{Broken, Checked, object, string};
use crate::json::Json;

pub const MAX_BYTES: usize = 65_536;
pub const MAX_RESULT_BLOCKS: usize = 8;
const MAX_NAME_BYTES: usize = 64;

pub fn block(value: &Json) -> Checked<&Json> {
    envelope(value)?;
    if size(value)? > MAX_BYTES {
        return Err(Broken("ui block size"));
    }
    Ok(value)
}

pub fn envelope(value: &Json) -> Checked<()> {
    let map = object(value, "ui block")?;
    let kind = string(map, "kind", "ui block kind")?;
    let name = |b: u8| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'_';
    if kind.is_empty() || kind.len() > MAX_NAME_BYTES || !kind.bytes().all(name) {
        return Err(Broken("ui block kind"));
    }
    string(map, "text", "ui block text")?;
    match map.get("cut") {
        Some(cut) if cut.as_bool().is_none() => Err(Broken("ui block cut")),
        _ => Ok(()),
    }
}

pub(crate) fn size(value: &Json) -> Checked<usize> {
    serde_json::to_string(value)
        .map(|s| s.len())
        .map_err(|_| Broken("ui block json"))
}
