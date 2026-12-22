#!/usr/bin/env python3
"""Unit tests for .github/scripts/generate_altstore_source.py."""

from __future__ import annotations

import json
import re
import struct
import sys
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPTS_DIR.parent.parent
sys.path.insert(0, str(SCRIPTS_DIR))

import generate_altstore_source as gen  # noqa: E402


def read_png_size(path: Path) -> tuple[int, int]:
    data = path.read_bytes()
    if data[:8] != b"\x89PNG\r\n\x1a\n":
        raise AssertionError(f"{path} is not a valid PNG")
    return struct.unpack(">II", data[16:24])


def read_jpeg_size(path: Path) -> tuple[int, int]:
    data = path.read_bytes()
    if data[:2] != b"\xff\xd8":
        raise AssertionError(f"{path} is not a valid JPEG")
    pos = 2
    while pos < len(data):
        while pos < len(data) and data[pos] == 0xFF:
            pos += 1
        marker = data[pos]
        pos += 1
        if marker in (0xD8, 0xD9):
            continue
        length = struct.unpack(">H", data[pos : pos + 2])[0]
        if marker in (0xC0, 0xC1, 0xC2):
            height, width = struct.unpack(">HH", data[pos + 3 : pos + 7])
            return width, height
        pos += length
    raise AssertionError(f"Could not find SOF marker in {path}")


def read_project_yml_string(path: Path, key: str) -> str:
    text = path.read_text(encoding="utf-8")
    match = re.search(rf"^\s*{re.escape(key)}:\s*(.+?)\s*$", text, re.MULTILINE)
    if not match:
        raise AssertionError(f"Could not find {key} in {path}")
    raw = match.group(1)
    if len(raw) >= 2 and raw[0] == '"' and raw[-1] == '"':
        return json.loads(raw)
    if len(raw) >= 2 and raw[0] == "'" and raw[-1] == "'":
        return raw[1:-1].replace("''", "'")
    return raw


def read_strings_entry(path: Path, key: str) -> str:
    text = path.read_text(encoding="utf-8")
    match = re.search(
        rf'^\s*"{re.escape(key)}"\s*=\s*("(?:[^"\\]|\\.)*")\s*;',
        text,
        re.MULTILINE,
    )
    if not match:
        raise AssertionError(f"Could not find {key} in {path}")
    return json.loads(match.group(1))


SAMPLE_RELEASE_BODY = """## Release Notes

### 🚀 Features

- **ota:** add Zero-CA OTA installation for on-device iOS via stateless HTTPS manifest reflector (`--reflector`, customizable in iOS) ([#46](https://github.com/Kosthi/ipatool-rs/pull/46))
- **terms:** unify explicit opt-in App Store terms confirmation ([#49](https://github.com/Kosthi/ipatool-rs/pull/49), closes [#35](https://github.com/Kosthi/ipatool-rs/issues/35))
- **purchase:** add opt-in `--accept-terms` flag ([#34](https://github.com/Kosthi/ipatool-rs/pull/34) — special thanks to [@Lucifer7535](https://github.com/Lucifer7535)!)

### 🐛 Bug Fixes

- **ios,macos:** polish Diagnostics and `.pkg` decryption ([#48](https://github.com/Kosthi/ipatool-rs/pull/48))

## Install ipatool-rs 0.5.2

```sh
brew install Kosthi/tap/ipatool-rs
```
"""


