import importlib.util
import json
import os
import stat
import sys
import tempfile
import unittest
from pathlib import Path

SCRIPT_PATH = Path(__file__).resolve().parents[1] / "swarm-ride.py"
SPEC = importlib.util.spec_from_file_location("swarm_ride", SCRIPT_PATH)
assert SPEC is not None and SPEC.loader is not None
swarm_ride = importlib.util.module_from_spec(SPEC)
sys.modules["swarm_ride"] = swarm_ride
SPEC.loader.exec_module(swarm_ride)


class TestSwarmRide(unittest.TestCase):
    def test_under_test_cancels_supporting_and_grades_legion_winner(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "out"
            seats = [
                swarm_ride.SeatSpec(
                    seat_id="cand-1",
                    command=[sys.executable, "-c", "print('cand-1 done')"],
                    under_test=True,
                    grade_command=[sys.executable, "-c", "print('SCORE=10.5')"],
                ),
                swarm_ride.SeatSpec(
                    seat_id="cand-2",
                    command=[sys.executable, "-c", "print('cand-2 done')"],
                    under_test=True,
                    grade_command=[sys.executable, "-c", 'print(\'{"score": 14.2}\')'],
                ),
                swarm_ride.SeatSpec(
                    seat_id="monitor",
                    command=[sys.executable, "-c", "import time; time.sleep(60)"],
                    under_test=False,
                ),
            ]
            summary = swarm_ride.run_swarm("swarm-test-1", seats, out_dir, timeout_s=15.0)
            self.assertEqual(summary["winner_seat_id"], "cand-2")
            by_id = {s["seat_id"]: s for s in summary["seats"]}
            self.assertEqual(by_id["monitor"]["status"], "cancelled")
            self.assertTrue((out_dir / "summary.json").exists())
            self.assertTrue((out_dir / "trajectory.atif.jsonl").exists())
            events = [json.loads(line) for line in (out_dir / "events.atif-e.jsonl").read_text().splitlines()]
            self.assertGreaterEqual(len(events), 6)
            self.assertEqual(events[0]["type"], "swarm_start")
            self.assertEqual(events[-1]["type"], "swarm_end")

    def test_legion_tie_breaks_by_seat_order(self) -> None:
        results = [
            swarm_ride.SeatResult("seat-a", True, "succeeded", 0, 1.0, grade_passed=True, grade_score=99.0),
            swarm_ride.SeatResult("seat-b", True, "succeeded", 0, 1.0, grade_passed=True, grade_score=99.0),
        ]
        winner = swarm_ride.select_legion_winner(results)
        self.assertIsNotNone(winner)
        self.assertEqual(winner.seat_id, "seat-a")

    def test_rollup_usage_fails_closed_on_incomplete_seat(self) -> None:
        complete = swarm_ride.rollup_usage([
            swarm_ride.SeatResult("s1", True, "succeeded", 0, 1.0, prompt_tokens=100, cached_prompt_tokens=80, completion_tokens=20, usage_complete=True),
            swarm_ride.SeatResult("s2", True, "succeeded", 0, 1.0, prompt_tokens=100, cached_prompt_tokens=90, completion_tokens=30, usage_complete=True),
        ])
        self.assertTrue(complete["usage_complete"])
        self.assertEqual(complete["complete_total_tokens"], 250)
        self.assertEqual(complete["cached_prompt_tokens"], 170)

        incomplete = swarm_ride.rollup_usage([
            swarm_ride.SeatResult("s1", True, "succeeded", 0, 1.0, prompt_tokens=100, cached_prompt_tokens=80, completion_tokens=20, usage_complete=True),
            swarm_ride.SeatResult("s2", True, "failed", 1, 1.0, usage_complete=False),
        ])
        self.assertFalse(incomplete["usage_complete"])
        self.assertIsNone(incomplete["complete_total_tokens"])

    def test_large_output_does_not_deadlock_and_rejects_bad_scores(self) -> None:
        self.assertIsNone(swarm_ride._parse_grade_score('{"score": true}'))
        self.assertIsNone(swarm_ride._parse_grade_score("SCORE=nan"))
        self.assertIsNone(swarm_ride._parse_grade_score("SCORE=inf"))
        self.assertEqual(swarm_ride._parse_grade_score("SCORE=42.5"), 42.5)
        with self.assertRaises(ValueError):
            swarm_ride.fetch_malibu_swarm_usage("file:///etc/passwd", "key", "s1")
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "out"
            seats = [
                swarm_ride.SeatSpec(
                    seat_id="noisy",
                    command=[sys.executable, "-c", "print('x' * 200000)"],
                    under_test=True,
                ),
            ]
            summary = swarm_ride.run_swarm("swarm-noisy", seats, out_dir, timeout_s=10.0)
            self.assertEqual(summary["seats"][0]["status"], "succeeded")
            self.assertGreater((out_dir / "seat-noisy.log").stat().st_size, 200000)

    def test_compile_flow_stages_and_preflight_validation(self) -> None:
        stages = swarm_ride.compile_flow_stages("research -> coder_a, coder_b -> review", {"research", "coder_a", "coder_b", "review"})
        self.assertEqual(stages, [["research"], ["coder_a", "coder_b"], ["review"]])

        with self.assertRaises(ValueError):
            swarm_ride.compile_flow_stages("a -> b -> a", {"a", "b"})
        with self.assertRaises(ValueError):
            swarm_ride.compile_flow_stages("a -> missing", {"a"})
        with self.assertRaises(ValueError):
            swarm_ride.compile_flow_stages("a -> ", {"a"})
        with self.assertRaises(ValueError):
            swarm_ride.validate_swarm_plan(
                "s1",
                [swarm_ride.SeatSpec("a", [sys.executable, "-c", "pass"], cwd="/nonexistent/path/xyz")],
            )

    def test_flow_dag_execution_speaker_attribution_and_fail_fast(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "out"
            seats = [
                swarm_ride.SeatSpec(
                    seat_id="research",
                    role="researcher",
                    command=[sys.executable, "-c", "print('key finding: Bearer secret_token_1234567890')"],
                ),
                swarm_ride.SeatSpec(
                    seat_id="worker_a",
                    role="coder",
                    command=[
                        sys.executable,
                        "-c",
                        "import json, os; board = json.load(open(os.environ['MALIBU_SWARM_UPSTREAM_BOARD'])); "
                        "assert board[0]['attribution'] == '[research (researcher)]'; "
                        "assert 'secret_token_1234567890' not in board[0]['output']; "
                        "print('worker_a ok')",
                    ],
                ),
                swarm_ride.SeatSpec(
                    seat_id="worker_b",
                    role="reviewer",
                    command=[sys.executable, "-c", "import sys; print('worker_b fail'); sys.exit(1)"],
                ),
                swarm_ride.SeatSpec(
                    seat_id="synth",
                    role="synthesizer",
                    command=[sys.executable, "-c", "print('should not run')"],
                ),
            ]
            summary = swarm_ride.run_swarm(
                "swarm-flow-1",
                seats,
                out_dir,
                timeout_s=15.0,
                flow="research -> worker_a, worker_b -> synth",
            )
            self.assertEqual(summary["mode"], "flow")
            by_id = {s["seat_id"]: s for s in summary["seats"]}
            self.assertEqual(by_id["research"]["status"], "succeeded")
            self.assertEqual(by_id["worker_a"]["status"], "succeeded")
            self.assertEqual(by_id["worker_b"]["status"], "failed")
            self.assertEqual(by_id["synth"]["status"], "skipped")

    def test_council_as_a_judge_pass_and_fail_closed(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_pass = Path(tmp) / "council-pass"
            pass_lanes = [
                swarm_ride.SeatSpec("code", [sys.executable, "-c", "print('VERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM, 1 LOW)')"], role="code"),
                swarm_ride.SeatSpec("security", [sys.executable, "-c", 'print(\'{"verdict": "PASS", "critical": 0, "high": 0, "medium": 0, "score": 98.5}\')'], role="security"),
                swarm_ride.SeatSpec("architecture", [sys.executable, "-c", "print('VERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)')"], role="architecture"),
                swarm_ride.SeatSpec("adversarial", [sys.executable, "-c", "print('VERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)')"], role="adversarial"),
            ]
            summary_pass = swarm_ride.run_council("council-1", pass_lanes, out_pass, timeout_s=15.0)
            self.assertTrue(summary_pass["council"]["passed"])
            self.assertEqual(summary_pass["council"]["verdict"], "PASS")
            self.assertEqual(summary_pass["council"]["totals"]["low"], 1)
            self.assertTrue((out_pass / "council_verdict.json").exists())
            events = [json.loads(line) for line in (out_pass / "events.atif-e.jsonl").read_text().splitlines()]
            seqs = [e["seq"] for e in events]
            self.assertEqual(seqs, list(range(1, len(events) + 1)))
            self.assertEqual(events[-1]["type"], "council_verdict")

            out_fail = Path(tmp) / "council-fail"
            fail_lanes = [
                swarm_ride.SeatSpec("code", [sys.executable, "-c", "print('VERDICT: PASS (0 CRITICAL, 0 HIGH, 0 MEDIUM)')"], role="code"),
                swarm_ride.SeatSpec("security", [sys.executable, "-c", "print('VERDICT: PASS (0 CRITICAL, 0 HIGH, 1 MEDIUM)')"], role="security"),
                swarm_ride.SeatSpec("adversarial", [sys.executable, "-c", "print('no verdict line emitted')"], role="adversarial"),
            ]
            summary_fail = swarm_ride.run_council("council-2", fail_lanes, out_fail, timeout_s=15.0)
            self.assertFalse(summary_fail["council"]["passed"])
            self.assertEqual(summary_fail["council"]["verdict"], "FAIL")
            self.assertEqual(summary_fail["council"]["totals"]["medium"], 1)
            adv_lane = [l for l in summary_fail["council"]["lanes"] if l["seat_id"] == "adversarial"][0]
            self.assertEqual(adv_lane["verdict"], "ERROR")
            self.assertFalse(adv_lane["valid"])

    def test_grid_runner_bounded_concurrency_and_validation(self) -> None:
        with self.assertRaises(ValueError):
            swarm_ride.validate_grid_plan(
                "grid-bad",
                {"model": ["m1"]},
                [sys.executable, "-c", "print('{unknown_key}')"],
            )
        with tempfile.TemporaryDirectory() as tmp:
            out_dir = Path(tmp) / "grid-out"
            summary = swarm_ride.run_grid(
                swarm_id="grid-eval-1",
                matrix={"model": ["glm", "qwen"], "ctx": ["1k", "8k"]},
                command_template=[sys.executable, "-c", "print('{model}:{ctx}')"],
                grade_command_template=[sys.executable, "-c", "print('SCORE=95' if '{model}'=='glm' and '{ctx}'=='8k' else 'SCORE=50')"],
                out_dir=out_dir,
                max_concurrency=2,
                timeout_s=15.0,
            )
            self.assertEqual(summary["mode"], "grid")
            self.assertEqual(summary["cell_count"], 4)
            self.assertEqual(summary["succeeded_count"], 4)
            self.assertIn("model-glm_ctx-8k", summary["winner_seat_id"])
            self.assertTrue((out_dir / "grid_summary.json").exists())
            self.assertTrue((out_dir / "trajectory.atif.jsonl").exists())

    def test_atif_v2_export_redacts_secrets_and_sets_0600(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            out_path = Path(tmp) / "export.atif.jsonl"
            summary = {
                "swarm_id": "swarm-Bearer_test-mp_secret_12345678",
                "mode": "swarm",
                "interrupted": False,
                "winner_seat_id": "seat-1",
                "usage": {
                    "usage_complete": True,
                    "prompt_tokens": 100,
                    "cached_prompt_tokens": 75,
                    "completion_tokens": 25,
                    "total_tokens": 125,
                    "complete_total_tokens": 125,
                },
                "seats": [
                    {
                        "seat_id": "seat-1",
                        "status": "succeeded",
                        "exit_code": 0,
                        "duration_s": 0.5,
                        "stage": 0,
                        "grade_passed": True,
                        "grade_score": 10.0,
                    }
                ],
            }
            swarm_ride.export_atif_v2(summary, out_path)
            mode = stat.S_IMODE(os.stat(out_path).st_mode)
            self.assertEqual(mode, 0o600)
            raw = out_path.read_text(encoding="utf-8")
            self.assertNotIn("mp_secret_12345678", raw)
            rows = [json.loads(line) for line in raw.splitlines()]
            self.assertEqual(rows[0]["type"], "meta")
            self.assertEqual(rows[0]["schema_version"], "atif/2.0")
            self.assertEqual(rows[-1]["type"], "extension")
            self.assertEqual(rows[-1]["extension_name"], "malibu_swarm_usage")
            self.assertEqual(rows[-1]["cache_hit_ratio"], 0.75)


if __name__ == "__main__":
    unittest.main()
