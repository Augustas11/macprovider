#!/usr/bin/env python3
"""Inkling 2 cached-turn lab client (stdlib only). Runs ON THE STUDIO against one loopback serve
with MACPROVIDER_LAB_TOKEN_CAPTURE on (lab-harness build), so output token ids are exact.

  ttft   --convs N: per conversation, turn 1 (non-streamed, warm key) then turn 2 streamed:
         warm (the same key: a cached turn) and cold (a fresh key: full re-prefill), order
         alternating per conversation, for TTFT. Turn 1's reasoning rides on the assistant turn
         (SPEC-018-R011), so warm and cold render one prompt. With --cold-split inkling|plain a
         third request, coldref (fresh key, lab build), names the warm row's prefill chunk ends
         (`~labsplit:`, SPEC-038 FR-CB10 item 7 v0.3.74) and is the token-parity reference.
         Records TTFT, prompt/cached tokens, request ids.
  conv   --convs N --turns T: keyed short conversations, one request at a time, streamed;
         per request TTFT, decode tok/s, cached tokens and the native-MTP counter delta.
         Prompts stay under the native-MTP self-check prompt ceiling.
  check-ttft  RUN.json CAPTURE.jsonl: warm == coldref token ids (cold without --cold-split),
         warm cached > 0, cold and coldref cached 0; median TTFT warm vs cold.
  check-mtp   --ord RUN.json --ord-capture CAP --nat RUN.json --nat-capture CAP: token ids equal
         request by request (greedy parity), native ran (proposed > 0) on keyed rows, median
         decode tok/s native vs ordinary on misses and on hits.
Each check prints ICT_SUMMARY lines and exits 1 on a failed gate.
"""
import argparse
import http.client
import json
import statistics
import sys
import time

sys.path.insert(0, __import__("os").path.dirname(__import__("os").path.abspath(__file__)))
from ac26probe import cold_split_boundaries, split_spec  # noqa: E402

COUNTERS = ("proposed_tokens", "accepted_tokens", "rejected_tokens", "committed_tokens",
            "target_forwards", "mtp_forwards")
SYSTEM = ("You are a careful assistant for a harbor log. Answer in plain prose. "
          + "Harbor notes: tide tables list the morning low at 06:12 and the evening high at 18:47. " * 40)
QUESTIONS = [
    "Describe how a lighthouse keeper prepares the lamp for the night.",
    "List what the keeper checks after a storm, and why.",
    "Explain how the tide tables change the keeper's schedule.",
    "Summarize the keeper's week in a short paragraph.",
]
SHORT = [
    "Name three things a lighthouse keeper checks each evening.",
    "Which of those matters most in fog?",
    "Say that again in one sentence.",
]


def status(port):
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=10)
    try:
        conn.request("GET", "/v1/status")
        r = conn.getresponse()
        return json.loads(r.read()) if r.status == 200 else None
    except (OSError, ValueError, http.client.HTTPException):
        return None
    finally:
        conn.close()


