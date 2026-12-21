use std::net::Ipv4Addr;

use base64::Engine;
use serde::Serialize;

use crate::error::IpaError;
use crate::ipa::info::IpaMetadata;

/// Default stateless HTTPS manifest reflector endpoint for zero-CA iOS loopback & LAN OTA installation.
pub const DEFAULT_OTA_REFLECTOR_URL: &str = "https://ota.claudx.top";
/// Default health-check endpoint for [`DEFAULT_OTA_REFLECTOR_URL`].
pub const DEFAULT_OTA_REFLECTOR_PING_URL: &str = "https://ota.claudx.top/v1/ping";

const MAX_ENCODED_PAYLOAD_LEN: usize = 2048;
const MAX_BUNDLE_ID_UTF16_LEN: usize = 255;
const MAX_VERSION_UTF16_LEN: usize = 64;
const MAX_TITLE_UTF16_LEN: usize = 255;

/// Returns `true` when `ip` is eligible for iOS `ATSAllowsLocalNetworking` plain-HTTP
/// `software-package` delivery via the stateless HTTPS manifest reflector:
/// loopback `127.0.0.1` or RFC 1918 private LAN (`10/8`, `172.16/12`, `192.168/16`).
///
/// Tailscale / CGNAT (`100.64.0.0/10`) and public IPs are intentionally excluded because Apple's
/// `CFNetwork` ATS blocks cleartext HTTP to non-RFC-1918 remote peers (`NSURLError -1022`).
pub fn is_reflector_allowed_ipv4(ip: Ipv4Addr) -> bool {
    ip == Ipv4Addr::LOCALHOST || ip.is_private()
}

pub fn build_manifest_plist(ipa_url: &str, meta: &IpaMetadata) -> Result<Vec<u8>, IpaError> {
    let mut asset = plist::Dictionary::new();
    asset.insert(
        "kind".into(),
        plist::Value::String("software-package".into()),
    );
    asset.insert("url".into(), plist::Value::String(ipa_url.into()));

    let mut metadata = plist::Dictionary::new();
    metadata.insert(
        "bundle-identifier".into(),
        plist::Value::String(meta.bundle_id.clone()),
    );
    metadata.insert(
        "bundle-version".into(),
        plist::Value::String(meta.bundle_version.clone()),
    );
    metadata.insert("kind".into(), plist::Value::String("software".into()));
    metadata.insert(
        "title".into(),
        plist::Value::String(meta.display_name.clone()),
    );

    let mut item = plist::Dictionary::new();
    item.insert(
        "assets".into(),
        plist::Value::Array(vec![plist::Value::Dictionary(asset)]),
    );
    item.insert("metadata".into(), plist::Value::Dictionary(metadata));

    let mut root = plist::Dictionary::new();
    root.insert(
        "items".into(),
        plist::Value::Array(vec![plist::Value::Dictionary(item)]),
    );

    let mut xml = Vec::new();
    plist::to_writer_xml(&mut xml, &plist::Value::Dictionary(root))
        .map_err(|e| IpaError::Other(format!("failed to serialize manifest.plist: {e}")))?;
    Ok(xml)
}

pub fn build_itms_services_url(manifest_https_url: &str) -> String {
    format!(
        "itms-services://?action=download-manifest&url={}",
        encode_uri_component(manifest_https_url)
    )
}

#[derive(Serialize)]
struct ReflectorPayload<'a> {
    b: &'a str,
    v: &'a str,
    t: &'a str,
    p: u16,
    k: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    h: Option<String>,
}

/// Validates and normalizes an HTTPS OTA manifest reflector base URL (stripping trailing slashes).
pub fn normalize_reflector_base_url(raw: &str) -> Result<String, IpaError> {
    let trimmed = raw.trim().trim_end_matches('/');
    let parsed = url::Url::parse(trimmed)
        .map_err(|e| IpaError::Other(format!("invalid OTA reflector URL '{raw}': {e}")))?;
    if parsed.scheme() != "https" {
        return Err(IpaError::Other(
            "OTA reflector URL must use https://".into(),
        ));
    }
    if parsed.host_str().is_none_or(|h| h.is_empty()) {
        return Err(IpaError::Other(
            "OTA reflector URL is missing a host".into(),
        ));
    }
    if parsed.query().is_some() || parsed.fragment().is_some() {
        return Err(IpaError::Other(
            "OTA reflector base URL must not contain query or fragment".into(),
        ));
    }
    Ok(trimmed.to_string())
}

