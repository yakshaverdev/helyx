//! Wire JSON representation backed directly by `serde_json`.

use crate::check::{Broken, Checked};
use serde::Serialize;
use serde::de::{self, DeserializeSeed, MapAccess, SeqAccess, Visitor};
use serde::ser::{SerializeMap, Serializer};
use std::collections::BTreeMap;
use std::fmt;

#[derive(Debug, Clone, PartialEq)]
pub enum Json {
    Null,
    Bool(bool),
    Number(String),
    String(String),
    Array(Vec<Json>),
    Object(Vec<(String, Json)>),
}

/// The largest client request frame (25 MiB).
pub const REQUEST_BYTES: usize = 26_214_400;

/// The largest server frame (`server_frame_bytes` of the wire).
pub const SERVER_FRAME_BYTES: usize = 1_611_661_312;

/// Frame decode bounds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Limits {
    pub frame_bytes: usize,
}

pub const WIRE: Limits = Limits {
    frame_bytes: SERVER_FRAME_BYTES,
};

pub fn decode(text: &str) -> Checked<Json> {
    decode_within(text, WIRE)
}

pub fn decode_within(text: &str, limits: Limits) -> Checked<Json> {
    if text.len() > limits.frame_bytes {
        return Err(Broken("frame size"));
    }
    serde_json::from_str::<serde_json::Value>(text)
        .map(from_value)
        .map_err(|_| Broken("json"))
}

/// Streaming bounded decode for caller-supplied JSON (`Operation::custom_json`):
/// enforces byte size, total value/key count, and container nesting depth during
/// decode so oversized payloads never allocate an unbounded tree.
pub(crate) fn decode_bounded(
    text: &str,
    frame_bytes: usize,
    max_values: usize,
    max_depth: usize,
) -> Checked<Json> {
    if text.len() > frame_bytes {
        return Err(Broken("frame size"));
    }
    let mut budget = Budget {
        values_left: max_values,
        max_depth,
        overflow: None,
    };
    let mut de = serde_json::Deserializer::from_str(text);
    match (BoundedSeed {
        budget: &mut budget,
        depth: 0,
    })
    .deserialize(&mut de)
    {
        Ok(value) => {
            de.end().map_err(|_| Broken("json"))?;
            Ok(value)
        }
        Err(_) => Err(Broken(budget.overflow.unwrap_or("json"))),
    }
}

struct Budget {
    values_left: usize,
    max_depth: usize,
    overflow: Option<&'static str>,
}

impl Budget {
    fn take_value<E: de::Error>(&mut self) -> Result<(), E> {
        if self.values_left == 0 {
            self.overflow = Some("values");
            return Err(E::custom("values"));
        }
        self.values_left -= 1;
        Ok(())
    }

    fn enter_container<E: de::Error>(&mut self, next_depth: usize) -> Result<(), E> {
        if next_depth > self.max_depth {
            self.overflow = Some("depth");
            return Err(E::custom("depth"));
        }
        Ok(())
    }
}

struct BoundedSeed<'a> {
    budget: &'a mut Budget,
    depth: usize,
}

impl<'de> DeserializeSeed<'de> for BoundedSeed<'_> {
    type Value = Json;

    fn deserialize<D: serde::Deserializer<'de>>(self, deserializer: D) -> Result<Json, D::Error> {
        self.budget.take_value()?;
        deserializer.deserialize_any(BoundedVisitor {
            budget: self.budget,
            depth: self.depth,
        })
    }
}

struct BoundedVisitor<'a> {
    budget: &'a mut Budget,
    depth: usize,
}

