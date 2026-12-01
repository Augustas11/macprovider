#!/usr/bin/env python3
"""SPEC-038 AC-26 leg (a) driver for Inkling 2 Mini on an isolated loopback serve.

Shape of scripts/lab/cb-studio/glm53_cb_prefix_cache.py (the GLM, abliterated and Solstice
grants), with the AC-26 v0.3.31 leg (a) checks made exact:

  run    ROWS keyed conversations of TURNS turns. Every turn is sent twice at ROWS in flight:
         warm  the conversation's own key (turn t >= 1 resumes the previous turn's snapshot);
         cold  a fresh key per turn (nothing reused).
         The next turn's history carries the warm reply, reasoning included (SPEC-018-R011: the
         warm key would restore it and a cold key would not, so the prompts differed).
         --cold-split inkling|plain: each cold turn t >= 1 ends a prefill chunk where its warm
         twin's history did (cold_split_boundaries). Writes one JSON document.
  check  reads every `run` document plus the serve's stderr slice for the run window and
         decides leg (a):
           * every warm turn t >= 1 reports cached_prompt_tokens == the previous warm turn's
             prompt_tokens - G, one G for every row, turn and leg, 0 <= G <= MAX_TAIL (G is the
             generation-prompt tail the snapshot boundary drops: 2 on GLM-5.3-Flash);
           * the serve logs one `event=conv_cache action=hit ... prompt_snapshot=true` line per
             warm turn t >= 1 with the same cached_prompt_tokens;
           * no `serial_routed` line, no `continuous_batching_cached_turn action=cold_prefill`
             line (an ungranted cached turn), no batching forward/prefill/snapshot-install
             failure, and at least one `event=batching_admitted` per request, in the window;
           * warm == cold on content, reasoning, finish_reason, prompt_tokens and
             completion_tokens; every cold turn reports cached 0;
           * with --cold-split (SPEC-038 FR-CB10 item 7 v0.3.74, lab build only): every cold turn
             t >= 1 named its warm twin's prefill chunk ends in its key (`~labsplit:`), so it ran
             the warm row's forward shapes, and the serve logged one
             `event=lab_cold_prefill_split` line per such turn;
           * leg (c) shape: every response carries prompt_tokens, cached_prompt_tokens,
             completion_tokens and total_tokens.
         Prints one AC26_SUMMARY line per check group and exits 1 on any failure.
Stdlib only; run with `python3 -I`.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import re
import sys
import time
import urllib.request

QUESTIONS = [
    "Describe how a lighthouse keeper prepares the lamp for the night.",
    "List what the keeper checks after a storm, and why.",
    "Explain how the tide tables change the keeper's schedule.",
    "Summarize the keeper's week in a short paragraph.",
    "Write the log entry for a quiet night.",
    "Describe the supply boat's arrival.",
]
SYSTEM = (
    "You are a careful assistant for a harbor log. Answer in plain prose. "
    + "Harbor notes: tide tables list the morning low at 06:12 and the evening high at 18:47. " * 40
)
USAGE_FIELDS = ("prompt_tokens", "cached_prompt_tokens", "completion_tokens", "total_tokens")
HIT = re.compile(r"event=conv_cache action=hit .*?cached_prompt_tokens=(\d+) prompt_tokens=(\d+).*prompt_snapshot=true")
# A hybrid retained paged-KV entry (Inkling 2) resumes at its reply-end recurrent checkpoint.
HIT_RETAINED = re.compile(r"event=conv_cache action=hit .*?cached_prompt_tokens=(\d+) prompt_tokens=(\d+).* recurrent_checkpoint=(\d+)")
BAD = {
    "serial_routed": re.compile(r"serial_routed"),
    "cold_prefill": re.compile(r"event=continuous_batching_cached_turn action=cold_prefill"),
    "batching_failure": re.compile(r"batching_forward_failed|batching_prefill_failed|prompt_snapshot_install_unavailable"),
}
ADMITTED = re.compile(r"event=batching_admitted")
SPLIT_APPLIED = re.compile(r"event=lab_cold_prefill_split boundaries=(\d+)")


def cold_split_boundaries(prompts: list, cacheds: list, turn: int, reserve_last: bool) -> list:
    """Prefill chunk ends of the warm row's history at `turn` (SPEC-038 FR-CB10 item 7 v0.3.74).

    prompts[j] and cacheds[j] are warm turn j's prompt_tokens and cached_prompt_tokens. Warm turn
    j resumed at cacheds[j] from the state turn j-1's row left there: that row prefilled from
    cacheds[j-1] in chunks, then fed every position from its last prompt token (reserve_last,
    Inkling 2) or its first generated token up to cacheds[j] alone. Walk the resume chain back to
    the turn that prefilled from 0.
    """
    out = set()
    j = turn
    while j > 0 and (cacheds[j] or 0) > 0:
        resume = cacheds[j]
        out.add(resume)
        first_single = max(1, prompts[j - 1] - 1 if reserve_last else prompts[j - 1])
        if first_single < resume:
            out.update(range(first_single, resume + 1))
        j -= 1
    return sorted(out)


def split_spec(boundaries: list) -> str:
    """`A-B,N,...` inclusive ranges, as LabColdPrefillSplit parses them."""
    items, start = [], None
    for i, b in enumerate(boundaries):
        if start is None:
            start = b
        if i + 1 == len(boundaries) or boundaries[i + 1] != b + 1:
            items.append(str(start) if start == b else f"{start}-{b}")
            start = None
    return ",".join(items)


def post(port: int, body: dict, key: str, request_id: str, timeout: float) -> dict:
    request = urllib.request.Request(
        f"http://127.0.0.1:{port}/v1/chat/completions",
        data=json.dumps(body).encode(),
        headers={
            "Content-Type": "application/json",
            "X-Request-ID": request_id,
            "X-MacProvider-Provider-Conversation": key,
        },
        method="POST",
    )
    started = time.monotonic()
    with urllib.request.urlopen(request, timeout=timeout) as response:
        document = json.load(response)
    document["_wall_s"] = time.monotonic() - started
    return document


def summary(document: dict) -> dict:
    choice = document["choices"][0]
    message = choice["message"]
    usage = document.get("usage") or {}
    return {
        "content": message.get("content"),
        "reasoning": message.get("reasoning_content"),
        "finish_reason": choice.get("finish_reason"),
        "usage": {k: usage.get(k) for k in USAGE_FIELDS},
        "usage_keys": sorted(usage),
        "prompt_tokens": usage.get("prompt_tokens"),
        "cached_prompt_tokens": usage.get("cached_prompt_tokens"),
        "completion_tokens": usage.get("completion_tokens"),
        "wall_s": round(document["_wall_s"], 3),
    }


def cmd_run(a) -> int:
    histories = [[{"role": "system", "content": SYSTEM}] for _ in range(a.rows)]
    warm_prompts = [[] for _ in range(a.rows)]
    warm_cacheds = [[] for _ in range(a.rows)]
    turns = []
    for turn in range(a.turns):
        for row in range(a.rows):
            question = QUESTIONS[(row + turn) % len(QUESTIONS)]
            histories[row].append({"role": "user", "content": f"{question} (conversation {row}, turn {turn})"})
        splits = [[] for _ in range(a.rows)]

        def send(row: int, mode: str) -> dict:
            if mode == "warm":
                key = f"conv:{a.run_id}-r{a.rows}-warm-{row}"
            else:
                key = f"conv:{a.run_id}-r{a.rows}-cold-{row}-{turn}"
                if splits[row]:
                    key += "~labsplit:" + split_spec(splits[row])
            body = {"model": a.model, "messages": histories[row], "max_tokens": a.max_tokens,
                    "temperature": 0, "top_p": 1, "stream": False}
            out = summary(post(a.port, body, key, f"{a.run_id}-r{a.rows}-{mode}-{row}-{turn}", a.timeout))
            out["key"] = key
            return out

        results = {}
        for mode in ("warm", "cold"):
            if mode == "cold":
                for row in range(a.rows):
                    warm_prompts[row].append(results["warm"][row]["prompt_tokens"] or 0)
                    warm_cacheds[row].append(results["warm"][row]["cached_prompt_tokens"] or 0)
                    if a.cold_split != "none":
                        splits[row] = cold_split_boundaries(warm_prompts[row], warm_cacheds[row], turn,
                                                            a.cold_split == "inkling")
                    if len(f"conv:{a.run_id}-r{a.rows}-cold-{row}-{turn}~labsplit:{split_spec(splits[row])}".encode()) > 256:
                        raise SystemExit(f"cold key for row {row} turn {turn} exceeds 256 bytes")
            with concurrent.futures.ThreadPoolExecutor(max_workers=a.rows) as pool:
                started = time.monotonic()
                results[mode] = list(pool.map(lambda row: send(row, mode), range(a.rows)))
                results[f"{mode}_wall_s"] = round(time.monotonic() - started, 3)
        for row in range(a.rows):
            results["cold"][row]["cold_split_boundaries"] = splits[row]
            reply = {"role": "assistant", "content": results["warm"][row]["content"] or ""}
            if results["warm"][row]["reasoning"]:
                reply["reasoning_content"] = results["warm"][row]["reasoning"]
            histories[row].append(reply)
        turns.append({"turn": turn, **results})
        print(f"AC26_TURN rows={a.rows} turn={turn} warm_cached={[r['cached_prompt_tokens'] for r in results['warm']]} "
              f"warm_prompt={[r['prompt_tokens'] for r in results['warm']]} cold_cached={[r['cached_prompt_tokens'] for r in results['cold']]} "
              f"cold_split={[(s[0], s[-1], len(s)) if s else None for s in splits]}",
              flush=True)
    json.dump({"schema": "macprovider.inkling2-ac26-leg-a.v1", "run_id": a.run_id, "model": a.model,
               "rows": a.rows, "turns_n": a.turns, "max_tokens": a.max_tokens, "cold_split": a.cold_split,
               "turns": turns},
              open(a.out, "w"), indent=1, sort_keys=True)
    return 0


def cmd_check(a) -> int:
    docs = [json.load(open(p)) for p in a.run]
    log = open(a.serve_err, errors="replace").read().splitlines()
    checks: dict[str, bool] = {}
    notes: dict[str, object] = {}
    tails = set()
    expected_hits = []
    requests = 0
    split_turns = 0
    for d in docs:
        rows = d["rows"]
        for t in d["turns"]:
            for row in range(rows):
                warm, cold = t["warm"][row], t["cold"][row]
                label = f"rows{rows}.row{row}.turn{t['turn']}"
                requests += 2
                checks[f"{label}.warm_equals_cold"] = all(
                    warm[f] == cold[f] for f in ("content", "reasoning", "finish_reason", "prompt_tokens", "completion_tokens"))
                checks[f"{label}.cold_cached_zero"] = cold["cached_prompt_tokens"] == 0
                checks[f"{label}.usage_fields"] = all(
                    isinstance(r["usage"].get(k), int) for r in (warm, cold) for k in USAGE_FIELDS)
                if t["turn"] > 0:
                    prev = d["turns"][t["turn"] - 1]["warm"][row]["prompt_tokens"]
                    cached = warm["cached_prompt_tokens"] or 0
                    tails.add(prev - cached)
                    if a.retained:
                        # The retained entry covers the previous prompt and reply, so the hit
                        # reaches past the previous prompt.
                        checks[f"{label}.warm_cached_covers_previous_prompt"] = cached >= prev
                    checks[f"{label}.warm_cached_positive"] = cached > 0
                    expected_hits.append(cached)
                    if d.get("cold_split", "none") != "none":
                        # A cold turn that did not split compares chunking, not the restore.
                        named = bool(cold.get("cold_split_boundaries")) and "~labsplit:" in (cold.get("key") or "")
                        checks[f"{label}.cold_split_named"] = named or cached == 0
                        split_turns += 1 if named else 0
    notes["generation_prompt_tail"] = sorted(tails)
    if a.retained:
        found = [m for m in (HIT_RETAINED.search(line) for line in log) if m]
        hits = [int(m.group(1)) for m in found]
        checks["snapshot_length.hit_at_checkpoint"] = all(m.group(1) == m.group(3) for m in found)
    else:
        tail_ok = len(tails) == 1 and 0 <= next(iter(tails)) <= a.max_tail
        checks["snapshot_length.one_tail"] = tail_ok
        hits = [int(m.group(1)) for m in (HIT.search(line) for line in log) if m]
    notes["conv_cache_snapshot_hits"] = hits
    checks["snapshot_length.serve_hits_match"] = sorted(hits) == sorted(expected_hits)
    for name, rx in BAD.items():
        n = sum(1 for line in log if rx.search(line))
        notes[name] = n
        checks[f"routing.no_{name}"] = n == 0
    if any(d.get("cold_split", "none") != "none" for d in docs):
        applied = sum(1 for line in log if SPLIT_APPLIED.search(line))
        notes["cold_split_applied"] = applied
        notes["cold_split_turns"] = split_turns
        checks["routing.cold_split_applied"] = applied == split_turns
    admitted = sum(1 for line in log if ADMITTED.search(line))
    notes["batching_admitted"] = admitted
    notes["requests"] = requests
    checks["routing.every_request_admitted"] = admitted >= requests
    failed = sorted(k for k, ok in checks.items() if not ok)
    groups = {}
    for k, ok in checks.items():
        g = k.split(".")[-1] if k.startswith("rows") else k.split(".")[0] + "." + k.split(".")[1]
        groups.setdefault(g, []).append(ok)
    for g, oks in sorted(groups.items()):
        print(f"AC26_SUMMARY {g} {'PASS' if all(oks) else 'FAIL'} {sum(oks)}/{len(oks)}")
    print("AC26_NOTES " + json.dumps(notes, sort_keys=True))
    passed = bool(checks) and not failed
    json.dump({"schema": "macprovider.inkling2-ac26-check.v1", "retained": a.retained, "checks": checks, "failed_checks": failed,
               "notes": notes, "passed": passed}, open(a.out, "w"), indent=1, sort_keys=True)
    print(f"AC26_LEG_A {'PASS' if passed else 'FAIL'} checks={len(checks)} failed={len(failed)} {failed[:6]}")
    return 0 if passed else 1


def main() -> int:
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    r = sub.add_parser("run")
    r.add_argument("--port", type=int, required=True)
    r.add_argument("--model", required=True)
    r.add_argument("--rows", type=int, required=True)
    r.add_argument("--turns", type=int, default=4)
    r.add_argument("--max-tokens", type=int, default=128)
    r.add_argument("--run-id", required=True)
    r.add_argument("--timeout", type=float, default=900)
    r.add_argument("--out", required=True)
    r.add_argument("--cold-split", choices=("none", "inkling", "plain"), default="none",
                   help="cold turns name the warm row's chunk ends (lab build): inkling reserves the last "
                        "prompt token, plain does not")
    c = sub.add_parser("check")
    c.add_argument("--run", action="append", required=True)
    c.add_argument("--serve-err", required=True)
    c.add_argument("--max-tail", type=int, default=16)
    c.add_argument("--retained", action="store_true",
                   help="hybrid retained paged-KV entries (recurrent_checkpoint hits) instead of prompt snapshots")
    c.add_argument("--out", required=True)
    a = p.parse_args()
    return cmd_run(a) if a.cmd == "run" else cmd_check(a)


if __name__ == "__main__":
    sys.exit(main())
