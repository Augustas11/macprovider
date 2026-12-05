# GLM-5.3-Flash: long prefill no longer starves other requests (2026-12-05)

Branch `perf/prefill-time-budget`. The measured candidate (cand4) is the
scheduler at `0edf45342`:

- `8891c98d6`: CB scheduler shares decode time with long prefill and runs
  short arrivals first.
- `3232f649d`: the pump holds a long prompt's next forward (up to 1 s) for
  requests still in runtime preparation (`ContinuousBatchArrivalGauge`).
- `6fee131eb`: audit rework. GLM pagedMLA only
  (`schedulerPrefillTimeShare`), decode share 1/2 of each prefill turn's
  time (`decodeSharePerPrefillTime{Numerator,Denominator}`, capped at 30 s),
  leak-free arrival gauge, no preparation hold while a row decodes.
- `0edf45342`: external-audit LOWs. The preparation hold also needs a free
  row slot; a short arrival leads only below prompt offset 4096.

`9f7ed6219` changes only the lab harness (it records SSE error events).

## Setup

- Mac Studio lab provider, live provider paused for the window (16:13 to
  17:14 local, 61 min, one window, main and cand4 back to back).
- Isolated no-join loopback serve of a local release build, same weights as
  live (`Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2`), the live
  serving config (8 rows, paged KV), native MTP off, greedy decoding,
  `MACPROVIDER_CB_TRACE=1`.
- Identities (SHA-256 prefix): main binary `253de82d`, cand4 binary
  `b84dca84`, metallib `72a2a2d7` (the live one) for both.
- Harness: `scripts/lab/cb-studio/glm53_prefill_share.py` (cells, `--compare`,
  `--split`); window driver: `scripts/lab/cb-studio/glm53-prefill-share-window.sh`.
- Cells, all cold (no cached prompt tokens):
  - `idle-probe`: 5 probes (330 prompt tokens, `max_tokens` 1) on an idle
    serve.
  - `long-alone-16k`, `long-alone-64k`, `long-alone`: one prompt of 16.0K,
    65.7K and 133.9K tokens alone, `max_tokens` 16.
  - `long-probes`: the 133.8K prompt, and a probe every 5 s until its first
    token.
  - `sustained-decode`: 4 rows each generating 8192 tokens; the 134.1K prompt
    arrives once every row is streaming.

## Results

| Metric | main | cand4 |
|---|---|---|
| Probe wall during long prefill, median | 20.37 s | 7.49 s |
| Probe wall during long prefill, p90 | 29.39 s | 10.02 s |
| Probe wall during long prefill, max | 36.65 s | 13.60 s |
| Probes sent | 100 | 95 |
| 4 decoding rows, tok/s each during long prefill | 2.38-2.44 | 6.37-6.59 |
| 4 decoding rows, tok/s sum during long prefill | 9.68 | 25.90 |
| 4 decoding rows, tok/s sum before the long prompt | 57.6 | 57.4 |
| Long prompt TTFT with 4 decoding rows | 432.92 s | 605.92 s |
| TTFT alone, 16.0K prompt | 41.42 s | 42.02 s |
| TTFT alone, 65.7K prompt | 173.12 s | 174.56 s |
| TTFT alone, 133.9K prompt | 400.59 s | 371.33 s |
| TTFT, 133.8K prompt with probes | 504.10 s | 477.00 s |
| Idle probe median (n=5) | 1.18 s | 1.19 s |

Costs:

- With rows decoding, the long prompt gives the rows half of each prefill
  turn's time, so its TTFT grows by that share: 432.9 s to 605.9 s with 4
  rows at 8K output. The prefill work itself is unchanged (376.1 s and
  376.3 s in 70 hops on both builds).
- Alone, at 16K and 64K, TTFT is 0.6 s (1.4%) and 1.4 s (0.8%) longer: cand4
  takes the 4096-token wide forward only while one measured chunk times the
  forward width stays at most 2 s (and, before any measurement, only below
  offset 4096), so these prompts run more 2048-token hops (7 and 32 instead
  of 4 and 17). At 134K the single chunks win: 398.1 s in 33 hops on main,
  370.9 s in 65 hops on cand4, and the longest hop drops from 14.3 s to 9.7 s.
- The first idle probe after load is 3.2 s on cand4; the other four take
  1.18-1.19 s, as main's do.

Production limits (from the deployed configuration, no hosts named): the
edge proxy's read timeout of 1000 s is the effective wall for a
non-streaming request (gateway non-streaming and coordinator limits are 3600
to 3660 s); the gateway's streaming first-token limit is 300 s. The 134K
prompt already exceeds 300 s to first token on main alone (400.6 s), so the
share does not move that boundary; its worst measured TTFT (605.9 s with 4
rows decoding 8K tokens each) stays under the 1000 s non-streaming wall.

Per-phase split (sum of `hop_prefill` / `hop_decode` trace lines in the cell):

| Cell | main prefill s (hops, max hop) | cand4 prefill s (hops, max hop) | decode s (main / cand4) |
|---|---|---|---|
| long-alone-16k | 40.30 (4, 10.36 s) | 40.66 (7, 9.61 s) | 0.38 / 0.38 |
| long-alone-64k | 172.92 (17, 11.04 s) | 174.36 (32, 9.59 s) | 0.39 / 0.39 |
| long-alone | 398.12 (33, 14.30 s) | 370.94 (65, 9.72 s) | 0.42 / 0.41 |
| long-probes | 510.39 (86, 14.14 s) | 478.07 (156, 9.71 s) | 0.43 / 0.42 |
| sustained-decode | 376.07 (70, 6.46 s) | 376.27 (70, 6.47 s) | 475.48 / 475.07 |

## Main cells reused from the first window

In this window the main build's five idle probes and its `long-alone` and
`long-probes` requests were refused at enqueue. Each request ID was
`<build>-<cell>-<n>`, and the first window of the day had already used the same
IDs on the same main binary. The provider records every request ID it has run,
across restarts (SPEC-038 AC-25), so it refused these as duplicates. The SSE
stream had already started, so the refusal came as an `error` event followed
by `[DONE]`; the harness then dropped events without `choices`, so the
responses looked empty. All seven refused requests, and only those, log
`sch_enqueued waiting=0`. Every other request ID in the window was new, and
those requests served normally, including all of cand4's.

The main binary (`253de82d`), prompts (seeded by cell name) and weights are
the same as in the first window, so the main `idle-probe`, `long-alone` and
`long-probes` rows above are that window's outputs; the other main rows are
from this window. The harness now records SSE error events, which fail the
gate, and the window driver adds the window timestamp to every request ID.

## Gate

`--compare` main against cand4: 672 checks, all pass. Every request's greedy
content, reasoning, finish reason and completion and prompt token counts are
identical to main, including all four 8192-token sustained-decode rows; every
probe equals the idle probe; no request reused cached prompt tokens.

Planted defect: one character of sustained-decode row 2 changed in a copy of
cand4's real output; `--compare` failed
`sustained-decode.row-2.identical_output` and exited 1.

Live check after restore: one request through the production gateway
returned `200` with 179 prompt and 9 completion tokens, and the Studio
provider logged the matching receipt.

## Remaining cause

A probe still waits for the forward in flight when it arrives (single 2048
chunks of 6-10 s at 100K+ offsets), then for its own prefill. Shorter
forwards at long offsets would cut that further.
