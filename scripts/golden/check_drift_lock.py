#!/usr/bin/env python3
"""Drift lock between golden-path formal specs and the code they model (ADR-003).

Modes:
  1. --update    : regenerates golden/drift-lock.json from golden/registry.json
                   and current SHA-256 digests of golden/specs/*.{spec,broken}.json.
  2. --sync-only : verifies golden/drift-lock.json matches registry and SHA-256s
                   without requiring a git base..head diff (used on new-branch push).
  3. Default     : verifies lock sync AND checks git diff (--base/--head or
                   origin/main...HEAD): if any modeled owner file changed, its
                   formal spec MUST also be updated in the same diff.
                   Fails CLOSED on any git diff error.
"""

from __future__ import annotations

import argparse
import fnmatch
import hashlib
import json
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
REGISTRY_PATH = REPO_ROOT / "golden" / "registry.json"
LOCK_PATH = REPO_ROOT / "golden" / "drift-lock.json"


def sha256_file(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def build_lock_data() -> dict:
    registry = json.loads(REGISTRY_PATH.read_text(encoding="utf-8"))
    entries = {}
    for p in registry["paths"]:
        spec_rel = p["formal_spec"]
        broken_rel = p["broken_config"]
        spec_abs = REPO_ROOT / spec_rel
        broken_abs = REPO_ROOT / broken_rel
        if not spec_abs.exists():
            raise FileNotFoundError(f"missing formal spec {spec_rel}")
        if not broken_abs.exists():
            raise FileNotFoundError(f"missing broken config {broken_rel}")
        entries[p["id"]] = {
            "spec_file": spec_rel,
            "spec_sha256": sha256_file(spec_abs),
            "broken_config": broken_rel,
            "broken_sha256": sha256_file(broken_abs),
            "modeled_files": list(p["owner_files"]),
        }
    return {
        "version": "1.0.0",
        "paths": entries,
    }


def matches_any(rel_path: str, patterns: list[str]) -> bool:
    for pat in patterns:
        if pat.endswith("/**"):
            prefix = pat[:-3]
            if rel_path == prefix or rel_path.startswith(prefix + "/"):
                return True
        elif fnmatch.fnmatch(rel_path, pat):
            return True
    return False


def validate_git_ref(name: str, ref: str) -> None:
    if not ref or ref.startswith("-"):
        raise ValueError(f"invalid git ref for {name}: {ref!r}")


def git_changed_files(base: str | None, head: str | None) -> list[str]:
    if base and head:
        validate_git_ref("--base", base)
        validate_git_ref("--head", head)
        diff_range = f"{base}...{head}"
        cmd = ["git", "-C", str(REPO_ROOT), "diff", "--name-only", "--no-renames", diff_range, "--"]
    else:
        cmd = ["git", "-C", str(REPO_ROOT), "diff", "--name-only", "--no-renames", "origin/main...HEAD", "--"]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"git diff failed (rc={res.returncode}): {res.stderr.strip()}")
    files = [ln.strip() for ln in res.stdout.splitlines() if ln.strip()]
    # Include uncommitted local changes and untracked files when checking locally
    if not base and not head:
        for extra_cmd in (
            ["git", "-C", str(REPO_ROOT), "diff", "--name-only", "--no-renames", "--"],
            ["git", "-C", str(REPO_ROOT), "diff", "--cached", "--name-only", "--no-renames", "--"],
            ["git", "-C", str(REPO_ROOT), "ls-files", "--others", "--exclude-standard"],
        ):
            wt = subprocess.run(extra_cmd, capture_output=True, text=True)
            if wt.returncode != 0:
                raise RuntimeError(f"git status check failed (rc={wt.returncode}): {wt.stderr.strip()}")
            for ln in wt.stdout.splitlines():
                if ln.strip() and ln.strip() not in files:
                    files.append(ln.strip())
    return files


def main() -> int:
    parser = argparse.ArgumentParser(description="Check or update golden-path drift lock.")
    parser.add_argument("--update", action="store_true", help="Regenerate golden/drift-lock.json.")
    parser.add_argument("--sync-only", action="store_true", help="Only verify lock file hash sync.")
    parser.add_argument("--base", help="Base git SHA for diff check.")
    parser.add_argument("--head", help="Head git SHA for diff check.")
    parser.add_argument(
        "--changed-files",
        nargs="*",
        help="Explicit list of changed repo-relative files (used in tests).",
    )
    args = parser.parse_args()

    expected = build_lock_data()

    if args.update:
        LOCK_PATH.write_text(json.dumps(expected, indent=2) + "\n", encoding="utf-8")
        print(f"UPDATED {LOCK_PATH.relative_to(REPO_ROOT)} ({len(expected['paths'])} golden paths)")
        return 0

    if not LOCK_PATH.exists():
        print(
            "FAIL drift-lock: golden/drift-lock.json is missing.\n"
            "Fix (ADR-003): run `python3 scripts/golden/check_drift_lock.py --update`.",
            file=sys.stderr,
        )
        return 1

    actual = json.loads(LOCK_PATH.read_text(encoding="utf-8"))
    if actual != expected:
        print(
            "FAIL drift-lock: golden/drift-lock.json is out of sync with golden/registry.json "
            "or golden/specs/*.{spec,broken}.json.\n"
            "Fix (ADR-003): run `python3 scripts/golden/check_drift_lock.py --update` after "
            "verifying all specs with `python3 scripts/golden/verify_specs.py`.",
            file=sys.stderr,
        )
        return 1

    if args.sync_only:
        print(f"PASS drift-lock: {len(expected['paths'])} specs synced (sync-only mode).")
        return 0

    try:
        changed = args.changed_files if args.changed_files is not None else git_changed_files(args.base, args.head)
    except (ValueError, RuntimeError) as exc:
        print(
            f"FAIL drift-lock: could not determine changed files ({exc}).\n"
            f"Fix (ADR-004): ensure git history is fetched (`git fetch origin`) or pass valid --base/--head SHAs.",
            file=sys.stderr,
        )
        return 1

    changed_set = set(changed)
    violations: list[str] = []

    for pid, meta in expected["paths"].items():
        touched_code = [f for f in changed if matches_any(f, meta["modeled_files"])]
        if not touched_code:
            continue
        spec_file = meta["spec_file"]
        if spec_file not in changed_set:
            violations.append(
                f"  - [{pid}] modeled code changed ({', '.join(touched_code)}) "
                f"without updating formal spec {spec_file}.\n"
                f"    Fix (ADR-003): review and update {spec_file}, run "
                f"`python3 scripts/golden/verify_specs.py --path-id {pid}`, then run "
                f"`python3 scripts/golden/check_drift_lock.py --update`."
            )

    if violations:
        print("FAIL drift-lock: golden-path code changed without formal spec update:", file=sys.stderr)
        for v in violations:
            print(v, file=sys.stderr)
        return 1

    print(f"PASS drift-lock: {len(expected['paths'])} specs synced; {len(changed)} changed file(s) checked.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
