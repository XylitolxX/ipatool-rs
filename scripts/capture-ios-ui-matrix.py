#!/usr/bin/env python3
"""
Automated multi-device, multi-iOS-version, multi-trait visual QA matrix runner for IpatoolIOS.

Builds the Debug-iphonesimulator app once (automatically building missing simulator static
archives `.cache/unicorn-tci-ios-sim/libunicorn.a` and
`target/aarch64-apple-ios-sim/release/libipatool_ffi.a`), resolves compatible simulator device
types across every installed iOS Simulator runtime, launches deterministic `#if DEBUG` UI
fixture scenes across Light/Dark mode, en/zh-Hans locales, and Dynamic Type tiers, captures
crisp PNGs with normalized 9:41 status bars, and emits `manifest.json` + an interactive
`index.html` gallery.

Prerequisites (auto-built when missing unless `--skip-build` is passed):
  ./scripts/build-unicorn-tci-ios.sh --sim
  UNICORN_TCI_LIB_DIR=.cache/unicorn-tci-ios-sim \
    cargo build -p ipatool-ffi --release --locked --target aarch64-apple-ios-sim

Usage examples:
  # Run full orthogonal baseline matrix across all installed iOS runtimes:
  ./scripts/capture-ios-ui-matrix.py --out-dir build/ui-matrix/baseline

  # Quick subset on specific profiles & runtime:
  ./scripts/capture-ios-ui-matrix.py --out-dir build/ui-matrix/quick --runtimes 27.3 --profiles se,pro,ipad_pro

  # Skip xcodebuild when app is already fresh:
  ./scripts/capture-ios-ui-matrix.py --out-dir build/ui-matrix/after --skip-build
"""

from __future__ import annotations

import argparse
import html
import json
import os
import subprocess
import sys
import time
from dataclasses import dataclass, asdict
from pathlib import Path
from typing import Dict, List, Optional, Tuple


REPO_ROOT = Path(__file__).resolve().parent.parent
DEFAULT_DEVELOPER_DIR = "/Applications/Xcode.app/Contents/Developer"
BUNDLE_ID = "rs.ipatool.ios"

# Ordered preference list of simulator device types for each layout breakpoint.
DEVICE_PROFILES: Dict[str, List[str]] = {
    "se": [
        "iPhone SE (3rd generation)",
        "iPhone SE (2nd generation)",
        "iPhone 13 mini",
        "iPhone 12 mini",
    ],
    "pro": [
        "iPhone 18 Pro",
        "iPhone 17 Pro",
        "iPhone 16 Pro",
        "iPhone 15 Pro",
        "iPhone 14 Pro",
    ],
    "promax": [
        "iPhone 18 Pro Max",
        "iPhone 17 Pro Max",
        "iPhone 16 Pro Max",
        "iPhone 15 Pro Max",
        "iPhone 14 Pro Max",
    ],
    "air": [
        "iPhone Air",
        "iPhone 17",
        "iPhone 16",
    ],
    "duo": [
        "iPhone Duo",
    ],
    "ipad_mini": [
        "iPad mini (A20 Pro)",
        "iPad mini (A17 Pro)",
        "iPad mini (6th generation)",
    ],
    "ipad_pro": [
        "iPad Pro 13-inch (M5)",
        "iPad Pro 13-inch (M5) (16GB)",
        "iPad Pro 13-inch (M4)",
        "iPad Pro (12.9-inch) (6th generation)",
    ],
}

ALL_SCENES = [
    "search_empty",
    "search_results",
    "search_error",
    "library_signed_out",
    "library_populated",
    "detail_search",
    "detail_purchased",
    "downloads_empty",
    "downloads_populated",
    "account_signed_out",
    "account_signed_in",
    "add_account_2fa",
    "about_page",
    "about_update",
    "diagnostics_page",
    "ca_guide_sheet",
    "storefront_sheet",
    "terms_confirm_alert",
    "toast_banner",
    "update_toast",
]

KEY_SCENES = [
    "search_results",
    "library_populated",
    "detail_search",
    "downloads_populated",
    "account_signed_in",
]