def request(port, model, messages, key, rid, max_tokens, stream, timeout=1800, cache_only=False):
    body = {"model": model, "messages": messages, "max_tokens": max_tokens, "temperature": 0, "top_p": 1,
            "stream": stream}
    if stream:
        body["stream_options"] = {"include_usage": True}
    out = {"request_id": rid, "key": key, "error": None, "finish": None, "usage": None, "content": "", "reasoning": ""}
    t0 = time.perf_counter()
    t_first = t_last = None
    chunks = 0
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=timeout)
    try:
        headers = {"Content-Type": "application/json", "X-Request-ID": rid,
                   "X-MacProvider-Provider-Conversation": key}
        if cache_only:
            headers["X-MacProvider-Provider-Conversation-Cache-Only"] = "1"
        conn.request("POST", "/v1/chat/completions", body=json.dumps(body).encode(),
                     headers=headers)
        resp = conn.getresponse()
        if resp.status != 200:
            out["error"] = f"http {resp.status}: {resp.read(2000).decode('utf-8', 'replace')}"
        elif not stream:
            doc = json.loads(resp.read())
            choice = doc["choices"][0]
            out["content"] = choice["message"].get("content") or ""
            out["reasoning"] = choice["message"].get("reasoning_content") or ""
            out["finish"] = choice.get("finish_reason")
            out["usage"] = doc.get("usage")
        else:
            for raw in iter(resp.readline, b""):
                line = raw.decode("utf-8", "replace").rstrip("\r\n")
                if not line.startswith("data:"):
                    continue
                payload = line[5:].strip()
                if payload == "[DONE]":
                    break
                now = time.perf_counter()
                obj = json.loads(payload)
                if "error" in obj:
                    out["error"] = json.dumps(obj["error"])[:600]
                    continue
                if obj.get("usage"):
                    out["usage"] = obj["usage"]
                for choice in obj.get("choices") or []:
                    delta = choice.get("delta") or {}
                    text = (delta.get("content") or "") + (delta.get("reasoning_content") or "")
                    if text:
                        t_first = now if t_first is None else t_first
                        t_last = now
                        chunks += 1
                        out["content"] += delta.get("content") or ""
                        out["reasoning"] += delta.get("reasoning_content") or ""
                    if choice.get("finish_reason"):
                        out["finish"] = choice["finish_reason"]
    except (OSError, ValueError, http.client.HTTPException) as exc:
        out["error"] = f"{type(exc).__name__}: {exc}"
    finally:
        conn.close()
    usage = out["usage"] or {}
    ct = usage.get("completion_tokens")
    out["prompt_tokens"] = usage.get("prompt_tokens")
    out["cached_prompt_tokens"] = usage.get("cached_prompt_tokens")
    out["completion_tokens"] = ct
    out["wall_s"] = round(time.perf_counter() - t0, 3)
    out["ttft_ms"] = round((t_first - t0) * 1000, 1) if t_first is not None else None
    span = (t_last - t_first) if (t_first is not None and t_last is not None) else 0
    out["decode_tps"] = round((ct - 1) / span, 2) if ct and ct > 1 and span > 0 else None
    return out


def nm_delta(before, after):
    b = (before or {}).get("native_mtp") or {}
    a = (after or {}).get("native_mtp") or {}
    d = {k: (a.get(k) or 0) - (b.get(k) or 0) for k in COUNTERS}
    d["enabled"] = a.get("enabled")
    return d


def cmd_ttft(a):
    rows = []
    for i in range(a.convs):
        warm_key = f"conv:{a.run_id}-ttft-{i}"
        first = [{"role": "system", "content": SYSTEM}, {"role": "user", "content": QUESTIONS[i % len(QUESTIONS)]}]
        t1 = request(a.port, a.model, first, warm_key, f"{a.run_id}-ttft-{i}-t1", a.max_tokens, False)
        reply = {"role": "assistant", "content": t1["content"]}
        if t1["reasoning"]:
            reply["reasoning_content"] = t1["reasoning"]
        second = first + [reply, {"role": "user", "content": QUESTIONS[(i + 1) % len(QUESTIONS)]}]
        order = ("warm", "cold") if i % 2 == 0 else ("cold", "warm")
        turn2 = {}
        for mode in order:
            key = warm_key if mode == "warm" else f"conv:{a.run_id}-ttft-{i}-cold"
            turn2[mode] = request(a.port, a.model, second, key, f"{a.run_id}-ttft-{i}-t2{mode}", a.max_tokens, True)
        split = []
        if a.cold_split != "none":
            split = cold_split_boundaries([t1["prompt_tokens"] or 0, turn2["warm"]["prompt_tokens"] or 0],
                                          [0, turn2["warm"]["cached_prompt_tokens"] or 0], 1,
                                          a.cold_split == "inkling")
            key = f"conv:{a.run_id}-ttft-{i}-coldref" + (f"~labsplit:{split_spec(split)}" if split else "")
            turn2["coldref"] = request(a.port, a.model, second, key, f"{a.run_id}-ttft-{i}-t2coldref",
                                       a.max_tokens, True)
            turn2["coldref"]["cold_split_boundaries"] = split
        rows.append({"conv": i, "turn1": t1, "order": list(order), **turn2})
        print(f"ICT_TTFT conv={i} order={'/'.join(order)} warm_ttft_ms={turn2['warm']['ttft_ms']} "
              f"cold_ttft_ms={turn2['cold']['ttft_ms']} warm_cached={turn2['warm']['cached_prompt_tokens']} "
              f"prompt={turn2['warm']['prompt_tokens']} cold_split={(split[0], split[-1], len(split)) if split else None} "
              f"errors={[turn2[m]['error'] for m in turn2 if turn2[m]['error']]}",
              flush=True)
    json.dump({"schema": "macprovider.inkling2-cached-turn-ttft.v1", "run_id": a.run_id, "rows": rows,
               "max_tokens": a.max_tokens, "cold_split": a.cold_split}, open(a.out, "w"), indent=1, sort_keys=True)


