/**
 * Stateless HTTPS OTA manifest reflector for ipatool-rs (iOS 15.0+ loopback & Desktop LAN QR OTA).
 *
 * Why this exists:
 * - iOS `appstored` requires the `itms-services://` manifest URL to be an external HTTPS URL
 *   (`ASDErrorDomain Code=850` / `Code=852`), while allowing the `software-package` URL inside
 *   the returned `manifest.plist` to stream over plain HTTP via CFNetwork's
 *   `ATSAllowsLocalNetworking` exemption for `127.0.0.1` and RFC 1918 private LAN IPs.
 * - This worker holds zero state, stores zero logs/credentials, never proxies IPA bytes, and
 *   strictly restricts the target host to `127.0.0.1` or RFC 1918 private IPv4 literals
 *   (`10.0.0.0/8`, `172.16.0.0/12`, `192.168.0.0/16`) so it cannot be abused as an open redirect
 *   or public malware host.
 */

interface ManifestPayload {
  /** Bundle identifier (e.g. "com.example.app") */
  b: string;
  /** Bundle short version string (e.g. "1.2.3") */
  v: string;
  /** Display title */
  t: string;
  /** Local loopback or LAN HTTP port (1024..65535) */
  p: number;
  /** Ephemeral/deterministic route token */
  k: string;
  /** Optional target IPv4 literal (defaults to "127.0.0.1"; strictly loopback or RFC 1918) */
  h?: string;
}

const MAX_ENCODED_PAYLOAD_LEN = 2048;
const MAX_BUNDLE_ID_LEN = 255;
const MAX_VERSION_LEN = 64;
const MAX_TITLE_LEN = 255;
const TOKEN_REGEX = /^[a-z0-9]{6,32}$/;
const IPV4_REGEX = /^(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})\.(0|[1-9]\d{0,2})$/;
const CONTROL_CHAR_REGEX = /[\u0000-\u001F\u007F]/;
const MANIFEST_PATH_REGEX = /^\/v1\/m\/([A-Za-z0-9_-]+)\/manifest\.plist$/;

const BASE_HEADERS: Record<string, string> = {
  "Cache-Control": "no-store, no-cache, must-revalidate",
  "X-Content-Type-Options": "nosniff",
  "Referrer-Policy": "no-referrer",
};

const CORS_HEADERS: Record<string, string> = {
  "Access-Control-Allow-Origin": "*",
};

const encoder = new TextEncoder();
const decoder = new TextDecoder("utf-8", { fatal: true });

function textResponse(
  status: number,
  body: string,
  contentType: string,
  isHead: boolean,
  extraHeaders?: Record<string, string>,
): Response {
  const bytes = encoder.encode(body);
  return new Response(isHead ? null : bytes, {
    status,
    headers: {
      ...BASE_HEADERS,
      ...(extraHeaders ?? {}),
      "Content-Type": contentType,
      "Content-Length": String(bytes.byteLength),
    },
  });
}