class GenerateAltStoreSourceTests(unittest.TestCase):
    def test_extract_release_notes_cleans_markdown_and_spacing(self) -> None:
        notes = gen.extract_release_notes(SAMPLE_RELEASE_BODY, "0.5.2")
        self.assertNotIn("Install ipatool-rs", notes)
        self.assertNotIn("(#46)", notes)
        self.assertNotIn("(#49, closes #35)", notes)
        self.assertNotIn("(#48)", notes)
        # Preserve contributor attribution when present inside parentheses.
        self.assertIn("@Lucifer7535", notes)
        # Normalize scope prefixes and drop blank lines right after headings.
        self.assertIn("🚀 Features\n• OTA: add Zero-CA OTA installation", notes)
        self.assertIn("• Terms: unify explicit opt-in App Store terms confirmation", notes)
        self.assertIn("🐛 Bug Fixes\n• iOS / macOS: polish Diagnostics", notes)

    def test_summarize_release_caption_is_concise(self) -> None:
        notes = gen.extract_release_notes(SAMPLE_RELEASE_BODY, "0.5.2")
        caption = gen.summarize_release_caption(notes, "0.5.2", max_len=140)
        self.assertLessEqual(len(caption), 140)
        self.assertTrue(caption.startswith("Add Zero-CA OTA installation"))
        self.assertNotIn("--reflector", caption)
        self.assertTrue(caption.endswith((".", "…")))

    def test_build_source_schema_and_compatibility(self) -> None:
        releases = [
            {
                "tag_name": "v0.5.2",
                "draft": False,
                "prerelease": False,
                "published_at": "2026-12-22T07:52:03Z",
                "body": SAMPLE_RELEASE_BODY,
                "assets": [
                    {
                        "name": gen.IPA_ASSET_NAME,
                        "size": 5946547,
                        "browser_download_url": "https://example.invalid/ipatool-ios.ipa",
                    }
                ],
            }
        ]
        source = gen.build_source(
            repo="Kosthi/ipatool-rs",
            releases=releases,
            fetch_remote_hashes=False,
        )

        # Source-level fields
        self.assertEqual(source["name"], "ipatool-rs")
        self.assertEqual(source["identifier"], "rs.ipatool.source")
        self.assertEqual(source["featuredApps"], [gen.APP_BUNDLE_ID])
        self.assertTrue(source["headerURL"].endswith(f"/{gen.HEADER_ASSET_PATH}"))
        for key in ("base", "en", "zh-hans", "zh"):
            self.assertIn(key, source["localizedSubtitles"])
            self.assertIn(key, source["localizedDescriptions"])

        # App-level fields
        app = source["apps"][0]
        self.assertEqual(app["bundleIdentifier"], gen.APP_BUNDLE_ID)
        self.assertLessEqual(len(app["subtitle"]), 48)
        for key in ("base", "en", "zh-hans", "zh"):
            self.assertIn(key, app["localizedSubtitles"])
            self.assertIn(key, app["localizedDescriptions"])

        # Dual screenshot format: v2 `screenshots` + legacy `screenshotURLs`
        iphone_shots = app["screenshots"]["iphone"]
        ipad_shots = app["screenshots"]["ipad"]
        self.assertEqual(len(iphone_shots), len(gen.IPHONE_SCREENSHOTS))
        self.assertEqual(len(ipad_shots), len(gen.IPAD_SCREENSHOTS))
        self.assertEqual(
            app["screenshotURLs"],
            [shot["imageURL"] for shot in iphone_shots],
        )
        for shot in iphone_shots + ipad_shots:
            self.assertGreater(shot["width"], 0)
            self.assertGreater(shot["height"], 0)
            # SideStore & AltStore decode screenshot dimensions as Int16
            self.assertLessEqual(shot["width"], 32767)
            self.assertLessEqual(shot["height"], 32767)

        # App permissions stay aligned with iOS Info.plist metadata
        privacy = app["appPermissions"]["privacy"]
        self.assertEqual(
            privacy["NSLocalNetworkUsageDescription"],
            gen.LOCAL_NETWORK_USAGE_DESCRIPTION,
        )

        # News card for latest release
        self.assertEqual(len(source["news"]), 1)
        news_item = source["news"][0]
        self.assertEqual(news_item["title"], "ipatool 0.5.2 Released")
        self.assertEqual(news_item["appID"], gen.APP_BUNDLE_ID)
        self.assertEqual(news_item["imageURL"], source["headerURL"])
        self.assertFalse(news_item["notify"])

    def test_committed_assets_and_info_plist_match_metadata(self) -> None:
        icon_path = REPO_ROOT / gen.ICON_ASSET_PATH
        self.assertTrue(icon_path.is_file(), f"Missing icon: {icon_path}")
        self.assertEqual(read_png_size(icon_path), (1024, 1024))

        header_path = REPO_ROOT / gen.HEADER_ASSET_PATH
        self.assertTrue(header_path.is_file(), f"Missing header: {header_path}")
        hw, hh = read_jpeg_size(header_path)
        self.assertAlmostEqual(hw / hh, 1.5, places=2)

        for rel_path, expected_w, expected_h in (
            gen.IPHONE_SCREENSHOTS + gen.IPAD_SCREENSHOTS
        ):
            shot_path = REPO_ROOT / rel_path
            self.assertTrue(shot_path.is_file(), f"Missing screenshot: {shot_path}")
            self.assertEqual(
                read_png_size(shot_path),
                (expected_w, expected_h),
                f"Dimension mismatch for {rel_path}",
            )

        project_yml_path = REPO_ROOT / "ios/project.yml"
        self.assertEqual(
            read_project_yml_string(project_yml_path, "NSLocalNetworkUsageDescription"),
            gen.LOCAL_NETWORK_USAGE_DESCRIPTION,
        )

        en_info_plist_strings = REPO_ROOT / "ios/Resources/en.lproj/InfoPlist.strings"
        self.assertEqual(
            read_strings_entry(en_info_plist_strings, "NSLocalNetworkUsageDescription"),
            gen.LOCAL_NETWORK_USAGE_DESCRIPTION,
        )


if __name__ == "__main__":
    unittest.main()
