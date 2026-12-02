import importlib.util
import json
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


if __name__ == "__main__":
    unittest.main()
