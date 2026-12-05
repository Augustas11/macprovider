#!/usr/bin/env python3
"""GLM-5.3-Flash prefill time-share lab driver: one long cold prompt against
short requests on an isolated loopback lab serve (greedy, no conversation key,
so nothing is cached).

Cells (`--cell`), each one JSON document on stdout:
  idle-probe   PROBES probes alone: the probe latency with nothing else running.
  long-alone   the long prompt alone: its TTFT and output.
  long-probes  the long prompt, and a probe (330 prompt tokens, max_tokens 1)
               sent every PROBE_INTERVAL s until the long prompt's first token.
  long-alone-16k, long-alone-64k
               the long-alone cell at about 16K and 64K prompt tokens.
  long-decode  a short-prompt row generating DECODE_TOKENS tokens, already
               decoding when the long prompt is sent: its tok/s while the long
               prompt prefills, and the long prompt's TTFT beside it.
  sustained-decode
               ROWS rows each generating ROW_TOKENS (8192) tokens, all
               decoding when the long prompt is sent and through its whole
               prefill: each row's tok/s while it prefills, and its TTFT.
Every request streams; send, first-token and end times are CLOCK_UPTIME_RAW
milliseconds, the clock of the serve's `cbtrace t=` lines.

`--compare MAIN_DIR CAND_DIR` reads the cell files of two builds and prints
the goal metrics side by side, plus the gate: every request's greedy output
(content, reasoning, finish reason, completion tokens) is identical between
the builds, every probe equals the idle probe, and no request reused cached
prompt tokens. Exits 1 if the gate fails.

`--split SERVE_LOG CELL_JSON` sums the serve's `hop_prefill` / `hop_decode`
trace lines (MACPROVIDER_CB_TRACE=1) inside the cell's time span.

Stdlib only; run with `python3 -I`.
"""

from __future__ import annotations

import argparse
import json
import os
import random
import re
import statistics
import sys
import threading
import time
import urllib.request

WORDS = (
    "harbor tide keeper lamp storm boat supply log night morning evening wind rope deck lens oil "
    "signal fog bell chart compass anchor gull rock wave shore light beacon cabin stair window glass "
    "north south east west calm rough clear cloudy rain snow ice salt iron brass wood paint ladder "
    "checked noted cleaned lit trimmed wound measured recorded repaired watched sounded logged"
).split()
# About 17 GLM-5.3 tokens per entry (tokenizer.json of the served artifact).
TOKENS_PER_ENTRY = 17.0
PROBE_PROMPT = (
    "You are a health check. Reply with the single word OK. "
    + "Context: the harbor lamp was lit at dusk and the keeper noted calm seas. " * 9
)
DECODE_PROMPT = "Write a long, detailed story about a lighthouse keeper and a winter storm."
ROW_PROMPTS = (
    "Count from 1 to 6000 in English words, one number per line, skipping none.",
    "Write out the full multiplication tables from 1 x 1 to 60 x 60, one line per product.",
    "List the numbers from 6000 down to 1 in English words, one per line, skipping none.",
    "Write a very long, detailed travel diary of a ship sailing around the world, day by day for a year.",
)
LONG_ALONE_TOKENS = {"long-alone-16k": 16_000, "long-alone-64k": 64_000}
CELLS = ("idle-probe", "long-alone-16k", "long-alone-64k", "long-alone", "long-probes", "long-decode",
         "sustained-decode")


def now_ms() -> float:
    return time.clock_gettime_ns(time.CLOCK_UPTIME_RAW) / 1e6


def long_prompt(cell: str, tokens: int) -> str:
    rng = random.Random(f"prefill-share-{cell}")
    entries = []
    for index in range(int(tokens / TOKENS_PER_ENTRY)):
        words = " ".join(rng.choice(WORDS) for _ in range(rng.randint(6, 14)))
        entries.append(f"Entry {index}: the {words}.")
    return (f"Log {cell}. " + " ".join(entries)
            + "\n\nIn one sentence, which word appears most often in the log above?")


