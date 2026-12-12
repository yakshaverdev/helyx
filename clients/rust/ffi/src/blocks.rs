//! UI block and ask-answer conversions directly between `helyx_client_core`
//! values and owned UniFFI types, with no intermediate JSON string round-trips.

use crate::types::{
    Ask, AskAnswer, BlockView, DiffHunk, DiffLine, DiffLineKind, FormOption, FormQuestion,
};
use helyx_client_core::json::{Json, object};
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
            View::Diff(diff) => {
                let (shown, omitted) = diff.shown();
                BlockView::Diff {
                    text: cut(block.text),
                    path: diff.path.clone(),
                    added: diff.added,
                    removed: diff.removed,
                    hunks: shown.into_iter().map(|(h, lines)| hunk(h, lines)).collect(),
                    omitted_lines: omitted as u64,
                    cut: block.cut,
                }
            }
            View::Html(html) => BlockView::Html {
                text: cut(block.text),
                title: html.title,
                html: html.html,
                height: html.height,
                cut: block.cut,
            },
            View::Text => match secret(value, &block.kind) {
                Some((label, hint, delivery)) => BlockView::Secret {
                    text: cut(block.text),
                    label,
                    hint,
                    delivery,
                },
                None => BlockView::Text {
                    kind: block.kind,
                    text: cut(block.text),
                },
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
        AskAnswer::Secret { value } => object([("value", value.as_str().into())]),
        AskAnswer::Cancel => object([("cancelled", Json::Bool(true))]),
    }
}

/// The id of the ask that the host answers now: the oldest open ask of a kind
/// that the host reads (`Form`, `Approval`, or `Secret`).
pub fn answering(asks: &[Ask]) -> Option<String> {
    asks.iter()
        .find(|ask| {
            matches!(
                ask.request,
                BlockView::Form { .. } | BlockView::Approval { .. } | BlockView::Secret { .. }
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

/// The fields of a `secret` (`Helyx.UIBlocks.secret/2`): its label, its
/// hint, and its delivery, or none when the block is not one or its label is
/// not a string of 1 to 120 bytes. The core vocabulary does not read this
/// kind, so the bindings read it from the block that passed the envelope.
fn secret(value: &Json, kind: &str) -> Option<(String, Option<String>, String)> {
    if kind != "secret" {
        return None;
    }
    let label = value.get("label")?.as_str()?;
    if !(1..=MAX_SECRET_LABEL_BYTES).contains(&label.len()) {
        return None;
    }
    let hint = match value.get("hint") {
        None | Some(Json::Null) => None,
        Some(hint) => Some(cut(hint.as_str()?.to_owned())),
    };
    let delivery = match value.get("delivery") {
        None | Some(Json::Null) => "file",
        Some(delivery) => delivery.as_str()?,
    };
    Some((label.to_owned(), hint, delivery.to_owned()))
}

/// The bytes of the label of a `secret`, as `request_secret` bounds it.
const MAX_SECRET_LABEL_BYTES: usize = 120;

fn hunk(hunk: &vocabulary::Hunk, lines: &[vocabulary::DiffLine]) -> DiffHunk {
    DiffHunk {
        old_start: hunk.old_start,
        old_lines: hunk.old_lines,
        new_start: hunk.new_start,
        new_lines: hunk.new_lines,
        lines: lines
            .iter()
            .map(|line| DiffLine {
                kind: match line.kind {
                    vocabulary::LineKind::Context => DiffLineKind::Context,
                    vocabulary::LineKind::Removed => DiffLineKind::Removed,
                    vocabulary::LineKind::Added => DiffLineKind::Added,
                },
                text: line.text.clone(),
                old: line.old,
                new: line.new,
            })
            .collect(),
    }
}
