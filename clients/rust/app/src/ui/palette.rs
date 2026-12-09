//! The command palette (Cmd+K; `docs/features/helyx-code-design.md`,
//! "Command Palette"): a centered modal of 540px with its query, and the app
//! commands and the threads whose labels match it (`chrome::palette_entries`).

use gpui::{Context, Div, SharedString, div, prelude::*, px, rgb};
use helyx_desktop::chrome::{self, PaletteEntry};
use helyx_desktop::theme::{PALETTE_W, RADIUS_ROW};

use super::Desktop;
use super::widgets::{divider, kbd, modal, modal_overlay, muted};

/// The room of the entries before they scroll.
const LIST_HEIGHT: f32 = 360.;

impl Desktop {
    pub(super) fn palette_view(
        &self,
        query: &str,
        selected: usize,
        cx: &mut Context<Self>,
    ) -> gpui::Stateful<Div> {
        let t = self.t;
        let entries = chrome::palette_entries(query, &self.palette_threads());
        let empty = entries.is_empty();
        let rows: Vec<_> = (entries.into_iter().enumerate())
            .map(|(at, entry)| {
                let chosen = at == selected;
                let (glyph, keys) = match &entry {
                    PaletteEntry::Command(command) => ("›", command.keys()),
                    PaletteEntry::Thread { .. } => ("◦", ""),
                };
                let label = entry.label().to_owned();
                div()
                    .id(SharedString::from(format!("palette-{at}")))
                    .h(px(32.))
                    .px_3()
                    .flex()
                    .items_center()
                    .gap_3()
                    .rounded(px(RADIUS_ROW))
                    .cursor_pointer()
                    .when(chosen, |d| d.bg(rgb(t.bg_selected)))
                    .when(!chosen, |d| d.hover(move |s| s.bg(rgb(t.bg_hover))))
                    .child(muted(glyph, 13., t).w(px(12.)))
                    .child(
                        div()
                            .flex_1()
                            .min_w(px(0.))
                            .truncate()
                            .text_size(px(13.))
                            .child(label),
                    )
                    .child(kbd(keys, t))
                    .on_click(cx.listener(move |this, _, _, cx| {
                        this.run_entry(entry.clone(), cx);
                    }))
            })
            .collect();
        modal_overlay("palette-scrim")
            .pt(px(96.))
            .on_click(cx.listener(|this, _, _, cx| {
                this.overlay.close();
                cx.notify();
            }))
            .child(
                modal(t)
                    .id("palette")
                    .w(px(PALETTE_W))
                    .on_click(|_, _, cx| cx.stop_propagation())
                    .child(
                        div()
                            .h(px(44.))
                            .px_4()
                            .flex()
                            .items_center()
                            .gap_2()
                            .text_size(px(15.))
                            .child(muted("⌕", 15., t))
                            .child(match query.is_empty() {
                                true => div()
                                    .flex()
                                    .child(div().text_color(rgb(t.border_focus)).child("▏"))
                                    .child(
                                        div()
                                            .text_color(rgb(t.text_muted))
                                            .child("Search threads and commands…"),
                                    ),
                                false => div()
                                    .flex()
                                    .child(query.to_owned())
                                    .child(div().text_color(rgb(t.border_focus)).child("▏")),
                            }),
                    )
                    .child(divider(t))
                    .child(
                        div()
                            .id("palette-list")
                            .max_h(px(LIST_HEIGHT))
                            .overflow_y_scroll()
                            .p_2()
                            .flex()
                            .flex_col()
                            .children(rows)
                            .when(empty, |d| d.child(muted("No match", 13., t).px_3().py_2())),
                    )
                    .child(divider(t))
                    .child(
                        div()
                            .px_4()
                            .py_2()
                            .flex()
                            .gap_3()
                            .child(kbd("↑↓ move", t))
                            .child(kbd("↩ open", t))
                            .child(kbd("esc close", t)),
                    ),
            )
    }
}
