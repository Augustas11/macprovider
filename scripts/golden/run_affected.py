#!/usr/bin/env python3
"""Path-mapped selective test runner for golden user paths (ADR-003).

Maps changed files -> affected golden paths from golden/registry.json:
  - Changed file matches core_files or protected_guard_files -> runs ALL 7 paths.
  - Changed file matches one or more golden paths' owner_files, formal_spec,
    broken_config, or test_files -> runs ONLY those touched paths.
  - No golden path or core files changed -> skips heavy Go/E2E runs and exits 0.
  - Any git diff error FAILS CLOSED (exit 1) so proofs cannot be silently skipped.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import subprocess
import sys
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
REGISTRY_PATH = REPO_ROOT / "golden" / "registry.json"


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


def resolve_affected(registry: dict, changed: list[str], force_all: bool) -> tuple[str, list[dict]]:
    if force_all:
        return "all (forced)", registry["paths"]

    full_patterns = list(registry.get("core_files", [])) + list(registry.get("protected_guard_files", []))
    for f in changed:
        if matches_any(f, full_patterns):
            return f"all (core/guard file changed: {f})", registry["paths"]

    affected = []
    for p in registry["paths"]:
        patterns = (
            list(p["owner_files"])
            + [p["formal_spec"], p["broken_config"]]
            + list(p.get("test_files", []))
        )
        if any(matches_any(f, patterns) for f in changed):
            affected.append(p)

    if not affected:
        return "none (fast skip — no golden or core files touched)", []
    return "selective (" + ", ".join(p["id"] for p in affected) + ")", affected


def run_cmd(cmd: list[str], cwd: Path) -> int:
    print(f"  $ (cd {cwd.relative_to(REPO_ROOT) if cwd != REPO_ROOT else '.'} && {' '.join(cmd)})")
    res = subprocess.run(cmd, cwd=str(cwd))
    return res.returncode


def main() -> int:
    parser = argparse.ArgumentParser(description="Run golden-path proofs for changed files.")
    parser.add_argument("--base", help="Base git SHA.")
    parser.add_argument("--head", help="Head git SHA.")
    parser.add_argument("--all", action="store_true", help="Force running all golden paths.")
    parser.add_argument("--dry-run", action="store_true", help="Print selected paths without running Go tests.")
    parser.add_argument("--changed-files", nargs="*", help="Explicit list of changed files.")
    args = parser.parse_args()

    registry = json.loads(REGISTRY_PATH.read_text(encoding="utf-8"))
    if args.all:
        changed: list[str] = []
    elif args.changed_files is not None:
        changed = args.changed_files
    else:
        try:
            changed = git_changed_files(args.base, args.head)
        except (ValueError, RuntimeError) as exc:
            print(
                f"FAIL golden-affected: could not determine changed files ({exc}).\n"
                f"Fix (ADR-004): ensure git history is fetched (`git fetch origin`) or run `make golden-check`.",
                file=sys.stderr,
            )
            return 1

    mode, affected = resolve_affected(registry, changed, args.all)

    print(f"golden-affected: {mode}")
    if args.dry_run or not affected:
        return 0

    # 1. Formal specs + broken configs for affected paths
    spec_cmd = ["python3", "scripts/golden/verify_specs.py"]
    for p in affected:
        spec_cmd.extend(["--path-id", p["id"]])
    if run_cmd(spec_cmd, REPO_ROOT) != 0:
        return 1

    # 2. DB-trace conformance tests + Fuzz seed checks + Seeded-DB E2E tests
    for p in affected:
        pid = p["id"]
        print(f"=== Golden Path [{pid}]: {p['name']} ===")

        db_trace = p.get("db_trace_test")
        if db_trace:
            rc = run_cmd(
                ["go", "test", "-count=1", db_trace["pkg"], "-run", db_trace["run"]],
                REPO_ROOT / db_trace["dir"],
            )
            if rc != 0:
                print(f"FAIL [{pid}] DB trace test failed. Fix (ADR-003): align DB writes with {p['formal_spec']}.", file=sys.stderr)
                return rc

        for fz in p.get("fuzz_tests", []):
            rc = run_cmd(
                ["go", "test", "-count=1", fz["pkg"], "-run", fz["run"]],
                REPO_ROOT / fz["dir"],
            )
            if rc != 0:
                print(f"FAIL [{pid}] fuzz seed test failed. Fix (ADR-003): fix boundary validation in {pid}.", file=sys.stderr)
                return rc

        e2e = p.get("e2e_test")
        if e2e:
            rc = run_cmd(
                ["go", "test", "-count=1", e2e["pkg"], "-run", e2e["run"]],
                REPO_ROOT / e2e["dir"],
            )
            if rc != 0:
                print(f"FAIL [{pid}] seeded-DB E2E test failed. Fix (ADR-003): repair golden path {pid}.", file=sys.stderr)
                return rc

    print(f"PASS golden-affected: {len(affected)} golden path(s) verified.")
    return 0


if __name__ == "__main__":
    sys.exit(main())
