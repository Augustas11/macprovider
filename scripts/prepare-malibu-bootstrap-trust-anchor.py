#!/usr/bin/env python3
"""Prepare or verify Malibu's Sparkle trust-continuity anchor."""

from __future__ import annotations

import argparse
import base64
import binascii
import os
import pathlib
import plistlib
import re
import stat
import tempfile


EXPECTED_PUBLIC_KEY = "JkTDWnRJfOI3YIlpfJKvasWkxb0O1j/7ObGYiIA7big="
EXPECTED_FEED_URL = "https://download.malibu.tech/appcast.xml"
TAG_PATTERN = re.compile(r"^(?:app-)?v[0-9]+\.[0-9]+\.[0-9]+$")
SPARKLE_ALLOWED_KEYS = ["SUEnableAutomaticChecks", "SUFeedURL", "SUPublicEDKey"]

# Legacy CLI-owned releases (`vX.Y.Z` without Sparkle.framework) only inject
# SUPublicEDKey for the one-time v1.8.39 bridge. Standalone `app-vX.Y.Z`
# releases (and Sparkle-enabled bundles passed --allow-sparkle) embed Sparkle
# 2.6.4 and verify its Info.plist feed URL, public key, and framework directly.
BRIDGE_TAG = "v1.8.39"
BRIDGE_VERSION = "1.8.39"


def fail(message: str) -> "NoReturn":
    raise SystemExit(f"malibu bootstrap trust anchor: {message}")


def require_regular_file(path: pathlib.Path, label: str) -> os.stat_result:
    try:
        metadata = path.lstat()
    except FileNotFoundError:
        fail(f"{label} is missing: {path}")
    if stat.S_ISLNK(metadata.st_mode) or not stat.S_ISREG(metadata.st_mode):
        fail(f"{label} must be a regular non-symlink file: {path}")
    return metadata


def require_directory(path: pathlib.Path, label: str) -> None:
    try:
        metadata = path.lstat()
    except FileNotFoundError:
        fail(f"{label} is missing: {path}")
    if stat.S_ISLNK(metadata.st_mode) or not stat.S_ISDIR(metadata.st_mode):
        fail(f"{label} must be a non-symlink directory: {path}")


def require_app(path: pathlib.Path, *, allow_sparkle: bool = False) -> pathlib.Path:
    try:
        metadata = path.lstat()
    except FileNotFoundError:
        fail(f"Malibu.app is missing: {path}")
    if stat.S_ISLNK(metadata.st_mode) or not stat.S_ISDIR(metadata.st_mode):
        fail(f"Malibu.app must be a non-symlink directory: {path}")

    contents = path / "Contents"
    require_directory(contents, "Malibu.app Contents")
    require_directory(contents / "MacOS", "Malibu.app Contents/MacOS")
    require_directory(contents / "Resources", "Malibu.app Contents/Resources")

    sparkle_paths: list[str] = []
    symlink_paths: list[str] = []
    for root, directories, files in os.walk(contents, followlinks=False):
        for name in directories + files:
            candidate = pathlib.Path(root, name)
            relative = str(candidate.relative_to(path))
            if candidate.is_symlink():
                # Sparkle.framework uses macOS versioned framework layout symlinks
                # (Versions/Current -> B, Sparkle -> Versions/Current/Sparkle, etc.).
                # Only internal framework symlinks resolving inside Sparkle.framework
                # are allowed when allow_sparkle=True.
                if allow_sparkle and relative.startswith("Contents/Frameworks/Sparkle.framework/"):
                    target_resolved = candidate.resolve()
                    sparkle_root = (contents / "Frameworks" / "Sparkle.framework").resolve()
                    try:
                        target_resolved.relative_to(sparkle_root)
                    except ValueError:
                        symlink_paths.append(relative)
                else:
                    symlink_paths.append(relative)
            if "sparkle" in name.casefold():
                sparkle_paths.append(relative)
    if symlink_paths:
        fail("Malibu.app contains symlink paths: " + ", ".join(sorted(symlink_paths)))
    if allow_sparkle:
        sparkle_framework = contents / "Frameworks" / "Sparkle.framework"
        require_directory(sparkle_framework, "Malibu.app Sparkle.framework")
    elif sparkle_paths:
        fail("Malibu.app contains Sparkle runtime paths: " + ", ".join(sorted(sparkle_paths)))

    return contents


