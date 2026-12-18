#!/usr/bin/env python3
"""Enforce Poki's pinned stable Xcode and official iOS SDK policy for external releases.

External distribution channels (Pre-alpha, Alpha, Beta, Stable, compatibility releases, and R2
mirrors) must only be built with and promote IPAs produced by an approved stable Xcode and official
iOS SDK recorded in config/release-toolchain.json.

Verification always inspects actual toolchain/SDK metadata and resolved realpaths rather than
relying on directory names, symlinks, or runner labels. Local development builds are unaffected.
"""

from __future__ import annotations

import argparse
import json
import os
import plistlib
import re
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_MANIFEST = REPO_ROOT / "config" / "release-toolchain.json"

PRERELEASE_TOKENS = frozenset({
    "alpha",
    "beta",
    "canary",
    "gmseed",
    "preview",
    "prerelease",
    "rc",
    "seed",
})
PRERELEASE_PHRASES = (
    "release_candidate",
    "release-candidate",
    "release candidate",
    "developer_preview",
    "developer-preview",
    "developer preview",
)
BETA_BUILD_RE = re.compile(r"^[0-9]+[A-Z][0-9]{4,}[a-z]$")


class PolicyError(Exception):
    """Invalid manifest or CLI invocation (exit 2)."""


class VerificationError(Exception):
    """Toolchain or artifact failed external release policy (exit 1)."""


def load_manifest(path: Path) -> dict:
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as error:
        raise PolicyError(f"Could not read toolchain manifest {path}: {error}") from error
    if not isinstance(data, dict) or data.get("schema") != 1:
        raise PolicyError(f"Unsupported toolchain manifest schema in {path}")
    selected = data.get("selected_xcode")
    if not isinstance(selected, dict) or not isinstance(selected.get("ios_sdk"), dict):
        raise PolicyError(f"Manifest {path} is missing selected_xcode.ios_sdk")
    for field in ("version", "build", "dt_xcode"):
        if not isinstance(selected.get(field), str) or not selected[field].strip():
            raise PolicyError(f"Manifest {path} is missing selected_xcode.{field}")
    sdk = selected["ios_sdk"]
    for field in ("platform", "name", "version", "build", "platform_build"):
        if not isinstance(sdk.get(field), str) or not sdk[field].strip():
            raise PolicyError(f"Manifest {path} is missing selected_xcode.ios_sdk.{field}")
    deployment = data.get("deployment_target")
    if not isinstance(deployment, dict) or not isinstance(deployment.get("minimum_os_version"), str):
        raise PolicyError(f"Manifest {path} is missing deployment_target.minimum_os_version")
    approved = data.get("approved_artifact_toolchains")
    if not isinstance(approved, list) or not approved:
        raise PolicyError(f"Manifest {path} must list at least one approved_artifact_toolchains entry")
    return data


def prerelease_path_marker(name: str) -> str | None:
    lowered = name.lower()
    for phrase in PRERELEASE_PHRASES:
        if phrase in lowered:
            return phrase
    tokens = [tok for tok in re.split(r"[^a-z0-9]+", lowered) if tok]
    for tok in tokens:
        if tok in PRERELEASE_TOKENS:
            return tok
        if re.fullmatch(r"(?:beta|rc|seed)[0-9]+", tok):
            return tok
    return None


def looks_like_beta_build(build_id: str | None) -> bool:
    return bool(build_id and BETA_BUILD_RE.fullmatch(build_id))


def read_plist(path: Path) -> dict:
    try:
        with path.open("rb") as handle:
            data = plistlib.load(handle)
    except (OSError, plistlib.InvalidFileException, ValueError) as error:
        raise VerificationError(f"Could not read plist {path}: {error}") from error
    if not isinstance(data, dict):
        raise VerificationError(f"Expected dictionary plist at {path}")
    return data


def run_tool(args: list[str], developer_dir: Path | None = None) -> str:
    env = dict(os.environ)
    if developer_dir is not None:
        env["DEVELOPER_DIR"] = str(developer_dir)
    try:
        result = subprocess.run(args, capture_output=True, text=True, env=env, check=False)
    except OSError as error:
        raise VerificationError(f"Could not execute {args[0]}: {error}") from error
    if result.returncode != 0:
        detail = (result.stderr or result.stdout).strip()
        raise VerificationError(f"{' '.join(args)} failed (exit {result.returncode}): {detail or 'no output'}")
    return result.stdout.strip()