/// Parses a user-supplied reflector setting (`"off"` to disable Zero-CA, or an `https://` URL).
pub fn parse_reflector_setting(raw: &str) -> Result<Option<String>, IpaError> {
    let trimmed = raw.trim();
    if trimmed.eq_ignore_ascii_case("off") {
        return Ok(None);
    }
    normalize_reflector_base_url(trimmed).map(Some)
}

/// Returns the health-check endpoint `{reflector_base}/v1/ping`.
pub fn reflector_ping_url(reflector_base_url: &str) -> Result<String, IpaError> {
    let base = normalize_reflector_base_url(reflector_base_url)?;
    Ok(format!("{base}/v1/ping"))
}

fn has_control_chars(s: &str) -> bool {
    s.chars().any(|c| c <= '\u{001F}' || c == '\u{007F}')
}

fn utf16_len(s: &str) -> usize {
    s.encode_utf16().count()
}

fn sanitize_reflector_title(display_name: &str, fallback_bundle_id: &str) -> String {
    let cleaned: String = display_name
        .chars()
        .map(|c| {
            if c <= '\u{001F}' || c == '\u{007F}' {
                ' '
            } else {
                c
            }
        })
        .collect();
    let trimmed = cleaned.trim();
    let source = if trimmed.is_empty() {
        fallback_bundle_id
    } else {
        trimmed
    };
    let mut out = String::with_capacity(source.len().min(MAX_TITLE_UTF16_LEN * 3));
    let mut units = 0usize;
    for ch in source.chars() {
        let next_units = units + ch.len_utf16();
        if next_units > MAX_TITLE_UTF16_LEN {
            break;
        }
        out.push(ch);
        units = next_units;
    }
    out.trim_end().to_string()
}

/// Builds a path-based Base64URL HTTPS manifest URL targeting `host` (omitted / `127.0.0.1` for
/// on-device loopback, or an RFC 1918 private LAN IPv4 for desktop wireless QR OTA).
fn build_reflector_manifest_url(
    reflector_base_url: &str,
    host: Option<Ipv4Addr>,
    port: u16,
    token: &str,
    bundle_id: &str,
    bundle_version: &str,
    display_name: &str,
) -> Result<String, IpaError> {
    if port < 1024 {
        return Err(IpaError::Other(format!(
            "OTA loopback port {port} must be in 1024..=65535"
        )));
    }
    let clean_token = token.trim();
    if !(6..=32).contains(&clean_token.len())
        || !clean_token
            .bytes()
            .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit())
    {
        return Err(IpaError::Other("invalid OTA route token".into()));
    }
    let clean_bundle_id = bundle_id.trim();
    if clean_bundle_id.is_empty()
        || utf16_len(clean_bundle_id) > MAX_BUNDLE_ID_UTF16_LEN
        || has_control_chars(clean_bundle_id)
    {
        return Err(IpaError::Other(
            "OTA reflector bundle_id is empty, too long, or contains control characters".into(),
        ));
    }
    let clean_version = bundle_version.trim();
    if clean_version.is_empty()
        || utf16_len(clean_version) > MAX_VERSION_UTF16_LEN
        || has_control_chars(clean_version)
    {
        return Err(IpaError::Other(
            "OTA reflector bundle_version is empty, too long, or contains control characters"
                .into(),
        ));
    }
    let clean_title = sanitize_reflector_title(display_name, clean_bundle_id);
    if clean_title.is_empty() {
        return Err(IpaError::Other(
            "OTA reflector title cannot be empty".into(),
        ));
    }
    let encoded_host = match host {
        None => None,
        Some(ip) if ip == Ipv4Addr::LOCALHOST => None,
        Some(ip) if is_reflector_allowed_ipv4(ip) => Some(ip.to_string()),
        Some(ip) => {
            return Err(IpaError::Other(format!(
                "OTA reflector host {ip} must be 127.0.0.1 or an RFC 1918 private LAN IPv4 address"
            )));
        }
    };
    let base = normalize_reflector_base_url(reflector_base_url)?;
    let payload = ReflectorPayload {
        b: clean_bundle_id,
        v: clean_version,
        t: &clean_title,
        p: port,
        k: clean_token,
        h: encoded_host,
    };
    let json = serde_json::to_vec(&payload)
        .map_err(|e| IpaError::Other(format!("failed to encode reflector payload: {e}")))?;
    let encoded = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(&json);
    if encoded.len() > MAX_ENCODED_PAYLOAD_LEN {
        return Err(IpaError::Other(format!(
            "OTA reflector payload length {} exceeds maximum {MAX_ENCODED_PAYLOAD_LEN}",
            encoded.len()
        )));
    }
    Ok(format!("{base}/v1/m/{encoded}/manifest.plist"))
}

