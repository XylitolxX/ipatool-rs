use std::collections::HashMap;
use std::convert::Infallible;
use std::io::SeekFrom;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex, RwLock};
use std::time::{Duration, Instant};

use bytes::Bytes;
use futures_util::stream;
use http::header::{
    ACCEPT_LANGUAGE, ACCEPT_RANGES, ACCESS_CONTROL_ALLOW_METHODS, ACCESS_CONTROL_ALLOW_ORIGIN,
    CACHE_CONTROL, CONTENT_DISPOSITION, CONTENT_LENGTH, CONTENT_RANGE, CONTENT_TYPE, HOST, RANGE,
    REFERRER_POLICY, VARY,
};
use http::{Method, Request, Response, StatusCode};
use http_body_util::combinators::BoxBody;
use http_body_util::{BodyExt, Empty, Full, StreamBody};
use hyper::body::{Frame as BodyFrame, Incoming};
use hyper::service::service_fn;
use hyper_util::rt::TokioIo;
use hyper_util::server::graceful::{GracefulShutdown, Watcher};
use tokio::io::{AsyncReadExt, AsyncSeekExt};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::mpsc::{self, UnboundedReceiver, UnboundedSender};
use tokio_rustls::TlsAcceptor;
use tokio_util::sync::CancellationToken;

use crate::error::IpaError;
use crate::ipa::info::{IpaMetadata, inspect_ipa};

use super::ca::OtaCa;
use super::landing::{
    LandingLang, LandingPageParams, ZeroCaEndpoints, detect_landing_lang, render_landing_html,
};
use super::manifest::{
    DEFAULT_OTA_REFLECTOR_PING_URL, DEFAULT_OTA_REFLECTOR_URL, build_itms_services_url,
    build_manifest_plist, build_reflector_itms_url, is_reflector_allowed_ipv4,
    normalize_reflector_base_url,
};
use super::mdns_local::{
    DEFAULT_LOCAL_MDNS_HOST, LocalMdnsRegistration, fallback_local_mdns_host,
    host_resolves_to_loopback,
};

const DEFAULT_PREFERRED_PORT: u16 = 8443;
const STREAM_CHUNK_SIZE: usize = 64 * 1024;
/// How long `OtaServer::shutdown` lets open connections finish before dropping them.
const SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(10);
/// Upper bound for probing RFC 6761 `ipatool.localhost` synthesis so offline iOS 15–16 routers
/// can never stall startup waiting on unicast DNS timeouts.
const LOOPBACK_DNS_PROBE_TIMEOUT: Duration = Duration::from_millis(250);

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum OtaEvent {
    LandingVisited,
    CaDownloaded,
    HttpsVerified,
    ManifestRequested,
    TransferStarted {
        total: u64,
    },
    TransferProgress {
        sent: u64,
        total: u64,
        bytes_per_sec: u64,
    },
    TransferComplete {
        total: u64,
    },
}

#[derive(Debug, Clone)]
pub struct OtaServerConfig {
    pub ipa_path: PathBuf,
    pub ca_dir: PathBuf,
    pub host: Option<String>,
    pub bind_ip: IpAddr,
    pub port: Option<u16>,
    /// When `true`, derives a stable session token from the persistent Root CA fingerprint and
    /// IPA `bundle_id` so iOS `appstored` retries can reconnect after the app is force-killed.
    pub deterministic_token: bool,
    /// Optional stateless HTTPS manifest reflector base URL for Zero-CA LAN QR installs.
    /// Defaults to `Some(DEFAULT_OTA_REFLECTOR_URL)`; set to `None` (`--reflector off`) to
    /// disable external manifest reflection and require local-CA HTTPS on LAN.
    pub reflector_url: Option<String>,
}

impl OtaServerConfig {
    pub fn new(ipa_path: PathBuf, ca_dir: PathBuf) -> Self {
        Self {
            ipa_path,
            ca_dir,
            host: None,
            bind_ip: IpAddr::V4(Ipv4Addr::UNSPECIFIED),
            port: None,
            deterministic_token: false,
            reflector_url: Some(DEFAULT_OTA_REFLECTOR_URL.to_string()),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct LanCandidate {
    pub interface: String,
    pub ip: IpAddr,
}

#[derive(Debug, Clone)]
pub struct OtaSessionInfo {
    pub metadata: IpaMetadata,
    pub host: String,
    pub interface: Option<String>,
    pub candidates: Vec<LanCandidate>,
    pub port: u16,
    pub token: String,
    pub landing_url: String,
    pub ca_cert_url: String,
    pub ca_profile_url: String,
    pub manifest_url: String,
    pub ipa_url: String,
    pub itms_url: String,
    pub ca_fingerprint: String,
}

impl OtaSessionInfo {
    pub fn landing_url_for_host(&self, host: &str) -> String {
        let authority = format_authority(host, self.port);
        format!("http://{authority}/{}", self.token)
    }
}

pub struct OtaServer {
    info: OtaSessionInfo,
    shared: Arc<ServerState>,
    stop: CancellationToken,
    stopped: CancellationToken,
}

impl std::fmt::Debug for OtaServer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("OtaServer")
            .field("info", &self.info)
            .field("route_count", &self.route_count())
            .field("stopped", &self.is_stopped())
            .finish()
    }
}

impl OtaServer {
    pub async fn start(
        config: OtaServerConfig,
    ) -> Result<(Self, UnboundedReceiver<OtaEvent>), IpaError> {
        let reflector_url = config
            .reflector_url
            .as_deref()
            .map(normalize_reflector_base_url)
            .transpose()?;

        let (host, interface, candidates, san_hosts) = match config.host {
            Some(h) if !h.trim().is_empty() => {
                let explicit = h.trim().to_string();
                let cands = if let Ok(ip) = explicit.parse::<IpAddr>() {
                    vec![LanCandidate {
                        interface: "custom".into(),
                        ip,
                    }]
                } else {
                    Vec::new()
                };
                (explicit.clone(), None, cands, vec![explicit])
            }
            _ if config.bind_ip.is_loopback() => {
                // Probe RFC 6761 `ipatool.localhost` synthesis with a tight timeout so iOS 17+/macOS
                // resolves locally in <1ms while iOS 15–16 offline routers never stall startup.
                let host = if resolves_ipatool_localhost().await {
                    "ipatool.localhost".to_string()
                } else {
                    "localhost".to_string()
                };
                (host.clone(), None, Vec::new(), vec![host])
            }
            _ => {
                let detected = detect_lan_candidates()?;
                let primary = &detected[0];
                let host_str = primary.ip.to_string();
                let iface = Some(primary.interface.clone());
                let sans: Vec<String> = detected.iter().map(|c| c.ip.to_string()).collect();
                (host_str, iface, detected, sans)
            }
        };

        // An IPv6 literal host is unreachable through the default 0.0.0.0 listener.
        let bind_ip = if host.contains(':') {
            IpAddr::V6(Ipv6Addr::UNSPECIFIED)
        } else {
            config.bind_ip
        };
        let is_loopback = bind_ip.is_loopback();

        let ipa_path_for_setup = config.ipa_path.clone();
        let ca_dir = config.ca_dir.clone();
        let (metadata, tls_config, ca_der, ca_fingerprint) =
            tokio::task::spawn_blocking(move || -> Result<_, IpaError> {
                let metadata = inspect_ipa(&ipa_path_for_setup)?;
                let ca = OtaCa::load_or_create(&ca_dir)?;
                let mut leaf_sans = san_hosts;
                if is_loopback {
                    // Pre-include loopback `.local` & `ipatool.localhost` SANs so lazy iOS 15–16
                    // offline mDNS activation never needs to re-issue the leaf cert or restart TLS.
                    for extra in [
                        DEFAULT_LOCAL_MDNS_HOST.to_string(),
                        fallback_local_mdns_host(ca.fingerprint_sha256()),
                        "ipatool.localhost".to_string(),
                    ] {
                        if !leaf_sans.iter().any(|s| s == &extra) {
                            leaf_sans.push(extra);
                        }
                    }
                }
                let tls_config = ca.build_tls_server_config_for_hosts(&leaf_sans)?;
                let ca_der = Bytes::from(ca.ca_der().to_vec());
                let ca_fingerprint = ca.fingerprint_sha256().to_string();
                Ok((metadata, tls_config, ca_der, ca_fingerprint))
            })
            .await
            .map_err(|e| IpaError::Other(format!("OTA server setup task failed: {e}")))??;

        let tls_acceptor = TlsAcceptor::from(tls_config);
        let (listener, v6_loopback_listener) = bind_listeners(bind_ip, config.port).await?;
        let local_port = listener.local_addr()?.port();

        let default_authority = format_authority(&host, local_port);

        let shared = Arc::new(ServerState {
            host,
            interface,
            candidates,
            default_authority,
            local_port,
            is_loopback,
            ca_der,
            ca_fingerprint,
            reflector_url,
            local_mdns: Mutex::new(None),
            next_route_id: AtomicU64::new(1),
            routes: RwLock::new(HashMap::new()),
        });

        let (info, _route_id, event_rx) = register_route_on_state(
            &shared,
            config.ipa_path,
            metadata,
            config.deterministic_token,
        )?;

        let stop = CancellationToken::new();
        let stopped = CancellationToken::new();
        tokio::spawn(run_accept_loop(
            listener,
            v6_loopback_listener,
            tls_acceptor,
            Arc::clone(&shared),
            stop.clone(),
            stopped.clone(),
        ));

        Ok((
            Self {
                info,
                shared,
                stop,
                stopped,
            },
            event_rx,
        ))
    }

