//! The Settings view (Cmd+,; `docs/features/helyx-code-design.md`,
//! "Settings View"): a modal with the categories on the left and the detail
//! of the chosen one on the right. It shows what the server and this window
//! know; a setting that the server does not offer yet says so.

use gpui::{AnyElement, Context, Div, FontWeight, SharedString, div, prelude::*, px, rgb};
use helyx_desktop::chrome::{self, SettingsTab};
use helyx_desktop::theme::{MONO_FONT, RADIUS_ROW, ThemeMode};

use super::widgets::{
    card, dot, modal, modal_overlay, muted, secondary, section_label, segment, segmented,
};
use super::{Desktop, Snapshot};

impl Desktop {
    pub(super) fn settings_view(
        &self,
        tab: SettingsTab,
        snapshot: &Snapshot,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<Div> {
        let t = self.t;
        let nav: Vec<_> = (SettingsTab::ALL.into_iter())
            .map(|item| {
                let selected = item == tab;
                div()
                    .id(SharedString::from(format!("settings-{}", item.label())))
                    .h(px(28.))
                    .px_2()
                    .flex()
                    .items_center()
                    .rounded(px(RADIUS_ROW))
                    .text_size(px(13.))
                    .cursor_pointer()
                    .text_color(rgb(if selected {
                        t.text_primary
                    } else {
                        t.text_secondary
                    }))
                    .when(selected, |d| d.bg(rgb(t.bg_selected)))
                    .when(!selected, |d| d.hover(move |s| s.bg(rgb(t.bg_hover))))
                    .child(item.label())
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.overlay.open_settings(Some(item));
                        cx.notify();
                    }))
            })
            .collect();
        let detail = match tab {
            SettingsTab::Providers => self.providers_pane(snapshot),
            SettingsTab::Appearance => self.appearance_pane(cx),
            SettingsTab::Worktrees => self.worktrees_pane(snapshot, cx),
            SettingsTab::Voice => pane(
                "Voice",
                "Dictation into the composer (Cmd+Shift+D).",
                vec![
                    card(t)
                        .child(secondary(
                            "Voice input is not available in this build. Local, Apple Speech, and cloud backends come with a later release.",
                            13.,
                            t,
                        ))
                        .into_any_element(),
                ],
                t,
            ),
            SettingsTab::Remote => self.remote_pane(snapshot),
            SettingsTab::Keybindings => pane(
                "Keybindings",
                "The shortcuts of Helyx Code.",
                vec![
                    card(t)
                        .gap_0()
                        .p_0()
                        .children(chrome::KEYBINDINGS.iter().enumerate().map(|(at, (name, keys))| {
                            div()
                                .flex()
                                .items_center()
                                .justify_between()
                                .px_3()
                                .py_2()
                                .when(at > 0, |d| d.border_t_1().border_color(rgb(t.border_subtle)))
                                .text_size(px(13.))
                                .child(*name)
                                .child(muted(*keys, 12., t).font_family(MONO_FONT))
                        }))
                        .into_any_element(),
                ],
                t,
            ),
        };
        modal_overlay("settings-scrim")
            .pt(px(72.))
            .on_click(cx.listener(|this, _, _, cx| {
                this.overlay.close();
                cx.notify();
            }))
            .child(
                modal(t)
                    .id("settings")
                    .w(px(760.))
                    .h(px(520.))
                    .flex_row()
                    // A click inside the modal does not close it.
                    .on_click(|_, _, cx| cx.stop_propagation())
                    .child(
                        div()
                            .w(px(196.))
                            .h_full()
                            .flex_shrink_0()
                            .flex()
                            .flex_col()
                            .gap(px(2.))
                            .p_3()
                            .bg(rgb(t.bg_sidebar))
                            .border_r_1()
                            .border_color(rgb(t.border_subtle))
                            .child(
                                div()
                                    .px_2()
                                    .pb_2()
                                    .text_size(px(16.))
                                    .font_weight(FontWeight::SEMIBOLD)
                                    .child("Settings"),
                            )
                            .children(nav),
                    )
                    .child(
                        div()
                            .id("settings-detail")
                            .flex_1()
                            .h_full()
                            .overflow_y_scroll()
                            .p_6()
                            .child(detail),
                    ),
            )
    }

    fn providers_pane(&self, snapshot: &Snapshot) -> Div {
        let t = self.t;
        let rows: Vec<AnyElement> = match snapshot.providers.is_empty() {
            true => {
                vec![muted("Waiting for the providers of the server…", 13., t).into_any_element()]
            }
            false => (snapshot.providers.iter())
                .map(|provider| {
                    let (color, state) = match provider.available {
                        true => (
                            t.status_success,
                            format!("Ready · {} models", provider.models.len()),
                        ),
                        false => (t.text_muted, "Not set up".to_owned()),
                    };
                    card(t)
                        .p_3()
                        .flex_row()
                        .items_center()
                        .gap_3()
                        .child(dot(color))
                        .child(
                            div()
                                .flex_1()
                                .flex()
                                .flex_col()
                                .child(
                                    div()
                                        .text_size(px(13.))
                                        .font_weight(FontWeight::MEDIUM)
                                        .child(provider.id.clone()),
                                )
                                .child(muted(
                                    if provider.harness { "Harness" } else { "API" },
                                    11.,
                                    t,
                                )),
                        )
                        .child(secondary(state, 12., t))
                        .into_any_element()
                })
                .collect(),
        };
        pane(
            "Providers",
            "The providers of the server, from providers.list. A provider that is not set up shows its install and sign-in on the Welcome view.",
            rows,
            t,
        )
    }

    fn appearance_pane(&self, cx: &mut Context<Self>) -> Div {
        let t = self.t;
        let modes: Vec<_> = (ThemeMode::ALL.into_iter())
            .map(|mode| {
                segment(
                    SharedString::from(format!("theme-{}", mode.label())),
                    mode.label(),
                    mode == self.theme,
                    t,
                )
                .on_click(cx.listener(move |this, _, _, cx| {
                    this.theme = mode;
                    cx.notify();
                }))
            })
            .collect();
        pane(
            "Appearance",
            "System follows the appearance of macOS.",
            vec![
                div()
                    .flex()
                    .items_center()
                    .justify_between()
                    .child(div().text_size(px(13.)).child("Theme"))
                    .child(segmented(t).children(modes))
                    .into_any_element(),
            ],
            t,
        )
    }

    fn worktrees_pane(&self, snapshot: &Snapshot, cx: &mut Context<Self>) -> Div {
        let t = self.t;
        let toggle = self.worktree_toggle();
        let on = toggle.is_some_and(|id| self.input.options.on(id));
        let guard = chrome::worktree_guard(self.input.cwd.text(), &snapshot.worktrees);
        let row = div()
            .id("settings-worktree")
            .flex()
            .items_center()
            .gap_2()
            .text_size(px(13.))
            .child(
                div()
                    .text_color(rgb(t.text_secondary))
                    .child(if on { "☑" } else { "☐" }),
            )
            .child("Start the next thread in a new worktree");
        let row = match (toggle, guard) {
            (Some(id), Ok(())) => row
                .cursor_pointer()
                .on_click(cx.listener(move |this, _, _, cx| {
                    this.input.options.toggle(id);
                    cx.notify();
                }))
                .into_any_element(),
            (_, Err(reason)) => row
                .text_color(rgb(t.text_muted))
                .child(muted(format!("· {reason}"), 12., t))
                .into_any_element(),
            (None, Ok(())) => row.into_any_element(),
        };
        pane(
            "Worktrees & Git",
            "A worktree thread works on its own branch, beside your checkout.",
            vec![
                card(t)
                    .child(row)
                    .child(info("Branch prefix", "helyx/", t))
                    .child(info("Base branch", "the default branch of origin", t))
                    .into_any_element(),
            ],
            t,
        )
    }

    fn remote_pane(&self, snapshot: &Snapshot) -> Div {
        let t = self.t;
        let connected = chrome::connection_notice(&snapshot.line).is_none();
        pane(
            "Remote & Pairing",
            "The Helyx server that this window uses.",
            vec![
                card(t)
                    .child(
                        div()
                            .flex()
                            .items_center()
                            .gap_2()
                            .child(dot(if connected {
                                t.status_success
                            } else {
                                t.status_waiting
                            }))
                            .child(
                                div()
                                    .text_size(px(13.))
                                    .child(if connected { "Connected" } else { "Reconnecting" }),
                            ),
                    )
                    .child(info("Server", &self.server_label, t))
                    .into_any_element(),
                card(t)
                    .child(
                        div()
                            .text_size(px(13.))
                            .font_weight(FontWeight::MEDIUM)
                            .child("Pair a device"),
                    )
                    .child(secondary(
                        "A pairing link comes from the Helyx server. Open it on another Mac with “helyx-desktop --pair <link>”, or in the iOS app.",
                        12.,
                        t,
                    ))
                    .into_any_element(),
            ],
            t,
        )
    }
}

/// The detail of one category: its title, its line, and its rows.
fn pane(title: &str, line: &str, rows: Vec<AnyElement>, t: &helyx_desktop::theme::Palette) -> Div {
    div()
        .flex()
        .flex_col()
        .gap_4()
        .child(
            div()
                .flex()
                .flex_col()
                .gap_1()
                .child(
                    div()
                        .text_size(px(20.))
                        .font_weight(FontWeight::SEMIBOLD)
                        .child(title.to_owned()),
                )
                .child(secondary(line.to_owned(), 13., t)),
        )
        .children(rows)
}

/// One read-only setting.
fn info(label: &str, value: &str, t: &helyx_desktop::theme::Palette) -> Div {
    div()
        .flex()
        .items_center()
        .justify_between()
        .gap_3()
        .child(section_label(label.to_owned(), t))
        .child(
            div()
                .font_family(MONO_FONT)
                .text_size(px(12.))
                .text_color(rgb(t.text_secondary))
                .child(value.to_owned()),
        )
}
