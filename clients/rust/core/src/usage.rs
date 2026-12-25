//! The usage model of the client: the usage of a message, the session totals,
//! and the context estimate (`docs/features/usage-and-limits.md`). The rules
//! mirror `Helyx.Session.Totals` and `Helyx.Message.bytes/1`, so the live path,
//! a snapshot, and a resume give the same values.

use crate::check::{
    Checked, boolean, field, int, int_key, int_or_null, number, object, optional, optional_one_of,
    string_or_null,
};
use crate::json::Json;
use crate::message::{Block, Message};

/// The usage of one message, as the wire sends it.
#[derive(Debug, Clone, PartialEq)]
pub struct Usage {
    pub input: u64,
    pub output: u64,
    pub cache_read: u64,
    pub cache_write: u64,
    /// The number text as an `f64`, for display only.
    pub cost: Option<f64>,
    /// True for a list price (`cost_kind` `"list"`).
    pub list: bool,
    /// The prompt and the output of the last model call.
    pub context_tokens: Option<u64>,
    /// The context window of the model of the last call.
    pub context_window: Option<u64>,
}

/// The usage sums of a session, as `Helyx.Session.Totals` holds them.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Totals {
    pub input: u64,
    pub output: u64,
    pub cache_read: u64,
    pub cache_write: u64,
    /// The sum of the known costs, `None` when no cost is known.
    pub cost: Option<f64>,
    /// True when a usage had no cost.
    pub unknown: bool,
    /// True when a known cost is a list price.
    pub list: bool,
}

/// The context estimate of a session: the tokens of the last usage that had
/// `context_tokens`, plus the bytes of the messages after it.
#[derive(Debug, Clone, PartialEq)]
pub struct Context {
    pub tokens: Option<u64>,
    pub window: Option<u64>,
    pub model: Option<String>,
    pub bytes: u64,
}

/// The usage of one message, as the wire sends it.
pub fn parse_usage(value: &Json) -> Checked<Usage> {
    let map = object(value, "usage")?;
    Ok(Usage {
        input: int_key(map, "input", "usage")?,
        output: int_key(map, "output", "usage")?,
        cache_read: int_key(map, "cache_read", "usage")?,
        cache_write: int_key(map, "cache_write", "usage")?,
        cost: optional(map, "cost")
            .map(|cost| number(cost, "usage cost"))
            .transpose()?,
        list: optional_one_of(map, "cost_kind", &["list", "billed"], "usage cost_kind")?
            == Some("list"),
        context_tokens: optional(map, "context_tokens")
            .map(|n| int(n, "usage context"))
            .transpose()?,
        context_window: optional(map, "context_window")
            .map(|n| int(n, "usage context"))
            .transpose()?,
    })
}

/// The usage totals of a snapshot.
pub fn parse_totals(value: &Json) -> Checked<Totals> {
    let map = object(value, "usage totals")?;
    Ok(Totals {
        input: int_key(map, "input", "usage totals")?,
        output: int_key(map, "output", "usage totals")?,
        cache_read: int_key(map, "cache_read", "usage totals")?,
        cache_write: int_key(map, "cache_write", "usage totals")?,
        cost: match field(map, "cost", "usage totals")? {
            Json::Null => None,
            cost => Some(number(cost, "usage totals")?),
        },
        unknown: boolean(map, "unknown", "usage totals")?,
        list: boolean(map, "list", "usage totals")?,
    })
}

impl Context {
    /// The context state of a snapshot.
    pub fn parse(value: &Json) -> Checked<Context> {
        let map = object(value, "snapshot context")?;
        Ok(Context {
            tokens: int_or_null(map, "tokens", "snapshot context")?,
            window: int_or_null(map, "window", "snapshot context")?,
            model: string_or_null(map, "model", "snapshot context")?.map(str::to_owned),
            bytes: int_key(map, "bytes", "snapshot context")?,
        })
    }
}

/// Adds `message` to the context estimate, as
/// `Helyx.Session.Totals.context/2` does. A usage with `context_tokens` starts
/// a new estimate at its own message; another message adds its bytes to the
/// estimate that it has.
pub fn context(prev: Option<Context>, message: &Message) -> Option<Context> {
    match message
        .usage
        .as_ref()
        .and_then(|usage| usage.context_tokens.map(|tokens| (tokens, usage)))
    {
        Some((tokens, usage)) => Some(Context {
            tokens: Some(tokens),
            window: usage.context_window,
            model: message.model.clone(),
            bytes: 0,
        }),
        None => prev.map(|context| Context {
            bytes: context.bytes.saturating_add(bytes(message)),
            ..context
        }),
    }
}

/// The context state after a compaction, as `Helyx.Session.Totals.compacted/2`
/// does: the tokens become `tokens_after` with no bytes after them; the window
/// and the model stay. With no estimate it stays `None`.
pub fn compacted(prev: Option<Context>, tokens_after: Option<u64>) -> Option<Context> {
    prev.map(|context| Context {
        tokens: tokens_after,
        bytes: 0,
        ..context
    })
}

impl Totals {
    /// Adds the usage of `message`, as `Helyx.Session.Totals.add/2` does. A
    /// usage with no cost keeps the known sum and sets `unknown`.
    ///
    /// The sums saturate: the server sends integers of up to 100 digits, and
    /// `Json::as_u64` reads one past the largest `u64` as `u64::MAX`, so a
    /// sum must not panic.
    pub fn add(&mut self, message: &Message) {
        let Some(usage) = message.usage.as_ref() else {
            return;
        };
        self.input = self.input.saturating_add(usage.input);
        self.output = self.output.saturating_add(usage.output);
        self.cache_read = self.cache_read.saturating_add(usage.cache_read);
        self.cache_write = self.cache_write.saturating_add(usage.cache_write);
        match usage.cost {
            None => self.unknown = true,
            Some(cost) => {
                self.cost = Some(self.cost.unwrap_or(0.0) + cost);
                self.list |= usage.list;
            }
        }
    }
}

/// The bytes of the context estimate of one message: its text and thinking,
/// and for a tool call its name and its JSON arguments, as
/// `Helyx.Message.bytes/1` counts them.
fn bytes(message: &Message) -> u64 {
    message
        .content
        .iter()
        .map(block_bytes)
        .fold(0, u64::saturating_add)
}

fn block_bytes(block: &Block) -> u64 {
    match block {
        Block::Text(text) | Block::Thinking(text) => text.len() as u64,
        Block::ToolCall {
            name, arguments, ..
        } => (name.len() as u64).saturating_add(arguments.encode().len() as u64),
        Block::Unknown(_) => 0,
    }
}
