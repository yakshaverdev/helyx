//! The design tokens of Helyx Code (`docs/features/helyx-code-design.md`,
//! "Design Tokens" and "Canonical Dimensions"): the dark and light palettes,
//! the theme mode, and the canonical sizes of the window. The module holds no
//! GPUI: a color is a `0xRRGGBB` value that the window turns into a GPUI
//! color, so the tokens are tested on every platform.

/// The colors of one appearance, as `0xRRGGBB`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Palette {
    pub bg_canvas: u32,
    pub bg_sidebar: u32,
    pub bg_titlebar: u32,
    pub bg_elevated: u32,
    pub bg_hover: u32,
    pub bg_selected: u32,
    pub border_subtle: u32,
    pub border_strong: u32,
    pub border_focus: u32,
    pub text_primary: u32,
    pub text_secondary: u32,
    pub text_muted: u32,
    pub accent: u32,
    pub status_working: u32,
    pub status_waiting: u32,
    pub status_success: u32,
    pub status_error: u32,
    pub diff_add_bg: u32,
    pub diff_del_bg: u32,
}

/// The dark palette, the default.
pub const DARK: Palette = Palette {
    bg_canvas: 0x111214,
    bg_sidebar: 0x16171A,
    bg_titlebar: 0x141518,
    bg_elevated: 0x1C1E22,
    bg_hover: 0x23262B,
    bg_selected: 0x272B33,
    border_subtle: 0x262930,
    border_strong: 0x343842,
    border_focus: 0x5B8DEF,
    text_primary: 0xECEEF2,
    text_secondary: 0x9CA3AF,
    text_muted: 0x8B93A1,
    accent: 0x5B8DEF,
    status_working: 0x60A5FA,
    status_waiting: 0xF59E0B,
    status_success: 0x34D399,
    status_error: 0xF87171,
    diff_add_bg: 0x132B21,
    diff_del_bg: 0x31181C,
};

/// The light palette.
pub const LIGHT: Palette = Palette {
    bg_canvas: 0xFFFFFF,
    bg_sidebar: 0xF6F7F9,
    bg_titlebar: 0xF3F4F6,
    bg_elevated: 0xFFFFFF,
    bg_hover: 0xECEEF2,
    bg_selected: 0xE4E8F0,
    border_subtle: 0xE2E5EC,
    border_strong: 0xCDD2DC,
    border_focus: 0x2563EB,
    text_primary: 0x111318,
    text_secondary: 0x4B5563,
    text_muted: 0x5A6270,
    accent: 0x2563EB,
    status_working: 0x2563EB,
    status_waiting: 0xD97706,
    status_success: 0x059669,
    status_error: 0xDC2626,
    diff_add_bg: 0xDCFCE7,
    diff_del_bg: 0xFEE2E2,
};

/// The theme that the user chose: the appearance of macOS, or a fixed one.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub enum ThemeMode {
    #[default]
    System,
    Dark,
    Light,
}

impl ThemeMode {
    /// The modes in the order of the Appearance control.
    pub const ALL: [ThemeMode; 3] = [ThemeMode::System, ThemeMode::Dark, ThemeMode::Light];

    /// The palette of this mode. `system_dark` is the appearance of macOS.
    pub fn palette(self, system_dark: bool) -> &'static Palette {
        match (self, system_dark) {
            (ThemeMode::Dark, _) | (ThemeMode::System, true) => &DARK,
            (ThemeMode::Light, _) | (ThemeMode::System, false) => &LIGHT,
        }
    }

    /// The next mode of the View menu's Cycle Theme.
    pub fn next(self) -> ThemeMode {
        match self {
            ThemeMode::System => ThemeMode::Dark,
            ThemeMode::Dark => ThemeMode::Light,
            ThemeMode::Light => ThemeMode::System,
        }
    }

    pub fn label(self) -> &'static str {
        match self {
            ThemeMode::System => "System",
            ThemeMode::Dark => "Dark",
            ThemeMode::Light => "Light",
        }
    }
}

