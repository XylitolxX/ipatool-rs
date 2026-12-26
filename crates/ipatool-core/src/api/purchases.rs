//! Apple App Store purchased / owned apps history (`MZPurchaseDaap` / DMAP).
//!
//! Queries Apple's cloud purchase-history DAAP service across both the mobile
//! Configurator storefront flavor (`,34`) and the Mac App Store flavor (`,13`),
//! returning owned iPhone, iPad, Apple Arcade, tvOS, visionOS, and macOS apps —
//! including delisted applications that no longer appear in public App Store
//! search or lookup endpoints.

use std::cmp::Ordering;
use std::collections::HashMap;
use std::io::Read;
use std::time::Duration;

use base64::Engine;
use flate2::read::GzDecoder;
use serde::{Deserialize, Serialize};
use time::{Month, OffsetDateTime, UtcOffset, Weekday};

use super::auth::ACTION_SIGNATURE_HEADER;
use crate::client::AppleClient;
use crate::error::{ClientError, StoreError};
use crate::model::app::{App, UNKNOWN_PRICE};
use crate::model::{Account, Platform};
use crate::sap::ActionSigner;

const PURCHASE_DAAP_BASE_URL: &str =
    "https://pd.itunes.apple.com/WebObjects/MZPurchaseDaap.woa/purchase";
const DAAP_REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
const MAX_DAAP_RESPONSE_BYTES: usize = 32 * 1024 * 1024;
const MAX_DMAP_DEPTH: usize = 16;

const MEDIA_KIND_IOS_APP: u64 = 131_072;
const MEDIA_KIND_ARCADE_APP: u64 = 262_144;
const MEDIA_KIND_MAC_APP: u64 = 67_108_864;

/// Storefront flavors queried to cover both mobile (iOS/iPadOS/tvOS/visionOS)
/// and native macOS software purchases.
const PURCHASE_STOREFRONT_FLAVORS: [&str; 2] = ["34", "13"];

pub const DEFAULT_PURCHASES_LIMIT: usize = 25;

/// An application owned by the authenticated Apple Account, as reported by
/// Apple's purchase-history DAAP database (including delisted apps).
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PurchasedApp {
    pub id: i64,
    pub bundle_id: String,
    pub name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub artwork_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub purchase_date: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub purchase_date_unix: Option<i64>,
    /// Platforms reported by Apple's purchase-history device mask (`aeMk` / `aeSS`).
    /// May be empty for legacy delisted apps or tvOS-only titles whose device bit
    /// is not encoded in `aeSS`.
    #[serde(default)]
    pub platforms: Vec<Platform>,
}

impl PurchasedApp {
    pub fn supports_platform(&self, platform: Platform) -> bool {
        self.platforms.contains(&platform)
    }

    /// Preferred default download platform based on reported ownership bits
    /// (falling back to [`Platform::IPhone`] when Apple omitted device bits).
    pub fn default_platform(&self) -> Platform {
        self.platforms.first().copied().unwrap_or(Platform::IPhone)
    }

