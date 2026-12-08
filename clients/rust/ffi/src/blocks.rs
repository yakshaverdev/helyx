//! UI block and ask-answer conversions directly between `helyx_client_core`
//! values and owned UniFFI types, with no intermediate JSON string round-trips.

use crate::types::{Ask, AskAnswer, BlockView, FormOption, FormQuestion};
use helyx_client_core::json::Json;
use helyx_client_core::operation::{self, FormAnswer};
use helyx_client_core::ui_block;
use helyx_client_core::vocabulary::{self, View};

/// Converts a core JSON UI block directly into the owned `BlockView` that a
/// host draws, without encoding or re-parsing JSON.
///
/// A value that is not a UI block envelope gives a `Text` view with an empty
/// kind and its encoded text, cut to `ui_block::MAX_BYTES` at a character
/// boundary.
pub fn view(value: &Json) -> BlockView {
    match vocabulary::UiBlock::read(value) {
        Ok(block) => match block.view {
            View::Form(form) => BlockView::Form {
                text: cut(block.text),
                questions: form.questions.into_iter().map(question).collect(),
            },
            View::Approval(approval) => BlockView::Approval {
                text: cut(block.text),
                tool: approval.tool,
                provider: approval.provider,
                arguments: approval.arguments,
            },
            // The bindings have no diff view yet, so a `diff` shows its text,
            // the fallback of the kind (`docs/features/ui-blocks.md`).
            View::Text | View::Diff(_) => BlockView::Text {
                kind: block.kind,
                text: cut(block.text),
            },
        },
        Err(_) => BlockView::Text {
            kind: String::new(),
            text: cut(value.encode()),
        },
    }
}

/// Converts a typed `AskAnswer` directly into the wire `Json` payload of
/// `Operation::answer`.
pub fn answer_json(answer: AskAnswer) -> Json {
    match answer {
        AskAnswer::Approval { allow } => operation::approval_answer(allow),
        AskAnswer::Form { items } => {
            let items: Vec<FormAnswer> = items
                .into_iter()
                .map(|item| FormAnswer {
                    selected: item.selected,
                    other: item.other,
                })
                .collect();
            operation::form_answer(&items)
        }
    }
}

/// The id of the ask that the host answers now: the oldest open ask of a kind
/// that the host reads (`Form` or `Approval`).
pub fn answering(asks: &[Ask]) -> Option<String> {
    asks.iter()
        .find(|ask| {
            matches!(
                ask.request,
                BlockView::Form { .. } | BlockView::Approval { .. }
            )
        })
        .map(|ask| ask.ask_id.clone())
}

/// `text` cut to the bound of a block, at a character boundary.
fn cut(text: String) -> String {
    vocabulary::head(&text, ui_block::MAX_BYTES).0.to_owned()
}

fn question(question: vocabulary::Question) -> FormQuestion {
    FormQuestion {
        question: question.question,
        header: question.header,
        options: question
            .options
            .into_iter()
            .map(|option| FormOption {
                label: option.label,
                description: option.description,
            })
            .collect(),
        multi_select: question.multi_select,
    }
}
