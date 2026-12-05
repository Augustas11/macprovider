# GLM-5.3-Flash: long prefill no longer starves other requests (2026-12-05)

Branch `perf/prefill-time-budget`. Commits:

- `4d782be32`: CB scheduler shares decode time with long prefill (1:1,
  `decodeTimeSharePerPrefillTime`) and runs short arrivals first (no wide
  forward when the last chunk times the forward width exceed 2 s or a
  request waits for admission). Includes the lab harness.
- `20dfd5256`: the pump holds a long prompt's next forward (up to 1 s) for
  requests still in runtime preparation (`ContinuousBatchArrivalGauge`).

## Setup

- Mac Studio lab provider, live provider paused for the windows.
- Isolated no-join loopback serve of a local release build, same weights as
  live (`Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2`), the live
  serving config (8 rows, paged KV), native MTP off, greedy decoding,
  `MACPROVIDER_CB_TRACE=1`.
- Harness: `scripts/lab/cb-studio/glm53_prefill_share.py` (cells, `--compare`,
  `--split`); window driver: `scripts/lab/cb-studio/glm53-prefill-share-window.sh`.
- Long prompt: 133.8K-134.2K tokens, cold (no cached prompt tokens). Probe:
  330 prompt tokens, `max_tokens` 1, sent every 5 s until the long prompt's
  first token. Decode row: 512 tokens, already generating when the long
  prompt arrives.
- Window 1 ran main and cand1 back to back; window 2 ran cand2 only, against
  window 1's main outputs and numbers.

## Results

| Metric | main | cand1 (`4d782be32`) | cand2 (`20dfd5256`) |
|---|---|---|---|
| Probe wall during long prefill, median | 20.37 s | 10.81 s | 7.49 s |
| Probe wall during long prefill, p90 | 29.39 s | 16.72 s | 10.01 s |
| Probe wall during long prefill, max | 36.65 s | 20.31 s | 12.69 s |
| Probes sent | 100 | 95 | 95 |
| Decode row tok/s during long prefill | 3.05 | 21.81 | 21.94 |
| Decode row tok/s before long prompt | 41.38 | 41.37 | 41.72 |
| Long prompt TTFT, alone | 400.59 s | 373.38 s | 372.99 s |
| Long prompt TTFT, with decode row | 404.66 s | 384.60 s | 383.78 s |
| Long prompt TTFT, with probes | 504.10 s | 476.13 s | 477.11 s |
| Idle probe median (n=5) | 1.18 s | 1.19 s | 1.19 s |

The long prompt alone gets faster, not slower: single 2K chunks at long
offsets beat 4K wide forwards there (prefill 398.1 s in 33 hops on main,
371.1 s in 65 hops on cand2). The first idle probe after load is 2.8 s on
both candidates; the other four match main at 1.17-1.19 s.

Per-phase split (sum of `hop_prefill` / `hop_decode` trace lines in the cell):

| Cell | main prefill s (hops, max hop) | cand2 prefill s (hops, max hop) | decode s (main / cand2) |
|---|---|---|---|
| long-alone | 398.12 (33, 14.30 s) | 371.11 (65, 9.80 s) | 0.42 / 0.41 |
| long-probes | 510.39 (86, 14.14 s) | 478.17 (158, 9.71 s) | 0.43 / 0.42 |
| long-decode | 393.45 (48, 13.95 s) | 372.91 (67, 6.45 s) | 13.09 / 12.73 |

## Gate

`--compare` main against each candidate: 639 checks, all pass for cand1 and
cand2. Every request's greedy content, reasoning, finish reason and
completion and prompt token counts are identical to main; every probe equals
the idle probe; no request reused cached prompt tokens.

Planted defect: one character of the decode row's reasoning changed in a copy
of cand1's real `long-decode` output; `--compare` failed
`long-decode.decode.identical_output` and exited 1.

## Remaining cause

A probe still waits for the forward in flight when it arrives (single chunks
of 5-10 s at 100K+ offsets), then for its own prefill. Shorter forwards at
long offsets would cut that further.