SHEET_SCENES = {
    "add_account_2fa",
    "ca_guide_sheet",
    "storefront_sheet",
    "terms_confirm_alert",
    "toast_banner",
    "update_toast",
}


@dataclass
class ShotSpec:
    scene: str
    appearance: str = "light"  # light | dark
    lang: str = "en"  # en | zh-Hans
    content_size: str = "default"  # default | AX3 | etc.

    @property
    def filename(self) -> str:
        parts = [self.scene, self.appearance, self.lang]
        if self.content_size != "default":
            parts.append(self.content_size)
        return "_".join(parts) + ".png"


@dataclass
class CapturedShot:
    runtime_version: str
    runtime_id: str
    profile: str
    device_name: str
    scene: str
    appearance: str
    lang: str
    content_size: str
    relative_path: str


def build_env() -> Dict[str, str]:
    env = os.environ.copy()
    env.setdefault("DEVELOPER_DIR", DEFAULT_DEVELOPER_DIR)
    return env


def run_cmd(
    args: List[str],
    *,
    env: Dict[str, str],
    cwd: Optional[Path] = None,
    check: bool = True,
    capture: bool = True,
) -> subprocess.CompletedProcess:
    return subprocess.run(
        args,
        cwd=str(cwd) if cwd else None,
        env=env,
        check=check,
        text=True,
        stdout=subprocess.PIPE if capture else None,
        stderr=subprocess.PIPE if capture else None,
    )


def simctl_json(env: Dict[str, str]) -> dict:
    proc = run_cmd(["xcrun", "simctl", "list", "-j"], env=env)
    return json.loads(proc.stdout)


def parse_version_tuple(version: str) -> Tuple[int, ...]:
    parts = []
    for tok in version.split("."):
        try:
            parts.append(int(tok))
        except ValueError:
            parts.append(0)
    return tuple(parts)


def resolve_ios_runtimes(data: dict, filter_versions: Optional[List[str]]) -> List[dict]:
    runtimes = [
        rt
        for rt in data.get("runtimes", [])
        if rt.get("isAvailable")
        and str(rt.get("identifier", "")).startswith("com.apple.CoreSimulator.SimRuntime.iOS-")
    ]
    runtimes.sort(key=lambda r: parse_version_tuple(r.get("version", "0")), reverse=True)
    if filter_versions:
        wanted = {v.strip() for v in filter_versions if v.strip()}
        runtimes = [
            rt
            for rt in runtimes
            if rt.get("version") in wanted
            or any(str(rt.get("version", "")).startswith(w + ".") for w in wanted)
        ]
    return runtimes


def resolve_device_type_for_runtime(runtime: dict, profile: str) -> Optional[dict]:
    supported = runtime.get("supportedDeviceTypes", [])
    by_name = {dt["name"]: dt for dt in supported}
    for candidate in DEVICE_PROFILES.get(profile, []):
        if candidate in by_name:
            return by_name[candidate]
    # Fallback substring match (e.g. "iPad Pro 13-inch (M5) (12GB)")
    for candidate in DEVICE_PROFILES.get(profile, []):
        for name, dt in by_name.items():
            if candidate in name:
                return dt
    return None


def find_or_create_simulator(
    env: Dict[str, str],
    sim_data: dict,
    runtime: dict,
    profile: str,
    device_type: dict,
) -> Tuple[str, str]:
    rt_id = runtime["identifier"]
    rt_ver = runtime["version"]
    target_name = f"ipatool-qa-{profile}-iOS{rt_ver}"

    for dev in sim_data.get("devices", {}).get(rt_id, []):
        if dev.get("isAvailable") and dev.get("name") == target_name:
            return dev["udid"], dev["name"]

    # Reuse an existing default simulator if profile matches and runtime already has one
    # only if we want zero extra devices; creating a dedicated QA device keeps user sims clean!
    proc = run_cmd(
        ["xcrun", "simctl", "create", target_name, device_type["identifier"], rt_id],
        env=env,
    )
    udid = proc.stdout.strip()
    print(f"  + Created simulator {target_name} ({device_type['name']}, {udid})")
    return udid, target_name


