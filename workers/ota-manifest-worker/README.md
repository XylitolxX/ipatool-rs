# ipatool-rs Stateless OTA Manifest Worker

A tiny, zero-state Cloudflare Worker that returns an iOS `manifest.plist` over HTTPS pointing `software-package` strictly to `http://{host}:{port}/{token}/app.ipa` (defaulting to `127.0.0.1` for on-device iOS installs, or RFC 1918 private LAN IPv4 addresses for Desktop CLI/TUI wireless QR installs).

## Security & Privacy Invariants

- **Zero IPA or credential traffic**: Only app metadata (`bundle-identifier`, `bundle-version`, `title`) plus the local `port`, `token`, and optional private IPv4 `h` are encoded in the path. Apple ID credentials, FairPlay `SINF` blobs, and `.ipa` files never leave your local network/device.
- **Strict local-IPv4-only allowlist**: `h` defaults to `127.0.0.1` and only accepts `127.0.0.1` or RFC 1918 private IPv4 literals (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`) with `1024 <= port <= 65535` and a lowercase alphanumeric token. Public IPs, CGNAT (`100.64.0.0/10`), and hostnames are always rejected (`400`), preventing open-redirect or public malware abuse.
- **Zero storage / no-store caching**: No KV, D1, R2, or logging; all responses send `Cache-Control: no-store`.

## Deploy

```bash
cd workers/ota-manifest-worker
npx wrangler login
npx wrangler deploy
```

To self-host on your own domain, update `routes` in `wrangler.toml`, deploy, and configure your custom `https://...` URL in:
- **ipatool iOS**: **Account → On-Device OTA Install → Manifest Server**
- **Desktop CLI / TUI**: `ipatool install ./app.ipa --reflector https://ota.example.com` or `IPATOOL_OTA_REFLECTOR=https://ota.example.com` (pass `off` to disable and require local-CA HTTPS)

## Endpoints

- `GET|HEAD /v1/ping` → `200 ok` (CORS-enabled for LAN Safari landing page health probe)
- `GET|HEAD /v1/m/<base64url-json>/manifest.plist` → `200 text/xml`