def resolve_active_developer_dir(explicit: str | None) -> Path:
    if explicit:
        return Path(explicit)
    env_dir = os.environ.get("DEVELOPER_DIR", "").strip()
    if env_dir:
        return Path(env_dir)
    output = run_tool(["xcode-select", "-p"])
    if not output:
        raise VerificationError("xcode-select -p returned an empty developer directory")
    return Path(output.splitlines()[0].strip())


def parse_xcodebuild_version(output: str) -> tuple[str, str]:
    version_match = re.search(r"^Xcode\s+([0-9]+(?:\.[0-9]+)*)\s*$", output, re.M)
    build_match = re.search(r"^Build version\s+([A-Za-z0-9]+)\s*$", output, re.M)
    if not version_match or not build_match:
        raise VerificationError(f"Unexpected xcodebuild -version output: {output!r}")
    return version_match.group(1), build_match.group(1)


def inspect_developer_dir(raw_developer_dir: Path, manifest: dict) -> dict:
    reasons: list[str] = []
    if not raw_developer_dir.exists():
        raise VerificationError(f"Developer directory does not exist: {raw_developer_dir}")

    resolved_dev = Path(os.path.realpath(raw_developer_dir))
    if resolved_dev.name != "Developer" or resolved_dev.parent.name != "Contents":
        raise VerificationError(
            f"Developer directory does not point inside a full Xcode.app bundle: {resolved_dev}"
        )

    xcode_app = resolved_dev.parent.parent
    raw_app_name = raw_developer_dir.parent.parent.name
    names_to_check = [("bundle name", xcode_app.name)]
    if raw_app_name != xcode_app.name:
        names_to_check.append(("input bundle name", raw_app_name))
    for label, name in names_to_check:
        marker = prerelease_path_marker(name)
        if marker:
            reasons.append(f"prerelease marker {marker!r} in {label} ({name})")

    xcode_version_plist = read_plist(xcode_app / "Contents" / "version.plist")
    xcode_info_plist = read_plist(xcode_app / "Contents" / "Info.plist")
    xcode_version = str(xcode_version_plist.get("CFBundleShortVersionString", "")).strip()
    xcode_build = str(xcode_version_plist.get("ProductBuildVersion", "")).strip()
    dt_xcode = str(xcode_info_plist.get("DTXcode", "")).strip()
    if not xcode_version or not xcode_build or not dt_xcode:
        raise VerificationError(
            f"Xcode bundle {xcode_app} is missing version/build metadata "
            f"(version={xcode_version!r}, build={xcode_build!r}, DTXcode={dt_xcode!r})"
        )

    platform_dir = resolved_dev / "Platforms" / "iPhoneOS.platform"
    platform_info = read_plist(platform_dir / "Info.plist")
    platform_version_plist = read_plist(platform_dir / "version.plist")
    additional = platform_info.get("AdditionalInfo")
    additional = additional if isinstance(additional, dict) else {}
    sdk_platform = str(additional.get("DTPlatformName") or platform_info.get("DTPlatformName") or "").strip()
    platform_build = str(platform_version_plist.get("ProductBuildVersion", "")).strip()

    sdk_link = platform_dir / "Developer" / "SDKs" / "iPhoneOS.sdk"
    if not sdk_link.exists():
        raise VerificationError(f"iPhoneOS.sdk is missing under {platform_dir}")
    resolved_sdk = Path(os.path.realpath(sdk_link))
    sdk_marker = prerelease_path_marker(resolved_sdk.name)
    if sdk_marker:
        reasons.append(f"prerelease marker {sdk_marker!r} in iOS SDK path ({resolved_sdk.name})")

    sdk_settings = read_plist(resolved_sdk / "SDKSettings.plist")
    sdk_system = read_plist(resolved_sdk / "System" / "Library" / "CoreServices" / "SystemVersion.plist")
    sdk_name = str(sdk_settings.get("CanonicalName", "")).strip()
    sdk_version = str(sdk_settings.get("Version", "")).strip()
    sdk_build = str(sdk_system.get("ProductBuildVersion", "")).strip()
    if not sdk_name or not sdk_version or not sdk_build or not platform_build:
        raise VerificationError(
            f"iOS SDK at {resolved_sdk} is missing metadata "
            f"(name={sdk_name!r}, version={sdk_version!r}, build={sdk_build!r}, platform_build={platform_build!r})"
        )

    live_xcode_version, live_xcode_build = parse_xcodebuild_version(
        run_tool(["xcodebuild", "-version"], developer_dir=resolved_dev)
    )
    live_sdk_version = run_tool(["xcrun", "--sdk", "iphoneos", "--show-sdk-version"], developer_dir=resolved_dev)
    live_sdk_build = run_tool(["xcrun", "--sdk", "iphoneos", "--show-sdk-build-version"], developer_dir=resolved_dev)
    live_sdk_path = Path(
        os.path.realpath(run_tool(["xcrun", "--sdk", "iphoneos", "--show-sdk-path"], developer_dir=resolved_dev))
    )

    if live_xcode_version != xcode_version or live_xcode_build != xcode_build:
        reasons.append(
            f"live xcodebuild -version reports Xcode {live_xcode_version} ({live_xcode_build}), "
            f"which disagrees with bundle version.plist {xcode_version} ({xcode_build})"
        )
    if live_sdk_version != sdk_version:
        reasons.append(
            f"live xcrun --sdk iphoneos --show-sdk-version reports {live_sdk_version}, "
            f"which disagrees with SDKSettings.plist {sdk_version}"
        )
    if live_sdk_build != sdk_build:
        reasons.append(
            f"live xcrun --sdk iphoneos --show-sdk-build-version reports {live_sdk_build}, "
            f"which disagrees with SystemVersion.plist {sdk_build}"
        )
    if live_sdk_path != resolved_sdk:
        reasons.append(
            f"live xcrun --sdk iphoneos --show-sdk-path resolved to {live_sdk_path}, expected {resolved_sdk}"
        )

    selected = manifest["selected_xcode"]
    expected_sdk = selected["ios_sdk"]

    if looks_like_beta_build(xcode_build) or looks_like_beta_build(live_xcode_build):
        reasons.append(f"Xcode build {live_xcode_build} is an Apple prerelease/beta build")
    if looks_like_beta_build(sdk_build) or looks_like_beta_build(live_sdk_build):
        reasons.append(f"iOS SDK build {live_sdk_build} is an Apple prerelease/beta build")

    comparisons = (
        ("Xcode version", xcode_version, selected["version"]),
        ("Xcode build", xcode_build, selected["build"]),
        ("DTXcode", dt_xcode, selected["dt_xcode"]),
        ("iOS SDK platform", sdk_platform, expected_sdk["platform"]),
        ("iOS SDK name", sdk_name, expected_sdk["name"]),
        ("iOS SDK version", sdk_version, expected_sdk["version"]),
        ("iOS SDK build", sdk_build, expected_sdk["build"]),
        ("iOS platform build", platform_build, expected_sdk["platform_build"]),
    )
    for label, actual, expected in comparisons:
        if actual != expected:
            reasons.append(f"{label} is {actual!r}; pinned stable release requires {expected!r}")

    record = {
        "status": "ok" if not reasons else "rejected",
        "policy": manifest.get("policy", ""),
        "developer_dir": str(resolved_dev),
        "xcode_app": str(xcode_app),
        "xcode_version": xcode_version,
        "xcode_build": xcode_build,
        "dt_xcode": dt_xcode,
        "sdk_platform": sdk_platform,
        "sdk_name": sdk_name,
        "sdk_version": sdk_version,
        "sdk_build": sdk_build,
        "platform_build": platform_build,
        "sdk_path": str(resolved_sdk),
        "minimum_os_version": manifest["deployment_target"]["minimum_os_version"],
        "source": selected.get("source", ""),
    }
    if reasons:
        record["reasons"] = reasons
    return record


