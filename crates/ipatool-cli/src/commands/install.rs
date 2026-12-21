use std::io::{self, IsTerminal};
use std::path::PathBuf;

use anyhow::{Context, Result};
use crossterm::event::{KeyCode, KeyEventKind, KeyModifiers};
use ratatui::DefaultTerminal;
use serde::Serialize;
use tokio::sync::mpsc::UnboundedReceiver;

use ipatool_core::ipa::info::IpaMetadata;
use ipatool_core::ota::{OtaEvent, OtaServer, OtaServerConfig, parse_reflector_setting};

use crate::output::{self, OutputFormat};
use crate::tui::TerminalSession;
use crate::tui::event::{Event, EventHandler};
use crate::tui::ota::{OtaUiState, render_ota_fullscreen};
use crate::tui::theme::Theme;

#[derive(Serialize)]
struct InstallJsonOutput<'a> {
    app: &'a IpaMetadata,
    host: &'a str,
    port: u16,
    landing_url: &'a str,
    ca_cert_url: &'a str,
    manifest_url: &'a str,
    ipa_url: &'a str,
    itms_url: &'a str,
    ca_fingerprint: &'a str,
}

pub async fn install(
    ipa: PathBuf,
    host: Option<String>,
    port: Option<u16>,
    reflector: Option<String>,
    once: bool,
    non_interactive: bool,
    format: OutputFormat,
) -> Result<()> {
    if !ipa.is_file() {
        anyhow::bail!("IPA file not found: {}", ipa.display());
    }
    if ipa
        .extension()
        .and_then(|e| e.to_str())
        .is_some_and(|e| e.eq_ignore_ascii_case("pkg"))
    {
        anyhow::bail!(
            "macOS .pkg installer packages cannot be installed via iOS wireless OTA (itms-services://): {}",
            ipa.display()
        );
    }

    let ca_dir = crate::data_dir().join("ota");
    let mut cfg = OtaServerConfig::new(ipa.clone(), ca_dir);
    cfg.host = host;
    cfg.port = port;
    if let Some(raw) = reflector
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
    {
        cfg.reflector_url = parse_reflector_setting(raw).context("invalid --reflector value")?;
    }

    let (server, event_rx) = OtaServer::start(cfg)
        .await
        .with_context(|| format!("failed to start OTA server for {}", ipa.display()))?;

    let state = OtaUiState::new(server).map_err(|e| anyhow::anyhow!(e))?;

    let use_tui = !non_interactive
        && matches!(format, OutputFormat::Text)
        && io::stdout().is_terminal()
        && io::stdin().is_terminal();

    if use_tui {
        run_interactive_tui(state, event_rx, once).await
    } else {
        run_headless(state, event_rx, once, format).await
    }
}

async fn run_interactive_tui(
    mut state: OtaUiState,
    mut event_rx: UnboundedReceiver<OtaEvent>,
    once: bool,
) -> Result<()> {
    let theme = Theme::detect();
    let loop_res = {
        let mut session =
            TerminalSession::enter(&theme).context("failed to initialize terminal")?;
        run_tui_loop(&mut session, &mut state, &mut event_rx, once, &theme).await
    };

    let completed = state.completed_count;
    let app_name = state.info().metadata.display_name.clone();
    stop_server(&state.server).await;

    loop_res?;

    if completed > 0 {
        eprintln!("OTA transfer completed for {app_name}.");
    }
    Ok(())
}

