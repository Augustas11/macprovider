import subprocess
import textwrap
import unittest
from pathlib import Path


CI_YML = Path(__file__).resolve().parents[2] / ".github" / "workflows" / "ci.yml"


def load_ci_required_script() -> str:
    """Extract the `Require all CI jobs` bash block using stdlib only."""
    lines = CI_YML.read_text(encoding="utf-8").splitlines()
    in_ci_required = False
    in_target_step = False
    collecting = False
    block_indent = None
    collected: list[str] = []

    for line in lines:
        if not in_ci_required:
            if line == "  ci-required:":
                in_ci_required = True
            continue
        if line and not line.startswith(" "):
            break
        if line.startswith("  ") and not line.startswith("   ") and line.rstrip().endswith(":"):
            break
        if not in_target_step:
            if line.strip() == "- name: Require all CI jobs":
                in_target_step = True
            continue
        if not collecting:
            if line.strip() == "run: |":
                collecting = True
            continue
        if line.strip() == "":
            collected.append("")
            continue
        indent = len(line) - len(line.lstrip(" "))
        if block_indent is None:
            block_indent = indent
        if indent < block_indent:
            break
        collected.append(line)

    if not collected:
        raise AssertionError("ci-required 'Require all CI jobs' step not found")
    return textwrap.dedent("\n".join(collected))


class CiRequiredGateTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.script = load_ci_required_script()

    def run_gate(self, **overrides: str) -> subprocess.CompletedProcess:
        env = {
            "PATH": "/usr/bin:/bin",
            "EVENT_NAME": "pull_request",
            "CHANGES_RESULT": "success",
            "SWIFT_GATE": "false",
            "CLI_SWIFT_GATE": "false",
            "VERSION_ONLY_GATE": "false",
            "CATALOG_ONLY_GATE": "false",
            "DIST_TOOLING_RESULT": "success",
            "SWIFT_TESTS_RESULT": "skipped",
            "SWIFT_JOURNEYS_RESULT": "skipped",
            "SWIFT_PACKAGE_LOCK_RESULT": "skipped",
            "SPEC_INDEX_RESULT": "success",
            "CATALOG_PROVENANCE_RESULT": "success",
        }
        env.update(overrides)
        return subprocess.run(
            ["bash", "-euo", "pipefail", "-c", self.script],
            env=env,
            capture_output=True,
            text=True,
        )

    def test_main_push_with_cli_swift_allows_skipped_tests_and_requires_lock(self) -> None:
        # On push to main, swift-tests and swift-journeys are skipped while
        # swift-package-lock runs full `-c release` compile when cli_swift=true.
        res = self.run_gate(
            EVENT_NAME="push",
            SWIFT_GATE="true",
            CLI_SWIFT_GATE="true",
            SWIFT_TESTS_RESULT="skipped",
            SWIFT_JOURNEYS_RESULT="skipped",
            SWIFT_PACKAGE_LOCK_RESULT="success",
        )
        self.assertEqual(res.returncode, 0, msg=res.stderr)

    def test_main_push_with_cli_swift_rejects_skipped_lock(self) -> None:
        res = self.run_gate(
            EVENT_NAME="push",
            SWIFT_GATE="true",
            CLI_SWIFT_GATE="true",
            SWIFT_TESTS_RESULT="skipped",
            SWIFT_JOURNEYS_RESULT="skipped",
            SWIFT_PACKAGE_LOCK_RESULT="skipped",
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("locked SwiftPM resolve", res.stderr)

    def test_main_push_without_cli_swift_allows_skipped_lock(self) -> None:
        res = self.run_gate(
            EVENT_NAME="push",
            SWIFT_GATE="false",
            CLI_SWIFT_GATE="false",
            SWIFT_TESTS_RESULT="skipped",
            SWIFT_JOURNEYS_RESULT="skipped",
            SWIFT_PACKAGE_LOCK_RESULT="skipped",
        )
        self.assertEqual(res.returncode, 0, msg=res.stderr)

    def test_pr_app_only_allows_skipped_cli_jobs_and_requires_swift_tests(self) -> None:
        res = self.run_gate(
            EVENT_NAME="pull_request",
            SWIFT_GATE="true",
            CLI_SWIFT_GATE="false",
            SWIFT_TESTS_RESULT="success",
            SWIFT_JOURNEYS_RESULT="skipped",
            SWIFT_PACKAGE_LOCK_RESULT="skipped",
        )
        self.assertEqual(res.returncode, 0, msg=res.stderr)

    def test_pr_cli_swift_rejects_skipped_swift_tests(self) -> None:
        res = self.run_gate(
            EVENT_NAME="pull_request",
            SWIFT_GATE="true",
            CLI_SWIFT_GATE="true",
            SWIFT_TESTS_RESULT="skipped",
            SWIFT_JOURNEYS_RESULT="success",
            SWIFT_PACKAGE_LOCK_RESULT="success",
        )
        self.assertNotEqual(res.returncode, 0)
        self.assertIn("phase3-binary (swift test)", res.stderr)


if __name__ == "__main__":
    unittest.main()
