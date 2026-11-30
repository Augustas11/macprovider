# Inkling 2 Mini AC-26 leg (a) on CLI 1.8.304: FAIL (no evidence id)

Studio lab run `20261130T174232Z` (M3 Ultra, 256 GB), released provider CLI
1.8.304 (sha256 `d07321a8…`, CDHash `1e11b585…`, equal to the signed
`pearl-release.json`). Same job as the 1.8.301 attempt (#2530): an isolated
loopback `serve --no-join`, native MTP off, `continuous_batching: on`,
`continuous_batching_cached_turns: true` and the Studio Inkling CB tuple as the
accepted tuple with `cached_turns_accepted: true` (`config.yaml`). Related: #2530.

**Result: AC-26 leg (a) does not pass on 1.8.304.** No `ac26` evidence id
exists, so the v299 Inkling CB entries (`cached_turns_accepted: true`) cannot be
signed. The serve was stopped after 38 min with the probe still undecided.

## What happened

- Identity (`identity-1.8.304.json`): artifact `75509c7f…`, `metallib_sha256`
  `72a2a2d7b761a46ebb8cdab1a87fd29cd2447babe890f1b9d9019efeb8d7cd0f` (unchanged
  from 1.8.301), decode-path digest `22a98d4c…`.
- FR-CB10 self-check (`self-check-inkling.txt`): every measured rung
  conformant with no divergent rows. It granted **6 slots, gain 1.82 at 6**
  (aggregate 49.7 against 27.2 tok/s serial, `verified_k=32`). Gains on the
  ladder: 1.23 at 2, 1.52 at 3, 1.68 at 5, 1.63 at 8, 1.67 at 32.
- The AC-26 probe inside the self-check never decided. Each attempt's warm turn
  now hits the conversation cache (`conv_cache action=hit cached_prompt_tokens=243
  prompt_tokens=256`; on 1.8.301 the cached count was 0). The warm turn then
  fails CB admission with `503 continuous_batching_admission_failed`
  (`inferenceRan: false`), and the self-check logs `cached_turns_deferred
  reason=step_failed`. That repeated on every retry. The error comes from the
  admission catch in `ContinuousBatchScheduler.swift` (the
  `conversationMismatch` or generic branch), so the retained paged-KV sequence
  from turn 0 is not admitted for turn 1. This needs a provider fix and a CLI
  cut before AC-26 can be retried.
- The multi-turn legs never ran, because the job waits for the probe verdict.

## GLM-5.3-Flash uncensored (live, CLI 1.8.304)

`self-check-glm.txt`: the live serve reuses the stored verdict. `/v1/status`
shows `decision=granted`, `served_slots` 4 (signed `policy_ceiling=4`),
`verified_k` 16, policy `self_check_granted_8`, cached turns passed. From the
last full ladder on the same model and metallib, the gain is 1.70 at 4, peaks
at 1.75 at 6, and is 1.66 at the uncapped grant of 8. Native MTP is enabled
under a prompt ceiling: 2952 tokens before the block, 341 after the restart.

## Files

- `config.yaml`: serve config, local paths as `<path>`.
- `identity-1.8.304.json`: `models native-mtp-identity --json` (full artifact hash).
- `self-check-inkling.txt`: CB self-check, probe and conversation-cache lines.
- `self-check-glm.txt`: live GLM self-check lines and `/v1/status` excerpts.
- `job.log`: the job's own log.