async fn run_tui_loop(
    terminal: &mut DefaultTerminal,
    state: &mut OtaUiState,
    event_rx: &mut UnboundedReceiver<OtaEvent>,
    once: bool,
    theme: &Theme,
) -> Result<()> {
    let mut events = EventHandler::new();
    let mut needs_redraw = true;

    loop {
        if needs_redraw {
            terminal.draw(|f| render_ota_fullscreen(f, state, theme))?;
            needs_redraw = false;
        }

        tokio::select! {
            ev = events.next() => {
                match ev? {
                    Event::Key(key) if key.kind != KeyEventKind::Release => {
                        let is_ctrl_c = key.modifiers.contains(KeyModifiers::CONTROL)
                            && key.code == KeyCode::Char('c');
                        if is_ctrl_c || matches!(key.code, KeyCode::Char('q') | KeyCode::Esc) {
                            break;
                        }
                        if key.code == KeyCode::Char('n') && state.cycle_interface() {
                            needs_redraw = true;
                        }
                    }
                    Event::Key(_) => {}
                    Event::Resize => {
                        needs_redraw = true;
                    }
                }
            }
            maybe_ota = event_rx.recv() => {
                let Some(ota_ev) = maybe_ota else {
                    break;
                };
                let should_exit = apply_ota_batch(state, ota_ev, event_rx, once);
                needs_redraw = true;
                if should_exit {
                    break;
                }
            }
        }
    }

    Ok(())
}

/// Applies an initial OTA event plus any already-queued events in one render batch, stopping
/// immediately if `once` is enabled and a `TransferComplete` event is observed mid-batch.
fn apply_ota_batch(
    state: &mut OtaUiState,
    first: OtaEvent,
    event_rx: &mut UnboundedReceiver<OtaEvent>,
    once: bool,
) -> bool {
    let mut should_exit = once && matches!(first, OtaEvent::TransferComplete { .. });
    state.apply_event(first);
    while !should_exit {
        let Ok(next_ev) = event_rx.try_recv() else {
            break;
        };
        if once && matches!(next_ev, OtaEvent::TransferComplete { .. }) {
            should_exit = true;
        }
        state.apply_event(next_ev);
    }
    should_exit
}

async fn run_headless(
    mut state: OtaUiState,
    mut event_rx: UnboundedReceiver<OtaEvent>,
    once: bool,
    format: OutputFormat,
) -> Result<()> {
    {
        let info = state.info();
        match format {
            OutputFormat::Json => {
                output::print_json(&InstallJsonOutput {
                    app: &info.metadata,
                    host: &info.host,
                    port: info.port,
                    landing_url: &info.landing_url,
                    ca_cert_url: &info.ca_cert_url,
                    manifest_url: &info.manifest_url,
                    ipa_url: &info.ipa_url,
                    itms_url: &info.itms_url,
                    ca_fingerprint: &info.ca_fingerprint,
                });
            }
            OutputFormat::Text => {
                eprintln!(
                    "OTA Server ready for {} ({} v{})",
                    info.metadata.display_name,
                    info.metadata.bundle_id,
                    info.metadata.bundle_version
                );
                eprintln!();
                eprint!("{}", state.qr.to_ansi_string());
                eprintln!();
                eprintln!("  Scan URL:    {}", info.landing_url);
                eprintln!("  CA Cert:     {}", info.ca_cert_url);
                eprintln!("  CA SHA-256:  {}", info.ca_fingerprint);
                eprintln!("  Manifest:    {}", info.manifest_url);
                eprintln!();
                eprintln!("Scan the QR code with iPhone Camera (press Ctrl+C to stop)...");
            }
        }
    }

    let mut last_logged_pct: Option<u64> = None;

    loop {
        tokio::select! {
            _ = tokio::signal::ctrl_c() => break,
            maybe_ev = event_rx.recv() => {
                let Some(ev) = maybe_ev else {
                    break;
                };
                match &ev {
                    OtaEvent::LandingVisited => {
                        eprintln!("[OTA] Device opened install page");
                    }
                    OtaEvent::CaDownloaded => {
                        eprintln!("[OTA] Root CA certificate downloaded — trust it in iOS Settings");
                    }
                    OtaEvent::HttpsVerified => {
                        eprintln!("[OTA] HTTPS certificate verified by device");
                    }
                    OtaEvent::ManifestRequested => {
                        eprintln!("[OTA] Device requested manifest.plist");
                    }
                    OtaEvent::TransferStarted { .. } => {
                        last_logged_pct = None;
                        eprintln!("[OTA] Starting IPA transfer...");
                    }
                    OtaEvent::TransferProgress { sent, total, .. } if *total > 0 => {
                        let pct = (*sent * 100) / *total;
                        let bucket = (pct / 10) * 10;
                        if last_logged_pct != Some(bucket) {
                            last_logged_pct = Some(bucket);
                            eprintln!("[OTA] Transferring IPA: {pct}%");
                        }
                    }
                    OtaEvent::TransferComplete { .. } => {
                        eprintln!("[OTA] IPA transfer complete! Check iPhone Home Screen.");
                        if once {
                            break;
                        }
                    }
                    _ => {}
                }
                state.apply_event(ev);
            }
        }
    }

    stop_server(&state.server).await;
    Ok(())
}

