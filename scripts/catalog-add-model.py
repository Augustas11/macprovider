#!/usr/bin/env python3
"""Scaffold a new model row across the autotune catalog source files.

Updates:
  - phase3-binary/catalog/autotune/autotune-candidates.json
  - phase3-binary/catalog/autotune/rate-card.json
  - phase3-binary/catalog/autotune/demand-rank.json

Refuses to overwrite an existing catalog key unless --update is passed.
Does not sign or publish; after scaffolding, run scripts/resign-autotune-static.sh
and python3 scripts/catalog-release.py verify.
"""
from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path
from typing import Any


SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
COMMIT_RE = re.compile(r"^[0-9a-f]{40}$")
KEY_RE = re.compile(r"^[a-z0-9][a-z0-9._/-]{0,127}$")


def build_entries(args: argparse.Namespace) -> tuple[dict[str, Any], dict[str, Any], dict[str, Any]]:
    if not KEY_RE.fullmatch(args.catalog_key):
        raise ValueError(f"invalid catalog key: {args.catalog_key!r}")
    if not COMMIT_RE.fullmatch(args.model_revision):
        raise ValueError(f"model_revision must be a 40-char lowercase hex commit: {args.model_revision!r}")
    if not SHA256_RE.fullmatch(args.model_sha256):
        raise ValueError(f"model_sha256 must be a 64-char lowercase hex digest: {args.model_sha256!r}")
    if args.min_ram_gb <= 0:
        raise ValueError("min_ram_gb must be positive")
    if args.prompt_rate < 0 or args.completion_rate < 0 or args.cache_hit_rate < 0:
        raise ValueError("rate-card rates must be non-negative")

    min_tps = args.min_sustained_tps
    max_ttft_ms = args.max_4k_ttft_ms
    notes = args.provenance_notes

    if args.intake_summary:
        intake = json.loads(Path(args.intake_summary).read_text(encoding="utf-8"))
        for cell in intake.get("cells") or []:
            if cell.get("id") == "decode-bench-1024" and cell.get("status") == "ok":
                tps = cell.get("decode_tps_p50")
                if min_tps is None and isinstance(tps, (int, float)) and tps > 0:
                    min_tps = max(1, int(tps * 0.5))
            if cell.get("id") == "decode-bench-8192" and cell.get("status") == "ok":
                ttft = cell.get("ttft_p50_s")
                if max_ttft_ms is None and isinstance(ttft, (int, float)) and ttft > 0:
                    max_ttft_ms = max(1000, int(ttft * 2000))
        if not notes:
            notes = f"Scaffolded from intake summary {Path(args.intake_summary).name}"

    candidate_row: dict[str, Any] = {
        "bench_gate": {
            "max_4k_ttft_ms": max_ttft_ms if max_ttft_ms is not None else 30000,
            "min_sustained_tps": min_tps if min_tps is not None else 10,
            "provenance": {
                "hardware": args.hardware,
                "notes": notes or "Measured via scripts/model-intake-run.py",
                "source": args.provenance_source,
            },
        },
        "min_bandwidth_tier": args.min_bandwidth_tier,
        "min_ram_gb": args.min_ram_gb,
        "model_id": args.model_id,
        "model_revision": args.model_revision,
        "model_sha256": args.model_sha256,
        "runtime_status": args.runtime_status,
    }
    rate_row: dict[str, Any] = {
        "completion_rate_per_mtok": args.completion_rate,
        "global_multiplier_ppm": 1000000,
        "prompt_cache_hit_rate_per_mtok": args.cache_hit_rate,
        "prompt_rate_per_mtok": args.prompt_rate,
        "provider_share_bps": args.provider_share_bps,
    }
    demand_row: dict[str, Any] = {
        "demand_weight": args.demand_weight,
        "min_provider_target": args.min_provider_target,
        "rank": args.rank,
        "recommendable": args.runtime_status == "recommendable",
    }
    return candidate_row, rate_row, demand_row


def apply_scaffold(
    catalog_dir: Path,
    catalog_key: str,
    candidate_row: dict[str, Any],
    rate_row: dict[str, Any],
    demand_row: dict[str, Any],
    *,
    update: bool = False,
    dry_run: bool = False,
) -> dict[str, Any]:
    files = {
        "autotune-candidates.json": (catalog_dir / "autotune-candidates.json", candidate_row),
        "rate-card.json": (catalog_dir / "rate-card.json", rate_row),
        "demand-rank.json": (catalog_dir / "demand-rank.json", demand_row),
    }
    docs: dict[str, dict[str, Any]] = {}
    for name, (path, _) in files.items():
        if not path.is_file():
            raise FileNotFoundError(f"missing catalog file: {path}")
        doc = json.loads(path.read_text(encoding="utf-8"))
        rows = doc.get("rows")
        if not isinstance(rows, dict):
            raise ValueError(f"{name} has non-object rows")
        if catalog_key in rows and not update:
            raise ValueError(f"{catalog_key!r} already exists in {name} (pass --update to replace)")
        docs[name] = doc

    for name, (path, row) in files.items():
        docs[name]["rows"][catalog_key] = row
        if not dry_run:
            path.write_text(json.dumps(docs[name], indent=2, sort_keys=True) + "\n", encoding="utf-8")

    return {
        "catalog_key": catalog_key,
        "dry_run": dry_run,
        "candidate_row": candidate_row,
        "rate_row": rate_row,
        "demand_row": demand_row,
    }


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Scaffold a new model row into catalog source JSON files.")
    parser.add_argument("--catalog-dir", default="phase3-binary/catalog/autotune")
    parser.add_argument("--catalog-key", required=True)
    parser.add_argument("--model-id", required=True)
    parser.add_argument("--model-revision", required=True)
    parser.add_argument("--model-sha256", required=True)
    parser.add_argument("--min-ram-gb", type=int, required=True)
    parser.add_argument("--min-bandwidth-tier", choices=("A", "B", "C", "S"), default="S")
    parser.add_argument("--runtime-status", choices=("candidate", "listed", "recommendable", "blocked"), default="recommendable")
    parser.add_argument("--provenance-source", default="measured_single_host")
    parser.add_argument("--prompt-rate", type=int, required=True)
    parser.add_argument("--completion-rate", type=int, required=True)
    parser.add_argument("--cache-hit-rate", type=int, required=True)
    parser.add_argument("--provider-share-bps", type=int, default=9000)
    parser.add_argument("--rank", type=int, required=True)
    parser.add_argument("--demand-weight", type=float, required=True)
    parser.add_argument("--min-provider-target", type=int, default=2)
    parser.add_argument("--hardware", default="Mac Studio M3 Ultra 256GB")
    parser.add_argument("--min-sustained-tps", type=int, default=None)
    parser.add_argument("--max-4k-ttft-ms", type=int, default=None)
    parser.add_argument("--provenance-notes", default="")
    parser.add_argument("--intake-summary", default="")
    parser.add_argument("--update", action="store_true")
    parser.add_argument("--dry-run", action="store_true")
    args = parser.parse_args(argv)

    candidate_row, rate_row, demand_row = build_entries(args)
    result = apply_scaffold(
        Path(args.catalog_dir),
        args.catalog_key,
        candidate_row,
        rate_row,
        demand_row,
        update=args.update,
        dry_run=args.dry_run,
    )
    print(json.dumps(result, indent=2, sort_keys=True))
    if not args.dry_run:
        print(
            "Next: run scripts/resign-autotune-static.sh and python3 scripts/catalog-release.py verify",
            file=sys.stderr,
        )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
