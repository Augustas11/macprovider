# Inkling 2 Mini cached turns: AC-26 leg (a) rerun on the fix build: FAIL (no `ac26` evidence id)

Studio lab run `20261130T234536Z` (M3 Ultra, 256 GB). Lab build of branch
`campaign/inkling-cached-turns` at `0478a7c93`: CLI 1.8.304 labeled, sha256
`98d5cb5927dfbac1…`, metallib `fbc2f1e06ff8f086…`, decode-path digest
`f14c05f73d80d915…`. This is the same AC-26 job as
`../inkling2-ac26-1.8.304-2026-12-01/`: an isolated loopback `serve --no-join`
with `continuous_batching: on`, `continuous_batching_cached_turns: true` and the
Inkling CB tuple accepted. Related: #2530.

**Result: the 503 is gone, and AC-26 leg (a) still fails, on greedy parity.**
No `ac26` evidence id exists, so the v299 Inkling CB entries
(`cached_turns_accepted: true`) are not signed.

## What the fix changed

On 1.8.304 the warm turn hit the conversation cache. It then failed CB
admission with `503 continuous_batching_admission_failed`, because the keyed
row's hybrid flag was read from Inkling's per-visit `CacheList` (false). The
paged backend uses the flat layout (hybrid), so no reply-end recurrent
checkpoint was taken. With the flag read from `PagedKVInkling2Layout.flattened`,
the same probe shows:

```
event=conv_cache action=hit cached_prompt_tokens=243 prompt_tokens=256 lcp=243 trim_by=0 recurrent_checkpoint=243
event=cb_self_check action=cached_turns_probe result=failed cached_tokens=243 batched=true parity=true
event=cb_self_check action=cached_turns_decided result=failed
```

The warm turn is admitted, batched and resumed from the checkpoint at 243,
with no admission failure.

## Why the probe fails

The greedy warm tokens differ from the cold tokens at output index 5, which is
inside the reasoning span. Token capture:

- warm: `200001 200008 371 150409 150008 150103 …`
- cold: `… 150008 151089 …`

Reference check: an mlx-vlm run of the same cached-continuation shape against a
cold prefill (16 tokens, prefill step 512) gave `identical=7/8`, with one
conversation diverging at index 9. Exact warm == cold equality is therefore not
guaranteed for Inkling 2 even on the reference runtime. The most likely cause
is the prefill partition: a warm row resumes chunking at 243, while a cold row
starts at 0.

## Consequences

- Production stays cold. A failed probe sets the self-check to false, so every
  Inkling hit takes the FR-CB10 cold fallback and reports 0 cached tokens. Before
  the fix, the same hit was a 503 whenever cached turns were accepted.
- The turn-2 TTFT cached-vs-cold numbers from this run are not a measurement of
  cached turns. All hits fell back cold, and the warm key restores reasoning
  server-side, so warm and cold prompts differ. Medians were 1440 ms warm and
  1330 ms cold (5 conversations, `cached=0` on every row).
- Native MTP: the lab native serve ran no native rows (0 of 9 proposed). Tokens
  matched ordinary on 9 of 9; decode was 49.76 against 49.36 tok/s, all ordinary.
- CB self-check on the same build: conformant at every rung, 6 slots granted,
  `verified_k=32`.
