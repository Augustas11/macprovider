#!/usr/bin/env python3
"""#2533 reference: Inkling 2 Mini batched greedy decode on mlx-vlm, same weights and prompts.

usage: mlxvlm_batch_ref.py --model DIR --prompts prompts.json --tools FORK/tools/inkling2_parity
                           --out ref.json [--rows 1,4,8,16] [--decode-tokens 256] [--runs 2]
                           [--prefill-step 512] [--serial-rows 16]

Loads mlx-vlm's Inkling 2 `LanguageModel` on the oQ4e tensors through the fork's
`oq_adapter` (`dump_real_oracle.load_oq`, the #2467 parity reference; nothing is
requantized). For each row count N it takes the first N prompts of prompts.json (equal
length, so no left padding), builds mlx-vlm's batch caches (`_make_cache`: BatchKVCache /
BatchRotatingKVCache / ArraysCache per visit, the caches `BatchGenerator` decodes with),
prefills the N rows together in `--prefill-step` chunks over prompt[:-1], then decodes
greedily from each prompt's last token with mlx-vlm's pipelined loop shape (the next step
is queued with `mx.async_eval` before the current token is read), EOS ignored, exactly
`--decode-tokens` timed tokens per row after 4 untimed warm-up steps:

  aggregate_tps = N * decode_tokens / seconds(timed loop)

`--serial-rows` prompts are also decoded one row at a time (N = 1 each) for per-prompt
tokens; the report carries every row's tokens for the token-parity comparison.
"""
import argparse
import json
import statistics
import sys
import time
from pathlib import Path

WARM_UP = 4


def main():
    parser = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    parser.add_argument("--model", type=Path, required=True)
    parser.add_argument("--prompts", type=Path, required=True)
    parser.add_argument("--tools", type=Path, required=True)
    parser.add_argument("--out", type=Path, required=True)
    parser.add_argument("--rows", default="1,4,8,16")
    parser.add_argument("--decode-tokens", type=int, default=256)
    parser.add_argument("--runs", type=int, default=2)
    parser.add_argument("--prefill-step", type=int, default=512)
    parser.add_argument("--serial-rows", type=int, default=16)
    args = parser.parse_args()

    sys.path.insert(0, str(args.tools.resolve()))
    import mlx.core as mx
    import mlx_vlm
    from dump_real_oracle import load_oq  # noqa: E402
    from mlx_vlm.generate.ar import _make_cache

    model_dir = args.model.expanduser().resolve()
    config = json.loads((model_dir / "config.json").read_text())
    prompts = [p["ids"] for p in json.loads(args.prompts.read_text())["prompts"]]
    if len({len(p) for p in prompts}) != 1:
        sys.exit("prompts must share one length (no left padding)")
    t0 = time.perf_counter()
    language = load_oq(mx, model_dir, config)
    language.eval()
    load_s = time.perf_counter() - t0
    wired = mx.device_info().get("max_recommended_working_set_size")
    if wired:
        mx.set_wired_limit(wired)

    def run(rows_prompts, decode_tokens):
        n = len(rows_prompts)
        cache = _make_cache(language, [0] * n)
        ids = mx.array([p[:-1] for p in rows_prompts], dtype=mx.int32)
        tic = time.perf_counter()
        for start in range(0, ids.shape[1], args.prefill_step):
            out = language(
                ids[:, start : start + args.prefill_step], cache=cache, skip_logits=True, return_hidden=True
            )
            mx.eval(out.hidden_states)
        prefill_s = time.perf_counter() - tic

        def step(y):
            logits = language(y[:, None], cache=cache).logits[:, -1, :]
            return mx.argmax(logits, axis=-1)

        y = mx.array([p[-1] for p in rows_prompts], dtype=mx.int32)
        tokens = [[] for _ in range(n)]
        for _ in range(WARM_UP):
            y = step(y)
            mx.eval(y)
            for r, t in enumerate(y.tolist()):
                tokens[r].append(int(t))
        y_next = step(y)
        mx.async_eval(y_next)
        tic = time.perf_counter()
        for _ in range(decode_tokens):
            y = y_next
            y_next = step(y)
            mx.async_eval(y_next)
            for r, t in enumerate(y.tolist()):
                tokens[r].append(int(t))
        decode_s = time.perf_counter() - tic
        mx.eval(y_next)
        del cache
        mx.clear_cache()
        return {
            "prefill_s": prefill_s,
            "decode_s": decode_s,
            "aggregate_tps": n * decode_tokens / decode_s,
            "tokens": tokens,
        }

    report = {
        "meta": {
            "mlx": mx.__version__,
            "mlx_vlm": getattr(mlx_vlm, "__version__", "?"),
            "model": str(model_dir),
            "load_s": load_s,
            "decode_tokens": args.decode_tokens,
            "warm_up": WARM_UP,
            "prefill_step": args.prefill_step,
            "prompt_tokens": len(prompts[0]),
            "wired_limit": wired,
        },
        "batched": [],
        "serial": [],
    }
    for rows in [int(r) for r in args.rows.split(",")]:
        if rows > len(prompts):
            sys.exit(f"--rows {rows} exceeds the {len(prompts)} prompts")
        samples = [run(prompts[:rows], args.decode_tokens) for _ in range(args.runs)]
        tps = [s["aggregate_tps"] for s in samples]
        cell = {
            "rows": rows,
            "aggregate_tps_runs": tps,
            "aggregate_tps": statistics.median(tps),
            "per_row_tps": statistics.median(tps) / rows,
            "prefill_s": statistics.median(s["prefill_s"] for s in samples),
            "tokens": samples[0]["tokens"],
            "deterministic": all(s["tokens"] == samples[0]["tokens"] for s in samples),
        }
        report["batched"].append(cell)
        print(
            f"VLM_ROW rows={rows} aggregate_tps={cell['aggregate_tps']:.2f} "
            f"per_row_tps={cell['per_row_tps']:.2f} runs={','.join(f'{t:.2f}' for t in tps)} "
            f"deterministic={cell['deterministic']}",
            flush=True,
        )
    for i, prompt in enumerate(prompts[: args.serial_rows]):
        s = run([prompt], args.decode_tokens)
        report["serial"].append({"row": i, "aggregate_tps": s["aggregate_tps"], "tokens": s["tokens"][0]})
    if report["serial"]:
        print(
            f"VLM_SERIAL rows={len(report['serial'])} "
            f"median_tps={statistics.median(r['aggregate_tps'] for r in report['serial']):.2f}",
            flush=True,
        )
    args.out.write_text(json.dumps(report))


if __name__ == "__main__":
    main()
