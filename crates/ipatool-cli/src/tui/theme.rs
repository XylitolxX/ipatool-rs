use ratatui::style::{Color, Modifier, Style};

/// Terminal color capability tier detected from the runtime environment.
///
/// Pre-macOS 26 `Terminal.app` (`TERM_PROGRAM=Apple_Terminal`, `TERM_PROGRAM_VERSION < 465`) and
/// GNU `screen` do not support 24-bit `Color::Rgb` escapes (`38;2;R;G;B` / `48;2;R;G;B`) and
/// misparse their channel bytes as separate SGR codes (for example `37` / `47` white
/// foreground/background overlays on top of `Terminal.app`'s white "Basic" profile). Selecting a
/// [`Theme`] matching the terminal's [`ColorProfile`] keeps the TUI crisp and legible across
/// TrueColor terminals, 256-color terminals, native-palette 16-color terminals, and `NO_COLOR`
/// environments.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ColorProfile {
    /// `NO_COLOR` (non-empty), `CLICOLOR=0`, monochrome `TERM` (`dumb`, `vt100`, `vt220`, `vt52`),
    /// or `IPATOOL_COLOR=none`: text modifiers only, zero ANSI colors.
    NoColor,
    /// Native-palette 16-color mode inheriting the terminal's default foreground/background
    /// (`TERM=xterm`, `linux`, or `IPATOOL_COLOR=16`). Note: `crossterm` emits named ANSI colors
    /// as `38;5;0..15`, so this tier adapts to light/dark terminal themes via palette inheritance
    /// rather than avoiding indexed SGR syntax.
    Ansi16,
    /// 256-color fixed xterm palette (`16..=255`) safe on both light and dark terminal profiles
    /// (pre-macOS 26 `Terminal.app`, `nsterm`, `screen-256color`, `tmux-256color`,
    /// `rxvt-unicode-256color`, SSH sessions with `TERM=xterm-256color`, or `IPATOOL_COLOR=256`).
    Ansi256,
    /// 24-bit TrueColor (`COLORTERM=truecolor|24bit`, Ghostty, iTerm2, WezTerm, Kitty,
    /// Windows Terminal / ConPTY, macOS 26+ `Terminal.app`, or `IPATOOL_COLOR=truecolor`).
    TrueColor,
}

/// First macOS `Terminal.app` `CFBundleVersion` with 24-bit TrueColor support (macOS 26 Tahoe).
const APPLE_TERMINAL_TRUECOLOR_MIN_VERSION: u32 = 465;

impl ColorProfile {
    /// Detects the active terminal's color capability from process environment variables.
    pub fn detect() -> Self {
        Self::detect_from(|key| std::env::var(key).ok(), cfg!(windows))
    }

    /// Parses an explicit override value from `IPATOOL_COLOR`.
    /// Returns `None` for `"auto"` or unrecognized values so detection proceeds normally.
    pub fn parse_override(raw: &str) -> Option<Self> {
        match raw.trim().to_ascii_lowercase().as_str() {
            "none" | "off" | "0" => Some(Self::NoColor),
            "16" | "ansi16" => Some(Self::Ansi16),
            "256" | "ansi256" => Some(Self::Ansi256),
            "truecolor" | "24bit" => Some(Self::TrueColor),
            _ => None,
        }
    }

