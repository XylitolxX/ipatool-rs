use std::collections::HashMap;
use std::path::Path;
use std::sync::Arc;

use cookie_store::{CookieDomain, CookieStore};
use reqwest_cookie_store::CookieStoreMutex;

use crate::error::ClientError;
use crate::fs_util::write_private_atomic;

pub fn new_cookie_store(path: Option<&Path>) -> Result<Arc<CookieStoreMutex>, ClientError> {
    let store = if let Some(p) = path {
        if p.exists() {
            let file = std::fs::File::open(p)
                .map_err(|e| ClientError::UnexpectedResponse(format!("cookie file: {e}")))?;
            let reader = std::io::BufReader::new(file);
            // `load_json_all`, not `load_json`: Apple's auth cookies
            // (`mz_at0-*`, `mz_at_ssl-*`, `itspod`, …) are session cookies
            // with no Expires/Max-Age, and the plain save/load pair drops
            // non-persistent cookies entirely. That left the jar empty of
            // exactly the cookies the Commerce purchase-history endpoint
            // needs after every app restart, even though login had just
            // succeeded and `save_cookies` had run. Expired entries loaded
            // this way are still filtered out by `matches`/`iter_unexpired`.
            #[allow(deprecated)]
            CookieStore::load_json_all(reader)
                .map_err(|e| ClientError::UnexpectedResponse(format!("cookie parse: {e}")))?
        } else {
            CookieStore::default()
        }
    } else {
        CookieStore::default()
    };

    Ok(Arc::new(CookieStoreMutex::new(store)))
}

pub fn save_cookie_store(store: &CookieStoreMutex, path: &Path) -> Result<(), ClientError> {
    let mut buf = Vec::new();
    {
        let guard = store.lock().unwrap();
        // See `new_cookie_store`: persist session cookies too, otherwise
        // Apple's auth cookies never survive a restart. The file is written
        // owner-only (0600) via `write_private_atomic`.
        #[allow(deprecated)]
        guard
            .save_incl_expired_and_nonpersistent_json(&mut buf)
            .map_err(|e| ClientError::UnexpectedResponse(format!("cookie save: {e}")))?;
    }
    write_private_atomic(path, &buf)
        .map_err(|e| ClientError::UnexpectedResponse(format!("cookie file write: {e}")))?;
    Ok(())
}

/// The domain a stored cookie was scoped to, if it carries one.
fn cookie_domain<'a>(cookie: &'a cookie_store::Cookie<'static>) -> Option<&'a str> {
    match &cookie.domain {
        CookieDomain::HostOnly(host) | CookieDomain::Suffix(host) => Some(host.as_str()),
        CookieDomain::NotPresent | CookieDomain::Empty => None,
    }
}

fn is_apple_domain(domain: &str) -> bool {
    let domain = domain.trim_start_matches('.').to_ascii_lowercase();
    domain == "apple.com" || domain.ends_with(".apple.com")
}

/// Builds an explicit `Cookie` header value from every unexpired Apple
/// cookie in the jar, ignoring the cookies' original domain/path scoping.
///
/// Login runs against `auth.itunes.apple.com` (native auth) or a pod host,
/// so Apple's `Set-Cookie`s are frequently host-only for that host and/or
/// scoped to a path such as `/auth/v1` or `/WebObjects/...`. RFC 6265
/// matching in reqwest's cookie provider then withholds them from
/// `p<nn>-buy.itunes.apple.com/commerce/...`, and the Commerce endpoint
/// rejects the request even though the jar "has" the cookies. Sending the
/// saved cookie set explicitly — the same approach other Configurator
/// clients use — is what makes that endpoint accept the session.
///
/// Only `*.apple.com` cookies are included, so nothing leaks to other
/// origins; callers must still only attach this header to Apple hosts.
/// Duplicate names (same cookie stored under several domains/paths) are
/// collapsed, preferring the most specific (longest) domain.
pub fn apple_cookie_header(store: &CookieStoreMutex) -> Option<String> {
    let guard = store.lock().unwrap();
    let mut by_name: HashMap<String, (usize, String)> = HashMap::new();
    for cookie in guard.iter_unexpired() {
        let Some(domain) = cookie_domain(cookie) else {
            continue;
        };
        if !is_apple_domain(domain) {
            continue;
        }
        let (name, value) = cookie.name_value();
        if name.is_empty()
            || value.is_empty()
            || !value
                .bytes()
                .all(|b| (0x21..=0x7e).contains(&b) && b != b';')
        {
            continue;
        }
        let specificity = domain.len();
        match by_name.get(name) {
            Some((existing, _)) if *existing >= specificity => {}
            _ => {
                by_name.insert(name.to_string(), (specificity, value.to_string()));
            }
        }
    }
    if by_name.is_empty() {
        return None;
    }
    let mut pairs: Vec<(String, String)> = by_name
        .into_iter()
        .map(|(name, (_, value))| (name, value))
        .collect();
    pairs.sort();
    Some(
        pairs
            .into_iter()
            .map(|(name, value)| format!("{name}={value}"))
            .collect::<Vec<_>>()
            .join("; "),
    )
}