    /// Constructs a local [`PurchasedApp`] snapshot stamped with the current UTC time
    /// when a license is newly claimed in a client session.
    pub fn from_newly_purchased(app: &App, platform: Platform) -> Self {
        let now = OffsetDateTime::now_utc();
        let artwork_url = ["artworkUrl512", "artworkUrl100", "artworkUrl60"]
            .into_iter()
            .find_map(|key| {
                app.extra
                    .get(key)
                    .and_then(serde_json::Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
                    .map(String::from)
            });
        Self {
            id: app.id,
            bundle_id: app.bundle_id.clone(),
            name: app.name.clone(),
            version: app.version.clone(),
            artwork_url,
            purchase_date: Some(format_iso8601_utc(now)),
            purchase_date_unix: Some(now.unix_timestamp()),
            platforms: vec![platform],
        }
    }

    /// Converts this purchased record into a core [`App`] suitable for download
    /// and version-history flows without requiring a public storefront lookup.
    pub fn to_app(&self) -> App {
        App {
            id: self.id,
            bundle_id: self.bundle_id.clone(),
            name: self.name.clone(),
            version: self.version.clone(),
            price: UNKNOWN_PRICE,
            extra: HashMap::new(),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct ListPurchasesOutput {
    pub count: usize,
    pub total_count: usize,
    pub page: usize,
    pub apps: Vec<PurchasedApp>,
}

/// Result of [`list_all_purchases_with_diagnostics`]: the merged app list
/// plus per-source counts and the Commerce source's failure, if any.
///
/// `daap_count` / `commerce_count` are the raw per-source row counts before
/// merging/deduping, so a `commerce_count` of 0 with a `commerce_error`
/// pinpoints the Commerce source (the one carrying delisted apps the DAAP
/// catalog omits) instead of silently returning a shorter list.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
pub struct PurchasesDiagnostics {
    pub apps: Vec<PurchasedApp>,
    pub daap_count: usize,
    pub commerce_count: usize,
    /// Sanitized Commerce failure summary (HTTP status + short body snippet,
    /// no credentials). `None` when Commerce succeeded — or when its failure
    /// was a token expiry, which is returned as an error instead so callers
    /// can refresh the session and retry.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub commerce_error: Option<String>,
}

/// Fetches, merges, and sorts (newest purchase first) all apps owned by `account`
/// across mobile (`,34`) and Mac (`,13`) storefronts.
///
/// Overlaps both unsigned DAAP `/login` requests with SAP session establishment,
/// then fetches both storefronts' `/update` and `/items` streams concurrently.
///
/// The DAAP catalog omits some historical / delisted purchases, so the result is
/// unioned with Apple's Commerce Purchase History (`/commerce/account/purchases`,
/// year by year back to 2008). Either source failing degrades to the other one
/// instead of failing the whole list; only if both fail is the DAAP error returned
/// (preserving the existing token-expired / re-login behaviour). The one
/// exception is a Commerce token expiry (HTTP 401/403): that is returned as an
/// error even when DAAP succeeded, so the caller can refresh the session and
/// retry instead of silently serving a list missing every delisted app.
pub async fn list_all_purchases(
    client: &AppleClient,
    account: &Account,
) -> Result<Vec<PurchasedApp>, ClientError> {
    Ok(list_all_purchases_with_diagnostics(client, account)
        .await?
        .apps)
}

/// [`list_all_purchases`] plus per-source diagnostics; see
/// [`PurchasesDiagnostics`].
pub async fn list_all_purchases_with_diagnostics(
    client: &AppleClient,
    account: &Account,
) -> Result<PurchasesDiagnostics, ClientError> {
    let (daap, commerce) = tokio::join!(
        list_all_purchases_at(client, account, PURCHASE_DAAP_BASE_URL, None),
        list_commerce_purchase_history(client, account),
    );
    combine_purchase_sources(daap, commerce)
}

fn combine_purchase_sources(
    daap: Result<Vec<PurchasedApp>, ClientError>,
    commerce: Result<Vec<PurchasedApp>, ClientError>,
) -> Result<PurchasesDiagnostics, ClientError> {
    match (daap, commerce) {
        (Ok(daap_apps), Ok(commerce_apps)) => Ok(PurchasesDiagnostics {
            daap_count: daap_apps.len(),
            commerce_count: commerce_apps.len(),
            commerce_error: None,
            apps: finalize_purchased_apps(daap_apps, commerce_apps),
        }),
        // A stale session must surface so the caller refreshes and retries;
        // degrading to DAAP-only here is exactly how delisted apps vanished
        // with no visible error.
        (Ok(_), Err(e)) if e.is_token_expired() => Err(e),
        (Ok(daap_apps), Err(e)) => Ok(PurchasesDiagnostics {
            daap_count: daap_apps.len(),
            commerce_count: 0,
            commerce_error: Some(diagnostic_error_summary(&e)),
            apps: daap_apps,
        }),
        (Err(_), Ok(commerce_apps)) if !commerce_apps.is_empty() => {
            let commerce_count = commerce_apps.len();
            let mut apps = merge_purchased_apps(commerce_apps);
            sort_purchased_apps_by_date(&mut apps);
            Ok(PurchasesDiagnostics {
                apps,
                daap_count: 0,
                commerce_count,
                commerce_error: None,
            })
        }
        (Err(e), _) => Err(e),
    }
}

/// One-line, credential-free summary of a source failure for diagnostics.
/// Commerce errors already carry a sanitized status/body snippet; this only
/// bounds the length and strips anything token-shaped that slipped through.
fn diagnostic_error_summary(error: &ClientError) -> String {
    sanitize_diagnostic_text(&error.to_string())
        .chars()
        .take(300)
        .collect()
}

async fn list_all_purchases_at(
    client: &AppleClient,
    account: &Account,
    base_url: &str,
    provided_signer: Option<&dyn ActionSigner>,
) -> Result<Vec<PurchasedApp>, ClientError> {
    let base_sf = storefront_base(&account.store_front)?;
    let sf_mobile = format!("{base_sf},{}", PURCHASE_STOREFRONT_FLAVORS[0]);
    let sf_mac = format!("{base_sf},{}", PURCHASE_STOREFRONT_FLAVORS[1]);

    let (mobile_session, mac_session, owned_signer) = tokio::try_join!(
        daap_login_at(client, account, &sf_mobile, base_url),
        daap_login_at(client, account, &sf_mac, base_url),
        async {
            if provided_signer.is_some() {
                return Ok(None);
            }
            let bag = crate::api::bag::fetch_bag(client).await?;
            let signer =
                crate::sap::new_default_signer(client, &bag.sap, client.hardware_id()).await?;
            Ok(Some(signer))
        }
    )?;

    let signer: &dyn ActionSigner = match provided_signer {
        Some(s) => s,
        None => owned_signer
            .as_ref()
            .expect("default signer initialized when none provided"),
    };

    let (mobile_apps, mac_apps) = tokio::try_join!(
        fetch_storefront_items_at(
            client,
            account,
            &sf_mobile,
            mobile_session,
            signer,
            base_url
        ),
        fetch_storefront_items_at(client, account, &sf_mac, mac_session, signer, base_url),
    )?;

    Ok(finalize_purchased_apps(mobile_apps, mac_apps))
}

/// Resolves an owned app by case-insensitive `bundle_id` from `account`'s purchase
/// history — allowing CLI workflows (`ipatool download -b ...`, `ipatool version list -b ...`)
/// to locate delisted apps that return 404 on the public iTunes Lookup API.
pub async fn find_purchased_app_by_bundle_id(
    client: &AppleClient,
    account: &Account,
    bundle_id: &str,
    preferred_platform: Option<Platform>,
) -> Result<Option<PurchasedApp>, ClientError> {
    let target = bundle_id.trim();
    if target.is_empty() {
        return Ok(None);
    }
    let apps = list_all_purchases(client, account).await?;
    Ok(select_matching_bundle(&apps, target, preferred_platform))
}

pub(crate) fn select_matching_bundle(
    apps: &[PurchasedApp],
    bundle_id: &str,
    preferred_platform: Option<Platform>,
) -> Option<PurchasedApp> {
    if let Some(plat) = preferred_platform
        && let Some(exact) = apps
            .iter()
            .find(|a| a.bundle_id.eq_ignore_ascii_case(bundle_id) && a.supports_platform(plat))
    {
        return Some(exact.clone());
    }
    apps.iter()
        .find(|a| a.bundle_id.eq_ignore_ascii_case(bundle_id))
        .cloned()
}

/// Filters a slice of purchased apps in memory by optional `platform` and case-insensitive
/// `search` substring (matching app name, bundle ID, or numeric Adam ID), then paginates
/// when `limit` is `Some(limit)`.
pub fn filter_and_paginate_purchases(
    apps: &[PurchasedApp],
    platform: Option<Platform>,
    search: Option<&str>,
    page: usize,
    limit: Option<usize>,
) -> ListPurchasesOutput {
    let page = if limit.is_none() { 1 } else { page.max(1) };
    let query = search
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(str::to_lowercase);

    let filtered: Vec<&PurchasedApp> = apps
        .iter()
        .filter(|app| match platform {
            Some(p) => app.supports_platform(p),
            None => true,
        })
        .filter(|app| match query.as_deref() {
            Some(q) => {
                app.name.to_lowercase().contains(q)
                    || app.bundle_id.to_lowercase().contains(q)
                    || app.id.to_string().contains(q)
            }
            None => true,
        })
        .collect();

    let total_count = filtered.len();
    let paged = match limit {
        Some(lim) if lim > 0 => {
            let start = page
                .saturating_sub(1)
                .checked_mul(lim)
                .unwrap_or(total_count);
            filtered
                .into_iter()
                .skip(start)
                .take(lim)
                .cloned()
                .collect()
        }
        Some(_) => Vec::new(),
        None => filtered.into_iter().cloned().collect(),
    };

    ListPurchasesOutput {
        count: paged.len(),
        total_count,
        page,
        apps: paged,
    }
}

fn storefront_base(store_front: &str) -> Result<&str, ClientError> {
    let base = store_front.split(',').next().unwrap_or("").trim();
    if base.is_empty() {
        return Err(ClientError::UnexpectedResponse(
            "account storefront is empty; re-run `ipatool auth login`".into(),
        ));
    }
    Ok(base)
}

fn media_kind_query() -> String {
    format!(
        "('com.apple.itunes.extended\\-media\\-kind:{MEDIA_KIND_IOS_APP}',\
         'com.apple.itunes.extended\\-media\\-kind:{MEDIA_KIND_ARCADE_APP}',\
         'com.apple.itunes.extended\\-media\\-kind:{MEDIA_KIND_MAC_APP}')"
    )
}

async fn daap_login_at(
    client: &AppleClient,
    account: &Account,
    store_front: &str,
    base_url: &str,
) -> Result<u32, ClientError> {
    let url = format!("{}/login", base_url.trim_end_matches('/'));
    let now = OffsetDateTime::now_utc();
    let data = send_daap_post(
        client,
        &url,
        account,
        store_front,
        None,
        Vec::new(),
        now,
        None,
        "purchase history login",
    )
    .await?;

    let session_id = first_dmap_u32(&data, *b"mlid")?.ok_or_else(|| {
        ClientError::UnexpectedResponse(
            "purchase history login response did not contain a valid session ID".into(),
        )
    })?;
    Ok(session_id)
}

async fn fetch_storefront_items_at(
    client: &AppleClient,
    account: &Account,
    store_front: &str,
    session_id: u32,
    signer: &dyn ActionSigner,
    base_url: &str,
) -> Result<Vec<PurchasedApp>, ClientError> {
    let base = base_url.trim_end_matches('/');
    let query = media_kind_query();

    let update_url = format!("{base}/update");
    let update_body = format!("session-id={session_id}&revision-number=(null)&query={query}");
    let update_data = send_daap_post(
        client,
        &update_url,
        account,
        store_front,
        Some("application/x-www-form-urlencoded"),
        update_body.into_bytes(),
        OffsetDateTime::now_utc(),
        Some(signer),
        "purchase history update",
    )
    .await?;

    let revision = first_dmap_u32(&update_data, *b"musr")?.ok_or_else(|| {
        ClientError::UnexpectedResponse(
            "purchase history update response did not contain a valid revision".into(),
        )
    })?;

    let now = OffsetDateTime::now_utc();
    let items_url = format!("{base}/databases/{revision}/items");
    let items_body =
        build_dmap_items_request_body(session_id, revision, &query, now.unix_timestamp());
    let items_data = send_daap_post(
        client,
        &items_url,
        account,
        store_front,
        Some("application/x-dmap-tagged"),
        items_body,
        now,
        Some(signer),
        "purchase history items",
    )
    .await?;

    parse_purchased_apps(&items_data)
}

#[allow(clippy::too_many_arguments)]
async fn send_daap_post(
    client: &AppleClient,
    url: &str,
    account: &Account,
    store_front: &str,
    content_type: Option<&str>,
    body: Vec<u8>,
    now: OffsetDateTime,
    signer: Option<&dyn ActionSigner>,
    label: &str,
) -> Result<Vec<u8>, ClientError> {
    let utc = now.to_offset(UtcOffset::UTC);
    let client_time = format_iso8601_utc(utc);
    let http_date = format_http_date(utc);

    let mut req = client
        .http()
        .post(url)
        .timeout(DAAP_REQUEST_TIMEOUT)
        .header("Accept", "*/*")
        .header("Accept-Encoding", "gzip")
        .header("Accept-Language", "en-us")
        .header("Client-Cloud-DAAP-Request-Reason", "5")
        .header("Client-Cloud-Purchase-Daap-Version", "1.1/Configurator-2.0")
        .header("Client-DAAP-Version", "3.12")
        // Akamai rejects empty POSTs (such as `/login`) with HTTP 411 Length Required
        // unless `Content-Length: 0` is sent explicitly.
        .header(reqwest::header::CONTENT_LENGTH, body.len())
        .header("Date", http_date)
        .header("iCloud-DSID", &account.directory_services_id)
        .header("X-Apple-I-Client-Time", client_time)
        .header("X-Apple-I-Locale", "en_US")
        .header("X-Apple-I-TimeZone", "UTC")
        .header("X-Apple-Store-Front", store_front)
        .header("X-Apple-TZ", "0")
        .header("X-Dsid", &account.directory_services_id)
        .header("X-Guid", client.guid())
        .header("X-Token", &account.password_token);

    if let Some(ct) = content_type {
        req = req.header("Content-Type", ct);
    }

    if let Some(signer) = signer {
        let sig = signer.sign(&body)?;
        let encoded = base64::engine::general_purpose::STANDARD.encode(&sig);
        req = req.header(ACTION_SIGNATURE_HEADER, encoded);
    }

    let resp = req.body(body).send().await?;
    let status = resp.status();
    if status == reqwest::StatusCode::UNAUTHORIZED {
        return Err(ClientError::Store(StoreError::PasswordTokenExpired));
    }
    if status != reqwest::StatusCode::OK {
        return Err(ClientError::UnexpectedResponse(format!(
            "{label} request returned HTTP {status}"
        )));
    }

    let is_gzip = resp
        .headers()
        .get(reqwest::header::CONTENT_ENCODING)
        .and_then(|v| v.to_str().ok())
        .is_some_and(|enc| {
            enc.split(',').any(|part| {
                part.trim().eq_ignore_ascii_case("gzip")
                    || part.trim().eq_ignore_ascii_case("x-gzip")
            })
        });

    let raw = resp.bytes().await?;
    let data = if is_gzip {
        decompress_gzip_bounded(&raw)?
    } else {
        Vec::from(raw)
    };

    check_dmap_status(label, &data)?;
    Ok(data)
}

fn decompress_gzip_bounded(compressed: &[u8]) -> Result<Vec<u8>, ClientError> {
    let mut decoder = GzDecoder::new(compressed).take((MAX_DAAP_RESPONSE_BYTES as u64) + 1);
    let mut out = Vec::new();
    decoder.read_to_end(&mut out).map_err(|e| {
        ClientError::UnexpectedResponse(format!(
            "failed to decompress gzipped purchase history response: {e}"
        ))
    })?;
    if out.len() > MAX_DAAP_RESPONSE_BYTES {
        return Err(ClientError::UnexpectedResponse(
            "decompressed purchase history response exceeds 32 MiB limit".into(),
        ));
    }
    Ok(out)
}

pub(crate) fn build_dmap_items_request_body(
    session_id: u32,
    revision: u32,
    query: &str,
    now_unix: i64,
) -> Vec<u8> {
    let ts = u32::try_from(now_unix.max(0)).unwrap_or(u32::MAX);
    let mut inner = Vec::with_capacity(73 + query.len());
    push_dmap_u32(&mut inner, *b"mstc", ts);
    push_dmap_u32(&mut inner, *b"mlid", session_id);
    push_dmap_u8(&mut inner, *b"mikd", 2);
    push_dmap_u32(&mut inner, *b"musr", revision);
    push_dmap_u32(&mut inner, *b"mder", 0);
    push_dmap_bytes(&mut inner, *b"mque", query.as_bytes());
    push_dmap_bytes(&mut inner, *b"aetl", &[]);

    let mut out = Vec::with_capacity(8 + inner.len());
    push_dmap_bytes(&mut out, *b"adsr", &inner);
    out
}

fn push_dmap_bytes(buf: &mut Vec<u8>, tag: [u8; 4], payload: &[u8]) {
    buf.extend_from_slice(&tag);
    buf.extend_from_slice(&(payload.len() as u32).to_be_bytes());
    buf.extend_from_slice(payload);
}

fn push_dmap_u8(buf: &mut Vec<u8>, tag: [u8; 4], value: u8) {
    push_dmap_bytes(buf, tag, &[value]);
}

fn push_dmap_u32(buf: &mut Vec<u8>, tag: [u8; 4], value: u32) {
    push_dmap_bytes(buf, tag, &value.to_be_bytes());
}

fn check_dmap_status(label: &str, data: &[u8]) -> Result<(), ClientError> {
    if let Some(status) = first_dmap_u64(data, *b"mstt")? {
        if status == 401 {
            return Err(ClientError::Store(StoreError::PasswordTokenExpired));
        }
        if status != 200 {
            return Err(ClientError::UnexpectedResponse(format!(
                "{label} response returned DAAP status {status}"
            )));
        }
    }
    Ok(())
}

fn first_dmap_u32(data: &[u8], target: [u8; 4]) -> Result<Option<u32>, ClientError> {
    match first_dmap_u64(data, target)? {
        Some(v) => u32::try_from(v).map(Some).map_err(|_| {
            ClientError::UnexpectedResponse(format!(
                "DMAP tag {} exceeds u32 range: {v}",
                String::from_utf8_lossy(&target)
            ))
        }),
        None => Ok(None),
    }
}

fn first_dmap_u64(data: &[u8], target: [u8; 4]) -> Result<Option<u64>, ClientError> {
    let mut found: Option<u64> = None;
    walk_dmap(data, 0, &mut |tag, payload| {
        if found.is_some() || tag != target {
            return Ok(());
        }
        found = Some(decode_dmap_uint(tag, payload)?);
        Ok(())
    })?;
    Ok(found)
}

pub(crate) fn parse_purchased_apps(data: &[u8]) -> Result<Vec<PurchasedApp>, ClientError> {
    let mut items = Vec::new();
    walk_dmap(data, 0, &mut |tag, payload| {
        if tag != *b"mlit" {
            return Ok(());
        }
        let app = parse_single_purchased_app(payload)?;
        if app.id > 0 {
            items.push(app);
        }
        Ok(())
    })?;
    Ok(items)
}

fn parse_single_purchased_app(data: &[u8]) -> Result<PurchasedApp, ClientError> {
    let mut id: i64 = 0;
    let mut bundle_id = String::new();
    let mut localized_name = String::new();
    let mut fallback_name = String::new();
    let mut version: Option<String> = None;
    let mut artwork_url: Option<String> = None;
    let mut artwork_template: Option<String> = None;
    let mut purchase_date_unix: Option<i64> = None;
    let mut media_kind: u64 = 0;
    let mut supported_products: u64 = 0;

    walk_dmap(data, 0, &mut |tag, payload| {
        match &tag {
            b"aeMk" => {
                media_kind = decode_dmap_uint(tag, payload)?;
            }
            b"aeSS" => {
                supported_products = decode_dmap_uint(tag, payload)?;
            }
            b"aeSI" => {
                id = decode_dmap_i64(tag, payload)?;
            }
            b"aeBI" => {
                bundle_id = String::from_utf8_lossy(payload).trim().to_string();
            }
            b"aeLN" => {
                localized_name = String::from_utf8_lossy(payload).trim().to_string();
            }
            b"minm" => {
                fallback_name = String::from_utf8_lossy(payload).trim().to_string();
            }
            b"aePd" => {
                let s = String::from_utf8_lossy(payload).trim().to_string();
                version = (!s.is_empty()).then_some(s);
            }
            b"aeCa" => {
                let s = String::from_utf8_lossy(payload).trim().to_string();
                if s.starts_with("https://") || s.starts_with("http://") {
                    artwork_url = Some(s);
                }
            }
            b"aecA" => {
                let s = String::from_utf8_lossy(payload).trim().to_string();
                if s.starts_with("https://") || s.starts_with("http://") {
                    artwork_template = Some(s);
                }
            }
            b"asdp" => {
                if let Ok(raw) = decode_dmap_uint(tag, payload)
                    && let Ok(secs) = i64::try_from(raw)
                    && secs > 0
                {
                    purchase_date_unix = Some(secs);
                }
            }
            _ => {}
        }
        Ok(())
    })?;

    let artwork_url = artwork_url.or_else(|| {
        artwork_template.map(|tpl| {
            tpl.replace("{w}", "512")
                .replace("{h}", "512")
                .replace("{f}", "jpg")
        })
    });

    let name = if !localized_name.is_empty() {
        localized_name
    } else if !fallback_name.is_empty() {
        fallback_name
    } else if !bundle_id.is_empty() {
        bundle_id.clone()
    } else {
        format!("App {id}")
    };

    let mut platforms = Vec::new();
    match media_kind {
        MEDIA_KIND_MAC_APP => {
            platforms.push(Platform::MacOS);
        }
        MEDIA_KIND_IOS_APP | MEDIA_KIND_ARCADE_APP => {
            for (mask, plat) in [
                (1u64, Platform::IPhone),
                (2u64, Platform::IPad),
                (16u64, Platform::VisionOS),
                (8u64, Platform::MacOS),
            ] {
                if supported_products & mask != 0 {
                    platforms.push(plat);
                }
            }
        }
        _ => {}
    }

    let purchase_date = purchase_date_unix
        .and_then(|ts| OffsetDateTime::from_unix_timestamp(ts).ok())
        .map(format_iso8601_utc);

    Ok(PurchasedApp {
        id,
        bundle_id,
        name,
        version,
        artwork_url,
        purchase_date,
        purchase_date_unix,
        platforms,
    })
}

fn decode_dmap_uint(tag: [u8; 4], payload: &[u8]) -> Result<u64, ClientError> {
    match payload.len() {
        1 => Ok(u64::from(payload[0])),
        2 => Ok(u64::from(u16::from_be_bytes(payload.try_into().unwrap()))),
        4 => Ok(u64::from(u32::from_be_bytes(payload.try_into().unwrap()))),
        8 => Ok(u64::from_be_bytes(payload.try_into().unwrap())),
        other => Err(ClientError::UnexpectedResponse(format!(
            "owned app tag {} has invalid integer length {other}",
            String::from_utf8_lossy(&tag)
        ))),
    }
}

fn decode_dmap_i64(tag: [u8; 4], payload: &[u8]) -> Result<i64, ClientError> {
    match payload.len() {
        4 => Ok(i64::from(u32::from_be_bytes(payload.try_into().unwrap()))),
        8 => {
            let raw = u64::from_be_bytes(payload.try_into().unwrap());
            i64::try_from(raw).map_err(|_| {
                ClientError::UnexpectedResponse(format!(
                    "owned app tag {} exceeds i64: {raw}",
                    String::from_utf8_lossy(&tag)
                ))
            })
        }
        other => Err(ClientError::UnexpectedResponse(format!(
            "owned app tag {} has invalid integer length {other}",
            String::from_utf8_lossy(&tag)
        ))),
    }
}

fn finalize_purchased_apps(
    mobile_apps: Vec<PurchasedApp>,
    mac_apps: Vec<PurchasedApp>,
) -> Vec<PurchasedApp> {
    let mut combined = Vec::with_capacity(mobile_apps.len() + mac_apps.len());
    combined.extend(mobile_apps);
    combined.extend(mac_apps);
    let mut merged = merge_purchased_apps(combined);
    sort_purchased_apps_by_date(&mut merged);
    merged
}

fn merge_purchased_apps(apps: Vec<PurchasedApp>) -> Vec<PurchasedApp> {
    let mut merged: Vec<PurchasedApp> = Vec::with_capacity(apps.len());
    let mut index_by_id: HashMap<i64, usize> = HashMap::with_capacity(apps.len());

    for app in apps {
        if let Some(&idx) = index_by_id.get(&app.id) {
            let existing = &mut merged[idx];
            for plat in app.platforms {
                if !existing.platforms.contains(&plat) {
                    existing.platforms.push(plat);
                }
            }
            if app.purchase_date_unix > existing.purchase_date_unix {
                existing.purchase_date_unix = app.purchase_date_unix;
                existing.purchase_date = app.purchase_date;
            }
            if existing.bundle_id.is_empty() && !app.bundle_id.is_empty() {
                existing.bundle_id = app.bundle_id;
            }
            // Commerce-history rows carry a real display name even when the DAAP
            // row fell back to `App <id>` (or vice versa); keep whichever is real.
            let existing_is_placeholder =
                existing.name.is_empty() || existing.name == format!("App {}", existing.id);
            if existing_is_placeholder && !app.name.is_empty() {
                existing.name = app.name;
            }
            if existing.version.is_none() && app.version.is_some() {
                existing.version = app.version;
            }
            if existing.artwork_url.is_none() && app.artwork_url.is_some() {
                existing.artwork_url = app.artwork_url;
            }
        } else {
            index_by_id.insert(app.id, merged.len());
            merged.push(app);
        }
    }

    merged
}

fn sort_purchased_apps_by_date(apps: &mut [PurchasedApp]) {
    // Stable sort: newest purchase timestamp first, missing timestamps last,
    // preserving server order on ties.
    apps.sort_by(
        |left, right| match (left.purchase_date_unix, right.purchase_date_unix) {
            (Some(l), Some(r)) => r.cmp(&l),
            (Some(_), None) => Ordering::Less,
            (None, Some(_)) => Ordering::Greater,
            (None, None) => Ordering::Equal,
        },
    );
}

fn walk_dmap<'a, F>(data: &'a [u8], depth: usize, visit: &mut F) -> Result<(), ClientError>
where
    F: FnMut([u8; 4], &'a [u8]) -> Result<(), ClientError>,
{
    if depth > MAX_DMAP_DEPTH {
        return Err(ClientError::UnexpectedResponse(
            "DMAP nesting is too deep".into(),
        ));
    }

    let mut offset = 0usize;
    while offset < data.len() {
        if data.len() - offset < 8 {
            return Err(ClientError::UnexpectedResponse(format!(
                "truncated DMAP tag header at byte {offset}"
            )));
        }

        let tag: [u8; 4] = data[offset..offset + 4].try_into().unwrap();
        let len = u32::from_be_bytes(data[offset + 4..offset + 8].try_into().unwrap()) as usize;
        let payload_start = offset + 8;
        let remaining = data.len() - payload_start;
        if len > remaining {
            return Err(ClientError::UnexpectedResponse(format!(
                "DMAP tag {} length {len} exceeds remaining response length {remaining}",
                String::from_utf8_lossy(&tag)
            )));
        }

        let end = payload_start + len;
        let payload = &data[payload_start..end];
        visit(tag, payload)?;

        if is_dmap_container(&tag) {
            walk_dmap(payload, depth + 1, visit)?;
        }

        offset = end;
    }

    Ok(())
}

const fn is_dmap_container(tag: &[u8; 4]) -> bool {
    matches!(
        tag,
        b"adbs"
            | b"adsr"
            | b"aply"
            | b"avdb"
            | b"mbcl"
            | b"mccr"
            | b"mcty"
            | b"mdcl"
            | b"mlcl"
            | b"mlog"
            | b"msrv"
            | b"mupd"
    )
}

fn format_iso8601_utc(dt: OffsetDateTime) -> String {
    let utc = dt.to_offset(UtcOffset::UTC);
    format!(
        "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
        utc.year(),
        utc.month() as u8,
        utc.day(),
        utc.hour(),
        utc.minute(),
        utc.second()
    )
}

fn format_http_date(dt: OffsetDateTime) -> String {
    let utc = dt.to_offset(UtcOffset::UTC);
    let weekday = match utc.weekday() {
        Weekday::Monday => "Mon",
        Weekday::Tuesday => "Tue",
        Weekday::Wednesday => "Wed",
        Weekday::Thursday => "Thu",
        Weekday::Friday => "Fri",
        Weekday::Saturday => "Sat",
        Weekday::Sunday => "Sun",
    };
    let month = match utc.month() {
        Month::January => "Jan",
        Month::February => "Feb",
        Month::March => "Mar",
        Month::April => "Apr",
        Month::May => "May",
        Month::June => "Jun",
        Month::July => "Jul",
        Month::August => "Aug",
        Month::September => "Sep",
        Month::October => "Oct",
        Month::November => "Nov",
        Month::December => "Dec",
    };
    format!(
        "{weekday}, {:02} {month} {:04} {:02}:{:02}:{:02} GMT",
        utc.day(),
        utc.year(),
        utc.hour(),
        utc.minute(),
        utc.second()
    )
}

// ---------------------------------------------------------------------------
// Commerce Purchase History (`/commerce/account/purchases`)
//
// Apple's JSON:API purchase-history endpoint lists every invoice on the
// account, including delisted / hidden apps that the DAAP catalog above no
// longer returns. It is queried one calendar year at a time
// (`range=<year>-all`, paginated with `page=N` until `is-complete`), back to
// the App Store's first year.
//
// Authentication is the fragile part. `X-Dsid` + `X-Token` alone are not
// enough: the endpoint also wants the login session cookies
// (`mz_at0-*` / `mz_at_ssl-*` / `itspod` / …). Those cookies are set by
// `auth.itunes.apple.com` or a pod host, often host-only and/or scoped to a
// non-`/` path, so reqwest's RFC 6265 cookie matching withholds them from
// `p<nn>-buy.itunes.apple.com/commerce/...` — and, being session cookies,
// they used to be dropped on save as well (see `client::cookie_jar`). The
// request therefore carries an explicit `Cookie` header built from the
// whole Apple cookie set, redirects are followed manually (max 4 hops) so
// the header is re-attached after the cross-host pod handshake instead of
// being stripped, a stale pod host (404 / 5xx / network error) falls back
// to the bare `buy.itunes.apple.com`, and 401/403 map to token-expired so
// the caller refreshes the session and retries.
// ---------------------------------------------------------------------------

const COMMERCE_FIRST_YEAR: i32 = 2008;
const COMMERCE_YEAR_CONCURRENCY: usize = 6;
const COMMERCE_MAX_PAGES_PER_YEAR: u32 = 1000;
const COMMERCE_REQUEST_TIMEOUT: Duration = Duration::from_secs(30);
const COMMERCE_MAX_REDIRECTS: usize = 4;
const COMMERCE_BARE_HOST: &str = "buy.itunes.apple.com";

/// Normalizes a pod identifier (`"36"`, `"p36"`, `" 36 "`) to bare digits.
fn normalize_pod(raw: Option<&str>) -> Option<String> {
    let pod = raw?.trim().strip_prefix('p').unwrap_or(raw?.trim());
    (!pod.is_empty() && pod.bytes().all(|b| b.is_ascii_digit())).then(|| pod.to_string())
}

fn commerce_host_for_pod(pod: Option<&str>) -> String {
    match normalize_pod(pod) {
        Some(pod) => format!("p{pod}-buy.itunes.apple.com"),
        None => COMMERCE_BARE_HOST.to_string(),
    }
}

/// Hosts to try for one page, in order: the account's pod host first, then
/// the bare host as fallback when the pod is stale. Just the bare host when
/// no pod is known.
fn commerce_host_candidates(host: &str) -> Vec<String> {
    if host == COMMERCE_BARE_HOST {
        vec![host.to_string()]
    } else {
        vec![host.to_string(), COMMERCE_BARE_HOST.to_string()]
    }
}

fn commerce_url(host: &str, year: i32, page: Option<u32>) -> String {
    let mut url =
        format!("https://{host}/commerce/account/purchases?isDeepLink=false&isJsonApiFormat=true");
    if let Some(page) = page.filter(|p| *p > 0) {
        url.push_str(&format!("&page={page}"));
    }
    url.push_str(&format!("&range={year}-all"));
    url
}

/// Fetches the account's full Commerce Purchase History, newest year first.
///
/// The most recent year's first page runs alone so the pod/cookie handshake
/// settles before the remaining years fan out in small concurrent batches.
/// Individual year failures are tolerated as long as at least one year
/// succeeds; an error is returned only when every year fails (or the
/// session token is rejected, which the caller must refresh first).
async fn list_commerce_purchase_history(
    client: &AppleClient,
    account: &Account,
) -> Result<Vec<PurchasedApp>, ClientError> {
    let current_year = OffsetDateTime::now_utc().year();
    // Prefer the pod captured at login; fall back to the `itspod` cookie,
    // which the pod handshake refreshes even when the stored account pod is
    // missing or stale.
    let pod = normalize_pod(account.pod.as_deref())
        .or_else(|| normalize_pod(client.apple_cookie_value("itspod").as_deref()));
    let host = commerce_host_for_pod(pod.as_deref());
    list_commerce_purchase_history_at(client, account, &host, current_year).await
}

async fn list_commerce_purchase_history_at(
    client: &AppleClient,
    account: &Account,
    host: &str,
    current_year: i32,
) -> Result<Vec<PurchasedApp>, ClientError> {
    let years: Vec<i32> = (COMMERCE_FIRST_YEAR..=current_year).rev().collect();
    let Some((&first_year, rest_years)) = years.split_first() else {
        return Ok(Vec::new());
    };

    let mut apps = Vec::new();
    let mut any_success = false;
    let mut last_error: Option<ClientError> = None;
    let mut work: Vec<CommerceYearWork> = Vec::new();

    // First page alone (pod/cookie handshake). A failure here used to abort
    // the whole Commerce source; now only a token rejection does, and other
    // years still get their chance.
    let mut seen_order_ids = std::collections::HashSet::new();
    match fetch_commerce_page(client, account, host, first_year, None, &mut seen_order_ids).await {
        Ok((first_apps, first_complete, first_new)) => {
            any_success = true;
            apps.extend(first_apps);
            if !first_complete && first_new > 0 {
                work.push(CommerceYearWork::RemainingPages {
                    year: first_year,
                    seen_order_ids,
                });
            }
        }
        Err(e) if e.is_token_expired() => return Err(e),
        Err(e) => last_error = Some(e),
    }
    work.extend(
        rest_years
            .iter()
            .map(|&year| CommerceYearWork::FullYear(year)),
    );

    // Sliding window instead of fixed batches: a slow year must not hold
    // up the next ones behind a join_all barrier (iPadn refills its task
    // group the same way).
    {
        use futures_util::stream::{FuturesUnordered, StreamExt};
        let mut pending = FuturesUnordered::new();
        let mut work_iter = work.iter();
        for item in work_iter.by_ref().take(COMMERCE_YEAR_CONCURRENCY) {
            pending.push(fetch_commerce_year_work(client, account, host, item));
        }
        while let Some(result) = pending.next().await {
            match result {
                Ok(year_apps) => {
                    any_success = true;
                    apps.extend(year_apps);
                }
                Err(e) if e.is_token_expired() => return Err(e),
                Err(e) => last_error = Some(e),
            }
            if let Some(item) = work_iter.next() {
                pending.push(fetch_commerce_year_work(client, account, host, item));
            }
        }
    }

    if !any_success {
        return Err(last_error.unwrap_or_else(|| {
            ClientError::UnexpectedResponse("commerce purchase history unavailable".into())
        }));
    }
    Ok(apps)
}

enum CommerceYearWork {
    FullYear(i32),
    RemainingPages {
        year: i32,
        seen_order_ids: std::collections::HashSet<String>,
    },
}

async fn fetch_commerce_year_work(
    client: &AppleClient,
    account: &Account,
    host: &str,
    work: &CommerceYearWork,
) -> Result<Vec<PurchasedApp>, ClientError> {
    match work {
        CommerceYearWork::FullYear(year) => {
            let mut seen = std::collections::HashSet::new();
            let (mut apps, complete, new) =
                fetch_commerce_page(client, account, host, *year, None, &mut seen).await?;
            if !complete && new > 0 {
                apps.extend(
                    fetch_commerce_remaining_pages(client, account, host, *year, seen).await?,
                );
            }
            Ok(apps)
        }
        CommerceYearWork::RemainingPages {
            year,
            seen_order_ids,
        } => {
            fetch_commerce_remaining_pages(client, account, host, *year, seen_order_ids.clone())
                .await
        }
    }
}

async fn fetch_commerce_remaining_pages(
    client: &AppleClient,
    account: &Account,
    host: &str,
    year: i32,
    mut seen_order_ids: std::collections::HashSet<String>,
) -> Result<Vec<PurchasedApp>, ClientError> {
    let mut apps = Vec::new();
    for page in 2..=COMMERCE_MAX_PAGES_PER_YEAR {
        let (page_apps, complete, new) =
            fetch_commerce_page(client, account, host, year, Some(page), &mut seen_order_ids)
                .await?;
        apps.extend(page_apps);
        if complete || new == 0 {
            break;
        }
    }
    Ok(apps)
}

/// One commerce page. Tries the pod host first and falls back to the bare
/// host when the pod looks stale (404 / 5xx / network error); a token
/// rejection (401/403) never falls back, it surfaces for session refresh.
/// Returns the parsed apps plus `(is_complete, new_invoice_count)`.
async fn fetch_commerce_page(
    client: &AppleClient,
    account: &Account,
    host: &str,
    year: i32,
    page: Option<u32>,
    seen_order_ids: &mut std::collections::HashSet<String>,
) -> Result<(Vec<PurchasedApp>, bool, usize), ClientError> {
    let candidates = commerce_host_candidates(host);
    let mut last_error: Option<ClientError> = None;
    for (index, candidate) in candidates.iter().enumerate() {
        let is_last = index + 1 == candidates.len();
        match fetch_commerce_page_from_host(client, account, candidate, year, page).await {
            Ok(body) => return parse_commerce_page(&body, seen_order_ids),
            Err(CommercePageError::Fallback(e)) if !is_last => {
                tracing::debug!(
                    host = candidate.as_str(),
                    "commerce page failed on pod host, retrying bare host: {e}"
                );
                last_error = Some(e);
            }
            Err(CommercePageError::Fallback(e) | CommercePageError::Fatal(e)) => {
                return Err(e);
            }
        }
    }
    Err(last_error.unwrap_or_else(|| {
        ClientError::UnexpectedResponse("commerce purchase history unavailable".into())
    }))
}

/// Why one host attempt failed: `Fallback` means the bare host may still
/// work (stale pod), `Fatal` means retrying another host will not help.
enum CommercePageError {
    Fallback(ClientError),
    Fatal(ClientError),
}

/// Whether an HTTP status from a pod host should trigger the bare-host
/// fallback. 401/403 are deliberately absent: those mean the session is
/// stale, not the pod.
fn commerce_status_falls_back(status: reqwest::StatusCode) -> bool {
    status == reqwest::StatusCode::NOT_FOUND || status.is_server_error()
}

async fn fetch_commerce_page_from_host(
    client: &AppleClient,
    account: &Account,
    host: &str,
    year: i32,
    page: Option<u32>,
) -> Result<Vec<u8>, CommercePageError> {
    let mut attempt = 0u32;
    loop {
        attempt += 1;
        match fetch_commerce_page_once(client, account, host, year, page).await {
            Ok(body) => return Ok(body),
            Err(CommerceAttemptError::RetryableStatus(status, summary)) if attempt < 3 => {
                tracing::debug!(
                    host,
                    %status,
                    attempt,
                    "commerce page retryable status: {summary}"
                );
                let backoff = if attempt == 1 {
                    Duration::from_millis(500)
                } else {
                    Duration::from_millis(1500)
                };
                tokio::time::sleep(backoff).await;
            }
            Err(CommerceAttemptError::RetryableStatus(status, summary)) => {
                let error = ClientError::UnexpectedResponse(format!(
                    "commerce purchase history request returned {summary}"
                ));
                return Err(if commerce_status_falls_back(status) {
                    CommercePageError::Fallback(error)
                } else {
                    CommercePageError::Fatal(error)
                });
            }
            Err(CommerceAttemptError::Page(e)) => return Err(e),
        }
    }
}

enum CommerceAttemptError {
    /// 429 / 5xx: worth a bounded retry on the same host first.
    RetryableStatus(reqwest::StatusCode, String),
    Page(CommercePageError),
}

/// One GET (plus manual redirect hops) against one host.
async fn fetch_commerce_page_once(
    client: &AppleClient,
    account: &Account,
    host: &str,
    year: i32,
    page: Option<u32>,
) -> Result<Vec<u8>, CommerceAttemptError> {
    let mut url = commerce_url(host, year, page);
    for _hop in 0..=COMMERCE_MAX_REDIRECTS {
        let mut req = client
            .http_no_redirect()
            .get(&url)
            .timeout(COMMERCE_REQUEST_TIMEOUT)
            .header("Accept", "application/json")
            .header("Accept-Language", "en-us")
            .header("X-Dsid", &account.directory_services_id)
            .header("X-Apple-Store-Front", &account.store_front)
            .header("X-Token", &account.password_token);
        // Explicit cookie header: see the section comment. Rebuilt per hop
        // so cookies absorbed from a redirect response are included.
        // (reqwest only adds its own RFC 6265-matched header when none is
        // present, and still absorbs every hop's Set-Cookie into the jar.)
        if let Some(cookie) = client.apple_cookie_header() {
            req = req.header(reqwest::header::COOKIE, cookie);
        }

        let resp = req.send().await.map_err(|e| {
            // Network-level failure on a pod host: the pod may be gone.
            CommerceAttemptError::Page(CommercePageError::Fallback(ClientError::Http(e)))
        })?;
        let status = resp.status();

        if status.is_redirection() {
            let location = resp
                .headers()
                .get(reqwest::header::LOCATION)
                .and_then(|v| v.to_str().ok())
                .map(str::to_string);
            let Some(location) = location else {
                return Err(commerce_status_error(status, resp).await);
            };
            url = resolve_commerce_redirect(&url, &location)
                .map_err(|e| CommerceAttemptError::Page(CommercePageError::Fatal(e)))?;
            continue;
        }

        if status == reqwest::StatusCode::UNAUTHORIZED || status == reqwest::StatusCode::FORBIDDEN {
            // Stale token/cookies. Surface as token-expired so the FFI layer
            // refreshes the session and retries, instead of silently
            // degrading to the DAAP-only list.
            let summary = commerce_response_summary(status, resp).await;
            tracing::warn!(
                host,
                "commerce purchase history rejected session: {summary}"
            );
            return Err(CommerceAttemptError::Page(CommercePageError::Fatal(
                ClientError::Store(StoreError::PasswordTokenExpired),
            )));
        }
        if status == reqwest::StatusCode::TOO_MANY_REQUESTS || status.is_server_error() {
            let summary = commerce_response_summary(status, resp).await;
            return Err(CommerceAttemptError::RetryableStatus(status, summary));
        }
        if status != reqwest::StatusCode::OK {
            return Err(commerce_status_error(status, resp).await);
        }
        return resp.bytes().await.map(|b| b.to_vec()).map_err(|e| {
            CommerceAttemptError::Page(CommercePageError::Fallback(ClientError::Http(e)))
        });
    }
    Err(CommerceAttemptError::Page(CommercePageError::Fatal(
        ClientError::UnexpectedResponse(format!(
            "commerce purchase history exceeded {COMMERCE_MAX_REDIRECTS} redirects"
        )),
    )))
}

/// Non-retryable HTTP failure, classified for pod fallback, with a sanitized
/// status/body summary for diagnostics.
async fn commerce_status_error(
    status: reqwest::StatusCode,
    resp: reqwest::Response,
) -> CommerceAttemptError {
    let summary = commerce_response_summary(status, resp).await;
    let error = ClientError::UnexpectedResponse(format!(
        "commerce purchase history request returned {summary}"
    ));
    CommerceAttemptError::Page(if commerce_status_falls_back(status) {
        CommercePageError::Fallback(error)
    } else {
        CommercePageError::Fatal(error)
    })
}

/// Resolves a redirect `Location` against the current URL, refusing to carry
/// the session headers/cookies anywhere but an Apple HTTPS host.
fn resolve_commerce_redirect(current: &str, location: &str) -> Result<String, ClientError> {
    let base = url::Url::parse(current)
        .map_err(|e| ClientError::UnexpectedResponse(format!("commerce redirect base URL: {e}")))?;
    let next = base
        .join(location)
        .map_err(|e| ClientError::UnexpectedResponse(format!("commerce redirect URL: {e}")))?;
    let host_ok = next
        .host_str()
        .is_some_and(|h| h == "apple.com" || h.ends_with(".apple.com"));
    if next.scheme() != "https" || !host_ok {
        return Err(ClientError::UnexpectedResponse(
            "commerce purchase history redirect left Apple hosts; refusing to follow".into(),
        ));
    }
    Ok(next.to_string())
}

/// `HTTP <status>: <first 200 chars of body, sanitized>` for diagnostics.
async fn commerce_response_summary(status: reqwest::StatusCode, resp: reqwest::Response) -> String {
    let body = resp.bytes().await.unwrap_or_default();
    format!(
        "HTTP {status}: {}",
        sanitize_diagnostic_text(&String::from_utf8_lossy(&body))
            .chars()
            .take(200)
            .collect::<String>()
    )
}

/// Collapses whitespace/control characters and redacts token-shaped runs
/// (long alphanumeric strings, long digit runs such as a DSID, and anything
/// containing `@`) so error summaries can be shown/logged safely.
fn sanitize_diagnostic_text(raw: &str) -> String {
    raw.split_whitespace()
        .map(|word| {
            let core = word.trim_matches(|c: char| !c.is_ascii_alphanumeric() && c != '@');
            let long_token = core.len() >= 24
                && core.bytes().all(|b| {
                    b.is_ascii_alphanumeric()
                        || matches!(b, b'-' | b'_' | b'.' | b'=' | b'+' | b'/')
                });
            let long_digits = core.len() >= 10 && core.bytes().all(|b| b.is_ascii_digit());
            if core.contains('@') || long_token || long_digits {
                "[redacted]".to_string()
            } else {
                word.chars().filter(|c| !c.is_control()).collect()
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

fn commerce_str(value: Option<&serde_json::Value>) -> String {
    match value {
        Some(serde_json::Value::String(s)) => s.trim().to_string(),
        Some(serde_json::Value::Number(n)) => n.to_string(),
        _ => String::new(),
    }
}

/// Platforms implied by a commerce item `kind`. Commerce rows have no device
/// mask, so an iOS app is listed for both iPhone and iPad (matching how the
/// DAAP rows for universal apps behave) instead of disappearing behind the
/// platform filter; DAAP metadata wins on merge when both sources know it.
fn commerce_platforms(kind: &str) -> Option<Vec<Platform>> {
    let normalized = kind.trim().to_ascii_lowercase();
    if normalized.is_empty() {
        return None;
    }
    let is_app = matches!(
        normalized.as_str(),
        "ios app" | "ipad app" | "mac app" | "apple tv app" | "tvos app" | "universal app" | "app"
    ) || normalized.ends_with(" app");
    if !is_app {
        return None;
    }
    Some(if normalized.contains("mac") {
        vec![Platform::MacOS]
    } else if normalized.contains("tv") {
        vec![Platform::AppleTV]
    } else if normalized.contains("ipad") && !normalized.contains("ios") {
        vec![Platform::IPad]
    } else {
        vec![Platform::IPhone, Platform::IPad]
    })
}

/// Parses one JSON:API commerce page:
/// `data.attributes.{is-complete,purchases[]}` where each purchase is an
/// invoice (`order-id`, `invoice-date`, `items[]`) and each item carries
/// `kind`, `item-id`, `item-name`/`item-title`, `purchase-date`.
/// Duplicate invoices (same `order-id`, seen on an earlier page) are skipped.
fn parse_commerce_page(
    data: &[u8],
    seen_order_ids: &mut std::collections::HashSet<String>,
) -> Result<(Vec<PurchasedApp>, bool, usize), ClientError> {
    let root: serde_json::Value = serde_json::from_slice(data).map_err(|e| {
        ClientError::UnexpectedResponse(format!("commerce purchase history JSON: {e}"))
    })?;
    let attributes = root
        .get("data")
        .and_then(|d| d.get("attributes"))
        .ok_or_else(|| {
            ClientError::UnexpectedResponse(
                "commerce purchase history response missing data.attributes".into(),
            )
        })?;
    let is_complete = attributes
        .get("is-complete")
        .or_else(|| attributes.get("isComplete"))
        .and_then(serde_json::Value::as_bool)
        .unwrap_or(true);
    let purchases = attributes
        .get("purchases")
        .and_then(serde_json::Value::as_array)
        .cloned()
        .unwrap_or_default();

    let mut apps = Vec::new();
    let mut new_invoices = 0usize;
    for invoice in &purchases {
        let order_id = commerce_str(invoice.get("order-id").or_else(|| invoice.get("orderId")));
        if !order_id.is_empty() && !seen_order_ids.insert(order_id) {
            continue;
        }
        new_invoices += 1;
        let invoice_date = commerce_str(
            invoice
                .get("invoice-date")
                .or_else(|| invoice.get("invoiceDate")),
        );
        let Some(items) = invoice.get("items").and_then(serde_json::Value::as_array) else {
            continue;
        };
        for item in items {
            let kind = commerce_str(item.get("kind"));
            let Some(platforms) = commerce_platforms(&kind) else {
                continue;
            };
            let raw_id = commerce_str(item.get("item-id").or_else(|| item.get("itemId")));
            let Ok(id) = raw_id.parse::<i64>() else {
                continue;
            };
            if id <= 0 {
                continue;
            }
            let mut name = commerce_str(item.get("item-name").or_else(|| item.get("itemName")));
            if name.is_empty() {
                name = commerce_str(item.get("item-title").or_else(|| item.get("itemTitle")));
            }
            if name.is_empty() {
                name = format!("App {id}");
            }
            let item_date = commerce_str(
                item.get("purchase-date")
                    .or_else(|| item.get("purchaseDate")),
            );
            let purchase_date_unix = parse_commerce_date(if item_date.is_empty() {
                &invoice_date
            } else {
                &item_date
            });
            let purchase_date = purchase_date_unix
                .and_then(|ts| OffsetDateTime::from_unix_timestamp(ts).ok())
                .map(format_iso8601_utc);
            apps.push(PurchasedApp {
                id,
                // Commerce rows carry no bundle ID; DAAP merge fills it in
                // when known, and download-by-id flows do not need it.
                bundle_id: String::new(),
                name,
                version: None,
                artwork_url: None,
                purchase_date,
                purchase_date_unix,
                platforms,
            });
        }
    }
    Ok((apps, is_complete, new_invoices))
}

/// Parses the date shapes Apple emits in commerce history: epoch seconds or
/// milliseconds, RFC 3339, `YYYY-MM-DD…`, CJK `YYYY年M月D日`, and English
/// `Nov 19, 2026` / `19 Nov 2026`. Returns UTC epoch seconds.
fn parse_commerce_date(raw: &str) -> Option<i64> {
    let text = raw
        .replace(['\u{00a0}', '\u{202f}'], " ")
        .trim()
        .to_string();
    if text.is_empty() {
        return None;
    }
    if let Ok(number) = text.parse::<f64>() {
        if number > 0.0 {
            let seconds = if number > 10_000_000_000.0 {
                number / 1000.0
            } else {
                number
            };
            return Some(seconds as i64);
        }
        return None;
    }
    if let Ok(dt) = OffsetDateTime::parse(&text, &time::format_description::well_known::Rfc3339) {
        return Some(dt.unix_timestamp());
    }
    // Numeric Y/M/D in any of `2026-11-19`, `2026/11/19`, `2026年11月19日`.
    let numbers: Vec<i64> = text
        .split(|c: char| !c.is_ascii_digit())
        .filter(|part| !part.is_empty())
        .filter_map(|part| part.parse().ok())
        .collect();
    if numbers.len() >= 3 && (2000..=2100).contains(&numbers[0]) {
        return civil_to_unix(numbers[0], numbers[1], numbers[2]);
    }
    // English month names, either order.
    const MONTHS: [&str; 12] = [
        "jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec",
    ];
    let lower = text.to_ascii_lowercase();
    let month = MONTHS
        .iter()
        .position(|m| lower.contains(m))
        .map(|idx| idx as i64 + 1)?;
    // Remaining numbers are day and year in some order; the year is the
    // four-digit one.
    let year = numbers
        .iter()
        .copied()
        .find(|n| (2000..=2100).contains(n))?;
    let day = numbers
        .iter()
        .copied()
        .find(|n| *n != year && (1..=31).contains(n))?;
    civil_to_unix(year, month, day)
}

fn civil_to_unix(year: i64, month: i64, day: i64) -> Option<i64> {
    if !(2000..=2100).contains(&year) || !(1..=12).contains(&month) || !(1..=31).contains(&day) {
        return None;
    }
    // Howard Hinnant's days-from-civil algorithm.
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y.rem_euclid(400);
    let mp = (month + 9).rem_euclid(12);
    let doy = (153 * mp + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    let days = era * 146_097 + doe - 719_468;
    Some(days * 86_400)
}

#[cfg(test)]
mod tests {
    use std::io::Write;
    use std::sync::Arc;
    use std::sync::atomic::{AtomicUsize, Ordering as AtomicOrdering};

    use flate2::Compression;
    use flate2::write::GzEncoder;
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    use super::*;

    struct StubSigner {
        calls: AtomicUsize,
    }

    impl ActionSigner for StubSigner {
        fn sign(&self, data: &[u8]) -> Result<Vec<u8>, ClientError> {
            self.calls.fetch_add(1, AtomicOrdering::SeqCst);
            Ok(format!("sig:{}", data.len()).into_bytes())
        }
    }

    fn dmap_tag(tag: [u8; 4], payload: &[u8]) -> Vec<u8> {
        let mut out = Vec::with_capacity(8 + payload.len());
        push_dmap_bytes(&mut out, tag, payload);
        out
    }

    fn dmap_u32(tag: [u8; 4], val: u32) -> Vec<u8> {
        dmap_tag(tag, &val.to_be_bytes())
    }

    fn dmap_u64(tag: [u8; 4], val: u64) -> Vec<u8> {
        dmap_tag(tag, &val.to_be_bytes())
    }

    fn dmap_str(tag: [u8; 4], val: &str) -> Vec<u8> {
        dmap_tag(tag, val.as_bytes())
    }

    fn make_mlit(
        id: u64,
        bundle_id: &str,
        name: &str,
        version: &str,
        media_kind: u32,
        products_mask: u32,
        purchase_ts: Option<u32>,
    ) -> Vec<u8> {
        let mut inner = Vec::new();
        inner.extend_from_slice(&dmap_u64(*b"aeSI", id));
        inner.extend_from_slice(&dmap_str(*b"aeBI", bundle_id));
        inner.extend_from_slice(&dmap_str(*b"aeLN", name));
        if !version.is_empty() {
            inner.extend_from_slice(&dmap_str(*b"aePd", version));
        }
        inner.extend_from_slice(&dmap_u32(*b"aeMk", media_kind));
        inner.extend_from_slice(&dmap_u32(*b"aeSS", products_mask));
        if let Some(ts) = purchase_ts {
            inner.extend_from_slice(&dmap_u32(*b"asdp", ts));
        }
        dmap_tag(*b"mlit", &inner)
    }

    #[test]
    fn formats_rfc7231_http_date_and_iso8601_utc() {
        let dt = OffsetDateTime::from_unix_timestamp(1_700_000_000).unwrap();
        assert_eq!(format_iso8601_utc(dt), "2023-11-14T22:13:20Z");
        assert_eq!(format_http_date(dt), "Tue, 14 Nov 2023 22:13:20 GMT");
    }

    #[test]
    fn builds_valid_dmap_items_request_body() {
        let query = media_kind_query();
        let body = build_dmap_items_request_body(42, 99, &query, 1_700_000_000);
        assert_eq!(
            first_dmap_u32(&body, *b"mstc").unwrap(),
            Some(1_700_000_000)
        );
        assert_eq!(first_dmap_u32(&body, *b"mlid").unwrap(), Some(42));
        assert_eq!(first_dmap_u32(&body, *b"musr").unwrap(), Some(99));
    }

    #[test]
    fn merges_mobile_and_mac_storefronts_sorts_by_date_and_filters() {
        let mobile_raw = {
            let mut mlcl = Vec::new();
            // Delisted legacy / tvOS app with no aeSS device bits and no timestamp
            mlcl.extend_from_slice(&make_mlit(
                101,
                "com.legacy.delisted",
                "Delisted Classic",
                "1.0",
                131_072,
                0,
                None,
            ));
            // Universal app (iPhone + iPad + visionOS = 1 | 2 | 16 = 19)
            mlcl.extend_from_slice(&make_mlit(
                202,
                "com.universal.suite",
                "Universal Suite",
                "3.4",
                131_072,
                19,
                Some(1_700_000_200),
            ));
            // iPhone-only app
            mlcl.extend_from_slice(&make_mlit(
                303,
                "com.dotgears.flap",
                "Flappy Bird",
                "1.2",
                131_072,
                1,
                Some(1_700_000_300),
            ));
            dmap_tag(*b"adbs", &dmap_tag(*b"mlcl", &mlcl))
        };

        let mac_raw = {
            let mut mlcl = Vec::new();
            // Same universal app also returned in Mac storefront with Mac media kind
            mlcl.extend_from_slice(&make_mlit(
                202,
                "com.universal.suite",
                "Universal Suite",
                "3.4",
                67_108_864,
                0,
                Some(1_700_000_250),
            ));
            // Standalone Mac app (newest purchase)
            mlcl.extend_from_slice(&make_mlit(
                404,
                "com.apple.dt.Xcode",
                "Xcode",
                "16.2",
                67_108_864,
                0,
                Some(1_700_000_500),
            ));
            dmap_tag(*b"adbs", &dmap_tag(*b"mlcl", &mlcl))
        };

        let mobile = parse_purchased_apps(&mobile_raw).unwrap();
        let mac = parse_purchased_apps(&mac_raw).unwrap();
        let all = finalize_purchased_apps(mobile, mac);

        // Ordered newest first, missing date last: 404 (500), 303 (300), 202 (250), 101 (None)
        let ids: Vec<i64> = all.iter().map(|a| a.id).collect();
        assert_eq!(ids, vec![404, 303, 202, 101]);

        let universal = all.iter().find(|a| a.id == 202).unwrap();
        assert_eq!(
            universal.platforms,
            vec![
                Platform::IPhone,
                Platform::IPad,
                Platform::VisionOS,
                Platform::MacOS
            ]
        );
        assert_eq!(universal.purchase_date_unix, Some(1_700_000_250));
        assert_eq!(all[0].default_platform(), Platform::MacOS);
        assert_eq!(all[3].default_platform(), Platform::IPhone);

        // Filtering by platform, search query, and pagination
        let mac_only = filter_and_paginate_purchases(&all, Some(Platform::MacOS), None, 1, Some(1));
        assert_eq!(mac_only.total_count, 2);
        assert_eq!(mac_only.count, 1);
        assert_eq!(mac_only.apps[0].id, 404);

        let mac_page2 =
            filter_and_paginate_purchases(&all, Some(Platform::MacOS), None, 2, Some(1));
        assert_eq!(mac_page2.apps[0].id, 202);

        let search_delisted = filter_and_paginate_purchases(&all, None, Some("flappy"), 1, None);
        assert_eq!(search_delisted.total_count, 1);
        assert_eq!(search_delisted.apps[0].bundle_id, "com.dotgears.flap");

        // Lookup by bundle ID for delisted CLI fallback
        let found = select_matching_bundle(&all, "COM.DOTGEARS.FLAP", Some(Platform::IPhone));
        assert_eq!(found.map(|a| a.id), Some(303));
    }

    #[test]
    fn maps_dmap_401_to_token_expired_keeps_403_as_refusal_and_handles_edge_frames() {
        let unauthorized = dmap_tag(*b"mlog", &dmap_u32(*b"mstt", 401));
        let err = check_dmap_status("login", &unauthorized).unwrap_err();
        assert!(err.is_token_expired());

        let forbidden = dmap_tag(*b"mlog", &dmap_u32(*b"mstt", 403));
        let err = check_dmap_status("login", &forbidden).unwrap_err();
        assert!(!err.is_token_expired());
        assert!(err.to_string().contains("403"));

        let truncated = b"adbs\x00\x00\x00\x10short";
        let err = parse_purchased_apps(truncated).unwrap_err();
        assert!(
            err.to_string()
                .contains("exceeds remaining response length")
        );

        // Non-ASCII unknown tag, malformed optional `asdp`, and artwork template (`aecA`) fallback.
        let mut inner = Vec::new();
        inner.extend_from_slice(&dmap_u64(*b"aeSI", 555));
        inner.extend_from_slice(&dmap_str(*b"aeBI", "com.example.uber"));
        inner.extend_from_slice(&dmap_str(*b"aeLN", "Über App"));
        inner.extend_from_slice(&dmap_u32(*b"aeMk", 131_072));
        inner.extend_from_slice(&dmap_u32(*b"aeSS", 1));
        inner.extend_from_slice(&dmap_str(
            *b"aecA",
            "https://is1-ssl.mzstatic.com/image/thumb/AppIcon.png/{w}x{h}bb.{f}",
        ));
        inner.extend_from_slice(&dmap_tag([0xA9, b'n', b'a', b'm'], b"opaque"));
        inner.extend_from_slice(&dmap_tag(*b"asdp", &[1, 2, 3]));
        let body = dmap_tag(*b"adbs", &dmap_tag(*b"mlcl", &dmap_tag(*b"mlit", &inner)));
        let parsed = parse_purchased_apps(&body).unwrap();
        assert_eq!(parsed.len(), 1);
        assert_eq!(parsed[0].purchase_date_unix, None);
        assert_eq!(
            parsed[0].artwork_url.as_deref(),
            Some("https://is1-ssl.mzstatic.com/image/thumb/AppIcon.png/512x512bb.jpg")
        );

        // Direct `aeCa` takes precedence over `aecA` template.
        inner.extend_from_slice(&dmap_str(
            *b"aeCa",
            "https://is1-ssl.mzstatic.com/image/thumb/DirectIcon.png/512x512bb.jpg",
        ));
        let body_direct = dmap_tag(*b"adbs", &dmap_tag(*b"mlcl", &dmap_tag(*b"mlit", &inner)));
        let parsed_direct = parse_purchased_apps(&body_direct).unwrap();
        assert_eq!(
            parsed_direct[0].artwork_url.as_deref(),
            Some("https://is1-ssl.mzstatic.com/image/thumb/DirectIcon.png/512x512bb.jpg")
        );

        // Unicode case-insensitive search and unbounded pagination ignore page > 1.
        let matched = filter_and_paginate_purchases(&parsed, None, Some("über"), 2, None);
        assert_eq!(matched.total_count, 1);
        assert_eq!(matched.count, 1);
        assert_eq!(matched.page, 1);
        assert_eq!(matched.apps[0].id, 555);
    }

    #[tokio::test]
    async fn end_to_end_daap_session_handles_concurrent_storefronts_signing_and_gzip() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();

        let server = tokio::spawn(async move {
            for _ in 0..6 {
                let (mut stream, _) = listener.accept().await.unwrap();
                tokio::spawn(async move {
                    let mut buf = vec![0u8; 8192];
                    let mut total = 0usize;
                    loop {
                        let n = stream.read(&mut buf[total..]).await.unwrap();
                        if n == 0 {
                            break;
                        }
                        total += n;
                        if let Some(hdr_end) =
                            buf[..total].windows(4).position(|w| w == b"\r\n\r\n")
                        {
                            let hdr_str = String::from_utf8_lossy(&buf[..hdr_end]);
                            let content_len = hdr_str
                                .lines()
                                .find_map(|l| {
                                    let (k, v) = l.split_once(':')?;
                                    k.trim()
                                        .eq_ignore_ascii_case("content-length")
                                        .then(|| v.trim().parse::<usize>().ok())
                                        .flatten()
                                })
                                .unwrap_or(0);
                            if total >= hdr_end + 4 + content_len {
                                break;
                            }
                        }
                    }

                    let req_text = String::from_utf8_lossy(&buf[..total]);
                    let req_lower = req_text.to_ascii_lowercase();
                    let first_line = req_text.lines().next().unwrap_or("");
                    let is_mac_sf = req_lower.contains("x-apple-store-front: 143441-1,13");
                    let has_sig = req_lower
                        .lines()
                        .any(|l| l.starts_with("x-apple-actionsignature:"));

                    let (body, gzip_it) = if first_line.contains("/login ") {
                        assert!(
                            req_lower.lines().any(|l| l.trim() == "content-length: 0"),
                            "/login POST must send explicit Content-Length: 0 for Akamai"
                        );
                        let sid = if is_mac_sf { 22 } else { 11 };
                        (dmap_tag(*b"mlog", &dmap_u32(*b"mlid", sid)), false)
                    } else if first_line.contains("/update ") {
                        assert!(has_sig, "/update must carry X-Apple-ActionSignature");
                        (dmap_tag(*b"mupd", &dmap_u32(*b"musr", 77)), false)
                    } else if first_line.contains("/databases/77/items ") {
                        assert!(has_sig, "/items must carry X-Apple-ActionSignature");
                        let item = if is_mac_sf {
                            make_mlit(
                                9002,
                                "com.example.macapp",
                                "Mac Pro Tool",
                                "2.1",
                                67_108_864,
                                0,
                                Some(1_710_000_000),
                            )
                        } else {
                            make_mlit(
                                9001,
                                "com.example.delisted",
                                "Delisted Gem",
                                "1.4",
                                131_072,
                                3,
                                Some(1_705_000_000),
                            )
                        };
                        (dmap_tag(*b"adbs", &dmap_tag(*b"mlcl", &item)), true)
                    } else {
                        panic!("unexpected path: {first_line}");
                    };

                    if gzip_it {
                        let mut enc = GzEncoder::new(Vec::new(), Compression::fast());
                        enc.write_all(&body).unwrap();
                        let compressed = enc.finish().unwrap();
                        let header = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/x-dmap-tagged\r\nContent-Encoding: gzip\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            compressed.len()
                        );
                        stream.write_all(header.as_bytes()).await.unwrap();
                        stream.write_all(&compressed).await.unwrap();
                    } else {
                        let header = format!(
                            "HTTP/1.1 200 OK\r\nContent-Type: application/x-dmap-tagged\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                            body.len()
                        );
                        stream.write_all(header.as_bytes()).await.unwrap();
                        stream.write_all(&body).await.unwrap();
                    }
                });
            }
        });

        let client = AppleClient::for_tests();
        let account = Account {
            email: "user@example.com".into(),
            password_token: "secret-token".into(),
            directory_services_id: "123456789".into(),
            name: "Test User".into(),
            store_front: "143441-1,29".into(),
            pod: None,
            password: None,
        };
        let signer = Arc::new(StubSigner {
            calls: AtomicUsize::new(0),
        });
        let base_url = format!("http://{addr}/WebObjects/MZPurchaseDaap.woa/purchase");

        let apps = list_all_purchases_at(&client, &account, &base_url, Some(signer.as_ref()))
            .await
            .expect("DAAP purchase history succeeds");

        server.await.unwrap();
        // 2 storefronts * 2 signed endpoints (/update + /items) = 4 SAP signatures
        assert_eq!(signer.calls.load(AtomicOrdering::SeqCst), 4);
        assert_eq!(apps.len(), 2);
        assert_eq!(apps[0].id, 9002);
        assert_eq!(apps[0].platforms, vec![Platform::MacOS]);
        assert_eq!(apps[1].id, 9001);
        assert_eq!(apps[1].name, "Delisted Gem");
        assert_eq!(apps[1].platforms, vec![Platform::IPhone, Platform::IPad]);
    }

    #[test]
    fn parses_commerce_page_filters_non_apps_and_dedupes_invoices() {
        let page = r#"{
            "data": {"attributes": {
                "is-complete": false,
                "purchases": [
                    {"order-id": "M123", "invoice-date": "Nov 19, 2026", "items": [
                        {"kind": "iOS App", "item-id": 111, "item-name": "Nocta"},
                        {"kind": "Song", "item-id": 222, "item-name": "A Song"},
                        {"kind": "Mac App", "item-id": "333", "item-title": "Mac Tool",
                         "purchase-date": "2020-01-02T03:04:05Z"}
                    ]},
                    {"order-id": "M124", "invoice-date": "2019年5月6日", "items": [
                        {"kind": "Apple TV App", "item-id": 444, "item-name": "TV Thing"}
                    ]}
                ]
            }}
        }"#;
        let mut seen = std::collections::HashSet::new();
        let (apps, complete, new) = parse_commerce_page(page.as_bytes(), &mut seen).unwrap();
        assert!(!complete);
        assert_eq!(new, 2);
        let ids: Vec<i64> = apps.iter().map(|a| a.id).collect();
        assert_eq!(ids, vec![111, 333, 444]);
        assert_eq!(apps[0].name, "Nocta");
        assert_eq!(apps[0].platforms, vec![Platform::IPhone, Platform::IPad]);
        assert_eq!(
            apps[0].purchase_date.as_deref(),
            Some("2026-11-19T00:00:00Z")
        );
        assert_eq!(apps[1].platforms, vec![Platform::MacOS]);
        assert_eq!(
            apps[1].purchase_date.as_deref(),
            Some("2020-01-02T03:04:05Z")
        );
        assert_eq!(apps[2].platforms, vec![Platform::AppleTV]);
        assert_eq!(
            apps[2].purchase_date.as_deref(),
            Some("2019-05-06T00:00:00Z")
        );

        // Same page again: every invoice is a duplicate, nothing new.
        let (apps2, _, new2) = parse_commerce_page(page.as_bytes(), &mut seen).unwrap();
        assert!(apps2.is_empty());
        assert_eq!(new2, 0);

        // Malformed envelope is an error the caller can degrade on.
        assert!(parse_commerce_page(b"{}", &mut seen).is_err());
        assert!(parse_commerce_page(b"not json", &mut seen).is_err());
    }

    #[test]
    fn parses_commerce_date_shapes() {
        assert_eq!(parse_commerce_date("1700000000"), Some(1_700_000_000));
        assert_eq!(parse_commerce_date("1700000000000"), Some(1_700_000_000));
        assert_eq!(
            parse_commerce_date("2023-11-14T22:13:20Z"),
            Some(1_700_000_000)
        );
        assert_eq!(parse_commerce_date("2023-11-14"), Some(1_699_920_000));
        assert_eq!(parse_commerce_date("Nov 14, 2023"), Some(1_699_920_000));
        assert_eq!(parse_commerce_date("14 Nov 2023"), Some(1_699_920_000));
        assert_eq!(parse_commerce_date("2023年11月14日"), Some(1_699_920_000));
        assert_eq!(parse_commerce_date(""), None);
        assert_eq!(parse_commerce_date("garbage"), None);
    }

    #[test]
    fn commerce_rows_fill_daap_gaps_and_survive_merge() {
        let daap = vec![PurchasedApp {
            id: 111,
            bundle_id: "com.example.nocta".into(),
            name: "App 111".into(),
            version: Some("1.0.4".into()),
            artwork_url: None,
            purchase_date: None,
            purchase_date_unix: None,
            platforms: vec![Platform::IPhone],
        }];
        let commerce = vec![
            PurchasedApp {
                id: 111,
                bundle_id: String::new(),
                name: "Nocta".into(),
                version: None,
                artwork_url: None,
                purchase_date: Some("2026-11-19T00:00:00Z".into()),
                purchase_date_unix: Some(1_795_046_400),
                platforms: vec![Platform::IPhone, Platform::IPad],
            },
            PurchasedApp {
                id: 999,
                bundle_id: String::new(),
                name: "Long Delisted".into(),
                version: None,
                artwork_url: None,
                purchase_date: Some("2012-03-04T00:00:00Z".into()),
                purchase_date_unix: Some(1_330_819_200),
                platforms: vec![Platform::IPhone, Platform::IPad],
            },
        ];
        let merged = finalize_purchased_apps(daap, commerce);
        assert_eq!(merged.len(), 2);
        // Newest first; DAAP bundle/version kept, commerce name/date filled in.
        assert_eq!(merged[0].id, 111);
        assert_eq!(merged[0].name, "Nocta");
        assert_eq!(merged[0].bundle_id, "com.example.nocta");
        assert_eq!(merged[0].version.as_deref(), Some("1.0.4"));
        assert_eq!(merged[0].purchase_date_unix, Some(1_795_046_400));
        assert_eq!(merged[1].id, 999);
        // Commerce-only delisted app is findable under the iPhone filter.
        let filtered = filter_and_paginate_purchases(
            &merged,
            Some(Platform::IPhone),
            Some("delisted"),
            1,
            None,
        );
        assert_eq!(filtered.total_count, 1);
        assert_eq!(filtered.apps[0].id, 999);
    }

    #[test]
    fn builds_commerce_urls_and_hosts() {
        assert_eq!(
            commerce_url("buy.itunes.apple.com", 2026, None),
            "https://buy.itunes.apple.com/commerce/account/purchases?isDeepLink=false&isJsonApiFormat=true&range=2026-all"
        );
        assert_eq!(
            commerce_url("p35-buy.itunes.apple.com", 2015, Some(3)),
            "https://p35-buy.itunes.apple.com/commerce/account/purchases?isDeepLink=false&isJsonApiFormat=true&page=3&range=2015-all"
        );
    }

    #[test]
    fn commerce_pod_hosts_and_bare_fallback_candidates() {
        assert_eq!(
            commerce_host_for_pod(Some("36")),
            "p36-buy.itunes.apple.com"
        );
        assert_eq!(
            commerce_host_for_pod(Some("p36")),
            "p36-buy.itunes.apple.com"
        );
        assert_eq!(
            commerce_host_for_pod(Some(" 36 ")),
            "p36-buy.itunes.apple.com"
        );
        assert_eq!(commerce_host_for_pod(Some("")), "buy.itunes.apple.com");
        assert_eq!(commerce_host_for_pod(Some("36x")), "buy.itunes.apple.com");
        assert_eq!(commerce_host_for_pod(None), "buy.itunes.apple.com");

        // Stale pod falls back to the bare host; bare host stands alone.
        assert_eq!(
            commerce_host_candidates("p36-buy.itunes.apple.com"),
            vec!["p36-buy.itunes.apple.com", "buy.itunes.apple.com"]
        );
        assert_eq!(
            commerce_host_candidates("buy.itunes.apple.com"),
            vec!["buy.itunes.apple.com"]
        );

        // Only stale-pod statuses fall back; auth rejections must not.
        assert!(commerce_status_falls_back(reqwest::StatusCode::NOT_FOUND));
        assert!(commerce_status_falls_back(
            reqwest::StatusCode::INTERNAL_SERVER_ERROR
        ));
        assert!(!commerce_status_falls_back(reqwest::StatusCode::FORBIDDEN));
        assert!(!commerce_status_falls_back(
            reqwest::StatusCode::UNAUTHORIZED
        ));
        assert!(!commerce_status_falls_back(
            reqwest::StatusCode::TOO_MANY_REQUESTS
        ));
    }

    #[test]
    fn commerce_redirects_stay_on_apple_https_hosts() {
        let current = commerce_url("buy.itunes.apple.com", 2026, None);
        assert_eq!(
            resolve_commerce_redirect(
                &current,
                "https://p36-buy.itunes.apple.com/commerce/account/purchases?range=2026-all"
            )
            .unwrap(),
            "https://p36-buy.itunes.apple.com/commerce/account/purchases?range=2026-all"
        );
        assert!(resolve_commerce_redirect(&current, "/commerce/account/purchases").is_ok());
        // Session headers/cookies must never follow a redirect off Apple.
        assert!(resolve_commerce_redirect(&current, "https://evil.example.com/x").is_err());
        assert!(resolve_commerce_redirect(&current, "http://p36-buy.itunes.apple.com/x").is_err());
        assert!(
            resolve_commerce_redirect(&current, "https://buy.itunes.apple.com.evil.com/x").is_err()
        );
    }

    #[test]
    fn diagnostic_summaries_redact_tokens_dsids_and_emails() {
        let summary = sanitize_diagnostic_text(
            "denied for user@example.com dsid 12345678901 token abcdefghijklmnopqrstuvwxyz0123456789\nretry",
        );
        assert_eq!(
            summary,
            "denied for [redacted] dsid [redacted] token [redacted] retry"
        );
        assert_eq!(
            sanitize_diagnostic_text("  HTTP   404\tNot Found  "),
            "HTTP 404 Not Found"
        );
    }

    fn diag_app(id: i64) -> PurchasedApp {
        PurchasedApp {
            id,
            bundle_id: String::new(),
            name: format!("App {id}"),
            version: None,
            artwork_url: None,
            purchase_date: None,
            purchase_date_unix: None,
            platforms: vec![Platform::IPhone],
        }
    }

    #[test]
    fn combine_sources_reports_counts_and_commerce_error() {
        let ok =
            combine_purchase_sources(Ok(vec![diag_app(1)]), Ok(vec![diag_app(1), diag_app(2)]))
                .unwrap();
        assert_eq!(ok.daap_count, 1);
        assert_eq!(ok.commerce_count, 2);
        assert_eq!(ok.commerce_error, None);
        assert_eq!(ok.apps.len(), 2);

        // Non-auth Commerce failure degrades to DAAP but is now visible.
        let degraded = combine_purchase_sources(
            Ok(vec![diag_app(1)]),
            Err(ClientError::UnexpectedResponse(
                "commerce purchase history request returned HTTP 404 Not Found: nope".into(),
            )),
        )
        .unwrap();
        assert_eq!(degraded.apps.len(), 1);
        assert_eq!(degraded.commerce_count, 0);
        assert!(
            degraded
                .commerce_error
                .as_deref()
                .is_some_and(|e| e.contains("404")),
            "{:?}",
            degraded.commerce_error
        );

        // Commerce token expiry surfaces for session refresh even though
        // DAAP succeeded.
        let expired = combine_purchase_sources(
            Ok(vec![diag_app(1)]),
            Err(ClientError::Store(StoreError::PasswordTokenExpired)),
        )
        .unwrap_err();
        assert!(expired.is_token_expired());

        // DAAP failure with Commerce rows still lists the delisted apps.
        let commerce_only = combine_purchase_sources(
            Err(ClientError::UnexpectedResponse("daap down".into())),
            Ok(vec![diag_app(7)]),
        )
        .unwrap();
        assert_eq!(commerce_only.daap_count, 0);
        assert_eq!(commerce_only.commerce_count, 1);
        assert_eq!(commerce_only.apps[0].id, 7);

        // Both failing returns the DAAP error (existing re-login behaviour).
        let both = combine_purchase_sources(
            Err(ClientError::Store(StoreError::PasswordTokenExpired)),
            Err(ClientError::UnexpectedResponse("commerce down".into())),
        )
        .unwrap_err();
        assert!(both.is_token_expired());
    }
}
