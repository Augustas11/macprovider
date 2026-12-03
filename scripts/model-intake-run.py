#!/usr/bin/env python3
"""Single-command runner for docs/runbooks/model-family-performance-intake.md.

Runs the fixed model-family intake cell matrix in one Studio window and writes
a unified intake-summary.json (with --dry-run and --skip-existing resume support):
  - decode-bench at 1K, 8K, 32K prompt tokens (256 decode tokens, 5 runs)
  - msb-throughput --engine scheduler at 1K, 8K (4 rows by default), msb03, parity
  - optional glm-parity against reference oracle JSON files
"""
from __future__ import annotations

import argparse
import json
import subprocess
import sys
import time
from pathlib import Path
from typing import Any


DEFAULT_DECODE_PROMPTS = (1024, 8192, 32768)
DEFAULT_MSB_PROMPTS = (1024, 8192)


def build_cell_plan(
    *,
    cli: str,
    model: str,
    out_dir: Path,
    rows: int = 4,
    decode_tokens: int = 256,
    runs: int = 5,
    decode_prompts: tuple[int, ...] = DEFAULT_DECODE_PROMPTS,
    msb_prompts: tuple[int, ...] = DEFAULT_MSB_PROMPTS,
    oracles: tuple[str, ...] = (),
    prefill_step_size: int | None = None,
    mlx_cache_limit_mb: int | None = None,
) -> list[dict[str, Any]]:
    cells: list[dict[str, Any]] = []
    decode_extra: list[str] = []
    if prefill_step_size is not None:
        decode_extra.extend(["--prefill-step-size", str(prefill_step_size)])

    for prompt_tokens in decode_prompts:
        out_path = out_dir / f"decode-bench-{prompt_tokens}.json"
        cmd = [
            cli,
            "decode-bench",
            "--model",
            model,
            "--prefill-tokens",
            str(prompt_tokens),
            "--decode-tokens",
            str(decode_tokens),
            "--runs",
            str(runs),
            "--output",
            str(out_path),
            *decode_extra,
        ]
        cells.append({"id": f"decode-bench-{prompt_tokens}", "tool": "decode-bench", "output": str(out_path), "cmd": cmd})

    for prompt_tokens in msb_prompts:
        out_path = out_dir / f"msb-throughput-{rows}row-{prompt_tokens}.json"
        cmd = [
            cli,
            "msb-throughput",
            "--model",
            model,
            "--engine",
            "scheduler",
            "--rows",
            str(rows),
            "--prompt-tokens",
            str(prompt_tokens),
            "--decode-tokens",
            str(decode_tokens),
            "--runs",
            str(runs),
            "--output",
            str(out_path),
        ]
        if mlx_cache_limit_mb is not None:
            cmd.extend(["--mlx-cache-limit-mb", str(mlx_cache_limit_mb)])
        cells.append({"id": f"msb-throughput-{rows}row-{prompt_tokens}", "tool": "msb-throughput", "output": str(out_path), "cmd": cmd})

    msb03_out = out_dir / f"msb-msb03-{rows}row.json"
    msb03_cmd = [
        cli,
        "msb-throughput",
        "--model",
        model,
        "--engine",
        "scheduler",
        "--scenario",
        "msb03",
        "--rows",
        str(rows),
        "--decode-tokens",
        str(decode_tokens),
        "--runs",
        str(runs),
        "--output",
        str(msb03_out),
    ]
    if mlx_cache_limit_mb is not None:
        msb03_cmd.extend(["--mlx-cache-limit-mb", str(mlx_cache_limit_mb)])
    cells.append({"id": f"msb-msb03-{rows}row", "tool": "msb-throughput", "output": str(msb03_out), "cmd": msb03_cmd})

    parity_out = out_dir / f"msb-parity-{rows}row-1024.json"
    parity_cmd = [
        cli,
        "msb-throughput",
        "--model",
        model,
        "--engine",
        "scheduler",
        "--scenario",
        "parity",
        "--rows",
        str(rows),
        "--prompt-tokens",
        "1024",
        "--parity-tokens",
        str(decode_tokens),
        "--output",
        str(parity_out),
    ]
    cells.append({"id": f"msb-parity-{rows}row-1024", "tool": "msb-throughput", "output": str(parity_out), "cmd": parity_cmd})

    for idx, oracle in enumerate(oracles, 1):
        out_path = out_dir / f"glm-parity-{idx}.json"
        cmd = [
            cli,
            "glm-parity",
            "--model-dir",
            model,
            "--oracle",
            oracle,
            "--steps",
            str(decode_tokens),
            "--output",
            str(out_path),
        ]
        cells.append({"id": f"glm-parity-{idx}", "tool": "glm-parity", "oracle": oracle, "output": str(out_path), "cmd": cmd})

    return cells