impl<'de> Visitor<'de> for BoundedVisitor<'_> {
    type Value = Json;

    fn expecting(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("a JSON value")
    }

    fn visit_bool<E>(self, v: bool) -> Result<Json, E> {
        Ok(Json::Bool(v))
    }

    fn visit_i64<E>(self, v: i64) -> Result<Json, E> {
        Ok(Json::Number(v.to_string()))
    }

    fn visit_u64<E>(self, v: u64) -> Result<Json, E> {
        Ok(Json::Number(v.to_string()))
    }

    fn visit_f64<E: de::Error>(self, v: f64) -> Result<Json, E> {
        serde_json::Number::from_f64(v)
            .map(|n| Json::Number(n.to_string()))
            .ok_or_else(|| E::custom("non-finite float"))
    }

    fn visit_str<E: de::Error>(self, v: &str) -> Result<Json, E> {
        Ok(Json::String(v.to_owned()))
    }

    fn visit_string<E>(self, v: String) -> Result<Json, E> {
        Ok(Json::String(v))
    }

    fn visit_unit<E>(self) -> Result<Json, E> {
        Ok(Json::Null)
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Json, A::Error> {
        let next = self.depth + 1;
        self.budget.enter_container(next)?;
        let mut items = Vec::new();
        while let Some(item) = seq.next_element_seed(BoundedSeed {
            budget: self.budget,
            depth: next,
        })? {
            items.push(item);
        }
        Ok(Json::Array(items))
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<Json, A::Error> {
        let next = self.depth + 1;
        self.budget.enter_container(next)?;
        let mut pairs = BTreeMap::new();
        while let Some(key) = map.next_key::<String>()? {
            self.budget.take_value()?;
            let value = map.next_value_seed(BoundedSeed {
                budget: self.budget,
                depth: next,
            })?;
            pairs.insert(key, value);
        }
        Ok(Json::Object(pairs.into_iter().collect()))
    }
}

fn from_value(value: serde_json::Value) -> Json {
    match value {
        serde_json::Value::Null => Json::Null,
        serde_json::Value::Bool(b) => Json::Bool(b),
        serde_json::Value::Number(n) => Json::Number(n.to_string()),
        serde_json::Value::String(s) => Json::String(s),
        serde_json::Value::Array(items) => Json::Array(items.into_iter().map(from_value).collect()),
        serde_json::Value::Object(pairs) => {
            Json::Object(pairs.into_iter().map(|(k, v)| (k, from_value(v))).collect())
        }
    }
}

impl Json {
    pub fn get(&self, key: &str) -> Option<&Json> {
        match self {
            Json::Object(pairs) => pairs.iter().find(|(k, _)| k == key).map(|(_, v)| v),
            _ => None,
        }
    }

    pub fn is_null(&self) -> bool {
        matches!(self, Json::Null)
    }

    pub fn as_str(&self) -> Option<&str> {
        match self {
            Json::String(text) => Some(text),
            _ => None,
        }
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Json::Bool(b) => Some(*b),
            _ => None,
        }
    }

    pub fn as_array(&self) -> Option<&[Json]> {
        match self {
            Json::Array(items) => Some(items),
            _ => None,
        }
    }

    pub fn as_u64(&self) -> Option<u64> {
        match self {
            Json::Number(text) => natural(text).map(|digits| digits.parse().unwrap_or(u64::MAX)),
            _ => None,
        }
    }

    pub fn as_nonnegative_f64(&self) -> Option<f64> {
        match self {
            Json::Number(text) => text.parse().ok().filter(|n: &f64| *n >= 0.0),
            _ => None,
        }
    }

    pub fn encode(&self) -> String {
        serde_json::to_string(self).expect("a Json is JSON")
    }
}

impl Serialize for Json {
    fn serialize<S>(&self, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        match self {
            Json::Null => serializer.serialize_unit(),
            Json::Bool(value) => serializer.serialize_bool(*value),
            Json::Number(text) => {
                let n: serde_json::Number =
                    serde_json::from_str(text).map_err(serde::ser::Error::custom)?;
                n.serialize(serializer)
            }
            Json::String(text) => serializer.serialize_str(text),
            Json::Array(items) => items.serialize(serializer),
            Json::Object(pairs) => {
                let mut map = serializer.serialize_map(Some(pairs.len()))?;
                for (key, value) in pairs {
                    map.serialize_entry(key, value)?;
                }
                map.end()
            }
        }
    }
}

impl From<&str> for Json {
    fn from(text: &str) -> Json {
        Json::String(text.to_owned())
    }
}

impl From<u64> for Json {
    fn from(n: u64) -> Json {
        Json::Number(n.to_string())
    }
}

/// Digits of a JSON integer >= 0 (`-0` is `0`).
pub(crate) fn natural(text: &str) -> Option<&str> {
    match text {
        "-0" => Some("0"),
        _ if !text.is_empty() && text.bytes().all(|b| b.is_ascii_digit()) => Some(text),
        _ => None,
    }
}

pub fn object<const N: usize>(pairs: [(&str, Json); N]) -> Json {
    Json::Object(pairs.into_iter().map(|(k, v)| (k.to_owned(), v)).collect())
}