    pub(crate) fn detect_from<F>(mut get_var: F, is_windows: bool) -> Self
    where
        F: FnMut(&str) -> Option<String>,
    {
        let mut non_empty = |key: &str| -> Option<String> {
            get_var(key)
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
        };

        // 1. Explicit user override (`IPATOOL_COLOR`) wins first.
        if let Some(profile) = non_empty("IPATOOL_COLOR").and_then(|val| Self::parse_override(&val))
        {
            return profile;
        }

        let term = non_empty("TERM");
        let term_lower = term.as_deref().map(str::to_ascii_lowercase);
        if matches!(
            term_lower.as_deref(),
            Some("dumb" | "vt100" | "vt220" | "vt52")
        ) {
            return Self::NoColor;
        }

        // 2. Per https://no-color.org/, a non-empty `NO_COLOR` disables ANSI color output
        //    unless `CLICOLOR_FORCE` explicitly forces color on.
        let clicolor_forced = non_empty("CLICOLOR_FORCE").is_some_and(|v| v != "0");
        if !clicolor_forced {
            if non_empty("NO_COLOR").is_some() {
                return Self::NoColor;
            }
            if non_empty("CLICOLOR").as_deref() == Some("0") {
                return Self::NoColor;
            }
        }

        let colorterm = non_empty("COLORTERM").map(|s| s.to_ascii_lowercase());
        let term_program = non_empty("TERM_PROGRAM").map(|s| s.to_ascii_lowercase());
        let term_program_version = non_empty("TERM_PROGRAM_VERSION");

        let colorterm_is_truecolor = matches!(colorterm.as_deref(), Some("truecolor" | "24bit"));
        let term_is_direct = term_lower.as_deref().is_some_and(|t| {
            t.contains("-direct") || t.contains("24bit") || t.contains("truecolor")
        });
        let term_is_256 = term_lower
            .as_deref()
            .is_some_and(|t| t.contains("256color") || t.contains("256colour"));
        let term_is_nsterm = term_lower
            .as_deref()
            .is_some_and(|t| t == "nsterm" || t.starts_with("nsterm-") || t.starts_with("nsterm+"));

        // 3. Handle multiplexers and terminals known to misparse 24-bit RGB escapes BEFORE
        //    checking outer `TERM_PROGRAM` or leaked `COLORTERM`.

        let in_tmux = non_empty("TMUX").is_some()
            || term_lower
                .as_deref()
                .is_some_and(|t| t == "tmux" || t.starts_with("tmux-"));

        // GNU screen drops/misparses 24-bit RGB unless running a `-direct` terminfo.
        // Check `STY` first (covers GNU screen nested inside tmux), and only match `TERM=screen*`
        // when not inside tmux (where `default-terminal` is commonly `screen-256color`).
        let in_screen = non_empty("STY").is_some()
            || (!in_tmux
                && term_lower.as_deref().is_some_and(|t| {
                    t == "screen" || t.starts_with("screen.") || t.starts_with("screen-")
                }));
        if in_screen && !term_is_direct {
            return if term_is_256 {
                Self::Ansi256
            } else {
                Self::Ansi16
            };
        }

        // Inside tmux, tmux's own VT parser handles `38;2` (passing through when Tc/RGB is active
        // or quantizing to 256-color otherwise). Require explicit truecolor advertisement rather
        // than trusting an inherited outer `TERM_PROGRAM`.
        if in_tmux {
            if colorterm_is_truecolor || term_is_direct {
                return Self::TrueColor;
            }
            return if term_is_256 {
                Self::Ansi256
            } else {
                Self::Ansi16
            };
        }

        // macOS built-in `Terminal.app`: pre-macOS 26 (`CFBundleVersion < 465`) does not support
        // 24-bit `38;2;R;G;B` / `48;2;R;G;B` escapes and misparses channel values as SGR codes.
        // macOS 26+ exports `COLORTERM=truecolor` when DirectColor is enabled.
        if term_program.as_deref() == Some("apple_terminal") {
            let supports_truecolor = term_program_version
                .as_deref()
                .and_then(parse_leading_major)
                .is_some_and(|ver| ver >= APPLE_TERMINAL_TRUECOLOR_MIN_VERSION);
            if supports_truecolor && (colorterm_is_truecolor || term_is_direct) {
                return Self::TrueColor;
            }
            return if term.is_none() || term_is_256 || term_is_direct || term_is_nsterm {
                Self::Ansi256
            } else {
                Self::Ansi16
            };
        }

        // `nsterm*` is macOS `Terminal.app`'s terminfo family (seen when `TERM_PROGRAM` is
        // stripped across `sudo`, `su`, or SSH). macOS `nsterm` defines 256 colors (`colors#256`),
        // and only `-direct` explicitly advertises 24-bit color.
        if term_is_nsterm {
            return if term_is_direct {
                Self::TrueColor
            } else {
                Self::Ansi256
            };
        }

        // Kernel VTs and classic 16-color emulators stay on 16 colors even if `COLORTERM` leaked.
        if term_lower
            .as_deref()
            .is_some_and(|t| matches!(t, "linux" | "cons25" | "ansi" | "xterm-color"))
        {
            return Self::Ansi16;
        }

        // 4. TrueColor indicators for modern terminals.
        if colorterm_is_truecolor || term_is_direct {
            return Self::TrueColor;
        }

        if term_lower.as_deref().is_some_and(|t| {
            matches!(
                t,
                "xterm-kitty"
                    | "alacritty"
                    | "xterm-ghostty"
                    | "ghostty"
                    | "wezterm"
                    | "foot"
                    | "foot-extra"
                    | "contour"
                    | "contour-latest"
                    | "rio"
            )
        }) {
            return Self::TrueColor;
        }

        if term_program.as_deref().is_some_and(|tp| {
            matches!(
                tp,
                "iterm.app"
                    | "wezterm"
                    | "ghostty"
                    | "vscode"
                    | "warpterminal"
                    | "hyper"
                    | "tabby"
                    | "rio"
                    | "alacritty"
                    | "kitty"
                    | "contour"
                    | "mintty"
                    | "zed"
            )
        }) {
            return Self::TrueColor;
        }

        if non_empty("WT_SESSION").is_some()
            || non_empty("KONSOLE_VERSION").is_some()
            || non_empty("KITTY_WINDOW_ID").is_some()
            || non_empty("GHOSTTY_RESOURCES_DIR").is_some()
            || non_empty("WEZTERM_EXECUTABLE").is_some()
            || non_empty("ALACRITTY_WINDOW_ID").is_some()
            || non_empty("DOMTERM").is_some()
            || non_empty("VTE_VERSION")
                .and_then(|v| v.parse::<u32>().ok())
                .is_some_and(|v| v >= 3600)
        {
            return Self::TrueColor;
        }

        if term_is_256 {
            return Self::Ansi256;
        }

        // Modern Windows 10/11 ConPTY supports 24-bit VT sequences when `TERM` is unset.
        if is_windows && term.is_none() {
            return Self::TrueColor;
        }

        Self::Ansi16
    }
}

