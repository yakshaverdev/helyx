//! The full-window states of the server and the Welcome view of a new thread
//! (`docs/features/helyx-code-design.md`, "First-Run Onboarding, Server
//! Lifecycle & Welcome View"): a calm Starting, Unavailable with Retry, and
//! Protocol mismatch state; and, centered in 580px, the project folder with
//! its recent folders and worktree toggle, the composer or the setup cards
//! of a server with no ready provider, and the provider readiness strip.

use gpui::{
    AnyElement, ClipboardItem, Context, Div, FontWeight, SharedString, div, prelude::*, px, rgb,
};
use helyx_desktop::chrome::{self, AppCommand, Readiness, ServerState};
use helyx_desktop::input::Focus;
use helyx_desktop::shell::{SessionOption, Slots};
use helyx_desktop::theme::{MONO_FONT, Palette, RADIUS_ROW, WELCOME_MAX_W};
use std::time::Instant;

use super::widgets::{Tone, button, card, code, divider, dot, muted, secondary, section_label};
use super::{Desktop, Snapshot};

/// The recent folders that the Welcome view offers.
const RECENT_FOLDERS: usize = 5;

/// A command with its Copy button.
fn copy_row(id: String, command: &'static str, t: &'static Palette) -> Div {
    div()
        .flex()
        .items_center()
        .gap_2()
        .child(code(command, t).flex_1())
        .child(
            button(SharedString::from(id), "Copy", Tone::Ghost, t).on_click(move |_, _, cx| {
                cx.write_to_clipboard(ClipboardItem::new_string(command.to_owned()));
            }),
        )
}

impl Desktop {
    /// The window before the first welcome of the server.
    pub(super) fn server_view(&self, state: &ServerState, cx: &mut Context<Self>) -> Div {
        let t = self.t;
        let (title, line, hint, retry) = match state {
            ServerState::Starting | ServerState::Ready => (
                "Starting Helyx server…",
                String::new(),
                "Helyx Code connects to the Helyx server of this Mac.",
                false,
            ),
            ServerState::Unavailable(line) => (
                "Server unavailable",
                line.clone(),
                "Start the server with “helyx serve” in a terminal, then retry. Its log is in that terminal.",
                true,
            ),
            ServerState::ProtocolMismatch(line) => (
                "Update required",
                line.clone(),
                "Helyx Code and the Helyx server speak different protocol versions. Update both to the same release.",
                false,
            ),
        };
        let color = match state {
            ServerState::Starting | ServerState::Ready => t.status_working,
            ServerState::Unavailable(_) => t.status_error,
            ServerState::ProtocolMismatch(_) => t.status_waiting,
        };
        div()
            .flex_1()
            .w_full()
            .flex()
            .items_center()
            .justify_center()
            .bg(rgb(t.bg_canvas))
            .child(
                card(t)
                    .w(px(440.))
                    .gap_3()
                    .p_6()
                    .child(
                        div().flex().items_center().gap_2().child(dot(color)).child(
                            div()
                                .text_size(px(16.))
                                .font_weight(FontWeight::SEMIBOLD)
                                .child(title),
                        ),
                    )
                    .when(!line.is_empty(), |d| {
                        d.child(
                            div()
                                .font_family(MONO_FONT)
                                .text_size(px(12.))
                                .text_color(rgb(t.text_secondary))
                                .child(line.clone()),
                        )
                    })
                    .child(secondary(hint, 13., t))
                    .when(retry, |d| {
                        d.child(div().flex().justify_end().child(
                            button("retry", "Retry", Tone::Primary, t).on_click(cx.listener(
                                move |this, _, _, cx| {
                                    this.lifecycle.retry(&line, Instant::now());
                                    cx.notify();
                                },
                            )),
                        ))
                    }),
            )
    }