    pub fn info(&self) -> &OtaSessionInfo {
        &self.info
    }

    /// Registers an additional IPA route on this running server (sharing the same port and TLS
    /// listener) so multiple concurrent iOS `appstored` installations run without restarting or
    /// blocking on previous transfers. Returns `(session_info, route_id, event_rx)`.
    pub fn register_ipa(
        &self,
        ipa_path: PathBuf,
        deterministic_token: bool,
    ) -> Result<(OtaSessionInfo, u64, UnboundedReceiver<OtaEvent>), IpaError> {
        let metadata = inspect_ipa(&ipa_path)?;
        register_route_on_state(&self.shared, ipa_path, metadata, deterministic_token)
    }

    /// Returns the `route_id` of the initial route created by `OtaServer::start`.
    pub fn initial_route_id(&self) -> u64 {
        1
    }

    /// Removes the route for `token` only if its `route_id` still matches (preventing a stale
    /// handle from removing a newer registration for the same bundle ID). Returns `true` if any
    /// routes remain registered on the server.
    pub fn unregister_route(&self, token: &str, route_id: u64) -> bool {
        let mut routes = self.shared.routes.write().unwrap();
        if routes.get(token).is_some_and(|r| r.route_id == route_id) {
            routes.remove(token);
        }
        !routes.is_empty()
    }

    /// Returns the number of active IPA routes registered on this server.
    pub fn route_count(&self) -> usize {
        self.shared.routes.read().unwrap().len()
    }

    /// Returns `true` when Zero-CA LAN manifest reflection is enabled on this server.
    pub fn is_reflector_enabled(&self) -> bool {
        self.shared.reflector_url.is_some()
    }

    /// Lazily registers a machine-local `kDNSServiceInterfaceIndexLocalOnly` `.local` record
    /// (`ipatool-ota.local` / `ota-<8hex>.local`) on this running loopback server without
    /// restarting listeners or re-issuing the TLS certificate (whose SANs already cover both
    /// hostnames). Returns the resolved `.local` hostname on success.
    pub fn ensure_local_mdns(&self) -> Option<String> {
        if !self.shared.is_loopback {
            return None;
        }
        let mut slot = self.shared.local_mdns.lock().unwrap();
        if let Some(existing) = slot.as_ref() {
            return Some(existing.hostname().to_string());
        }
        let reg = LocalMdnsRegistration::register(&self.shared.ca_fingerprint)?;
        let hostname = reg.hostname().to_string();
        *slot = Some(reg);
        Some(hostname)
    }

    /// Stops accepting connections and gracefully stops the open ones in the background:
    /// in-flight responses finish and flush, idle keep-alive connections close. Connections
    /// still open after `SHUTDOWN_TIMEOUT` are dropped.
    pub fn shutdown(&self) {
        self.stop.cancel();
    }

    /// Resolves once the server has fully stopped after `shutdown()`.
    pub async fn stopped(&self) {
        self.stopped.cancelled().await;
    }

    pub fn is_stopped(&self) -> bool {
        self.stopped.is_cancelled()
    }
}

impl Drop for OtaServer {
    fn drop(&mut self) {
        self.shutdown();
    }
}

struct ServerState {
    host: String,
    interface: Option<String>,
    candidates: Vec<LanCandidate>,
    default_authority: String,
    local_port: u16,
    is_loopback: bool,
    ca_der: Bytes,
    ca_fingerprint: String,
    reflector_url: Option<String>,
    local_mdns: Mutex<Option<LocalMdnsRegistration>>,
    next_route_id: AtomicU64,
    routes: RwLock<HashMap<String, Arc<RouteState>>>,
}

impl ServerState {
    fn active_host_and_authority(&self) -> (String, String) {
        if let Some(reg) = self.local_mdns.lock().unwrap().as_ref() {
            let host = reg.hostname().to_string();
            let authority = format_authority(&host, self.local_port);
            return (host, authority);
        }
        (self.host.clone(), self.default_authority.clone())
    }
}

async fn resolves_ipatool_localhost() -> bool {
    tokio::time::timeout(
        LOOPBACK_DNS_PROBE_TIMEOUT,
        tokio::task::spawn_blocking(|| host_resolves_to_loopback("ipatool.localhost")),
    )
    .await
    .ok()
    .and_then(Result::ok)
    .unwrap_or(false)
}

struct RouteState {
    route_id: u64,
    ipa_path: PathBuf,
    metadata: IpaMetadata,
    file_size: u64,
    token: String,
    event_tx: UnboundedSender<OtaEvent>,
    tracker: Mutex<TransferTracker>,
}

fn register_route_on_state(
    shared: &ServerState,
    ipa_path: PathBuf,
    metadata: IpaMetadata,
    deterministic_token: bool,
) -> Result<(OtaSessionInfo, u64, UnboundedReceiver<OtaEvent>), IpaError> {
    let token = if deterministic_token {
        deterministic_session_token(&shared.ca_fingerprint, &metadata.bundle_id)
    } else {
        generate_session_token()?
    };

    let (effective_host, authority) = shared.active_host_and_authority();
    // On loopback, Safari CA/profile download does not go through `appstored`'s Code=850 check,
    // so literal `127.0.0.1` works universally across iOS 15–27+ without any DNS dependency.
    let http_authority = if shared.is_loopback {
        format!("127.0.0.1:{}", shared.local_port)
    } else {
        authority.clone()
    };
    let landing_url = format!("http://{http_authority}/{token}");
    let ca_cert_url = format!("http://{http_authority}/{token}/ca.cer");
    let ca_profile_url = format!("http://{http_authority}/{token}/ca.mobileconfig");
    let manifest_url = format!("https://{authority}/{token}/manifest.plist");
    let ipa_url = format!("https://{authority}/{token}/app.ipa");
    let itms_url = build_itms_services_url(&manifest_url);

    let (event_tx, event_rx) = mpsc::unbounded_channel();
    let file_size = metadata.file_size;
    let route_id = shared.next_route_id.fetch_add(1, Ordering::Relaxed);

    let info = OtaSessionInfo {
        metadata: metadata.clone(),
        host: effective_host,
        interface: shared.interface.clone(),
        candidates: shared.candidates.clone(),
        port: shared.local_port,
        token: token.clone(),
        landing_url,
        ca_cert_url,
        ca_profile_url,
        manifest_url,
        ipa_url,
        itms_url,
        ca_fingerprint: shared.ca_fingerprint.clone(),
    };

    let route = Arc::new(RouteState {
        route_id,
        ipa_path,
        metadata,
        file_size,
        token: token.clone(),
        event_tx,
        tracker: Mutex::new(TransferTracker::default()),
    });
    shared.routes.write().unwrap().insert(token, route);

    Ok((info, route_id, event_rx))
}

#[derive(Default)]
struct TransferTracker {
    /// Byte ranges `[start, end)` of the IPA sent so far, sorted and merged. Completion means
    /// they cover the whole file, so a suffix `Range` read of the ZIP tail does not count as
    /// a finished transfer.
    covered: Vec<(u64, u64)>,
    completed: bool,
    started_at: Option<Instant>,
    bytes_transferred_in_session: u64,
    last_emit: Option<Instant>,
}

impl TransferTracker {
    fn cover(&mut self, start: u64, end: u64) {
        let (mut start, mut end) = (start, end);
        self.covered.retain(|&(s, e)| {
            let joins = s <= end && start <= e;
            if joins {
                start = start.min(s);
                end = end.max(e);
            }
            !joins
        });
        let at = self.covered.partition_point(|&(s, _)| s < start);
        self.covered.insert(at, (start, end));
    }