def stream(port: int, model: str, prompt: str, max_tokens: int, request_id: str,
           record: dict | None = None) -> dict:
    body = {
        "model": model,
        "messages": [{"role": "user", "content": prompt}],
        "max_tokens": max_tokens,
        "temperature": 0,
        "stream": True,
        "stream_options": {"include_usage": True},
    }
    request = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/chat/completions",
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json", "X-Request-ID": request_id},
        method="POST",
    )
    record = record if record is not None else {}
    record.update({"id": request_id, "send_ms": now_ms(), "first_ms": None, "end_ms": None,
                   "content": "", "reasoning": "", "finish_reason": None, "usage": None,
                   "token_ms": [], "error": None})
    try:
        with urllib.request.urlopen(request, timeout=3600) as response:
            for raw in response:
                line = raw.decode("utf-8", "replace").strip()
                if not line.startswith("data:"):
                    continue
                data = line[5:].strip()
                if data == "[DONE]":
                    break
                event = json.loads(data)
                if event.get("error"):
                    record["error"] = json.dumps(event["error"], sort_keys=True)
                if event.get("usage"):
                    record["usage"] = event["usage"]
                for choice in event.get("choices") or []:
                    delta = choice.get("delta") or {}
                    text = (delta.get("content") or "") + (delta.get("reasoning_content") or "")
                    if text:
                        stamp = now_ms()
                        record["first_ms"] = record["first_ms"] or stamp
                        record["token_ms"].append(stamp)
                    record["content"] += delta.get("content") or ""
                    record["reasoning"] += delta.get("reasoning_content") or ""
                    if choice.get("finish_reason"):
                        record["finish_reason"] = choice["finish_reason"]
    except Exception as error:  # recorded; the gate fails on it
        record["error"] = repr(error)
    record["end_ms"] = now_ms()
    if record["first_ms"] is None and record["error"] is None:
        record["first_ms"] = record["end_ms"]
    return record


def run_cell(args: argparse.Namespace) -> dict:
    cell = args.cell
    started = now_ms()
    requests: list[dict] = []
    lock = threading.Lock()

    def send(prompt: str, max_tokens: int, request_id: str, role: str, live: dict | None = None) -> dict:
        record = stream(args.port, args.model, prompt, max_tokens, f"{args.run_id}-{request_id}", live)
        record["role"] = role
        record["key"] = request_id
        with lock:
            requests.append(record)
        return record

    if cell == "idle-probe":
        for index in range(args.probes):
            send(PROBE_PROMPT, 1, f"probe-{index}", "probe")
            time.sleep(1)
    elif cell == "long-alone" or cell in LONG_ALONE_TOKENS:
        send(long_prompt(cell, LONG_ALONE_TOKENS.get(cell, args.long_tokens)), args.long_output, "long", "long")
    elif cell == "long-probes":
        done = threading.Event()
        long_live: dict = {}
        long_thread = threading.Thread(target=lambda: (send(
            long_prompt(cell, args.long_tokens), args.long_output, "long", "long", long_live), done.set()))
        long_thread.start()
        probes = []
        index = 0
        # Probes start one interval after the long prompt is sent and stop at
        # its first token (it has then finished prefilling).
        done.wait(args.probe_interval)
        while not done.is_set() and not long_live.get("first_ms"):
            probe = threading.Thread(target=send, args=(PROBE_PROMPT, 1, f"probe-{index}", "probe"))
            probe.start()
            probes.append(probe)
            index += 1
            done.wait(args.probe_interval)
        long_thread.join()
        for probe in probes:
            probe.join()
    elif cell == "long-decode":
        live: dict = {"token_ms": []}
        decode_thread = threading.Thread(
            target=send, args=(DECODE_PROMPT, args.decode_tokens, "decode", "decode", live))
        decode_thread.start()
        # The long prompt goes in once the decode row has streamed
        # DECODE_LEAD tokens: it is then decoding, past its own prefill.
        while decode_thread.is_alive() and len(live.get("token_ms") or []) < args.decode_lead:
            time.sleep(0.05)
        send(long_prompt(cell, args.long_tokens), args.long_output, "long", "long")
        decode_thread.join()
    elif cell == "sustained-decode":
        lives = [{"token_ms": []} for _ in range(args.rows)]
        threads = [threading.Thread(target=send, args=(
            ROW_PROMPTS[index % len(ROW_PROMPTS)], args.row_tokens, f"row-{index}", "row", lives[index]))
            for index in range(args.rows)]
        for thread in threads:
            thread.start()
        # The long prompt goes in once every row has streamed DECODE_LEAD
        # tokens (each is past its own prefill and decoding).
        while (any(t.is_alive() for t in threads)
               and min(len(live.get("token_ms") or []) for live in lives) < args.decode_lead):
            time.sleep(0.05)
        send(long_prompt(cell, args.long_tokens), args.long_output, "long", "long")
        for thread in threads:
            thread.join()
    else:
        raise SystemExit(f"unknown cell {cell}")
    return {
        "schema": "macprovider.glm53-prefill-share.v1",
        "cell": cell, "run_id": args.run_id, "start_ms": started, "end_ms": now_ms(),
        "requests": sorted(requests, key=lambda r: r["send_ms"]),
    }


