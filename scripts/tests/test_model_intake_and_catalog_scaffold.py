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
catalog_release_mod = _load("catalog_release", "catalog-release.py")


class TestModelIntakeAndCatalogScaffold(unittest.TestCase):
    def test_build_cell_plan_covers_fixed_intake_matrix(self):
        with tempfile.TemporaryDirectory() as td:
            cells = intake_mod.build_cell_plan(
                cli="/usr/local/bin/macprovider-cli",
                model="/models/test-model",
                out_dir=Path(td),
                rows=4,
                oracles=("/tmp/oracle-1k.json",),
                mlx_cache_limit_mb=2048,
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
            # decode-bench must NOT receive --mlx-cache-limit-mb; msb-throughput must.
            self.assertNotIn("--mlx-cache-limit-mb", cells[0]["cmd"])
            self.assertIn("--mlx-cache-limit-mb", cells[3]["cmd"])

    def test_summarize_cell_extracts_medians_and_nested_glm_parity(self):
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

            gp = Path(td) / "glm-parity-1.json"
            gp.write_text(
                json.dumps(
                    {
                        "runs": [
                            {
                                "measurement": {
                                    "freeRunning": {"matchingTokens": 256, "firstDivergence": None},
                                    "decodeTokensPerSecond": 35.5,
                                    "prefillTokensPerSecond": 900.0,
                                }
                            }
                        ]
                    }
                )
            )
            gs = intake_mod.summarize_cell({"id": "glm-parity-1", "tool": "glm-parity", "output": str(gp)})
            self.assertEqual(gs["status"], "ok")
            self.assertEqual(gs["matching_tokens"], 256)
            self.assertEqual(gs["decode_tps"], 35.5)

            bad = Path(td) / "corrupt.json"
            bad.write_text("{truncated")
            bs = intake_mod.summarize_cell({"id": "corrupt", "tool": "decode-bench", "output": str(bad)})
            self.assertEqual(bs["status"], "invalid_json")

    def test_catalog_scaffold_validates_against_catalog_release(self):
        repo_catalog = SCRIPTS_DIR.parent / "phase3-binary" / "catalog" / "autotune"
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            for fname in ("autotune-candidates.json", "rate-card.json", "demand-rank.json"):
                (root / fname).write_bytes((repo_catalog / fname).read_bytes())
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
                    "--min-bandwidth-tier",
                    "S",
                    "--prompt-rate",
                    "50000",
                    "--completion-rate",
                    "150000",
                    "--cache-hit-rate",
                    "12500",
                    "--rank",
                    "99",
                    "--demand-weight",
                    "0.15",
                    "--intake-summary",
                    str(summary_path),
                ]
            )
            self.assertEqual(rc, 0)
            # Must pass real catalog-release.py schema validator on the real catalog document.
            validated = catalog_release_mod.validate_candidate((root / "autotune-candidates.json").read_bytes())
            cand = validated["rows"]["acme/test-model-7b"]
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
