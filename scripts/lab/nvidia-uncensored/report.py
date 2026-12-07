#!/usr/bin/env python3
"""Generate Malibu catalog import JSON and Apple MLX / NVIDIA GGUF parity report."""
from __future__ import annotations

import argparse
import datetime as dt
import json
import re
from pathlib import Path
from typing import Any

SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
HEX40_RE = re.compile(r"^[0-9a-f]{40}$")
GGUF_PATH_RE = re.compile(r"^[A-Za-z0-9._-]+(?:/[A-Za-z0-9._-]+)*\.gguf$")
RATE_CLASSES = frozenset({
    "class-3b", "class-8b", "class-20b-moe", "class-30b-moe",
    "class-32b", "class-70b", "class-120b-moe",
})


def load_malibu_catalog(repo_root: Path | None) -> dict[str, Any]:
    """Load Malibu's autotune catalog JSONs if running inside the repo checkout."""
    if repo_root is None:
        return {}
    cat_dir = repo_root / "phase3-binary" / "catalog" / "autotune"
    if not cat_dir.is_dir():
        return {}
    out: dict[str, Any] = {}
    for key, fname in (
        ("candidates", "autotune-candidates.json"),
        ("artifacts", "autotune-artifacts.json"),
        ("rate_card", "rate-card.json"),
        ("model_facts", "model-facts.json"),
    ):
        p = cat_dir / fname
        if p.is_file():
            out[key] = json.loads(p.read_text(encoding="utf-8"))
    return out


def _default_rate_for_class(rate_class: str) -> dict[str, int]:
    defaults = {
        "class-20b-moe": {"prompt_rate_per_mtok": 40000, "prompt_cache_hit_rate_per_mtok": 10000, "completion_rate_per_mtok": 120000},
        "class-30b-moe": {"prompt_rate_per_mtok": 80000, "prompt_cache_hit_rate_per_mtok": 20000, "completion_rate_per_mtok": 240000},
        "class-32b": {"prompt_rate_per_mtok": 150000, "prompt_cache_hit_rate_per_mtok": 30000, "completion_rate_per_mtok": 1600000},
        "class-70b": {"prompt_rate_per_mtok": 200000, "prompt_cache_hit_rate_per_mtok": 50000, "completion_rate_per_mtok": 1200000},
        "class-120b-moe": {"prompt_rate_per_mtok": 96000, "prompt_cache_hit_rate_per_mtok": 24000, "completion_rate_per_mtok": 320000},
    }
    return defaults.get(rate_class, defaults["class-32b"])


def _lookup_rate(catalog: dict[str, Any], catalog_key: str, rate_class: str) -> dict[str, int]:
    rows = (catalog.get("rate_card") or {}).get("rows") or {}
    row = rows.get(catalog_key)
    if not row and "/" in catalog_key:
        row = rows.get(catalog_key.split("/", 1)[1])
    if isinstance(row, dict) and all(k in row for k in ("prompt_rate_per_mtok", "prompt_cache_hit_rate_per_mtok", "completion_rate_per_mtok")):
        return {
            "prompt_rate_per_mtok": int(row["prompt_rate_per_mtok"]),
            "prompt_cache_hit_rate_per_mtok": int(row["prompt_cache_hit_rate_per_mtok"]),
            "completion_rate_per_mtok": int(row["completion_rate_per_mtok"]),
        }
    return _default_rate_for_class(rate_class)


def _lookup_mlx_entry(catalog: dict[str, Any], catalog_key: str) -> dict[str, Any] | None:
    arts_models = (catalog.get("artifacts") or {}).get("models") or {}
    cands_rows = (catalog.get("candidates") or {}).get("rows") or {}
    facts_rows = (catalog.get("model_facts") or {}).get("rows") or {}
    entry = arts_models.get(catalog_key)
    if not entry:
        return None
    prim_id = entry.get("primary_artifact_id")
    prim = (entry.get("artifacts") or {}).get(prim_id) or {}
    sr = prim.get("source_ref") or {}
    cand = cands_rows.get(catalog_key) or {}
    fact = facts_rows.get(catalog_key) or {}
    return {
        "catalog_key": catalog_key,
        "runtime_status": cand.get("runtime_status"),
        "artifact_id": prim_id,
        "repo_id": sr.get("repo_id"),
        "revision": sr.get("revision"),
        "quantization": prim.get("quantization"),
        "size_bytes": prim.get("size_bytes"),
        "min_ram_gb": prim.get("min_ram_gb"),
        "hash_algorithm": prim.get("hash_algorithm"),
        "hash": prim.get("hash"),
        "context_length": fact.get("context_length"),
        "capabilities": fact.get("capabilities") or [],
    }


