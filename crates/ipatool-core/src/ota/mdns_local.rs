//! Machine-local mDNS (`*.local.`) loopback registration via Apple's `<dns_sd.h>`.
//!
//! Using `kDNSServiceInterfaceIndexLocalOnly` (`u32::MAX`) registers an in-memory
//! `UniqueLocalOnlyRecord` inside the device's `mDNSResponder` daemon without emitting any
//! multicast packets on Wi-Fi/cellular interfaces. On iOS 15 & iOS 16 (which do not synthesize
//! RFC 6761 `*.localhost` subdomains), this lets both `appstored` and in-app `URLSession` resolve
//! `ipatool-ota.local` -> `127.0.0.1` / `::1` completely offline while staying immune to Fake-IP
//! VPNs and router DNS Rebinding protection.

use std::fmt;
use std::net::ToSocketAddrs;

/// Default machine-local `.local` hostname registered for on-device loopback OTA.
pub(crate) const DEFAULT_LOCAL_MDNS_HOST: &str = "ipatool-ota.local";

/// Computes the deterministic per-CA fallback `.local` hostname used if
/// `ipatool-ota.local` hits a `kDNSServiceErr_NameConflict`.
pub(crate) fn fallback_local_mdns_host(ca_fingerprint: &str) -> String {
    let hex: String = ca_fingerprint
        .chars()
        .filter(|c| c.is_ascii_hexdigit())
        .take(8)
        .map(|c| c.to_ascii_lowercase())
        .collect();
    debug_assert!(
        !hex.is_empty(),
        "CA SHA-256 fingerprint must contain hex characters"
    );
    format!("ota-{hex}.local")
}

/// Returns `true` when the OS DNS resolver maps `host` to a loopback address (`127.0.0.1` / `::1`).
pub(crate) fn host_resolves_to_loopback(host: &str) -> bool {
    (host, 80u16)
        .to_socket_addrs()
        .ok()
        .is_some_and(|mut addrs| addrs.any(|addr| addr.ip().is_loopback()))
}

#[cfg(target_vendor = "apple")]
mod apple {
    use std::ffi::{CString, c_char, c_int, c_short, c_uint, c_void};
    use std::ptr;
    use std::sync::atomic::{AtomicBool, AtomicI32, Ordering};
    use std::time::{Duration, Instant};

    use super::{DEFAULT_LOCAL_MDNS_HOST, fallback_local_mdns_host, host_resolves_to_loopback};

    type DNSServiceRef = *mut c_void;
    type DNSRecordRef = *mut c_void;
    type DNSServiceFlags = u32;
    type DNSServiceErrorType = i32;

    type DNSServiceRegisterRecordReply = unsafe extern "C" fn(
        sd_ref: DNSServiceRef,
        record_ref: DNSRecordRef,
        flags: DNSServiceFlags,
        error_code: DNSServiceErrorType,
        context: *mut c_void,
    );

    const K_DNS_SERVICE_FLAGS_UNIQUE: DNSServiceFlags = 0x20;
    const K_DNS_SERVICE_INTERFACE_INDEX_LOCAL_ONLY: u32 = u32::MAX;
    const K_DNS_SERVICE_TYPE_A: u16 = 1;
    const K_DNS_SERVICE_TYPE_AAAA: u16 = 28;
    const K_DNS_SERVICE_CLASS_IN: u16 = 1;
    const K_DNS_SERVICE_ERR_NO_ERROR: DNSServiceErrorType = 0;
    const K_DNS_SERVICE_ERR_NAME_CONFLICT: DNSServiceErrorType = -65548;

    const POLLIN: c_short = 0x0001;
    const REGISTER_WAIT_TIMEOUT: Duration = Duration::from_millis(350);

    #[repr(C)]
    struct PollFd {
        fd: c_int,
        events: c_short,
        revents: c_short,
    }

    unsafe extern "C" {
        fn DNSServiceCreateConnection(sd_ref: *mut DNSServiceRef) -> DNSServiceErrorType;

        fn DNSServiceRegisterRecord(
            sd_ref: DNSServiceRef,
            record_ref: *mut DNSRecordRef,
            flags: DNSServiceFlags,
            interface_index: u32,
            fullname: *const c_char,
            rrtype: u16,
            rrclass: u16,
            rdlen: u16,
            rdata: *const c_void,
            ttl: u32,
            callback: DNSServiceRegisterRecordReply,
            context: *mut c_void,
        ) -> DNSServiceErrorType;

        fn DNSServiceRefSockFD(sd_ref: DNSServiceRef) -> c_int;
        fn DNSServiceProcessResult(sd_ref: DNSServiceRef) -> DNSServiceErrorType;
        fn DNSServiceRefDeallocate(sd_ref: DNSServiceRef);

        fn poll(fds: *mut PollFd, nfds: c_uint, timeout: c_int) -> c_int;
    }

    struct CallbackState {
        completed: AtomicBool,
        error_code: AtomicI32,
    }

