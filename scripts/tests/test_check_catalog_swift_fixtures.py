"""scripts/check-catalog-swift-fixtures.py: a catalog row without its Swift
geometry fixture or artifact size fails before a catalog-only PR merges."""

from __future__ import annotations

import contextlib
import importlib.util
import io
import json
import pathlib
import tempfile
import unittest

REPO = pathlib.Path(__file__).resolve().parents[2]
_spec = importlib.util.spec_from_file_location("check_catalog_swift_fixtures", REPO / "scripts" / "check-catalog-swift-fixtures.py")
fixtures = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(fixtures)

SWIFT = '''final class AutotuneRecommendTests: XCTestCase {
    static let signedCandidateConfigGeometry: [String: (revision: String, json: String)] = [
        "org/model-a": (
            revision: "a",
            json: #"{"num_hidden_layers":1}"#
        ),
        // A comment between entries.
        "model-b": (
            revision: "b",
            json: #"{"num_hidden_layers":2}"#
        ),
    ]

    static let other: [String: (revision: String, json: String)] = [
        "not-geometry": (
            revision: "c",
            json: "{}"
        ),
    ]
}
'''


class CheckCatalogSwiftFixturesTest(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = pathlib.Path(tmp.name)
        self.write_tree(["org/model-a", "model-b"], SWIFT, {"org/model-a": 10, "model-b": 20})

    def write_tree(self, rows, swift, sizes):
        for rel, text in (
            (fixtures.SWIFT_TEST, swift),
            (fixtures.CANDIDATES, json.dumps({"rows": {key: {} for key in rows}})),
            (fixtures.ARTIFACTS_SOURCE, json.dumps({"models": {
                key: {"artifacts": {"gguf": {"size_bytes": 1}, "mlx-4bit": {"size_bytes": size}}}
                for key, size in sizes.items()
            }})),
        ):
            path = self.root / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(text)

    def run_main(self) -> tuple[int, str]:
        err = io.StringIO()
        with contextlib.redirect_stderr(err), contextlib.redirect_stdout(io.StringIO()):
            code = fixtures.main(["--root", str(self.root)])
        return code, err.getvalue()

    def test_geometry_keys_reads_only_the_geometry_literal(self):
        self.assertEqual(fixtures.geometry_keys(SWIFT), ["org/model-a", "model-b"])
        with self.assertRaises(ValueError):
            fixtures.geometry_keys("final class X {}\n")

    def test_block_comments_are_ignored(self):
        commented = SWIFT.replace('        // A comment between entries.\n',
                                  '        /* A retired row:\n        "old/model": (\n            revision: "o",\n'
                                  '            json: "{}"\n        ),\n        */\n')
        self.assertIn('"old/model": (', commented)
        self.assertEqual(fixtures.geometry_keys(commented), ["org/model-a", "model-b"])
        self.write_tree(["org/model-a", "model-b"], commented, {"org/model-a": 10, "model-b": 20})
        self.assertEqual(fixtures.check(self.root), [])

    def test_duplicate_geometry_key_fails(self):
        duplicated = SWIFT.replace('        // A comment between entries.\n',
                                   '        "model-b": (\n            revision: "x",\n            json: "{}"\n        ),\n')
        self.write_tree(["org/model-a", "model-b"], duplicated, {"org/model-a": 10, "model-b": 20})
        code, err = self.run_main()
        self.assertEqual(code, 1)
        self.assertIn("model-b: signedCandidateConfigGeometry lists it 2 times", err)

    def test_matching_tree_passes(self):
        self.assertEqual(fixtures.check(self.root), [])
        self.assertEqual(self.run_main()[0], 0)

    def test_new_row_without_geometry_fails(self):
        self.write_tree(["org/model-a", "model-b", "new/model"], SWIFT,
                        {"org/model-a": 10, "model-b": 20, "new/model": 30})
        code, err = self.run_main()
        self.assertEqual(code, 1)
        self.assertIn("new/model: catalog row has no signedCandidateConfigGeometry entry", err)

    def test_row_without_artifact_size_fails(self):
        self.write_tree(["org/model-a", "model-b"], SWIFT, {"org/model-a": 10})
        self.assertIn(f"model-b: catalog row has no model in {fixtures.ARTIFACTS_SOURCE}", fixtures.check(self.root))
        # The primary artifact (mlx* first) must carry the size, not another one.
        self.write_tree(["org/model-a", "model-b"], SWIFT, {"org/model-a": 10, "model-b": None})
        errors = fixtures.check(self.root)
        self.assertTrue(any("model-b: primary artifact 'mlx-4bit' has no integer size_bytes" in e for e in errors), errors)

    def test_stale_entries_fail(self):
        self.write_tree(["org/model-a"], SWIFT, {"org/model-a": 10, "model-b": 20})
        errors = fixtures.check(self.root)
        self.assertIn(f"model-b: signedCandidateConfigGeometry entry in {fixtures.SWIFT_TEST} has no catalog row", errors)
        self.assertIn(f"model-b: {fixtures.ARTIFACTS_SOURCE} model has no catalog row", errors)

    def test_committed_catalog_has_every_fixture(self):
        self.assertEqual(fixtures.check(REPO), [])


if __name__ == "__main__":
    unittest.main()