def ensure_simulator_static_libs(env: Dict[str, str]) -> None:
    unicorn_sim_dir = REPO_ROOT / ".cache/unicorn-tci-ios-sim"
    unicorn_sim_lib = unicorn_sim_dir / "libunicorn.a"
    if not unicorn_sim_lib.is_file():
        print("==> Building missing Unicorn-TCI simulator archive (.cache/unicorn-tci-ios-sim)...")
        run_cmd(
            [str(REPO_ROOT / "scripts/build-unicorn-tci-ios.sh"), "--sim"],
            env=env,
            cwd=REPO_ROOT,
            capture=False,
        )

    ffi_sim_lib = REPO_ROOT / "target/aarch64-apple-ios-sim/release/libipatool_ffi.a"
    if not ffi_sim_lib.is_file():
        print("==> Building missing ipatool-ffi simulator staticlib (aarch64-apple-ios-sim)...")
        cargo_env = env.copy()
        cargo_env["UNICORN_TCI_LIB_DIR"] = str(unicorn_sim_dir)
        run_cmd(
            [
                "cargo",
                "build",
                "-p",
                "ipatool-ffi",
                "--release",
                "--locked",
                "--target",
                "aarch64-apple-ios-sim",
            ],
            env=cargo_env,
            cwd=REPO_ROOT,
            capture=False,
        )


def build_simulator_app(env: Dict[str, str], derived_data: Path) -> Path:
    ensure_simulator_static_libs(env)
    print("==> Regenerating Xcode project via XcodeGen...")
    run_cmd(
        ["xcodegen", "generate", "--spec", "ios/project.yml", "--project", "ios"],
        env=env,
        cwd=REPO_ROOT,
        capture=False,
    )
    print("==> Building IpatoolIOS (Debug, iphonesimulator arm64)...")
    run_cmd(
        [
            "xcodebuild",
            "-project",
            "ios/IpatoolIOS.xcodeproj",
            "-scheme",
            "IpatoolIOS",
            "-configuration",
            "Debug",
            "-sdk",
            "iphonesimulator",
            "-arch",
            "arm64",
            "-derivedDataPath",
            str(derived_data),
            "CODE_SIGNING_ALLOWED=NO",
            "ONLY_ACTIVE_ARCH=YES",
            "build",
            "-quiet",
        ],
        env=env,
        cwd=REPO_ROOT,
        capture=False,
    )
    app_path = derived_data / "Build/Products/Debug-iphonesimulator/IpatoolIOS.app"
    if not app_path.is_dir():
        raise RuntimeError(f"Expected built app not found at {app_path}")
    return app_path


def build_shot_plan(profile: str, is_primary_runtime: bool) -> List[ShotSpec]:
    shots: List[ShotSpec] = []
    if profile == "pro":
        if is_primary_runtime:
            for scene in ALL_SCENES:
                shots.append(ShotSpec(scene=scene, appearance="light", lang="en"))
            for scene in KEY_SCENES:
                shots.append(ShotSpec(scene=scene, appearance="dark", lang="en"))
            for scene in KEY_SCENES:
                shots.append(ShotSpec(scene=scene, appearance="light", lang="zh-Hans"))
            for scene in ["search_results", "detail_search", "downloads_populated", "account_signed_in"]:
                shots.append(ShotSpec(scene=scene, appearance="light", lang="en", content_size="AX3"))
        else:
            # Secondary iOS versions: focus on high-signal cross-OS differences (TabBar, Search, Sheets, Dark)
            for scene in ["search_empty", "search_results", "library_populated", "detail_search", "downloads_populated", "account_signed_in", "toast_banner"]:
                shots.append(ShotSpec(scene=scene, appearance="light", lang="en"))
            for scene in ["search_results", "downloads_populated"]:
                shots.append(ShotSpec(scene=scene, appearance="dark", lang="en"))
    elif profile == "se":
        for scene in ["search_empty", "search_results", "detail_search", "downloads_populated", "account_signed_in", "ca_guide_sheet"]:
            shots.append(ShotSpec(scene=scene, appearance="light", lang="en"))
        if is_primary_runtime:
            for scene in ["detail_search", "downloads_populated"]:
                shots.append(ShotSpec(scene=scene, appearance="light", lang="zh-Hans", content_size="AX3"))
    elif profile == "ipad_pro":
        for scene in KEY_SCENES:
            shots.append(ShotSpec(scene=scene, appearance="light", lang="en"))
        if is_primary_runtime:
            shots.append(ShotSpec(scene="detail_purchased", appearance="dark", lang="zh-Hans"))
            shots.append(ShotSpec(scene="downloads_populated", appearance="dark", lang="zh-Hans"))
    elif profile in ("ipad_mini", "promax", "air"):
        for scene in ["search_results", "detail_search", "downloads_populated"]:
            shots.append(ShotSpec(scene=scene, appearance="light", lang="en"))
    else:
        for scene in KEY_SCENES:
            shots.append(ShotSpec(scene=scene, appearance="light", lang="en"))
    return shots


