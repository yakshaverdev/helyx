//! Typed UI block envelope checks (`docs/features/ui-blocks.md`).

use crate::check::{Broken, Checked, field, object, string, string_or_null};
use crate::json::Json;

pub const MAX_BYTES: usize = 65_536;
pub const MAX_RESULT_BLOCKS: usize = 8;
const MAX_NAME_BYTES: usize = 64;

/// A block shown by a session, from a snapshot or a `ui_block` event.
#[derive(Debug, Clone, PartialEq)]
pub struct Shown {
    pub call_id: Option<String>,
    pub key: String,
    pub block: Json,
}

impl Shown {
    pub fn parse(value: &Json) -> Checked<Shown> {
        let map = object(value, "ui block")?;
        let key = string(map, "key", "ui block key")?;
        if key.is_empty() || key.len() > MAX_NAME_BYTES {
            return Err(Broken("ui block key"));
        }
        Ok(Shown {
            call_id: string_or_null(map, "call_id", "ui block")?.map(str::to_owned),
            key: key.to_owned(),
            block: block(field(map, "block", "ui block")?)?.clone(),
        })
    }
}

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