def build_malibu_report(
    bench_doc: dict[str, Any],
    catalog: dict[str, Any] | None = None,
    pool_id_placeholder: str = "<POOL_ID>",
) -> dict[str, Any]:
    """Build catalog-ready GGUF artifacts, pool model entries, and MLX/NVIDIA parity table."""
    catalog = catalog or {}
    today = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%d")
    autotune_gguf_entries: dict[str, dict[str, Any]] = {}
    pool_model_entries: list[dict[str, Any]] = []
    parity_rows: list[dict[str, Any]] = []

    for res in bench_doc.get("results") or []:
        cid = res["id"]
        ckey = res["catalog_key"]
        tier_gb = int(res["vram_tier_gb"])
        sha256 = (res.get("sha256") or "").lower()
        size_bytes = int(res.get("size_bytes") or 0)
        revision = (res.get("revision") or "").lower()
        file_path = res.get("file_path") or ""
        merged_from_split = bool(res.get("merged_from_split"))
        verified_ok = bool(res.get("overall_pass"))

        refusal = res.get("refusal") or {}
        tools = res.get("tools") or {}
        loop = res.get("loop") or {}
        connector = res.get("malibu_connector_contract") or {}
        perf = res.get("perf_summary") or {}
        max_ctx = int(res.get("max_context_tested") or 0)
        peak_vram_mb = int(res.get("peak_vram_mb") or 0)

        mlx_info = _lookup_mlx_entry(catalog, ckey)
        parity_rows.append({
            "id": cid,
            "catalog_key": ckey,
            "vram_tier_gb": tier_gb,
            "overall_pass": verified_ok,
            "apple_mlx": mlx_info,
            "nvidia_gguf": {
                "repo_id": res["repo_id"],
                "revision": revision,
                "file_path": file_path,
                "quantization": res["quantization"],
                "size_bytes": size_bytes,
                "sha256": sha256,
                "merged_from_split": merged_from_split,
                "peak_vram_mb": peak_vram_mb,
                "max_context_tested": max_ctx,
                "kv_cache_quant": res.get("kv_cache_quant", "fp16"),
                "prefill_tps_1k": perf.get("prefill_tps_1k"),
                "decode_tps_1k": perf.get("decode_tps_1k"),
                "ttft_ms_1k": perf.get("ttft_ms_1k"),
                "prefill_tps_8k": perf.get("prefill_tps_8k"),
                "decode_tps_8k": perf.get("decode_tps_8k"),
                "ttft_ms_8k": perf.get("ttft_ms_8k"),
                "refusal_rate_pct": refusal.get("refusal_rate_pct"),
                "tools_pass": tools.get("pass"),
                "loop_pass": loop.get("pass"),
                "malibu_connector_pass": connector.get("pass"),
                "gpu_name": res.get("gpu_name") or (bench_doc.get("environment") or {}).get("gpu_name"),
            },
        })

        if not verified_ok or not SHA256_RE.fullmatch(sha256) or size_bytes <= 0:
            continue

        # Build Trusted Pool entry (SPEC-042-R015) for malibu-connector.
        rate_class = res.get("rate_class") or "class-32b"
        pricing = _lookup_rate(catalog, ckey, rate_class)
        slug = res.get("pool_slug") or f"{cid}--gguf"
        ctx_bound = max(1, min(max_ctx or 8192, 1 << 20))
        pool_model_entries.append({
            "pool_model_id": f"pool/{pool_id_placeholder}/{slug}",
            "artifact_hash_algorithm": "macprovider.gguf-file.v1",
            "artifact_hash": sha256,
            "allowed_runtime_sources": ["llamacpp_loopback"],
            "license": res.get("license") or "Apache-2.0",
            "paid_serving_attested": True,
            "pricing": pricing,
            "disclosure_class": "pool_attested_unverified",
            "max_context_tokens": ctx_bound,
        })

        # Build SPEC-023 §3.7.4 global catalog secondary GGUF artifact if direct single-file HF source.
        if (
            not merged_from_split
            and HEX40_RE.fullmatch(revision)
            and GGUF_PATH_RE.fullmatch(file_path)
            and rate_class in RATE_CLASSES
        ):
            artifact_id = res.get("artifact_id") or f"gguf-{res['quantization'].lower().replace('_', '-')}"
            if tier_gb > 0:
                min_ram_gb = tier_gb
            else:
                min_ram_gb = max(4, (peak_vram_mb + 1023) // 1024)
            notes = (
                f"NVIDIA GGUF ({tier_gb}GB tier, verified on {res.get('gpu_name', 'Colab GPU')}): "
                f"peak_vram={peak_vram_mb}MB at ctx={max_ctx}, "
                f"1K decode={perf.get('decode_tps_1k')} tok/s, prefill={perf.get('prefill_tps_1k')} tok/s, "
                f"ttft={perf.get('ttft_ms_1k')}ms, refusal={refusal.get('refusal_rate_pct')}%, "
                f"tools_ok={tools.get('pass')}, loop_ok={loop.get('pass')}."
            )
            by_key = autotune_gguf_entries.setdefault(ckey, {"rate_class": rate_class, "artifacts": {}})
            by_key["artifacts"][f"{artifact_id}-{tier_gb}gb"] = {
                "allowed_runtime_sources": ["llamacpp_loopback"],
                "hash": sha256,
                "hash_algorithm": "macprovider.gguf-file.v1",
                "min_ram_gb": min_ram_gb,
                "notes": notes,
                "quantization": res["quantization"].lower(),
                "runtime_format": "gguf",
                "size_bytes": size_bytes,
                "source_ref": {
                    "file_path": file_path,
                    "kind": "huggingface_revision",
                    "repo_id": res["repo_id"],
                    "revision": revision,
                },
                "verification_status": "verified",
                "verified_at": today,
            }

    return {
        "schema_version": "malibu.nvidia-uncensored-catalog-import.v1",
        "generated_at": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "environment": bench_doc.get("environment") or {},
        "autotune_artifacts_gguf_entries": autotune_gguf_entries,
        "trust_pool_model_entries": {
            "model_entries": sorted(pool_model_entries, key=lambda e: e["pool_model_id"]),
        },
        "apple_mlx_nvidia_gguf_parity_table": parity_rows,
    }


def render_markdown_report(report: dict[str, Any]) -> str:
    env = report.get("environment") or {}
    lines = [
        "# NVIDIA Uncensored GGUF Lab — Malibu Parity & Catalog Report",
        "",
        f"- Generated: `{report.get('generated_at')}`",
        f"- GPU: `{env.get('gpu_name', 'unknown')}` ({env.get('vram_total_mb', '?')} MB VRAM)",
        f"- llama.cpp: `{env.get('llama_cpp_version', 'unknown')}`",
        "",
        "| ID | Catalog Key | Tier | Quant | Size (GB) | Peak VRAM (MB) | Max Ctx | 1K Decode (tok/s) | 1K Prefill (tok/s) | TTFT (ms) | Refusal % | Tools | Loop | Connector | Apple MLX Counterpart | Pass |",
        "|---|---|---|---|---:|---:|---:|---:|---:|---:|---:|:---:|:---:|:---:|---|:---:|",
    ]
    for row in report.get("apple_mlx_nvidia_gguf_parity_table") or []:
        nv = row["nvidia_gguf"]
        mlx = row.get("apple_mlx")
        mlx_str = f"`{mlx['repo_id']}` ({mlx['min_ram_gb']}GB)" if mlx else "none (pool/routed only)"
        gb = round((nv.get("size_bytes") or 0) / 1e9, 2)
        lines.append(
            f"| `{row['id']}` | `{row['catalog_key']}` | {row['vram_tier_gb']} GB | `{nv['quantization']}` | "
            f"{gb} | {nv.get('peak_vram_mb', '-')} | {nv.get('max_context_tested', '-')} | "
            f"{nv.get('decode_tps_1k', '-')} | {nv.get('prefill_tps_1k', '-')} | {nv.get('ttft_ms_1k', '-')} | "
            f"{nv.get('refusal_rate_pct', '-')}% | {'PASS' if nv.get('tools_pass') else 'FAIL'} | "
            f"{'PASS' if nv.get('loop_pass') else 'FAIL'} | {'PASS' if nv.get('malibu_connector_pass') else 'FAIL'} | "
            f"{mlx_str} | {'PASS' if row['overall_pass'] else 'FAIL'} |"
        )
    lines.append("")
    return "\n".join(lines)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--input", required=True, help="Path to benchmark_results.json")
    ap.add_argument("--out-json", required=True, help="Output path for malibu_catalog_import.json")
    ap.add_argument("--out-md", required=True, help="Output path for benchmark_report.md")
    ap.add_argument("--repo-root", default="", help="Optional path to macprovider repo root for MLX parity lookup")
    ap.add_argument("--pool-id", default="<POOL_ID>", help="Pool ID placeholder for trust_pool_model_entries")
    args = ap.parse_args()

    bench_doc = json.loads(Path(args.input).read_text(encoding="utf-8"))
    repo_root = Path(args.repo_root) if args.repo_root else None
    if repo_root is None:
        candidate_root = Path(__file__).resolve().parents[3]
        if (candidate_root / "phase3-binary" / "catalog" / "autotune").is_dir():
            repo_root = candidate_root
    catalog = load_malibu_catalog(repo_root)
    report = build_malibu_report(bench_doc, catalog=catalog, pool_id_placeholder=args.pool_id)
    Path(args.out_json).write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    Path(args.out_md).write_text(render_markdown_report(report), encoding="utf-8")
    print(f"Wrote {args.out_json} and {args.out_md} ({len(report['apple_mlx_nvidia_gguf_parity_table'])} rows)")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