fn parse_leading_major(version: &str) -> Option<u32> {
    let digits: String = version
        .trim()
        .chars()
        .take_while(char::is_ascii_digit)
        .collect();
    if digits.is_empty() {
        return None;
    }
    digits.parse::<u32>().ok()
}

// 24-bit TrueColor palette (Tokyo Night inspired).
const BG_BASE_RGB: Color = Color::Rgb(0x1A, 0x1B, 0x26);
const BG_SURFACE_RGB: Color = Color::Rgb(0x24, 0x25, 0x35);
const BG_OVERLAY_RGB: Color = Color::Rgb(0x2F, 0x30, 0x44);
const BORDER_DIM_RGB: Color = Color::Rgb(0x3A, 0x3B, 0x50);

const FG_RGB: Color = Color::Rgb(0xC8, 0xC8, 0xD4);
const FG_DIM_RGB: Color = Color::Rgb(0x88, 0x8B, 0xA0);
const FG_BRIGHT_RGB: Color = Color::Rgb(0xE8, 0xE8, 0xF0);

const ACCENT_RGB: Color = Color::Rgb(0x7C, 0x6B, 0xFF);
const SUCCESS_RGB: Color = Color::Rgb(0x12, 0xC7, 0x8F);
const WARNING_RGB: Color = Color::Rgb(0xE8, 0xC5, 0x47);
const ERROR_RGB: Color = Color::Rgb(0xFF, 0x57, 0x7D);
const HIGHLIGHT_RGB: Color = Color::Rgb(0xFF, 0x4F, 0xBF);

// Hand-tuned xterm-256 palette using strictly fixed indices `16..=255` (never `0..=15`, which
// terminal profiles remap unpredictably). Preserves dark-surface hierarchy and WCAG contrast on
// both light and dark terminal profiles (e.g. macOS Sequoia `Terminal.app` Basic / Clear Light / Pro).
const BG_BASE_256: Color = Color::Indexed(234); // #1c1c1c
const BG_SURFACE_256: Color = Color::Indexed(235); // #262626
const BG_OVERLAY_256: Color = Color::Indexed(236); // #303030
const BORDER_DIM_256: Color = Color::Indexed(240); // #585858

const FG_256: Color = Color::Indexed(252); // #d0d0d0
const FG_DIM_256: Color = Color::Indexed(246); // #949494
const FG_BRIGHT_256: Color = Color::Indexed(255); // #eeeeee

const ACCENT_FG_256: Color = Color::Indexed(105); // #8787ff
const ACCENT_BG_256: Color = Color::Indexed(62); // #5f5fd7
const TAB_ACTIVE_FG_256: Color = Color::Indexed(231); // #ffffff
const SUCCESS_256: Color = Color::Indexed(42); // #00d787
const WARNING_256: Color = Color::Indexed(221); // #ffd75f
const ERROR_256: Color = Color::Indexed(204); // #ff5f87
const HIGHLIGHT_256: Color = Color::Indexed(205); // #ff5faf

// Fixed xterm-256 black/white for QR codes: never remapped by terminal themes and safe on
// terminals that lack 24-bit RGB support.
const QR_DARK_256: Color = Color::Indexed(16);
const QR_LIGHT_256: Color = Color::Indexed(231);

/// Semantic TUI styles resolved for a concrete [`ColorProfile`].
///
/// All views read styles from `Theme` rather than raw `Color` constants so widgets cannot
/// accidentally emit unsupported ANSI escapes on lower-capability terminals.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct Theme {
    pub profile: ColorProfile,
    pub base: Style,
    pub surface: Style,
    pub tab_active: Style,
    pub tab_inactive: Style,
    pub table_header: Style,
    pub table_selected: Style,
    pub status_bar: Style,
    pub status_key: Style,
    pub status_desc: Style,
    pub input_active: Style,
    pub input_placeholder: Style,
    pub border_active: Style,
    pub border_dim: Style,
    pub progress_gauge: Style,
    pub error: Style,
    pub success: Style,
    pub success_bold: Style,
    pub warning: Style,
    pub label: Style,
    pub value: Style,
    pub title: Style,
    pub accent_bold: Style,
    pub qr_code: Style,
}

