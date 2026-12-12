//! The thread of Helyx Code (`docs/features/helyx-code-design.md`, "Thread
//! Workspace & Transcript"): the transcript in a centered measure of 720px,
//! with the user message as an elevated card, the assistant prose as
//! Markdown, consecutive tool calls as one collapsible summary, and the UI
//! blocks of `vocabulary`; the find bar; and under it the open ask, which
//! takes the place of the floating composer.

use gpui::{
    AnyElement, ClipboardItem, Context, Div, FontWeight, HighlightStyle, SharedString, Stateful,
    StyledText, WeakEntity, Window, div, list, prelude::*, px, rgb,
};
use helyx_client_core::fold::State;
use helyx_client_core::message::{Block, Message, Role};
use helyx_client_core::transcript::{Row, open_calls, rows};
use helyx_client_core::ui_block::MAX_BYTES;
use helyx_client_core::vocabulary::{
    Approval, Form, MAX_ARGUMENTS_BYTES, MAX_NAME_BYTES, MAX_TITLE_BYTES, UiBlock, View, head,
};
use helyx_desktop::ask::{FormState, Kind, Outcome, Panel};
use helyx_desktop::chrome::{Expanded, ToolGroup, ToolState};
use helyx_desktop::diff_drawer::Field;
use helyx_desktop::input::Focus;
use helyx_desktop::markdown::{self, Span};
use helyx_desktop::shell::{INTERACTION, MODEL, PERMISSION, Slots};
use helyx_desktop::theme::{MONO_FONT, Palette, RADIUS_CARD, RADIUS_MODAL, TRANSCRIPT_MAX_W};
use std::collections::HashMap;

use super::widgets::{Tone, button, dot, kbd, muted, pill};
use super::{Desktop, Snapshot, diff};

/// The lines of the composer that the window shows.
const COMPOSER_LINES: usize = 8;
/// The room of the body of an ask, in pixels, before it scrolls.
const ASK_HEIGHT: f32 = 420.;
/// The lines of a tool result that an expanded call shows.
const RESULT_LINES: usize = 8;
/// The bytes of a tool result that an expanded call shows.
const RESULT_BYTES: usize = 2_000;

/// One call of a tool group.
#[derive(Clone)]
pub(super) struct ToolCall {
    name: String,
    /// The argument that names what the call acts on, such as its command.
    detail: String,
    output: String,
    state: ToolState,
}

/// One item of the transcript list.
#[derive(Clone)]
pub(super) enum Item {
    User(String),
    Assistant {
        text: String,
        thinking: String,
        blocks: Vec<markdown::Block>,
    },
    /// Consecutive tool calls, keyed by the row of the first one.
    Tools {
        first: usize,
        calls: Vec<ToolCall>,
        group: ToolGroup,
    },
    /// A UI block, with the line of an ask: this window answers the oldest
    /// open ask that it reads, and the others wait for it.
    Block {
        block: UiBlock,
        note: Option<&'static str>,
    },
    Orphan(String),
    Notice(String),
}

impl Item {
    /// The text that the find bar searches.
    fn text(&self) -> String {
        match self {
            Item::User(text) | Item::Orphan(text) | Item::Notice(text) => text.clone(),
            Item::Assistant { text, thinking, .. } => format!("{thinking}\n{text}"),
            Item::Tools { calls, .. } => (calls.iter())
                .map(|call| format!("{} {}", call.name, call.detail))
                .collect::<Vec<_>>()
                .join("\n"),
            Item::Block { block, .. } => block.text.clone(),
        }
    }

    /// A measure of the item that changes when its height may.
    fn size(&self) -> usize {
        match self {
            Item::Tools { calls, .. } => {
                calls.len() * 3 + calls.iter().map(|c| c.output.len()).sum::<usize>()
            }
            _ => self.text().len(),
        }
    }
}