def wall_ms(record: dict) -> float:
    return record["end_ms"] - record["send_ms"]


def ttft_ms(record: dict) -> float:
    return record["first_ms"] - record["send_ms"]


def pct(values: list[float], q: float) -> float:
    ordered = sorted(values)
    return ordered[min(len(ordered) - 1, max(0, round(q * (len(ordered) - 1))))]


def cell_metrics(document: dict) -> dict:
    requests = document["requests"]
    out: dict = {}
    longs = [r for r in requests if r["role"] == "long"]
    if longs:
        long = longs[0]
        out["long_prompt_tokens"] = (long.get("usage") or {}).get("prompt_tokens")
        out["long_ttft_s"] = round(ttft_ms(long) / 1000, 2)
    probes = [wall_ms(r) / 1000 for r in requests if r["role"] == "probe"]
    if probes:
        out["probe_n"] = len(probes)
        out["probe_wall_median_s"] = round(statistics.median(probes), 2)
        out["probe_wall_p90_s"] = round(pct(probes, 0.9), 2)
        out["probe_wall_max_s"] = round(max(probes), 2)
    decodes = [r for r in requests if r["role"] == "decode"]
    if decodes and longs:
        decode, long = decodes[0], longs[0]
        # Tokens the decode row streamed while the long prompt prefilled
        # (from its send to its first token, or the decode row's end).
        start, end = long["send_ms"], min(long["first_ms"], decode["end_ms"])
        inside = [t for t in decode["token_ms"] if start <= t <= end]
        out["decode_tokens_during_prefill"] = len(inside)
        out["decode_window_s"] = round((end - start) / 1000, 2)
        out["decode_tok_s_during_prefill"] = round(len(inside) / max(1e-9, (end - start) / 1000), 2)
        alone = [t for t in decode["token_ms"] if t < start]
        if len(alone) > 1:
            out["decode_tok_s_before_long"] = round((len(alone) - 1) / max(1e-9, (alone[-1] - alone[0]) / 1000), 2)
    rows = sorted((r for r in requests if r["role"] == "row"), key=lambda r: r["key"])
    if rows and longs:
        long = longs[0]
        start, end = long["send_ms"], long["first_ms"]
        window = max(1e-9, (end - start) / 1000)
        during = [len([t for t in r["token_ms"] if start <= t <= end]) / window for r in rows]
        out["rows_n"] = len(rows)
        out["rows_decoding_through_prefill"] = sum(1 for r in rows if r["end_ms"] >= end)
        out["row_tok_s_during_prefill_each"] = [round(v, 2) for v in during]
        out["row_tok_s_during_prefill_sum"] = round(sum(during), 2)
        out["row_completion_tokens_each"] = [(r.get("usage") or {}).get("completion_tokens") for r in rows]
        before = []
        for r in rows:
            alone = [t for t in r["token_ms"] if t < start]
            if len(alone) > 1:
                before.append((len(alone) - 1) / max(1e-9, (alone[-1] - alone[0]) / 1000))
        if before:
            out["row_tok_s_before_long_sum"] = round(sum(before), 2)
    return out


OUTPUT_FIELDS = ("content", "reasoning", "finish_reason", "error")


def output_of(record: dict) -> dict:
    usage = record.get("usage") or {}
    return {**{f: record.get(f) for f in OUTPUT_FIELDS},
            "completion_tokens": usage.get("completion_tokens"),
            "prompt_tokens": usage.get("prompt_tokens")}


