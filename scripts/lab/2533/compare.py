"""#2533 window summary: our CB decode vs mlx-vlm batched decode at each row count, token
parity, and where a batched step's time goes.

Reads RESULTS/tput-r<N>.json and parity-r16.json (msb-throughput), vlm.json
(mlxvlm_batch_ref.py) and fork-bench.json (Inkling2BatchDecodeBenchTests). Prints one
T2533_CELL line per row count, T2533_PARITY lines, T2533_SPLIT lines, then T2533_SUMMARY.
Exit 1 only when our own batched tokens differ from our serial tokens (the gate); speed is
reported, not gated (this is the measurement).
Usage: python3 -I compare.py --out RESULTS --rows 1,4,8,16
"""

import argparse
import json
import re
from pathlib import Path


def load(path):
    try:
        return json.loads(Path(path).read_text())
    except (OSError, ValueError):
        return None


def leaf(node, pattern):
    """The first scalar whose key matches `pattern` (case-insensitive), depth first."""
    rx = re.compile(pattern, re.I)
    stack = [node]
    while stack:
        cur = stack.pop(0)
        if isinstance(cur, dict):
            for k, v in cur.items():
                if rx.fullmatch(k) and isinstance(v, (int, float)) and not isinstance(v, bool):
                    return v
            stack.extend(v for v in cur.values() if isinstance(v, (dict, list)))
        elif isinstance(cur, list):
            stack.extend(v for v in cur if isinstance(v, (dict, list)))
    return None


def first_diff(a, b):
    for i, (x, y) in enumerate(zip(a, b)):
        if x != y:
            return i
    return None if len(a) == len(b) else min(len(a), len(b))


def fmt(v, nd=2):
    return "-" if v is None else (f"{v:.{nd}f}" if isinstance(v, float) else str(v))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out", required=True)
    ap.add_argument("--rows", default="1,4,8,16")
    a = ap.parse_args()
    out = Path(a.out)
    rows = [int(r) for r in a.rows.split(",")]
    vlm = load(out / "vlm.json") or {}
    fork = load(out / "fork-bench.json") or []
    vlm_cells = {c["rows"]: c for c in vlm.get("batched", [])}
    fork_cells = {(c["path"], c["rows"]): c for c in fork}
    failed = False
    best_gap = None

    for n in rows:
        t = load(out / f"tput-r{n}.json")
        ours = leaf(t, r"aggregate_?tps_?p50") if t else None
        decode_runs = t.get("schedulerBackendAggregateTPSRuns") if isinstance(t, dict) else None
        ours_decode = sorted(decode_runs)[len(decode_runs) // 2] if decode_runs else None
        serial = leaf(t, r"production_?serial_?tps_?p50") if t else None
        ref = vlm_cells.get(n, {}).get("aggregate_tps")
        ratio = ours / ref if ours and ref else None
        decode_ratio = ours_decode / ref if ours_decode and ref else None
        if n == max(rows):
            best_gap = ratio
        fc = fork_cells.get(("compiled", n), {})
        print(
            f"T2533_CELL rows={n} ours_cb_tps={fmt(ours)} ours_cb_decode_tps={fmt(ours_decode)} "
            f"ours_serial_tps={fmt(serial)} vlm_batch_tps={fmt(ref)} "
            f"ours_vs_vlm={fmt(ratio, 3)} ours_decode_vs_vlm={fmt(decode_ratio, 3)} "
            f"fork_tps={fmt(fc.get('aggregateTokensPerSecond'))} "
            f"build_ms={fmt(fc.get('buildMillisecondsPerStep'))} eval_ms={fmt(fc.get('evalMillisecondsPerStep'))}"
        )

    for path in ("compiled", "plain"):
        for n in rows:
            fc = fork_cells.get((path, n))
            if not fc:
                continue
            phases = " ".join(
                f"{p['phase']}={p['millisecondsPerStep']:.2f}ms/{p['share']:.0%}"
                for p in sorted(fc["phases"], key=lambda p: -p["millisecondsPerStep"])
                if p["millisecondsPerStep"] > 0
            )
            print(
                f"T2533_SPLIT path={path} rows={n} profiled_ms={fc['profiledMillisecondsPerStep']:.2f} "
                f"unattributed_ms={fc['unattributedMillisecondsPerStep']:.2f} {phases} "
                f"fork_parity={fc['parityIdenticalRows']}/{fc['parityRows']}"
            )
            if fc["parityIdenticalRows"] != fc["parityRows"]:
                failed = True

    p = load(out / "parity-r16.json")
    prow = (leaf_rows(p) if p else None) or []
    ours_ok = bool(prow) and all(r.get("batchedTokens") == r.get("serialTokens") for r in prow)
    if p is not None and not ours_ok:
        failed = True
    vlm_serial = {r["row"]: r["tokens"] for r in vlm.get("serial", [])}
    vlm16 = vlm_cells.get(16, {}).get("tokens") or []
    ours_vs_vlm = [first_diff(r.get("serialTokens") or [], vlm_serial.get(i, [])) for i, r in enumerate(prow)]
    vlm_b_vs_s = [first_diff(vlm16[i], vlm_serial.get(i, [])) for i in range(min(len(vlm16), len(vlm_serial)))]
    print(
        f"T2533_PARITY ours_batched16_eq_serial={sum(r.get('batchedTokens') == r.get('serialTokens') for r in prow)}/{len(prow)} "
        f"ours_serial_eq_vlm_serial={sum(d is None for d in ours_vs_vlm)}/{len(ours_vs_vlm)} "
        f"first_diffs={','.join('-' if d is None else str(d) for d in ours_vs_vlm)}"
    )
    print(
        f"T2533_PARITY vlm_batched16_eq_vlm_serial={sum(d is None for d in vlm_b_vs_s)}/{len(vlm_b_vs_s)} "
        f"first_diffs={','.join('-' if d is None else str(d) for d in vlm_b_vs_s)}"
    )
    meta = vlm.get("meta", {})
    print(
        f"T2533_SUMMARY {'FAIL' if failed else 'PASS'} rows16_ours_vs_vlm={fmt(best_gap, 3)} "
        f"vlm=mlx-vlm@{meta.get('mlx_vlm', '?')}/mlx {meta.get('mlx', '?')} "
        f"ours_parity={'exact' if ours_ok else 'DIFFERS'}"
    )
    raise SystemExit(1 if failed else 0)


def leaf_rows(report):
    """parity.rows of an msb-throughput parity report (camel or snake keys)."""
    rows, stack = [], [report]
    while stack:
        cur = stack.pop(0)
        if isinstance(cur, dict):
            cand = cur.get("rows")
            if isinstance(cand, list) and cand and isinstance(cand[0], dict) and (
                "batchedTokens" in cand[0] or "batched_tokens" in cand[0]
            ):
                rows = cand
                break
            stack.extend(v for v in cur.values() if isinstance(v, (dict, list)))
        elif isinstance(cur, list):
            stack.extend(v for v in cur if isinstance(v, (dict, list)))
    norm = []
    for r in rows:
        norm.append(
            {
                "batchedTokens": r.get("batchedTokens", r.get("batched_tokens")),
                "serialTokens": r.get("serialTokens", r.get("serial_tokens")),
            }
        )
    return norm


if __name__ == "__main__":
    main()