impl Theme {
    pub const TRUE_COLOR: Self = Self {
        profile: ColorProfile::TrueColor,
        base: Style::new().bg(BG_BASE_RGB).fg(FG_RGB),
        surface: Style::new().bg(BG_SURFACE_RGB).fg(FG_RGB),
        tab_active: Style::new()
            .bg(ACCENT_RGB)
            .fg(FG_BRIGHT_RGB)
            .add_modifier(Modifier::BOLD),
        tab_inactive: Style::new().bg(BG_BASE_RGB).fg(FG_DIM_RGB),
        table_header: Style::new().fg(ACCENT_RGB).add_modifier(Modifier::BOLD),
        table_selected: Style::new()
            .bg(BG_OVERLAY_RGB)
            .fg(HIGHLIGHT_RGB)
            .add_modifier(Modifier::BOLD),
        status_bar: Style::new().bg(BG_OVERLAY_RGB).fg(FG_RGB),
        status_key: Style::new()
            .bg(BG_OVERLAY_RGB)
            .fg(ACCENT_RGB)
            .add_modifier(Modifier::BOLD),
        status_desc: Style::new().bg(BG_OVERLAY_RGB).fg(FG_DIM_RGB),
        input_active: Style::new().bg(BG_SURFACE_RGB).fg(FG_BRIGHT_RGB),
        input_placeholder: Style::new().fg(FG_DIM_RGB),
        border_active: Style::new().fg(ACCENT_RGB),
        border_dim: Style::new().fg(BORDER_DIM_RGB),
        progress_gauge: Style::new().fg(SUCCESS_RGB).bg(BG_SURFACE_RGB),
        error: Style::new().fg(ERROR_RGB),
        success: Style::new().fg(SUCCESS_RGB),
        success_bold: Style::new().fg(SUCCESS_RGB).add_modifier(Modifier::BOLD),
        warning: Style::new().fg(WARNING_RGB),
        label: Style::new().fg(FG_DIM_RGB),
        value: Style::new().fg(FG_RGB),
        title: Style::new().fg(FG_BRIGHT_RGB).add_modifier(Modifier::BOLD),
        accent_bold: Style::new().fg(ACCENT_RGB).add_modifier(Modifier::BOLD),
        qr_code: Style::new().fg(QR_DARK_256).bg(QR_LIGHT_256),
    };

    pub const ANSI_256: Self = Self {
        profile: ColorProfile::Ansi256,
        base: Style::new().bg(BG_BASE_256).fg(FG_256),
        surface: Style::new().bg(BG_SURFACE_256).fg(FG_256),
        tab_active: Style::new()
            .bg(ACCENT_BG_256)
            .fg(TAB_ACTIVE_FG_256)
            .add_modifier(Modifier::BOLD),
        tab_inactive: Style::new().bg(BG_BASE_256).fg(FG_DIM_256),
        table_header: Style::new().fg(ACCENT_FG_256).add_modifier(Modifier::BOLD),
        table_selected: Style::new()
            .bg(BG_OVERLAY_256)
            .fg(HIGHLIGHT_256)
            .add_modifier(Modifier::BOLD),
        status_bar: Style::new().bg(BG_OVERLAY_256).fg(FG_256),
        status_key: Style::new()
            .bg(BG_OVERLAY_256)
            .fg(ACCENT_FG_256)
            .add_modifier(Modifier::BOLD),
        status_desc: Style::new().bg(BG_OVERLAY_256).fg(FG_DIM_256),
        input_active: Style::new().bg(BG_SURFACE_256).fg(FG_BRIGHT_256),
        input_placeholder: Style::new().fg(FG_DIM_256),
        border_active: Style::new().fg(ACCENT_FG_256),
        border_dim: Style::new().fg(BORDER_DIM_256),
        progress_gauge: Style::new().fg(SUCCESS_256).bg(BG_SURFACE_256),
        error: Style::new().fg(ERROR_256),
        success: Style::new().fg(SUCCESS_256),
        success_bold: Style::new().fg(SUCCESS_256).add_modifier(Modifier::BOLD),
        warning: Style::new().fg(WARNING_256),
        label: Style::new().fg(FG_DIM_256),
        value: Style::new().fg(FG_256),
        title: Style::new().fg(FG_BRIGHT_256).add_modifier(Modifier::BOLD),
        accent_bold: Style::new().fg(ACCENT_FG_256).add_modifier(Modifier::BOLD),
        qr_code: Style::new().fg(QR_DARK_256).bg(QR_LIGHT_256),
    };

