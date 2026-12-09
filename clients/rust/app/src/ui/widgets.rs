//! The small component kit of Helyx Code on GPUI 0.2.2
//! (`docs/features/helyx-code-design.md`, "Design Tokens"): buttons, icon
//! buttons, pills, badges, cards, a segmented control, dividers, the toast,
//! and the modal overlay. Each one draws with the tokens of a `Palette`; a
//! caller adds its own click. No blur, and no animation.

use gpui::{Div, ElementId, FontWeight, Stateful, div, prelude::*, px, rgb, rgba};
use helyx_desktop::theme::{MONO_FONT, Palette, RADIUS_CARD, RADIUS_MODAL, RADIUS_ROW};

/// The look of a button.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Tone {
    /// The one call to action of a surface.
    Primary,
    Secondary,
    Danger,
    /// No resting fill: a quiet action in a row.
    Ghost,
}

/// A text button of 28px.
pub fn button(
    id: impl Into<ElementId>,
    label: impl Into<gpui::SharedString>,
    tone: Tone,
    t: &Palette,
) -> Stateful<Div> {
    let (bg, fg, border, hover) = match tone {
        Tone::Primary => (t.accent, 0xFFFFFF, t.accent, t.border_focus),
        Tone::Secondary => (t.bg_elevated, t.text_primary, t.border_strong, t.bg_hover),
        Tone::Danger => (t.status_error, 0xFFFFFF, t.status_error, t.status_error),
        Tone::Ghost => (t.bg_canvas, t.text_secondary, t.bg_canvas, t.bg_hover),
    };
    let base = div()
        .id(id)
        .h(px(28.))
        .px_3()
        .flex()
        .flex_shrink_0()
        .items_center()
        .justify_center()
        .rounded(px(RADIUS_ROW))
        .border_1()
        .border_color(rgb(border))
        .text_size(px(13.))
        .font_weight(FontWeight::MEDIUM)
        .text_color(rgb(fg))
        .cursor_pointer()
        .child(label.into());
    match tone {
        // A ghost button takes the surface that it sits on.
        Tone::Ghost => base
            .border_color(rgba(0))
            .hover(move |s| s.bg(rgb(hover)).text_color(rgb(fg))),
        _ => base.bg(rgb(bg)).hover(move |s| s.bg(rgb(hover))),
    }
}

/// A square icon button of 26px with a glyph; `active` marks a toggled pane.
pub fn icon_button(
    id: impl Into<ElementId>,
    glyph: &str,
    active: bool,
    t: &Palette,
) -> Stateful<Div> {
    let hover = t.bg_hover;
    div()
        .id(id)
        .size(px(26.))
        .flex()
        .flex_shrink_0()
        .items_center()
        .justify_center()
        .rounded(px(RADIUS_ROW))
        .text_size(px(14.))
        .text_color(rgb(if active {
            t.text_primary
        } else {
            t.text_secondary
        }))
        .when(active, |d| d.bg(rgb(t.bg_selected)))
        .cursor_pointer()
        .hover(move |s| s.bg(rgb(hover)))
        .child(glyph.to_owned())
}

/// A compact rounded pill, such as a control of the composer.
pub fn pill(
    id: impl Into<ElementId>,
    label: impl Into<gpui::SharedString>,
    t: &Palette,
) -> Stateful<Div> {
    let hover = t.bg_hover;
    div()
        .id(id)
        .h(px(24.))
        .px_2()
        .flex()
        .flex_shrink_0()
        .items_center()
        .gap_1()
        .rounded_full()
        .border_1()
        .border_color(rgb(t.border_subtle))
        .text_size(px(12.))
        .text_color(rgb(t.text_secondary))
        .cursor_pointer()
        .hover(move |s| s.bg(rgb(hover)))
        .child(label.into())
}

/// A small label in a color of its own, such as a count.
pub fn badge(text: impl Into<gpui::SharedString>, color: u32, t: &Palette) -> Div {
    div()
        .px(px(6.))
        .flex_shrink_0()
        .rounded_full()
        .bg(rgb(t.bg_hover))
        .text_size(px(11.))
        .text_color(rgb(color))
        .child(text.into())
}

/// A static status dot of 8px.
pub fn dot(color: u32) -> Div {
    div()
        .size(px(8.))
        .flex_shrink_0()
        .rounded_full()
        .bg(rgb(color))
}