def format_env_record(record: dict, fmt: str) -> str:
    if fmt == "json":
        return json.dumps(record, indent=2)
    if fmt == "env":
        pairs = (
            ("DEVELOPER_DIR", record["developer_dir"]),
            ("POKI_RELEASE_XCODE_APP", record["xcode_app"]),
            ("POKI_RELEASE_XCODE_VERSION", record["xcode_version"]),
            ("POKI_RELEASE_XCODE_BUILD", record["xcode_build"]),
            ("POKI_RELEASE_DT_XCODE", record["dt_xcode"]),
            ("POKI_RELEASE_SDK_NAME", record["sdk_name"]),
            ("POKI_RELEASE_SDK_VERSION", record["sdk_version"]),
            ("POKI_RELEASE_SDK_BUILD", record["sdk_build"]),
            ("POKI_RELEASE_PLATFORM_BUILD", record["platform_build"]),
        )
        return "\n".join(f"{k}={v}" for k, v in pairs)
    if fmt == "github-output":
        pairs = (
            ("developer-dir", record["developer_dir"]),
            ("xcode-app", record["xcode_app"]),
            ("xcode-version", record["xcode_version"]),
            ("xcode-build", record["xcode_build"]),
            ("dt-xcode", record["dt_xcode"]),
            ("sdk-name", record["sdk_name"]),
            ("sdk-version", record["sdk_version"]),
            ("sdk-build", record["sdk_build"]),
            ("platform-build", record["platform_build"]),
        )
        return "\n".join(f"{k}={v}" for k, v in pairs)
    if fmt == "markdown":
        return "\n".join([
            "### Verified Release Toolchain",
            "",
            "| Field | Value |",
            "| --- | --- |",
            f"| Developer dir | `{record['developer_dir']}` |",
            f"| Xcode | Xcode {record['xcode_version']} ({record['xcode_build']}), DTXcode `{record['dt_xcode']}` |",
            f"| iOS SDK | `{record['sdk_name']}` ({record['sdk_build']}), platform `{record['platform_build']}` |",
            f"| Deployment target | iOS {record['minimum_os_version']} |",
        ])
    return (
        f"Verified stable release toolchain: Xcode {record['xcode_version']} ({record['xcode_build']}, "
        f"DTXcode {record['dt_xcode']}), SDK {record['sdk_name']} ({record['sdk_build']}, "
        f"platform {record['platform_build']}), DEVELOPER_DIR={record['developer_dir']}"
    )


