//! The drawing of the right-side Diff & Git drawer (#982). The state is
//! `diff_drawer::DiffDrawer`; this file draws it and turns each click into
//! a call on it: the scope, a file to expand, a line to comment on, a chip
//! to remove, and Attach, Commit, and Push.

use gpui::{Context, Div, FontWeight, SharedString, Stateful, div, prelude::*, rgb};
use helyx_client_core::operation::DiffScope;
use helyx_desktop::diff_drawer::{Busy, DiffDrawer, Field, RowKind};

use super::{DIM, Desktop, FAILED, OK, UNKNOWN};

/// The width of the drawer, in pixels.
const WIDTH: f32 = 420.;

impl Desktop {
    pub(super) fn drawer_view(&self, drawer: &DiffDrawer, cx: &mut Context<Self>) -> Div {
        let mut files = div().flex().flex_col();
        for shown in drawer.shown() {
            let diff = &drawer.files()[shown.file];
            let file = shown.file;
            let counts = match (diff.file.added, diff.file.removed) {
                (Some(added), Some(removed)) => format!("+{added} −{removed}"),
                _ => String::new(),
            };
            files = files.child(
                button(
                    format!("file-{file}"),
                    &format!("{} {}  {counts}", diff.file.status, diff.file.path),
                )
                .font_weight(FontWeight::BOLD)
                .on_click(cx.listener(move |this, _, _, cx| {
                    if let Some(drawer) = this.drawer.as_mut() {
                        drawer.toggle(file);
                    }
                    cx.notify();
                })),
            );
            for row in shown.rows {
                let line = &diff.rows[row];
                let color = match line.kind {
                    RowKind::Hunk | RowKind::Context => DIM,
                    RowKind::Added => OK,
                    RowKind::Removed => FAILED,
                };
                let sign = match line.kind {
                    RowKind::Added => "+",
                    RowKind::Removed => "-",
                    RowKind::Context => " ",
                    RowKind::Hunk => "",
                };
                files = files.child(
                    div()
                        .id(SharedString::from(format!("row-{file}-{row}")))
                        .font_family("Menlo")
                        .text_color(rgb(color))
                        .cursor_pointer()
                        .child(format!("{sign}{}", line.text))
                        .on_click(cx.listener(move |this, _, _, cx| {
                            if let Some(drawer) = this.drawer.as_mut() {
                                drawer.comment(file, row);
                            }
                            cx.notify();
                        })),
                );
                if let Some((f, r, text)) = drawer.draft()
                    && (f, r) == (file, row)
                {
                    files = files.child(field("comment", text, true));
                }
            }
        }

        // Collected now: each chip holds a listener of `cx`.
        let chips: Vec<_> = (drawer.chips().iter().enumerate())
            .map(|(index, chip)| {
                let at = match chip.line {
                    Some(line) => format!("{}:{line} ✕", chip.path),
                    None => format!("{} ✕", chip.path),
                };
                button(format!("chip-{index}"), &at).on_click(cx.listener(move |this, _, _, cx| {
                    if let Some(drawer) = this.drawer.as_mut() {
                        drawer.remove_chip(index);
                    }
                    cx.notify();
                }))
            })
            .collect();

        let busy = match drawer.busy() {
            Some(Busy::Loading) => Some("loading"),
            Some(Busy::Committing) => Some("committing"),
            Some(Busy::Pushing) => Some("pushing"),
            None => None,
        };
        let status = busy.or(drawer.line()).unwrap_or_default().to_owned();
        let search = drawer.focus() == Some(Field::Search) || !drawer.search().is_empty();

        div()
            .flex()
            .flex_col()
            .w(gpui::px(WIDTH))
            .border_l_1()
            .border_color(rgb(0x3a3a3a))
            .child(
                div()
                    .flex()
                    .gap_2()
                    .p_2()
                    .child(div().font_weight(FontWeight::BOLD).child("Diff & Git"))
                    .child(
                        scope("uncommitted", drawer.scope() == DiffScope::Uncommitted).on_click(
                            cx.listener(|this, _, _, cx| {
                                this.drawer_scope(DiffScope::Uncommitted, cx)
                            }),
                        ),
                    )
                    .child(
                        scope("branch", drawer.scope() == DiffScope::Branch).on_click(
                            cx.listener(|this, _, _, cx| this.drawer_scope(DiffScope::Branch, cx)),
                        ),
                    ),
            )
            .child(div().px_2().text_color(rgb(UNKNOWN)).child(status))
            .when(search, |d| {
                d.child(field(
                    "search",
                    drawer.search(),
                    drawer.focus() == Some(Field::Search),
                ))
            })
            .when(drawer.truncated(), |d| {
                d.child(div().px_2().text_color(rgb(DIM)).child("the diff is cut"))
            })
            .child(
                div()
                    .id("drawer-files")
                    .flex_1()
                    .p_2()
                    .overflow_y_scroll()
                    .child(files),
            )
            .when(!drawer.chips().is_empty(), |d| {
                d.child(
                    div()
                        .flex()
                        .flex_wrap()
                        .gap_1()
                        .p_2()
                        .children(chips)
                        .child(button("attach".into(), "attach to composer").on_click(
                            cx.listener(|this, _, _, cx| {
                                if let Some(drawer) = this.drawer.as_mut() {
                                    let intent = drawer.attach();
                                    this.drawer_intent(intent);
                                }
                                cx.notify();
                            }),
                        )),
                )
            })
            .child(
                div()
                    .id("commit-message")
                    .p_2()
                    .child(field(
                        "message",
                        drawer.message(),
                        drawer.focus() == Some(Field::Message),
                    ))
                    .on_click(cx.listener(|this, _, _, cx| {
                        if let Some(drawer) = this.drawer.as_mut() {
                            drawer.set_focus(Some(Field::Message));
                        }
                        cx.notify();
                    })),
            )
            .child(
                div()
                    .flex()
                    .gap_2()
                    .p_2()
                    .child(button("commit".into(), "commit").on_click(cx.listener(
                        |this, _, _, cx| {
                            if let Some(drawer) = this.drawer.as_mut() {
                                let intent = drawer.commit();
                                this.drawer_intent(intent);
                            }
                            cx.notify();
                        },
                    )))
                    .child(button("push".into(), "push").on_click(cx.listener(
                        |this, _, _, cx| {
                            if let Some(drawer) = this.drawer.as_mut() {
                                let intent = drawer.push();
                                this.drawer_intent(intent);
                            }
                            cx.notify();
                        },
                    ))),
            )
    }
}

fn button(id: String, label: &str) -> Stateful<Div> {
    div()
        .id(SharedString::from(id))
        .px_2()
        .py_1()
        .rounded_md()
        .bg(rgb(0x2f3a4a))
        .cursor_pointer()
        .child(label.to_owned())
}

fn scope(name: &'static str, chosen: bool) -> Stateful<Div> {
    let color = if chosen { 0xffffff } else { DIM };
    button(format!("scope-{name}"), name).text_color(rgb(color))
}

/// A one-line field of the drawer; the focused one shows a caret.
fn field(label: &str, text: &str, focused: bool) -> Div {
    let caret = if focused { "▏" } else { "" };
    div()
        .p_1()
        .bg(rgb(0x26262e))
        .font_family("Menlo")
        .text_color(rgb(if focused { 0xffffff } else { DIM }))
        .child(format!("{label}: {text}{caret}"))
}