    /// 16-color theme inheriting the terminal's native foreground/background so both light and
    /// dark terminal profiles remain high-contrast without hardcoded black/white fills.
    ///
    /// Avoids pairing `Modifier::BOLD` with `Cyan`/`Green`/`Yellow` (which `Terminal.app`'s
    /// default `BoldTextUsesBrightColors` promotes to bright neon colors unreadable on white)
    /// and resets span colors on `tab_active` / `table_selected` before `Modifier::REVERSED` so
    /// multi-span rows invert uniformly. QR codes retain fixed xterm-256 black/white (`16`/`231`)
    /// so theme-remapped 0..=15 colors never invert scanner contrast.
    pub const ANSI_16: Self = Self {
        profile: ColorProfile::Ansi16,
        base: Style::new(),
        surface: Style::new(),
        tab_active: Style::new()
            .fg(Color::Reset)
            .bg(Color::Reset)
            .add_modifier(Modifier::REVERSED)
            .add_modifier(Modifier::BOLD),
        tab_inactive: Style::new().add_modifier(Modifier::DIM),
        table_header: Style::new()
            .add_modifier(Modifier::BOLD)
            .add_modifier(Modifier::UNDERLINED),
        table_selected: Style::new()
            .fg(Color::Reset)
            .bg(Color::Reset)
            .add_modifier(Modifier::REVERSED)
            .add_modifier(Modifier::BOLD)
            .remove_modifier(Modifier::DIM),
        status_bar: Style::new()
            .fg(Color::Reset)
            .bg(Color::Reset)
            .add_modifier(Modifier::REVERSED),
        status_key: Style::new().add_modifier(Modifier::BOLD),
        status_desc: Style::new(),
        input_active: Style::new().add_modifier(Modifier::BOLD),
        input_placeholder: Style::new().add_modifier(Modifier::DIM),
        border_active: Style::new().fg(Color::Cyan),
        border_dim: Style::new().add_modifier(Modifier::DIM),
        progress_gauge: Style::new().fg(Color::Green),
        error: Style::new().fg(Color::Red).add_modifier(Modifier::BOLD),
        success: Style::new().fg(Color::Green),
        success_bold: Style::new().fg(Color::Green),
        warning: Style::new().fg(Color::Yellow),
        label: Style::new().add_modifier(Modifier::DIM),
        value: Style::new(),
        title: Style::new().add_modifier(Modifier::BOLD),
        accent_bold: Style::new().add_modifier(Modifier::BOLD),
        qr_code: Style::new().fg(QR_DARK_256).bg(QR_LIGHT_256),
    };

    /// Monochrome theme using only ANSI text attributes (`BOLD`, `DIM`, `REVERSED`, `UNDERLINED`).
    pub const NO_COLOR: Self = Self {
        profile: ColorProfile::NoColor,
        base: Style::new(),
        surface: Style::new(),
        tab_active: Style::new()
            .add_modifier(Modifier::REVERSED)
            .add_modifier(Modifier::BOLD),
        tab_inactive: Style::new().add_modifier(Modifier::DIM),
        table_header: Style::new()
            .add_modifier(Modifier::BOLD)
            .add_modifier(Modifier::UNDERLINED),
        table_selected: Style::new()
            .add_modifier(Modifier::REVERSED)
            .add_modifier(Modifier::BOLD)
            .remove_modifier(Modifier::DIM),
        status_bar: Style::new().add_modifier(Modifier::REVERSED),
        status_key: Style::new().add_modifier(Modifier::BOLD),
        status_desc: Style::new(),
        input_active: Style::new().add_modifier(Modifier::BOLD),
        input_placeholder: Style::new().add_modifier(Modifier::DIM),
        border_active: Style::new().add_modifier(Modifier::BOLD),
        border_dim: Style::new().add_modifier(Modifier::DIM),
        progress_gauge: Style::new().add_modifier(Modifier::BOLD),
        error: Style::new().add_modifier(Modifier::BOLD),
        success: Style::new(),
        success_bold: Style::new().add_modifier(Modifier::BOLD),
        warning: Style::new().add_modifier(Modifier::BOLD),
        label: Style::new().add_modifier(Modifier::DIM),
        value: Style::new(),
        title: Style::new().add_modifier(Modifier::BOLD),
        accent_bold: Style::new().add_modifier(Modifier::BOLD),
        qr_code: Style::new(),
    };

    pub const fn for_profile(profile: ColorProfile) -> Self {
        match profile {
            ColorProfile::NoColor => Self::NO_COLOR,
            ColorProfile::Ansi16 => Self::ANSI_16,
            ColorProfile::Ansi256 => Self::ANSI_256,
            ColorProfile::TrueColor => Self::TRUE_COLOR,
        }
    }

