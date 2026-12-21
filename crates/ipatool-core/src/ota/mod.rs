pub mod ca;
pub mod landing;
pub mod manifest;
pub mod mdns_local;
pub mod server;

pub use ca::OtaCa;
pub use manifest::{
    DEFAULT_OTA_REFLECTOR_PING_URL, DEFAULT_OTA_REFLECTOR_URL, build_itms_services_url,
    build_manifest_plist, build_reflector_itms_url, is_reflector_allowed_ipv4,
    normalize_reflector_base_url, parse_reflector_setting, reflector_ping_url,
};
pub use server::{
    LanCandidate, OtaEvent, OtaServer, OtaServerConfig, OtaSessionInfo, detect_lan_candidates,
};
