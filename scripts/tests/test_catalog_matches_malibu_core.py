"""Hermetic tests for scripts/check-catalog-matches-malibu-core.py.

A local git repository stands in for MalibuAI/malibu-core (through
MALIBU_CORE_REPO_URL) and a file:// directory of compare answers stands in for
the GitHub API (MALIBU_CORE_API_URL), so these tests never touch the network.
"""
import importlib.util
import io
import json
import os
import pathlib
import shutil
import subprocess
import tempfile
import unittest

SCRIPT = pathlib.Path(__file__).resolve().parents[1] / "check-catalog-matches-malibu-core.py"
GIT_ENV = {
    "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
    "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
    "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": os.devnull,
}

CORE_FILES = {
    "catalog/autotune/release.json": b'{"release_id": "r1"}\n',
    "catalog/autotune/snapshot-manifests/a.json": b"{}\n",
    "catalog/static/autotune-candidates.json": b"[1]\n",
    "catalog/static/sub/feed.sig": b"\x00\x01sig",
    "catalog/models/not-compared.json": b"{}\n",
}


class CatalogMatchesMalibuCoreTest(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp)
        self.core = self.tmp / "core"
        self.apple = self.tmp / "apple"
        self.core.mkdir()
        self.git("init", "-q", cwd=self.core)
        for rel, data in CORE_FILES.items():
            self.write(self.core / rel, data)
        self.sha = self.commit()
        # The apple copy: core's two trees under their apple paths.
        for rel, data in CORE_FILES.items():
            if rel.startswith("catalog/autotune/"):
                self.write(self.apple / "phase3-binary/catalog/autotune" / rel[len("catalog/autotune/"):], data)
            elif rel.startswith("catalog/static/"):
                self.write(self.apple / "phase3-binary/dist/static" / rel[len("catalog/static/"):], data)
        self.api = self.tmp / "api"
        self.pin(self.sha)

    def git(self, *args, cwd):
        return subprocess.run(["git", *args], cwd=cwd, env=dict(os.environ, **GIT_ENV),
                              check=True, capture_output=True, text=True).stdout.strip()

    def commit(self):
        self.git("add", "-A", cwd=self.core)
        self.git("commit", "-q", "-m", "c", cwd=self.core)
        return self.git("rev-parse", "HEAD", cwd=self.core)

    @staticmethod
    def write(path, data):
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)

    def write_source(self, text):
        self.write(self.apple / "phase3-binary/catalog/malibu-core-source.txt", text.encode())

    def answer(self, sha, status="identical", merge_base=None, raw=None):
        """Write the fake compare/main...<sha> answer."""
        body = raw if raw is not None else json.dumps(
            {"status": status, "merge_base_commit": {"sha": merge_base or sha}}).encode()
        self.write(self.api / "compare" / f"main...{sha}.json", body)

    def pin(self, sha, status="identical"):
        self.write_source(sha + "\n")
        self.answer(sha, status)

    def run_check(self, url=None, api=None):
        env = dict(os.environ, **GIT_ENV, MALIBU_CORE_REPO_URL=url or self.core.as_uri(),
                   MALIBU_CORE_API_URL=api or self.api.as_uri())
        env.pop("GITHUB_TOKEN", None)
        return subprocess.run(["python3", str(SCRIPT), "--root", str(self.apple)],
                              env=env, capture_output=True, text=True)

    def assert_fails(self, needle):
        result = self.run_check()
        self.assertEqual(result.returncode, 1, result.stdout + result.stderr)
        self.assertIn(needle, result.stderr)

    def test_identical_copy_passes(self):
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"matches malibu-core {self.sha} (on main: compare status identical)", result.stdout)

    def test_pins_the_recorded_commit_not_the_tip(self):
        self.write(self.core / "catalog/static/autotune-candidates.json", b"[2]\n")
        self.commit()
        self.answer(self.sha, "behind")
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("compare status behind", result.stdout)

    def test_sha_not_on_main_fails(self):
        for status in ("ahead", "diverged", "", None, 1):
            with self.subTest(status=status):
                self.answer(self.sha, status)
                self.assert_fails("is not on main")

    def test_merge_base_must_be_the_sha(self):
        self.answer(self.sha, "behind", merge_base="1" * 40)
        self.assert_fails("does not name")
        self.answer(self.sha, raw=json.dumps({"status": "behind"}).encode())
        self.assert_fails("does not name")

    def test_non_json_or_non_object_answer_fails(self):
        for raw, needle in ((b"<html>rate limited</html>", "is not JSON"), (b"", "is not JSON"),
                            (b"\xff\xfe", "is not JSON"), (b"[]", "not a JSON object")):
            with self.subTest(raw=raw):
                self.answer(self.sha, raw=raw)
                self.assert_fails(needle)

    def test_missing_compare_answer_fails(self):
        (self.api / "compare" / f"main...{self.sha}.json").unlink()
        self.assert_fails("cannot read the compare answer")

    def test_api_base_must_be_https_or_file(self):
        result = self.run_check(api="http://api.example.invalid/repos/x")
        self.assertEqual(result.returncode, 1)
        self.assertIn("API base must be https:// or file://", result.stderr)

    def test_not_on_main_fails_before_any_fetch(self):
        self.answer(self.sha, "diverged")
        result = self.run_check(url=(self.tmp / "no-such-repo").as_uri())
        self.assertEqual(result.returncode, 1)
        self.assertIn("is not on main", result.stderr)
        self.assertNotIn("git fetch", result.stderr)

    def test_byte_difference_fails(self):
        self.write(self.apple / "phase3-binary/dist/static/sub/feed.sig", b"\x00\x02sig")
        self.assert_fails("differs: phase3-binary/dist/static/sub/feed.sig")

    def test_catalog_edited_here_without_a_core_commit_fails(self):
        self.write(self.apple / "phase3-binary/catalog/autotune/release.json", b'{"release_id": "r2"}\n')
        self.assert_fails("differs: phase3-binary/catalog/autotune/release.json")

    def test_file_only_here_fails(self):
        self.write(self.apple / "phase3-binary/catalog/autotune/extra.json", b"{}\n")
        self.assert_fails("only in phase3-binary/catalog/autotune: extra.json")

    def test_file_only_in_core_fails(self):
        self.write(self.core / "catalog/autotune/new-feed.json", b"{}\n")
        self.pin(self.commit())
        self.assert_fails("only in malibu-core catalog/autotune: new-feed.json")

    def test_documented_core_only_path_is_allowed(self):
        self.write(self.core / "catalog/autotune/bound-release-package-resolved/x/Package.resolved", b"{}\n")
        self.pin(self.commit())
        result = self.run_check()
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_core_only_exclusion_does_not_admit_the_path_here(self):
        self.write(self.apple / "phase3-binary/catalog/autotune/bound-release-package-resolved/Package.resolved", b"{}\n")
        self.assert_fails("only in phase3-binary/catalog/autotune: bound-release-package-resolved/Package.resolved")

    def test_executable_bit_difference_fails(self):
        (self.apple / "phase3-binary/dist/static/autotune-candidates.json").chmod(0o755)
        self.assert_fails("executable bit differs")

    def test_symlink_fails(self):
        (self.apple / "phase3-binary/dist/static/link.json").symlink_to("autotune-candidates.json")
        self.assert_fails("symlink not allowed")

    def test_missing_tree_fails(self):
        shutil.rmtree(self.apple / "phase3-binary/dist/static")
        self.assert_fails("missing or not a directory")

    def test_malformed_sha_fails(self):
        for text in ("", "\n", self.sha[:39] + "\n", self.sha.upper() + "\n", self.sha + "\n\n",
                     " " + self.sha + "\n", self.sha + " # note\n", "main\n"):
            with self.subTest(text=text):
                self.write_source(text)
                self.assert_fails("must hold exactly one 40-hex")

    def test_missing_source_file_fails(self):
        (self.apple / "phase3-binary/catalog/malibu-core-source.txt").unlink()
        self.assert_fails("cannot read phase3-binary/catalog/malibu-core-source.txt")

    def test_unknown_commit_fails(self):
        self.pin("0" * 40)
        self.assert_fails("git fetch of malibu-core")

    def test_unreachable_repository_fails(self):
        result = self.run_check(url=(self.tmp / "no-such-repo").as_uri())
        self.assertEqual(result.returncode, 1)
        self.assertIn("git fetch of malibu-core", result.stderr)

    def test_commit_without_the_catalog_fails(self):
        shutil.rmtree(self.core / "catalog/static")
        self.pin(self.commit())
        self.assert_fails("does not hold")