function escapeXml(raw: string): string {
  return raw
    .replace(/&/g, "&amp;")
    .replace(/</g, "&lt;")
    .replace(/>/g, "&gt;")
    .replace(/"/g, "&quot;")
    .replace(/'/g, "&apos;");
}

function parseAllowedLocalIpv4(raw: unknown): string | null {
  if (raw === undefined) {
    return "127.0.0.1";
  }
  if (typeof raw !== "string") {
    return null;
  }
  const trimmed = raw.trim();
  const match = IPV4_REGEX.exec(trimmed);
  if (!match) {
    return null;
  }
  const a = Number(match[1]);
  const b = Number(match[2]);
  const c = Number(match[3]);
  const d = Number(match[4]);
  if (a > 255 || b > 255 || c > 255 || d > 255) {
    return null;
  }

  const isLoopback = a === 127 && b === 0 && c === 0 && d === 1;
  const isRfc1918 =
    a === 10 ||
    (a === 172 && b >= 16 && b <= 31) ||
    (a === 192 && b === 168);

  if (!isLoopback && !isRfc1918) {
    return null;
  }
  return `${a}.${b}.${c}.${d}`;
}

function decodeBase64UrlUtf8(encoded: string): string | null {
  if (encoded.length === 0 || encoded.length > MAX_ENCODED_PAYLOAD_LEN) {
    return null;
  }
  const paddedLen = encoded.length + ((4 - (encoded.length % 4)) % 4);
  const standard = encoded.replace(/-/g, "+").replace(/_/g, "/").padEnd(paddedLen, "=");
  try {
    const binary = atob(standard);
    const bytes = new Uint8Array(binary.length);
    for (let i = 0; i < binary.length; i++) {
      bytes[i] = binary.charCodeAt(i);
    }
    return decoder.decode(bytes);
  } catch {
    return null;
  }
}

function parseManifestPayload(encoded: string): (ManifestPayload & { h: string }) | null {
  const jsonText = decodeBase64UrlUtf8(encoded);
  if (jsonText === null) {
    return null;
  }

  let parsed: unknown;
  try {
    parsed = JSON.parse(jsonText);
  } catch {
    return null;
  }
  if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) {
    return null;
  }

  const record = parsed as Record<string, unknown>;
  const { b, v, t, p, k, h } = record;

  if (
    typeof b !== "string" ||
    typeof v !== "string" ||
    typeof t !== "string" ||
    typeof p !== "number" ||
    typeof k !== "string"
  ) {
    return null;
  }

  const host = parseAllowedLocalIpv4(h);
  if (host === null) {
    return null;
  }

  const bundleId = b.trim();
  const version = v.trim();
  const title = t.trim();
  const token = k.trim();

  if (
    bundleId.length === 0 ||
    bundleId.length > MAX_BUNDLE_ID_LEN ||
    CONTROL_CHAR_REGEX.test(bundleId)
  ) {
    return null;
  }
  if (
    version.length === 0 ||
    version.length > MAX_VERSION_LEN ||
    CONTROL_CHAR_REGEX.test(version)
  ) {
    return null;
  }
  if (
    title.length === 0 ||
    title.length > MAX_TITLE_LEN ||
    CONTROL_CHAR_REGEX.test(title)
  ) {
    return null;
  }
  if (!Number.isInteger(p) || p < 1024 || p > 65535) {
    return null;
  }
  if (!TOKEN_REGEX.test(token)) {
    return null;
  }

  return { b: bundleId, v: version, t: title, p, k: token, h: host };
}

function renderManifestXml(payload: ManifestPayload & { h: string }): string {
  // Security invariant: host is strictly `127.0.0.1` or RFC 1918 private IPv4.
  const ipaUrl = `http://${payload.h}:${payload.p}/${payload.k}/app.ipa`;
  const bundleId = escapeXml(payload.b);
  const version = escapeXml(payload.v);
  const title = escapeXml(payload.t);

  return `<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
\t<key>items</key>
\t<array>
\t\t<dict>
\t\t\t<key>assets</key>
\t\t\t<array>
\t\t\t\t<dict>
\t\t\t\t\t<key>kind</key>
\t\t\t\t\t<string>software-package</string>
\t\t\t\t\t<key>url</key>
\t\t\t\t\t<string>${ipaUrl}</string>
\t\t\t\t</dict>
\t\t\t</array>
\t\t\t<key>metadata</key>
\t\t\t<dict>
\t\t\t\t<key>bundle-identifier</key>
\t\t\t\t<string>${bundleId}</string>
\t\t\t\t<key>bundle-version</key>
\t\t\t\t<string>${version}</string>
\t\t\t\t<key>kind</key>
\t\t\t\t<string>software</string>
\t\t\t\t<key>title</key>
\t\t\t\t<string>${title}</string>
\t\t\t</dict>
\t\t</dict>
\t</array>
</dict>
</plist>
`;
}

export default {
  async fetch(request: Request): Promise<Response> {
    const method = request.method.toUpperCase();
    const { pathname } = new URL(request.url);

    if (method !== "GET" && method !== "HEAD") {
      return textResponse(405, "Method Not Allowed", "text/plain; charset=utf-8", false);
    }
    const isHead = method === "HEAD";

    if (pathname === "/v1/ping") {
      return textResponse(200, "ok", "text/plain; charset=utf-8", isHead, CORS_HEADERS);
    }

    if (pathname === "/") {
      return textResponse(
        200,
        "ipatool-rs stateless local OTA manifest reflector (127.0.0.1 & RFC 1918 LAN only).\nSource: https://github.com/Kosthi/ipatool-rs\n",
        "text/plain; charset=utf-8",
        isHead,
      );
    }

    const match = MANIFEST_PATH_REGEX.exec(pathname);
    if (!match) {
      return textResponse(404, "Not Found", "text/plain; charset=utf-8", isHead);
    }

    const payload = parseManifestPayload(match[1]);
    if (!payload) {
      return textResponse(400, "Invalid manifest payload", "text/plain; charset=utf-8", isHead);
    }

    const xml = renderManifestXml(payload);
    return textResponse(200, xml, "text/xml; charset=utf-8", isHead);
  },
};