    fn covered_bytes(&self) -> u64 {
        self.covered.iter().map(|(s, e)| e - s).sum()
    }

    fn covers_all(&self, file_size: u64) -> bool {
        self.covered.first() == Some(&(0, file_size))
    }
}

async fn bind_listeners(
    bind_ip: IpAddr,
    port: Option<u16>,
) -> Result<(TcpListener, Option<TcpListener>), IpaError> {
    if bind_ip == IpAddr::V4(Ipv4Addr::LOCALHOST) {
        // For local loopback OTA, also listen on `[::1]:port` so clients resolving `localhost`
        // over IPv6 reach the exact same session instead of hitting ECONNREFUSED.
        let fixed_port = port.filter(|&p| p != 0);
        if let Some(explicit_port) = fixed_port {
            let v4 = TcpListener::bind(SocketAddr::new(bind_ip, explicit_port)).await?;
            let v6 = TcpListener::bind(SocketAddr::new(
                IpAddr::V6(Ipv6Addr::LOCALHOST),
                explicit_port,
            ))
            .await
            .ok();
            return Ok((v4, v6));
        }

        if port.is_none()
            && let Ok(v4) =
                TcpListener::bind(SocketAddr::new(bind_ip, DEFAULT_PREFERRED_PORT)).await
        {
            let p = v4.local_addr()?.port();
            if let Ok(v6) =
                TcpListener::bind(SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), p)).await
            {
                return Ok((v4, Some(v6)));
            }
            drop(v4);
        }

        let mut last_v4 = None;
        for _ in 0..4 {
            let v4 = TcpListener::bind(SocketAddr::new(bind_ip, 0)).await?;
            let p = v4.local_addr()?.port();
            match TcpListener::bind(SocketAddr::new(IpAddr::V6(Ipv6Addr::LOCALHOST), p)).await {
                Ok(v6) => return Ok((v4, Some(v6))),
                Err(_) => last_v4 = Some(v4),
            }
        }
        return Ok((last_v4.expect("at least one v4 bind succeeded"), None));
    }

    let primary = match port {
        Some(explicit_port) => TcpListener::bind(SocketAddr::new(bind_ip, explicit_port)).await?,
        None => match TcpListener::bind(SocketAddr::new(bind_ip, DEFAULT_PREFERRED_PORT)).await {
            Ok(listener) => listener,
            Err(_) => TcpListener::bind(SocketAddr::new(bind_ip, 0)).await?,
        },
    };
    Ok((primary, None))
}

async fn accept_next(
    primary: &TcpListener,
    secondary: Option<&TcpListener>,
) -> std::io::Result<(TcpStream, SocketAddr)> {
    match secondary {
        Some(sec) => {
            tokio::select! {
                res = primary.accept() => res,
                res = sec.accept() => res,
            }
        }
        None => primary.accept().await,
    }
}

async fn run_accept_loop(
    listener: TcpListener,
    secondary_listener: Option<TcpListener>,
    tls_acceptor: TlsAcceptor,
    state: Arc<ServerState>,
    stop: CancellationToken,
    stopped: CancellationToken,
) {
    let graceful = GracefulShutdown::new();
    loop {
        tokio::select! {
            _ = stop.cancelled() => break,
            accepted = accept_next(&listener, secondary_listener.as_ref()) => {
                let Ok((stream, _peer)) = accepted else {
                    continue;
                };
                let _ = stream.set_nodelay(true);
                let acceptor = tls_acceptor.clone();
                let state = Arc::clone(&state);
                let watcher = graceful.watcher();
                let (stop, stopped) = (stop.clone(), stopped.clone());
                tokio::spawn(async move {
                    tokio::select! {
                        // Cancelled once the graceful stop finishes or times out.
                        _ = stopped.cancelled() => {}
                        _ = handle_connection(stream, acceptor, state, watcher, stop) => {}
                    }
                });
            }
        }
    }

    drop(secondary_listener);
    drop(listener);
    let _ = tokio::time::timeout(SHUTDOWN_TIMEOUT, graceful.shutdown()).await;
    // Release any LocalOnly mDNS record immediately once the server stops accepting/serving.
    *state.local_mdns.lock().unwrap() = None;
    stopped.cancel();
}

async fn handle_connection(
    stream: TcpStream,
    tls_acceptor: TlsAcceptor,
    state: Arc<ServerState>,
    watcher: Watcher,
    stop: CancellationToken,
) -> Result<(), Box<dyn std::error::Error + Send + Sync>> {
    let mut first_byte = [0u8; 1];
    let peek = tokio::time::timeout(Duration::from_secs(10), stream.peek(&mut first_byte));
    let n = tokio::select! {
        // No request has arrived yet, so there is nothing to finish.
        _ = stop.cancelled() => return Ok(()),
        n = peek => n??,
    };
    if n == 0 {
        return Ok(());
    }

    // 0x16 is TLS Record ContentType::Handshake (ClientHello)
    if first_byte[0] == 0x16 {
        let tls_stream = tls_acceptor.accept(stream).await?;
        let service = service_fn(move |req| {
            let st = Arc::clone(&state);
            async move { handle_http_request(req, st, true).await }
        });
        let conn = hyper::server::conn::http1::Builder::new()
            .serve_connection(TokioIo::new(tls_stream), service);
        watcher.watch(conn).await?;
    } else {
        let service = service_fn(move |req| {
            let st = Arc::clone(&state);
            async move { handle_http_request(req, st, false).await }
        });
        let conn = hyper::server::conn::http1::Builder::new()
            .serve_connection(TokioIo::new(stream), service);
        watcher.watch(conn).await?;
    }

    Ok(())
}

type OtaBody = BoxBody<Bytes, std::io::Error>;

fn full_body(bytes: Bytes) -> OtaBody {
    Full::new(bytes)
        .map_err(|never: Infallible| match never {})
        .boxed()
}

fn empty_body() -> OtaBody {
    Empty::<Bytes>::new()
        .map_err(|never: Infallible| match never {})
        .boxed()
}