    /// The Welcome view of a new thread.
    pub(super) fn welcome_view(
        &self,
        snapshot: &Snapshot,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<Div> {
        let t = self.t;
        let readiness = chrome::readiness(&snapshot.providers);
        let start = match readiness {
            Readiness::NoneReady => self.setup_cards(),
            Readiness::Unknown | Readiness::Ready(_) => {
                self.composer_view(false, true, cx).into_any_element()
            }
        };
        div()
            .id("welcome")
            .flex_1()
            .min_h(px(0.))
            .w_full()
            .overflow_y_scroll()
            .flex()
            .flex_col()
            .items_center()
            .px_6()
            .py(px(56.))
            .child(
                div()
                    .w_full()
                    .max_w(px(WELCOME_MAX_W))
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
                                    .child("Helyx Code"),
                            )
                            .child(secondary(
                                "Start a thread in a project folder. Helyx works on it while you review.",
                                13.,
                                t,
                            )),
                    )
                    .child(self.project_card(snapshot, cx))
                    .children(self.notice_view(snapshot, cx))
                    .child(start)
                    .child(provider_strip(snapshot, readiness, t)),
            )
    }

    /// The folder of the new thread, its recent folders, and its worktree.
    fn project_card(&self, snapshot: &Snapshot, cx: &mut Context<Self>) -> Div {
        let t = self.t;
        let cwd = self.input.cwd.text().to_owned();
        let cwd_focused = self.input.focus == Focus::Cwd;
        let shown = match (cwd_focused, cwd.is_empty()) {
            (true, _) => self.input.cwd.display(),
            (false, true) => "No folder chosen".to_owned(),
            (false, false) => cwd.clone(),
        };
        let recent = chrome::recent_folders(
            (snapshot.saved.iter().map(|session| session.cwd.as_str()))
                .chain(snapshot.records.iter().map(|record| record.cwd.as_str())),
            RECENT_FOLDERS,
        );
        let recent: Vec<AnyElement> = (recent.into_iter().enumerate())
            .filter(|(_, folder)| *folder != cwd)
            .map(|(at, folder)| {
                let name = std::path::Path::new(&folder).file_name().map_or_else(
                    || folder.clone(),
                    |name| name.to_string_lossy().into_owned(),
                );
                div()
                    .id(SharedString::from(format!("recent-{at}")))
                    .px_2()
                    .py(px(2.))
                    .rounded_full()
                    .border_1()
                    .border_color(rgb(t.border_subtle))
                    .text_size(px(12.))
                    .text_color(rgb(t.text_secondary))
                    .cursor_pointer()
                    .hover(move |s| s.bg(rgb(t.bg_hover)))
                    .child(name)
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.choose_folder(&folder);
                        cx.notify();
                    }))
                    .into_any_element()
            })
            .collect();
        card(t)
            .gap_3()
            .child(section_label("PROJECT", t))
            .child(
                div()
                    .flex()
                    .items_center()
                    .gap_2()
                    .child(
                        div()
                            .id("cwd")
                            .flex_1()
                            .min_w(px(0.))
                            .h(px(28.))
                            .px_2()
                            .flex()
                            .items_center()
                            .rounded(px(RADIUS_ROW))
                            .border_1()
                            .border_color(rgb(if cwd_focused {
                                t.border_focus
                            } else {
                                t.border_strong
                            }))
                            .bg(rgb(t.bg_canvas))
                            .font_family(MONO_FONT)
                            .text_size(px(12.))
                            .text_color(rgb(if cwd.is_empty() && !cwd_focused {
                                t.text_muted
                            } else {
                                t.text_primary
                            }))
                            .cursor_text()
                            .child(div().truncate().child(shown))
                            .on_click(cx.listener(|this, _, _, cx| {
                                this.input.focus = Focus::Cwd;
                                cx.notify();
                            })),
                    )
                    .child(
                        button("choose-folder", "Choose…", Tone::Secondary, t).on_click(
                            cx.listener(|this, _, _, cx| this.command(AppCommand::OpenFolder, cx)),
                        ),
                    ),
            )
            .when(!recent.is_empty(), |d| {
                d.child(
                    div()
                        .flex()
                        .flex_wrap()
                        .items_center()
                        .gap_1()
                        .child(muted("Recent", 11., t).mr_1())
                        .children(recent),
                )
            })
            .child(divider(t))
            .children(self.worktree_options(snapshot, cx))
    }

    /// The worktree toggle of a new thread, disabled with its reason outside
    /// a Git repository, and its branch and base once on.
    fn worktree_options(&self, snapshot: &Snapshot, cx: &mut Context<Self>) -> Vec<AnyElement> {
        let t = self.t;
        let guard = chrome::worktree_guard(self.input.cwd.text(), &snapshot.worktrees);
        let options = &self.input.options;
        (self.coding.new_session().into_iter())
            .filter_map(|option| match option {
                SessionOption::Toggle { id, label } => {
                    let on = options.on(id);
                    let mark = if on { "☑" } else { "☐" };
                    let row = div()
                        .id(SharedString::from(format!("option-{id}")))
                        .flex()
                        .items_center()
                        .gap_2()
                        .text_size(px(13.))
                        .child(div().text_color(rgb(t.text_secondary)).child(mark))
                        .child(capitalize(label));
                    Some(match guard {
                        Err(reason) if !on => row
                            .text_color(rgb(t.text_muted))
                            .child(muted(format!("· {reason}"), 12., t))
                            .into_any_element(),
                        _ => row
                            .cursor_pointer()
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.input.options.toggle(id);
                                cx.notify();
                            }))
                            .into_any_element(),
                    })
                }
                SessionOption::Text {
                    id,
                    label,
                    placeholder,
                    needs,
                } => {
                    if needs.is_some_and(|needs| !options.on(needs)) {
                        return None;
                    }
                    let focused = self.input.focus == Focus::Option(id);
                    let value = options.get(id);
                    let (text, color) = match (value.is_empty(), focused) {
                        (true, false) => (placeholder.to_owned(), t.text_muted),
                        (_, true) => (format!("{value}▏"), t.text_primary),
                        (false, false) => (value.to_owned(), t.text_primary),
                    };
                    Some(
                        div()
                            .id(SharedString::from(format!("option-{id}")))
                            .flex()
                            .items_center()
                            .gap_2()
                            .pl_6()
                            .child(muted(capitalize(label), 12., t).w(px(52.)))
                            .child(
                                div()
                                    .flex_1()
                                    .h(px(26.))
                                    .px_2()
                                    .flex()
                                    .items_center()
                                    .rounded(px(RADIUS_ROW))
                                    .border_1()
                                    .border_color(rgb(if focused {
                                        t.border_focus
                                    } else {
                                        t.border_subtle
                                    }))
                                    .font_family(MONO_FONT)
                                    .text_size(px(12.))
                                    .text_color(rgb(color))
                                    .child(text),
                            )
                            .cursor_text()
                            .on_click(cx.listener(move |this, _, _, cx| {
                                this.input.focus = Focus::Option(id);
                                cx.notify();
                            }))
                            .into_any_element(),
                    )
                }
            })
            .collect()
    }

    /// The setup cards of a server with no ready provider.
    fn setup_cards(&self) -> AnyElement {
        let t = self.t;
        div()
            .flex()
            .flex_col()
            .gap_3()
            .child(
                div()
                    .flex()
                    .flex_col()
                    .gap_1()
                    .child(
                        div()
                            .text_size(px(16.))
                            .font_weight(FontWeight::SEMIBOLD)
                            .child("Set up a provider"),
                    )
                    .child(secondary(
                        "No provider is ready on the server. Install one and sign in, then restart “helyx serve”.",
                        13.,
                        t,
                    )),
            )
            .children(chrome::SETUP.iter().enumerate().map(|(at, setup)| {
                card(t)
                    .p_3()
                    .child(
                        div()
                            .text_size(px(13.))
                            .font_weight(FontWeight::MEDIUM)
                            .child(setup.name),
                    )
                    .child(copy_row(format!("setup-install-{at}"), setup.install, t))
                    .child(copy_row(format!("setup-auth-{at}"), setup.auth, t))
            }))
            .into_any_element()
    }
}

/// The providers of the server and whether each one is ready.
fn provider_strip(snapshot: &Snapshot, readiness: Readiness, t: &Palette) -> Div {
    let strip = div()
        .flex()
        .flex_wrap()
        .items_center()
        .gap_3()
        .text_size(px(12.));
    match readiness {
        Readiness::Unknown => strip.child(muted("Checking providers…", 12., t)),
        _ => strip
            .child(muted("Providers", 11., t))
            .children(snapshot.providers.iter().map(|provider| {
                let color = match provider.available {
                    true => t.status_success,
                    false => t.text_muted,
                };
                div().flex().items_center().gap_1().child(dot(color)).child(
                    div()
                        .text_color(rgb(if provider.available {
                            t.text_secondary
                        } else {
                            t.text_muted
                        }))
                        .child(provider.id.clone()),
                )
            })),
    }
}

fn capitalize(text: &str) -> String {
    let mut chars = text.chars();
    match chars.next() {
        Some(first) => first.to_uppercase().chain(chars).collect(),
        None => String::new(),
    }
}