def compare(main_dir: str, cand_dir: str) -> int:
    present = {build: {c for c in CELLS if os.path.exists(os.path.join(d, f"{c}.json"))}
               for build, d in (("main", main_dir), ("candidate", cand_dir))}
    cells = [c for c in CELLS if c in present["main"] | present["candidate"]]
    checks: dict[str, bool] = {f"{c}.present_in_both": c in present["main"] and c in present["candidate"]
                               for c in cells}
    cells = [c for c in cells if checks[f"{c}.present_in_both"]]
    metrics: dict = {}
    docs: dict = {}
    for build, directory in (("main", main_dir), ("candidate", cand_dir)):
        for cell in cells:
            path = os.path.join(directory, f"{cell}.json")
            with open(path, encoding="utf-8") as handle:
                docs[(build, cell)] = json.load(handle)
            metrics.setdefault(cell, {})[build] = cell_metrics(docs[(build, cell)])
    reference_probe = None
    for (build, cell), document in docs.items():
        for record in document["requests"]:
            label = f"{build}.{cell}.{record['key']}"
            usage = record.get("usage") or {}
            checks[f"{label}.ok"] = record.get("error") is None and record.get("finish_reason") is not None
            checks[f"{label}.uncached"] = not (usage.get("cached_prompt_tokens") or 0)
            if record["role"] == "probe":
                if reference_probe is None:
                    reference_probe = output_of(docs[("main", "idle-probe")]["requests"][0])
                checks[f"{label}.equals_idle_probe"] = output_of(record) == reference_probe
    for cell in cells:
        main = {r["key"]: r for r in docs[("main", cell)]["requests"] if r["role"] != "probe"}
        cand = {r["key"]: r for r in docs[("candidate", cell)]["requests"] if r["role"] != "probe"}
        checks[f"{cell}.same_requests"] = sorted(main) == sorted(cand)
        for key in sorted(set(main) & set(cand)):
            checks[f"{cell}.{key}.identical_output"] = output_of(main[key]) == output_of(cand[key])
    passed = bool(checks) and all(checks.values())
    json.dump({
        "schema": "macprovider.glm53-prefill-share-compare.v1",
        "metrics": metrics,
        "parity_checks": len(checks),
        "failed_checks": sorted(name for name, ok in checks.items() if not ok),
        "parity_passed": passed,
    }, sys.stdout, indent=1, sort_keys=True)
    sys.stdout.write("\n")
    return 0 if passed else 1


HOP = re.compile(r"cbtrace t=(?P<t>\d+) rid=\S+ ev=hop_(?P<kind>prefill|decode) rows=(?P<rows>\d+) "
                 r"(?:tokens=(?P<tokens>\d+)|steps=(?P<steps>\d+)) ms=(?P<ms>\d+)")


def split(serve_log: str, cell_json: str) -> int:
    with open(cell_json, encoding="utf-8") as handle:
        document = json.load(handle)
    start, end = document["start_ms"], document["end_ms"]
    totals = {"prefill": [0, 0, 0, 0], "decode": [0, 0, 0, 0]}  # hops, ms, tokens/steps, max ms
    with open(serve_log, encoding="utf-8", errors="replace") as log:
        for line in log:
            match = HOP.search(line)
            if not match or not start <= int(match["t"]) <= end:
                continue
            row = totals[match["kind"]]
            ms = int(match["ms"])
            row[0] += 1
            row[1] += ms
            row[2] += int(match["tokens"] or match["steps"] or 0)
            row[3] = max(row[3], ms)
    json.dump({
        "cell": document["cell"], "span_s": round((end - start) / 1000, 2),
        "prefill": {"hops": totals["prefill"][0], "s": round(totals["prefill"][1] / 1000, 2),
                    "tokens": totals["prefill"][2], "max_hop_s": round(totals["prefill"][3] / 1000, 2)},
        "decode": {"hops": totals["decode"][0], "s": round(totals["decode"][1] / 1000, 2),
                   "steps": totals["decode"][2], "max_hop_s": round(totals["decode"][3] / 1000, 2)},
    }, sys.stdout, sort_keys=True)
    sys.stdout.write("\n")
    return 0


def main() -> int:
    if len(sys.argv) == 4 and sys.argv[1] == "--compare":
        return compare(sys.argv[2], sys.argv[3])
    if len(sys.argv) == 4 and sys.argv[1] == "--split":
        return split(sys.argv[2], sys.argv[3])
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, required=True)
    parser.add_argument("--model", required=True)
    parser.add_argument("--cell", required=True)
    parser.add_argument("--run-id", required=True)
    parser.add_argument("--long-tokens", type=int, default=128_000)
    parser.add_argument("--long-output", type=int, default=16)
    parser.add_argument("--probes", type=int, default=5)
    parser.add_argument("--probe-interval", type=float, default=5.0)
    parser.add_argument("--decode-tokens", type=int, default=512)
    parser.add_argument("--decode-lead", type=int, default=32)
    parser.add_argument("--rows", type=int, default=4)
    parser.add_argument("--row-tokens", type=int, default=8192)
    args = parser.parse_args()
    json.dump(run_cell(args), sys.stdout, indent=1, sort_keys=True)
    sys.stdout.write("\n")
    return 0


if __name__ == "__main__":
    sys.exit(main())