    unsafe extern "C" fn register_record_reply(
        _sd_ref: DNSServiceRef,
        _record_ref: DNSRecordRef,
        _flags: DNSServiceFlags,
        error_code: DNSServiceErrorType,
        context: *mut c_void,
    ) {
        if context.is_null() {
            return;
        }
        // SAFETY: `context` points to a heap-allocated `CallbackState` owned for the full
        // lifetime of `sd_ref`, using interior-mutable atomics so shared access is sound.
        let state = unsafe { &*(context as *const CallbackState) };
        state.error_code.store(error_code, Ordering::Release);
        state.completed.store(true, Ordering::Release);
    }

    /// RAII handle holding an in-memory `kDNSServiceInterfaceIndexLocalOnly` `.local` record in
    /// `mDNSResponder`. Dropping this handle closes the daemon connection and removes the record.
    pub struct LocalMdnsRegistration {
        hostname: String,
        sd_ref: DNSServiceRef,
        // Kept alive until after `DNSServiceRefDeallocate` runs in `Drop`.
        _a_state: Box<CallbackState>,
        _aaaa_state: Box<CallbackState>,
    }

    // SAFETY: After construction completes in `try_register_hostname`, `sd_ref` is never mutated
    // or passed to `dns_sd` again until `Drop` (`&mut self`) calls `DNSServiceRefDeallocate`.
    unsafe impl Send for LocalMdnsRegistration {}
    unsafe impl Sync for LocalMdnsRegistration {}

    impl Drop for LocalMdnsRegistration {
        fn drop(&mut self) {
            // SAFETY: `self.sd_ref` was verified non-null on construction and is freed
            // exactly once here while `_a_state` / `_aaaa_state` are still alive.
            unsafe {
                DNSServiceRefDeallocate(self.sd_ref);
            }
        }
    }

    impl LocalMdnsRegistration {
        /// Attempts to register `ipatool-ota.local` (or `ota-<8hex>.local` on name conflict) as a
        /// machine-local loopback `.local` record, verifying system DNS resolution returns a
        /// loopback IP before returning `Some`.
        pub fn register(ca_fingerprint: &str) -> Option<Self> {
            match Self::try_register_hostname(DEFAULT_LOCAL_MDNS_HOST) {
                Ok(reg) => Some(reg),
                Err(err) if err == K_DNS_SERVICE_ERR_NAME_CONFLICT => {
                    let alt = fallback_local_mdns_host(ca_fingerprint);
                    match Self::try_register_hostname(&alt) {
                        Ok(reg) => Some(reg),
                        Err(alt_err) => {
                            tracing::debug!(
                                "LocalOnly mDNS fallback '{alt}' registration failed (err={alt_err})"
                            );
                            None
                        }
                    }
                }
                Err(err) => {
                    tracing::debug!(
                        "LocalOnly mDNS '{DEFAULT_LOCAL_MDNS_HOST}' registration unavailable (err={err})"
                    );
                    None
                }
            }
        }

        pub fn hostname(&self) -> &str {
            &self.hostname
        }

