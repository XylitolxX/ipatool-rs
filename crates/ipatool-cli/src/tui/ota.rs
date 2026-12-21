use qrcode::{Color as QrModule, EcLevel, QrCode};
use ratatui::Frame;
use ratatui::layout::{Alignment, Constraint, Layout, Rect};
use ratatui::style::Style;
use ratatui::text::{Line, Span};
use ratatui::widgets::{Block, Borders, Clear, Paragraph, Wrap};

use std::net::IpAddr;

use ipatool_core::ota::{OtaEvent, OtaServer, OtaSessionInfo, is_reflector_allowed_ipv4};

use super::format_bytes;
use super::theme::{ColorProfile, Theme};

const QUIET_ZONE: isize = 2;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RenderedQr {
    pub lines: Vec<String>,
    pub width: u16,
    pub height: u16,
}

impl RenderedQr {
    pub fn encode(data: &str) -> Result<Self, String> {
        let code = QrCode::with_error_correction_level(data.as_bytes(), EcLevel::L)
            .map_err(|e| format!("QR encode failed: {e}"))?;
        let n = code.width() as isize;
        let colors = code.to_colors();

        let is_dark = |x: isize, y: isize| -> bool {
            if x < 0 || y < 0 || x >= n || y >= n {
                false
            } else {
                colors[(y as usize) * (n as usize) + (x as usize)] == QrModule::Dark
            }
        };

        let min_coord = -QUIET_ZONE;
        let max_coord = n + QUIET_ZONE;
        let total_cols = (max_coord - min_coord) as usize;

        let mut lines = Vec::new();
        let mut y = min_coord;
        while y < max_coord {
            let mut row = String::with_capacity(total_cols * 3);
            for x in min_coord..max_coord {
                let top = is_dark(x, y);
                let bottom = if y + 1 < max_coord {
                    is_dark(x, y + 1)
                } else {
                    false
                };
                let ch = match (top, bottom) {
                    (true, true) => '█',
                    (true, false) => '▀',
                    (false, true) => '▄',
                    (false, false) => ' ',
                };
                row.push(ch);
            }
            lines.push(row);
            y += 2;
        }

        let height = lines.len() as u16;
        let width = total_cols as u16;
        Ok(Self {
            lines,
            width,
            height,
        })
    }

    /// Format QR code with ANSI black-on-white blocks appropriate for `profile`.
    ///
    /// Colored profiles (`TrueColor`, `Ansi256`, `Ansi16`) all use fixed xterm-256 black/white
    /// (`16`/`231`) so theme-remapped 0..=15 colors never invert scanner contrast; `NoColor`
    /// emits plain half-block characters with no ANSI escapes.
    pub fn to_ansi_string_for(&self, profile: ColorProfile) -> String {
        let mut out = String::new();
        for line in &self.lines {
            match profile {
                ColorProfile::TrueColor | ColorProfile::Ansi256 | ColorProfile::Ansi16 => {
                    out.push_str("  \x1b[38;5;16;48;5;231m");
                    out.push_str(line);
                    out.push_str("\x1b[0m\n");
                }
                ColorProfile::NoColor => {
                    out.push_str("  ");
                    out.push_str(line);
                    out.push('\n');
                }
            }
        }
        out
    }