def discover_xcode_candidates(applications_dir: Path, explicit_candidates: list[str]) -> list[Path]:
    raw_paths: list[Path] = [Path(c) for c in explicit_candidates]
    if applications_dir.is_dir():
        for entry in sorted(applications_dir.iterdir()):
            if entry.name == "Xcode.app" or (entry.name.startswith("Xcode") and entry.name.endswith(".app")):
                raw_paths.append(entry)

    seen_real: set[Path] = set()
    candidates: list[Path] = []
    for path in raw_paths:
        dev = path if path.name == "Developer" and path.parent.name == "Contents" else path / "Contents" / "Developer"
        if not dev.exists():
            continue
        real_dev = Path(os.path.realpath(dev))
        if real_dev in seen_real:
            continue
        seen_real.add(real_dev)
        candidates.append(real_dev)
    return sorted(candidates)


def cmd_select_xcode(args: argparse.Namespace, manifest: dict) -> int:
    candidates = discover_xcode_candidates(Path(args.applications_dir), args.candidate or [])
    if not candidates:
        raise VerificationError(
            f"No Xcode.app installations found in {args.applications_dir}; "
            f"pinned stable release requires Xcode {manifest['selected_xcode']['version']} "
            f"({manifest['selected_xcode']['build']}) with SDK {manifest['selected_xcode']['ios_sdk']['name']} "
            f"({manifest['selected_xcode']['ios_sdk']['build']})."
        )

    failures: list[str] = []
    for candidate_dev in candidates:
        try:
            record = inspect_developer_dir(candidate_dev, manifest)
        except VerificationError as error:
            failures.append(f"  - {candidate_dev}: {error}")
            continue
        if record["status"] == "ok":
            print(format_env_record(record, args.format))
            return 0
        summary = (
            f"Xcode {record['xcode_version']} ({record['xcode_build']}), "
            f"SDK {record['sdk_name']} ({record['sdk_build']})"
        )
        failures.append(f"  - {record['xcode_app']} [{summary}]: {'; '.join(record['reasons'])}")

    selected = manifest["selected_xcode"]
    sdk = selected["ios_sdk"]
    raise VerificationError(
        f"Blocked external release build: no installed Xcode matches pinned stable "
        f"Xcode {selected['version']} ({selected['build']}) + {sdk['name']} ({sdk['build']}).\n"
        f"Inspected candidates:\n" + "\n".join(failures)
    )