    pub fn detect() -> Self {
        Self::for_profile(ColorProfile::detect())
    }

    /// Synchronizes Crossterm's process-wide color gate with this theme's [`ColorProfile`] so
    /// explicit overrides (`IPATOOL_COLOR`, `CLICOLOR_FORCE`, `CLICOLOR=0`) behave deterministically.
    pub fn sync_crossterm_color_policy(&self) {
        crossterm::style::force_color_output(self.profile != ColorProfile::NoColor);
    }
}

#[cfg(test)]
mod tests {
    use std::collections::HashMap;

    use super::*;

    fn detect(vars: &[(&str, &str)], is_windows: bool) -> ColorProfile {
        let map: HashMap<&str, &str> = vars.iter().copied().collect();
        ColorProfile::detect_from(|k| map.get(k).map(|v| (*v).to_string()), is_windows)
    }

    fn all_theme_styles(t: &Theme) -> [Style; 23] {
        [
            t.base,
            t.surface,
            t.tab_active,
            t.tab_inactive,
            t.table_header,
            t.table_selected,
            t.status_bar,
            t.status_key,
            t.status_desc,
            t.input_active,
            t.input_placeholder,
            t.border_active,
            t.border_dim,
            t.progress_gauge,
            t.error,
            t.success,
            t.success_bold,
            t.warning,
            t.label,
            t.value,
            t.title,
            t.accent_bold,
            t.qr_code,
        ]
    }