/// The items of `state`: each row, consecutive tool calls as one group, each
/// tool result's UI blocks, and the shown blocks and the asks of a call
/// under the oldest open call of its id; the partial, the blocks and asks
/// with no open call, and the notices at the end.
fn items(state: &State) -> Vec<Item> {
    let rows = rows(&state.messages);
    let open = open_calls(&rows);
    let mut under: HashMap<usize, Vec<Item>> = HashMap::new();
    let mut end = vec![];
    let mut place = |call_id: Option<&str>, item| match call_id.and_then(|id| open.get(id)) {
        Some(at) => under.entry(*at).or_default().push(item),
        None => end.push(item),
    };
    for shown in &state.ui_blocks {
        let block = UiBlock::read(&shown.block).expect("the core checked the block");
        place(shown.call_id.as_deref(), Item::Block { block, note: None });
    }
    // The window answers the oldest open ask that it reads; a later one
    // waits for it, and one that it cannot read waits for another client.
    let answering = Panel::answering(&state.asks);
    for ask in &state.asks {
        if let Some(block) = ask.block() {
            let note = Panel::note(ask, answering);
            place(Some(&ask.call_id), Item::Block { block, note });
        }
    }
    let mut items = Vec::with_capacity(rows.len() + end.len());
    let mut group: Option<(usize, Vec<ToolCall>)> = None;
    let flush = |group: &mut Option<(usize, Vec<ToolCall>)>, items: &mut Vec<Item>| {
        if let Some((first, calls)) = group.take() {
            let group = ToolGroup {
                states: calls.iter().map(|call| call.state).collect(),
            };
            items.push(Item::Tools {
                first,
                calls,
                group,
            });
        }
    };
    for (at, shown) in rows.iter().enumerate() {
        let mut extra: Vec<Item> = vec![];
        if let Row::Call {
            result: Some(result),
            ..
        } = shown
        {
            extra.extend(result.ui_blocks.iter().map(|value| Item::Block {
                block: UiBlock::read(value).expect("the core checked the block"),
                note: None,
            }));
        }
        extra.extend(under.remove(&at).unwrap_or_default());
        match shown {
            Row::Call {
                call: Block::ToolCall {
                    name, arguments, ..
                },
                result,
            } => {
                let call = ToolCall {
                    name: name.clone(),
                    detail: detail(arguments),
                    output: result.map(text).unwrap_or_default(),
                    state: match result {
                        None => ToolState::Running,
                        Some(result) if result.is_error => ToolState::Failed,
                        Some(_) => ToolState::Ok,
                    },
                };
                group.get_or_insert_with(|| (at, vec![])).1.push(call);
                // A block of a call ends its group, so it shows under it.
                if !extra.is_empty() {
                    flush(&mut group, &mut items);
                }
            }
            Row::Call { .. } => unreachable!("a call row holds a tool call"),
            Row::Message(message) => {
                let item = message_item(message);
                // An assistant message of tool calls only adds no row, so
                // the calls around it stay one group.
                if let Some(item) = item {
                    flush(&mut group, &mut items);
                    items.push(item);
                }
            }
            Row::Orphan(result) => {
                flush(&mut group, &mut items);
                items.push(Item::Orphan(format!(
                    "A tool result with no call\n{}",
                    text(result)
                )));
            }
        }
        items.extend(extra);
    }
    flush(&mut group, &mut items);
    if let Some(partial) = &state.partial
        && let Some(item) = message_item(partial)
    {
        items.push(item);
    }
    items.extend(end);
    items.extend(state.notices.iter().map(|n| Item::Notice(n.clone())));
    items
}

/// The item of a user or an assistant message; none for an assistant
/// message with no text.
fn message_item(message: &Message) -> Option<Item> {
    let body = (message.content.iter())
        .filter_map(|block| match block {
            Block::Text(text) => Some(text.clone()),
            Block::Unknown(kind) => Some(format!("[{kind}]")),
            Block::Thinking(_) | Block::ToolCall { .. } => None,
        })
        .collect::<Vec<_>>()
        .join("\n");
    match message.role {
        Role::User => Some(Item::User(body)),
        Role::Assistant | Role::ToolResult => {
            let thinking = (message.content.iter())
                .filter_map(|block| match block {
                    Block::Thinking(text) => Some(text.as_str()),
                    _ => None,
                })
                .collect::<Vec<_>>()
                .join("\n");
            if body.trim().is_empty() && thinking.trim().is_empty() {
                return None;
            }
            Some(Item::Assistant {
                blocks: markdown::parse(&body),
                text: body,
                thinking,
            })
        }
    }
}

/// The text of a message, with a placeholder for each block that is not
/// text: a block kind that the app does not know shows its kind.
fn text(message: &Message) -> String {
    message
        .content
        .iter()
        .filter_map(|block| match block {
            Block::Text(text) => Some(text.clone()),
            Block::Thinking(text) => Some(format!("({text})")),
            Block::ToolCall { .. } => None,
            Block::Unknown(kind) => Some(format!("[{kind}]")),
        })
        .collect::<Vec<_>>()
        .join("\n")
}

/// The argument of a call that names what it acts on.
fn detail(arguments: &helyx_client_core::json::Json) -> String {
    const KEYS: [&str; 8] = [
        "command",
        "file_path",
        "path",
        "pattern",
        "url",
        "query",
        "description",
        "prompt",
    ];
    let value = KEYS
        .iter()
        .find_map(|key| arguments.get(key).and_then(|value| value.as_str()));
    let line = value.unwrap_or_default().lines().next().unwrap_or_default();
    head(line, MAX_NAME_BYTES).0.to_owned()
}

/// The centered measure of the transcript.
fn lane(child: impl IntoElement) -> Div {
    div()
        .w_full()
        .flex()
        .justify_center()
        .px_6()
        .py(px(6.))
        .child(div().w_full().max_w(px(TRANSCRIPT_MAX_W)).child(child))
}

