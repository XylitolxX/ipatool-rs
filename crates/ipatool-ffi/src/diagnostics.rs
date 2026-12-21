use std::collections::VecDeque;
use std::fmt::Write as _;
use std::sync::{Mutex, OnceLock};

use time::OffsetDateTime;
use tracing::field::{Field, Visit};
use tracing::span::{Attributes, Id, Record};
use tracing::{Event, Level, Metadata, Subscriber};

const MAX_LOG_LINES: usize = 800;
const MAX_LOG_BYTES: usize = 192 * 1024;

#[derive(Default)]
struct LogRingBuffer {
    lines: VecDeque<String>,
    total_bytes: usize,
}

impl LogRingBuffer {
    fn push(&mut self, line: String) {
        self.total_bytes += line.len();
        self.lines.push_back(line);
        while self.lines.len() > MAX_LOG_LINES || self.total_bytes > MAX_LOG_BYTES {
            if let Some(removed) = self.lines.pop_front() {
                self.total_bytes = self.total_bytes.saturating_sub(removed.len());
            } else {
                break;
            }
        }
    }

    fn snapshot(&self) -> Vec<String> {
        self.lines.iter().cloned().collect()
    }

    fn clear(&mut self) {
        self.lines.clear();
        self.total_bytes = 0;
    }
}

fn log_buffer() -> &'static Mutex<LogRingBuffer> {
    static BUFFER: OnceLock<Mutex<LogRingBuffer>> = OnceLock::new();
    BUFFER.get_or_init(|| Mutex::new(LogRingBuffer::default()))
}

struct DiagnosticSubscriber;

impl Subscriber for DiagnosticSubscriber {
    fn enabled(&self, metadata: &Metadata<'_>) -> bool {
        let target = metadata.target();
        if target.starts_with("ipatool_core") || target.starts_with("ipatool_ffi") {
            *metadata.level() <= Level::DEBUG
        } else {
            *metadata.level() <= Level::WARN
        }
    }

    fn new_span(&self, _span: &Attributes<'_>) -> Id {
        Id::from_u64(1)
    }

    fn record(&self, _span: &Id, _values: &Record<'_>) {}

    fn record_follows_from(&self, _span: &Id, _follows: &Id) {}

    fn event(&self, event: &Event<'_>) {
        let meta = event.metadata();
        if !self.enabled(meta) {
            return;
        }

        let mut visitor = EventFieldVisitor::default();
        event.record(&mut visitor);

        let ts = format_utc_timestamp(OffsetDateTime::now_utc());
        let level = level_tag(*meta.level());
        let target = meta.target();
        let message = redact_sensitive_text(&visitor.finish());

        let formatted = format!("{ts} [Rust/{level}] {target}: {message}");
        if let Ok(mut guard) = log_buffer().lock() {
            guard.push(formatted);
        }
    }

    fn enter(&self, _span: &Id) {}

    fn exit(&self, _span: &Id) {}
}

#[derive(Default)]
struct EventFieldVisitor {
    message: Option<String>,
    fields: Vec<(String, String)>,
}

impl EventFieldVisitor {
    fn finish(self) -> String {
        let mut out = String::new();
        if let Some(msg) = self.message {
            out.push_str(&msg);
        }
        for (key, value) in self.fields {
            if !out.is_empty() {
                out.push(' ');
            }
            let _ = write!(out, "{key}={value}");
        }
        out
    }

    fn push_field(&mut self, field: &Field, value: String) {
        let name = field.name();
        if name == "message" {
            self.message = Some(value);
        } else if is_sensitive_field(name) {
            self.fields
                .push((name.to_string(), "[REDACTED]".to_string()));
        } else {
            self.fields.push((name.to_string(), value));
        }
    }
}

impl Visit for EventFieldVisitor {
    fn record_debug(&mut self, field: &Field, value: &dyn std::fmt::Debug) {
        self.push_field(field, format!("{value:?}"));
    }

    fn record_str(&mut self, field: &Field, value: &str) {
        self.push_field(field, value.to_string());
    }

    fn record_i64(&mut self, field: &Field, value: i64) {
        self.push_field(field, value.to_string());
    }

    fn record_u64(&mut self, field: &Field, value: u64) {
        self.push_field(field, value.to_string());
    }

    fn record_bool(&mut self, field: &Field, value: bool) {
        self.push_field(field, value.to_string());
    }