        fn try_register_hostname(hostname: &str) -> Result<Self, DNSServiceErrorType> {
            let fqdn = format!("{}.", hostname.trim_end_matches('.'));
            let c_fqdn = CString::new(fqdn).map_err(|_| -65540)?;

            let mut sd_ref: DNSServiceRef = ptr::null_mut();
            let create_err = unsafe { DNSServiceCreateConnection(&mut sd_ref) };
            if create_err != K_DNS_SERVICE_ERR_NO_ERROR || sd_ref.is_null() {
                return Err(if create_err == 0 { -65537 } else { create_err });
            }

            let a_state = Box::new(CallbackState {
                completed: AtomicBool::new(false),
                error_code: AtomicI32::new(K_DNS_SERVICE_ERR_NO_ERROR),
            });
            let aaaa_state = Box::new(CallbackState {
                completed: AtomicBool::new(false),
                error_code: AtomicI32::new(K_DNS_SERVICE_ERR_NO_ERROR),
            });

            let ipv4_loopback: [u8; 4] = [127, 0, 0, 1];
            let mut a_rec: DNSRecordRef = ptr::null_mut();
            let a_err = unsafe {
                DNSServiceRegisterRecord(
                    sd_ref,
                    &mut a_rec,
                    K_DNS_SERVICE_FLAGS_UNIQUE,
                    K_DNS_SERVICE_INTERFACE_INDEX_LOCAL_ONLY,
                    c_fqdn.as_ptr(),
                    K_DNS_SERVICE_TYPE_A,
                    K_DNS_SERVICE_CLASS_IN,
                    ipv4_loopback.len() as u16,
                    ipv4_loopback.as_ptr().cast(),
                    60,
                    register_record_reply,
                    (&*a_state as *const CallbackState).cast_mut().cast(),
                )
            };
            if a_err != K_DNS_SERVICE_ERR_NO_ERROR {
                unsafe { DNSServiceRefDeallocate(sd_ref) };
                return Err(a_err);
            }

            // Best-effort IPv6 loopback AAAA record on the same shared connection.
            let ipv6_loopback: [u8; 16] = [0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1];
            let mut aaaa_rec: DNSRecordRef = ptr::null_mut();
            let _ = unsafe {
                DNSServiceRegisterRecord(
                    sd_ref,
                    &mut aaaa_rec,
                    K_DNS_SERVICE_FLAGS_UNIQUE,
                    K_DNS_SERVICE_INTERFACE_INDEX_LOCAL_ONLY,
                    c_fqdn.as_ptr(),
                    K_DNS_SERVICE_TYPE_AAAA,
                    K_DNS_SERVICE_CLASS_IN,
                    ipv6_loopback.len() as u16,
                    ipv6_loopback.as_ptr().cast(),
                    60,
                    register_record_reply,
                    (&*aaaa_state as *const CallbackState).cast_mut().cast(),
                )
            };

            let fd = unsafe { DNSServiceRefSockFD(sd_ref) };
            if fd < 0 {
                unsafe { DNSServiceRefDeallocate(sd_ref) };
                return Err(-65537);
            }

            // Pump replies with a bounded poll timeout so startup can never block.
            let deadline = Instant::now() + REGISTER_WAIT_TIMEOUT;
            while !a_state.completed.load(Ordering::Acquire) {
                let remaining = deadline.saturating_duration_since(Instant::now());
                if remaining.is_zero() {
                    break;
                }
                let timeout_ms = remaining.as_millis() as c_int;
                let mut pfd = PollFd {
                    fd,
                    events: POLLIN,
                    revents: 0,
                };
                let ready = unsafe { poll(&mut pfd, 1, timeout_ms) };
                if ready < 0 {
                    if std::io::Error::last_os_error().kind() == std::io::ErrorKind::Interrupted {
                        continue;
                    }
                    break;
                }
                if ready == 0 {
                    break;
                }
                let proc_err = unsafe { DNSServiceProcessResult(sd_ref) };
                if proc_err != K_DNS_SERVICE_ERR_NO_ERROR {
                    unsafe { DNSServiceRefDeallocate(sd_ref) };
                    return Err(proc_err);
                }
            }

            if !a_state.completed.load(Ordering::Acquire) {
                unsafe { DNSServiceRefDeallocate(sd_ref) };
                return Err(-65568);
            }
            let callback_err = a_state.error_code.load(Ordering::Acquire);
            if callback_err != K_DNS_SERVICE_ERR_NO_ERROR {
                unsafe { DNSServiceRefDeallocate(sd_ref) };
                return Err(callback_err);
            }

            let registration = Self {
                hostname: hostname.trim_end_matches('.').to_string(),
                sd_ref,
                _a_state: a_state,
                _aaaa_state: aaaa_state,
            };

            // Verify system DNS (`getaddrinfo` via `mDNSResponder`) actually resolves our
            // newly registered name to loopback before advertising it to `appstored`.
            if !host_resolves_to_loopback(&registration.hostname) {
                tracing::debug!(
                    "LocalOnly mDNS registered '{}' but getaddrinfo did not return loopback",
                    registration.hostname
                );
                return Err(-65554);
            }

            Ok(registration)
        }
    }
}

#[cfg(not(target_vendor = "apple"))]
mod apple {
    pub struct LocalMdnsRegistration {
        hostname: String,
    }

    impl LocalMdnsRegistration {
        pub fn register(_ca_fingerprint: &str) -> Option<Self> {
            None
        }

        pub fn hostname(&self) -> &str {
            &self.hostname
        }
    }
}

pub use apple::LocalMdnsRegistration;

impl fmt::Debug for LocalMdnsRegistration {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("LocalMdnsRegistration")
            .field("hostname", &self.hostname())
            .finish()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn fallback_hostname_uses_fingerprint_hex_prefix() {
        assert_eq!(
            fallback_local_mdns_host("8B:E2:73:C0:D7:92:2F:D1"),
            "ota-8be273c0.local"
        );
    }

    #[cfg(target_vendor = "apple")]
    #[test]
    fn registers_local_only_mdns_and_resolves_loopback_on_apple() {
        use std::net::ToSocketAddrs;

        let Some(reg) = LocalMdnsRegistration::register("AA:BB:CC:DD:EE:FF:00:11") else {
            // Some restricted CI sandboxes disallow mDNSResponder IPC; treat None as skipped.
            return;
        };
        assert!(reg.hostname().ends_with(".local"));
        let addrs: Vec<_> = (reg.hostname(), 8443u16)
            .to_socket_addrs()
            .expect("resolve registered local-only mDNS host")
            .collect();
        assert!(
            addrs.iter().any(|a| a.ip().is_loopback()),
            "expected loopback address for {}, got {addrs:?}",
            reg.hostname()
        );
        drop(reg);
    }
}