/// Prose with its inline code as quiet pills.
fn prose(spans: &[Span], size: f32, color: u32, t: &Palette) -> Div {
    let mut text = String::new();
    let mut highlights = vec![];
    for span in spans {
        match span {
            Span::Text(part) => text.push_str(part),
            Span::Code(code) => {
                let start = text.len();
                text.push_str(code);
                highlights.push((
                    start..text.len(),
                    HighlightStyle {
                        color: Some(rgb(t.text_primary).into()),
                        background_color: Some(rgb(t.bg_hover).into()),
                        ..HighlightStyle::default()
                    },
                ));
            }
        }
    }
    div()
        .text_size(px(size))
        .line_height(px(size * 1.55))
        .text_color(rgb(color))
        .child(StyledText::new(text).with_highlights(highlights))
}

fn markdown_view(item: usize, blocks: &[markdown::Block], t: &'static Palette) -> Div {
    let mut body = div().flex().flex_col().gap_2();
    for (at, block) in blocks.iter().enumerate() {
        body = body.child(match block {
            markdown::Block::Heading(level, spans) => {
                let size = match level {
                    1 => 20.,
                    2 => 17.,
                    _ => 15.,
                };
                prose(spans, size, t.text_primary, t)
                    .font_weight(FontWeight::SEMIBOLD)
                    .pt_1()
            }
            markdown::Block::Paragraph(spans) => prose(spans, 14., t.text_primary, t),
            markdown::Block::Item(marker, spans) => div()
                .flex()
                .gap_2()
                .child(
                    div()
                        .w(px(18.))
                        .flex_shrink_0()
                        .text_size(px(14.))
                        .line_height(px(14. * 1.55))
                        .text_color(rgb(t.text_muted))
                        .child(marker.clone()),
                )
                .child(prose(spans, 14., t.text_primary, t).flex_1()),
            markdown::Block::Code { language, text } => code_block(item, at, language, text, t),
        });
    }
    body
}

/// A fenced code block: a header with its language and Copy, then plain
/// monospace lines.
fn code_block(item: usize, at: usize, language: &str, text: &str, t: &'static Palette) -> Div {
    let copied = text.to_owned();
    let label = if language.is_empty() {
        "code"
    } else {
        language
    };
    div()
        .flex()
        .flex_col()
        .rounded(px(RADIUS_CARD))
        .border_1()
        .border_color(rgb(t.border_subtle))
        .bg(rgb(t.bg_sidebar))
        .overflow_hidden()
        .child(
            div()
                .flex()
                .items_center()
                .justify_between()
                .px_3()
                .py_1()
                .border_b_1()
                .border_color(rgb(t.border_subtle))
                .child(muted(label.to_owned(), 11., t).font_family(MONO_FONT))
                .child(
                    div()
                        .id(SharedString::from(format!("copy-{item}-{at}")))
                        .px_1()
                        .rounded(px(4.))
                        .cursor_pointer()
                        .text_size(px(11.))
                        .text_color(rgb(t.text_secondary))
                        .hover(move |s| s.bg(rgb(t.bg_hover)))
                        .child("Copy")
                        .on_click(move |_, _, cx| {
                            cx.write_to_clipboard(ClipboardItem::new_string(copied.clone()));
                        }),
                ),
        )
        .child(
            div()
                .p_3()
                .font_family(MONO_FONT)
                .text_size(px(12.))
                .line_height(px(18.))
                .text_color(rgb(t.text_primary))
                .child(text.to_owned()),
        )
}

/// One item of the list.
fn item_view(
    item: &Item,
    ix: usize,
    t: &'static Palette,
    expanded: &Expanded,
    view: &WeakEntity<Desktop>,
) -> AnyElement {
    match item {
        Item::User(text) => lane(
            div()
                .px_4()
                .py_3()
                .bg(rgb(t.bg_elevated))
                .border_1()
                .border_color(rgb(t.border_subtle))
                .rounded(px(10.))
                .text_size(px(14.))
                .line_height(px(14. * 1.55))
                .text_color(rgb(t.text_primary))
                .child(text.clone()),
        )
        .pt_4()
        .into_any_element(),
        Item::Assistant {
            thinking, blocks, ..
        } => lane(
            div()
                .flex()
                .flex_col()
                .gap_2()
                .when(!thinking.trim().is_empty(), |d| {
                    d.child(
                        div()
                            .italic()
                            .text_size(px(13.))
                            .line_height(px(20.))
                            .text_color(rgb(t.text_muted))
                            .child(thinking.clone()),
                    )
                })
                .child(markdown_view(ix, blocks, t)),
        )
        .into_any_element(),
        Item::Tools {
            first,
            calls,
            group,
        } => lane(tools_view(ix, *first, calls, group, t, expanded, view)).into_any_element(),
        Item::Block { block, note } => lane(ui_block(block, *note, t)).into_any_element(),
        Item::Orphan(text) => lane(muted(text.clone(), 12., t)).into_any_element(),
        Item::Notice(text) => lane(
            div()
                .text_size(px(13.))
                .text_color(rgb(t.status_error))
                .child(format!("✕ {text}")),
        )
        .into_any_element(),
    }
}

fn state_glyph(state: ToolState, t: &Palette) -> Div {
    let (glyph, color) = match state {
        ToolState::Running => ("◌", t.status_working),
        ToolState::Ok => ("✓", t.status_success),
        ToolState::Failed => ("✕", t.status_error),
    };
    div()
        .w(px(14.))
        .flex_shrink_0()
        .text_size(px(12.))
        .text_color(rgb(color))
        .child(glyph)
}