    /// Format QR code with ANSI blocks matching the detected terminal color profile.
    pub fn to_ansi_string(&self) -> String {
        self.to_ansi_string_for(ColorProfile::detect())
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OtaUiStage {
    WaitingForScan,
    DeviceConnected,
    CaInstallPending,
    HttpsReady,
    ManifestFetched,
    Transferring {
        sent: u64,
        total: u64,
        bytes_per_sec: u64,
    },
    Completed {
        total: u64,
    },
}

#[derive(Debug)]
pub struct OtaUiState {
    pub server: OtaServer,
    pub qr: RenderedQr,
    pub stage: OtaUiStage,
    pub completed_count: usize,
    pub candidate_idx: usize,
}

impl OtaUiState {
    pub fn new(server: OtaServer) -> Result<Self, String> {
        let qr = RenderedQr::encode(&server.info().landing_url)?;
        Ok(Self {
            server,
            qr,
            stage: OtaUiStage::WaitingForScan,
            completed_count: 0,
            candidate_idx: 0,
        })
    }

    pub fn info(&self) -> &OtaSessionInfo {
        self.server.info()
    }

    pub fn active_landing_url(&self) -> String {
        let info = self.info();
        if let Some(cand) = info.candidates.get(self.candidate_idx) {
            info.landing_url_for_host(&cand.ip.to_string())
        } else {
            info.landing_url.clone()
        }
    }

    pub fn active_interface_name(&self) -> Option<&str> {
        let info = self.info();
        info.candidates
            .get(self.candidate_idx)
            .map(|c| c.interface.as_str())
            .or(info.interface.as_deref())
    }

    pub fn is_zero_ca_eligible(&self) -> bool {
        if !self.server.is_reflector_enabled() {
            return false;
        }
        let info = self.info();
        info.port >= 1024
            && info
                .candidates
                .get(self.candidate_idx)
                .is_some_and(|c| matches!(c.ip, IpAddr::V4(v4) if is_reflector_allowed_ipv4(v4)))
    }

    pub fn can_switch_interface(&self) -> bool {
        self.info().candidates.len() > 1
    }

    pub fn cycle_interface(&mut self) -> bool {
        let count = self.info().candidates.len();
        if count <= 1 {
            return false;
        }
        let next_idx = (self.candidate_idx + 1) % count;
        let next_url = {
            let info = self.info();
            info.landing_url_for_host(&info.candidates[next_idx].ip.to_string())
        };
        if let Ok(new_qr) = RenderedQr::encode(&next_url) {
            self.candidate_idx = next_idx;
            self.qr = new_qr;
            true
        } else {
            false
        }
    }

    pub fn apply_event(&mut self, event: OtaEvent) {
        match event {
            OtaEvent::LandingVisited => {
                if matches!(self.stage, OtaUiStage::WaitingForScan) {
                    self.stage = OtaUiStage::DeviceConnected;
                }
            }
            OtaEvent::CaDownloaded => {
                if !matches!(self.stage, OtaUiStage::Transferring { .. }) {
                    self.stage = OtaUiStage::CaInstallPending;
                }
            }
            OtaEvent::HttpsVerified => {
                if matches!(
                    self.stage,
                    OtaUiStage::WaitingForScan
                        | OtaUiStage::DeviceConnected
                        | OtaUiStage::CaInstallPending
                ) {
                    self.stage = OtaUiStage::HttpsReady;
                }
            }
            OtaEvent::ManifestRequested => {
                if !matches!(self.stage, OtaUiStage::Transferring { .. }) {
                    self.stage = OtaUiStage::ManifestFetched;
                }
            }
            OtaEvent::TransferStarted { total } => {
                self.stage = OtaUiStage::Transferring {
                    sent: 0,
                    total,
                    bytes_per_sec: 0,
                };
            }
            OtaEvent::TransferProgress {
                sent,
                total,
                bytes_per_sec,
            } => {
                if !matches!(self.stage, OtaUiStage::Completed { .. }) || sent < total {
                    self.stage = OtaUiStage::Transferring {
                        sent,
                        total,
                        bytes_per_sec,
                    };
                }
            }
            OtaEvent::TransferComplete { total } => {
                self.completed_count += 1;
                self.stage = OtaUiStage::Completed { total };
            }
        }
    }
}

pub fn render_ota_modal(f: &mut Frame, state: &OtaUiState, theme: &Theme) {
    let screen = f.area();
    let desired_w = (state.qr.width + 56)
        .max(76)
        .min(screen.width.saturating_sub(2));
    let desired_h = (state.qr.height + 6)
        .max(21)
        .min(screen.height.saturating_sub(2));

    let x = screen.x + screen.width.saturating_sub(desired_w) / 2;
    let y = screen.y + screen.height.saturating_sub(desired_h) / 2;
    let modal_area = Rect::new(x, y, desired_w, desired_h);

    f.render_widget(Clear, modal_area);
    render_ota_panel(f, state, modal_area, "Esc / q / i close", theme);
}

pub fn render_ota_fullscreen(f: &mut Frame, state: &OtaUiState, theme: &Theme) {
    let screen = f.area();
    let bg = Block::default().style(theme.base);
    f.render_widget(bg, screen);

    let pad_w = screen.width.saturating_sub(4).min(96);
    let pad_h = screen
        .height
        .saturating_sub(2)
        .min((state.qr.height + 8).max(23));
    let x = screen.x + screen.width.saturating_sub(pad_w) / 2;
    let y = screen.y + screen.height.saturating_sub(pad_h) / 2;
    let card_area = Rect::new(x, y, pad_w, pad_h);

    render_ota_panel(f, state, card_area, "q / Esc / Ctrl+C quit", theme);
}

pub fn render_ota_panel(
    f: &mut Frame,
    state: &OtaUiState,
    area: Rect,
    close_hint: &str,
    theme: &Theme,
) {
    let bottom_hint = if state.can_switch_interface() {
        format!(
            " {close_hint} · n switch IP ({}/{}) ",
            state.candidate_idx + 1,
            state.info().candidates.len()
        )
    } else {
        format!(" {close_hint} ")
    };

    let block = Block::default()
        .title(" Wireless OTA Install (itms-services) ")
        .title_style(theme.title)
        .title_bottom(
            Line::from(Span::styled(bottom_hint, theme.label)).alignment(Alignment::Center),
        )
        .borders(Borders::ALL)
        .border_style(theme.border_active)
        .style(theme.surface);

    let inner = block.inner(area);
    f.render_widget(block, area);

    if inner.width < 20 || inner.height < 6 {
        let url = state.active_landing_url();
        let fallback = Paragraph::new(url).alignment(Alignment::Center);
        f.render_widget(fallback, inner);
        return;
    }

    let can_show_qr = inner.width >= state.qr.width + 30 && inner.height > state.qr.height;

    if can_show_qr {
        let cols =
            Layout::horizontal([Constraint::Length(state.qr.width + 4), Constraint::Min(26)])
                .split(inner);

        render_qr_column(f, &state.qr, cols[0], theme);
        render_info_column(f, state, cols[1], theme);
    } else {
        render_info_column(f, state, inner, theme);
    }
}

fn render_qr_column(f: &mut Frame, qr: &RenderedQr, area: Rect, theme: &Theme) {
    let show_spacer = area.height >= qr.height + 2;
    let show_caption = area.height > qr.height;
    let total_v = qr.height + u16::from(show_spacer) + u16::from(show_caption);
    let top_pad = area.height.saturating_sub(total_v) / 2;

    let mut lines: Vec<Line<'static>> = Vec::with_capacity((top_pad + total_v) as usize);
    for _ in 0..top_pad {
        lines.push(Line::from(""));
    }

    for row in &qr.lines {
        lines.push(Line::from(Span::styled(row.clone(), theme.qr_code)));
    }

    if show_spacer {
        lines.push(Line::from(""));
    }
    if show_caption {
        lines.push(Line::from(Span::styled(
            "Scan with iPhone Camera",
            theme.label,
        )));
    }

    let p = Paragraph::new(lines).alignment(Alignment::Center);
    f.render_widget(p, area);
}

fn render_info_column(f: &mut Frame, state: &OtaUiState, area: Rect, theme: &Theme) {
    let info = state.info();
    let meta = &info.metadata;

    let version_str = match &meta.build_version {
        Some(b) if b != &meta.bundle_version => format!("{} ({b})", meta.bundle_version),
        _ => meta.bundle_version.clone(),
    };

    let mut lines = vec![
        Line::from(""),
        Line::from(Span::styled(format!(" {}", meta.display_name), theme.title)),
        Line::from(Span::styled(format!(" {}", meta.bundle_id), theme.label)),
        Line::from(""),
        kv_line(
            " Version",
            &format!("{version_str}  ·  {}", format_bytes(meta.file_size)),
            theme,
        ),
    ];

    if let Some(ref email) = meta.apple_id {
        lines.push(kv_line(" Apple ID", email, theme));
    } else if !meta.has_sinf {
        lines.push(kv_line(" Package", "Standard / Decrypted IPA", theme));
    }

    let mut url_spans = vec![
        Span::styled(" URL: ", theme.label),
        Span::styled(state.active_landing_url(), theme.accent_bold),
    ];
    if let Some(iface) = state.active_interface_name() {
        url_spans.push(Span::styled(format!("  [{iface}]"), theme.label));
    }
    lines.push(Line::from(url_spans));
    lines.push(Line::from(""));

    let (badge_text, badge_style) = stage_badge(&state.stage, theme);
    lines.push(Line::from(Span::styled(
        format!(" {badge_text}"),
        badge_style,
    )));

    match state.stage {
        OtaUiStage::Transferring {
            sent,
            total,
            bytes_per_sec,
        } => {
            lines.push(Line::from(""));
            lines.push(progress_bar_line(
                sent,
                total,
                area.width.saturating_sub(4) as usize,
                theme,
            ));
            let speed_str = if bytes_per_sec > 0 {
                format!("  ({}/s)", format_bytes(bytes_per_sec))
            } else {
                String::new()
            };
            lines.push(Line::from(Span::styled(
                format!(
                    " {} / {}{}",
                    format_bytes(sent),
                    format_bytes(total),
                    speed_str
                ),
                theme.value,
            )));
        }
        OtaUiStage::Completed { total } => {
            lines.push(Line::from(""));
            lines.push(progress_bar_line(
                total,
                total,
                area.width.saturating_sub(4) as usize,
                theme,
            ));
            let count_note = if state.completed_count > 1 {
                format!(" ({}x)", state.completed_count)
            } else {
                String::new()
            };
            lines.push(Line::from(Span::styled(
                format!(" Check iPhone Home Screen to watch install finish{count_note}."),
                theme.label,
            )));
        }
        OtaUiStage::CaInstallPending => {
            lines.push(Line::from(""));
            lines.push(Line::from(Span::styled(
                " 1. Install downloaded profile in iOS Settings",
                theme.label,
            )));
            lines.push(Line::from(Span::styled(
                " 2. Enable Settings > General > About > Certificate Trust",
                theme.label,
            )));
            lines.push(Line::from(Span::styled(
                " 3. Return to Safari — install prompt opens automatically",
                theme.label,
            )));
            lines.push(Line::from(Span::styled(
                format!(" CA SHA-256: {}", info.ca_fingerprint),
                theme.label,
            )));
        }
        _ => {
            lines.push(Line::from(""));
            let mode_hint = if state.is_zero_ca_eligible() {
                " Zero-CA on LAN Wi-Fi — scan QR & tap Install (auto CA fallback offline)."
            } else {
                " HTTPS mode — first scan guides 1-time CA trust; next scans install in 1 tap."
            };
            lines.push(Line::from(Span::styled(mode_hint, theme.label)));
            lines.push(Line::from(Span::styled(
                format!(" CA SHA-256: {}", info.ca_fingerprint),
                theme.label,
            )));
        }
    }

    let p = Paragraph::new(lines).wrap(Wrap { trim: false });
    f.render_widget(p, area);
}

fn kv_line(label: &str, val: &str, theme: &Theme) -> Line<'static> {
    Line::from(vec![
        Span::styled(format!("{label}: "), theme.label),
        Span::styled(val.to_string(), theme.value),
    ])
}

fn stage_badge(stage: &OtaUiStage, theme: &Theme) -> (&'static str, Style) {
    match stage {
        OtaUiStage::WaitingForScan => ("● Waiting for iPhone Camera scan...", theme.warning),
        OtaUiStage::DeviceConnected => (
            "● iPhone connected — preparing OTA install...",
            theme.accent_bold,
        ),
        OtaUiStage::CaInstallPending => (
            "● CA certificate downloaded — awaiting trust in iOS Settings...",
            theme.warning,
        ),
        OtaUiStage::HttpsReady => (
            "● HTTPS trusted — prompting iOS installer...",
            theme.success,
        ),
        OtaUiStage::ManifestFetched => (
            "● iOS fetched manifest.plist — starting IPA stream...",
            theme.success,
        ),
        OtaUiStage::Transferring { .. } => {
            ("● Streaming IPA over LAN to iPhone...", theme.success_bold)
        }
        OtaUiStage::Completed { .. } => (
            "✓ IPA transfer complete! Installing on iPhone...",
            theme.success_bold,
        ),
    }
}

fn progress_bar_line(sent: u64, total: u64, max_width: usize, theme: &Theme) -> Line<'static> {
    let ratio = if total > 0 {
        (sent as f64 / total as f64).clamp(0.0, 1.0)
    } else {
        1.0
    };
    let pct = (ratio * 100.0).round() as u64;
    let bar_width = max_width.saturating_sub(8).clamp(10, 28);
    let filled = (ratio * bar_width as f64).round() as usize;
    let empty = bar_width.saturating_sub(filled);
    let bar = format!("{}{}", "█".repeat(filled), "░".repeat(empty));

