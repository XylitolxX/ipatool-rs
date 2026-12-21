import assert from "node:assert/strict";
import test from "node:test";
import worker from "./index.ts";

// Golden Base64URL payloads cross-checked in `crates/ipatool-core/src/ota/manifest.rs`.
const RUST_LOOPBACK_PAYLOAD =
  "eyJiIjoiY29tLnRlbmNlbnQueGluIiwidiI6IjguMC41MCIsInQiOiLlvq7kv6EgJiA8VGVzdD4gXCJBcHBcIiAnMSciLCJwIjo4NDQzLCJrIjoiYTFiMmMzZDRlNWY2In0";
const RUST_LAN_PAYLOAD =
  "eyJiIjoiY29tLnRlbmNlbnQueGluIiwidiI6IjguMC41MCIsInQiOiLlvq7kv6EgV2VDaGF0IiwicCI6ODQ0MywiayI6ImExYjJjM2Q0ZTVmNiIsImgiOiIxOTIuMTY4LjAuMTA4In0";

function encodePayload(obj: unknown): string {
  return Buffer.from(JSON.stringify(obj), "utf8").toString("base64url");
}

async function req(path: string, method = "GET"): Promise<Response> {
  return worker.fetch(new Request(`https://ota.claudx.top${path}`, { method }));
}

test("GET and HEAD /v1/ping return 200 ok with CORS and no-store headers", async () => {
  const getResp = await req("/v1/ping");
  assert.equal(getResp.status, 200);
  assert.equal(await getResp.text(), "ok");
  assert.equal(getResp.headers.get("access-control-allow-origin"), "*");
  assert.equal(getResp.headers.get("cache-control"), "no-store, no-cache, must-revalidate");

  const headResp = await req("/v1/ping", "HEAD");
  assert.equal(headResp.status, 200);
  assert.equal(headResp.headers.get("content-length"), "2");
  assert.equal(await headResp.text(), "");
});

test("POST and OPTIONS return 405 Method Not Allowed", async () => {
  assert.equal((await req("/v1/ping", "POST")).status, 405);
  assert.equal((await req("/v1/ping", "OPTIONS")).status, 405);
});

test("decodes Rust golden loopback payload and escapes XML entities", async () => {
  const resp = await req(`/v1/m/${RUST_LOOPBACK_PAYLOAD}/manifest.plist`);
  assert.equal(resp.status, 200);
  assert.equal(resp.headers.get("content-type"), "text/xml; charset=utf-8");
  const xml = await resp.text();
  assert.match(xml, /<string>http:\/\/127\.0\.0\.1:8443\/a1b2c3d4e5f6\/app\.ipa<\/string>/);
  assert.match(xml, /<string>com\.tencent\.xin<\/string>/);
  assert.match(xml, /<string>8\.0\.50<\/string>/);
  assert.match(xml, /<string>微信 &amp; &lt;Test&gt; &quot;App&quot; &apos;1&apos;<\/string>/);
});

test("decodes Rust golden RFC 1918 LAN payload", async () => {
  const resp = await req(`/v1/m/${RUST_LAN_PAYLOAD}/manifest.plist`);
  assert.equal(resp.status, 200);
  const xml = await resp.text();
  assert.match(xml, /<string>http:\/\/192\.168\.0\.108:8443\/a1b2c3d4e5f6\/app\.ipa<\/string>/);
  assert.match(xml, /<string>微信 WeChat<\/string>/);
});

test("rejects disallowed hosts, leading-zero IPv4 octets, control chars, and invalid ports/tokens", async () => {
  const badCases = [
    { b: "com.test.app", v: "1.0", t: "App", p: 8443, k: "abc123", h: "100.81.157.17" }, // Tailscale CGNAT
    { b: "com.test.app", v: "1.0", t: "App", p: 8443, k: "abc123", h: "8.8.8.8" }, // Public IP
    { b: "com.test.app", v: "1.0", t: "App", p: 8443, k: "abc123", h: "192.168.01.1" }, // Leading zero
    { b: "com.test.app", v: "1.0", t: "App", p: 8443, k: "abc123", h: "evil.example.com" }, // Hostname
    { b: "com.test.app", v: "1.0", t: "App", p: 80, k: "abc123" }, // Port < 1024
    { b: "com.test.app", v: "1.0", t: "App", p: 8443, k: "SHORT" }, // Invalid token
    { b: "com.test.app", v: "1.0", t: "Bad\nTitle", p: 8443, k: "abc123" }, // Control char
    { b: "com.test.app", v: "1.0", t: " ", p: 8443, k: "abc123" }, // Empty after trim
  ];

  for (const payload of badCases) {
    const resp = await req(`/v1/m/${encodePayload(payload)}/manifest.plist`);
    assert.equal(resp.status, 400, `expected 400 for ${JSON.stringify(payload)}`);
  }

  assert.equal((await req("/v1/unknown")).status, 404);
});