def load_frozen_key(path: pathlib.Path) -> str:
    require_regular_file(path, "frozen Sparkle public key")
    try:
        text = path.read_text(encoding="ascii")
    except (OSError, UnicodeError) as exc:
        fail(f"cannot read frozen Sparkle public key: {exc}")

    values = [
        line.strip()
        for line in text.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]
    if len(values) != 1:
        fail("frozen Sparkle public key must contain exactly one non-comment value")
    value = values[0]
    try:
        decoded = base64.b64decode(value, validate=True)
    except (binascii.Error, ValueError) as exc:
        fail(f"frozen Sparkle public key is not canonical base64: {exc}")
    if len(decoded) != 32 or base64.b64encode(decoded).decode("ascii") != value:
        fail("frozen Sparkle public key must be canonical base64 for exactly 32 bytes")
    if value != EXPECTED_PUBLIC_KEY:
        fail("frozen Sparkle public key differs from the Malibu v1.8.32 trust anchor")
    return value


def load_plist(path: pathlib.Path) -> tuple[dict[str, object], plistlib.PlistFormat, int]:
    metadata = require_regular_file(path, "Malibu Info.plist")
    try:
        raw = path.read_bytes()
        document = plistlib.loads(raw)
    except (OSError, plistlib.InvalidFileException, ValueError) as exc:
        fail(f"cannot parse Malibu Info.plist: {exc}")
    if not isinstance(document, dict):
        fail("Malibu Info.plist root must be a dictionary")
    plist_format = plistlib.FMT_BINARY if raw.startswith(b"bplist00") else plistlib.FMT_XML
    return document, plist_format, stat.S_IMODE(metadata.st_mode)


def expected_build_number(version: str, *, sparkle_app_track: bool = False) -> str:
    major, minor, patch = (int(part) for part in version.split("."))
    if sparkle_app_track:
        if minor >= 1000 or patch >= 1000:
            fail(f"app-v{version} requires minor and patch < 1000")
        build = major * 1_000_000 + minor * 1_000 + patch
        if build <= 0:
            fail(f"app-v{version} must produce a positive build number")
        return str(build)
    return str(patch)


def validate_identity(
    document: dict[str, object],
    expected_tag: str | None,
    *,
    allow_sparkle: bool = False,
) -> tuple[str, str]:
    identifier = document.get("CFBundleIdentifier")
    executable = document.get("CFBundleExecutable")
    version = document.get("CFBundleShortVersionString")
    build = document.get("CFBundleVersion")
    if identifier != "tech.malibu.app" or executable != "Malibu":
        fail("bundle identity is not the reviewed Malibu application")
    if not isinstance(version, str) or not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        fail("CFBundleShortVersionString is not a semantic version")
    if not isinstance(build, str) or not re.fullmatch(r"[1-9][0-9]*", build):
        fail("CFBundleVersion is not a positive decimal build")
    if expected_tag is not None:
        if expected_tag.startswith("app-v"):
            if expected_tag != f"app-v{version}":
                fail(f"bundle version {version} does not match release tag {expected_tag}")
            expected_build = expected_build_number(version, sparkle_app_track=True)
        else:
            if expected_tag != f"v{version}":
                fail(f"bundle version {version} does not match release tag {expected_tag}")
            expected_build = expected_build_number(version, sparkle_app_track=False)
        if build != expected_build:
            fail(
                f"release {version} requires bundle version/build "
                f"{version}/{expected_build}, got {version}/{build}"
            )
    else:
        valid_builds = {expected_build_number(version, sparkle_app_track=False)}
        if allow_sparkle:
            major, minor, patch = (int(part) for part in version.split("."))
            if minor < 1000 and patch < 1000:
                valid_builds.add(expected_build_number(version, sparkle_app_track=True))
        if build not in valid_builds:
            expected_build = sorted(valid_builds)[-1]
            fail(
                f"release {version} requires bundle version/build "
                f"{version}/{expected_build}, got {version}/{build}"
            )
    return version, build