/// A group of tool calls: its summary, and its calls once expanded.
fn tools_view(
    ix: usize,
    first: usize,
    calls: &[ToolCall],
    group: &ToolGroup,
    t: &'static Palette,
    expanded: &Expanded,
    view: &WeakEntity<Desktop>,
) -> Div {
    let open = expanded.is_expanded(first);
    let view = view.clone();
    let summary = div()
        .id(SharedString::from(format!("tools-{first}")))
        .flex()
        .items_center()
        .gap_2()
        .px_2()
        .py_1()
        .rounded(px(6.))
        .cursor_pointer()
        .hover(move |s| s.bg(rgb(t.bg_hover)))
        .child(state_glyph(group.state(), t))
        .child(
            div()
                .text_size(px(12.))
                .text_color(rgb(t.text_secondary))
                .child(group.summary()),
        )
        .child(muted(if open { "⌄" } else { "›" }, 12., t))
        .on_click(move |_, _, cx| {
            let _ = view.update(cx, |this, cx| {
                this.expanded.toggle(first);
                // The row changes its height.
                this.transcript.splice(ix..ix + 1, 1);
                cx.notify();
            });
        });
    div()
        .flex()
        .flex_col()
        .gap_1()
        .child(summary)
        .when(open, |d| {
            d.child(
                div()
                    .ml(px(15.))
                    .pl_3()
                    .border_l_1()
                    .border_color(rgb(t.border_subtle))
                    .flex()
                    .flex_col()
                    .gap_2()
                    .children(calls.iter().map(|call| call_view(call, t))),
            )
        })
}

fn call_view(call: &ToolCall, t: &Palette) -> Div {
    let output: String = (call.output.lines().take(RESULT_LINES))
        .collect::<Vec<_>>()
        .join("\n");
    let output = head(&output, RESULT_BYTES).0.to_owned();
    div()
        .flex()
        .flex_col()
        .gap_1()
        .child(
            div()
                .flex()
                .items_center()
                .gap_2()
                .child(state_glyph(call.state, t))
                .child(
                    div()
                        .flex_shrink_0()
                        .font_family(MONO_FONT)
                        .text_size(px(12.))
                        .text_color(rgb(t.text_primary))
                        .child(call.name.clone()),
                )
                .child(
                    div()
                        .min_w(px(0.))
                        .truncate()
                        .font_family(MONO_FONT)
                        .text_size(px(12.))
                        .text_color(rgb(t.text_muted))
                        .child(call.detail.clone()),
                ),
        )
        .when(!output.is_empty(), |d| {
            d.child(
                div()
                    .ml(px(22.))
                    .p_2()
                    .rounded(px(6.))
                    .bg(rgb(t.bg_sidebar))
                    .font_family(MONO_FONT)
                    .text_size(px(11.))
                    .line_height(px(16.))
                    .text_color(rgb(t.text_secondary))
                    .child(output),
            )
        })
}

impl Desktop {
    /// The items of the followed session.
    fn items(&self) -> Vec<Item> {
        let shared = self.shared();
        shared
            .followed
            .as_deref()
            .and_then(|session| shared.client.state(session))
            .map_or_else(Vec::new, items)
    }

    /// The transcript, the find bar, and the ask or the composer.
    pub(super) fn thread_view(
        &mut self,
        snapshot: &Snapshot,
        _window: &mut Window,
        cx: &mut Context<Self>,
    ) -> Div {
        let t = self.t;
        let query = (self.find.as_ref())
            .map(|find| find.text().to_lowercase())
            .unwrap_or_default();
        let mut shown = self.items();
        if !query.is_empty() {
            shown.retain(|item| item.text().to_lowercase().contains(&query));
        }
        // The count of the list and the rows that it draws are one snapshot;
        // a last row that grew is measured again.
        let sig = (
            shown.len(),
            shown.last().map_or(0, Item::size),
            query.clone(),
        );
        if sig.0 != self.transcript_sig.0 || sig.2 != self.transcript_sig.2 {
            self.transcript.reset(sig.0);
        } else if sig.1 != self.transcript_sig.1 && sig.0 > 0 {
            self.transcript.splice(sig.0 - 1..sig.0, 1);
        }
        self.transcript_sig = sig;
        let matches = shown.len();
        let expanded = self.expanded.clone();
        let view = cx.entity().downgrade();
        let transcript = list(self.transcript.clone(), move |ix, _, _| {
            item_view(&shown[ix], ix, t, &expanded, &view)
        })
        .flex_1()
        .w_full();
        let bottom = match &self.input.ask {
            Some(panel) => self.ask_card(panel, cx),
            None => self
                .composer_view(snapshot.running, false, cx)
                .into_any_element(),
        };
        div()
            .flex_1()
            .min_h(px(0.))
            .flex()
            .flex_col()
            .when(self.find.is_some(), |d| {
                d.child(self.find_bar(&query, matches, cx))
            })
            .child(transcript)
            .child(
                div()
                    .w_full()
                    .flex()
                    .justify_center()
                    .px_6()
                    .pt_2()
                    .pb_4()
                    .child(
                        div()
                            .w_full()
                            .max_w(px(TRANSCRIPT_MAX_W))
                            .flex()
                            .flex_col()
                            .gap_2()
                            .children(self.notice_view(snapshot, cx))
                            .child(bottom),
                    ),
            )
    }

