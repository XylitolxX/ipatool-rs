#!/usr/bin/env python3
"""Generate an AltStore / SideStore compatible source JSON from GitHub Releases.

The resulting `altstore-source.json` is uploaded as a GitHub Release asset on
every non-prerelease tag so that SideStore, AltStore Classic, LiveContainer,
Feather, StikStore, and TrollApps can subscribe to a permanent URL:

  https://github.com/<owner>/<repo>/releases/latest/download/altstore-source.json
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import subprocess
import sys
import urllib.error
import urllib.request
from datetime import datetime, timezone
from pathlib import Path
from typing import Any

IPA_ASSET_NAME = "ipatool-ios.ipa"
SHA256_ASSET_NAME = "ipatool-ios.ipa.sha256"
SOURCE_ASSET_NAME = "altstore-source.json"
APP_BUNDLE_ID = "rs.ipatool.ios"
MIN_OS_VERSION = "15.0"
BUILD_VERSION = "1"
TINT_COLOR = "#1A73ED"
DEFAULT_ASSET_REF = "master"

ICON_ASSET_PATH = "ios/Assets.xcassets/AppIcon.appiconset/AppIcon-1024x1024.png"
HEADER_ASSET_PATH = "media/altstore/header.jpg"

# Ordered screenshots showcased in AltStore & SideStore.
# The first two iPhone screenshots appear side-by-side in the Browse card.
IPHONE_SCREENSHOTS: tuple[tuple[str, int, int], ...] = (
    ("media/altstore/iphone/01-search.png", 1206, 2622),
    ("media/altstore/iphone/02-version-history.png", 1206, 2622),
    ("media/altstore/iphone/03-downloads-ota.png", 1206, 2622),
    ("media/altstore/iphone/04-library.png", 1206, 2622),
    ("media/altstore/iphone/05-accounts.png", 1206, 2622),
)

IPAD_SCREENSHOTS: tuple[tuple[str, int, int], ...] = (
    ("media/altstore/ipad/01-search.png", 2064, 2752),
    ("media/altstore/ipad/02-version-history.png", 2064, 2752),
    ("media/altstore/ipad/03-downloads-ota.png", 2064, 2752),
    ("media/altstore/ipad/04-library.png", 2064, 2752),
    ("media/altstore/ipad/05-accounts.png", 2064, 2752),
)

SOURCE_SUBTITLE_EN = (
    "Official source for ipatool — Zero-JIT App Store IPA downloader"
)
SOURCE_SUBTITLE_ZH = "ipatool 官方软件源 — 免 JIT App Store 下载与降级工具"

SOURCE_DESCRIPTION_EN = (
    "Official source for ipatool-rs — an open-source, zero-JIT App Store IPA "
    "downloader & downgrader for iPhone and iPad (no jailbreak required).\n\n"
    "Search across 147 storefronts and 5 Apple platforms, switch seamlessly "
    "between multiple Apple IDs, recover purchased or delisted apps, downgrade "
    "to historical versions, and install IPAs directly on-device with Zero-CA "
    "OTA or TrollStore."
)
SOURCE_DESCRIPTION_ZH = (
    "ipatool-rs 官方软件源 — 开源、免 JIT 的 iPhone 与 iPad 原生 App Store "
    "下载与降级工具（无需越狱）。\n\n"
    "支持 147 个国家/地区与 5 大 Apple 平台检索、多地区 Apple ID 一键切换、"
    "已购与下架应用找回、历史版本降级，以及免装根证书原地 OTA 直装或 "
    "TrollStore 安装。"
)

APP_SUBTITLE_EN = "Zero-JIT App Store Downloader & Downgrader"
APP_SUBTITLE_ZH = "免 JIT App Store IPA 下载与历史版本降级"

APP_DESCRIPTION_EN = (
    "Zero JIT, no computer, and no jailbreak required — download, downgrade, "
    "and install official App Store apps directly on your iPhone or iPad.\n\n"
    "Powered by a native Rust core, SwiftUI interface, and built-in zero-JIT "
    "Unicorn-TCI engine, ipatool puts a full multi-region App Store toolkit "
    "right in your pocket.\n\n"
    "Key Features:\n"
    "• Zero JIT Out of the Box — Built-in Unicorn-TCI engine runs completely "
    "on-device with no JIT activation, no StikDebug or pairing files, and no "
    "jailbreak required.\n"
    "• Multi-Account Switching — Save multiple regional Apple IDs (US, JP, CN, "
    "and more) with custom aliases and switch with one tap, without "
    "interrupting active downloads.\n"
    "• 5 Apple Platforms & 147 Storefronts — Search and download official "
    "iPhone, iPad, tvOS, visionOS (.ipa), and decrypted macOS (.pkg) packages "
    "from any App Store region.\n"
    "• Version History & Downgrades — Browse archived App Store build IDs, "
    "resolve version numbers and release dates, and download older releases "
    "without iTunes or a PC.\n"
    "• Purchased & Delisted Library — Sync your Apple ID's owned apps "
    "(including delisted titles) across mobile and Mac storefronts and "
    "redownload anytime.\n"
    "• Zero-CA On-Device Install — Install downloaded IPAs on-device in one "
    "tap without installing a root certificate, with automatic offline Local-CA "
    "fallback, TrollStore integration, and AirDrop/Share Sheet export.\n"
    "• Reliable Resumable Downloads — Concurrent streaming downloads with HTTP "
    "Range resume, automatic CDN link refresh, and persistent queues across "
    "app restarts.\n"
    "• Native iOS Experience — Adaptive iPhone & iPad UI, explicit App Store "
    "terms confirmation, built-in update checker, privacy-redacted diagnostic "
    "logs, and English / Simplified Chinese localization.\n\n"
    "Good to Know:\n"
    "• Privacy & Security — Your Apple ID credentials stay in the iOS Keychain "
    "and connect directly to Apple's servers. Open-source under the MIT License.\n"
    "• First Sign-In — Downloads ~35 MB of official Apple signing components "
    "once (verified by SHA-256) and caches them locally.\n"
    "• FairPlay DRM — All downloaded IPAs and PKGs are official App Store "
    "packages retaining standard FairPlay DRM tied to your own Apple ID."
)

APP_DESCRIPTION_ZH = (
    "免 JIT、无需电脑、免越狱 — 直接在 iPhone 或 iPad 上搜索、降级并安装官方 "
    "App Store 应用。\n\n"
    "ipatool 采用原生 Rust 核心、SwiftUI 界面与内置免 JIT Unicorn-TCI 引擎，"
    "将跨区 App Store 下载、历史版本降级与原地安装装进口袋。\n\n"
    "核心功能：\n"
    "• 免 JIT 开箱即用 — 内置 Unicorn-TCI 引擎全本地运行，无需激活 JIT、"
    "无需 StikDebug 或配对文件，也无需越狱。\n"
    "• 多账号秒切 — 支持保存多个国家/地区的 Apple ID（如美区、日区、国区）"
    "并自定义别名，一键切换账号且不中断后台下载。\n"
    "• 5 大平台与 147 个地区 — 自由切换全球 App Store 商店区，下载 iPhone、"
    "iPad、tvOS、visionOS（.ipa）以及完整解密的 macOS（.pkg）官方安装包。\n"
    "• 历史版本与降级 — 无需 iTunes 或电脑，直接拉取应用历史 Build ID、"
    "解析版本号与发布日期并下载旧版本。\n"
    "• 已购与下架资料库 — 同步当前 Apple ID 名下全部已购应用（包含已下架应用），"
    "跨设备平台随时检索与重新下载。\n"
    "• 免证书原地安装 — 支持免装根证书一键 OTA 直装已下载的 IPA，断网自动回退"
    "本地 CA 离线安装，同时兼容 TrollStore 与隔空投送 / 系统分享导出。\n"
    "• 断点续传与持久队列 — 支持多任务流式并发下载、HTTP Range 断点续传、"
    "CDN 链接自动刷新及重启后断点恢复。\n"
    "• 原生 iOS 体验 — 自适应 iPhone 与 iPad 布局、App Store 条款确认、内置版本"
    "更新检测、隐私脱敏诊断日志与中英双语界面。\n\n"
    "使用说明：\n"
    "• 隐私与开源 — 账号凭据仅保存在本机 iOS 钥匙串并直连 Apple 服务器，"
    "项目基于 MIT 协议完全开源。\n"
    "• 首次登录缓存 — 首次登录会一次性下载约 35 MB Apple 签名组件"
    "（SHA-256 校验）并缓存于本地。\n"
    "• 官方 FairPlay DRM — 所有下载的 IPA / PKG 均为绑定您本人 Apple ID 的"
    "官方正版安装包，保留完整 FairPlay 签名保护。"
)

# Keep in sync with `ios/project.yml` and `ios/Resources/en.lproj/InfoPlist.strings` (`NSLocalNetworkUsageDescription`).
LOCAL_NETWORK_USAGE_DESCRIPTION = (
    "Used for Wi-Fi transfer on your local network and as an offline "
    "fallback on iOS 15–16 to resolve the on-device loopback OTA server."
)

# Backwards-compatible alias for any external scripts/tests importing APP_DESCRIPTION.
APP_DESCRIPTION = APP_DESCRIPTION_EN

SHA256_RE = re.compile(r"\b([0-9a-fA-F]{64})\b")
PR_SUFFIX_RE = re.compile(
    r"\s*\((?:#\d+(?:,\s*(?:closes|fixes|resolves)\s+#\d+)?)\)(?=[.!?;,]?$)"
)
BULLET_SCOPE_RE = re.compile(r"^([a-z][a-z0-9_,-]*):\s+(.*)$")

SCOPE_DISPLAY_NAMES: dict[str, str] = {
    "ota": "OTA",
    "ios": "iOS",
    "tui": "TUI",
    "cli": "CLI",
    "ffi": "FFI",
    "macos": "macOS",
    "ci": "CI",
    "sap": "SAP",
    "adi": "ADI",
    "daap": "DAAP",
    "core": "Core",
    "terms": "Terms",
    "accounts": "Accounts",
    "library": "Library",
    "purchase": "Purchase",
    "docs": "Docs",
}


def format_scope_prefix(text: str) -> str:
    """Normalize conventional commit scope prefixes (e.g. `ota:` -> `OTA:`)."""
    match = BULLET_SCOPE_RE.match(text)
    if not match:
        return text
    raw_scope, rest = match.group(1), match.group(2)
    parts = [
        SCOPE_DISPLAY_NAMES.get(part.strip().lower(), part.strip().capitalize())
        for part in raw_scope.split(",")
        if part.strip()
    ]
    if not parts:
        return text
    return f"{' / '.join(parts)}: {rest}"


def strip_markdown(text: str) -> str:
    """Convert light Markdown from release notes into readable plain text."""
    # Links: [label](url) -> label
    text = re.sub(r"\[([^\]]+)\]\([^)\s]+\)", r"\1", text)
    # Bold / italic / inline code markers
    text = re.sub(r"\*\*([^*]+)\*\*", r"\1", text)
    text = re.sub(r"`([^`]+)`", r"\1", text)
    # Remove unclickable GitHub PR/issue reference suffixes like ` (#46)`
    text = PR_SUFFIX_RE.sub("", text)
    return text


def extract_release_notes(body: str, version: str) -> str:
    """Extract only the changelog notes, dropping cargo-dist download tables."""
    if not body:
        return f"ipatool {version}"
    match = re.search(r"^## Release Notes[ \t]*$(.*?)(?=^## |\Z)", body, re.S | re.M)
    section = match.group(1) if match else body
    lines: list[str] = []
    after_heading = False
    for raw in section.strip().splitlines():
        line = raw.rstrip()
        if not line:
            # Avoid blank lines immediately after headings so collapsed mobile previews stay dense.
            if lines and lines[-1] != "" and not after_heading:
                lines.append("")
            continue
        if heading := re.match(r"#{1,6}\s+(.*)", line):
            if lines and lines[-1] != "":
                lines.append("")
            lines.append(strip_markdown(heading.group(1)).strip())
            after_heading = True
        elif bullet := re.match(r"\s*[-*]\s+(.*)", line):
            item = format_scope_prefix(strip_markdown(bullet.group(1)).strip())
            lines.append(f"• {item}")
            after_heading = False
        else:
            lines.append(strip_markdown(line).strip())
            after_heading = False
    result = "\n".join(lines).strip()
    return result or f"ipatool {version}"


def summarize_release_caption(release_notes: str, version: str, max_len: int = 140) -> str:
    """Build a crisp single-line caption for the AltStore/SideStore News card."""
    for raw in release_notes.splitlines():
        line = raw.strip()
        if not line:
            continue
        # Skip short section headings like `🚀 Features` or `🐛 Bug Fixes`
        if not line.startswith("•") and len(line) <= 28 and not line.endswith("."):
            continue
        candidate = line.lstrip("•").strip()
        # Strip leading commit scope (`OTA: add ...` -> `Add ...`) for cleaner prose.
        if m := re.match(r"^[A-Za-z0-9/ ]{2,20}:\s+(.*)$", candidate):
            rest = m.group(1).strip()
            if rest:
                candidate = rest[0].upper() + rest[1:]
        # Strip long parenthetical flag/implementation details to keep News captions scannable.
        candidate = re.sub(r"\s*\([^)]{10,}\)", "", candidate).strip()
        candidate = re.sub(r"\s{2,}", " ", candidate)
        if not candidate:
            continue
        if len(candidate) <= max_len:
            return candidate if candidate.endswith((".", "!", "?")) else f"{candidate}."
        prefix = candidate[: max_len - 1]
        # Prefer ending cleanly at a clause boundary (comma/semicolon/dash) when long enough.
        clause_cut = max(
            prefix.rfind(", "),
            prefix.rfind("; "),
            prefix.rfind(" — "),
        )
        if clause_cut >= max_len // 2:
            return f"{prefix[:clause_cut].rstrip(' ,;:-–—')}."
        cut = prefix.rsplit(" ", 1)[0].rstrip(",;:-–— ")
        return f"{cut}…"
    return f"ipatool {version} is now available with new features and improvements."


def raw_asset_url(repo: str, path: str, ref: str = DEFAULT_ASSET_REF) -> str:
    return f"https://raw.githubusercontent.com/{repo}/{ref}/{path}"


def normalize_version(tag: str) -> str:
    return re.sub(r"^v(?=\d)", "", tag.strip())


def parse_semver_key(version: str) -> tuple[int, ...]:
    nums = [int(part) for part in re.findall(r"\d+", version)]
    return tuple(nums) if nums else (0,)


def parse_sha256_text(text: str) -> str | None:
    match = SHA256_RE.search(text)
    return match.group(1).lower() if match else None


def compute_sha256(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def read_local_sha256(ipa_path: Path, sha256_path: Path | None) -> str:
    if sha256_path and sha256_path.is_file():
        parsed = parse_sha256_text(sha256_path.read_text(encoding="utf-8"))
        if parsed:
            return parsed
    return compute_sha256(ipa_path)


def fetch_remote_sha256(url: str) -> str | None:
    req = urllib.request.Request(
        url, headers={"User-Agent": "ipatool-rs altstore source generator"}
    )
    try:
        with urllib.request.urlopen(req, timeout=10) as resp:
            return parse_sha256_text(resp.read().decode("utf-8", errors="replace"))
    except (urllib.error.URLError, TimeoutError, OSError):
        return None


def fetch_github_releases(repo: str) -> list[dict[str, Any]]:
    out = subprocess.check_output(
        ["gh", "api", "--paginate", "--slurp", f"repos/{repo}/releases"],
        text=True,
    )
    pages = json.loads(out)
    merged: list[dict[str, Any]] = []
    for page in pages:
        if isinstance(page, list):
            merged.extend(page)
    return merged


def fetch_single_release(repo: str, tag: str) -> dict[str, Any] | None:
    try:
        out = subprocess.check_output(
            ["gh", "api", f"repos/{repo}/releases/tags/{tag}"],
            text=True,
        )
        return json.loads(out)
    except subprocess.CalledProcessError:
        return None


def build_version_entry(
    *,
    repo: str,
    tag: str,
    published_at: str,
    body: str,
    size: int,
    sha256: str | None,
) -> dict[str, Any]:
    version = normalize_version(tag)
    entry: dict[str, Any] = {
        "version": version,
        "buildVersion": BUILD_VERSION,
        "date": published_at,
        "localizedDescription": extract_release_notes(body, version),
        "downloadURL": f"https://github.com/{repo}/releases/download/{tag}/{IPA_ASSET_NAME}",
        "size": size,
        "minOSVersion": MIN_OS_VERSION,
    }
    if sha256:
        entry["sha256"] = sha256
    return entry


def build_source(
    *,
    repo: str,
    releases: list[dict[str, Any]],
    current_tag: str | None = None,
    current_release: dict[str, Any] | None = None,
    ipa_path: Path | None = None,
    sha256_path: Path | None = None,
    fetch_remote_hashes: bool = True,
    asset_ref: str = DEFAULT_ASSET_REF,
) -> dict[str, Any]:
    owner = repo.split("/", 1)[0]
    by_tag: dict[str, tuple[str, dict[str, Any]]] = {}

    for rel in releases:
        if rel.get("draft") or rel.get("prerelease"):
            continue
        tag = rel.get("tag_name") or ""
        if not tag:
            continue
        assets = {a.get("name"): a for a in rel.get("assets", [])}
        ipa_asset = assets.get(IPA_ASSET_NAME)
        if not ipa_asset:
            continue

        sha256 = None
        if fetch_remote_hashes and tag != current_tag:
            sha_asset = assets.get(SHA256_ASSET_NAME)
            if sha_asset and sha_asset.get("browser_download_url"):
                sha256 = fetch_remote_sha256(sha_asset["browser_download_url"])

        published_at = (
            rel.get("published_at")
            or rel.get("created_at")
            or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        )
        entry = build_version_entry(
            repo=repo,
            tag=tag,
            published_at=published_at,
            body=rel.get("body") or "",
            size=int(ipa_asset.get("size") or 0),
            sha256=sha256,
        )
        by_tag[tag] = (published_at, entry)

    if current_tag and ipa_path:
        rel_meta = current_release or next(
            (r for r in releases if r.get("tag_name") == current_tag), {}
        )
        if not rel_meta.get("draft") and not rel_meta.get("prerelease"):
            published_at = (
                rel_meta.get("published_at")
                or rel_meta.get("created_at")
                or datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
            )
            size = ipa_path.stat().st_size
            sha256 = read_local_sha256(ipa_path, sha256_path)
            entry = build_version_entry(
                repo=repo,
                tag=current_tag,
                published_at=published_at,
                body=rel_meta.get("body") or "",
                size=size,
                sha256=sha256,
            )
            by_tag[current_tag] = (published_at, entry)

    if not by_tag:
        raise RuntimeError(
            f"No eligible non-prerelease GitHub Releases with {IPA_ASSET_NAME} found for {repo}"
        )

    ordered = sorted(
        by_tag.values(),
        key=lambda item: (item[0], parse_semver_key(item[1]["version"])),
        reverse=True,
    )
    versions = [entry for _, entry in ordered]
    latest = versions[0]

    icon_url = raw_asset_url(repo, ICON_ASSET_PATH, ref=asset_ref)
    header_url = raw_asset_url(repo, HEADER_ASSET_PATH, ref=asset_ref)
    source_url = (
        f"https://github.com/{repo}/releases/latest/download/{SOURCE_ASSET_NAME}"
    )

    iphone_screenshots = [
        {
            "imageURL": raw_asset_url(repo, path, ref=asset_ref),
            "width": width,
            "height": height,
        }
        for path, width, height in IPHONE_SCREENSHOTS
    ]
    ipad_screenshots = [
        {
            "imageURL": raw_asset_url(repo, path, ref=asset_ref),
            "width": width,
            "height": height,
        }
        for path, width, height in IPAD_SCREENSHOTS
    ]
    legacy_screenshot_urls = [shot["imageURL"] for shot in iphone_screenshots]

    latest_news = {
        "title": f"ipatool {latest['version']} Released",
        "identifier": f"rs.ipatool.release.{latest['version']}",
        "caption": summarize_release_caption(
            latest["localizedDescription"], latest["version"]
        ),
        "date": latest["date"],
        "tintColor": TINT_COLOR,
        "imageURL": header_url,
        "notify": False,
        "appID": APP_BUNDLE_ID,
    }

    return {
        "name": "ipatool-rs",
        "identifier": "rs.ipatool.source",
        "sourceURL": source_url,
        "website": f"https://github.com/{repo}",
        "subtitle": SOURCE_SUBTITLE_EN,
        "localizedSubtitles": {
            "base": SOURCE_SUBTITLE_EN,
            "en": SOURCE_SUBTITLE_EN,
            "zh-hans": SOURCE_SUBTITLE_ZH,
            "zh": SOURCE_SUBTITLE_ZH,
        },
        "description": SOURCE_DESCRIPTION_EN,
        "localizedDescriptions": {
            "base": SOURCE_DESCRIPTION_EN,
            "en": SOURCE_DESCRIPTION_EN,
            "zh-hans": SOURCE_DESCRIPTION_ZH,
            "zh": SOURCE_DESCRIPTION_ZH,
        },
        "tintColor": TINT_COLOR,
        "iconURL": icon_url,
        "headerURL": header_url,
        "featuredApps": [APP_BUNDLE_ID],
        "apps": [
            {
                "name": "ipatool",
                "bundleIdentifier": APP_BUNDLE_ID,
                "developerName": owner,
                "subtitle": APP_SUBTITLE_EN,
                "localizedSubtitles": {
                    "base": APP_SUBTITLE_EN,
                    "en": APP_SUBTITLE_EN,
                    "zh-hans": APP_SUBTITLE_ZH,
                    "zh": APP_SUBTITLE_ZH,
                },
                "localizedDescription": APP_DESCRIPTION_EN,
                "localizedDescriptions": {
                    "base": APP_DESCRIPTION_EN,
                    "en": APP_DESCRIPTION_EN,
                    "zh-hans": APP_DESCRIPTION_ZH,
                    "zh": APP_DESCRIPTION_ZH,
                },
                "iconURL": icon_url,
                "tintColor": TINT_COLOR,
                "category": "utilities",
                "beta": False,
                "screenshots": {
                    "iphone": iphone_screenshots,
                    "ipad": ipad_screenshots,
                },
                "screenshotURLs": legacy_screenshot_urls,
                "version": latest["version"],
                "versionDate": latest["date"],
                "versionDescription": latest["localizedDescription"],
                "downloadURL": latest["downloadURL"],
                "size": latest["size"],
                "versions": versions,
                "appPermissions": {
                    "entitlements": [],
                    "privacy": {
                        "NSLocalNetworkUsageDescription": LOCAL_NETWORK_USAGE_DESCRIPTION,
                    },
                },
            }
        ],
        "news": [latest_news],
    }


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--repo",
        default=os.environ.get("GITHUB_REPOSITORY", "Kosthi/ipatool-rs"),
        help="GitHub repository in owner/name format",
    )
    parser.add_argument(
        "--current-tag",
        default=None,
        help="Tag currently being uploaded (ensures exact local size/sha256)",
    )
    parser.add_argument(
        "--ipa-path",
        type=Path,
        default=None,
        help="Path to the freshly built ipatool-ios.ipa for --current-tag",
    )
    parser.add_argument(
        "--sha256-path",
        type=Path,
        default=None,
        help="Optional path to ipatool-ios.ipa.sha256 for --current-tag",
    )
    parser.add_argument(
        "--asset-ref",
        default=DEFAULT_ASSET_REF,
        help="Git ref used for raw.githubusercontent.com asset URLs (default: master)",
    )
    parser.add_argument(
        "--output",
        type=Path,
        required=True,
        help="Output path for altstore-source.json",
    )
    args = parser.parse_args()

    releases = fetch_github_releases(args.repo)
    current_release = (
        fetch_single_release(args.repo, args.current_tag) if args.current_tag else None
    )
    source = build_source(
        repo=args.repo,
        releases=releases,
        current_tag=args.current_tag,
        current_release=current_release,
        ipa_path=args.ipa_path,
        sha256_path=args.sha256_path,
        asset_ref=args.asset_ref,
    )

    args.output.parent.mkdir(parents=True, exist_ok=True)
    args.output.write_text(
        json.dumps(source, indent=2, ensure_ascii=False) + "\n",
        encoding="utf-8",
    )
    print(
        f"Generated {args.output} with {len(source['apps'][0]['versions'])} version(s) "
        f"(latest: {source['apps'][0]['version']})."
    )
    return 0


if __name__ == "__main__":
    sys.exit(main())
