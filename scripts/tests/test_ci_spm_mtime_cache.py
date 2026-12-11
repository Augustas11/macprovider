import importlib.util
import os
import subprocess
import tempfile
import unittest
from pathlib import Path


PATH = Path(__file__).resolve().parents[1] / "ci-spm-mtime-cache.py"
SPEC = importlib.util.spec_from_file_location("ci_spm_mtime_cache", PATH)
M = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(M)


def git(repo: Path, *args: str) -> None:
    subprocess.run(
        ["git", "-C", str(repo), *args],
        check=True,
        capture_output=True,
    )


class CiSpmMtimeCacheTests(unittest.TestCase):
    def _init_repo(self, repo: Path) -> Path:
        git(repo, "init", "-q")
        git(repo, "config", "user.email", "t@example.com")
        git(repo, "config", "user.name", "t")
        git(repo, "config", "commit.gpgsign", "false")
        pkg = repo / "phase3-binary"
        (pkg / "Sources").mkdir(parents=True)
        (pkg / "Sources" / "A.swift").write_text("let a = 1\n", encoding="utf-8")
        (pkg / "Sources" / "B.swift").write_text("let b = 1\n", encoding="utf-8")
        git(repo, "add", "-A")
        git(repo, "commit", "-q", "-m", "base")
        return pkg

    def test_restores_unchanged_and_preserves_modified_and_new_mtimes(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            pkg = self._init_repo(repo)
            manifest = pkg / ".build" / ".ci-source-mtimes.json"

            old_ns = 1_700_000_000_000_000_000
            for f in (pkg / "Sources" / "A.swift", pkg / "Sources" / "B.swift"):
                os.utime(f, ns=(old_ns, old_ns))

            self.assertEqual(M.record(pkg, manifest), 0)

            # Simulate a fresh checkout with newer mtimes, plus one modified file and one new file.
            new_ns = 1_750_000_000_000_000_000
            (pkg / "Sources" / "B.swift").write_text("let b = 2\n", encoding="utf-8")
            (pkg / "Sources" / "C.swift").write_text("let c = 3\n", encoding="utf-8")
            git(repo, "add", "-A")
            git(repo, "commit", "-q", "-m", "edit")
            for f in (pkg / "Sources" / "A.swift", pkg / "Sources" / "B.swift", pkg / "Sources" / "C.swift"):
                os.utime(f, ns=(new_ns, new_ns))

            self.assertEqual(M.restore(pkg, manifest), 0)

            self.assertEqual((pkg / "Sources" / "A.swift").stat().st_mtime_ns, old_ns)
            self.assertEqual((pkg / "Sources" / "B.swift").stat().st_mtime_ns, new_ns)
            self.assertEqual((pkg / "Sources" / "C.swift").stat().st_mtime_ns, new_ns)

    def test_dirty_working_tree_file_is_not_restored(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            pkg = self._init_repo(repo)
            manifest = pkg / ".build" / ".ci-source-mtimes.json"

            old_ns = 1_700_000_000_000_000_000
            a = pkg / "Sources" / "A.swift"
            os.utime(a, ns=(old_ns, old_ns))
            self.assertEqual(M.record(pkg, manifest), 0)

            a.write_text("let a = 999\n", encoding="utf-8")
            dirty_ns = a.stat().st_mtime_ns
            self.assertEqual(M.restore(pkg, manifest), 0)
            self.assertEqual(a.stat().st_mtime_ns, dirty_ns)

    def test_missing_or_corrupt_manifest_is_nonfatal(self):
        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            pkg = self._init_repo(repo)
            missing = pkg / ".build" / "nope.json"
            self.assertEqual(M.restore(pkg, missing), 0)

            corrupt = pkg / ".build" / "bad.json"
            corrupt.parent.mkdir(parents=True, exist_ok=True)
            corrupt.write_text("{not json", encoding="utf-8")
            self.assertEqual(M.restore(pkg, corrupt), 0)


if __name__ == "__main__":
    unittest.main()