async fn handle_http_request(
    req: Request<Incoming>,
    state: Arc<ServerState>,
    is_tls: bool,
) -> Result<Response<OtaBody>, Infallible> {
    let path = req.uri().path();
    let method = req.method().clone();

    let Some(trimmed) = path.strip_prefix('/') else {
        return Ok(not_found_response());
    };
    let (req_token, subpath) = match trimmed.find('/') {
        Some(idx) => (&trimmed[..idx], &trimmed[idx..]),
        None => (trimmed, ""),
    };
    let Some(route) = state.routes.read().unwrap().get(req_token).cloned() else {
        return Ok(not_found_response());
    };

    let is_head = method == Method::HEAD;

    match (&method, subpath) {
        (&Method::GET | &Method::HEAD, "" | "/") => {
            if !is_head {
                let _ = route.event_tx.send(OtaEvent::LandingVisited);
            }

            let accept_lang = req
                .headers()
                .get(ACCEPT_LANGUAGE)
                .and_then(|v| v.to_str().ok());
            let lang = detect_landing_lang(accept_lang);
            let authority = resolve_request_authority(&req, &state);
            let token = &route.token;
            let https_ping_url = format!("https://{authority}/{token}/ping");
            let manifest_url = format!("https://{authority}/{token}/manifest.plist");
            let itms_url = build_itms_services_url(&manifest_url);
            let ca_profile_rel_path = format!("/{token}/ca.mobileconfig");
            let zero_ca_urls = state.reflector_url.as_deref().and_then(|base| {
                let (ip, authority_port) = extract_ipv4_and_port_from_authority(&authority)?;
                if !is_reflector_allowed_ipv4(ip) {
                    return None;
                }
                let target_port = authority_port.unwrap_or(state.local_port);
                let itms = build_reflector_itms_url(
                    base,
                    Some(ip),
                    target_port,
                    token,
                    &route.metadata.bundle_id,
                    &route.metadata.bundle_version,
                    &route.metadata.display_name,
                )
                .ok()?;
                let ping = if base == DEFAULT_OTA_REFLECTOR_URL {
                    DEFAULT_OTA_REFLECTOR_PING_URL.to_string()
                } else {
                    format!("{base}/v1/ping")
                };
                Some((ping, itms))
            });
            let html = render_landing_html(&LandingPageParams {
                meta: &route.metadata,
                https_ping_url: &https_ping_url,
                ca_profile_url: &ca_profile_rel_path,
                itms_url: &itms_url,
                zero_ca: zero_ca_urls.as_ref().map(|(ping, itms)| ZeroCaEndpoints {
                    ping_url: ping.as_str(),
                    itms_url: itms.as_str(),
                }),
                ca_fingerprint: &state.ca_fingerprint,
                lang,
            });
            let html_bytes = Bytes::from(html);

            Ok(Response::builder()
                .status(StatusCode::OK)
                .header(CONTENT_TYPE, "text/html; charset=utf-8")
                .header(CONTENT_LENGTH, html_bytes.len())
                .header(CACHE_CONTROL, "no-store")
                .header(REFERRER_POLICY, "no-referrer")
                .header(VARY, "Accept-Language")
                .body(if is_head {
                    empty_body()
                } else {
                    full_body(html_bytes)
                })
                .unwrap())
        }
        (&Method::GET | &Method::HEAD, "/ca.cer") => {
            if !is_head {
                let _ = route.event_tx.send(OtaEvent::CaDownloaded);
            }
            Ok(Response::builder()
                .status(StatusCode::OK)
                .header(CONTENT_TYPE, "application/x-x509-ca-cert")
                .header(
                    CONTENT_DISPOSITION,
                    "inline; filename=\"ipatool-ota-ca.cer\"",
                )
                .header(CONTENT_LENGTH, state.ca_der.len())
                .header(CACHE_CONTROL, "no-store")
                .body(if is_head {
                    empty_body()
                } else {
                    full_body(state.ca_der.clone())
                })
                .unwrap())
        }
        (&Method::GET | &Method::HEAD, "/ca.mobileconfig") => {
            if !is_head {
                let _ = route.event_tx.send(OtaEvent::CaDownloaded);
            }
            let accept_lang = req
                .headers()
                .get(ACCEPT_LANGUAGE)
                .and_then(|v| v.to_str().ok());
            let lang = detect_landing_lang(accept_lang);
            let Ok(profile_xml) = build_ca_mobileconfig(&state.ca_der, &state.ca_fingerprint, lang)
            else {
                return Ok(Response::builder()
                    .status(StatusCode::INTERNAL_SERVER_ERROR)
                    .body(empty_body())
                    .unwrap());
            };
            Ok(Response::builder()
                .status(StatusCode::OK)
                .header(CONTENT_TYPE, "application/x-apple-aspen-config")
                .header(
                    CONTENT_DISPOSITION,
                    "inline; filename=\"ipatool-ota-ca.mobileconfig\"",
                )
                .header(CONTENT_LENGTH, profile_xml.len())
                .header(CACHE_CONTROL, "no-store")
                .header(VARY, "Accept-Language")
                .body(if is_head {
                    empty_body()
                } else {
                    full_body(Bytes::from(profile_xml))
                })
                .unwrap())
        }
        (&Method::OPTIONS, "/ping") => Ok(Response::builder()
            .status(StatusCode::NO_CONTENT)
            .header(ACCESS_CONTROL_ALLOW_ORIGIN, "*")
            .header(ACCESS_CONTROL_ALLOW_METHODS, "GET, HEAD, OPTIONS")
            .header(CACHE_CONTROL, "no-store")
            .body(empty_body())
            .unwrap()),
        (&Method::GET | &Method::HEAD, "/ping") => {
            if is_tls && !is_head {
                let _ = route.event_tx.send(OtaEvent::HttpsVerified);
            }
            Ok(Response::builder()
                .status(StatusCode::OK)
                .header(CONTENT_TYPE, "text/plain; charset=utf-8")
                .header(CONTENT_LENGTH, 2)
                .header(ACCESS_CONTROL_ALLOW_ORIGIN, "*")
                .header(CACHE_CONTROL, "no-store")
                .body(if is_head {
                    empty_body()
                } else {
                    full_body(Bytes::from_static(b"ok"))
                })
                .unwrap())
        }
        (&Method::GET | &Method::HEAD, "/manifest.plist") => {
            let _ = route.event_tx.send(OtaEvent::ManifestRequested);
            // On loopback, `appstored` and `nsurlsessiond` allow plain HTTP `http://127.0.0.1`
            // via CFNetwork's `ATSAllowsLocalNetworking` exemption — streaming directly over lo0
            // avoids TLS/mDNS fragility during background resume across iOS 15–27+.
            // For local-CA HTTPS `manifest.plist` on LAN, keep `software-package` over HTTPS so
            // Wi-Fi traffic remains encrypted (Zero-CA mode uses the external reflector instead).
            let ipa_url = if state.is_loopback {
                format!(
                    "http://127.0.0.1:{}/{}/app.ipa",
                    state.local_port, route.token
                )
            } else {
                let authority = resolve_request_authority(&req, &state);
                format!("https://{authority}/{}/app.ipa", route.token)
            };
            let Ok(xml) = build_manifest_plist(&ipa_url, &route.metadata) else {
                return Ok(Response::builder()
                    .status(StatusCode::INTERNAL_SERVER_ERROR)
                    .body(empty_body())
                    .unwrap());
            };
            Ok(Response::builder()
                .status(StatusCode::OK)
                .header(CONTENT_TYPE, "text/xml")
                .header(CONTENT_LENGTH, xml.len())
                .header(CACHE_CONTROL, "no-store")
                .body(if is_head {
                    empty_body()
                } else {
                    full_body(Bytes::from(xml))
                })
                .unwrap())
        }
        (&Method::HEAD, "/app.ipa") => {
            if !is_tls && !state.is_loopback && state.reflector_url.is_none() {
                return Ok(Response::builder()
                    .status(StatusCode::FORBIDDEN)
                    .body(empty_body())
                    .unwrap());
            }
            Ok(Response::builder()
                .status(StatusCode::OK)
                .header(CONTENT_TYPE, "application/octet-stream")
                .header(ACCEPT_RANGES, "bytes")
                .header(CONTENT_LENGTH, route.file_size)
                .body(empty_body())
                .unwrap())
        }
        (&Method::GET, "/app.ipa") => {
            if !is_tls && !state.is_loopback && state.reflector_url.is_none() {
                return Ok(Response::builder()
                    .status(StatusCode::FORBIDDEN)
                    .body(empty_body())
                    .unwrap());
            }
            Ok(serve_ipa_stream(&req, route).await)
        }
        _ => Ok(not_found_response()),
    }
}

async fn serve_ipa_stream(req: &Request<Incoming>, route: Arc<RouteState>) -> Response<OtaBody> {
    let total = route.file_size;
    let range_header = req.headers().get(RANGE).and_then(|v| v.to_str().ok());
    let (status, start, end, is_partial, is_resume_to_eof) =
        match range_header.and_then(|h| parse_byte_range(h, total)) {
            Some(RangeParse::Satisfiable {
                start: s,
                end: e,
                is_suffix,
            }) => (
                StatusCode::PARTIAL_CONTENT,
                s,
                e,
                true,
                !is_suffix && s > 0 && e + 1 == total,
            ),
            Some(RangeParse::Unsatisfiable) => {
                return Response::builder()
                    .status(StatusCode::RANGE_NOT_SATISFIABLE)
                    .header(CONTENT_RANGE, format!("bytes */{total}"))
                    .body(empty_body())
                    .unwrap();
            }
            None => (StatusCode::OK, 0, total - 1, false, false),
        };

    let mut file = match tokio::fs::File::open(&route.ipa_path).await {
        Ok(f) => f,
        Err(_) => {
            return Response::builder()
                .status(StatusCode::INTERNAL_SERVER_ERROR)
                .body(empty_body())
                .unwrap();
        }
    };

    if start > 0 && file.seek(SeekFrom::Start(start)).await.is_err() {
        return Response::builder()
            .status(StatusCode::INTERNAL_SERVER_ERROR)
            .body(empty_body())
            .unwrap();
    }

    let length = end - start + 1;

    {
        let mut tracker = route.tracker.lock().unwrap();
        if tracker.completed && start == 0 {
            *tracker = TransferTracker::default();
        }
        // A non-suffix `Range: bytes=<start>-` or `bytes=<start>-<total-1>` (with `start > 0`)
        // means the client (e.g. iOS `appstored` resuming after a mid-install force-kill, which
        // sends explicit `bytes=<start>-<total-1>`) already holds `0..start`. Credit that prefix
        // so progress starts at the resumed offset and reaches `TransferComplete` at EOF.
        // Suffix probes (`bytes=-64`) and mid-file slices (`end < total - 1`) leave
        // `is_resume_to_eof` false, so ZIP EOCD tail reads still never trigger premature completion.
        if is_resume_to_eof {
            tracker.cover(0, start);
        }
        if tracker.started_at.is_none() {
            tracker.started_at = Some(Instant::now());
            let _ = route.event_tx.send(OtaEvent::TransferStarted { total });
        }
    }

    let stream_state = StreamReadState {
        file,
        remaining: length,
        current_offset: start,
        route_state: route,
    };

    let byte_stream = stream::unfold(stream_state, |mut st| async move {
        if st.remaining == 0 {
            return None;
        }
        let to_read = (st.remaining as usize).min(STREAM_CHUNK_SIZE);
        let mut buf = vec![0u8; to_read];
        match st.file.read(&mut buf).await {
            Ok(0) => None,
            Ok(n) => {
                buf.truncate(n);
                st.remaining -= n as u64;
                st.current_offset += n as u64;
                record_chunk_progress(
                    &st.route_state,
                    n as u64,
                    st.current_offset,
                    st.remaining == 0,
                );
                Some((Ok(BodyFrame::data(Bytes::from(buf))), st))
            }
            Err(e) => Some((Err(e), st)),
        }
    });

    let body = StreamBody::new(byte_stream).boxed();
    let mut builder = Response::builder()
        .status(status)
        .header(CONTENT_TYPE, "application/octet-stream")
        .header(ACCEPT_RANGES, "bytes")
        .header(CONTENT_LENGTH, length);

    if is_partial {
        builder = builder.header(CONTENT_RANGE, format!("bytes {start}-{end}/{total}"));
    }

    builder.body(body).unwrap()
}