    #[test]
    fn detects_apple_terminal_versions_nsterm_rxvt_and_modern_terminals() {
        // macOS Sequoia Terminal.app (version 455) or missing version must never emit 24-bit RGB,
        // even if dotfiles export COLORTERM=truecolor.
        assert_eq!(
            detect(
                &[
                    ("TERM", "xterm-256color"),
                    ("TERM_PROGRAM", "Apple_Terminal"),
                    ("TERM_PROGRAM_VERSION", "455"),
                ],
                false
            ),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "xterm-256color"),
                    ("TERM_PROGRAM", "Apple_Terminal"),
                    ("TERM_PROGRAM_VERSION", "455.1"),
                    ("COLORTERM", "truecolor"),
                ],
                false
            ),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "xterm-256color"),
                    ("TERM_PROGRAM", "Apple_Terminal"),
                    ("COLORTERM", "truecolor"),
                ],
                false
            ),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "xterm"),
                    ("TERM_PROGRAM", "Apple_Terminal"),
                    ("TERM_PROGRAM_VERSION", "455"),
                ],
                false
            ),
            ColorProfile::Ansi16
        );
        // `nsterm*` terminfo family defines 256 colors on macOS (`infocmp nsterm` -> colors#256).
        assert_eq!(
            detect(
                &[
                    ("TERM", "nsterm"),
                    ("TERM_PROGRAM", "Apple_Terminal"),
                    ("TERM_PROGRAM_VERSION", "455"),
                ],
                false
            ),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(&[("TERM", "nsterm"), ("COLORTERM", "truecolor")], false),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(
                &[("TERM", "nsterm-256color"), ("COLORTERM", "truecolor")],
                false
            ),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(&[("TERM", "nsterm-direct")], false),
            ColorProfile::TrueColor
        );
        // Stock `rxvt-unicode` (COLORTERM=rxvt-xpm) stays on Ansi256; patched truecolor urxvt works.
        assert_eq!(
            detect(
                &[("TERM", "rxvt-unicode-256color"), ("COLORTERM", "rxvt-xpm"),],
                false
            ),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "rxvt-unicode-256color"),
                    ("COLORTERM", "truecolor"),
                ],
                false
            ),
            ColorProfile::TrueColor
        );
        // macOS 26 Tahoe+ Terminal.app with COLORTERM=truecolor supports 24-bit color regardless
        // of TERM declaration (`xterm-256color`, `nsterm`, or `xterm`); without COLORTERM it falls
        // back safely to 256-color.
        assert_eq!(
            detect(
                &[
                    ("TERM", "xterm-256color"),
                    ("TERM_PROGRAM", "Apple_Terminal"),
                    ("TERM_PROGRAM_VERSION", "465"),
                    ("COLORTERM", "truecolor"),
                ],
                false
            ),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "nsterm"),
                    ("TERM_PROGRAM", "Apple_Terminal"),
                    ("TERM_PROGRAM_VERSION", "488"),
                    ("COLORTERM", "truecolor"),
                ],
                false
            ),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "xterm"),
                    ("TERM_PROGRAM", "Apple_Terminal"),
                    ("TERM_PROGRAM_VERSION", "488"),
                    ("COLORTERM", "truecolor"),
                ],
                false
            ),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "xterm-256color"),
                    ("TERM_PROGRAM", "Apple_Terminal"),
                    ("TERM_PROGRAM_VERSION", "488"),
                ],
                false
            ),
            ColorProfile::Ansi256
        );
        // Plain SSH / xterm-256color without COLORTERM stays safely on 256 colors.
        assert_eq!(
            detect(&[("TERM", "xterm-256color")], false),
            ColorProfile::Ansi256
        );
        // Modern truecolor terminals.
        assert_eq!(
            detect(
                &[("TERM", "xterm-256color"), ("COLORTERM", "truecolor")],
                false
            ),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(&[("TERM", "xterm-256color"), ("COLORTERM", "24bit")], false),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(
                &[("TERM", "xterm-256color"), ("TERM_PROGRAM", "iTerm.app")],
                false
            ),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(&[("TERM", "xterm-ghostty")], false),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(
                &[("GHOSTTY_RESOURCES_DIR", "/Applications/Ghostty.app")],
                false
            ),
            ColorProfile::TrueColor
        );
        // Windows ConPTY and Windows Terminal.
        assert_eq!(detect(&[], true), ColorProfile::TrueColor);
        assert_eq!(
            detect(&[("WT_SESSION", "abc")], true),
            ColorProfile::TrueColor
        );
        assert_eq!(detect(&[("TERM", "xterm")], true), ColorProfile::Ansi16);
    }

    #[test]
    fn respects_explicit_override_screen_tmux_basic_term_clicolor_and_no_color() {
        // Explicit IPATOOL_COLOR overrides everything; `auto` falls through to auto-detection.
        assert_eq!(
            detect(
                &[
                    ("IPATOOL_COLOR", "16"),
                    ("COLORTERM", "truecolor"),
                    ("TERM_PROGRAM", "Ghostty"),
                ],
                false
            ),
            ColorProfile::Ansi16
        );
        assert_eq!(
            detect(
                &[("IPATOOL_COLOR", "256"), ("COLORTERM", "truecolor")],
                false
            ),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(
                &[("IPATOOL_COLOR", "none"), ("COLORTERM", "truecolor")],
                false
            ),
            ColorProfile::NoColor
        );
        assert_eq!(
            detect(&[("IPATOOL_COLOR", "truecolor"), ("NO_COLOR", "1")], false),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(
                &[("IPATOOL_COLOR", "auto"), ("COLORTERM", "truecolor")],
                false
            ),
            ColorProfile::TrueColor
        );

        // GNU screen drops 24-bit RGB even if outer TERM_PROGRAM / COLORTERM leaked
        // (including GNU screen nested inside tmux via STY).
        assert_eq!(
            detect(
                &[
                    ("TERM", "screen-256color"),
                    ("STY", "1234.pts-0.host"),
                    ("TERM_PROGRAM", "iTerm.app"),
                    ("COLORTERM", "truecolor"),
                ],
                false
            ),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "screen-256color"),
                    ("STY", "1234.pts-0.host"),
                    ("TMUX", "/tmp/tmux-501/default,1,0"),
                    ("COLORTERM", "truecolor"),
                ],
                false
            ),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(&[("TERM", "screen"), ("COLORTERM", "truecolor")], false),
            ColorProfile::Ansi16
        );
        // tmux with common `TERM=screen-256color` / `screen` must NOT be misclassified as screen,
        // and tmux takes precedence over an inherited outer `TERM_PROGRAM=Apple_Terminal`.
        assert_eq!(
            detect(
                &[
                    ("TERM", "screen-256color"),
                    ("TMUX", "/tmp/tmux-501/default,1,0"),
                    ("COLORTERM", "truecolor"),
                ],
                false
            ),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "screen-256color"),
                    ("TMUX", "/tmp/tmux-501/default,1,0"),
                ],
                false
            ),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "screen"),
                    ("TMUX", "/tmp/tmux-501/default,1,0"),
                    ("COLORTERM", "truecolor"),
                ],
                false
            ),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "tmux-direct"),
                    ("TMUX", "/tmp/tmux-501/default,1,0"),
                    ("TERM_PROGRAM", "Apple_Terminal"),
                    ("TERM_PROGRAM_VERSION", "455"),
                ],
                false
            ),
            ColorProfile::TrueColor
        );
        // tmux without explicit COLORTERM / -direct uses 256-color rather than outer TERM_PROGRAM.
        assert_eq!(
            detect(
                &[
                    ("TERM", "tmux-256color"),
                    ("TMUX", "/tmp/tmux-501/default,1,0"),
                    ("TERM_PROGRAM", "iTerm.app"),
                ],
                false
            ),
            ColorProfile::Ansi256
        );
        assert_eq!(
            detect(
                &[
                    ("TERM", "tmux-256color"),
                    ("TMUX", "/tmp/tmux-501/default,1,0"),
                    ("COLORTERM", "truecolor"),
                ],
                false
            ),
            ColorProfile::TrueColor
        );
        // Basic 16-color terminals guard against leaked COLORTERM; monochrome VT terms get NoColor;
        // cygwin stays 16-color by default but allows WT_SESSION / COLORTERM upgrades.
        assert_eq!(detect(&[("TERM", "xterm")], false), ColorProfile::Ansi16);
        assert_eq!(
            detect(&[("TERM", "linux"), ("COLORTERM", "truecolor")], false),
            ColorProfile::Ansi16
        );
        assert_eq!(detect(&[("TERM", "cygwin")], true), ColorProfile::Ansi16);
        assert_eq!(
            detect(&[("TERM", "cygwin"), ("WT_SESSION", "abc")], true),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(&[("TERM", "vt100"), ("COLORTERM", "truecolor")], false),
            ColorProfile::NoColor
        );
        assert_eq!(detect(&[("TERM", "vt220")], false), ColorProfile::NoColor);
        assert_eq!(detect(&[("TERM", "vt52")], false), ColorProfile::NoColor);
        assert_eq!(detect(&[("TERM", "dumb")], false), ColorProfile::NoColor);
        assert_eq!(
            detect(&[("COLORTERM", "truecolor"), ("NO_COLOR", "1")], false),
            ColorProfile::NoColor
        );
        assert_eq!(
            detect(
                &[
                    ("COLORTERM", "truecolor"),
                    ("NO_COLOR", "1"),
                    ("CLICOLOR_FORCE", "0"),
                ],
                false
            ),
            ColorProfile::NoColor
        );
        // Per no-color.org, empty NO_COLOR has no effect.
        assert_eq!(
            detect(&[("COLORTERM", "truecolor"), ("NO_COLOR", "")], false),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(
                &[
                    ("COLORTERM", "truecolor"),
                    ("NO_COLOR", "1"),
                    ("CLICOLOR_FORCE", "1"),
                ],
                false
            ),
            ColorProfile::TrueColor
        );
        assert_eq!(
            detect(&[("COLORTERM", "truecolor"), ("CLICOLOR", "0")], false),
            ColorProfile::NoColor
        );
        assert_eq!(
            detect(
                &[
                    ("COLORTERM", "truecolor"),
                    ("CLICOLOR", "0"),
                    ("CLICOLOR_FORCE", "1"),
                ],
                false
            ),
            ColorProfile::TrueColor
        );
    }

    #[test]
    fn theme_styles_strictly_obey_color_profile_bounds() {
        // Ansi256 must never emit Color::Rgb AND must never use remappable ANSI indices 0..=15.
        for style in all_theme_styles(&Theme::ANSI_256) {
            assert!(
                !matches!(style.fg, Some(Color::Rgb(_, _, _))),
                "Ansi256 fg must not emit Color::Rgb: {style:?}"
            );
            assert!(
                !matches!(style.bg, Some(Color::Rgb(_, _, _))),
                "Ansi256 bg must not emit Color::Rgb: {style:?}"
            );
            if let Some(Color::Indexed(idx)) = style.fg {
                assert!(
                    idx >= 16,
                    "Ansi256 fg must avoid theme-remapped 0..=15 index {idx}: {style:?}"
                );
            }
            if let Some(Color::Indexed(idx)) = style.bg {
                assert!(
                    idx >= 16,
                    "Ansi256 bg must avoid theme-remapped 0..=15 index {idx}: {style:?}"
                );
            }
        }

        // Ansi16 uses only native 16-color palette, except QR codes which pin fixed xterm-256
        // black/white (16/231) so theme-remapped 0..=15 colors never invert scanner contrast.
        for style in all_theme_styles(&Theme::ANSI_16) {
            if style == Theme::ANSI_16.qr_code {
                assert_eq!(style.fg, Some(QR_DARK_256));
                assert_eq!(style.bg, Some(QR_LIGHT_256));
                continue;
            }
            assert!(
                !matches!(style.fg, Some(Color::Rgb(_, _, _) | Color::Indexed(_))),
                "Ansi16 fg must use only basic ANSI colors: {style:?}"
            );
            assert!(
                !matches!(style.bg, Some(Color::Rgb(_, _, _) | Color::Indexed(_))),
                "Ansi16 bg must use only basic ANSI colors: {style:?}"
            );
        }

        for style in all_theme_styles(&Theme::NO_COLOR) {
            assert_eq!(style.fg, None, "NoColor fg must be None: {style:?}");
            assert_eq!(style.bg, None, "NoColor bg must be None: {style:?}");
        }
    }
}