def cmd_conv(a):
    rows = []
    for c in range(a.convs):
        key = f"conv:{a.run_id}-conv-{c}"
        history = []
        for t in range(a.turns):
            history.append({"role": "user", "content": f"{SHORT[t % len(SHORT)]} (log {c})"})
            name = f"conv{c}-turn{t}"
            before = status(a.port)
            r = request(a.port, a.model, history, key, f"{a.tag}-{name}", a.max_tokens, True, cache_only=True)
            after = status(a.port)
            r["name"] = name
            r["native_mtp"] = nm_delta(before, after)
            rows.append(r)
            history.append({"role": "assistant", "content": r["content"]})
            print(f"ICT_CONV serve={a.tag} {name} prompt={r['prompt_tokens']} cached={r['cached_prompt_tokens']} "
                  f"tokens={r['completion_tokens']} ttft_ms={r['ttft_ms']} decode_tps={r['decode_tps']} "
                  f"proposed={r['native_mtp']['proposed_tokens']} accepted={r['native_mtp']['accepted_tokens']} "
                  f"error={r['error']}", flush=True)
    json.dump({"schema": "macprovider.inkling2-cached-turn-conv.v1", "serve": a.tag, "rows": rows,
               "max_tokens": a.max_tokens, "native_mtp_status_after": (status(a.port) or {}).get("native_mtp")},
              open(a.out, "w"), indent=1, sort_keys=True)


def captures(path):
    out = {}
    for line in open(path):
        line = line.strip()
        if line:
            rec = json.loads(line)
            out[rec.get("request_id")] = rec.get("output_token_ids")
    return out


def med(xs):
    xs = [x for x in xs if x is not None]
    return round(statistics.median(xs), 2) if xs else None


def cmd_check_ttft(a):
    doc = json.load(open(a.run))
    cap = captures(a.capture)
    split_mode = doc.get("cold_split", "none") != "none"
    ok, warm_ttft, cold_ttft, parity = True, [], [], []
    for r in doc["rows"]:
        w, c = r["warm"], r["cold"]
        # The parity reference runs the warm row's forward shapes (coldref); the plain cold turn
        # is the TTFT baseline only.
        ref = r.get("coldref") if split_mode else c
        ids_w = cap.get(w["request_id"])
        ids_r = cap.get(ref["request_id"]) if ref else None
        same = ids_w is not None and ids_w == ids_r
        parity.append(same)
        good = (ref is not None and not w["error"] and not c["error"] and not ref["error"] and same
                and (w["cached_prompt_tokens"] or 0) > 0 and c["cached_prompt_tokens"] == 0
                and ref["cached_prompt_tokens"] == 0 and w["content"] == ref["content"]
                and w.get("reasoning", "") == ref.get("reasoning", "")
                and w["prompt_tokens"] == ref["prompt_tokens"]
                and (not split_mode or bool(ref.get("cold_split_boundaries"))))
        ok &= good
        warm_ttft.append(w["ttft_ms"]); cold_ttft.append(c["ttft_ms"])
        print(f"ICT_TTFT_ROW conv={r['conv']} prompt={w['prompt_tokens']} cached={w['cached_prompt_tokens']} "
              f"warm_ttft_ms={w['ttft_ms']} cold_ttft_ms={c['ttft_ms']} token_parity={same} "
              f"reference={'coldref' if split_mode else 'cold'} tokens={len(ids_w or [])} {'PASS' if good else 'FAIL'}")
    mw, mc = med(warm_ttft), med(cold_ttft)
    print(f"ICT_SUMMARY TTFT {'PASS' if ok else 'FAIL'} convs={len(doc['rows'])} parity={sum(parity)}/{len(parity)} "
          f"median_warm_ttft_ms={mw} median_cold_ttft_ms={mc} speedup={round(mc / mw, 2) if mw and mc else None}")
    json.dump({"passed": ok, "median_warm_ttft_ms": mw, "median_cold_ttft_ms": mc, "parity": parity},
              open(a.out, "w"), indent=1, sort_keys=True)
    return 0 if ok else 1