/// Value of one unexpired Apple cookie in the jar (e.g. `itspod`), regardless
/// of the domain/path it was scoped to. When the name exists under several
/// domains, the most specific domain wins.
pub fn apple_cookie_value(store: &CookieStoreMutex, name: &str) -> Option<String> {
    let guard = store.lock().unwrap();
    guard
        .iter_unexpired()
        .filter(|cookie| {
            cookie.name() == name
                && cookie_domain(cookie).is_some_and(is_apple_domain)
                && !cookie.value().is_empty()
        })
        .max_by_key(|cookie| cookie_domain(cookie).map_or(0, str::len))
        .map(|cookie| cookie.value().to_string())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn insert(store: &CookieStoreMutex, set_cookie: &str, url: &str) {
        let url = url::Url::parse(url).unwrap();
        store.lock().unwrap().parse(set_cookie, &url).unwrap();
    }

    #[test]
    fn save_cookie_store_writes_atomically_with_private_permissions() {
        let dir =
            std::env::temp_dir().join(format!("ipatool-cookie-jar-test-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);

        let cookie_path = dir.join("accounts").join("12345").join("cookies.json");
        let jar = new_cookie_store(None).unwrap();
        save_cookie_store(&jar, &cookie_path).expect("save cookies");

        assert!(cookie_path.is_file());
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            let mode = std::fs::metadata(&cookie_path)
                .unwrap()
                .permissions()
                .mode();
            assert_eq!(mode & 0o777, 0o600);
        }

        let reloaded = new_cookie_store(Some(&cookie_path)).expect("reload cookies");
        save_cookie_store(&reloaded, &cookie_path).expect("re-save cookies");

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn session_cookies_survive_save_and_reload() {
        // Regression: Apple auth cookies carry no Expires/Max-Age, and the
        // old save_json/load_json pair silently dropped them, so the jar
        // was empty of commerce cookies after every restart.
        let dir = std::env::temp_dir().join(format!(
            "ipatool-cookie-jar-session-test-{}",
            std::process::id()
        ));
        let _ = std::fs::remove_dir_all(&dir);
        let cookie_path = dir.join("cookies.json");

        let jar = new_cookie_store(None).unwrap();
        insert(
            &jar,
            "mz_at0-123456=session-token; Path=/auth/v1; Secure; HttpOnly",
            "https://auth.itunes.apple.com/auth/v1/native",
        );
        insert(
            &jar,
            "itspod=36; Path=/; Secure",
            "https://p36-buy.itunes.apple.com/WebObjects/MZFinance.woa/wa/authenticate",
        );
        save_cookie_store(&jar, &cookie_path).expect("save cookies");

        let reloaded = new_cookie_store(Some(&cookie_path)).expect("reload cookies");
        let header = apple_cookie_header(&reloaded).expect("cookies persisted");
        assert!(header.contains("mz_at0-123456=session-token"), "{header}");
        assert!(header.contains("itspod=36"), "{header}");
        assert_eq!(
            apple_cookie_value(&reloaded, "itspod").as_deref(),
            Some("36")
        );

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn apple_cookie_header_ignores_host_and_path_scoping_but_not_other_origins() {
        let jar = new_cookie_store(None).unwrap();
        // Host-only + path-scoped to the auth endpoint: reqwest's RFC 6265
        // matching would never send this to /commerce/... on a pod host.
        insert(
            &jar,
            "mz_at_ssl-123456=ssl-token; Path=/auth/v1; Secure",
            "https://auth.itunes.apple.com/auth/v1/native",
        );
        insert(
            &jar,
            "mz_at_ssl-123456=pod-token; Domain=.apple.com; Path=/; Secure",
            "https://p36-buy.itunes.apple.com/commerce/account/purchases",
        );
        insert(&jar, "tracker=evil; Path=/; Secure", "https://example.com/");

        let header = apple_cookie_header(&jar).expect("apple cookies present");
        // One entry per name, most specific domain wins, no foreign cookies.
        assert_eq!(header, "mz_at_ssl-123456=ssl-token");
        assert_eq!(
            apple_cookie_value(&jar, "mz_at_ssl-123456").as_deref(),
            Some("ssl-token")
        );
        assert_eq!(apple_cookie_value(&jar, "tracker"), None);
    }

    #[test]
    fn apple_cookie_header_is_none_for_empty_jar() {
        let jar = new_cookie_store(None).unwrap();
        assert_eq!(apple_cookie_header(&jar), None);
        assert_eq!(apple_cookie_value(&jar, "itspod"), None);
    }
}