def boot_and_prepare(env: Dict[str, str], udid: str, app_path: Path) -> None:
    run_cmd(["xcrun", "simctl", "boot", udid], env=env, check=False)
    run_cmd(["xcrun", "simctl", "bootstatus", udid, "-b"], env=env)
    run_cmd(
        [
            "xcrun",
            "simctl",
            "status_bar",
            udid,
            "override",
            "--time",
            "9:41",
            "--dataNetwork",
            "wifi",
            "--wifiMode",
            "active",
            "--wifiBars",
            "3",
            "--cellularMode",
            "active",
            "--cellularBars",
            "4",
            "--batteryState",
            "charged",
            "--batteryLevel",
            "100",
        ],
        env=env,
        check=False,
    )
    run_cmd(["xcrun", "simctl", "install", udid, str(app_path)], env=env)


def capture_shots_on_device(
    env: Dict[str, str],
    udid: str,
    runtime: dict,
    profile: str,
    device_type_name: str,
    shots: List[ShotSpec],
    out_root: Path,
) -> List[CapturedShot]:
    rt_ver = runtime["version"]
    rt_id = runtime["identifier"]
    sub_dir = out_root / f"iOS-{rt_ver}" / profile
    sub_dir.mkdir(parents=True, exist_ok=True)

    current_appearance: Optional[str] = None
    captured: List[CapturedShot] = []

    for idx, shot in enumerate(shots, 1):
        if shot.appearance != current_appearance:
            run_cmd(["xcrun", "simctl", "ui", udid, "appearance", shot.appearance], env=env)
            current_appearance = shot.appearance
            time.sleep(0.35)

        run_cmd(["xcrun", "simctl", "terminate", udid, BUNDLE_ID], env=env, check=False)

        locale_id = "zh_Hans_CN" if shot.lang == "zh-Hans" else "en_US"
        launch_args = [
            "xcrun",
            "simctl",
            "launch",
            udid,
            BUNDLE_ID,
            "-AppleLanguages",
            f"({shot.lang})",
            "-AppleLocale",
            locale_id,
            "-ui-fixture",
            shot.scene,
        ]
        if shot.content_size != "default":
            launch_args.extend(["-ui-content-size", shot.content_size])

        run_cmd(launch_args, env=env)
        is_ipad = profile.startswith("ipad")
        if idx == 1:
            settle = 2.8
        elif is_ipad or shot.scene in SHEET_SCENES:
            settle = 2.1
        else:
            settle = 1.4
        time.sleep(settle)

        png_path = sub_dir / shot.filename
        run_cmd(["xcrun", "simctl", "io", udid, "screenshot", str(png_path)], env=env)
        rel = png_path.relative_to(out_root).as_posix()
        print(f"    [{idx}/{len(shots)}] {rel}")

        captured.append(
            CapturedShot(
                runtime_version=rt_ver,
                runtime_id=rt_id,
                profile=profile,
                device_name=device_type_name,
                scene=shot.scene,
                appearance=shot.appearance,
                lang=shot.lang,
                content_size=shot.content_size,
                relative_path=rel,
            )
        )

    run_cmd(["xcrun", "simctl", "terminate", udid, BUNDLE_ID], env=env, check=False)
    return captured