def legacy_update_keys(document: dict[str, object]) -> list[str]:
    return sorted(key for key in document if isinstance(key, str) and key.startswith("SU"))


def atomic_write_plist(
    path: pathlib.Path,
    document: dict[str, object],
    plist_format: plistlib.PlistFormat,
    mode: int,
) -> None:
    descriptor, temporary_name = tempfile.mkstemp(prefix=".Info.plist.", dir=path.parent)
    temporary_path = pathlib.Path(temporary_name)
    try:
        os.fchmod(descriptor, mode)
        with os.fdopen(descriptor, "wb") as output:
            plistlib.dump(document, output, fmt=plist_format, sort_keys=False)
            output.flush()
            os.fsync(output.fileno())
        os.replace(temporary_path, path)
    except BaseException:
        try:
            os.close(descriptor)
        except OSError:
            pass
        temporary_path.unlink(missing_ok=True)
        raise


def preflight(
    tag: str,
    app: pathlib.Path,
    key_path: pathlib.Path,
    *,
    allow_sparkle: bool = False,
) -> tuple[
    pathlib.Path,
    str,
    dict[str, object],
    plistlib.PlistFormat,
    int,
    str,
    str,
]:
    if TAG_PATTERN.fullmatch(tag) is None:
        fail("release tag must be app-vX.Y.Z or vX.Y.Z")
    sparkle_mode = allow_sparkle or tag.startswith("app-v")
    contents = require_app(app, allow_sparkle=sparkle_mode)
    key = load_frozen_key(key_path)
    info = contents / "Info.plist"
    document, plist_format, mode = load_plist(info)
    version, build = validate_identity(document, tag, allow_sparkle=sparkle_mode)
    found = legacy_update_keys(document)
    if sparkle_mode:
        validate_sparkle_plist(document, found, key)
        print(f"preflighted Sparkle-enabled Malibu {version}/{build} for {tag}")
    else:
        if found:
            fail("source Malibu app unexpectedly contains legacy update keys: " + ", ".join(found))
        print(
            f"preflighted Malibu {version}/{build} for {tag} without legacy "
            "app-update authority"
        )
    return contents, key, document, plist_format, mode, version, build


def validate_sparkle_plist(
    document: dict[str, object], found: list[str], key: str
) -> None:
    if found != SPARKLE_ALLOWED_KEYS:
        fail(
            "Sparkle Malibu.app must contain exact SU* keys "
            f"{SPARKLE_ALLOWED_KEYS}, got {found}"
        )
    if document.get("SUEnableAutomaticChecks") is not True:
        fail("Sparkle Malibu.app must set SUEnableAutomaticChecks = true")
    if document.get("SUFeedURL") != EXPECTED_FEED_URL:
        fail(f"Sparkle Malibu.app must set SUFeedURL = {EXPECTED_FEED_URL}")
    if document.get("SUPublicEDKey") != key:
        fail("Sparkle Malibu.app SUPublicEDKey differs from the expected Ed25519 key")