    /// The find bar of the transcript (Cmd+F).
    fn find_bar(&self, query: &str, matches: usize, cx: &mut Context<Self>) -> Div {
        let t = self.t;
        let text = match (self.find_focused, self.find.as_ref()) {
            (true, Some(find)) => find.display(),
            (false, Some(find)) => find.text().to_owned(),
            (_, None) => String::new(),
        };
        let count = match query.is_empty() {
            true => String::new(),
            false if matches == 1 => "1 match".to_owned(),
            false => format!("{matches} matches"),
        };
        div().w_full().flex().justify_center().px_6().pt_2().child(
            div()
                .id("find")
                .w_full()
                .max_w(px(TRANSCRIPT_MAX_W))
                .h(px(30.))
                .px_2()
                .flex()
                .items_center()
                .gap_2()
                .rounded(px(6.))
                .border_1()
                .border_color(rgb(if self.find_focused {
                    t.border_focus
                } else {
                    t.border_strong
                }))
                .bg(rgb(t.bg_elevated))
                .cursor_text()
                .child(muted("⌕", 13., t))
                .child(
                    div()
                        .flex_1()
                        .text_size(px(13.))
                        .child(match text.is_empty() {
                            true => muted("Find in thread", 13., t),
                            false => div().child(text),
                        }),
                )
                .child(muted(count, 11., t))
                .child(
                    div()
                        .id("find-close")
                        .px_1()
                        .cursor_pointer()
                        .text_color(rgb(t.text_muted))
                        .child("×")
                        .on_click(cx.listener(|this, _, _, cx| {
                            cx.stop_propagation();
                            this.find = None;
                            this.find_focused = false;
                            cx.notify();
                        })),
                )
                .on_click(cx.listener(|this, _, _, cx| {
                    this.find_focused = true;
                    cx.notify();
                })),
        )
    }

    /// The line of a refused send, or of the last failed request, which the
    /// user closes.
    pub(super) fn notice_view(
        &self,
        snapshot: &Snapshot,
        cx: &mut Context<Self>,
    ) -> Option<AnyElement> {
        let t = self.t;
        let (text, request) = match (&self.input.notice, self.failed_request(&snapshot.requests)) {
            (Some(notice), _) => (notice.clone(), None),
            (None, Some(line)) => {
                let text = match &line.state {
                    helyx_desktop::net::RequestState::Error { text, .. } => text.clone(),
                    _ => String::new(),
                };
                (format!("{} failed: {text}", line.op), Some(line.id.clone()))
            }
            (None, None) => return None,
        };
        Some(
            div()
                .flex()
                .items_center()
                .gap_2()
                .px_3()
                .py_2()
                .rounded(px(8.))
                .bg(rgb(t.bg_elevated))
                .border_1()
                .border_color(rgb(t.status_error))
                .child(
                    div()
                        .flex_1()
                        .text_size(px(12.))
                        .text_color(rgb(t.status_error))
                        .child(text),
                )
                .child(
                    div()
                        .id("notice-close")
                        .px_1()
                        .cursor_pointer()
                        .text_color(rgb(t.text_muted))
                        .child("×")
                        .on_click(cx.listener(move |this, _, _, cx| {
                            match &request {
                                Some(id) => this.dismissed_request = Some(id.clone()),
                                None => this.input.notice = None,
                            }
                            cx.notify();
                        })),
                )
                .into_any_element(),
        )
    }

    /// Whether the composer takes the keys now.
    fn composer_focused(&self) -> bool {
        self.input.focus == Focus::Composer
            && !self.find_focused
            && !self.overlay.is_open()
            && (self.drawer.as_ref()).is_none_or(|drawer| drawer.focus().is_none())
    }

