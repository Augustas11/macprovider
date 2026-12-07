"""Self-tests proving every golden-path guard (ADR-001..004) catches real violations."""

from __future__ import annotations

import json
import shutil
import subprocess
import tempfile
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]


class TestGoldenGuards(unittest.TestCase):
    def test_repo_passes_lint_guards(self) -> None:
        res = subprocess.run(
            ["python3", "scripts/golden/lint_guards.py"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, msg=res.stdout + res.stderr)

    def test_repo_passes_formal_specs_and_broken_configs(self) -> None:
        res = subprocess.run(
            ["python3", "scripts/golden/verify_specs.py"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, msg=res.stdout + res.stderr)

    def test_drift_lock_blocks_code_change_without_spec_update(self) -> None:
        res = subprocess.run(
            [
                "python3",
                "scripts/golden/check_drift_lock.py",
                "--changed-files",
                "phase4-coordinator/internal/payout/eip55.go",
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(res.returncode, 0, msg="drift lock must block modeled code edit without spec update")
        self.assertIn("provider-payouts", res.stderr)
        self.assertIn("Fix (ADR-003):", res.stderr)

    def test_drift_lock_passes_when_spec_updated_together(self) -> None:
        res = subprocess.run(
            [
                "python3",
                "scripts/golden/check_drift_lock.py",
                "--changed-files",
                "phase4-coordinator/internal/payout/eip55.go",
                "golden/specs/provider-payouts.spec.json",
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, msg=res.stdout + res.stderr)

    def test_selective_runner_fast_skips_unrelated_changes(self) -> None:
        res = subprocess.run(
            [
                "python3",
                "scripts/golden/run_affected.py",
                "--dry-run",
                "--changed-files",
                "README.md",
            ],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertEqual(res.returncode, 0, msg=res.stdout + res.stderr)
        self.assertIn("fast skip", res.stdout)

    def test_git_diff_errors_fail_closed(self) -> None:
        for script in ("scripts/golden/check_drift_lock.py", "scripts/golden/run_affected.py"):
            res = subprocess.run(
                ["python3", script, "--base", "deadbeefdeadbeef", "--head", "HEAD"],
                cwd=str(REPO_ROOT),
                capture_output=True,
                text=True,
            )
            self.assertNotEqual(res.returncode, 0, msg=f"{script} must fail closed on invalid git SHA")

    def test_verify_specs_rejects_unknown_path_id(self) -> None:
        res = subprocess.run(
            ["python3", "scripts/golden/verify_specs.py", "--path-id", "does-not-exist"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
        )
        self.assertNotEqual(res.returncode, 0, msg="verify_specs must reject unknown --path-id")

    def test_lint_catches_duplicate_helper_disable_comment_and_skipped_test(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            # Minimal replica of protected files
            for rel in (
                "golden/registry.json",
                "golden/drift-lock.json",
                ".github/workflows/ci.yml",
                "phase4-coordinator/.golangci.yml",
                "Makefile",
                "scripts/golden/verify_specs.py",
                "scripts/golden/check_drift_lock.py",
                "scripts/golden/lint_guards.py",
                "scripts/golden/run_affected.py",
                "docs/adrs/ADR-001-one-canonical-path.md",
                "docs/adrs/ADR-002-one-owner-per-concept.md",
                "docs/adrs/ADR-003-golden-paths-require-proof.md",
                "docs/adrs/ADR-004-unbypassable-guards.md",
            ):
                src = REPO_ROOT / rel
                dst = root / rel
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(src, dst)

            for p in (REPO_ROOT / "golden" / "specs").glob("*.json"):
                dst = root / "golden" / "specs" / p.name
                dst.parent.mkdir(parents=True, exist_ok=True)
                shutil.copy2(p, dst)

            # Create stub owner files and golden test files
            reg = json.loads((root / "golden" / "registry.json").read_text(encoding="utf-8"))
            for path_entry in reg["paths"]:
                for owner in path_entry["owner_files"]:
                    dst = root / owner
                    dst.parent.mkdir(parents=True, exist_ok=True)
                    dst.write_text("package stub\n", encoding="utf-8")

            from scripts.golden import lint_guards

            for tf in lint_guards.collect_golden_test_files(reg):
                dst = root / tf
                dst.parent.mkdir(parents=True, exist_ok=True)
                dst.write_text("package stub\n", encoding="utf-8")

            # Clean replica must pass
            self.assertEqual(lint_guards.check_repo(root), [])

            # 1. Inject banned duplicate helper (ADR-002)
            dup_file = root / "phase4-coordinator/internal/payout/addresses.go"
            dup_file.write_text("package payout\nfunc bearerFromHeader(h string) string { return h }\n", encoding="utf-8")
            findings = lint_guards.check_repo(root)
            self.assertTrue(any("bearerFromHeader" in f and "ADR-002" in f for f in findings), findings)

            # 2. Inject line and block lint-disable comments (ADR-004)
            dup_file.write_text("package payout\n/* " + "no" + "lint:all */\n", encoding="utf-8")
            findings = lint_guards.check_repo(root)
            self.assertTrue(any("nolint-block" in f and "ADR-004" in f and "Fix:" in f for f in findings), findings)
            dup_file.write_text("package payout\n", encoding="utf-8")

            # 3. Inject t.Skip in golden E2E test (ADR-004)
            e2e = root / "test/integration/golden_paths_e2e_test.go"
            e2e.write_text("package integration\nfunc TestX(t *testing.T) { t." + "Skip(\"nope\") }\n", encoding="utf-8")
            findings = lint_guards.check_repo(root)
            self.assertTrue(any("go-t-skip" in f and "ADR-004" in f for f in findings), findings)


if __name__ == "__main__":
    unittest.main()