struct StreamReadState {
    file: tokio::fs::File,
    remaining: u64,
    current_offset: u64,
    route_state: Arc<RouteState>,
}

fn record_chunk_progress(
    route: &RouteState,
    chunk_len: u64,
    new_offset: u64,
    stream_finished: bool,
) {
    let mut tracker = route.tracker.lock().unwrap();
    tracker.bytes_transferred_in_session = tracker
        .bytes_transferred_in_session
        .saturating_add(chunk_len);
    tracker.cover(new_offset - chunk_len, new_offset);

    let now = Instant::now();
    let elapsed = tracker
        .started_at
        .map(|s| now.duration_since(s).as_secs_f64())
        .unwrap_or(0.0);
    let bytes_per_sec = if elapsed >= 0.05 {
        (tracker.bytes_transferred_in_session as f64 / elapsed) as u64
    } else {
        0
    };

    let should_emit_progress = stream_finished
        || tracker
            .last_emit
            .is_none_or(|last| now.duration_since(last) >= Duration::from_millis(80));

    if should_emit_progress {
        tracker.last_emit = Some(now);
        let _ = route.event_tx.send(OtaEvent::TransferProgress {
            sent: tracker.covered_bytes().min(route.file_size),
            total: route.file_size,
            bytes_per_sec,
        });
    }

    if !tracker.completed && tracker.covers_all(route.file_size) {
        tracker.completed = true;
        let _ = route.event_tx.send(OtaEvent::TransferComplete {
            total: route.file_size,
        });
    }
}

enum RangeParse {
    Satisfiable {
        start: u64,
        end: u64,
        /// `true` for suffix byte-range specs (`bytes=-N`), `false` for explicit-start ranges
        /// (`bytes=<start>-` and `bytes=<start>-<end>`).
        is_suffix: bool,
    },
    Unsatisfiable,
}

fn parse_byte_range(header: &str, total: u64) -> Option<RangeParse> {
    let spec = header.trim().strip_prefix("bytes=")?;
    // Per RFC 9110, fall back to 200 OK if multiple ranges are requested
    if spec.contains(',') {
        return None;
    }
    let (start_str, end_str) = spec.split_once('-')?;
    let start_str = start_str.trim();
    let end_str = end_str.trim();

    if start_str.is_empty() {
        // Suffix byte-range-spec: bytes=-500
        let suffix_len: u64 = end_str.parse().ok()?;
        if suffix_len == 0 || total == 0 {
            return Some(RangeParse::Unsatisfiable);
        }
        let start = total.saturating_sub(suffix_len);
        Some(RangeParse::Satisfiable {
            start,
            end: total - 1,
            is_suffix: true,
        })
    } else {
        let start: u64 = start_str.parse().ok()?;
        if start >= total {
            return Some(RangeParse::Unsatisfiable);
        }
        let end = if end_str.is_empty() {
            total - 1
        } else {
            let parsed_end: u64 = end_str.parse().ok()?;
            if parsed_end < start {
                return None;
            }
            parsed_end.min(total - 1)
        };
        Some(RangeParse::Satisfiable {
            start,
            end,
            is_suffix: false,
        })
    }
}

fn not_found_response() -> Response<OtaBody> {
    Response::builder()
        .status(StatusCode::NOT_FOUND)
        .header(CONTENT_TYPE, "text/plain; charset=utf-8")
        .body(full_body(Bytes::from_static(b"not found")))
        .unwrap()
}

fn resolve_request_authority(req: &Request<Incoming>, state: &ServerState) -> String {
    let Some(raw_host) = req.headers().get(HOST).and_then(|v| v.to_str().ok()) else {
        return state.default_authority.clone();
    };
    let trimmed = raw_host.trim();
    if trimmed.is_empty()
        || !trimmed
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | ':' | '-' | '[' | ']'))
    {
        return state.default_authority.clone();
    }
    // Ensure port is attached if client sent bare Host without :port
    if trimmed.starts_with('[') {
        if trimmed.contains("]:") {
            trimmed.to_string()
        } else {
            format!("{trimmed}:{}", state.local_port)
        }
    } else if trimmed.contains(':') {
        trimmed.to_string()
    } else {
        format!("{trimmed}:{}", state.local_port)
    }
}

#[derive(Debug, Clone)]
struct RawIpv4Iface {
    name: String,
    ip: Ipv4Addr,
    netmask: Ipv4Addr,
    has_broadcast: bool,
}

pub fn detect_lan_candidates() -> Result<Vec<LanCandidate>, IpaError> {
    if let Ok(ifaces) = if_addrs::get_if_addrs() {
        let raw: Vec<RawIpv4Iface> = ifaces
            .into_iter()
            .filter_map(|iface| match iface.addr {
                if_addrs::IfAddr::V4(v4) => Some(RawIpv4Iface {
                    name: iface.name,
                    ip: v4.ip,
                    netmask: v4.netmask,
                    has_broadcast: v4.broadcast.is_some(),
                }),
                if_addrs::IfAddr::V6(_) => None,
            })
            .collect();

        let ranked = rank_ipv4_interfaces(&raw);
        if !ranked.is_empty() {
            return Ok(ranked);
        }
    }

    Err(IpaError::Other(
        "could not auto-detect a LAN IP address; run `ipatool install <IPA> --host <LAN_IP>`"
            .into(),
    ))
}

fn is_excluded_ipv4(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    ip.is_loopback()
        || ip.is_unspecified()
        || ip.is_link_local()
        || ip.is_multicast()
        || ip.is_broadcast()
        // RFC 2544 benchmark block (198.18.0.0/15): used as Fake-IP / TUN gateway by
        // Surge, Clash, Mihomo, Sing-box, Shadowrocket, Quantumult X, Loon, Stash
        || (o[0] == 198 && (o[1] == 18 || o[1] == 19))
        // TEST-NET blocks (RFC 5737)
        || (o[0] == 192 && o[1] == 0 && o[2] == 2)
        || (o[0] == 198 && o[1] == 51 && o[2] == 100)
        || (o[0] == 203 && o[1] == 0 && o[2] == 113)
}

fn is_cgnat_or_tailscale(ip: Ipv4Addr) -> bool {
    let o = ip.octets();
    // 100.64.0.0/10 (RFC 6598, used by Tailscale)
    o[0] == 100 && (64..=127).contains(&o[1])
}