    /// The floating composer: the editor, the controls of the thread, the
    /// usage, and Send or Stop. `welcome` is the composer of a new thread.
    pub(super) fn composer_view(
        &self,
        running: bool,
        welcome: bool,
        cx: &mut Context<Self>,
    ) -> Stateful<Div> {
        let t = self.t;
        let focused = self.composer_focused();
        let empty = self.input.composer.text.is_empty();
        let editor = match (empty, focused) {
            (true, _) => {
                let placeholder = match welcome {
                    true => "Describe the task for the new thread…",
                    false if running => "Steer the running turn…",
                    false => "Ask Helyx to build, fix, or explain…",
                };
                div()
                    .flex()
                    .when(focused, |d| {
                        d.child(div().text_color(rgb(t.border_focus)).child("▏"))
                    })
                    .child(div().text_color(rgb(t.text_muted)).child(placeholder))
            }
            (false, true) => {
                let (text, cut) = self.input.composer.text.window(COMPOSER_LINES);
                div()
                    .when(cut, |d| {
                        d.child(div().text_color(rgb(t.text_muted)).child("…"))
                    })
                    .child(text)
            }
            (false, false) => {
                let (text, cut) = self.input.composer.text.window(COMPOSER_LINES);
                let text = text.replace(helyx_desktop::composer::CARET, "");
                div()
                    .when(cut, |d| {
                        d.child(div().text_color(rgb(t.text_muted)).child("…"))
                    })
                    .child(text)
            }
        };
        let controls: Vec<AnyElement> = match welcome {
            true => vec![],
            false => (self.coding.composer().into_iter())
                .map(|control| {
                    let id = control.id;
                    let choice = (control.selected)
                        .and_then(|at| control.choices.get(at))
                        .map_or("—", String::as_str);
                    let (label, on) = match id {
                        MODEL => (choice.to_owned(), false),
                        PERMISSION => (choice.to_owned(), false),
                        INTERACTION => ("Plan".to_owned(), choice == "Plan"),
                        _ => (format!("{}: {choice}", control.label), false),
                    };
                    pill(SharedString::from(format!("control-{id}")), label, t)
                        .when(id == MODEL, |d| d.font_family(MONO_FONT))
                        .when(on, |d| {
                            d.border_color(rgb(t.accent)).text_color(rgb(t.accent))
                        })
                        .on_click(cx.listener(move |this, _, _, cx| {
                            this.choose(id);
                            cx.notify();
                        }))
                        .into_any_element()
                })
                .collect(),
        };
        let action = match (running && empty, welcome) {
            (true, false) => button("composer-stop", "Stop", Tone::Danger, t).on_click(
                cx.listener(|this, _, _, cx| {
                    this.interrupt();
                    cx.notify();
                }),
            ),
            (_, welcome) => {
                let label = match (welcome, running) {
                    (true, _) => "Start",
                    (false, true) => "Steer",
                    (false, false) => "Send",
                };
                button("composer-send", label, Tone::Primary, t).on_click(cx.listener(
                    |this, _, _, cx| {
                        this.submit();
                        cx.notify();
                    },
                ))
            }
        };
        div()
            .id("composer")
            .w_full()
            .flex()
            .flex_col()
            .gap_2()
            .p_3()
            .bg(rgb(t.bg_elevated))
            .border_1()
            .border_color(rgb(if focused {
                t.border_focus
            } else {
                t.border_strong
            }))
            .rounded(px(RADIUS_MODAL))
            .shadow_md()
            .child(
                div()
                    .id("composer-text")
                    .min_h(px(44.))
                    .max_h(px(22. * (COMPOSER_LINES as f32 + 1.)))
                    .overflow_hidden()
                    .text_size(px(14.))
                    .line_height(px(22.))
                    .text_color(rgb(t.text_primary))
                    .cursor_text()
                    .child(editor)
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.input.focus = Focus::Composer;
                        this.find_focused = false;
                        if let Some(drawer) = this.drawer.as_mut() {
                            drawer.set_focus(None::<Field>);
                        }
                        cx.notify();
                    })),
            )
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .children(controls)
                    .child(div().flex_1())
                    .when(!welcome, |d| d.children(self.usage_view()))
                    .when(welcome, |d| d.child(kbd("↩ start · ⇧↩ new line", t)))
                    .child(action),
            )
    }

    /// The usage of the followed session: tokens, cost, and the context
    /// percent, as one quiet tabular readout.
    fn usage_view(&self) -> Option<Div> {
        use helyx_client_core::usage::{Level, context_percent, cost_text, level, tokens_text};
        let t = self.t;
        let (usage, context, model) = {
            let shared = self.shared();
            let state =
                (shared.followed.as_deref()).and_then(|session| shared.client.state(session))?;
            (
                state.usage.clone(),
                state.context.clone(),
                state.model.clone(),
            )
        };
        let prompt = usage
            .input
            .saturating_add(usage.cache_read)
            .saturating_add(usage.cache_write);
        let mut parts: Vec<(String, u32)> = vec![];
        if let Some(context) = context.as_ref()
            && let Some(percent) = context_percent(context, &model)
        {
            // The display caps the percent; the level follows the exact one.
            let text = if percent > 999 {
                ">999% context".to_owned()
            } else {
                format!("{percent}% context")
            };
            let color = match level(percent) {
                Level::Normal => t.text_muted,
                Level::Warn => t.status_waiting,
                Level::Bad => t.status_error,
            };
            parts.push((text, color));
        }
        if prompt.saturating_add(usage.output) > 0 {
            parts.push((
                format!(
                    "{} tokens",
                    tokens_text(prompt.saturating_add(usage.output))
                ),
                t.text_muted,
            ));
        }
        if let Some(cost) = cost_text(&usage) {
            parts.push((cost, t.text_muted));
        }
        (!parts.is_empty()).then(|| {
            div()
                .flex()
                .gap_2()
                .font_family(MONO_FONT)
                .text_size(px(11.))
                .children(
                    (parts.into_iter())
                        .map(|(text, color)| div().text_color(rgb(color)).child(text)),
                )
        })
    }

    /// The open ask, in the place of the composer: an elevated card with a
    /// form and its options, or an approval with Allow and Deny.
    fn ask_card(&self, panel: &Panel, cx: &mut Context<Self>) -> AnyElement {
        let t = self.t;
        let (label, body, hint) = match &panel.kind {
            Kind::Form(form) => {
                let last = form.current + 1 >= form.questions.len();
                let hint = match last {
                    true => "↩ send · ↑↓ move · space marks",
                    false => "↩ next question · ↑↓ move · space marks",
                };
                ("Question", self.form(panel, form, cx), hint)
            }
            Kind::Approval(approval) => (
                "Needs your approval",
                self.approval(panel, approval, cx),
                "↩ Allow · Esc Deny",
            ),
        };
        div()
            .flex()
            .flex_col()
            .gap_3()
            .p_4()
            .bg(rgb(t.bg_elevated))
            .border_1()
            .border_color(rgb(t.status_waiting))
            .rounded(px(RADIUS_MODAL))
            .shadow_md()
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(dot(t.status_waiting))
                    .child(
                        div()
                            .text_size(px(11.))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(rgb(t.status_waiting))
                            .child(label),
                    )
                    .child(div().flex_1())
                    .child(kbd(hint, t)),
            )
            .child(
                div()
                    .text_size(px(14.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(
                        head(&panel.block.text, MAX_TITLE_BYTES)
                            .0
                            .replace(['\n', '\r'], " "),
                    ),
            )
            // A form of four questions can be taller than the window: the
            // body scrolls, and the window keeps a row for the transcript.
            .child(
                div()
                    .id("ask-body")
                    .flex()
                    .flex_col()
                    .gap_2()
                    .max_h(px(ASK_HEIGHT))
                    .overflow_y_scroll()
                    .child(body),
            )
            .when_some(panel.error().map(str::to_owned), |d, error| {
                d.child(
                    div()
                        .text_size(px(12.))
                        .text_color(rgb(t.status_error))
                        .child(error),
                )
            })
            .into_any_element()
    }

    fn form(&self, panel: &Panel, form: &FormState, cx: &mut Context<Self>) -> Div {
        let t = self.t;
        let current = form.current;
        let questions: Vec<AnyElement> = (form.questions.iter().enumerate())
            .map(|(at, question)| {
                // The marks belong to the current question only.
                let marks = panel.marked(at);
                let options = (question.options.iter().enumerate()).map(|(option, choice)| {
                    // A single pick has no mark: it is the option under the
                    // cursor at Enter.
                    let mark = match (question.multi_select, marks.get(option) == Some(&true)) {
                        (true, true) => "☑",
                        (true, false) => "☐",
                        (false, _) => "○",
                    };
                    let cursor = at == current && form.option == option;
                    div()
                        .id(SharedString::from(format!("ask-{at}-{option}")))
                        .flex()
                        .items_center()
                        .gap_2()
                        .px_2()
                        .py_1()
                        .rounded(px(6.))
                        .border_1()
                        .border_color(rgb(if cursor {
                            t.border_focus
                        } else {
                            t.border_subtle
                        }))
                        .when(cursor, |d| d.bg(rgb(t.bg_selected)))
                        .cursor_pointer()
                        .hover(move |s| s.bg(rgb(t.bg_hover)))
                        .child(div().text_color(rgb(t.text_muted)).child(mark))
                        .child(
                            div()
                                .text_size(px(13.))
                                .font_weight(FontWeight::MEDIUM)
                                .child(choice.label.clone()),
                        )
                        .child(muted(choice.description.clone(), 12., t))
                        .on_click(cx.listener(move |this, _, _, cx| {
                            if let Some(panel) = this.input.ask.as_mut()
                                && let Outcome::Answer(answer) = panel.choose(at, option)
                            {
                                this.answer(answer, cx);
                            }
                            cx.notify();
                        }))
                });
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .when(at != current, |d| d.opacity(0.6))
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap_2()
                            .child(
                                div()
                                    .px_1()
                                    .rounded(px(4.))
                                    .bg(rgb(t.bg_hover))
                                    .text_size(px(11.))
                                    .font_weight(FontWeight::MEDIUM)
                                    .child(question.header.clone()),
                            )
                            .child(div().text_size(px(13.)).child(question.question.clone())),
                    )
                    .children(options)
                    .when(at == current, |d| {
                        // The Other line is a cursor position after the
                        // options, as in the TUI.
                        let on_other = form.option == question.options.len();
                        d.child(
                            div()
                                .flex()
                                .gap_2()
                                .px_2()
                                .py_1()
                                .rounded(px(6.))
                                .border_1()
                                .border_color(rgb(if on_other {
                                    t.border_focus
                                } else {
                                    t.border_subtle
                                }))
                                .child(muted("Other", 12., t))
                                .child(div().font_family(MONO_FONT).text_size(px(12.)).child(
                                    panel.other().map_or(String::new(), |text| text.display()),
                                )),
                        )
                    })
                    .into_any_element()
            })
            .collect();
        div().flex().flex_col().gap_3().children(questions)
    }

    fn approval(&self, panel: &Panel, approval: &Approval, cx: &mut Context<Self>) -> Div {
        let t = self.t;
        let answer = |allow: bool| {
            let answer = panel.approval(allow);
            move |this: &mut Desktop,
                  _: &gpui::ClickEvent,
                  _: &mut Window,
                  cx: &mut Context<Desktop>| {
                this.answer(answer.clone(), cx);
            }
        };
        approval_body(&panel.block.text, approval, t, false).child(
            div()
                .flex()
                .justify_end()
                .gap_2()
                .child(
                    button("deny", "Deny", Tone::Secondary, t).on_click(cx.listener(answer(false))),
                )
                .child(
                    button("allow", "Allow", Tone::Primary, t).on_click(cx.listener(answer(true))),
                ),
        )
    }
}