def prepare(
    tag: str,
    app: pathlib.Path,
    key_path: pathlib.Path,
    *,
    allow_sparkle: bool = False,
) -> None:
    sparkle_mode = allow_sparkle or tag.startswith("app-v")
    contents, key, document, plist_format, mode, _, _ = preflight(
        tag,
        app,
        key_path,
        allow_sparkle=sparkle_mode,
    )

    if sparkle_mode:
        verify(app, key_path, allow_sparkle=True, expected_tag=tag)
        print(f"verified standalone Sparkle posture for {tag}")
        return

    if tag != BRIDGE_TAG:
        # Builds after the one-time v1.8.39 bridge ship key-free. Preflight has
        # already proven the source app carries no legacy update keys; reverify
        # that key-free posture and leave the bundle untouched.
        verify(app, key_path)
        print(f"kept {tag} free of the frozen Malibu Sparkle trust anchor")
        return

    document["SUPublicEDKey"] = key
    atomic_write_plist(contents / "Info.plist", document, plist_format, mode)
    verify(app, key_path)
    print(f"injected frozen Malibu Sparkle trust anchor into {tag}")


def verify(
    app: pathlib.Path,
    key_path: pathlib.Path,
    *,
    allow_sparkle: bool = False,
    expected_tag: str | None = None,
) -> None:
    sparkle_mode = allow_sparkle or (expected_tag is not None and expected_tag.startswith("app-v"))
    contents = require_app(app, allow_sparkle=sparkle_mode)
    key = load_frozen_key(key_path)
    document, _, _ = load_plist(contents / "Info.plist")
    version, _ = validate_identity(document, expected_tag, allow_sparkle=sparkle_mode)
    found = legacy_update_keys(document)

    if sparkle_mode:
        validate_sparkle_plist(document, found, key)
        print(f"verified Sparkle Malibu {version} trust posture")
        return

    if version == BRIDGE_VERSION:
        if found != ["SUPublicEDKey"] or document.get("SUPublicEDKey") != key:
            fail(
                f"Malibu {version} must contain only the exact frozen "
                "SUPublicEDKey trust anchor"
            )
        print(f"verified Malibu {version} Sparkle trust anchor")
        return

    if found:
        fail(
            f"Malibu {version} must ship free of Sparkle update keys; the frozen "
            "trust anchor is confined to the one-time v1.8.39 bridge"
        )
    print(f"verified Malibu {version} ships free of the frozen Sparkle trust anchor")


def parse_args() -> argparse.Namespace:
    parser = argparse.ArgumentParser()
    subparsers = parser.add_subparsers(dest="command", required=True)

    prepare_parser = subparsers.add_parser("prepare")
    prepare_parser.add_argument("tag")
    prepare_parser.add_argument("app", type=pathlib.Path)
    prepare_parser.add_argument("public_key", type=pathlib.Path)
    prepare_parser.add_argument("--allow-sparkle", action="store_true")

    preflight_parser = subparsers.add_parser("preflight")
    preflight_parser.add_argument("tag")
    preflight_parser.add_argument("app", type=pathlib.Path)
    preflight_parser.add_argument("public_key", type=pathlib.Path)
    preflight_parser.add_argument("--allow-sparkle", action="store_true")

    verify_parser = subparsers.add_parser("verify")
    verify_parser.add_argument("app", type=pathlib.Path)
    verify_parser.add_argument("public_key", type=pathlib.Path)
    verify_parser.add_argument("--allow-sparkle", action="store_true")
    verify_parser.add_argument("--expected-tag")
    return parser.parse_args()


def main() -> None:
    arguments = parse_args()
    if arguments.command == "prepare":
        prepare(
            arguments.tag,
            arguments.app,
            arguments.public_key,
            allow_sparkle=arguments.allow_sparkle,
        )
    elif arguments.command == "preflight":
        preflight(
            arguments.tag,
            arguments.app,
            arguments.public_key,
            allow_sparkle=arguments.allow_sparkle,
        )
    else:
        verify(
            arguments.app,
            arguments.public_key,
            allow_sparkle=arguments.allow_sparkle,
            expected_tag=arguments.expected_tag,
        )


if __name__ == "__main__":
    main()