def _median(values: list[float]) -> float | None:
    if not values:
        return None
    s = sorted(values)
    return s[len(s) // 2]


def summarize_cell(cell: dict[str, Any]) -> dict[str, Any]:
    out_path = Path(cell["output"])
    entry: dict[str, Any] = {"id": cell["id"], "tool": cell["tool"], "output": str(out_path)}
    if not out_path.is_file():
        entry["status"] = "missing"
        return entry
    try:
        data = json.loads(out_path.read_text(encoding="utf-8"))
    except (OSError, json.JSONDecodeError) as exc:
        entry["status"] = "invalid_json"
        entry["error"] = str(exc)
        return entry
    entry["status"] = "ok"
    if cell["tool"] == "decode-bench":
        samples = data.get("samples") or []
        entry["decode_tps_p50"] = _median([float(s["decodeTPS"]) for s in samples if "decodeTPS" in s])
        entry["prefill_tps_p50"] = _median([float(s["prefillTPS"]) for s in samples if "prefillTPS" in s])
        entry["ttft_p50_s"] = _median([float(s["ttftSeconds"]) for s in samples if "ttftSeconds" in s])
    elif cell["tool"] == "msb-throughput":
        for key in (
            "aggregateTPSp50",
            "aggregateVsProductionSerial",
            "productionSerialTPSp50",
            "makespanAggregateTokensPerSecond",
            "makespanVsSerial",
            "pass",
            "peakPhysFootprintMB",
        ):
            if key in data:
                entry[key] = data[key]
    elif cell["tool"] == "glm-parity":
        runs = data.get("runs")
        measurement = runs[0].get("measurement") if isinstance(runs, list) and runs and isinstance(runs[0], dict) else data
        if not isinstance(measurement, dict):
            measurement = data
        fr = measurement.get("freeRunning") or {}
        entry["matching_tokens"] = fr.get("matchingTokens")
        entry["first_divergence"] = fr.get("firstDivergence")
        entry["decode_tps"] = measurement.get("decodeTokensPerSecond")
        entry["prefill_tps"] = measurement.get("prefillTokensPerSecond")
    return entry


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Run the fixed model-family performance intake cell matrix.")
    parser.add_argument("--cli", required=True, help="Path to macprovider-cli binary")
    parser.add_argument("--model", required=True, help="Model id or local weights directory")
    parser.add_argument("--output-dir", required=True, help="Directory to store per-cell JSONs and intake-summary.json")
    parser.add_argument("--rows", type=int, default=4, help="Batched row count (default: 4)")
    parser.add_argument("--decode-tokens", type=int, default=256, help="Output token count per cell (default: 256)")
    parser.add_argument("--runs", type=int, default=5, help="Timed repetitions per cell (default: 5)")
    parser.add_argument("--decode-prompts", default="1024,8192,32768", help="Comma-separated decode-bench prompt lengths")
    parser.add_argument("--msb-prompts", default="1024,8192", help="Comma-separated msb-throughput prompt lengths")
    parser.add_argument("--oracle", action="append", default=[], help="Reference oracle JSON for glm-parity (repeatable)")
    parser.add_argument("--prefill-step-size", type=int, default=None)
    parser.add_argument("--mlx-cache-limit-mb", type=int, default=None)
    parser.add_argument("--skip-existing", action="store_true", help="Skip cells whose output JSON already exists")
    parser.add_argument("--dry-run", action="store_true", help="Print the planned commands without running them")
    args = parser.parse_args(argv)

    out_dir = Path(args.output_dir)
    decode_prompts = tuple(int(x) for x in args.decode_prompts.split(",") if x.strip())
    msb_prompts = tuple(int(x) for x in args.msb_prompts.split(",") if x.strip())
    cells = build_cell_plan(
        cli=args.cli,
        model=args.model,
        out_dir=out_dir,
        rows=args.rows,
        decode_tokens=args.decode_tokens,
        runs=args.runs,
        decode_prompts=decode_prompts,
        msb_prompts=msb_prompts,
        oracles=tuple(args.oracle),
        prefill_step_size=args.prefill_step_size,
        mlx_cache_limit_mb=args.mlx_cache_limit_mb,
    )

    if args.dry_run:
        print(json.dumps({"dry_run": True, "cells": cells}, indent=2))
        return 0

    out_dir.mkdir(parents=True, exist_ok=True)
    results: list[dict[str, Any]] = []
    failed = 0
    for cell in cells:
        out_path = Path(cell["output"])
        if args.skip_existing and out_path.is_file():
            print(f"[model-intake] skipping existing cell {cell['id']} ({out_path})", file=sys.stderr)
            results.append(summarize_cell(cell))
            continue
        if out_path.exists():
            out_path.unlink()
        print(f"[model-intake] running {cell['id']}...", file=sys.stderr)
        t0 = time.monotonic()
        proc = subprocess.run(cell["cmd"], check=False)
        elapsed = round(time.monotonic() - t0, 2)
        summary = summarize_cell(cell)
        summary["returncode"] = proc.returncode
        summary["elapsed_s"] = elapsed
        if proc.returncode != 0:
            summary["status"] = "failed"
        results.append(summary)
        if proc.returncode != 0 or summary["status"] != "ok":
            failed += 1
            print(f"[model-intake] FAILED {cell['id']} (rc={proc.returncode}, status={summary['status']}, {elapsed}s)", file=sys.stderr)

    summary_doc = {
        "model": args.model,
        "cli": args.cli,
        "rows": args.rows,
        "decode_tokens": args.decode_tokens,
        "runs": args.runs,
        "cells": results,
        "failed_cells": failed,
    }
    summary_path = out_dir / "intake-summary.json"
    summary_path.write_text(json.dumps(summary_doc, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"[model-intake] wrote {summary_path} ({len(results) - failed}/{len(results)} ok)", file=sys.stderr)
    return 1 if failed else 0


if __name__ == "__main__":
    raise SystemExit(main())