/// A UI block: a `form`, an `approval`, and a `diff` natively, any other
/// kind, and a known kind whose fields the app cannot read, as its fallback
/// text; a mark when it was cut. `note` is the line of an ask: whether this
/// window answers it now, later, or not at all, since an ask that it cannot
/// read stays open for another client (ADR 0011 §4).
fn ui_block(block: &UiBlock, note: Option<&'static str>, t: &Palette) -> Div {
    // The text of an ask has no size check in the client: the bound of a
    // block holds when it is drawn.
    let (text, more) = head(&block.text, MAX_BYTES);
    let body = match &block.view {
        View::Form(form) => form_body(form, t),
        View::Approval(approval) => approval_body(&block.text, approval, t, true),
        View::Diff(diff) => diff::body(diff, &block.text, t),
        // This window has no web view: an `html` block shows its text.
        View::Html(_) | View::Text => div().text_size(px(13.)).child(text.to_owned()),
    };
    let cut = block.cut || (matches!(block.view, View::Html(_) | View::Text) && more);
    div()
        .p_3()
        .flex()
        .flex_col()
        .gap_2()
        .bg(rgb(t.bg_elevated))
        .border_1()
        .border_color(rgb(t.border_subtle))
        .rounded(px(RADIUS_CARD))
        .text_color(rgb(t.text_primary))
        .child(body)
        .when(cut, |d| d.child(muted("[cut]", 11., t)))
        .when_some(note, |d, note| d.child(muted(note, 11., t)))
}