    Line::from(vec![
        Span::styled(" ", theme.label),
        Span::styled(bar, theme.progress_gauge),
        Span::styled(format!(" {pct:>3}%"), theme.title),
    ])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_compact_half_block_qr_code() {
        let qr = RenderedQr::encode("http://192.168.1.23:8443/k9x2m4").unwrap();
        // Version 2 QR is 25x25 + 4 quiet zone = 29 cols wide, 15 half-block rows tall
        assert_eq!(qr.width, 29);
        assert_eq!(qr.height, 15);
        assert_eq!(qr.lines.len(), 15);
        // Quiet zone top row is half-white/half-white (' ')
        assert!(qr.lines[0].chars().all(|c| c == ' '));
        assert!(
            qr.to_ansi_string_for(ColorProfile::Ansi256)
                .starts_with("  \x1b[38;5;16;48;5;231m")
        );
        assert!(
            qr.to_ansi_string_for(ColorProfile::Ansi16)
                .starts_with("  \x1b[38;5;16;48;5;231m")
        );
        assert!(
            !qr.to_ansi_string_for(ColorProfile::NoColor)
                .contains('\x1b')
        );
    }

    #[tokio::test]
    async fn renders_ota_modal_and_fullscreen_across_terminal_sizes() {
        use ipatool_core::ota::OtaServerConfig;
        use ratatui::Terminal;
        use ratatui::backend::TestBackend;
        use std::io::Write;
        use std::net::{IpAddr, Ipv4Addr};

        let dir = std::env::temp_dir().join(format!("ipatool_ota_ui_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let ipa_path = dir.join("ui.ipa");

        {
            let file = std::fs::File::create(&ipa_path).unwrap();
            let mut zip = zip::ZipWriter::new(file);
            let opts = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Stored);
            let mut info = plist::Dictionary::new();
            info.insert(
                "CFBundleIdentifier".into(),
                plist::Value::String("com.test.ui".into()),
            );
            info.insert(
                "CFBundleShortVersionString".into(),
                plist::Value::String("1.0.0".into()),
            );
            info.insert(
                "CFBundleDisplayName".into(),
                plist::Value::String("UI Test".into()),
            );
            let mut buf = Vec::new();
            plist::to_writer_binary(&mut buf, &info).unwrap();
            zip.start_file("Payload/Ui.app/Info.plist", opts).unwrap();
            zip.write_all(&buf).unwrap();
            zip.finish().unwrap();
        }

        let mut cfg = OtaServerConfig::new(ipa_path, dir.join("ca"));
        cfg.host = Some("127.0.0.1".into());
        cfg.bind_ip = IpAddr::V4(Ipv4Addr::LOCALHOST);
        cfg.port = Some(0);

        let (server, _rx) = OtaServer::start(cfg).await.unwrap();
        let mut state = OtaUiState::new(server).unwrap();

        // The CA fingerprint stays visible while the user compares it in iOS Settings.
        let theme = Theme::TRUE_COLOR;
        state.apply_event(OtaEvent::CaDownloaded);
        let mut ca_term = Terminal::new(TestBackend::new(100, 30)).unwrap();
        ca_term
            .draw(|f| render_ota_fullscreen(f, &state, &theme))
            .unwrap();
        let screen: String = ca_term
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|c| c.symbol())
            .collect();
        assert!(screen.contains("CA SHA-256:"));

        state.apply_event(OtaEvent::TransferProgress {
            sent: 512,
            total: 1024,
            bytes_per_sec: 2048,
        });

        // Standard terminal size across all color profiles: verify buffer color bounds too.
        use ratatui::style::Color;
        for profile in [
            ColorProfile::TrueColor,
            ColorProfile::Ansi256,
            ColorProfile::Ansi16,
            ColorProfile::NoColor,
        ] {
            let prof_theme = Theme::for_profile(profile);
            let mut term = Terminal::new(TestBackend::new(100, 30)).unwrap();
            for draw_modal in [false, true] {
                term.draw(|f| {
                    if draw_modal {
                        render_ota_modal(f, &state, &prof_theme);
                    } else {
                        render_ota_fullscreen(f, &state, &prof_theme);
                    }
                })
                .unwrap();
                let mut qr_cells_seen = 0usize;
                for cell in term.backend().buffer().content() {
                    let is_fixed_qr =
                        cell.fg == Color::Indexed(16) && cell.bg == Color::Indexed(231);
                    if is_fixed_qr {
                        qr_cells_seen += 1;
                    }
                    match profile {
                        ColorProfile::TrueColor => {}
                        ColorProfile::Ansi256 => {
                            assert!(!matches!(cell.fg, Color::Rgb(_, _, _)));
                            assert!(!matches!(cell.bg, Color::Rgb(_, _, _)));
                            if let Color::Indexed(i) = cell.fg {
                                assert!(i >= 16, "Ansi256 fg used remappable 0..=15 index {i}");
                            }
                            if let Color::Indexed(i) = cell.bg {
                                assert!(i >= 16, "Ansi256 bg used remappable 0..=15 index {i}");
                            }
                        }
                        ColorProfile::Ansi16 => {
                            if is_fixed_qr {
                                continue;
                            }
                            assert!(!matches!(cell.fg, Color::Rgb(_, _, _) | Color::Indexed(_)));
                            assert!(!matches!(cell.bg, Color::Rgb(_, _, _) | Color::Indexed(_)));
                        }
                        ColorProfile::NoColor => {
                            assert_eq!(cell.fg, Color::Reset);
                            assert_eq!(cell.bg, Color::Reset);
                        }
                    }
                }
                if profile == ColorProfile::NoColor {
                    assert_eq!(qr_cells_seen, 0);
                } else {
                    assert!(
                        qr_cells_seen >= usize::from(state.qr.width * state.qr.height),
                        "expected fixed 16/231 QR cells under {profile:?}, saw {qr_cells_seen}"
                    );
                }
            }
        }

        // Standard 80x24 terminal with CaInstallPending + Version 3 QR must keep quit/close hint
        // visible on the bottom border without being clipped by wrapped CA instructions.
        state.stage = OtaUiStage::CaInstallPending;
        state.qr = RenderedQr::encode("http://192.168.100.123:8443/k9x2m4abcdef").unwrap();
        assert_eq!(state.qr.width, 33);
        let mut term_80 = Terminal::new(TestBackend::new(80, 24)).unwrap();
        term_80
            .draw(|f| render_ota_fullscreen(f, &state, &Theme::ANSI_256))
            .unwrap();
        let screen_80: String = term_80
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|c| c.symbol())
            .collect();
        assert!(
            screen_80.contains("q / Esc / Ctrl+C quit"),
            "80x24 OTA fullscreen must keep quit hint visible on bottom border"
        );
        term_80
            .draw(|f| render_ota_modal(f, &state, &Theme::ANSI_256))
            .unwrap();
        let modal_80: String = term_80
            .backend()
            .buffer()
            .content()
            .iter()
            .map(|c| c.symbol())
            .collect();
        assert!(
            modal_80.contains("Esc / q / i close"),
            "80x24 OTA modal must keep close hint visible on bottom border"
        );

        // Compact terminal size fallback
        let mut small_term = Terminal::new(TestBackend::new(36, 10)).unwrap();
        small_term
            .draw(|f| render_ota_modal(f, &state, &theme))
            .unwrap();

        state.server.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