def cmd_verify_env(args: argparse.Namespace, manifest: dict) -> int:
    dev = resolve_active_developer_dir(args.developer_dir)
    record = inspect_developer_dir(dev, manifest)
    if record["status"] != "ok":
        raise VerificationError(
            f"Blocked external release build: active toolchain at {record['developer_dir']} "
            f"(Xcode {record['xcode_version']} {record['xcode_build']}, "
            f"SDK {record['sdk_name']} {record['sdk_build']}) failed stable release verification: "
            + "; ".join(record["reasons"])
        )
    print(format_env_record(record, args.format))
    return 0


def match_approved_artifact_toolchain(info: dict, manifest: dict) -> dict | None:
    for entry in manifest["approved_artifact_toolchains"]:
        if (
            info.get("DTXcode") == entry["dt_xcode"]
            and info.get("DTXcodeBuild") == entry["xcode_build"]
            and info.get("DTPlatformName") == entry["sdk_platform"]
            and info.get("DTSDKName") == entry["sdk_name"]
            and info.get("DTPlatformVersion") == entry["sdk_version"]
            and info.get("DTSDKBuild") == entry["sdk_build"]
            and info.get("DTPlatformBuild") == entry["platform_build"]
        ):
            return entry
    return None


def verify_bundle_plist(
    label: str,
    info: dict,
    manifest: dict,
    *,
    version: str | None = None,
    build: str | None = None,
    expected_xcode_build: str | None = None,
    expected_sdk_build: str | None = None,
) -> dict:
    reasons: list[str] = []
    required_keys = (
        "CFBundleShortVersionString",
        "CFBundleVersion",
        "DTXcode",
        "DTXcodeBuild",
        "DTSDKName",
        "DTSDKBuild",
        "DTPlatformName",
        "DTPlatformVersion",
        "DTPlatformBuild",
        "MinimumOSVersion",
    )
    missing = [
        key for key in required_keys
        if not isinstance(info.get(key), str) or not str(info.get(key)).strip()
    ]
    if missing:
        reasons.append(f"missing required metadata key(s): {', '.join(missing)}")

    actual_version = str(info.get("CFBundleShortVersionString", "")).strip()
    actual_build = str(info.get("CFBundleVersion", "")).strip()
    if version is not None and actual_version != version:
        reasons.append(f"CFBundleShortVersionString is {actual_version!r}; expected {version!r}")
    if build is not None and actual_build != build:
        reasons.append(f"CFBundleVersion is {actual_build!r}; expected {build!r}")

    expected_min_os = manifest["deployment_target"]["minimum_os_version"]
    actual_min_os = str(info.get("MinimumOSVersion", "")).strip()
    if actual_min_os and actual_min_os != expected_min_os:
        reasons.append(
            f"MinimumOSVersion is {actual_min_os!r}; external releases must preserve {expected_min_os!r}"
        )

    dt_xcode = str(info.get("DTXcode", "")).strip()
    dt_xcode_build = str(info.get("DTXcodeBuild", "")).strip()
    dt_sdk_name = str(info.get("DTSDKName", "")).strip()
    dt_sdk_build = str(info.get("DTSDKBuild", "")).strip()
    dt_platform_name = str(info.get("DTPlatformName", "")).strip()
    dt_platform_version = str(info.get("DTPlatformVersion", "")).strip()
    dt_platform_build = str(info.get("DTPlatformBuild", "")).strip()

    if looks_like_beta_build(dt_xcode_build):
        reasons.append(f"DTXcodeBuild {dt_xcode_build!r} is an Apple prerelease/beta build")
    if looks_like_beta_build(dt_sdk_build):
        reasons.append(f"DTSDKBuild {dt_sdk_build!r} is an Apple prerelease/beta build")
    if looks_like_beta_build(dt_platform_build) and dt_platform_build != dt_sdk_build:
        reasons.append(f"DTPlatformBuild {dt_platform_build!r} is an Apple prerelease/beta build")

    sdk_marker = prerelease_path_marker(dt_sdk_name)
    if sdk_marker:
        reasons.append(f"DTSDKName {dt_sdk_name!r} carries prerelease marker {sdk_marker!r}")

    approved = match_approved_artifact_toolchain(info, manifest) if not missing else None
    if not missing and approved is None:
        allowed = ", ".join(
            f"Xcode {e['xcode_version']} ({e['xcode_build']}/{e['dt_xcode']}) + {e['sdk_name']} ({e['sdk_build']})"
            for e in manifest["approved_artifact_toolchains"]
        )
        reasons.append(
            f"toolchain DTXcode={dt_xcode!r} DTXcodeBuild={dt_xcode_build!r} "
            f"DTSDKName={dt_sdk_name!r} DTSDKBuild={dt_sdk_build!r} "
            f"DTPlatformName={dt_platform_name!r} DTPlatformVersion={dt_platform_version!r} "
            f"DTPlatformBuild={dt_platform_build!r} is not in approved stable toolchains [{allowed}]"
        )

    if expected_xcode_build and dt_xcode_build != expected_xcode_build:
        reasons.append(
            f"DTXcodeBuild is {dt_xcode_build!r}; expected active build {expected_xcode_build!r}"
        )
    if expected_sdk_build and dt_sdk_build != expected_sdk_build:
        reasons.append(
            f"DTSDKBuild is {dt_sdk_build!r}; expected active SDK build {expected_sdk_build!r}"
        )

    if reasons:
        raise VerificationError(f"{label}: " + "; ".join(reasons))

    return {
        "bundle": label,
        "version": actual_version,
        "build": actual_build,
        "xcode_version": approved["xcode_version"],
        "xcode_build": dt_xcode_build,
        "dt_xcode": dt_xcode,
        "sdk_platform": dt_platform_name,
        "sdk_name": dt_sdk_name,
        "sdk_version": dt_platform_version,
        "sdk_build": dt_sdk_build,
        "platform_build": dt_platform_build,
        "minimum_os_version": actual_min_os,
    }


