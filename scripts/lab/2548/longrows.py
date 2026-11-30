#!/usr/bin/env python3
"""#2548 item 9: N concurrent long-prompt rows against a loopback `serve --no-join`.

Each row gets its own ~PROMPT_WORDS-word prompt (distinct seeds, so no shared prefix), all sent
at once with stream=true, temperature 0. Prints one LONGROWS_ROW line per row (TTFT, wall,
completion tokens, error) and LONGROWS_SUMMARY (all-rows wall time, aggregate completion
tokens/s, errors). Exit 1 when any row failed. Standard library only.
"""
import argparse
import http.client
import json
import random
import sys
import threading
import time
import uuid

WORDS = ("river stone market lantern orchard harbor signal meadow copper winter "
         "garden bridge morning valley thunder feather canvas silver shadow mirror").split()


def prompt(seed, words):
    rng = random.Random(seed)
    body = " ".join(rng.choice(WORDS) for _ in range(words))
    return f"Summarize the following notes in three sentences.\n\n{body}"


def run_row(port, model, text, max_tokens, result):
    body = {"model": model, "messages": [{"role": "user", "content": text}], "max_tokens": max_tokens,
            "temperature": 0, "stream": True, "stream_options": {"include_usage": True}}
    t0 = time.perf_counter()
    result.update(ttft=None, completion_tokens=0, error=None)
    conn = http.client.HTTPConnection("127.0.0.1", port, timeout=3600)
    try:
        conn.request("POST", "/v1/chat/completions", body=json.dumps(body).encode(),
                     headers={"Content-Type": "application/json", "Accept": "text/event-stream",
                              "X-Request-ID": uuid.uuid4().hex})
        resp = conn.getresponse()
        if resp.status != 200:
            result["error"] = f"http {resp.status}: {resp.read(500).decode('utf-8', 'replace')}"
            return
        for raw in iter(resp.readline, b""):
            line = raw.decode("utf-8", "replace").strip()
            if not line.startswith("data:"):
                continue
            data = line[5:].strip()
            if data == "[DONE]":
                break
            try:
                chunk = json.loads(data)
            except ValueError:
                continue
            for choice in chunk.get("choices") or []:
                delta = choice.get("delta") or {}
                if result["ttft"] is None and (delta.get("content") or delta.get("reasoning_content")):
                    result["ttft"] = time.perf_counter() - t0
            usage = chunk.get("usage")
            if usage:
                result["completion_tokens"] = usage.get("completion_tokens", 0)
                result["prompt_tokens"] = usage.get("prompt_tokens", 0)
    except (OSError, http.client.HTTPException) as exc:
        result["error"] = f"{type(exc).__name__}: {exc}"
    finally:
        conn.close()
        result["wall"] = time.perf_counter() - t0


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--model", required=True)
    ap.add_argument("--rows", type=int, default=4)
    ap.add_argument("--prompt-words", type=int, default=6000)
    ap.add_argument("--max-tokens", type=int, default=128)
    ap.add_argument("--out", required=True)
    a = ap.parse_args()
    results = [{} for _ in range(a.rows)]
    threads = [threading.Thread(target=run_row, args=(a.port, a.model, prompt(2548 + i, a.prompt_words),
                                                      a.max_tokens, results[i])) for i in range(a.rows)]
    t0 = time.perf_counter()
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    wall = time.perf_counter() - t0
    errors = 0
    for i, r in enumerate(results):
        errors += r.get("error") is not None
        ttft = r.get("ttft")
        print(f"LONGROWS_ROW row={i} prompt_tokens={r.get('prompt_tokens', 0)} completion_tokens={r.get('completion_tokens', 0)} "
              f"ttft_s={'%.2f' % ttft if ttft is not None else 'none'} wall_s={r.get('wall', 0):.2f} error={r.get('error')}")
    tokens = sum(r.get("completion_tokens", 0) for r in results)
    print(f"LONGROWS_SUMMARY rows={a.rows} wall_s={wall:.2f} completion_tokens={tokens} "
          f"aggregate_tps={tokens / wall if wall > 0 else 0:.1f} errors={errors}")
    json.dump({"rows": results, "wall_s": wall, "errors": errors}, open(a.out, "w"), indent=1)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