/// Builds the full `itms-services://` URL backed by the stateless HTTPS manifest reflector
/// targeting an optional RFC 1918 private LAN IPv4 host (or `127.0.0.1` when `None`).
pub fn build_reflector_itms_url(
    reflector_base_url: &str,
    host: Option<Ipv4Addr>,
    port: u16,
    token: &str,
    bundle_id: &str,
    bundle_version: &str,
    display_name: &str,
) -> Result<String, IpaError> {
    let manifest_url = build_reflector_manifest_url(
        reflector_base_url,
        host,
        port,
        token,
        bundle_id,
        bundle_version,
        display_name,
    )?;
    Ok(build_itms_services_url(&manifest_url))
}

pub fn encode_uri_component(input: &str) -> String {
    let mut out = String::with_capacity(input.len() + 16);
    for &b in input.as_bytes() {
        if b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_' | b'.' | b'~') {
            out.push(b as char);
        } else {
            out.push_str(&format!("%{b:02X}"));
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn generates_valid_manifest_plist_and_itms_url() {
        let meta = IpaMetadata {
            display_name: "Test & Demo <App>".into(),
            bundle_id: "com.example.demo".into(),
            bundle_version: "1.2.3".into(),
            build_version: Some("123".into()),
            file_size: 1024,
            apple_id: None,
            external_version_id: None,
            has_sinf: true,
            platform: None,
        };

        let ipa_url = "https://192.168.1.23:8443/k9x2m4/app.ipa";
        let xml = build_manifest_plist(ipa_url, &meta).unwrap();
        let parsed: plist::Dictionary = plist::from_bytes(&xml).unwrap();

        let items = parsed.get("items").and_then(|v| v.as_array()).unwrap();
        assert_eq!(items.len(), 1);
        let item = items[0].as_dictionary().unwrap();
        let assets = item.get("assets").and_then(|v| v.as_array()).unwrap();
        assert_eq!(
            assets[0]
                .as_dictionary()
                .unwrap()
                .get("url")
                .and_then(|v| v.as_string()),
            Some(ipa_url)
        );
        let md = item
            .get("metadata")
            .and_then(|v| v.as_dictionary())
            .unwrap();
        assert_eq!(
            md.get("bundle-identifier").and_then(|v| v.as_string()),
            Some("com.example.demo")
        );
        assert_eq!(
            md.get("title").and_then(|v| v.as_string()),
            Some("Test & Demo <App>")
        );

        let itms = build_itms_services_url("https://192.168.1.23:8443/k9x2m4/manifest.plist");
        assert_eq!(
            itms,
            "itms-services://?action=download-manifest&url=https%3A%2F%2F192.168.1.23%3A8443%2Fk9x2m4%2Fmanifest.plist"
        );
    }

    #[test]
    fn builds_path_based_base64url_reflector_manifest_and_itms_urls() {
        let url = build_reflector_manifest_url(
            "https://ota.claudx.top/",
            None,
            8443,
            "a1b2c3d4e5f6",
            "com.tencent.xin",
            "8.0.50",
            "微信 WeChat",
        )
        .unwrap();

        assert!(url.starts_with("https://ota.claudx.top/v1/m/"));
        assert!(url.ends_with("/manifest.plist"));
        assert!(!url.contains('?'));
        assert!(!url.contains('&'));
        assert!(!url.contains('='));

        let b64 = url
            .strip_prefix("https://ota.claudx.top/v1/m/")
            .unwrap()
            .strip_suffix("/manifest.plist")
            .unwrap();
        let decoded = base64::engine::general_purpose::URL_SAFE_NO_PAD
            .decode(b64)
            .unwrap();
        let json: serde_json::Value = serde_json::from_slice(&decoded).unwrap();
        assert_eq!(json["b"], "com.tencent.xin");
        assert_eq!(json["v"], "8.0.50");
        assert_eq!(json["t"], "微信 WeChat");
        assert_eq!(json["p"], 8443);
        assert_eq!(json["k"], "a1b2c3d4e5f6");
        assert!(json.get("h").is_none());

        // RFC 1918 LAN IPv4 encodes optional `"h"`; Tailscale CGNAT and public IPs are rejected.
        let lan_url = build_reflector_manifest_url(
            DEFAULT_OTA_REFLECTOR_URL,
            Some(Ipv4Addr::new(192, 168, 0, 108)),
            8443,
            "a1b2c3d4e5f6",
            "com.tencent.xin",
            "8.0.50",
            "微信 WeChat",
        )
        .unwrap();
        let lan_b64 = lan_url
            .strip_prefix("https://ota.claudx.top/v1/m/")
            .unwrap()
            .strip_suffix("/manifest.plist")
            .unwrap();
        let lan_json: serde_json::Value = serde_json::from_slice(
            &base64::engine::general_purpose::URL_SAFE_NO_PAD
                .decode(lan_b64)
                .unwrap(),
        )
        .unwrap();
        assert_eq!(lan_json["h"], "192.168.0.108");
        assert!(
            build_reflector_manifest_url(
                DEFAULT_OTA_REFLECTOR_URL,
                Some(Ipv4Addr::new(100, 81, 157, 17)),
                8443,
                "a1b2c3d4e5f6",
                "com.tencent.xin",
                "8.0.50",
                "WeChat",
            )
            .is_err()
        );
        assert!(
            build_reflector_manifest_url(
                DEFAULT_OTA_REFLECTOR_URL,
                Some(Ipv4Addr::new(8, 8, 8, 8)),
                8443,
                "a1b2c3d4e5f6",
                "com.tencent.xin",
                "8.0.50",
                "WeChat",
            )
            .is_err()
        );

        let itms = build_reflector_itms_url(
            DEFAULT_OTA_REFLECTOR_URL,
            None,
            8443,
            "a1b2c3d4e5f6",
            "com.tencent.xin",
            "8.0.50",
            "微信 WeChat",
        )
        .unwrap();
        assert!(itms.starts_with(
            "itms-services://?action=download-manifest&url=https%3A%2F%2Fota.claudx.top%2Fv1%2Fm%2F"
        ));
        assert_eq!(
            reflector_ping_url("https://ota.claudx.top/").unwrap(),
            DEFAULT_OTA_REFLECTOR_PING_URL
        );
        assert!(normalize_reflector_base_url("http://ota.claudx.top").is_err());
        assert_eq!(parse_reflector_setting("off").unwrap(), None);
        assert_eq!(parse_reflector_setting(" OFF ").unwrap(), None);
        assert_eq!(
            parse_reflector_setting("https://ota.example.com/").unwrap(),
            Some("https://ota.example.com".to_string())
        );
        assert!(parse_reflector_setting("http://ota.example.com").is_err());
    }

    #[test]
    fn sanitizes_title_and_enforces_worker_payload_limits() {
        // Control characters in display_name are sanitized and overlong titles are UTF-16 truncated.
        let long_title = format!("App\n\tName {}", "测".repeat(300));
        let url = build_reflector_manifest_url(
            DEFAULT_OTA_REFLECTOR_URL,
            None,
            8443,
            "a1b2c3d4e5f6",
            "com.example.demo",
            "1.0.0",
            &long_title,
        )
        .unwrap();
        let b64 = url
            .strip_prefix("https://ota.claudx.top/v1/m/")
            .unwrap()
            .strip_suffix("/manifest.plist")
            .unwrap();
        assert!(b64.len() <= MAX_ENCODED_PAYLOAD_LEN);
        let json: serde_json::Value = serde_json::from_slice(
            &base64::engine::general_purpose::URL_SAFE_NO_PAD
                .decode(b64)
                .unwrap(),
        )
        .unwrap();
        let title = json["t"].as_str().unwrap();
        assert!(!has_control_chars(title));
        assert!(utf16_len(title) <= MAX_TITLE_UTF16_LEN);

        // Blank display_name falls back to bundle_id.
        let fallback_url = build_reflector_manifest_url(
            DEFAULT_OTA_REFLECTOR_URL,
            None,
            8443,
            "a1b2c3d4e5f6",
            "com.example.demo",
            "1.0.0",
            " \n\t ",
        )
        .unwrap();
        let fallback_b64 = fallback_url
            .strip_prefix("https://ota.claudx.top/v1/m/")
            .unwrap()
            .strip_suffix("/manifest.plist")
            .unwrap();
        let fallback_json: serde_json::Value = serde_json::from_slice(
            &base64::engine::general_purpose::URL_SAFE_NO_PAD
                .decode(fallback_b64)
                .unwrap(),
        )
        .unwrap();
        assert_eq!(fallback_json["t"], "com.example.demo");

        // Empty / overlong / control-char bundle_id or version are rejected cleanly.
        assert!(
            build_reflector_manifest_url(
                DEFAULT_OTA_REFLECTOR_URL,
                None,
                8443,
                "a1b2c3d4e5f6",
                "",
                "1.0.0",
                "Demo",
            )
            .is_err()
        );
        assert!(
            build_reflector_manifest_url(
                DEFAULT_OTA_REFLECTOR_URL,
                None,
                8443,
                "a1b2c3d4e5f6",
                "com.example.demo",
                &"1".repeat(65),
                "Demo",
            )
            .is_err()
        );
        assert!(
            build_reflector_manifest_url(
                DEFAULT_OTA_REFLECTOR_URL,
                None,
                8443,
                "a1b2c3d4e5f6",
                "com.example\n.demo",
                "1.0.0",
                "Demo",
            )
            .is_err()
        );
        // Combined multi-byte payload exceeding 2048 Base64URL chars is rejected.
        assert!(
            build_reflector_manifest_url(
                DEFAULT_OTA_REFLECTOR_URL,
                None,
                8443,
                "a1b2c3d4e5f6",
                &"中".repeat(255),
                &"文".repeat(64),
                &"测".repeat(255),
            )
            .is_err()
        );
    }

    #[test]
    fn matches_worker_contract_golden_payloads() {
        // Must stay byte-for-byte identical to `workers/ota-manifest-worker/src/index.test.ts`.
        const EXPECTED_LOOPBACK: &str = "eyJiIjoiY29tLnRlbmNlbnQueGluIiwidiI6IjguMC41MCIsInQiOiLlvq7kv6EgJiA8VGVzdD4gXCJBcHBcIiAnMSciLCJwIjo4NDQzLCJrIjoiYTFiMmMzZDRlNWY2In0";
        const EXPECTED_LAN: &str = "eyJiIjoiY29tLnRlbmNlbnQueGluIiwidiI6IjguMC41MCIsInQiOiLlvq7kv6EgV2VDaGF0IiwicCI6ODQ0MywiayI6ImExYjJjM2Q0ZTVmNiIsImgiOiIxOTIuMTY4LjAuMTA4In0";

        let loopback = build_reflector_manifest_url(
            DEFAULT_OTA_REFLECTOR_URL,
            None,
            8443,
            "a1b2c3d4e5f6",
            "com.tencent.xin",
            "8.0.50",
            "微信 & <Test> \"App\" '1'",
        )
        .unwrap();
        assert_eq!(
            loopback,
            format!("{DEFAULT_OTA_REFLECTOR_URL}/v1/m/{EXPECTED_LOOPBACK}/manifest.plist")
        );

        let lan = build_reflector_manifest_url(
            DEFAULT_OTA_REFLECTOR_URL,
            Some(Ipv4Addr::new(192, 168, 0, 108)),
            8443,
            "a1b2c3d4e5f6",
            "com.tencent.xin",
            "8.0.50",
            "微信 WeChat",
        )
        .unwrap();
        assert_eq!(
            lan,
            format!("{DEFAULT_OTA_REFLECTOR_URL}/v1/m/{EXPECTED_LAN}/manifest.plist")
        );
    }
}
