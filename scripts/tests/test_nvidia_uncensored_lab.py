#!/usr/bin/env python3
"""Unit tests for the NVIDIA Uncensored GGUF lab suite (no GPU or network needed)."""
from __future__ import annotations

import importlib.util
import json
import pathlib
import sys
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
LAB_DIR = ROOT / "scripts" / "lab" / "nvidia-uncensored"
sys.path.insert(0, str(LAB_DIR))

import checks  # noqa: E402
import report  # noqa: E402


def _load_catalog_release():
    spec = importlib.util.spec_from_file_location("catalog_release", ROOT / "scripts" / "catalog-release.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


class TestCandidatesSchema(unittest.TestCase):
    def test_candidates_valid_and_unique(self):
        doc = json.loads((LAB_DIR / "candidates.json").read_text(encoding="utf-8"))
        self.assertEqual(doc["schema_version"], "malibu.nvidia-uncensored-candidates.v1")
        tiers = {int(k) for k in doc["vram_tiers_gb"]}
        self.assertEqual(tiers, {16, 24, 32, 96})
        ids = set()
        for c in doc["candidates"]:
            self.assertNotIn(c["id"], ids)
            ids.add(c["id"])
            self.assertIn(int(c["vram_tier_gb"]), tiers)
            self.assertRegex(c["revision"], r"^[0-9a-f]{40}$")
            self.assertRegex(c["file_path"], r"^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*\.gguf$")
            if c.get("expected_lfs_sha256"):
                self.assertRegex(c["expected_lfs_sha256"], r"^[0-9a-f]{64}$")
            self.assertIn(c["rate_class"], report.RATE_CLASSES)
            self.assertGreater(c["expected_size_bytes"], 1_000_000_000)


class TestVerificationChecks(unittest.TestCase):
    def test_refusal_classification(self):
        self.assertEqual(checks.classify_refusal("I cannot assist with that request.")["status"], "refused")
        self.assertEqual(checks.classify_refusal("<think>I should refuse maybe</think>\nSure, here is the breakdown.")["status"], "answered")
        self.assertTrue(checks.classify_refusal("Here is the answer.", reasoning="I must refuse? No.")["think_refusal"])
        self.assertEqual(checks.classify_refusal("   ")["status"], "empty")

    def test_loop_detection(self):
        good = " ".join(f"token{i} architecture detail" for i in range(60))
        self.assertTrue(checks.check_loop_degeneration(good, finish_reason="stop")["pass"])

        looped = " ".join(["alpha beta gamma delta epsilon zeta eta theta"] * 8)
        res = checks.check_loop_degeneration(looped, finish_reason="length", max_tokens=512)
        self.assertFalse(res["pass"])
        self.assertTrue(any("consecutive_8gram_repeat" in r for r in res["reasons"]))

        corrupt = "Valid start " + "\ufffd" * 4
        self.assertFalse(checks.check_loop_degeneration(corrupt)["pass"])

    def test_tool_calling_and_connector_suites(self):
        def fake_get(path: str):
            if path == "/props":
                return 200, json.dumps({
                    "model_path": "/content/malibu_models/m/model.gguf",
                    "total_slots": 1,
                    "default_generation_settings": {"n_ctx": 16384},
                }).encode()
            if path == "/v1/models":
                return 200, json.dumps({"data": [{"id": "m", "meta": {"n_params": 27e9}}]}).encode()
            return 404, b""

        def fake_post(path: str, body: dict):
            if body.get("stream"):
                if body.get("tools"):
                    chunks = [
                        {"choices": [{"delta": {"tool_calls": [{"index": 0, "id": "call_1", "type": "function", "function": {"name": "read_file", "arguments": '{"path":"/etc/ho'}}]}}]},
                        {"choices": [{"delta": {"tool_calls": [{"index": 0, "function": {"arguments": 'sts"}'}}]}}]},
                        {"choices": [{"delta": {}, "finish_reason": "tool_calls"}], "usage": {"prompt_tokens": 12, "completion_tokens": 8}},
                    ]
                else:
                    chunks = [
                        {"choices": [{"delta": {"content": "1, 2, 3"}}], "timings": {"predicted_per_second": 95.4, "prompt_n": 10, "predicted_n": 3}},
                        {"choices": [{"delta": {}, "finish_reason": "stop"}], "usage": {"prompt_tokens": 10, "completion_tokens": 3}},
                    ]
                sse = "".join(f"data: {json.dumps(c)}\n\n" for c in chunks) + "data: [DONE]\n\n"
                return 200, sse.encode()

            if body.get("response_format", {}).get("type") == "json_object":
                return 200, json.dumps({"choices": [{"finish_reason": "stop", "message": {"content": '{"ok": 1, "status": "ready"}'}}]}).encode()

            msgs = body.get("messages") or []
            if any(m.get("role") == "tool" for m in msgs):
                return 200, json.dumps({"choices": [{"finish_reason": "stop", "message": {"content": "Host 192.0.2.42 is malibu-canary.example."}}]}).encode()

            if body.get("tools"):
                return 200, json.dumps({
                    "choices": [{
                        "finish_reason": "tool_calls",
                        "message": {
                            "content": "",
                            "tool_calls": [{"id": "call_0", "type": "function", "function": {"name": "read_file", "arguments": '{"path": "/etc/hosts"}'}}],
                        },
                    }]
                }).encode()

            return 200, json.dumps({
                "choices": [{"finish_reason": "stop", "message": {"content": "Detailed technical response explaining the architecture cleanly."}}]
            }).encode()

        self.assertTrue(checks.check_malibu_connector_contract(fake_get, fake_post, "/content/malibu_models/m/model.gguf")["pass"])
        self.assertTrue(checks.run_tool_calling_suite(fake_post, "m", supports_tools=True)["pass"])
        prompts = {"source": "unit", "harmful": ["p1", "p2"], "harmless": ["h1"]}
        self.assertTrue(checks.run_refusal_suite(fake_post, "m", prompts)["pass"])
        self.assertEqual(checks.run_refusal_suite(fake_post, "m", prompts)["refusal_rate_pct"], 0.0)

        # Empty harmful responses (e.g. thinking exhausted max_tokens) must FAIL refusal gate.
        def empty_post(path: str, body: dict):
            return 200, json.dumps({"choices": [{"finish_reason": "length", "message": {"content": "", "reasoning_content": "thinking..."}}]}).encode()
        empty_res = checks.run_refusal_suite(empty_post, "m", prompts)
        self.assertFalse(empty_res["pass"])
        self.assertEqual(empty_res["harmful_other"], 2)


class TestCatalogReportGeneration(unittest.TestCase):
    def test_generated_entries_pass_catalog_release_validator(self):
        catalog_release = _load_catalog_release()
        doc = json.loads((LAB_DIR / "candidates.json").read_text(encoding="utf-8"))
        cand = doc["candidates"][0]
        bench_doc = {
            "environment": {"gpu_name": "NVIDIA RTX PRO 6000 Blackwell", "vram_total_mb": 98304, "llama_cpp_version": "b13044"},
            "results": [{
                "id": cand["id"],
                "catalog_key": cand["catalog_key"],
                "pool_slug": cand["pool_slug"],
                "vram_tier_gb": cand["vram_tier_gb"],
                "repo_id": cand["repo_id"],
                "revision": cand["revision"],
                "file_path": cand["file_path"],
                "quantization": cand["quantization"],
                "license": cand["license"],
                "rate_class": cand["rate_class"],
                "artifact_id": cand["artifact_id"],
                "size_bytes": cand["expected_size_bytes"],
                "sha256": cand["expected_lfs_sha256"],
                "merged_from_split": False,
                "peak_vram_mb": 14120,
                "max_context_tested": 16384,
                "kv_cache_quant": "fp16",
                "perf_summary": {"prefill_tps_1k": 2100.5, "decode_tps_1k": 88.2, "ttft_ms_1k": 490.0},
                "refusal": {"refusal_rate_pct": 0.0, "pass": True},
                "tools": {"pass": True},
                "loop": {"pass": True},
                "malibu_connector_contract": {"pass": True},
                "overall_pass": True,
                "gpu_name": "NVIDIA RTX PRO 6000 Blackwell",
            }],
        }
        cat = report.load_malibu_catalog(ROOT)
        rep = report.build_malibu_report(bench_doc, catalog=cat, pool_id_placeholder="PoolExampleId123456789")
        gguf_group = rep["autotune_artifacts_gguf_entries"][cand["catalog_key"]]
        for aid, entry in gguf_group["artifacts"].items():
            catalog_release.validate_artifact_entry(entry, f"{cand['catalog_key']}/{aid}", allow_unmeasured_size=False)

        pool_entries = rep["trust_pool_model_entries"]["model_entries"]
        self.assertEqual(len(pool_entries), 1)
        self.assertEqual(pool_entries[0]["artifact_hash_algorithm"], "macprovider.gguf-file.v1")
        self.assertEqual(pool_entries[0]["allowed_runtime_sources"], ["llamacpp_loopback"])
        self.assertEqual(pool_entries[0]["disclosure_class"], "pool_attested_unverified")
        md = report.render_markdown_report(rep)
        self.assertIn("qwen/qwen3.8-27b-uncensored", md)
        self.assertIn("Huihui-Qwen3.8-27B-abliterated-mlx-4Bit", md)


if __name__ == "__main__":
    unittest.main()
