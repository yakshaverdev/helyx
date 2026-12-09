//! The inbox sidebar of 260px (`docs/features/helyx-code-design.md`, "Inbox
//! Sidebar"): the search trigger of the palette, the sections of the feed in
//! the waiting-first order of `chrome::inbox_sections`, the recent saved
//! sessions, and the toast of a triage action. A row has two lines and shows
//! its actions under the mouse.

use gpui::{AnyElement, Context, Div, FontWeight, SharedString, div, prelude::*, px, rgb};
use helyx_client_core::frame::Worktree;
use helyx_client_core::operation::Organize;
use helyx_client_core::records::{Record, Status};
use helyx_desktop::chrome::{self, Section};
use helyx_desktop::controls::confirm_stop;
use helyx_desktop::net::Command;
use helyx_desktop::records::{saved_only, texts};
use helyx_desktop::theme::{MONO_FONT, RADIUS_ROW, SIDEBAR_W};
use helyx_desktop::triage;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use super::widgets::{dot, kbd, muted, section_label, toast};
use super::{Desktop, Snapshot};

/// What a click on a row does.
enum Click {
    Follow(String),
    /// Resume the stopped session of the row: its reply follows it.
    Resume(String),
}

/// The lines and the controls of one row.
struct Row {
    key: String,
    session: String,
    title: String,
    repo: String,
    branch: Option<String>,
    dirty: u64,
    time: String,
    status: Option<u32>,
    selected: bool,
    actions: Vec<(&'static str, Organize)>,
    /// The row is live, so it has a stop.
    stop: bool,
    click: Click,
}

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |since| since.as_secs())
}

fn basename(cwd: &str) -> String {
    std::path::Path::new(cwd).file_name().map_or_else(
        || cwd.to_owned(),
        |name| name.to_string_lossy().into_owned(),
    )
}

/// The glyph of a triage action.
fn glyph(label: &str) -> &'static str {
    match label {
        "pin" => "☆",
        "unpin" => "★",
        "settle" => "✓",
        "archive" => "⊟",
        "reopen" => "↺",
        _ => "·",
    }
}

