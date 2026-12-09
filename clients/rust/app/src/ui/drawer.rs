//! The drawing of the right-side Diff & Git drawer (#982;
//! `docs/features/helyx-code-design.md`, "Right Slide-Over Drawer"). The state
//! is `diff_drawer::DiffDrawer`; this file draws it in 400px and turns each
//! click into a call on it: the scope, a refresh, a file to expand, a line to
//! comment on, a chip to remove, and Attach, Commit, and Push. Below the
//! overlay breakpoint the window floats it over the transcript.

use gpui::{Context, Div, FontWeight, MouseButton, SharedString, div, prelude::*, px, rgb};
use helyx_client_core::operation::DiffScope;
use helyx_desktop::diff_drawer::{Busy, DiffDrawer, Field, RowKind};
use helyx_desktop::theme::{DRAWER_W, MONO_FONT, Palette, RADIUS_ROW};

use super::Desktop;
use super::widgets::{Tone, badge, button, divider, icon_button, muted, segment, segmented};

impl Desktop {
    pub(super) fn drawer_view(
        &self,
        drawer: &DiffDrawer,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<Div> {
        let t = self.t;
        let mut files = div().flex().flex_col().gap_1();
        for shown in drawer.shown() {
            let diff = &drawer.files()[shown.file];
            let file = shown.file;
            let (letter, status_color) = match diff.file.status.as_str() {
                "added" => ("A", t.status_success),
                "untracked" => ("U", t.status_success),
                "deleted" => ("D", t.status_error),
                "modified" => ("M", t.status_waiting),
                _ => ("?", t.text_muted),
            };
            files = files.child(
                div()
                    .id(SharedString::from(format!("file-{file}")))
                    .h(px(28.))
                    .px_2()
                    .flex()
                    .items_center()
                    .gap_2()
                    .rounded(px(RADIUS_ROW))
                    .cursor_pointer()
                    .hover(move |s| s.bg(rgb(t.bg_hover)))
                    .child(muted(if diff.expanded { "⌄" } else { "›" }, 12., t).w(px(10.)))
                    .child(
                        div()
                            .w(px(14.))
                            .flex_shrink_0()
                            .font_family(MONO_FONT)
                            .text_size(px(12.))
                            .font_weight(FontWeight::SEMIBOLD)
                            .text_color(rgb(status_color))
                            .child(letter),
                    )
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.))
                            .truncate()
                            .font_family(MONO_FONT)
                            .text_size(px(12.))
                            .child(diff.file.path.clone()),
                    )
                    .when_some(diff.file.added, |d, added| {
                        d.child(
                            div()
                                .font_family(MONO_FONT)
                                .text_size(px(11.))
                                .text_color(rgb(t.status_success))
                                .child(format!("+{added}")),
                        )
                    })
                    .when_some(diff.file.removed, |d, removed| {
                        d.child(
                            div()
                                .font_family(MONO_FONT)
                                .text_size(px(11.))
                                .text_color(rgb(t.status_error))
                                .child(format!("−{removed}")),
                        )
                    })
                    .on_click(cx.listener(move |this, _, _, cx| {
                        if let Some(drawer) = this.drawer.as_mut() {
                            drawer.toggle(file);
                        }
                        cx.notify();
                    })),
            );
            let mut lines = div()
                .flex()
                .flex_col()
                .rounded(px(RADIUS_ROW))
                .border_1()
                .border_color(rgb(t.border_subtle))
                .overflow_hidden()
                .font_family(MONO_FONT)
                .text_size(px(11.))
                .line_height(px(17.));
            let mut any = false;
            for row in shown.rows {
                any = true;
                let line = &diff.rows[row];
                let (bg, color, sign) = match line.kind {
                    RowKind::Hunk => (t.bg_sidebar, t.text_muted, ""),
                    RowKind::Context => (t.bg_canvas, t.text_secondary, " "),
                    RowKind::Added => (t.diff_add_bg, t.text_primary, "+"),
                    RowKind::Removed => (t.diff_del_bg, t.text_primary, "-"),
                };
                let number = line
                    .new
                    .or(line.old)
                    .map_or(String::new(), |n| n.to_string());
                lines = lines.child(
                    div()
                        .id(SharedString::from(format!("row-{file}-{row}")))
                        .flex()
                        .bg(rgb(bg))
                        .cursor_pointer()
                        .hover(move |s| s.bg(rgb(t.bg_hover)))
                        .child(
                            div()
                                .w(px(40.))
                                .flex_shrink_0()
                                .pr_2()
                                .flex()
                                .justify_end()
                                .text_color(rgb(t.text_muted))
                                .child(number),
                        )
                        .child(
                            div()
                                .flex_1()
                                .min_w(px(0.))
                                .text_color(rgb(color))
                                .child(format!("{sign}{}", line.text)),
                        )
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
                    lines = lines.child(div().p_1().child(field("Comment", text, true, t)));
                }
            }
            if any {
                files = files.child(lines);
            }
        }

        // Collected now: each chip holds a listener of `cx`.
        let chips: Vec<_> = (drawer.chips().iter().enumerate())
            .map(|(index, chip)| {
                let at = match chip.line {
                    Some(line) => format!("{}:{line}  ×", chip.path),
                    None => format!("{}  ×", chip.path),
                };
                div()
                    .id(SharedString::from(format!("chip-{index}")))
                    .px_2()
                    .py(px(2.))
                    .rounded_full()
                    .bg(rgb(t.bg_hover))
                    .font_family(MONO_FONT)
                    .text_size(px(11.))
                    .cursor_pointer()
                    .child(at)
                    .on_click(cx.listener(move |this, _, _, cx| {
                        if let Some(drawer) = this.drawer.as_mut() {
                            drawer.remove_chip(index);
                        }
                        cx.notify();
                    }))
            })
            .collect();

        let busy = match drawer.busy() {
            Some(Busy::Loading) => Some("Loading…"),
            Some(Busy::Committing) => Some("Committing…"),
            Some(Busy::Pushing) => Some("Pushing…"),
            None => None,
        };
        let status = busy.or(drawer.line()).unwrap_or_default().to_owned();
        let search = drawer.focus() == Some(Field::Search) || !drawer.search().is_empty();
        let scope = drawer.scope();

        div()
            .id("drawer")
            .w(px(DRAWER_W))
            .h_full()
            .flex_shrink_0()
            .flex()
            .flex_col()
            .bg(rgb(t.bg_sidebar))
            .border_l_1()
            .border_color(rgb(t.border_subtle))
            .on_mouse_down(
                MouseButton::Left,
                cx.listener(|this, _, _, cx| {
                    // The drawer takes Cmd+F while the user works in it; the
                    // workspace below does not see this click.
                    cx.stop_propagation();
                    this.drawer_focused = true;
                }),
            )
            .child(
                div()
                    .h(px(40.))
                    .px_3()
                    .flex()
                    .flex_shrink_0()
                    .items_center()
                    .gap_2()
                    .child(
                        segmented(t)
                            .child(
                                segment(
                                    "scope-uncommitted",
                                    "Uncommitted",
                                    scope == DiffScope::Uncommitted,
                                    t,
                                )
                                .on_click(cx.listener(
                                    |this, _, _, cx| this.drawer_scope(DiffScope::Uncommitted, cx),
                                )),
                            )
                            .child(
                                segment("scope-branch", "Branch", scope == DiffScope::Branch, t)
                                    .on_click(cx.listener(|this, _, _, cx| {
                                        this.drawer_scope(DiffScope::Branch, cx)
                                    })),
                            ),
                    )
                    .child(badge(drawer.files().len().to_string(), t.text_secondary, t))
                    .child(div().flex_1())
                    .child(
                        icon_button("drawer-refresh", "↻", false, t).on_click(cx.listener(
                            |this, _, _, cx| {
                                if let Some(drawer) = this.drawer.as_mut() {
                                    let intent = drawer.refresh();
                                    this.drawer_intent(intent);
                                }
                                cx.notify();
                            },
                        )),
                    )
                    .child(
                        icon_button("drawer-close", "×", false, t).on_click(cx.listener(
                            |this, _, _, cx| {
                                this.drawer = None;
                                this.drawer_focused = false;
                                cx.notify();
                            },
                        )),
                    ),
            )
            .child(divider(t))
            .when(search, |d| {
                d.child(div().px_3().pt_2().child(field(
                    "Filter",
                    drawer.search(),
                    drawer.focus() == Some(Field::Search),
                    t,
                )))
            })
            .when(!status.is_empty(), |d| {
                d.child(
                    div()
                        .px_3()
                        .pt_2()
                        .text_size(px(12.))
                        .text_color(rgb(t.text_secondary))
                        .child(status),
                )
            })
            .when(drawer.truncated(), |d| {
                d.child(muted("The diff is cut.", 12., t).px_3().pt_1())
            })
            .child(
                div()
                    .id("drawer-files")
                    .flex_1()
                    .min_h(px(0.))
                    .p_2()
                    .overflow_y_scroll()
                    .child(files)
                    .when(drawer.files().is_empty() && busy.is_none(), |d| {
                        d.child(muted("No changes.", 13., t).p_2())
                    }),
            )
            .when(!drawer.chips().is_empty(), |d| {
                d.child(divider(t)).child(
                    div()
                        .flex()
                        .flex_wrap()
                        .items_center()
                        .gap_1()
                        .p_2()
                        .children(chips)
                        .child(
                            button("attach", "Attach to composer", Tone::Secondary, t).on_click(
                                cx.listener(|this, _, _, cx| {
                                    if let Some(drawer) = this.drawer.as_mut() {
                                        let intent = drawer.attach();
                                        this.drawer_intent(intent);
                                    }
                                    cx.notify();
                                }),
                            ),
                        ),
                )
            })
            .child(divider(t))
            .child(
                div()
                    .p_3()
                    .flex()
                    .flex_col()
                    .gap_2()
                    .child(
                        div()
                            .id("commit-message")
                            .cursor_text()
                            .child(field(
                                "Message",
                                drawer.message(),
                                drawer.focus() == Some(Field::Message),
                                t,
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
                            .justify_end()
                            .gap_2()
                            .child(button("push", "Push", Tone::Secondary, t).on_click(
                                cx.listener(|this, _, _, cx| {
                                    if let Some(drawer) = this.drawer.as_mut() {
                                        let intent = drawer.push();
                                        this.drawer_intent(intent);
                                    }
                                    cx.notify();
                                }),
                            ))
                            .child(
                                button("commit", "Commit", Tone::Primary, t)
                                    .when(!drawer.can_commit(), |d| d.opacity(0.5))
                                    .on_click(cx.listener(|this, _, _, cx| {
                                        if let Some(drawer) = this.drawer.as_mut() {
                                            let intent = drawer.commit();
                                            this.drawer_intent(intent);
                                        }
                                        cx.notify();
                                    })),
                            ),
                    ),
            )
    }
}

/// A one-line field of the drawer; the focused one shows a caret and the
/// focus ring.
fn field(label: &str, text: &str, focused: bool, t: &Palette) -> Div {
    let caret = if focused { "▏" } else { "" };
    let empty = text.is_empty() && !focused;
    div()
        .min_h(px(28.))
        .px_2()
        .py_1()
        .flex()
        .items_center()
        .rounded(px(RADIUS_ROW))
        .border_1()
        .border_color(rgb(if focused {
            t.border_focus
        } else {
            t.border_strong
        }))
        .bg(rgb(t.bg_canvas))
        .text_size(px(12.))
        .text_color(rgb(if empty { t.text_muted } else { t.text_primary }))
        .child(match empty {
            true => format!("{label}…"),
            false => format!("{text}{caret}"),
        })
}