def summarize_artifact_bundles(target: str, kind: str, bundle_records: list[dict], manifest: dict) -> dict:
    primary = bundle_records[0]
    signature_keys = (
        "xcode_build",
        "dt_xcode",
        "sdk_platform",
        "sdk_name",
        "sdk_version",
        "sdk_build",
        "platform_build",
        "minimum_os_version",
    )
    for extra in bundle_records[1:]:
        diffs = [
            f"{k}={extra[k]!r} (main app has {primary[k]!r})"
            for k in signature_keys
            if extra[k] != primary[k]
        ]
        if diffs:
            raise VerificationError(
                f"{extra['bundle']} toolchain metadata disagrees with main app: {', '.join(diffs)}"
            )
    return {
        "status": "ok",
        "kind": kind,
        "target": target,
        "policy": manifest.get("policy", ""),
        "app_version": primary["version"],
        "app_build": primary["build"],
        "xcode_version": primary["xcode_version"],
        "xcode_build": primary["xcode_build"],
        "dt_xcode": primary["dt_xcode"],
        "sdk_platform": primary["sdk_platform"],
        "sdk_name": primary["sdk_name"],
        "sdk_version": primary["sdk_version"],
        "sdk_build": primary["sdk_build"],
        "platform_build": primary["platform_build"],
        "minimum_os_version": primary["minimum_os_version"],
        "bundles": bundle_records,
    }


def verify_app_dir(
    app_path: Path,
    manifest: dict,
    *,
    version: str | None = None,
    build: str | None = None,
    expected_xcode_build: str | None = None,
    expected_sdk_build: str | None = None,
) -> dict:
    main_plist = app_path / "Info.plist"
    if not main_plist.is_file():
        raise VerificationError(f"Expected main app Info.plist at {main_plist}")
    bundles: list[tuple[str, Path]] = [(f"{app_path.name}/Info.plist", main_plist)]
    plugins_dir = app_path / "PlugIns"
    if plugins_dir.is_dir():
        for ext in sorted(plugins_dir.glob("*.appex")):
            ext_plist = ext / "Info.plist"
            if not ext_plist.is_file():
                raise VerificationError(f"Extension {ext.name} is missing Info.plist")
            bundles.append((f"{app_path.name}/PlugIns/{ext.name}/Info.plist", ext_plist))

    records = [
        verify_bundle_plist(
            label,
            read_plist(plist_path),
            manifest,
            version=version,
            build=build,
            expected_xcode_build=expected_xcode_build,
            expected_sdk_build=expected_sdk_build,
        )
        for label, plist_path in bundles
    ]
    return summarize_artifact_bundles(str(app_path), "app", records, manifest)