impl Desktop {
    pub(super) fn sidebar_view(&self, snapshot: &Snapshot, cx: &mut Context<Self>) -> Div {
        let t = self.t;
        let now = now();
        let followed = snapshot.followed.as_deref().filter(|_| !self.composing);
        let mut list: Vec<AnyElement> = vec![];
        if snapshot.feed {
            for (section, rows) in chrome::inbox_sections(&snapshot.records) {
                let count = rows.len();
                let collapsed = section == Section::Settled && !self.show_settled;
                list.push(self.section_header(section, count, cx));
                if collapsed {
                    continue;
                }
                for record in rows {
                    let row = self.record_row(record, snapshot, &snapshot.worktrees, followed, now);
                    list.push(self.row_view(row, cx));
                }
            }
            if snapshot.more {
                list.push(
                    muted("Older threads are under Recent", 11., t)
                        .px_2()
                        .py_1()
                        .into_any_element(),
                );
            }
        } else if !snapshot.live.is_empty() {
            list.push(plain_header("Live", t));
            for session in &snapshot.live {
                let row = Row {
                    key: format!("live-{}", session.id),
                    session: session.id.clone(),
                    title: format!("{} · {}", basename(&session.cwd), session.model),
                    repo: basename(&session.cwd),
                    branch: None,
                    dirty: 0,
                    time: String::new(),
                    status: session.running.then_some(t.status_working),
                    selected: followed == Some(session.id.as_str()),
                    actions: vec![],
                    stop: true,
                    click: Click::Follow(session.id.clone()),
                };
                list.push(self.row_view(row, cx));
            }
        }
        // With a feed a session shows in one list only.
        let saved: Vec<_> = match snapshot.feed {
            true => saved_only(&snapshot.saved, &snapshot.records),
            false => snapshot.saved.iter().collect(),
        };
        if !saved.is_empty() {
            list.push(plain_header("Recent", t));
            for session in saved {
                let row = Row {
                    key: format!("saved-{}", session.id),
                    session: session.id.clone(),
                    title: session.prompt.clone(),
                    repo: basename(&session.cwd),
                    branch: None,
                    dirty: 0,
                    time: chrome::relative_time(now, session.mtime),
                    status: None,
                    selected: followed == Some(session.id.as_str()),
                    actions: vec![],
                    stop: false,
                    click: Click::Resume(session.id.clone()),
                };
                list.push(self.row_view(row, cx));
            }
        }
        if let Some(next) = snapshot.saved_next.clone() {
            list.push(
                div()
                    .id("saved-more")
                    .px_2()
                    .py_1()
                    .rounded(px(RADIUS_ROW))
                    .cursor_pointer()
                    .text_size(px(12.))
                    .text_color(rgb(t.text_secondary))
                    .hover(move |s| s.bg(rgb(t.bg_hover)))
                    .child("Load more…")
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.send_command(Command::Saved {
                            after: Some(next.clone()),
                        });
                        cx.notify();
                    }))
                    .into_any_element(),
            );
        }
        if list.is_empty() {
            list.push(
                muted("No threads yet. Start one with ⌘N.", 12., t)
                    .px_2()
                    .py_3()
                    .into_any_element(),
            );
        }
        div()
            .w(px(SIDEBAR_W))
            .h_full()
            .flex_shrink_0()
            .flex()
            .flex_col()
            .bg(rgb(t.bg_sidebar))
            .border_r_1()
            .border_color(rgb(t.border_subtle))
            .child(
                div()
                    .id("sb-search")
                    .m_2()
                    .h(px(28.))
                    .px_2()
                    .flex()
                    .flex_shrink_0()
                    .items_center()
                    .gap_2()
                    .rounded(px(RADIUS_ROW))
                    .border_1()
                    .border_color(rgb(t.border_subtle))
                    .bg(rgb(t.bg_canvas))
                    .cursor_pointer()
                    .hover(move |s| s.border_color(rgb(t.border_strong)))
                    .child(muted("⌕", 13., t))
                    .child(muted("Search…", 12., t).flex_1())
                    .child(kbd("⌘K", t))
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.overlay.toggle_palette();
                        cx.notify();
                    })),
            )
            .child(
                div()
                    .id("sb-list")
                    .flex_1()
                    .min_h(px(0.))
                    .overflow_y_scroll()
                    .px_2()
                    .pb_3()
                    .flex()
                    .flex_col()
                    .gap(px(2.))
                    .children(list),
            )
    }

    /// The header of a section; the Settled one folds and unfolds.
    fn section_header(&self, section: Section, count: usize, cx: &mut Context<Self>) -> AnyElement {
        let t = self.t;
        let color = match section {
            Section::Waiting => t.status_waiting,
            _ => t.text_muted,
        };
        let header = div()
            .id(SharedString::from(format!("section-{}", section.label())))
            .px_2()
            .pt_3()
            .pb_1()
            .flex()
            .items_center()
            .gap_2()
            .child(section_label(section.label(), t).text_color(rgb(color)))
            .child(muted(count.to_string(), 11., t));
        match section {
            Section::Settled => {
                let chevron = if self.show_settled { "⌄" } else { "›" };
                header
                    .cursor_pointer()
                    .child(div().flex_1())
                    .child(muted(chevron, 12., t))
                    .on_click(cx.listener(|this, _, _, cx| {
                        this.show_settled = !this.show_settled;
                        cx.notify();
                    }))
                    .into_any_element()
            }
            _ => header.into_any_element(),
        }
    }

    fn record_row(
        &self,
        record: &Record,
        snapshot: &Snapshot,
        worktrees: &[Worktree],
        followed: Option<&str>,
        now: u64,
    ) -> Row {
        let t = self.t;
        let worktree = triage::worktree_of(&record.cwd, worktrees);
        let status = match (record.status, record.inbox.unread) {
            (Status::Waiting, _) => Some(t.status_waiting),
            (Status::Running, _) => Some(t.status_working),
            (_, true) => Some(t.accent),
            _ => None,
        };
        let click = match record.status {
            Status::Stopped => Click::Resume(record.session.clone()),
            _ => Click::Follow(record.session.clone()),
        };
        Row {
            key: format!("record-{}", record.session),
            session: record.session.clone(),
            title: texts(record, &snapshot.records).title,
            repo: basename(&record.cwd),
            branch: worktree.and_then(|worktree| worktree.branch.clone()),
            dirty: worktree.map_or(0, |worktree| worktree.dirty),
            time: chrome::relative_time(now, record.active_at.max(record.updated_at)),
            status,
            selected: followed == Some(record.session.as_str()),
            actions: triage::actions(record),
            stop: record.status != Status::Stopped,
            click,
        }
    }

    /// One thread row of 52px: the status dot, the title, and the time; the
    /// folder, the branch, and the dirty count; and under the mouse its
    /// actions.
    fn row_view(&self, row: Row, cx: &mut Context<Self>) -> AnyElement {
        let t = self.t;
        let Row {
            key,
            session,
            title,
            repo,
            branch,
            dirty,
            time,
            status,
            selected,
            actions,
            stop,
            click,
        } = row;
        let armed = self.armed.as_ref().is_some_and(|(row, _)| *row == session);
        let hovered = self.hovered.as_deref() == Some(key.as_str()) || armed;
        let mut controls: Vec<AnyElement> = vec![];
        if hovered {
            for (label, action) in actions {
                let session = session.clone();
                controls.push(
                    self.row_action(format!("{label}-{session}"), glyph(label))
                        .on_click(cx.listener(move |this, _, _, cx| {
                            cx.stop_propagation();
                            this.organize(&session, action);
                            cx.notify();
                        }))
                        .into_any_element(),
                );
            }
            if stop {
                controls.push(self.stop_control(&session, armed, cx));
            }
        }
        let hover_key = key.clone();
        let line_one = div()
            .flex()
            .items_center()
            .gap_2()
            .child(match status {
                Some(color) => dot(color),
                None => div().size(px(8.)).flex_shrink_0(),
            })
            .child(
                div()
                    .flex_1()
                    .min_w(px(0.))
                    .truncate()
                    .text_size(px(13.))
                    .font_weight(FontWeight::MEDIUM)
                    .text_color(rgb(t.text_primary))
                    .child(title),
            )
            .when(controls.is_empty(), |d| d.child(muted(time, 11., t)))
            .children(controls);
        let line_two = div()
            .flex()
            .items_center()
            .gap_2()
            .pl(px(16.))
            .text_size(px(11.))
            .font_family(MONO_FONT)
            .text_color(rgb(t.text_muted))
            .child(div().truncate().child(repo))
            .when_some(branch, |d, branch| {
                d.child(
                    div()
                        .px_1()
                        .truncate()
                        .rounded(px(4.))
                        .bg(rgb(t.bg_hover))
                        .text_color(rgb(t.text_secondary))
                        .child(branch),
                )
            })
            .when(dirty > 0, |d| {
                d.child(
                    div()
                        .flex_shrink_0()
                        .text_color(rgb(t.status_waiting))
                        .child(format!("±{dirty}")),
                )
            });
        div()
            .id(SharedString::from(key))
            .h(px(52.))
            .flex_shrink_0()
            .px_2()
            .flex()
            .flex_col()
            .justify_center()
            .gap_1()
            .rounded(px(RADIUS_ROW))
            .cursor_pointer()
            .when(selected, |d| d.bg(rgb(t.bg_selected)))
            .when(!selected, |d| d.hover(move |s| s.bg(rgb(t.bg_hover))))
            .on_hover(cx.listener(move |this, hovered: &bool, _, cx| {
                match *hovered {
                    true => this.hovered = Some(hover_key.clone()),
                    false if this.hovered.as_deref() == Some(hover_key.as_str()) => {
                        this.hovered = None;
                    }
                    false => return,
                }
                cx.notify();
            }))
            .child(line_one)
            .child(line_two)
            .on_click(cx.listener(move |this, _, _, cx| {
                match &click {
                    Click::Follow(id) => this.open_thread(id, false),
                    Click::Resume(id) => this.open_thread(id, true),
                }
                cx.notify();
            }))
            .into_any_element()
    }

    /// A compact action of a hovered row.
    fn row_action(&self, id: String, glyph: &str) -> gpui::Stateful<Div> {
        let t = self.t;
        div()
            .id(SharedString::from(id))
            .size(px(20.))
            .flex()
            .flex_shrink_0()
            .items_center()
            .justify_center()
            .rounded(px(4.))
            .text_size(px(12.))
            .text_color(rgb(t.text_secondary))
            .hover(move |s| s.bg(rgb(t.border_strong)).text_color(rgb(t.text_primary)))
            .child(glyph.to_owned())
    }

    /// The stop of a live row: one click arms it as **Stop?**, and a second
    /// click inside `controls::STOP_CONFIRM` sends the stop.
    fn stop_control(&self, session: &str, armed: bool, cx: &mut Context<Self>) -> AnyElement {
        let t = self.t;
        let stop_row = session.to_owned();
        let control = match armed {
            true => div()
                .id(SharedString::from(format!("stop-{stop_row}")))
                .px_1()
                .h(px(20.))
                .flex()
                .items_center()
                .rounded(px(4.))
                .bg(rgb(t.status_error))
                .text_size(px(11.))
                .text_color(rgb(0xFFFFFF))
                .child("Stop?"),
            false => self.row_action(format!("stop-{stop_row}"), "■"),
        };
        control
            .on_click(cx.listener(move |this, _, _, cx| {
                // The stop control takes the click, so the row below does not
                // follow it and the root does not clear it.
                cx.stop_propagation();
                let now = Instant::now();
                match confirm_stop(this.armed.as_ref(), &stop_row, now) {
                    true => {
                        this.armed = None;
                        let send = this.input.send_number();
                        this.stop_send = Some(send);
                        this.send_operation(
                            Some(send),
                            helyx_client_core::operation::Operation::stop(&stop_row),
                        );
                    }
                    false => this.armed = Some((stop_row.clone(), now)),
                }
                cx.notify();
            }))
            .into_any_element()
    }

    /// The toast of the last triage action, at the bottom left, with its
    /// undo.
    pub(super) fn toast_view(&self, text: &str, cx: &mut Context<Self>) -> Div {
        let t = self.t;
        let pill = toast(text.to_owned(), t);
        // The whole pill of a triage toast is the undo, as its line says.
        let pill = match self.toast_undo {
            true => pill
                .id("toast-undo")
                .cursor_pointer()
                .hover(move |s| s.border_color(rgb(t.border_focus)))
                .on_click(cx.listener(|this, _, _, cx| {
                    if let Some(operation) = this.undo.undo(Instant::now()) {
                        this.send(operation);
                    }
                    this.toast = None;
                    cx.notify();
                }))
                .into_any_element(),
            false => pill.into_any_element(),
        };
        div().absolute().bottom(px(16.)).left(px(16.)).child(pill)
    }
}

fn plain_header(label: &str, t: &helyx_desktop::theme::Palette) -> AnyElement {
    div()
        .px_2()
        .pt_3()
        .pb_1()
        .child(section_label(label.to_owned(), t))
        .into_any_element()
}