/// Stops the OTA server and waits until the device has received what is still in flight
/// (bounded by the server's shutdown timeout). Ctrl+C quits right away.
pub(crate) async fn stop_server(server: &OtaServer) {
    server.shutdown();
    eprintln!(
        "Stopping OTA server; waiting for the device to finish receiving data (Ctrl+C to quit now)..."
    );
    tokio::select! {
        _ = server.stopped() => {}
        _ = tokio::signal::ctrl_c() => {}
    }
}

#[cfg(test)]
mod tests {
    use std::io::Write;
    use std::net::{IpAddr, Ipv4Addr};

    use tokio::sync::mpsc;

    use crate::tui::ota::OtaUiStage;

    use super::*;

    #[tokio::test]
    async fn apply_ota_batch_exits_when_transfer_complete_arrives_mid_batch_in_once_mode() {
        let dir =
            std::env::temp_dir().join(format!("ipatool_install_batch_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let ipa_path = dir.join("demo.ipa");
        {
            let file = std::fs::File::create(&ipa_path).unwrap();
            let mut zip = zip::ZipWriter::new(file);
            let opts = zip::write::SimpleFileOptions::default()
                .compression_method(zip::CompressionMethod::Stored);
            let mut info = plist::Dictionary::new();
            info.insert(
                "CFBundleIdentifier".into(),
                plist::Value::String("com.test.batch".into()),
            );
            info.insert(
                "CFBundleShortVersionString".into(),
                plist::Value::String("1.0".into()),
            );
            info.insert(
                "CFBundleDisplayName".into(),
                plist::Value::String("Batch".into()),
            );
            let mut buf = Vec::new();
            plist::to_writer_binary(&mut buf, &info).unwrap();
            zip.start_file("Payload/Batch.app/Info.plist", opts)
                .unwrap();
            zip.write_all(&buf).unwrap();
            zip.finish().unwrap();
        }

        let mut cfg = OtaServerConfig::new(ipa_path, dir.join("ca"));
        cfg.host = Some("127.0.0.1".into());
        cfg.bind_ip = IpAddr::V4(Ipv4Addr::LOCALHOST);
        cfg.port = Some(0);
        let (server, _server_rx) = OtaServer::start(cfg).await.unwrap();
        let mut state = OtaUiState::new(server).unwrap();

        let (tx, mut rx) = mpsc::unbounded_channel();
        tx.send(OtaEvent::TransferProgress {
            sent: 512,
            total: 1024,
            bytes_per_sec: 1024,
        })
        .unwrap();
        tx.send(OtaEvent::TransferComplete { total: 1024 }).unwrap();
        tx.send(OtaEvent::LandingVisited).unwrap();

        let first = rx.recv().await.unwrap();
        let should_exit = apply_ota_batch(&mut state, first, &mut rx, true);
        assert!(should_exit);
        assert_eq!(state.stage, OtaUiStage::Completed { total: 1024 });
        assert_eq!(state.completed_count, 1);
        // Stopped draining right at TransferComplete; subsequent event remains queued.
        assert!(matches!(rx.try_recv(), Ok(OtaEvent::LandingVisited)));

        state.server.shutdown();
        let _ = std::fs::remove_dir_all(&dir);
    }
}