def verify_ipa_file(
    ipa_path: Path,
    manifest: dict,
    *,
    version: str | None = None,
    build: str | None = None,
    expected_xcode_build: str | None = None,
    expected_sdk_build: str | None = None,
) -> dict:
    app_plist = "Payload/Poki.app/Info.plist"
    ext_re = re.compile(r"Payload/Poki\.app/PlugIns/[^/]+\.appex/Info\.plist")
    try:
        with zipfile.ZipFile(ipa_path) as archive:
            names = [name for name in archive.namelist() if name == app_plist or ext_re.fullmatch(name)]
            if app_plist not in names or len(set(names)) != len(names):
                raise VerificationError(
                    f"{ipa_path}: expected one Payload/Poki.app/Info.plist and no duplicate bundle Info.plists"
                )
            ordered = [app_plist] + sorted(n for n in names if n != app_plist)
            records = []
            for name in ordered:
                try:
                    info = plistlib.loads(archive.read(name))
                except (plistlib.InvalidFileException, ValueError) as error:
                    raise VerificationError(f"{ipa_path} ({name}): invalid plist: {error}") from error
                if not isinstance(info, dict):
                    raise VerificationError(f"{ipa_path} ({name}): expected dictionary plist")
                records.append(
                    verify_bundle_plist(
                        name,
                        info,
                        manifest,
                        version=version,
                        build=build,
                        expected_xcode_build=expected_xcode_build,
                        expected_sdk_build=expected_sdk_build,
                    )
                )
    except (OSError, zipfile.BadZipFile) as error:
        raise VerificationError(f"Could not inspect IPA {ipa_path}: {error}") from error
    return summarize_artifact_bundles(str(ipa_path), "ipa", records, manifest)


def format_artifact_record(record: dict, fmt: str) -> str:
    if fmt == "json":
        return json.dumps(record, indent=2)
    bundle_names = ", ".join(b["bundle"] for b in record["bundles"])
    if fmt == "markdown":
        return "\n".join([
            f"### Verified Release Artifact (`{Path(record['target']).name}`)",
            "",
            "| Field | Value |",
            "| --- | --- |",
            f"| App version | Poki {record['app_version']} ({record['app_build']}) |",
            f"| Xcode | Xcode {record['xcode_version']} ({record['xcode_build']}), DTXcode `{record['dt_xcode']}` |",
            f"| iOS SDK | `{record['sdk_name']}` ({record['sdk_build']}), platform `{record['platform_build']}` |",
            f"| Deployment target | iOS {record['minimum_os_version']} |",
            f"| Verified bundles | `{bundle_names}` |",
        ])
    return (
        f"Verified release {record['kind']} {Path(record['target']).name}: "
        f"Poki {record['app_version']} ({record['app_build']}), "
        f"Xcode {record['xcode_version']} ({record['xcode_build']}, DTXcode {record['dt_xcode']}), "
        f"SDK {record['sdk_name']} ({record['sdk_build']}, platform {record['platform_build']}), "
        f"MinimumOSVersion {record['minimum_os_version']} ({len(record['bundles'])} bundles)"
    )


def format_release_record(record: dict, fmt: str) -> str:
    if fmt == "json":
        return json.dumps(record, indent=2)
    if fmt == "markdown":
        lines = [
            f"### Verified GitHub Release (`{record['tag']}`)",
            "",
            "| IPA | App version | Xcode | iOS SDK | Min iOS |",
            "| --- | --- | --- | --- | --- |",
        ]
        for item in record["ipas"]:
            lines.append(
                f"| `{Path(item['target']).name}` | {item['app_version']} ({item['app_build']}) | "
                f"Xcode {item['xcode_version']} ({item['xcode_build']}) | "
                f"`{item['sdk_name']}` ({item['sdk_build']}) | {item['minimum_os_version']} |"
            )
        return "\n".join(lines)
    return "\n".join(format_artifact_record(item, "text") for item in record["ipas"])


def cmd_verify_app(args: argparse.Namespace, manifest: dict) -> int:
    record = verify_app_dir(
        Path(args.app),
        manifest,
        version=args.version,
        build=args.build,
        expected_xcode_build=args.expected_xcode_build,
        expected_sdk_build=args.expected_sdk_build,
    )
    print(format_artifact_record(record, args.format))
    return 0