fn form_body(form: &Form, t: &Palette) -> Div {
    div()
        .flex()
        .flex_col()
        .gap_2()
        .children(form.questions.iter().map(|q| {
            let mark = if q.multi_select { "☐" } else { "○" };
            div()
                .flex()
                .flex_col()
                .gap_1()
                .child(
                    div()
                        .flex()
                        .gap_2()
                        .child(
                            div()
                                .px_1()
                                .rounded(px(4.))
                                .bg(rgb(t.bg_hover))
                                .text_size(px(11.))
                                .font_weight(FontWeight::MEDIUM)
                                .child(q.header.clone()),
                        )
                        .child(div().text_size(px(13.)).child(q.question.clone())),
                )
                .children(q.options.iter().map(move |option| {
                    div()
                        .flex()
                        .gap_2()
                        .text_size(px(13.))
                        .child(format!("{mark} {}", option.label))
                        .child(muted(option.description.clone(), 12., t))
                }))
        }))
}

/// An approval within the bounds of the TUI picker: the title on one line
/// of at most 1,024 bytes, the tool and the provider at most 256 bytes
/// each, the arguments at most 16,384 bytes. The ask card has its title
/// already, so `title` is false there.
fn approval_body(text: &str, approval: &Approval, t: &Palette, title: bool) -> Div {
    let line = head(text, MAX_TITLE_BYTES).0.replace(['\n', '\r'], " ");
    let (arguments, more) = head(&approval.arguments, MAX_ARGUMENTS_BYTES);
    let of = approval
        .provider
        .as_ref()
        .map_or(String::new(), |provider| {
            format!(" · {}", head(provider, MAX_NAME_BYTES).0)
        });
    div()
        .flex()
        .flex_col()
        .gap_2()
        .when(title, |d| {
            d.child(
                div()
                    .text_size(px(13.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .child(line),
            )
        })
        .child(
            div()
                .font_family(MONO_FONT)
                .text_size(px(12.))
                .text_color(rgb(t.text_secondary))
                .child(format!("{}{of}", head(&approval.tool, MAX_NAME_BYTES).0)),
        )
        .child(
            div()
                .p_2()
                .rounded(px(6.))
                .bg(rgb(t.bg_sidebar))
                .border_1()
                .border_color(rgb(t.border_subtle))
                .font_family(MONO_FONT)
                .text_size(px(12.))
                .child(arguments.to_owned()),
        )
        .when(more, |d| d.child(muted("… more arguments", 11., t)))
}