def load_module():
    spec = importlib.util.spec_from_file_location("check_catalog_matches_malibu_core", SCRIPT)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class CompareRequestTest(unittest.TestCase):
    """The token goes only to api.github.com and never across a redirect."""

    SHA = "a" * 40

    def setUp(self):
        self.mod = load_module()
        self.requests = []
        test = self

        class FakeResponse(io.BytesIO):
            status = 200

            def __enter__(self):
                return self

            def __exit__(self, *exc):
                return False

        class FakeOpener:
            def __init__(self, handlers):
                self.handlers = handlers

            def open(self, request, timeout):
                test.requests.append((request, self.handlers))
                return FakeResponse(json.dumps(
                    {"status": "behind", "merge_base_commit": {"sha": test.SHA}}).encode())

        original = self.mod.urllib.request.build_opener
        self.mod.urllib.request.build_opener = lambda *h: FakeOpener(h)
        self.addCleanup(setattr, self.mod.urllib.request, "build_opener", original)
        saved = os.environ.get("GITHUB_TOKEN")
        self.addCleanup(lambda: os.environ.__setitem__("GITHUB_TOKEN", saved) if saved is not None
                        else os.environ.pop("GITHUB_TOKEN", None))

    def test_token_sent_unredirected_to_api_github_com_only(self):
        os.environ["GITHUB_TOKEN"] = "dummy-value"
        self.assertEqual(self.mod.require_on_main(self.mod.DEFAULT_API_URL, self.SHA), "behind")
        request, handlers = self.requests[-1]
        self.assertEqual(request.full_url,
                         f"https://api.github.com/repos/MalibuAI/malibu-core/compare/main...{self.SHA}")
        self.assertEqual(request.unredirected_hdrs.get("Authorization"), "Bearer dummy-value")
        self.assertNotIn("Authorization", request.headers)
        self.assertIn(self.mod._RefuseRedirects, handlers)

        self.mod.require_on_main("https://api.example.invalid/repos/x", self.SHA)
        request, _ = self.requests[-1]
        self.assertNotIn("Authorization", request.unredirected_hdrs)
        self.assertNotIn("Authorization", request.headers)

    def test_no_token_no_header(self):
        os.environ.pop("GITHUB_TOKEN", None)
        self.mod.require_on_main(self.mod.DEFAULT_API_URL, self.SHA)
        request, _ = self.requests[-1]
        self.assertNotIn("Authorization", request.unredirected_hdrs)

    def test_redirects_are_refused(self):
        handler = self.mod._RefuseRedirects()
        with self.assertRaises(self.mod.CheckError):
            handler.redirect_request(None, None, 301, "Moved", {}, "https://elsewhere.invalid/")


if __name__ == "__main__":
    unittest.main()
