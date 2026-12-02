import importlib.util
import json
import tempfile
import unittest
from pathlib import Path

SCRIPTS_DIR = Path(__file__).resolve().parents[1]


def _load(name: str, filename: str):
    spec = importlib.util.spec_from_file_location(name, SCRIPTS_DIR / filename)
    mod = importlib.util.module_from_spec(spec)
    assert spec.loader is not None
    spec.loader.exec_module(mod)
    return mod


intake_mod = _load("model_intake_run", "model-intake-run.py")
scaffold_mod = _load("catalog_add_model", "catalog-add-model.py")


class TestModelIntakeAndCatalogScaffold(unittest.TestCase):
    def test_build_cell_plan_covers_fixed_intake_matrix(self):
        with tempfile.TemporaryDirectory() as td:
            cells = intake_mod.build_cell_plan(
                cli="/usr/local/bin/macprovider-cli",
                model="/models/test-model",
                out_dir=Path(td),
                rows=4,
                oracles=("/tmp/oracle-1k.json",),
            )
            ids = [c["id"] for c in cells]
            self.assertEqual(
                ids,
                [
                    "decode-bench-1024",
                    "decode-bench-8192",
                    "decode-bench-32768",
                    "msb-throughput-4row-1024",
                    "msb-throughput-4row-8192",
                    "msb-msb03-4row",
                    "msb-parity-4row-1024",
                    "glm-parity-1",
                ],
            )

    def test_summarize_cell_extracts_medians(self):
        with tempfile.TemporaryDirectory() as td:
            p = Path(td) / "decode-bench-1024.json"
            p.write_text(
                json.dumps(
                    {
                        "samples": [
                            {"decodeTPS": 40.0, "prefillTPS": 500.0, "ttftSeconds": 2.1},
                            {"decodeTPS": 44.0, "prefillTPS": 520.0, "ttftSeconds": 1.9},
                            {"decodeTPS": 42.0, "prefillTPS": 510.0, "ttftSeconds": 2.0},
                        ]
                    }
                )
            )
            s = intake_mod.summarize_cell({"id": "decode-bench-1024", "tool": "decode-bench", "output": str(p)})
            self.assertEqual(s["status"], "ok")
            self.assertEqual(s["decode_tps_p50"], 42.0)
            self.assertEqual(s["prefill_tps_p50"], 510.0)
            self.assertEqual(s["ttft_p50_s"], 2.0)

    def test_catalog_scaffold_writes_and_blocks_duplicates(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            for fname in ("autotune-candidates.json", "rate-card.json", "demand-rank.json"):
                (root / fname).write_text(json.dumps({"version": "v1", "rows": {}}))
            summary_path = root / "intake-summary.json"
            summary_path.write_text(
                json.dumps(
                    {
                        "cells": [
                            {"id": "decode-bench-1024", "status": "ok", "decode_tps_p50": 50.0},
                            {"id": "decode-bench-8192", "status": "ok", "ttft_p50_s": 5.0},
                        ]
                    }
                )
            )
            rc = scaffold_mod.main(
                [
                    "--catalog-dir",
                    str(root),
                    "--catalog-key",
                    "acme/test-model-7b",
                    "--model-id",
                    "mlx-community/test-model-7b-4bit",
                    "--model-revision",
                    "a" * 40,
                    "--model-sha256",
                    "b" * 64,
                    "--min-ram-gb",
                    "16",
                    "--prompt-rate",
                    "50000",
                    "--completion-rate",
                    "150000",
                    "--cache-hit-rate",
                    "12500",
                    "--rank",
                    "25",
                    "--demand-weight",
                    "0.15",
                    "--intake-summary",
                    str(summary_path),
                ]
            )
            self.assertEqual(rc, 0)
            cand = json.loads((root / "autotune-candidates.json").read_text())["rows"]["acme/test-model-7b"]
            self.assertEqual(cand["bench_gate"]["min_sustained_tps"], 25)
            self.assertEqual(cand["bench_gate"]["max_4k_ttft_ms"], 10000)
            rate = json.loads((root / "rate-card.json").read_text())["rows"]["acme/test-model-7b"]
            self.assertEqual(rate["prompt_rate_per_mtok"], 50000)
            demand = json.loads((root / "demand-rank.json").read_text())["rows"]["acme/test-model-7b"]
            self.assertTrue(demand["recommendable"])

            # Duplicate without --update must fail closed.
            with self.assertRaises(ValueError):
                scaffold_mod.apply_scaffold(root, "acme/test-model-7b", cand, rate, demand, update=False)


if __name__ == "__main__":
    unittest.main()