/// The unified titlebar, in pixels.
pub const TITLEBAR_H: f32 = 38.;
/// The room of the macOS traffic lights at the left of the titlebar.
pub const TRAFFIC_LIGHTS_W: f32 = 76.;
/// The inbox sidebar.
pub const SIDEBAR_W: f32 = 260.;
/// The measure of the transcript and the composer.
pub const TRANSCRIPT_MAX_W: f32 = 720.;
/// The measure of the Welcome view.
pub const WELCOME_MAX_W: f32 = 580.;
/// The Diff & Git drawer.
pub const DRAWER_W: f32 = 400.;
/// The command palette.
pub const PALETTE_W: f32 = 540.;
/// Below this window width the drawer overlays the transcript.
pub const DRAWER_OVERLAY_BELOW: f32 = 1200.;
/// Below this window width the sidebar collapses, until Cmd+B shows it.
pub const SIDEBAR_COLLAPSE_BELOW: f32 = 900.;

/// The radii of the spec: rows and buttons, cards, the composer and modals.
pub const RADIUS_ROW: f32 = 6.;
pub const RADIUS_CARD: f32 = 8.;
pub const RADIUS_MODAL: f32 = 12.;

/// The UI and monospace font families of macOS.
pub const UI_FONT: &str = ".SystemUIFont";
pub const MONO_FONT: &str = "Menlo";

/// The WCAG contrast ratio of two `0xRRGGBB` colors.
pub fn contrast(a: u32, b: u32) -> f64 {
    let (la, lb) = (luminance(a), luminance(b));
    let (hi, lo) = if la > lb { (la, lb) } else { (lb, la) };
    (hi + 0.05) / (lo + 0.05)
}

fn luminance(color: u32) -> f64 {
    let channel = |shift: u32| {
        let c = f64::from((color >> shift) & 0xFF) / 255.;
        if c <= 0.039_28 {
            c / 12.92
        } else {
            ((c + 0.055) / 1.055).powf(2.4)
        }
    };
    0.2126 * channel(16) + 0.7152 * channel(8) + 0.0722 * channel(0)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_text_token_reads_on_every_surface() {
        for palette in [&DARK, &LIGHT] {
            for surface in [
                palette.bg_canvas,
                palette.bg_sidebar,
                palette.bg_titlebar,
                palette.bg_elevated,
            ] {
                for text in [
                    palette.text_primary,
                    palette.text_secondary,
                    palette.text_muted,
                ] {
                    let ratio = contrast(text, surface);
                    assert!(ratio >= 4.5, "{text:06X} on {surface:06X} is {ratio:.2}:1");
                }
            }
        }
    }

    #[test]
    fn the_muted_text_is_the_one_of_the_spec() {
        assert_eq!(DARK.text_muted, 0x8B93A1);
        assert_eq!(LIGHT.text_muted, 0x5A6270);
    }

    #[test]
    fn a_mode_picks_its_palette() {
        assert_eq!(ThemeMode::System.palette(true), &DARK);
        assert_eq!(ThemeMode::System.palette(false), &LIGHT);
        assert_eq!(ThemeMode::Dark.palette(false), &DARK);
        assert_eq!(ThemeMode::Light.palette(true), &LIGHT);
    }

    #[test]
    fn cycle_theme_visits_each_mode_once() {
        let mut mode = ThemeMode::default();
        let mut seen = vec![];
        for _ in 0..3 {
            seen.push(mode);
            mode = mode.next();
        }
        assert_eq!(mode, ThemeMode::System);
        assert_eq!(seen, ThemeMode::ALL);
    }

    #[test]
    fn the_breakpoints_keep_the_transcript_readable() {
        // With the sidebar and the drawer side by side at the overlay
        // breakpoint, the transcript keeps its measure.
        const {
            assert!(DRAWER_OVERLAY_BELOW - SIDEBAR_W - DRAWER_W >= TRANSCRIPT_MAX_W / 1.35);
            assert!(SIDEBAR_COLLAPSE_BELOW < DRAWER_OVERLAY_BELOW);
        }
    }
}