def write_gallery_html(out_root: Path, shots: List[CapturedShot], title: str) -> Path:
    runtimes = sorted({s.runtime_version for s in shots}, key=parse_version_tuple, reverse=True)
    profiles = sorted({s.profile for s in shots})
    scenes = sorted({s.scene for s in shots})

    cards = []
    for s in shots:
        meta = f"iOS {s.runtime_version} · {s.device_name} · {s.appearance} · {s.lang}"
        if s.content_size != "default":
            meta += f" · {s.content_size}"
        cards.append(
            f'<figure class="card" data-rt="{html.escape(s.runtime_version)}" '
            f'data-profile="{html.escape(s.profile)}" data-scene="{html.escape(s.scene)}" '
            f'data-appearance="{html.escape(s.appearance)}" data-lang="{html.escape(s.lang)}">'
            f'<a href="{html.escape(s.relative_path)}" target="_blank">'
            f'<img loading="lazy" src="{html.escape(s.relative_path)}" alt="{html.escape(s.scene)}"/></a>'
            f'<figcaption><strong>{html.escape(s.scene)}</strong><span>{html.escape(meta)}</span></figcaption>'
            f"</figure>"
        )

    def make_options(values: List[str], label_prefix: str = "") -> str:
        return "".join(
            f'<option value="{html.escape(v)}">{html.escape(label_prefix + v)}</option>'
            for v in values
        )

    page = f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width,initial-scale=1"/>
