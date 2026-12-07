#!/usr/bin/env python3
"""Build-free allowlist for Malibu.app's reviewed SwiftPM packages."""
import json
import pathlib
import re
import subprocess
import sys

ALLOWED_PACKAGES = {
    "SwiftTerm": {
        "identity": "swiftterm",
        "url": "https://github.com/migueldeicaza/SwiftTerm",
        "version": "1.2.5",
        "revision": "e2b431dbf73f775fb4807a33e4572ffd3dc6933a",
    },
    "Sparkle": {
        "identity": "sparkle",
        "url": "https://github.com/sparkle-project/Sparkle",
        "version": "2.6.4",
        "revision": "0ef1ee0220239b3776f433314515fd849025673f",
    },
}


def verify(app, resolved=None):
    project = (app / "project.yml").read_text(encoding="utf-8")
    blocks = re.findall(r"^packages:[^\n]*\n((?:[ \t]+[^\n]*\n|\n)*)", project, re.M)
    expected_block = "\n".join(
        f"  {name}:\n    url: {spec['url']}\n    exactVersion: {spec['version']}"
        for name, spec in ALLOWED_PACKAGES.items()
    )
    if len(blocks) != 1 or blocks[0].strip("\n") != expected_block:
        raise ValueError("Malibu permits only the reviewed exact SwiftTerm and Sparkle packages")
    if "plugin" in project:
        raise ValueError("Malibu may not add SwiftPM build plugins")
    linked = re.findall(r"^\s*- package: (.+)$", project, re.M)
    if linked != list(ALLOWED_PACKAGES):
        raise ValueError("Malibu must link only SwiftTerm and Sparkle")
    lock = json.loads((resolved or app / "Package.resolved").read_text(encoding="utf-8"))
    expected_pins = sorted(
        (
            {
                "identity": spec["identity"],
                "kind": "remoteSourceControl",
                "location": spec["url"],
                "state": {"revision": spec["revision"], "version": spec["version"]},
            }
            for spec in ALLOWED_PACKAGES.values()
        ),
        key=lambda pin: pin["identity"],
    )
    pins = lock.get("pins")
    if lock.get("version") not in (2, 3) or not isinstance(pins, list):
        raise ValueError("Malibu Package.resolved must use format v2 or v3")
    if sorted(pins, key=lambda pin: pin.get("identity", "")) != expected_pins:
        raise ValueError("Malibu resolution must contain only reviewed SwiftTerm and Sparkle pins")


if __name__ == "__main__":
    try:
        app = pathlib.Path(sys.argv[1])
        verify(app)
        if len(sys.argv) > 2:
            verify(app, pathlib.Path(sys.argv[2]))
        if len(sys.argv) > 3:
            checkouts = pathlib.Path(sys.argv[3]) / "checkouts"
            by_name = {entry.name.lower(): entry for entry in checkouts.iterdir()}
            expected_by_id = {spec["identity"]: spec for spec in ALLOWED_PACKAGES.values()}
            if set(by_name) != set(expected_by_id):
                raise ValueError("Malibu may not resolve unreviewed or transitive packages")
            for identity, spec in expected_by_id.items():
                package = by_name[identity]
                revision = subprocess.check_output(
                    ["git", "-C", str(package), "rev-parse", "HEAD"], text=True
                ).strip()
                if revision != spec["revision"]:
                    raise ValueError(f"resolved {identity} checkout differs from reviewed revision")
                if subprocess.check_output(
                    ["git", "-C", str(package), "status", "--porcelain"], text=True
                ).strip():
                    raise ValueError(f"resolved {identity} checkout has unreviewed modifications")
                if re.search(r"\bplugins?\b", (package / "Package.swift").read_text(encoding="utf-8")):
                    raise ValueError(f"{identity} may not execute package plugins")
    except (ValueError, OSError, subprocess.CalledProcessError) as error:
        raise SystemExit(str(error))