fn rank_ipv4_interfaces(ifaces: &[RawIpv4Iface]) -> Vec<LanCandidate> {
    let mut scored: Vec<(i32, LanCandidate, bool)> = Vec::new();

    for iface in ifaces {
        if is_excluded_ipv4(iface.ip) {
            continue;
        }
        let lower = iface.name.to_ascii_lowercase();
        // Hard-exclude macOS internal Apple Wireless Direct / Continuity / tunnel pseudo-devices
        if lower.starts_with("awdl")
            || lower.starts_with("llw")
            || lower.starts_with("anpi")
            || lower.starts_with("gif")
            || lower.starts_with("stf")
            || lower == "ap1"
        {
            continue;
        }

        let score = score_ipv4_interface(&lower, iface.ip, iface.netmask, iface.has_broadcast);
        let is_tailscale = is_cgnat_or_tailscale(iface.ip);
        scored.push((
            score,
            LanCandidate {
                interface: iface.name.clone(),
                ip: IpAddr::V4(iface.ip),
            },
            is_tailscale,
        ));
    }

    scored.sort_by(|a, b| {
        b.0.cmp(&a.0)
            .then_with(|| a.1.interface.cmp(&b.1.interface))
            .then_with(|| a.1.ip.to_string().cmp(&b.1.ip.to_string()))
    });

    let has_positive_physical = scored.iter().any(|(score, _, _)| *score > 0);
    let mut out: Vec<LanCandidate> = Vec::new();

    for (score, cand, is_tailscale) in scored {
        // When a real physical LAN interface exists, hide negative-score virtual/TUN/Docker
        // adapters except optional Tailscale/CGNAT addresses (useful via `n` switcher).
        if has_positive_physical && score <= 0 && !is_tailscale {
            continue;
        }
        if !out.iter().any(|existing| existing.ip == cand.ip) {
            out.push(cand);
        }
    }

    out
}

fn score_ipv4_interface(
    lower_name: &str,
    ip: Ipv4Addr,
    netmask: Ipv4Addr,
    has_broadcast: bool,
) -> i32 {
    let mut score = 0i32;

    let virtual_prefixes = [
        "utun",
        "tun",
        "tap",
        "wintun",
        "ppp",
        "wg",
        "wireguard",
        "clash",
        "mihomo",
        "surge",
        "sing",
        "meta",
        "vpn",
        "docker",
        "veth",
        "br-",
        "virbr",
        "vmnet",
        "vbox",
        "wsl",
        "vethernet",
        "hyper-v",
        "bridge",
    ];
    if virtual_prefixes
        .iter()
        .any(|p| lower_name.starts_with(p) || lower_name.contains(p))
    {
        score -= 500;
    }

    if matches!(lower_name, "en0" | "eth0" | "wlan0" | "wi-fi" | "wifi") {
        score += 120;
    } else if lower_name.starts_with("en")
        || lower_name.starts_with("eth")
        || lower_name.starts_with("wl")
        || lower_name.contains("ethernet")
    {
        score += 90;
    }

    if has_broadcast {
        score += 60;
    }

    let prefix_len = u32::from(netmask).leading_ones();
    if (16..=27).contains(&prefix_len) {
        score += 40;
    } else if prefix_len >= 30 {
        // /30, /31, /32 are point-to-point tunnel masks
        score -= 120;
    }

    let o = ip.octets();
    if o[0] == 192 && o[1] == 168 {
        score += 35;
    } else if o[0] == 10 {
        score += 30;
    } else if o[0] == 172 && (16..=31).contains(&o[1]) {
        score += 25;
    } else if is_cgnat_or_tailscale(ip) {
        score -= 40;
    }

    score
}

fn generate_session_token() -> Result<String, IpaError> {
    const ALPHABET: &[u8] = b"abcdefghjkmnpqrstuvwxyz23456789";
    let mut random = [0u8; 6];
    getrandom::fill(&mut random)
        .map_err(|e| IpaError::Other(format!("failed to generate random token: {e}")))?;
    Ok(random
        .iter()
        .map(|&b| ALPHABET[(b as usize) % ALPHABET.len()] as char)
        .collect())
}