<title>{html.escape(title)}</title>
<style>
  :root {{ color-scheme: dark light; font-family: -apple-system, BlinkMacSystemFont, sans-serif; }}
  body {{ margin: 0; padding: 20px; background: #111318; color: #f1f5f9; }}
  header {{ display: flex; flex-wrap: wrap; gap: 12px; align-items: center; margin-bottom: 18px; }}
  h1 {{ font-size: 20px; margin: 0 12px 0 0; }}
  select {{ background: #1e232d; color: #f1f5f9; border: 1px solid #334155; border-radius: 8px; padding: 6px 10px; font-size: 13px; }}
  .count {{ font-size: 13px; color: #94a3b8; margin-left: auto; }}
  .grid {{ display: grid; grid-template-columns: repeat(auto-fill, minmax(260px, 1fr)); gap: 16px; }}
  .card {{ margin: 0; background: #1a1f29; border: 1px solid #2b3242; border-radius: 14px; overflow: hidden; display: flex; flex-direction: column; }}
  .card img {{ width: 100%; height: auto; display: block; background: #000; }}
  figcaption {{ padding: 10px 12px; display: flex; flex-direction: column; gap: 3px; font-size: 12px; }}
  figcaption strong {{ font-size: 13px; color: #fff; }}
  figcaption span {{ color: #94a3b8; }}
  .hidden {{ display: none !important; }}
</style>
</head>
<body>
<header>
  <h1>{html.escape(title)}</h1>
  <select id="f-rt"><option value="">All iOS</option>{make_options(runtimes, "iOS ")}</select>
  <select id="f-profile"><option value="">All Devices</option>{make_options(profiles)}</select>
  <select id="f-scene"><option value="">All Scenes</option>{make_options(scenes)}</select>
  <select id="f-app"><option value="">Light & Dark</option><option value="light">light</option><option value="dark">dark</option></select>
  <select id="f-lang"><option value="">All Languages</option><option value="en">en</option><option value="zh-Hans">zh-Hans</option></select>
  <span class="count" id="count"></span>
</header>
<main class="grid">{"".join(cards)}</main>
<script>
const filters = ['f-rt', 'f-profile', 'f-scene', 'f-app', 'f-lang'].map(id => document.getElementById(id));
const cards = Array.from(document.querySelectorAll('.card'));
const countEl = document.getElementById('count');
function apply() {{
  const [rt, prof, scene, app, lang] = filters.map(f => f.value);
  let visible = 0;
  for (const c of cards) {{
    const ok = (!rt || c.dataset.rt === rt)
      && (!prof || c.dataset.profile === prof)
      && (!scene || c.dataset.scene === scene)
      && (!app || c.dataset.appearance === app)
      && (!lang || c.dataset.lang === lang);
    c.classList.toggle('hidden', !ok);
    if (ok) visible++;
  }}
  countEl.textContent = `${{visible}} / ${{cards.length}} screenshots`;
}}
filters.forEach(f => f.addEventListener('change', apply));
apply();
</script>
</body>
</html>
"""
    html_path = out_root / "index.html"
    html_path.write_text(page, encoding="utf-8")
    return html_path


def main() -> int:
    parser = argparse.ArgumentParser(description="Capture IpatoolIOS visual QA matrix across devices & iOS versions.")
    parser.add_argument("--out-dir", default="build/ui-matrix/latest", help="Output directory for screenshots & HTML gallery.")
    parser.add_argument("--runtimes", default="", help="Comma-separated iOS versions (e.g. '27.3,26.5,18.6'). Defaults to all installed.")
    parser.add_argument("--profiles", default="se,pro,ipad_pro", help="Comma-separated device profiles: se,pro,promax,air,ipad_mini,ipad_pro.")
    parser.add_argument("--skip-build", action="store_true", help="Reuse existing build/ios-sim-derived IpatoolIOS.app.")
    parser.add_argument("--keep-booted", action="store_true", help="Leave simulators booted after finishing.")
    args = parser.parse_args()

    env = build_env()
    out_root = Path(args.out_dir)
    if not out_root.is_absolute():
        out_root = REPO_ROOT / out_root
    out_root.mkdir(parents=True, exist_ok=True)

    derived_data = REPO_ROOT / "build/ios-sim-derived"
    if args.skip_build:
        app_path = derived_data / "Build/Products/Debug-iphonesimulator/IpatoolIOS.app"
        if not app_path.is_dir():
            print(f"error: --skip-build set but {app_path} not found", file=sys.stderr)
            return 1
    else:
        app_path = build_simulator_app(env, derived_data)

    sim_data = simctl_json(env)
    filter_rts = [x for x in args.runtimes.split(",") if x.strip()] if args.runtimes else None
    runtimes = resolve_ios_runtimes(sim_data, filter_rts)
    if not runtimes:
        print("error: no matching available iOS Simulator runtimes found", file=sys.stderr)
        return 1

    profiles = [p.strip() for p in args.profiles.split(",") if p.strip()]
    print(f"==> Runtimes: {[r['version'] for r in runtimes]}")
    print(f"==> Profiles: {profiles}")

    all_captured: List[CapturedShot] = []

    for rt_idx, runtime in enumerate(runtimes):
        is_primary = rt_idx == 0
        rt_ver = runtime["version"]
        print(f"\n=== Runtime iOS {rt_ver} ({runtime['identifier']}) ===")

        for profile in profiles:
            device_type = resolve_device_type_for_runtime(runtime, profile)
            if not device_type:
                print(f"  ! Skipping profile '{profile}': no compatible device type in iOS {rt_ver}")
                continue

            # Refresh sim_data only if creating new device
            udid, sim_name = find_or_create_simulator(env, sim_data, runtime, profile, device_type)
            shots = build_shot_plan(profile, is_primary_runtime=is_primary)
            print(f"  -> {sim_name} ({device_type['name']}) — {len(shots)} shots")

            boot_and_prepare(env, udid, app_path)
            captured = capture_shots_on_device(
                env=env,
                udid=udid,
                runtime=runtime,
                profile=profile,
                device_type_name=device_type["name"],
                shots=shots,
                out_root=out_root,
            )
            all_captured.extend(captured)

            if not args.keep_booted:
                run_cmd(["xcrun", "simctl", "shutdown", udid], env=env, check=False)

    manifest_path = out_root / "manifest.json"
    manifest_path.write_text(
        json.dumps([asdict(s) for s in all_captured], indent=2, ensure_ascii=False),
        encoding="utf-8",
    )
    html_path = write_gallery_html(out_root, all_captured, title=f"IpatoolIOS UI Matrix ({out_root.name})")
    print(f"\n==> Captured {len(all_captured)} screenshots")
    print(f"    Manifest: {manifest_path}")
    print(f"    Gallery:  {html_path}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
