//! The unified titlebar of 38px (`docs/features/helyx-code-design.md`,
//! "Window Chrome"): the room of the traffic lights, the sidebar toggle and
//! New Thread on the left, the thread title and its `repo / branch` pill in
//! the middle, and the connection dot, the drawer toggle with its dirty
//! count, and Settings on the right.

use gpui::{Context, Div, FontWeight, MouseButton, div, prelude::*, px, rgb};
use helyx_desktop::chrome::{self, AppCommand};
use helyx_desktop::theme::{MONO_FONT, TITLEBAR_H, TRAFFIC_LIGHTS_W};
use helyx_desktop::triage;

use super::widgets::{dot, icon_button};
use super::{Desktop, Snapshot};

impl Desktop {
    pub(super) fn titlebar_view(
        &self,
        snapshot: &Snapshot,
        ready: bool,
        cx: &mut Context<Self>,
    ) -> Div {
        let t = self.t;
        let welcome = self.composing || snapshot.followed.is_none();
        let title = match (ready, welcome) {
            (true, false) => snapshot
                .followed_title()
                .unwrap_or_else(|| "Thread".to_owned()),
            _ => "Helyx Code".to_owned(),
        };
        let cwd = match welcome {
            true => Some(self.input.cwd.text()).filter(|cwd| !cwd.is_empty()),
            false => snapshot.followed_cwd(),
        };
        let worktree = cwd.and_then(|cwd| triage::worktree_of(cwd, &snapshot.worktrees));
        let place = (ready).then_some(cwd).flatten().map(|cwd| {
            let repo = std::path::Path::new(cwd).file_name().map_or_else(
                || cwd.to_owned(),
                |name| name.to_string_lossy().into_owned(),
            );
            match worktree.and_then(|w| w.branch.as_deref()) {
                Some(branch) => format!("{repo} / {branch}"),
                None => repo,
            }
        });
        let dirty = worktree.map_or(0, |worktree| worktree.dirty);
        let disconnected = ready && chrome::connection_notice(&snapshot.line).is_some();
        let layout = chrome::layout(self.width, self.sidebar);
        div()
            .h(px(TITLEBAR_H))
            .w_full()
            .flex_shrink_0()
            .flex()
            .items_center()
            .gap_1()
            .bg(rgb(t.bg_titlebar))
            .border_b_1()
            .border_color(rgb(t.border_subtle))
            // A double click zooms the window, as a native titlebar does.
            .on_mouse_down(MouseButton::Left, |event, window, _| {
                if event.click_count == 2 {
                    window.titlebar_double_click();
                }
            })
            .child(div().w(px(TRAFFIC_LIGHTS_W)).flex_shrink_0())
            .when(ready, |d| {
                d.child(
                    icon_button("tb-sidebar", "◧", layout.sidebar_visible, t).on_click(
                        cx.listener(|this, _, _, cx| this.command(AppCommand::ToggleSidebar, cx)),
                    ),
                )
                .child(icon_button("tb-new", "+", false, t).on_click(
                    cx.listener(|this, _, _, cx| this.command(AppCommand::NewThread, cx)),
                ))
            })
            .child(
                div()
                    .flex_1()
                    .min_w(px(0.))
                    .flex()
                    .justify_center()
                    .items_center()
                    .gap_2()
                    .child(
                        div()
                            .max_w(px(420.))
                            .truncate()
                            .text_size(px(13.))
                            .font_weight(FontWeight::MEDIUM)
                            .text_color(rgb(t.text_primary))
                            .child(title),
                    )
                    .when_some(place, |d, place| {
                        d.child(
                            div()
                                .px_2()
                                .flex_shrink_0()
                                .rounded_full()
                                .border_1()
                                .border_color(rgb(t.border_subtle))
                                .font_family(MONO_FONT)
                                .text_size(px(11.))
                                .text_color(rgb(t.text_secondary))
                                .child(place),
                        )
                    }),
            )
            .when(disconnected, |d| {
                d.child(dot(t.status_waiting)).child(div().w_1())
            })
            .when(ready, |d| {
                d.child(
                    div()
                        .relative()
                        .child(
                            icon_button("tb-drawer", "±", self.drawer.is_some(), t).on_click(
                                cx.listener(|this, _, _, cx| {
                                    this.command(AppCommand::ToggleDrawer, cx)
                                }),
                            ),
                        )
                        .when(dirty > 0, |d| {
                            d.child(
                                div()
                                    .absolute()
                                    .top(px(-2.))
                                    .right(px(-4.))
                                    .px(px(4.))
                                    .rounded_full()
                                    .bg(rgb(t.status_waiting))
                                    .text_size(px(9.))
                                    .text_color(rgb(t.bg_canvas))
                                    .child(dirty.to_string()),
                            )
                        }),
                )
            })
            .child(
                icon_button("tb-settings", "⚙", false, t)
                    .on_click(cx.listener(|this, _, _, cx| this.command(AppCommand::Settings, cx))),
            )
            .child(div().w_2().flex_shrink_0())
    }
}