    fn record_error(&mut self, field: &Field, value: &(dyn std::error::Error + 'static)) {
        self.push_field(field, value.to_string());
    }
}

fn level_tag(level: Level) -> &'static str {
    match level {
        Level::ERROR => "ERROR",
        Level::WARN => "WARN",
        Level::INFO => "INFO",
        Level::DEBUG => "DEBUG",
        Level::TRACE => "TRACE",
    }
}

fn format_utc_timestamp(now: OffsetDateTime) -> String {
    let year = now.year();
    let month = u8::from(now.month());
    let day = now.day();
    let hour = now.hour();
    let minute = now.minute();
    let second = now.second();
    let millis = now.millisecond();
    format!("{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}.{millis:03}Z")
}

fn is_sensitive_field(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    if lower.ends_with("_len") || lower.starts_with("has_") {
        return false;
    }
    [
        "password",
        "token",
        "cookie",
        "secret",
        "auth_code",
        "authorization",
        "email",
        "dsid",
        "account_id",
        "myacinfo",
        "guid",
    ]
    .iter()
    .any(|needle| lower.contains(needle))
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum PendingHeaderRedact {
    None,
    NextValue,
    AuthSchemeOrValue,
    CookieLine,
}

/// Redacts sensitive credentials, signed URL queries, account DSID paths, and email
/// addresses from diagnostic text while preserving whitespace structure and non-sensitive
/// debugging context.
pub fn redact_sensitive_text(input: &str) -> String {
    let mut result = String::with_capacity(input.len());
    let mut pending = PendingHeaderRedact::None;
    let mut idx = 0;

    while idx < input.len() {
        let rest = &input[idx..];
        if let Some(ws_len) = leading_whitespace_len(rest) {
            let ws = &rest[..ws_len];
            result.push_str(ws);
            if ws.contains('\n') || ws.contains('\r') {
                pending = PendingHeaderRedact::None;
            }
            idx += ws_len;
            continue;
        }

        let tok_len = rest.find(char::is_whitespace).unwrap_or(rest.len());
        let token = &rest[..tok_len];
        idx += tok_len;

        match pending {
            PendingHeaderRedact::NextValue => {
                let (_, trailing) = split_trailing_wrapper(token);
                result.push_str("[REDACTED]");
                result.push_str(trailing);
                pending = PendingHeaderRedact::None;
                continue;
            }
            PendingHeaderRedact::AuthSchemeOrValue => {
                let lower = token.to_ascii_lowercase();
                if matches!(lower.as_str(), "bearer" | "basic") {
                    result.push_str(token);
                    pending = PendingHeaderRedact::NextValue;
                } else {
                    let (_, trailing) = split_trailing_wrapper(token);
                    result.push_str("[REDACTED]");
                    result.push_str(trailing);
                    pending = PendingHeaderRedact::None;
                }
                continue;
            }
            PendingHeaderRedact::CookieLine => {
                let (core, trailing) = split_trailing_wrapper(token);
                result.push_str("[REDACTED]");
                result.push_str(trailing);
                if !trailing.contains(';') && !core.ends_with(';') {
                    pending = PendingHeaderRedact::None;
                }
                continue;
            }
            PendingHeaderRedact::None => {}
        }

        let (redacted, next_pending) = redact_token_fragment(token);
        result.push_str(&redacted);
        pending = next_pending;
    }

    result
}

fn leading_whitespace_len(s: &str) -> Option<usize> {
    let mut end = 0;
    for ch in s.chars() {
        if ch.is_whitespace() {
            end += ch.len_utf8();
        } else {
            break;
        }
    }
    (end > 0).then_some(end)
}

fn split_trailing_wrapper(token: &str) -> (&str, &str) {
    let trimmed = token.trim_end_matches(|c: char| {
        matches!(
            c,
            ')' | ']' | '>' | '"' | '\'' | ',' | ';' | ':' | '.' | '!' | '?'
        )
    });
    let split_at = trimmed.len();
    (&token[..split_at], &token[split_at..])
}

fn redact_accounts_path(token: &str) -> Option<String> {
    let lower = token.to_ascii_lowercase();
    let needle = "/accounts/";
    let pos = lower.find(needle)?;
    let seg_start = pos + needle.len();
    let tail = &token[seg_start..];
    if tail.is_empty() {
        return None;
    }
    let seg_end = tail
        .find('/')
        .map(|offset| seg_start + offset)
        .unwrap_or(token.len());
    if seg_end <= seg_start {
        return None;
    }
    Some(format!(
        "{}[REDACTED]{}",
        &token[..seg_start],
        &token[seg_end..]
    ))
}

fn redact_token_fragment(word: &str) -> (String, PendingHeaderRedact) {
    let lower = word.to_ascii_lowercase();

    // Handle standalone HTTP header names followed by a whitespace-separated value
    // (e.g. `Authorization: Bearer eyJ...`, `X-Token: abc`, `Cookie: a=1; b=2`).
    if let Some(header_key) = lower.strip_suffix(':') {
        let trimmed_key = header_key.trim_start_matches(|c: char| !c.is_ascii_alphanumeric());
        match trimmed_key {
            "authorization" => {
                return (word.to_string(), PendingHeaderRedact::AuthSchemeOrValue);
            }
            "cookie" | "set-cookie" => {
                return (word.to_string(), PendingHeaderRedact::CookieLine);
            }
            "x-token"
            | "x-dsid"
            | "icloud-dsid"
            | "x-apple-amd"
            | "x-apple-amd-m"
            | "x-apple-actionsignature"
            | "x-apple-gs-token" => {
                return (word.to_string(), PendingHeaderRedact::NextValue);
            }
            _ => {}
        }
    }

    // Redact query parameters from any URL (signed Apple CDN accessKey, device guid, etc.)
    // while preserving surrounding wrapper punctuation such as `(https://...):`.
    if word.contains("://")
        && let Some(q_pos) = word.find('?')
    {
        let (_, trailing) = split_trailing_wrapper(word);
        return (
            format!("{}[REDACTED]{trailing}", &word[..=q_pos]),
            PendingHeaderRedact::None,
        );
    }

    // Redact account DSID directory segments in local paths (`.../accounts/<DSID>/cookies.json`).
    if let Some(redacted_path) = redact_accounts_path(word) {
        return (redacted_path, PendingHeaderRedact::None);
    }

    // Redact inline key=value or key:value pairs for known credential/identifier keys.
    let (core, trailing) = split_trailing_wrapper(word);
    let core_lower = core.to_ascii_lowercase();
    for secret_key in [
        "passwordtoken=",
        "password=",
        "myacinfo=",
        "authcode=",
        "auth_code=",
        "accesskey=",
        "guid=",
        "x-token=",
        "x-token:",
        "cookie=",
        "cookie:",
        "set-cookie:",
        "authorization=",
        "authorization:",
        "x-dsid=",
        "x-dsid:",
        "icloud-dsid=",
        "icloud-dsid:",
        "x-apple-amd=",
        "x-apple-amd:",
        "x-apple-amd-m=",
        "x-apple-amd-m:",
        "x-apple-actionsignature=",
        "x-apple-actionsignature:",
    ] {
        if let Some(pos) = core_lower.find(secret_key) {
            let prefix_end = pos + secret_key.len();
            return (
                format!("{}[REDACTED]{trailing}", &core[..prefix_end]),
                PendingHeaderRedact::None,
            );
        }
    }

    // Mask email addresses while keeping domain readable for region debugging,
    // stripping trailing sentence punctuation before domain validation.
    if let Some(at_pos) = core.find('@') {
        let local = &core[..at_pos];
        let domain = &core[at_pos + 1..];
        let looks_like_email = !local.is_empty()
            && !local.contains("://")
            && domain.contains('.')
            && !domain.starts_with('.')
            && !domain.ends_with('.');
        if looks_like_email {
            let leading = local
                .chars()
                .take_while(|c| !c.is_ascii_alphanumeric())
                .collect::<String>();
            let first_char = local
                .chars()
                .find(|c| c.is_ascii_alphanumeric())
                .map(|c| c.to_string())
                .unwrap_or_default();
            return (
                format!("{leading}{first_char}***@{domain}{trailing}"),
                PendingHeaderRedact::None,
            );
        }
    }

    (word.to_string(), PendingHeaderRedact::None)
}

/// Installs the global in-memory `tracing` diagnostic ring-buffer subscriber once per process.
pub fn install_diagnostic_logger() {
    static INSTALLED: OnceLock<()> = OnceLock::new();
    INSTALLED.get_or_init(|| {
        let _ = tracing::subscriber::set_global_default(DiagnosticSubscriber);
    });
}

/// Returns a snapshot of recent Rust core diagnostic log lines (oldest first).
pub fn recent_logs() -> Vec<String> {
    log_buffer()
        .lock()
        .map(|guard| guard.snapshot())
        .unwrap_or_default()
}

/// Clears the in-memory Rust diagnostic log ring buffer.
pub fn clear_logs() {
    if let Ok(mut guard) = log_buffer().lock() {
        guard.clear();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn redacts_emails_and_secret_tokens() {
        let sanitized = redact_sensitive_text(
            "login failed for alice.smith@example.com with passwordToken=secret12345 and X-Token:abc999",
        );
        assert!(!sanitized.contains("alice.smith"));
        assert!(sanitized.contains("a***@example.com"));
        assert!(!sanitized.contains("secret12345"));
        assert!(sanitized.contains("passwordToken=[REDACTED]"));
        assert!(!sanitized.contains("abc999"));
        assert!(sanitized.contains("X-Token:[REDACTED]"));
    }

    #[test]
    fn redacts_spaced_headers_url_queries_paths_and_punctuated_emails() {
        let raw = "Authorization: Bearer eyJsecret.jwt status=401\n\
                   X-Token: tok999 Cookie: myacinfo=secret1; foo=bar\n\
                   error for url (https://osxapps.itunes.apple.com/app.pkg?accessKey=123_sig): timeout\n\
                   download?guid=AABBCCDD1122 failed for alice@icloud.com.\n\
                   failed to load /var/mobile/Application Support/ipatool/accounts/123456789/cookies.json, authcode=654321";
        let sanitized = redact_sensitive_text(raw);

        assert!(!sanitized.contains("eyJsecret"));
        assert!(sanitized.contains("Authorization: Bearer [REDACTED] status=401"));
        assert!(!sanitized.contains("tok999"));
        assert!(sanitized.contains("X-Token: [REDACTED]"));
        assert!(!sanitized.contains("secret1"));
        assert!(!sanitized.contains("foo=bar"));
        assert!(!sanitized.contains("123_sig"));
        assert!(sanitized.contains("(https://osxapps.itunes.apple.com/app.pkg?[REDACTED]):"));
        assert!(!sanitized.contains("AABBCCDD1122"));
        assert!(!sanitized.contains("alice@icloud.com"));
        assert!(sanitized.contains("a***@icloud.com."));
        assert!(!sanitized.contains("123456789"));
        assert!(sanitized.contains("/accounts/[REDACTED]/cookies.json,"));
        assert!(!sanitized.contains("654321"));
        assert!(sanitized.contains("authcode=[REDACTED]"));
    }

    #[test]
    fn preserves_queryless_urls_and_redacts_url_queries() {
        let clean = "sending request to https://ota.claudx.top/ping status=200";
        assert_eq!(redact_sensitive_text(clean), clean);

        let with_query =
            "sending request to https://p25-buy.itunes.apple.com/download?guid=ABCDEF123456";
        assert_eq!(
            redact_sensitive_text(with_query),
            "sending request to https://p25-buy.itunes.apple.com/download?[REDACTED]"
        );
    }

    #[test]
    fn subscriber_captures_ipatool_events_and_redacts_fields() {
        let subscriber = DiagnosticSubscriber;
        tracing::subscriber::with_default(subscriber, || {
            tracing::info!(
                email = "user@apple.com",
                password = "super-secret-password",
                dsid = "987654321",
                token_len = 42u64,
                has_password_token = true,
                region = "US",
                "account auth probe"
            );
        });
        let lines = recent_logs();
        let entry = lines
            .iter()
            .rev()
            .find(|line| line.contains("account auth probe"))
            .expect("expected captured log line");
        assert!(entry.contains("[Rust/INFO]"));
        assert!(entry.contains("region=US"));
        assert!(entry.contains("token_len=42"));
        assert!(entry.contains("has_password_token=true"));
        assert!(entry.contains("email=[REDACTED]"));
        assert!(entry.contains("password=[REDACTED]"));
        assert!(entry.contains("dsid=[REDACTED]"));
        assert!(!entry.contains("super-secret-password"));
        assert!(!entry.contains("user@apple.com"));
        assert!(!entry.contains("987654321"));
    }
}