def cmd_verify_ipa(args: argparse.Namespace, manifest: dict) -> int:
    record = verify_ipa_file(
        Path(args.ipa),
        manifest,
        version=args.version,
        build=args.build,
        expected_xcode_build=args.expected_xcode_build,
        expected_sdk_build=args.expected_sdk_build,
    )
    print(format_artifact_record(record, args.format))
    return 0


def cmd_verify_release(args: argparse.Namespace, manifest: dict) -> int:
    with tempfile.TemporaryDirectory(prefix="poki-release-toolchain-") as tmp:
        download_dir = Path(tmp)
        run_tool([
            "gh", "release", "download", args.tag,
            "--repo", args.repo,
            "--pattern", "*.ipa",
            "--dir", str(download_dir),
        ])
        ipas = sorted(download_dir.glob("*.ipa"))
        if not ipas:
            raise VerificationError(f"Release {args.tag} in {args.repo} has no .ipa assets to verify")
        results = [
            verify_ipa_file(
                ipa,
                manifest,
                version=args.version,
                build=args.build,
                expected_xcode_build=args.expected_xcode_build,
                expected_sdk_build=args.expected_sdk_build,
            )
            for ipa in ipas
        ]
    summary = {
        "status": "ok",
        "tag": args.tag,
        "repo": args.repo,
        "policy": manifest.get("policy", ""),
        "ipas": results,
    }
    print(format_release_record(summary, args.format))
    return 0


def add_artifact_args(parser: argparse.ArgumentParser) -> None:
    parser.add_argument("--version", default=None)
    parser.add_argument("--build", default=None)
    parser.add_argument("--expected-xcode-build", default=None)
    parser.add_argument("--expected-sdk-build", default=None)
    parser.add_argument("--manifest", default=str(DEFAULT_MANIFEST))
    parser.add_argument("--format", choices=("text", "json", "markdown"), default="text")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Verify Poki's pinned stable Xcode and official iOS SDK for external releases."
    )
    sub = parser.add_subparsers(dest="command", required=True)

    p_select = sub.add_parser("select-xcode", help="Find and verify the pinned stable Xcode installation")
    p_select.add_argument("--applications-dir", default="/Applications")
    p_select.add_argument("--candidate", action="append", default=[])
    p_select.add_argument("--manifest", default=str(DEFAULT_MANIFEST))
    p_select.add_argument("--format", choices=("text", "json", "env", "github-output", "markdown"), default="text")

    p_env = sub.add_parser("verify-env", help="Verify the currently active Xcode and iOS SDK environment")
    p_env.add_argument("--developer-dir", default=None)
    p_env.add_argument("--manifest", default=str(DEFAULT_MANIFEST))
    p_env.add_argument("--format", choices=("text", "json", "env", "github-output", "markdown"), default="text")

    p_app = sub.add_parser("verify-app", help="Verify an unpacked .app bundle and its embedded extensions")
    p_app.add_argument("app", help="Path to Poki.app")
    add_artifact_args(p_app)

    p_ipa = sub.add_parser("verify-ipa", help="Verify an .ipa archive and its embedded extensions")
    p_ipa.add_argument("ipa", help="Path to Poki*.ipa")
    add_artifact_args(p_ipa)

    p_rel = sub.add_parser("verify-release", help="Read-only download and verification of all IPAs on a GitHub release")
    p_rel.add_argument("tag", help="GitHub release tag (e.g. app-0.5.4-beta.1)")
    p_rel.add_argument("--repo", default=os.environ.get("GH_REPO", "JosssphZhou/poki"))
    add_artifact_args(p_rel)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    try:
        manifest = load_manifest(Path(args.manifest))
        if args.command == "select-xcode":
            return cmd_select_xcode(args, manifest)
        if args.command == "verify-env":
            return cmd_verify_env(args, manifest)
        if args.command == "verify-app":
            return cmd_verify_app(args, manifest)
        if args.command == "verify-ipa":
            return cmd_verify_ipa(args, manifest)
        if args.command == "verify-release":
            return cmd_verify_release(args, manifest)
        raise PolicyError(f"Unknown command: {args.command}")
    except PolicyError as error:
        print(f"error: {error}", file=sys.stderr)
        return 2
    except VerificationError as error:
        print(f"error: {error}", file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
