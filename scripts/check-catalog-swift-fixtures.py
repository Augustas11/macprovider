#!/usr/bin/env python3
"""Fail when a signed catalog row lacks the Swift test fixtures it needs.

The Swift test testGeneratedContextAndSlotsFitMemoryForEverySignedCandidateRow
(phase3-binary/Tests/macprovider-cliTests/AutotuneRecommendTests.swift)
requires every row of autotune-candidates.json to have an entry in
`signedCandidateConfigGeometry` and a primary-artifact `size_bytes` in
autotune-artifacts-source.json, and no extra entries. A catalog-only PR skips
the macOS Swift jobs, so this stdlib check runs the same key comparison in the
catalog2 shard and stops such a PR from breaking main.
"""

from __future__ import annotations

import argparse
import json
import pathlib
import re
import sys

ROOT = pathlib.Path(__file__).resolve().parent.parent
SWIFT_TEST = pathlib.Path("phase3-binary/Tests/macprovider-cliTests/AutotuneRecommendTests.swift")
CANDIDATES = pathlib.Path("phase3-binary/catalog/autotune/autotune-candidates.json")
ARTIFACTS_SOURCE = pathlib.Path("phase3-binary/catalog/autotune/autotune-artifacts-source.json")

GEOMETRY_START = re.compile(r"^(\s*)static let signedCandidateConfigGeometry\b.*= \[\s*$")
GEOMETRY_KEY = re.compile(r'^\s*"([^"]+)":\s*\(\s*$')
BLOCK_COMMENT = re.compile(r"/\*.*?\*/", re.DOTALL)


def geometry_keys(swift_text: str) -> list[str]:
    """Keys of the `signedCandidateConfigGeometry` dictionary literal, in order
    and with repeats, after dropping /* */ block comments (line numbers kept)."""
    swift_text = BLOCK_COMMENT.sub(lambda m: "\n" * m.group(0).count("\n"), swift_text)
    lines = swift_text.splitlines()
    for index, line in enumerate(lines):
        start = GEOMETRY_START.match(line)
        if start is None:
            continue
        indent = start.group(1)
        keys: list[str] = []
        for body in lines[index + 1:]:
            if body == f"{indent}]":
                return keys
            key = GEOMETRY_KEY.match(body)
            if key is not None:
                keys.append(key.group(1))
        raise ValueError("signedCandidateConfigGeometry has no closing bracket")
    raise ValueError("signedCandidateConfigGeometry not found in the Swift test source")


def artifact_size_keys(artifacts_obj: dict) -> tuple[set[str], list[str]]:
    """Keys whose primary artifact (mlx* first, then by name, as the Swift
    fixture picks it) carries an integer size_bytes, and the keys that do not."""
    sized: set[str] = set()
    errors: list[str] = []
    for key, model in sorted((artifacts_obj.get("models") or {}).items()):
        artifacts = (model or {}).get("artifacts") if isinstance(model, dict) else None
        if not isinstance(artifacts, dict) or not artifacts:
            errors.append(f"{key}: no artifacts in {ARTIFACTS_SOURCE}")
            continue
        name = sorted(artifacts, key=lambda n: (not n.startswith("mlx"), n))[0]
        size = (artifacts[name] or {}).get("size_bytes") if isinstance(artifacts[name], dict) else None
        if not isinstance(size, int) or isinstance(size, bool):
            errors.append(f"{key}: primary artifact {name!r} has no integer size_bytes in {ARTIFACTS_SOURCE}")
            continue
        sized.add(key)
    return sized, errors


def check(root: pathlib.Path) -> list[str]:
    rows = set(json.loads((root / CANDIDATES).read_text())["rows"])
    geometry_list = geometry_keys((root / SWIFT_TEST).read_text())
    geometry = set(geometry_list)
    artifacts_obj = json.loads((root / ARTIFACTS_SOURCE).read_text())
    sized, errors = artifact_size_keys(artifacts_obj)
    for key in sorted({k for k in geometry_list if geometry_list.count(k) > 1}):
        errors.append(f"{key}: signedCandidateConfigGeometry lists it {geometry_list.count(key)} times in {SWIFT_TEST} "
                      "(a duplicate dictionary key traps at run time)")
    for key in sorted(rows - geometry):
        errors.append(f"{key}: catalog row has no signedCandidateConfigGeometry entry in {SWIFT_TEST}")
    for key in sorted(geometry - rows):
        errors.append(f"{key}: signedCandidateConfigGeometry entry in {SWIFT_TEST} has no catalog row")
    models = set(artifacts_obj.get("models") or {})
    for key in sorted(rows - models):
        errors.append(f"{key}: catalog row has no model in {ARTIFACTS_SOURCE}")
    for key in sorted(sized - rows):
        errors.append(f"{key}: {ARTIFACTS_SOURCE} model has no catalog row")
    return errors


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--root", type=pathlib.Path, default=ROOT)
    args = parser.parse_args(argv)
    errors = check(args.root)
    if errors:
        print("catalog Swift fixtures: the Swift test "
              "testGeneratedContextAndSlotsFitMemoryForEverySignedCandidateRow would fail:", file=sys.stderr)
        for error in errors:
            print(f"  - {error}", file=sys.stderr)
        print("Add the row's config geometry to signedCandidateConfigGeometry and its primary "
              "artifact size_bytes, or remove the stale entry.", file=sys.stderr)
        return 1
    print(f"catalog Swift fixtures: ok ({len(json.loads((args.root / CANDIDATES).read_text())['rows'])} signed rows)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