def cmd_check_mtp(a):
    ord_doc, nat_doc = json.load(open(a.ord)), json.load(open(a.nat))
    ord_cap, nat_cap = captures(a.ord_capture), captures(a.nat_capture)
    ordr = {r["name"]: r for r in ord_doc["rows"]}
    ok, parity, rows = True, [], []
    for n in nat_doc["rows"]:
        o = ordr.get(n["name"])
        ids_n, ids_o = nat_cap.get(n["request_id"]), ord_cap.get(o["request_id"]) if o else None
        same = ids_n is not None and ids_n == ids_o
        parity.append(same)
        hit = (n["cached_prompt_tokens"] or 0) > 0
        native = n["native_mtp"]["proposed_tokens"] > 0
        ok &= same and not n["error"] and not (o or {}).get("error")
        rows.append({"name": n["name"], "hit": hit, "native": native, "parity": same,
                     "nat_tps": n["decode_tps"], "ord_tps": (o or {}).get("decode_tps"),
                     "proposed": n["native_mtp"]["proposed_tokens"], "accepted": n["native_mtp"]["accepted_tokens"]})
        print(f"ICT_MTP_ROW {n['name']} prompt={n['prompt_tokens']} cached={n['cached_prompt_tokens']} native={native} "
              f"proposed={n['native_mtp']['proposed_tokens']} accepted={n['native_mtp']['accepted_tokens']} "
              f"nat_tps={n['decode_tps']} ord_tps={(o or {}).get('decode_tps')} token_parity={same}")
    native_rows = [r for r in rows if r["native"]]
    ok &= bool(native_rows)
    out = {"passed": ok, "parity": f"{sum(parity)}/{len(parity)}", "rows": rows}
    for label, sel in (("miss", lambda r: not r["hit"]), ("hit", lambda r: r["hit"])):
        sub = [r for r in rows if sel(r)]
        mn, mo = med([r["nat_tps"] for r in sub]), med([r["ord_tps"] for r in sub])
        out[label] = {"n": len(sub), "native_rows": sum(r["native"] for r in sub), "median_nat_tps": mn,
                      "median_ord_tps": mo, "ratio": round(mn / mo, 3) if mn and mo else None}
        acc = sum(r["accepted"] for r in sub); prop = sum(r["proposed"] for r in sub)
        out[label]["acceptance"] = round(acc / prop, 3) if prop else None
        print(f"ICT_SUMMARY MTP_{label.upper()} rows={len(sub)} native_rows={out[label]['native_rows']} "
              f"median_nat_tps={mn} median_ord_tps={mo} ratio={out[label]['ratio']} acceptance={out[label]['acceptance']}")
    print(f"ICT_SUMMARY MTP {'PASS' if ok else 'FAIL'} parity={out['parity']} native_rows={len(native_rows)}/{len(rows)}")
    json.dump(out, open(a.out, "w"), indent=1, sort_keys=True)
    return 0 if ok else 1


def main():
    p = argparse.ArgumentParser()
    sub = p.add_subparsers(dest="cmd", required=True)
    t = sub.add_parser("ttft")
    c = sub.add_parser("conv")
    for x in (t, c):
        x.add_argument("--port", type=int, required=True)
        x.add_argument("--model", required=True)
        x.add_argument("--run-id", required=True)
        x.add_argument("--convs", type=int, default=3)
        x.add_argument("--out", required=True)
    t.add_argument("--max-tokens", type=int, default=128)
    t.add_argument("--cold-split", choices=("none", "inkling", "plain"), default="none")
    c.add_argument("--max-tokens", type=int, default=48)
    c.add_argument("--turns", type=int, default=3)
    c.add_argument("--tag", required=True)
    ct = sub.add_parser("check-ttft")
    ct.add_argument("--run", required=True)
    ct.add_argument("--capture", required=True)
    ct.add_argument("--out", required=True)
    cm = sub.add_parser("check-mtp")
    for n in ("ord", "ord-capture", "nat", "nat-capture", "out"):
        cm.add_argument(f"--{n}", required=True)
    a = p.parse_args()
    return {"ttft": cmd_ttft, "conv": cmd_conv, "check-ttft": cmd_check_ttft, "check-mtp": cmd_check_mtp}[a.cmd](a) or 0


if __name__ == "__main__":
    sys.exit(main())