/// An elevated card with a hairline border.
pub fn card(t: &Palette) -> Div {
    div()
        .flex()
        .flex_col()
        .gap_2()
        .p_4()
        .bg(rgb(t.bg_elevated))
        .border_1()
        .border_color(rgb(t.border_subtle))
        .rounded(px(RADIUS_CARD))
}

/// The track of a segmented control; its segments are `segment`s.
pub fn segmented(t: &Palette) -> Div {
    div()
        .flex()
        .flex_shrink_0()
        .p(px(2.))
        .gap(px(2.))
        .rounded(px(RADIUS_ROW))
        .bg(rgb(t.bg_hover))
}

/// One segment of a segmented control.
pub fn segment(
    id: impl Into<ElementId>,
    label: impl Into<gpui::SharedString>,
    selected: bool,
    t: &Palette,
) -> Stateful<Div> {
    div()
        .id(id)
        .h(px(22.))
        .px_3()
        .flex()
        .items_center()
        .rounded(px(4.))
        .text_size(px(12.))
        .cursor_pointer()
        .text_color(rgb(if selected {
            t.text_primary
        } else {
            t.text_secondary
        }))
        .when(selected, |d| d.bg(rgb(t.bg_elevated)).shadow_sm())
        .child(label.into())
}

/// A 1px horizontal hairline.
pub fn divider(t: &Palette) -> Div {
    div()
        .h(px(1.))
        .w_full()
        .flex_shrink_0()
        .bg(rgb(t.border_subtle))
}

/// The floating toast pill; the caller places it and adds its action.
pub fn toast(text: impl Into<gpui::SharedString>, t: &Palette) -> Div {
    div()
        .flex()
        .items_center()
        .gap_2()
        .px_3()
        .py_2()
        .rounded_full()
        .bg(rgb(t.bg_elevated))
        .border_1()
        .border_color(rgb(t.border_strong))
        .shadow_lg()
        .text_size(px(12.))
        .text_color(rgb(t.text_primary))
        .child(text.into())
}

/// The scrim of a modal, over the whole window; it takes every click below
/// it, and the modal is its child.
pub fn modal_overlay(id: impl Into<ElementId>) -> Stateful<Div> {
    div()
        .id(id)
        .absolute()
        .top_0()
        .left_0()
        .size_full()
        .flex()
        .flex_col()
        .items_center()
        .bg(rgba(0x0000_0059))
        .occlude()
}

/// The panel of a modal: elevated, 12px radius, with a shadow.
pub fn modal(t: &Palette) -> Div {
    div()
        .flex()
        .flex_col()
        .bg(rgb(t.bg_elevated))
        .border_1()
        .border_color(rgb(t.border_strong))
        .rounded(px(RADIUS_MODAL))
        .shadow_lg()
        .overflow_hidden()
}

/// A keyboard shortcut hint.
pub fn kbd(keys: &str, t: &Palette) -> Div {
    div()
        .flex_shrink_0()
        .text_size(px(11.))
        .text_color(rgb(t.text_muted))
        .child(keys.to_owned())
}

/// The quiet label above a group of rows.
pub fn section_label(text: impl Into<gpui::SharedString>, t: &Palette) -> Div {
    div()
        .text_size(px(11.))
        .font_weight(FontWeight::MEDIUM)
        .text_color(rgb(t.text_muted))
        .child(text.into())
}

/// Monospace text in a quiet box, such as a command to copy.
pub fn code(text: impl Into<gpui::SharedString>, t: &Palette) -> Div {
    div()
        .px_2()
        .py_1()
        .rounded(px(RADIUS_ROW))
        .bg(rgb(t.bg_canvas))
        .border_1()
        .border_color(rgb(t.border_subtle))
        .font_family(MONO_FONT)
        .text_size(px(12.))
        .text_color(rgb(t.text_primary))
        .child(text.into())
}

/// Secondary text of `size`.
pub fn secondary(text: impl Into<gpui::SharedString>, size: f32, t: &Palette) -> Div {
    div()
        .text_size(px(size))
        .text_color(rgb(t.text_secondary))
        .child(text.into())
}

/// Muted text of `size`.
pub fn muted(text: impl Into<gpui::SharedString>, size: f32, t: &Palette) -> Div {
    div()
        .text_size(px(size))
        .text_color(rgb(t.text_muted))
        .child(text.into())
}
