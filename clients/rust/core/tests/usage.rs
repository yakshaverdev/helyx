//! The usage model of the client: saturating sums
//! (`docs/features/usage-and-limits.md`).

mod common;
use common::j;
use helyx_client_core::message::Message;
use helyx_client_core::usage::Totals;
use serde_json::json;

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
