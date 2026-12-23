//! The usage model of the client: the forms of the footer, the context
//! percent and its level, and the saturating sums
//! (`docs/features/usage-and-limits.md`, "The footer").

mod common;
use common::j;
use helyx_client_core::message::Message;
use helyx_client_core::usage::{
    BAD_PERCENT, Context, Level, Totals, WARN_PERCENT, context_percent, cost_text, level,
    tokens_text,
};
use serde_json::json;

fn totals(cost: Option<f64>, unknown: bool, list: bool) -> Totals {
    Totals {
        cost,
        unknown,
        list,
        ..Totals::default()
    }
}

fn context(tokens: Option<u64>, window: Option<u64>, model: &str) -> Context {
    Context {
        tokens,
        window,
        model: Some(model.to_owned()),
        bytes: 0,
    }
}

#[test]
fn footer_token_and_cost_formatting() {
    for (n, expected) in [
        (999, "999"),
        (1_000, "1.0k"),
        (999_999, "999.9k"),
        (1_000_000, "1.0M"),
        (1_000_000_000, "1.0B"),
        (999_999_999_999, "999.9B"),
        (1_000_000_000_000, ">999B"),
        (u64::MAX, ">999B"),
    ] {
        assert_eq!(tokens_text(n), expected, "tokens({n})");
    }

    for (label, cost, unknown, list, expected) in [
        ("known", Some(1.23), false, false, Some("$1.23")),
        ("known + unknown", Some(1.23), true, false, Some("≥$1.23")),
        ("list price", Some(1.23), false, true, Some("$1.23 list")),
        ("only unknown", None, true, false, Some("$?")),
        ("no usage", None, false, false, None),
        ("under $0.01", Some(0.0042), false, false, Some("$0.0042")),
        ("top cap", Some(100_000.0), false, false, Some(">$99999")),
    ] {
        let got = cost_text(&totals(cost, unknown, list));
        assert_eq!(got.as_deref(), expected, "{label}");
    }
}

#[test]
fn context_percent_and_level_bounds() {
    let model = "fake/echo";
    for (label, tokens, window, ctx_model, expected) in [
        (
            "at warn",
            Some(WARN_PERCENT),
            Some(100),
            model,
            Some(WARN_PERCENT),
        ),
        (
            "over warn",
            Some(WARN_PERCENT + 1),
            Some(100),
            model,
            Some(WARN_PERCENT + 1),
        ),
        (
            "at bad",
            Some(BAD_PERCENT),
            Some(100),
            model,
            Some(BAD_PERCENT),
        ),
        (
            "over bad",
            Some(BAD_PERCENT + 1),
            Some(100),
            model,
            Some(BAD_PERCENT + 1),
        ),
        (
            "over 999% stays exact",
            Some(1_000),
            Some(100),
            model,
            Some(1_000),
        ),
        ("other model", Some(50), Some(100), "other/model", None),
        ("missing tokens", None, Some(100), model, None),
        ("missing window", Some(50), None, model, None),
    ] {
        let got = context_percent(&context(tokens, window, ctx_model), model);
        assert_eq!(got, expected, "{label}");
    }

    for (percent, expected) in [
        (WARN_PERCENT, Level::Normal),
        (WARN_PERCENT + 1, Level::Warn),
        (BAD_PERCENT, Level::Warn),
        (BAD_PERCENT + 1, Level::Bad),
    ] {
        assert_eq!(level(percent), expected, "level({percent})");
    }
}

#[test]
fn a_sum_past_the_largest_u64_saturates() {
    let message = Message::parse(&j(&json!({
        "id": "a1", "role": "assistant", "content": [],
        "usage": {"input": u64::MAX, "output": u64::MAX,
                  "cache_read": u64::MAX, "cache_write": u64::MAX}
    })))
    .unwrap();
    let mut totals = Totals::default();
    totals.add(&message);
    totals.add(&message);
    assert_eq!(
        (
            totals.input,
            totals.output,
            totals.cache_read,
            totals.cache_write
        ),
        (u64::MAX, u64::MAX, u64::MAX, u64::MAX)
    );
    // The usage has no cost, so the sum marks the cost as unknown.
    assert!(totals.unknown);
    assert_eq!(totals.cost, None);
}