fn deterministic_session_token(ca_fingerprint: &str, bundle_id: &str) -> String {
    use sha2::{Digest, Sha256};
    use std::fmt::Write;

    let mut hasher = Sha256::new();
    hasher.update(ca_fingerprint.as_bytes());
    hasher.update(b":");
    hasher.update(bundle_id.as_bytes());
    let digest = hasher.finalize();
    let mut out = String::with_capacity(12);
    for b in &digest[..6] {
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

fn deterministic_uuid(tag: &str, seed: &str) -> String {
    use sha2::{Digest, Sha256};

    let mut hasher = Sha256::new();
    hasher.update(tag.as_bytes());
    hasher.update(b":");
    hasher.update(seed.as_bytes());
    let mut b = [0u8; 16];
    b.copy_from_slice(&hasher.finalize()[..16]);
    // RFC 4122 version 4 / variant 1 formatting for Apple Configuration Profile UUIDs.
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    let u = u128::from_be_bytes(b);
    format!(
        "{:08X}-{:04X}-{:04X}-{:04X}-{:012X}",
        (u >> 96) as u32,
        (u >> 80) as u16,
        (u >> 64) as u16,
        (u >> 48) as u16,
        u & 0xffff_ffff_ffff
    )
}

fn build_ca_mobileconfig(
    ca_der: &[u8],
    ca_fingerprint: &str,
    lang: LandingLang,
) -> Result<Vec<u8>, IpaError> {
    let fp_slug: String = ca_fingerprint
        .chars()
        .filter(|c| c.is_ascii_hexdigit())
        .map(|c| c.to_ascii_lowercase())
        .collect();
    let slug = if fp_slug.is_empty() {
        "default".to_string()
    } else {
        fp_slug
    };

    let description = match lang {
        LandingLang::En => {
            "Installs the on-device Root CA certificate for offline ipatool OTA app installation. After installing this profile, enable full trust in Settings → General → About → Certificate Trust Settings."
        }
        LandingLang::Zh => {
            "安装本机离线 OTA 安装所需的本地根证书。安装此描述文件后，请前往「设置 → 通用 → 关于本机 → 证书信任设置」开启完全信任。"
        }
    };

    let mut cert_payload = plist::Dictionary::new();
    cert_payload.insert(
        "PayloadCertificateFileName".into(),
        plist::Value::String("ipatool-ota-ca.cer".into()),
    );
    cert_payload.insert("PayloadContent".into(), plist::Value::Data(ca_der.to_vec()));
    cert_payload.insert(
        "PayloadDescription".into(),
        plist::Value::String("ipatool Local OTA Root CA".into()),
    );
    cert_payload.insert(
        "PayloadDisplayName".into(),
        plist::Value::String("ipatool Local OTA Root CA".into()),
    );
    cert_payload.insert(
        "PayloadIdentifier".into(),
        plist::Value::String(format!("rs.ipatool.ota.ca.cert.{slug}")),
    );
    cert_payload.insert(
        "PayloadType".into(),
        plist::Value::String("com.apple.security.root".into()),
    );
    cert_payload.insert(
        "PayloadUUID".into(),
        plist::Value::String(deterministic_uuid("ipatool-ota-ca-cert", ca_fingerprint)),
    );
    cert_payload.insert("PayloadVersion".into(), plist::Value::Integer(1.into()));

    let mut profile = plist::Dictionary::new();
    profile.insert(
        "PayloadContent".into(),
        plist::Value::Array(vec![plist::Value::Dictionary(cert_payload)]),
    );
    profile.insert(
        "PayloadDescription".into(),
        plist::Value::String(description.into()),
    );
    profile.insert(
        "PayloadDisplayName".into(),
        plist::Value::String("ipatool Local OTA Root CA".into()),
    );
    profile.insert(
        "PayloadIdentifier".into(),
        plist::Value::String(format!("rs.ipatool.ota.ca.profile.{slug}")),
    );
    profile.insert(
        "PayloadOrganization".into(),
        plist::Value::String("ipatool-rs".into()),
    );
    profile.insert(
        "PayloadType".into(),
        plist::Value::String("Configuration".into()),
    );
    profile.insert(
        "PayloadUUID".into(),
        plist::Value::String(deterministic_uuid("ipatool-ota-ca-profile", ca_fingerprint)),
    );
    profile.insert("PayloadVersion".into(), plist::Value::Integer(1.into()));

    let mut xml = Vec::new();
    plist::to_writer_xml(&mut xml, &plist::Value::Dictionary(profile))
        .map_err(|e| IpaError::Other(format!("failed to serialize ca.mobileconfig: {e}")))?;
    Ok(xml)
}

fn extract_ipv4_and_port_from_authority(authority: &str) -> Option<(Ipv4Addr, Option<u16>)> {
    if authority.starts_with('[') {
        return None;
    }
    let (host_part, port) = match authority.rsplit_once(':') {
        Some((h, p)) => (h, Some(p.parse::<u16>().ok()?)),
        None => (authority, None),
    };
    Some((host_part.parse::<Ipv4Addr>().ok()?, port))
}

fn format_authority(host: &str, port: u16) -> String {
    if host.contains(':') && !host.starts_with('[') {
        format!("[{host}]:{port}")
    } else {
        format!("{host}:{port}")
    }
}

#[cfg(test)]
mod tests {
    use std::io::Write;

    use super::*;

    fn create_sample_ipa(path: &std::path::Path, payload_size: usize) -> Vec<u8> {
        let file = std::fs::File::create(path).unwrap();
        let mut zip = zip::ZipWriter::new(file);
        let opts = zip::write::SimpleFileOptions::default()
            .compression_method(zip::CompressionMethod::Stored);

        let mut info = plist::Dictionary::new();
        info.insert(
            "CFBundleIdentifier".into(),
            plist::Value::String("com.example.otatest".into()),
        );
        info.insert(
            "CFBundleShortVersionString".into(),
            plist::Value::String("3.1.0".into()),
        );
        info.insert(
            "CFBundleDisplayName".into(),
            plist::Value::String("OTA Test App".into()),
        );

        let mut info_bytes = Vec::new();
        plist::to_writer_binary(&mut info_bytes, &info).unwrap();

        zip.start_file("Payload/OtaTest.app/Info.plist", opts)
            .unwrap();
        zip.write_all(&info_bytes).unwrap();

        zip.start_file("Payload/OtaTest.app/OtaTest", opts).unwrap();
        let binary_data: Vec<u8> = (0..payload_size).map(|i| (i % 251) as u8).collect();
        zip.write_all(&binary_data).unwrap();
        zip.finish().unwrap();

        std::fs::read(path).unwrap()
    }

    #[tokio::test]
    async fn serves_http_landing_ca_and_https_manifest_and_ranged_ipa_on_single_port() {
        let base_dir =
            std::env::temp_dir().join(format!("ipatool_ota_srv_test_{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base_dir);
        std::fs::create_dir_all(&base_dir).unwrap();

        let ipa_path = base_dir.join("test.ipa");
        let expected_ipa_bytes = create_sample_ipa(&ipa_path, 150 * 1024);

        let mut cfg = OtaServerConfig::new(ipa_path.clone(), base_dir.join("ca"));
        cfg.host = Some("127.0.0.1".into());
        cfg.bind_ip = IpAddr::V4(Ipv4Addr::LOCALHOST);
        cfg.port = Some(0);

        let (server, mut rx) = OtaServer::start(cfg).await.unwrap();
        let info = server.info().clone();

        // 1. Plain HTTP client fetches landing page (default English + Accept-Language Chinese) and Root CA DER
        let plain_client = reqwest::Client::new();
        let landing_resp = plain_client.get(&info.landing_url).send().await.unwrap();
        assert_eq!(landing_resp.status(), reqwest::StatusCode::OK);
        assert_eq!(
            landing_resp
                .headers()
                .get("referrer-policy")
                .and_then(|v| v.to_str().ok()),
            Some("no-referrer")
        );
        let html = landing_resp.text().await.unwrap();
        assert!(html.contains("OTA Test App"));
        assert!(html.contains("com.example.otatest"));
        assert!(html.contains(r#"<html lang="en" data-lang="en">"#));

        let zh_landing = plain_client
            .get(&info.landing_url)
            .header("Accept-Language", "zh-CN,zh-Hans;q=0.9,en;q=0.8")
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        assert!(zh_landing.contains(r#"<html lang="zh-CN" data-lang="zh">"#));

        // RFC 1918 LAN Host enables Zero-CA reflector (preserving external mapped port from Host);
        // Tailscale CGNAT Host stays Local CA HTTPS.
        let lan_landing = plain_client
            .get(&info.landing_url)
            .header("Host", "192.168.0.108:9443")
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        assert!(lan_landing.contains("https://ota.claudx.top/v1/ping"));
        assert!(lan_landing.contains("ota.claudx.top%2Fv1%2Fm%2F"));
        let b64_start = lan_landing
            .find("ota.claudx.top%2Fv1%2Fm%2F")
            .expect("encoded reflector manifest URL")
            + "ota.claudx.top%2Fv1%2Fm%2F".len();
        let b64_end = lan_landing[b64_start..]
            .find("%2Fmanifest.plist")
            .expect("manifest.plist suffix")
            + b64_start;
        let decoded_lan_payload: serde_json::Value = serde_json::from_slice(
            &base64::Engine::decode(
                &base64::engine::general_purpose::URL_SAFE_NO_PAD,
                &lan_landing[b64_start..b64_end],
            )
            .unwrap(),
        )
        .unwrap();
        assert_eq!(decoded_lan_payload["h"], "192.168.0.108");
        assert_eq!(decoded_lan_payload["p"], 9443);

        let tailscale_landing = plain_client
            .get(&info.landing_url)
            .header("Host", format!("100.81.157.17:{}", info.port))
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        assert!(!tailscale_landing.contains("https://ota.claudx.top/v1/ping"));
        assert!(tailscale_landing.contains("Checking local HTTPS certificate trust…"));

        let ca_resp = plain_client.get(&info.ca_cert_url).send().await.unwrap();
        assert_eq!(ca_resp.status(), reqwest::StatusCode::OK);
        assert_eq!(
            ca_resp
                .headers()
                .get("content-type")
                .and_then(|v| v.to_str().ok()),
            Some("application/x-x509-ca-cert")
        );
        let ca_der = ca_resp.bytes().await.unwrap();

        // Plain HTTP .mobileconfig profile embeds the exact same Root CA DER with localized metadata.
        let profile_resp = plain_client
            .get(&info.ca_profile_url)
            .header("Accept-Language", "zh-CN")
            .send()
            .await
            .unwrap();
        assert_eq!(profile_resp.status(), reqwest::StatusCode::OK);
        assert_eq!(
            profile_resp
                .headers()
                .get("content-type")
                .and_then(|v| v.to_str().ok()),
            Some("application/x-apple-aspen-config")
        );
        let profile_bytes = profile_resp.bytes().await.unwrap();
        let profile_dict: plist::Dictionary = plist::from_bytes(&profile_bytes).unwrap();
        assert_eq!(
            profile_dict.get("PayloadType").and_then(|v| v.as_string()),
            Some("Configuration")
        );
        let profile_items = profile_dict
            .get("PayloadContent")
            .and_then(|v| v.as_array())
            .unwrap();
        assert_eq!(profile_items.len(), 1);
        assert_eq!(
            profile_items[0]
                .as_dictionary()
                .and_then(|d| d.get("PayloadContent"))
                .and_then(|v| v.as_data()),
            Some(ca_der.as_ref())
        );

        // Wrong token must 404
        let bad_resp = plain_client
            .get(format!("http://127.0.0.1:{}/wrongtoken", info.port))
            .send()
            .await
            .unwrap();
        assert_eq!(bad_resp.status(), reqwest::StatusCode::NOT_FOUND);

        // 2. Build an HTTPS client trusting ONLY the downloaded CA certificate (simulating iOS!)
        let root_cert = reqwest::Certificate::from_der(&ca_der).unwrap();
        let tls_client = reqwest::Client::builder()
            .add_root_certificate(root_cert)
            .build()
            .unwrap();

        // HTTPS ping on the EXACT SAME PORT
        let ping_url = format!("https://127.0.0.1:{}/{}/ping", info.port, info.token);
        let ping_resp = tls_client.get(&ping_url).send().await.unwrap();
        assert_eq!(ping_resp.status(), reqwest::StatusCode::OK);
        assert_eq!(ping_resp.text().await.unwrap(), "ok");

        // HTTPS manifest.plist (on loopback, software-package uses plain http://127.0.0.1)
        let manifest_resp = tls_client.get(&info.manifest_url).send().await.unwrap();
        assert_eq!(manifest_resp.status(), reqwest::StatusCode::OK);
        let manifest_bytes = manifest_resp.bytes().await.unwrap();
        let manifest_dict: plist::Dictionary = plist::from_bytes(&manifest_bytes).unwrap();
        assert!(manifest_dict.contains_key("items"));
        let manifest_ipa_url = manifest_dict["items"].as_array().unwrap()[0]
            .as_dictionary()
            .unwrap()["assets"]
            .as_array()
            .unwrap()[0]
            .as_dictionary()
            .unwrap()["url"]
            .as_string()
            .unwrap();
        assert_eq!(
            manifest_ipa_url,
            format!("http://127.0.0.1:{}/{}/app.ipa", info.port, info.token)
        );

        // HTTPS HEAD /app.ipa
        let head_resp = tls_client.head(&info.ipa_url).send().await.unwrap();
        assert_eq!(head_resp.status(), reqwest::StatusCode::OK);
        assert_eq!(
            head_resp
                .headers()
                .get("accept-ranges")
                .and_then(|v| v.to_str().ok()),
            Some("bytes")
        );

        // HTTPS suffix Range GET /app.ipa (ZIP tail preflight): reaching EOF is not completion.
        let tail_resp = tls_client
            .get(&info.ipa_url)
            .header("Range", "bytes=-64")
            .send()
            .await
            .unwrap();
        assert_eq!(tail_resp.status(), reqwest::StatusCode::PARTIAL_CONTENT);
        let tail_bytes = tail_resp.bytes().await.unwrap();
        assert_eq!(
            &tail_bytes[..],
            &expected_ipa_bytes[expected_ipa_bytes.len() - 64..]
        );
        let mut events = Vec::new();
        while let Ok(ev) = rx.try_recv() {
            events.push(ev);
        }
        assert!(
            !events
                .iter()
                .any(|e| matches!(e, OtaEvent::TransferComplete { .. }))
        );

        // HTTPS Partial Range GET /app.ipa (first 100 bytes)
        let part_resp = tls_client
            .get(&info.ipa_url)
            .header("Range", "bytes=0-99")
            .send()
            .await
            .unwrap();
        assert_eq!(part_resp.status(), reqwest::StatusCode::PARTIAL_CONTENT);
        let part_bytes = part_resp.bytes().await.unwrap();
        assert_eq!(&part_bytes[..], &expected_ipa_bytes[..100]);

        // HTTPS Remaining Range GET /app.ipa (100..end)
        let rest_resp = tls_client
            .get(&info.ipa_url)
            .header("Range", "bytes=100-")
            .send()
            .await
            .unwrap();
        assert_eq!(rest_resp.status(), reqwest::StatusCode::PARTIAL_CONTENT);
        let rest_bytes = rest_resp.bytes().await.unwrap();
        assert_eq!(&rest_bytes[..], &expected_ipa_bytes[100..]);

        // Verify all lifecycle events arrived
        while let Ok(ev) = rx.try_recv() {
            events.push(ev);
        }
        assert!(events.contains(&OtaEvent::LandingVisited));
        assert!(events.contains(&OtaEvent::CaDownloaded));
        assert!(events.contains(&OtaEvent::HttpsVerified));
        assert!(events.contains(&OtaEvent::ManifestRequested));
        assert!(
            events
                .iter()
                .any(|e| matches!(e, OtaEvent::TransferProgress { .. }))
        );
        assert!(events.contains(&OtaEvent::TransferComplete {
            total: expected_ipa_bytes.len() as u64,
        }));

        // 3. Simulate a restarted server where `appstored` resumes from a non-zero offset via an
        // explicit-end `Range: bytes=<offset>-<total-1>` request (as iOS `BackgroundDataTask` does)
        // without re-requesting `0..offset`.
        let mut cfg2 = OtaServerConfig::new(ipa_path.clone(), base_dir.join("ca"));
        cfg2.host = Some("127.0.0.1".into());
        cfg2.bind_ip = IpAddr::V4(Ipv4Addr::LOCALHOST);
        cfg2.port = Some(0);
        cfg2.deterministic_token = true;
        cfg2.reflector_url = None;
        let (server2, mut rx2) = OtaServer::start(cfg2).await.unwrap();
        assert!(!server2.is_reflector_enabled());
        let off_lan_landing = plain_client
            .get(&server2.info().landing_url)
            .header("Host", format!("192.168.0.108:{}", server2.info().port))
            .send()
            .await
            .unwrap()
            .text()
            .await
            .unwrap();
        assert!(!off_lan_landing.contains("https://ota.claudx.top/v1/ping"));
        assert!(off_lan_landing.contains("Checking local HTTPS certificate trust…"));
        let closed_resume_range = format!("bytes=4096-{}", expected_ipa_bytes.len() - 1);
        let resume_resp = tls_client
            .get(&server2.info().ipa_url)
            .header("Range", closed_resume_range)
            .send()
            .await
            .unwrap();
        assert_eq!(resume_resp.status(), reqwest::StatusCode::PARTIAL_CONTENT);
        let resume_bytes = resume_resp.bytes().await.unwrap();
        assert_eq!(&resume_bytes[..], &expected_ipa_bytes[4096..]);
        let mut events2 = Vec::new();
        while let Ok(ev) = rx2.try_recv() {
            events2.push(ev);
        }
        assert!(events2.contains(&OtaEvent::TransferComplete {
            total: expected_ipa_bytes.len() as u64,
        }));
        server2.shutdown();
        tokio::time::timeout(Duration::from_secs(2), server2.stopped())
            .await
            .expect("restarted server should stop cleanly");

        // Both clients still hold idle keep-alive connections; a graceful stop closes them.
        server.shutdown();
        tokio::time::timeout(Duration::from_secs(2), server.stopped())
            .await
            .expect("idle keep-alive connections should not delay the stop");
        let _ = std::fs::remove_dir_all(&base_dir);
    }

    #[test]
    fn transfer_tracker_merges_ranges_and_completes_only_on_full_coverage() {
        let mut tracker = TransferTracker::default();
        tracker.cover(900, 1000); // ZIP tail preflight
        assert_eq!(tracker.covered_bytes(), 100);
        assert!(!tracker.covers_all(1000));

        tracker.cover(0, 400);
        tracker.cover(300, 600); // overlapping re-read
        assert_eq!(tracker.covered, vec![(0, 600), (900, 1000)]);
        assert!(!tracker.covers_all(1000));

        tracker.cover(600, 900); // fills the gap exactly
        assert_eq!(tracker.covered, vec![(0, 1000)]);
        assert_eq!(tracker.covered_bytes(), 1000);
        assert!(tracker.covers_all(1000));
    }

    #[test]
    fn filters_proxy_tun_fake_ip_and_prefers_physical_wifi_lan() {
        let ifaces = vec![
            RawIpv4Iface {
                name: "lo0".into(),
                ip: Ipv4Addr::new(127, 0, 0, 1),
                netmask: Ipv4Addr::new(255, 0, 0, 0),
                has_broadcast: false,
            },
            RawIpv4Iface {
                name: "utun6".into(),
                // Surge / Clash / Sing-box TUN Fake-IP gateway
                ip: Ipv4Addr::new(198, 18, 0, 1),
                netmask: Ipv4Addr::new(255, 255, 255, 252),
                has_broadcast: false,
            },
            RawIpv4Iface {
                name: "utun7".into(),
                // Sing-box / Mihomo RFC1918 point-to-point TUN
                ip: Ipv4Addr::new(172, 19, 0, 1),
                netmask: Ipv4Addr::new(255, 255, 255, 252),
                has_broadcast: false,
            },
            RawIpv4Iface {
                name: "utun8".into(),
                // Tailscale CGNAT
                ip: Ipv4Addr::new(100, 81, 157, 17),
                netmask: Ipv4Addr::new(255, 255, 255, 255),
                has_broadcast: false,
            },
            RawIpv4Iface {
                name: "en0".into(),
                // Physical Wi-Fi LAN
                ip: Ipv4Addr::new(192, 168, 0, 113),
                netmask: Ipv4Addr::new(255, 255, 255, 0),
                has_broadcast: true,
            },
        ];

        let ranked = rank_ipv4_interfaces(&ifaces);
        assert_eq!(
            ranked,
            vec![
                LanCandidate {
                    interface: "en0".into(),
                    ip: IpAddr::V4(Ipv4Addr::new(192, 168, 0, 113)),
                },
                LanCandidate {
                    interface: "utun8".into(),
                    ip: IpAddr::V4(Ipv4Addr::new(100, 81, 157, 17)),
                },
            ]
        );
    }

    #[test]
    fn keeps_windows_mobile_hotspot_adapter() {
        // Windows reports FriendlyNames; Mobile Hotspot uses "Local Area Connection* N".
        let hotspot = RawIpv4Iface {
            name: "Local Area Connection* 10".into(),
            ip: Ipv4Addr::new(192, 168, 137, 1),
            netmask: Ipv4Addr::new(255, 255, 255, 0),
            has_broadcast: true,
        };
        assert_eq!(
            rank_ipv4_interfaces(&[hotspot]),
            vec![LanCandidate {
                interface: "Local Area Connection* 10".into(),
                ip: IpAddr::V4(Ipv4Addr::new(192, 168, 137, 1)),
            }]
        );
    }
}
