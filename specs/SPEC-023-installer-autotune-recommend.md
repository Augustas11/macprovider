# SPEC-023 — Installer-Integrated Autotune Recommend

version: v0.22.61
status: LOCKED
owner: operator (a11)
last-locked: 2026-10-02
lockstep: SPEC-005 v0.6.9 (SPEC-005-R011 money-table owner; SPEC-005-R013 price-change invariants). CONFORMANCE `depends_on` does not list SPEC-005; the lockstep is recorded in prose only, avoiding a dependency cycle (SPEC-005 likewise does not list SPEC-023 in its `depends_on`).

## Change log

- **v0.22.61 (2026-12-05)** — One-release intake. §16.3: a new key MAY be
  listed and promoted to `recommendable` in the same release; the "listed in
  a prior release" promotion condition is removed. A `listed` row cannot
  serve buyers (the provider refuses to start a non-recommendable row), so
  no evidence accrues while a key is only listed, and the listed-dwell knob
  was already removed in v0.22.25. §16.8 rule 1 adds the action
  `admit_recommendable` for a key that was absent from the previous release
  or `candidate` in it and is `recommendable` in this one; a key `blocked`
  in the previous release is excluded and is admitted as `listed` first. Its entry carries the full `admit_listed`
  half (signals, `admission_clause`, `fit_clause`, `coldstart_slot_used`,
  the observation envelope, and `pool_proven_evidence` in v2, all validated
  as for `admit_listed`) AND the full `promotion` object (validated as for
  `promote_recommendable`); `listed_since` is `null` and `operator_decision`
  is `promoted`. A `listed` key still takes `promote_recommendable`
  unchanged, and a key that skips the ladder with only half the record
  fails closed, as does `admit_recommendable` for a previously `blocked` key
  or one whose previous status the generator cannot prove. Demotion and
  blocking are unchanged. Schema:
  `macprovider.intake-decision.v1` and `.v2` widen the `action` enum in
  place; no field is added. AC-CAT-12, AC-CAT-21 and §16.9 graduation
  follow.

- **v0.22.60 (2026-12-04)** — #2636, §3.3.2 rule 3: a class-priced policy
  entry MAY carry `operator_rates`, an operator-set price that replaces its
  class rates. Uncensored builds with no OpenRouter market use it, so they no
  longer follow their base model's price. The policy version is unchanged: the
  field is additive and optional.

- **v0.22.59 (2026-12-01)** — #2548, every Mac serves its best earning
  output. §4 and R023: `raw_score` multiplies by `cb_gain`, the measured
  aggregate gain of this Mac's newest current-probe SPEC-038 FR-CB10 grant
  for the row's `model_sha256` on its hardware class, clamped to its
  granted slots (1.0 for a refusal; an unmeasured row takes the median
  current-probe granted gain, at least 1.0). §5 Stagger: the inputs key
  carries the `cb_gain` values. §3.1: non-Ultra
  chips are tiered by published memory bandwidth, so M1/M2 Max and M4/M5 Pro
  reach tier A; no chip's tier goes down. §4.1: the 16 GB RAM-class demotion
  of the 3B onboarding SKU is removed (AC-41, AC-42 rewritten); the score
  decides. R009/R018 planned rows: with unknown KV geometry the rows open to
  one per 512 MiB of `usable_kv_bytes` (from `min_ram_gb` plus the safety
  margin), at least 1 and at most 8 (3 on 8 GB), when that leaves room, the
  M1/M2 non-Ultra 5-row cap is removed (SPEC-038 v0.3.75), and the paged-KV
  pool covers `max(context + (rows − 1) × min(context, 4000), usable_kv_bytes
  / kv_bytes_per_token)`; the MLX memory admission check bounds concurrent
  rows. A warm member's `usable_kv_bytes` is what is left after its own and
  the boot model's weights; an unknown size keeps the row promise. Conversation-cache retention still reserves only the promised pool
  `context + (rows − 1) × min(context, 4000)`, never the memory-sized pool,
  so a larger pool does not take its retention. §5 step 5: the upgrade guard's CB half applies only to a challenger
  whose CB is not default-on; an unverified CB policy blocks no switch. The
  coordinator's slot ceiling is 32 (SPEC-002
  v1.6.45).

- **v0.22.58 (2026-11-30)** — §3.3.2 rule 3: `qwen/qwen3-8b` is a mapped
  key again and is held at its current rate while OpenRouter does not list
  it. A derived row is only for a variant or exact alias of a mapped model,
  so Qwen3-8B no longer derives from Llama 3.1 8B. Policy version
  `openrouter-market-feeds-v0.22.58`.

- **v0.22.57 (2026-11-30)** — §3.3.2 rules 1, 2, 3 and 4, AC-MKT-1, -6,
  -12 and -18, §4.1 and AC-41. Rule 4: a mapped key outside the demand
  cohort is repriced only with at least 3 distinct liquid providers; with
  fewer it is held at its current rate. Cohort keys keep the policy quorum.
  Rule 1: a held key's demand row and every derived key's demand row take
  rank `null` and `min(current demand_weight, the demand_weight of the
  lowest-ranked cohort key)`, so a key with no signal never outweighs a
  ranked one. Rule 2: published non-null demand ranks are unique, ingest
  checks both `demand_weight` and `rank` of every recommendable key, and
  `verify --market-peg-dir <evidence dir> --previous-release-dir <dir>`
  replays the market peg against the previous release. The bind sidecar is
  archived with the release's evidence under `docs/research/`, not in the
  signed catalog directory. A market-pegged `generate` after the first
  artifact-bound release requires the previous release. A derived row's
  `model_id` may not normalize to a mapped key. §4.1 and AC-41 no longer
  claim the small-dense rows pay equal rates: the rule holds whatever the
  rate card prices them at. The snapshot field is
  `source.fetch_metadata.mapped_models_not_listed`.

- **v0.22.56 (2026-11-30)** — §3.3.2 rules 1, 2, 3, 4, 5a and 8, AC-MKT-1,
  -3, -12, -15: a held key is now an explicit entry at its exact current
  rate. Compute emits it in the rate-card proposal's new `held` bucket
  (proposal schema 3) with `proposed_rates` equal to its current row, and
  its demand row keeps its current weight and rank. Rule 2 named ingest
  accepts a held row only when the published row equals that rate and,
  given a previous release, equals the previous release's row and demand
  weight. A key blocked for any other reason still stops ingest. The
  policy gains `derived_rate_rows`: a variant or alias with no market of
  its own bills at its mapped base's proposed rates, and ingest checks
  that. Snapshot schema 7 records the mapped keys that the OpenRouter
  `/models` catalog does not list in `source.fetch_metadata.mapped_models_not_listed`.
  A snapshot that neither prices nor names a mapped key fails validation,
  so a key cannot drop out by being stripped from the snapshot. Rule 8's
  `default` candidates are the mapped rows, held ones at their held rate.
  Before this, a single held key blocked every market-pegged release.
  This version also carries the outside-cohort pricing first drafted on
  the same day: §3.3.2 rules 1, 3 and 4: a mapped
    recommendable key outside the top-N demand cohort is priced from its own
    `/models/{id}/endpoints` quotes with the same liquidity filter, lower
    median and own-listing exclusion as a cohort row. Its snapshot row has
    `identity_resolution: "policy_mapped_outside_cohort"`, demand rank `null`,
    token volume `"0"` and demand weight 0. A mapped key with no liquid paid
    endpoint (below the request floor or provider quorum, free only, no
    endpoints, or not in the OpenRouter `/models` catalog) no longer fails the
    whole compute: the proposal holds it in `blocked` at its current rate and
    prices every other key. Rule 2 named ingest is unchanged, so a
    market-pegged release still refuses while any recommendable key is held.
    Before this, the fetch priced only the cohort and compute aborted on the
    first absent key, so no key had been repriced since 2026-11-11.

- **v0.22.55 (2026-11-30, Related: #2530)** — SPEC-023-R029 step 2 and
  the candidate-catalog field rules: optional signed
  `bench_gate.measured_sustained_tps` orders unprobed rows in the download
  plan ahead of the floor `min_sustained_tps`. A dense 27B row with a high
  floor sorted ahead of a faster MoE row, and the run cap then dropped the
  MoE row. The field is never a gate and stays out of the row identity; an
  old catalog orders as before. CLIs before this version reject the field,
  so publishing it waits for a CLI floor that reads it, and the release
  tool still refuses it.
- **v0.22.54 (2026-11-30, Related: #2530)** — §3.8 rule 7: a `serve` start
  reads every static feed (candidate catalog, demand rank, rate card,
  artifact feed, CB policy) past the local HTTP cache. The feeds are served
  `max-age=300`, so a provider that started within five minutes of its last
  fetch, just after a catalog activation, loaded the previous release's
  cached candidate catalog beside a fresh CB policy for the new release. With
  no release manifest binding the pair, SPEC-038 resolved the policy
  `update_required_empty_off_fallback` and CB stayed off until a restart.
  The cache-bypassing fetch is the one §3.8 rule 4 already uses and keeps
  the feed rate-limit retries; every signature and pairing check is
  unchanged. §3.6 provider refresh: an accepted hello ack that reports a
  newer catalog no longer leaves the verified same-row envelope staged for a
  hello a connected session never sends. The accept waits up to 10 seconds
  for the refresh and, when it adopted an envelope, re-hellos at once before
  publishing state, so the coordinator sees the new release without a
  restart. The refresh also reads past the local cache.
- **v0.22.53 (2026-11-29, Related: #2530, #2542)** — SPEC-023-R018 item 9
  at serve start: when nothing set a context, the RAM-tier default is a
  generated value and gives way like one. On a 32 GB M5 serving Inkling 2
  Mini (15.7 GiB of weights) the 120,000-token default fit no paged row, so
  serve planned one row and the self-check could only answer single_row.
  Serve now fits the paged-KV budget at a shorter per-row context (two rows)
  before collapsing to one, and the context stays labelled
  `ram_tier_default`. An operator, environment, CLI or draft-clamped value is
  never lowered this way.
- **v0.22.52 (2026-11-29, Related: #2530)** — §3.3.1 rule 3: a rate-card
  row key that a SPEC-005 exact model-key alias folds onto another row is
  valid only at exactly that row's rates. `gemma-4-26b-a4b-it` is now an exact
  alias of `google-gemma-4-26b-a4b-it`; the card keeps the bare row at the
  same rates, because the CLI's normalizer and coordinators before the alias
  resolve the served id and `google/` slug to the bare key, and dropping the
  row would price them at `default`. The coordinator's runtime parity accepts
  such a row only at its target's rates. Any other un-normalized row key
  still fails the release closed.
- **v0.22.51 (2026-11-29, Related: #2530)** — SPEC-023-R029 step 4: a
  feasible probe that misses the step 5 bench gate is probed once more with
  a fresh provider before it is recorded; the re-measure replaces it only
  when it is itself feasible, so one warm sample no longer decides the hard
  gate. Recorded keep: a keep is recorded only when every planned row has a
  benchmark and no probe diagnostic; a keep after a dropped download, the
  run cap, the disk floor, a failed probe or a swap/thermal-flagged probe
  is retried after 24 hours. Stagger: the anchor is never later than the
  one in force when the gate first held the provider in the stagger since
  its last run (`pending_anchor` in the attempt record), so releases or
  re-stamps that come faster than the offset cannot starve it. Steps 1 and
  5: a non-incumbent row priced only by the rate card's `default` tier
  (`rate_card_default_tier_used`) is not planned and is never switched to.
- **v0.22.50 (2026-11-27, Related: #2530)** — SPEC-023-R018 items 5 and 9,
  SPEC-023-R009 automatic application, and AC-44: on the continuous-batching
  path, `PagedKVCache` stores every Inkling visit (paged-attention and
  sliding-window) as full history (`visits × kv_heads × head_dim × 2 × 2`,
  fixed window bytes 0; convolution tails unpriced). Serial `RotatingKVCache`
  keeps the fixed-window price via `inklingSerialRotatingKVPricing` and MUST
  NOT size a continuous-batching row; unreadable head geometry stays unknown.
  `serve` sizes the scheduler at the larger of the full-context fit (or the
  chip/RAM tier constant when unknown) and the paged fit, capped at 5 on
  Apple M1/M2 GPUs other than Ultra, a positive signed `max_served_slots`, and
  `max_concurrency_override_limit` (32): the paged plan only raises and never
  serves fewer rows than the full-context fit. A 1-row result keeps the
  incoming context, except an Inkling continuous-batching row whose honest
  full-history cost exceeds the KV budget, which is served at the largest
  context fitting two paged-reservation rows (or one honest row when two do
  not, or when withheld or capped at 1). Rollout-off revocation withholds one
  row only when model SHA-256, Metal library SHA-256, and kernel identifier
  all match (a missing digest does not withhold). Tier-1 `autotune --recommend`
  without a draft model uses that same paged-plan context across plain
  recommend, `--calibrate-concurrency`, and the `--calibrate-context` upper
  bound (raising slots to the paged plan only when no concurrency calibration
  override is set, and without a policy cap), and `models adopt-recommendation`
  validates context authority against that same rule. An owner-pinned warm switch
  keeps the pin and the full-context bound (forced to 1 slot on a running-build
  revocation).
- **v0.22.49 (2026-11-27, Related: #2530)** — SPEC-023-R018 item 9 and
  SPEC-023-R009 automatic application: a chip/RAM tier constant of 1 may rise
  to the paged row count. One row reserves the emitted context. Each other
  row reserves 4,000 tokens plus the fixed window bytes. A tier above 1 is
  still only lowered by the full-context fit. A positive `max_served_slots`
  only caps, and that cap is applied by `serve`. `autotune --recommend` does
  not load the continuous-batching policy, so the count it emits is not capped
  by `max_served_slots`. A calibration override is not raised. `serve` uses
  the planned count and lowers a generated context only when that reservation
  does not fit.
- **v0.22.48 (2026-11-27, Related: #2530)** — SPEC-023-R018 item 5: an
  `inkling2_loop` config prices KV from `PagedKVInkling2Layout`. Growth is
  the global paged-attention visits only. Each sliding-window visit is a
  fixed per-row cost of its window, charged before the per-token division.
- **v0.22.47 (2026-11-26)** — §9.4 `SPEC-023-R029`: a probe's TTFT ends at
  the first streamed delta of either channel, `content` or
  `reasoning_content` (step 4). A reasoning model that spent the whole probe
  completion thinking had its whole request counted as TTFT: Inkling 2 Mini
  measured 59,776 ms on an M5 32 GB, where its first reasoning token came
  after about 20 s. New operator pin `model_pinned: true` (step 7): the
  upgrade keeps the configured model, and a serving provider starts no
  unattended check (step 9). AC-52 is amended.
- **v0.22.46 (2026-11-24, Related: #2485, #2494)** — §9.4 `SPEC-023-R029`: the
  upgrade no longer leaves candidate weights on disk. Cleanup removes a
  removed row's hash-qualified prefetch snapshot in the Hugging Face cache
  (`<revision>.macprovider-prefetch.<sha256>`) and the blobs it alone links,
  beside its durable copy, and never a path or blob the served model uses
  (step 6). A challenger whose probe fails is dropped and cleaned at once and
  the run goes on; an incumbent failure still fails the run (step 4). A row
  whose Hub `model_type` this build's probe cannot load is refused before
  download, and every download leaves its size plus a free-space floor of
  `max(memory_gb, 16)` GiB; the first row refused for space stops the run's
  downloads and keeps what is done (step 2). Outside an upgrade, a
  receipt-bound run requires only the single row of a single-row receipt;
  each row of a larger receipt that fails its probe is skipped with a
  diagnostic (step 4). A probe child is configured with its row's signed
  `model_id` as `model_catalog_model_id`, so it picks the loader serving
  picks; the Qwen2-VL row loads through the native-vision profile, and the
  load-time check accepts the VLM registry for that row (steps 2 and 4).
  AC-52 is amended.
- **v0.22.45 (2026-11-16, Related: #2154, #2328)** — SPEC-023-R024: for the
  `gemma4_mtp_v1` family adapter only, `mlx_affine` names an MLX affine
  8-bit target and its unquantized bfloat16 embedded assistant, represented
  to the runtime as `mlx_affine_8bit` (target) and `bf16` (MTP), with empty
  exception arrays and a representation manifest whose `mtp` object is the
  base form. Every other adapter keeps global width 4 for both artifacts.
  Lockstep with SPEC-048 0.1.111.
- **v0.22.44 (2026-11-16, Related: #2338)** — §6: `autotune --recommend
  --warm-set <model>` adds a `warm_set` member, last, to the recommendation
  JSON: the SPEC-001 §6.16 fit plan for that model beside the recommended
  model at its recommended context and slots, or `null` when there is no
  apply-ready serving configuration. Without the flag the output is
  unchanged byte for byte. Human output adds one line. Nothing is loaded,
  evicted or downloaded.
- **v0.22.43 (2026-11-14, Related: #2367, #2154)** — §9.4 adds a per-run
  download cap of twice the Mac's memory (step 2) and the unattended
  trigger (step 9): a serving provider checks every 6 hours, in its own
  session, staggered per provider over 48 hours after each release of the
  recommendation inputs and retried at most daily per input set. The automatic switch treats
  the catalog bench gate as hard (manual `--recommend` keeps it advisory).
  Audit fixes in the same version: one run at a time (an upgrade lock) and
  the SPEC-020 maintenance lease around the stop; the operator pause is
  re-read before the stop; a status error is not idle; the stagger and
  retry key cover every staleness input (catalog, rate card, demand rank,
  binary) with an 8-entry attempt history, and an unwritable record stops
  the run; state and evidence name the served row; cleanup runs on every
  exit after prefetch; a switch clears `draft_model`; a signed CB or
  native-MTP admission is never traded away; `--no-join` serves start no
  check; a source fallback does not charge the budget twice; `update`
  re-tunes with the canonical binary and its config path. Audit round 2:
  only the serve the child would stop starts a check (by pid; never an
  `--isolate-lifecycle` serve), and the child refuses any other provider;
  an unverified CB policy or native-MTP set keeps the incumbent; every
  `--upgrade` mode takes the lock (attended runs wait); cleanup keeps the
  row the config names when it runs; a keep that wrote no row is recorded
  so its inputs are not re-run; an unreadable lifecycle state counts as
  paused; a lost lease blocks the apply; evidence is submitted after apply.
  Audit round 3: a headless system-LaunchDaemon provider starts no check;
  the inputs key adds the CB and native-MTP admission sets the decision
  reads, so a `challenger_lacks_incumbent_acceleration` keep is recorded
  and holds until an admission set changes (a pure `generated_at` /
  `version` re-stamp and a re-signed identical set keep the key); an
  attended run says when it waits for the lock.
  Prefetch fetches the likely winners first under the free-space reserve,
  records what the run downloaded, and the run removes its unselected
  downloads. A foreground provider is restarted on every exit. Registers `SPEC-023-R029`
  (§9.4): a stale or missing recommendation re-tunes an existing provider
  over every signed row that fits its Mac, not only the incumbent. The
  provider switches only to a strictly better admitted model under the §4 /
  §4.1 selection rule. The incumbent keeps serving through prefetch and hash
  verification. A failure at any step leaves the config and model
  unchanged. Donor-mode, pool-model and unsigned-identity configs keep their
  model. The §2 non-goal "does not auto-switch models" is replaced with this
  rule. The §9 re-run rule and AC-25 now name the upgrade; AC-52 is added.
- **v0.22.42 (2026-11-13, Related: #2302)** — Adds §3.8 and registers
  `SPEC-023-R028`: each catalog release ships `release.json.sig`, one
  Ed25519 signature over its `release.json`, which binds every feed digest.
  The coordinator verifies it against the feeds it serves and publishes it
  at `/v1/catalog-release` (+ `.sig`). A CLI that implements this revision
  authenticates a bound feed by its digest and skips that feed's sidecar;
  a digest mismatch refetches the body past the local cache once, then
  falls back to the per-feed sidecar of those bytes.
  Per-feed sidecars keep shipping until CLIs that predate the manifest have
  left the fleet; removing them is a later revision.
- **v0.22.41 (2026-11-11, Related: #2111)** — R024 admits the
  `mlx_mxfp4_mxfp8` vendor-native DeepSeek representation, with uint32 packed
  weights, uint8 E8M0 scales and group32 blocks, subject to SPEC-048's exact
  module observation and combined hardware gate. No signed entry is added.
- **v0.22.40 (2026-11-10, Related: #2281)** — §12.5 `decode_path_digest`
  and `metallib_sha256` are recorded provenance only (SPEC-048 0.1.81): an
  exact match is preferred, a mismatch falls back to the model-keyed entry
  and never refuses native MTP. R017 drops the identity-only rebind phase.
- **v0.22.38 (2026-10-27, Related: #2144)** — Qualification uses digest-matched
  LAB evidence, followed by MTP-13 signed identity-only rebind. No collector,
  representative replay or fresh signed predecessor is added as a prerequisite.

- **v0.22.37 (2026-10-27, Related: #2144)** — R017 clarifies that normal
  fully qualified expanded publication may start from the exact committed
  signed predecessor without an identity-only candidate parent. The candidate
  still needs its final published tag/recommendation, digest-matched LAB
  qualification and authenticated serving proof. The identity-only exception
  remains unchanged and cannot qualify changed decode behavior.

- **v0.22.36 (2026-10-26–27, Related: #2144)** — R017 permits only a
  reviewed, deterministic native-binding assembly recipe to resolve signed
  CLI identities that cannot exist before the campaign merge. The guarded
  unchanged-scope canary and the final-tag expanded-profile publication remain
  distinct; all existing integrity, qualification and activation gates apply.
  SPEC-023-R007 also adds the exact 8 GB Bonsai-2 2B preference below, strictly
  after paid eligibility. This selector policy
  does not list, promote, price, or qualify a catalog identity.

- **v0.22.35 (2026-10-24, Related: #2127)** — Registers
  `SPEC-023-R027`: paid-yield recommendation and calibration probes derive
  model readiness budgets from verified artifact size or signed
  `min_ram_gb`, retain the 120 s floor, cap readiness at 1,800 s and the
  remaining overall probe deadline, and fail promptly when the child exits.
  `--candidate-models` accepts either a signed catalog key or its Hugging
  Face `model_id`; every unmatched entry produces an explicit error before
  probing instead of silently yielding `no_eligible_model`. No model-loading
  benchmark or live configuration change is implied by this revision.
- **v0.22.34 (2026-10-24, Related: #2111)** — §16.11 rule 4, conformance
  owed on a first promotion. A gateway record needs a served model and a
  served model needs `recommendable`, so a key with no record yet may be
  promoted with `promotion.conformance_owed: true` (§16.8 rule 6a) when
  `buyer-ux-conformance.json` carries an `owed` entry for the key naming its
  served model. The coordinator advertises the base capability set only for
  an owed model until a record for that model lands, and counts each owed
  mask in `/healthz` `buyer_ux_conformance_records`. A record that exists
  always decides: a failing record still blocks. `catalog-activate.sh` step
  `buyer_ux_conformance_owed` stays open until a passing record for every
  owed key is committed and installed. The live run is a post-release intake
  step, as this section already said; the intake runbook §2a now agrees.
- **v0.22.33 (2026-10-24, Related: #2107)** — §16.11 delivery. The
  coordinator applies `routing.buyer_ux_conformance_path` at start and on
  every SIGHUP and reports the file in force on `/healthz`
  (`buyer_ux_conformance_reloads`, `buyer_ux_conformance_sha256`,
  `buyer_ux_conformance_records`). An unreadable file keeps the records in
  force (none at start). The file is not a signed release member: it is
  installed from origin/main by `scripts/ops/catalog-activate.sh` step
  `buyer_ux_conformance`, so a records-only change needs no re-signed
  release.
- **v0.22.32 (2026-10-23, Related: #2107)** — §16.11 post-merge re-audit:
  promotion binds the record to the served model being promoted (the
  record's `model` must equal the candidate's served model id,
  case-insensitively, as the coordinator indexes it); whether
  `reasoning_content`, `reasoning_tokens` and a leading thinking block are
  required follows the model contract (`advertised_capabilities`), never the
  `/models` flag; non-stream tool calls need a non-empty unique `id` and
  `type:"function"`; streamed content is checked for reasoning markup as
  assembled, not per delta.
- **v0.22.31 (2026-10-22, Related: #2107)** — §16.11 buyer-UX conformance
  gate: a key is promoted to `recommendable` only with a passing
  `buyer-ux-conformance.json` record for every capability its served model
  advertises, and a failed check removes that capability from `/v1/models`.
- **v0.22.30 (2026-10-22)** — Decode-path admission binding (SPEC-048
  0.1.51). A §12.5 entry may carry two optional fields, both or neither:
  `decode_path_digest` (the SHA-256 decode-path digest compiled into the CLI)
  and `metallib_sha256`. With them, the consumer selects the entry only on an
  exact decode-path match. That match also needs `runtime_revision`,
  `hardware_class`, `ram_bytes` and `qualified_slots` to equal this Mac, and
  it never consults the CLI identity. So a signed CLI release with the same
  embedded digest keeps the admission without a new entry, which completes
  v0.22.13. Consumers before v0.22.30 reject the unknown keys. The fields are
  therefore published only when the bound release CLI embeds that digest and
  is the released CLI (SPEC-048-R014 item 10). Old-format entries are unchanged.
  Release trust and blocking stay with signed-release admission and exact
  revocation.

- **v0.22.29 (2026-10-21)** — Target-hardware CB qualification. R025 permits
  reviewed release-mode lab acceptance on operator-designated target hardware,
  not only the Studio. Qualifying-build provenance remains the actual measured
  binary; the legacy campaign digest binds immutable evidence bytes. Schema,
  correctness, gain, fit, release and live buyer-proof gates are unchanged.

- **v0.22.28 (2026-10-19)** — Signed served-slot ceiling (lockstep with
  SPEC-038 v0.3.22 FR-CB11). A `continuous-batching-policy.json` entry MAY
  carry `max_served_slots`, a JSON integer from 1 to 32 (the served hard cap
  `max_concurrency_override_limit`); booleans, fractions, strings, `null` and
  out-of-range values fail closed. It is part of the entry the `tuple_sha256`
  identity covers, so it is signed like every other field, and an entry
  without it keeps its exact bytes and identity. It is authored in
  `continuous-batching-policy-source.json` like the rest of the entry and is
  set only from recorded evidence for the model artifact (the widest row
  count that evidence measured). The GLM-5.3-Flash Studio campaign measured
  rows 1, 2 and 4 only, while its self-check could grant up to 16 rows on a
  256 GB Studio. A CLI or coordinator that predates this revision rejects a
  whole policy carrying the field as an unknown field: that CLI then revokes
  nothing and loses its provisional and cached-turn grants until it updates.
  This is enforced at generation, as the v0.17.1 artifact-feed rollout gate:
  `scripts/catalog-release.py` refuses to emit or assemble a policy whose
  entry carries `max_served_slots` while `CB_POLICY_CONSUMER_FLOOR` is below
  v0.22.28. The floor is raised only in a reviewed change, after every
  provider CLI and coordinator that reads the release implements v0.22.28.
- **v0.22.27 (2026-10-17)** — Native-MTP admission for multi-width affine
  artifacts (epic #2029, lockstep with SPEC-048 0.1.36). R024 per-module
  override widths are `4`, `5`, `6`, or `8` bits (MLX affine packs 5- and
  6-bit values exactly into `uint32` words; widths 2 and 3 and every other
  value still fail closed), and each exceptions array holds at most 1024
  entries instead of 256. GLM-5.3-Flash (`Jundot/GLM-5.3-Flash-oQ4e-mtp`) carries
  554 per-module overrides (467 at 8 bits, 70 at 5, 17 at 6) across 45 decoder
  layers and its next-N layer: about 12 quantized modules per layer. 1024 covers
  a full per-module override set for a model of up to about 80 such layers and
  keeps the worst-case array at 1024 × 128 = 128 KiB, inside the 1 MiB sidecar
  bound. The global width stays 4 (`mlx_affine_4bit`). §12.5 also states that
  an embedded (`checkpoint_mtp`) projection names the target directory as
  `mtp`, so no drafter is fetched, and that a multi-model admission set uses
  the SPEC-048 0.1.35 v2 projection form. A CLI that predates this revision
  rejects a whole sidecar carrying a 5- or 6-bit override or more than 256
  exceptions, so every native-MTP tuple on that CLI falls back to ordinary
  decode; SPEC-048 R014 therefore publishes such a sidecar only after the CLI
  that reads it is the released one.
- **v0.22.26 (2026-10-17)** — Catalog-content evidence (e) may be owed
  instead of due (`SPEC-023-R017` rule 5(e)). When a release makes a model
  newly buyer-serving but no connected provider serves that model (by served
  model hash, model id, or candidate key, read from the coordinator's
  `/poolz` at preflight and again under the lease), no buyer request can
  reach it at activation, so the strict-pinned buyer request and its
  settlement row are owed by the provider release that first serves the model
  (its canary acceptance), not collected at activation. The preflight verdict
  lists the owed models (`buyer_serving_e2e_owed`), the deploy logs them, and
  the activation tooling keeps them open as an operator-recorded
  post-activation step. While any connected provider serves the model, (e) is
  due at activation as before. An unreadable or malformed `/poolz` fails
  closed. AC-CAT-27 follows.
- **v0.22.25 (2026-10-17)** — The operator removed the listed-dwell knob.
  `INTAKE_MIN_LISTED_DAYS` is gone from §16.3, the §16.4 table and the
  §16.8 `thresholds` object (rule 5), and `promotion.listed_days_elapsed` is
  gone from the §16.8 promotion object (rules 6 and 6a); AC-CAT-12, AC-CAT-21
  and §16.9 graduation follow. Promotion to `recommendable`
  is operator admission + a §3.3.1 `rate_class` resolving to a published rate
  row + demand-rank `recommendable: true` + bench provenance other than
  `omlx_seeded` + the §5 eligibility gates, all unchanged. The ladder is
  unchanged: a key must be `listed` in a prior release before a release may
  promote it, and `listed_since` stays REQUIRED and non-null on a promotion
  entry as the record of when the key entered `listed`. Demotion and
  blocking are unchanged. Schema: `macprovider.intake-decision.v1` and `.v2`
  narrow in place (no `.v3`). Rule 5 bumps the version when a knob is added;
  a removal adds no field a reader must interpret, the generator validates
  only the release's own committed manifest, and a historical manifest stays
  bound by its §3.7.8 ledger digest and its release commit's generator. A
  manifest still carrying either removed field fails the closed schema.
  **Class-priced keys (§3.3.2 rule 3).** A `recommendable` key with no
  OpenRouter market MAY be class-priced instead of market-mapped: the policy's
  closed `class_priced_models` array lists it, it is priced only by its
  declared §3.3.1 `rate_class`, and it is outside the market peg, the demand
  proposal and the OpenRouter listing. The coverage invariant becomes mapped
  market keys ∪ class-priced keys == recommendable keys, disjoint. A
  market-pegged release fails closed unless each class-priced row resolves and
  equals its class's rates. §3.3.1 rule 8, §3.3.2 rules 1, 3 and 8, AC-MKT-1
  and AC-MKT-10 follow. First entry: `mlx-community/qwen2-vl-2b-instruct-4bit`
  (#2016 native image input), `class-3b`, rate row `qwen2-vl-2b-instruct`.
  The `policy_version` string is unchanged: the field is additive and optional.
- **v0.22.24 (2026-10-10)** — The provider sets its own served slots and the
  CB policy only revokes (with SPEC-038 v0.3.15). `max_concurrency_override`
  was written once by `autotune --recommend --apply` at install and never
  recomputed, and CB needed a signed per-tuple entry, so providers stayed at
  their install-time slots and new models never batched. The config now
  records who owns the value in `max_concurrency_source` (`owner` or
  `autotune`; absent means `autotune`, which covers every existing install).
  Unless the owner pinned it, serve builds the scheduler with the R009
  recommendation for the Mac as row capacity and serves the count chosen by
  the SPEC-038 FR-CB10 on-device self-check (1 until it decides, a draft
  model or the emergency off). §12.6/R025: the signed CB policy is
  revocation-only. An apply removes `max_concurrency_source` in the same
  write, and rollback restores it with the other recommendation-owned keys.
  Older CLIs ignore the key.
  Serve resolves the slot count at each start with the precedence of
  SPEC-038 FR-CB11 (v0.3.12): owner pin, then draft model = 1, then the
  R009 recommendation for this Mac when the signed policy authorizes
  batching for the served tuple, else 1. An apply removes
  `max_concurrency_source` in the same write, and rollback restores it with
  the other recommendation-owned keys. Older CLIs ignore the key.
- **v0.22.23 (2026-10-10)** — The native-MTP emergency revocation feed fails
  to last-known (#1938, AGENTS.md rule 10). A body past `expires_at` is still
  accepted and stays in force; an unreachable origin or a rejected body keeps
  the newest verified revoked set enforced and native MTP on. Generation
  monotonicity, the same-generation equivocation check, the superset rule,
  signature, signer and future-issued checks are unchanged, so a replayed
  body cannot remove a revocation a provider holds. The 15-minute freshness
  bound on an anchorless first fetch is removed (residual risk recorded in
  §12.5). The coordinator serves the newest issued slot even after it
  expires. Slots are published on demand; no scheduled signer remains.

- **v0.22.22 (2026-10-10)** — Retires the scheduled calendar renewals
  (#1938). The weekly signed autotune-feed restamp, its Tuesday watch and the
  6-hourly feed freshness alarm are removed; a feed restamp is an on-demand
  operator step.
  Pre-v0.22.15 CLIs strand 30 days after the last restamp and pre-v0.22.20
  CLIs stop native MTP at the live admission's `expires_at`; both are
  expected to be off the fleet by then.

- **v0.22.21 (2026-10-10)** — Feed age stops gating releases and private
  prepare (#1938). The live coordinator release gate
  (`verify-live-coordinator-release-gate.py`) no longer refuses a CLI release
  because the live feed set's `generated_at` is more than 30 days old; the
  10-minute future bound, pairing, signature and policy checks are unchanged.
  The signed Build-1 private prepare authority's `expires_at` is structural
  only (`generated_at < expires_at`, future-dated `generated_at` still
  refused) and its 14-day window bound is removed; withdrawal is a new
  `release_id` in a CLI release.

- **v0.22.20 (2026-10-10)** — The native-MTP admission sidecar's
  `expires_at` is structural only (#1938, AGENTS.md rule 10). The provider
  drops its `expires_at > now` check and the 90-day window bound; signatures,
  release/ledger binding, tuple identity, the emergency revocation feed and
  emergency-off are unchanged. The self-test bank already kept only its
  structural window (v0.22.14). Signers keep the 90-day window until CLIs
  that predate this version leave the fleet.

- **v0.22.19 (2026-10-10)** — #1880 catalog graduation: `SPEC-023-R026`
  is executable. The generator accepts `macprovider.intake-decision.v2`,
  re-derives every `pool_proven_evidence` value from the retained
  `model-admission-pool-proven.json`, requires the pair to be a verified
  artifact of the key, applies both floors, the licence and current-probe
  preconditions and the 24-hour source age (a frame newer than the
  decision is refused), and rejects a v1 record
  selecting `pool_proven`. `intake-pool-proven-value` prints the value for
  a key. §16.9's "specified, not built" status is replaced; no admission
  rule changes and promotion to `recommendable` stays an operator decision.

- **v0.22.18 (2026-10-09)** — Makes the #1906 concurrency changes safe to
  roll back and tightens the R009 TTFT measurement (round-1 audit).
  (1) Pre-#1906 CLIs reject `max_concurrency_override` above 8 at startup
  and require `ttft_regression_factor` when decoding stored
  `concurrency_calibration`. A depth above 8 is therefore written as
  `max_concurrency_override: 8` plus `max_concurrency_depth_override: <B>`,
  a key older CLIs ignore; this CLI serves the depth key when present
  (environment and `--max-batch` still override the file), and a later
  apply at 8 or below removes it. The v2 record writes
  `ttft_regression_factor` again, fixed at the v1 default 1.5, as a
  compatibility constant that gates nothing. (2) The per-stream TTFT that
  gates a depth is measured from request start to the first streamed delta;
  the decode start inferred from usage generation time is used only to
  prorate a suppressed stream's tokens for throughput. A stream with no
  streamed delta has TTFT equal to its whole duration. (3) The coordinator
  clamps advertised slots to `pool.max_concurrency_ceiling` (default 8
  then; 32 from SPEC-002 v1.6.45): a calibrated depth above that ceiling is
  served locally but routed only up to the ceiling.

- **v0.22.17 (2026-10-09)** — Redesigns the R009 concurrency probe (#1906).
  #1906 sets the goal as maximum aggregate throughput, bounded only by memory
  fit and the buyer-facing TTFT ceiling, with zero errors. The v0.13.0 probe
  fired `B` streams in one burst, each with a prompt filling the calibration
  context minus the reserve (about 200k tokens on a 200k context) and a
  64-token completion, rejected any depth whose per-stream p95 TTFT exceeded
  1.5x the `B = 1` p95, and stopped at the first step that added less than
  the gain fraction. Under continuous batching any queued prefill raises
  TTFT, so the relative gate blocks every depth above 1–2 regardless of
  throughput; a context-filling prompt with a 64-token completion is a shape
  nobody sends; and the early stop missed rungs where aggregate rises again.
  Lab data in `docs/research/issue-1906/` shows decode-heavy traffic still
  gains about 1.2x at 16 rows. R009 steps 2, 3, 4 and 7 and AC-43 now
  require a fixed synthetic agent-chat request shape (default 1792 prompt
  tokens, capped at context − reserve − completion, and 1024 completion
  tokens) measured by `B` closed-loop workers over a 30 s warmup and a 90 s
  window; remove the regression gate; and measure every ladder depth up to
  the bound, stopping only at a TTFT-ceiling failure or an error, then select
  the highest aggregate among feasible depths with the existing tie band
  toward the lower depth. No buyer-traffic data exists yet to choose the
  shape from, so an operator can calibrate for a known workload with the new
  `--calibrate-concurrency-prompt-tokens` and
  `--calibrate-concurrency-completion-tokens` options. The absolute TTFT
  ceiling, minimum aggregate-gain fraction (now only the selection tie band),
  depth ladder, memory-fit bound at the full production context, draft pin
  and fail-closed rules are unchanged. `concurrency_calibration` moves to
  `autotune_concurrency_calibration.v2`: `ttft_regression_factor` is removed,
  `probe_prompt_tokens` is added after `calibration_context_tokens`, and each
  measurement gains an informational `per_stream_decode_tps` (median
  per-stream decode rate, or `null`) after `per_stream_p95_ttft_ms`. Stored
  v1 records stay readable.

- **v0.22.16 (2026-10-09)** — Raises the served hard cap
  `max_concurrency_override_limit` from 8 to 32 (#1906). The tier constant
  is unchanged (the 256 GB Ultra stays at 8, AC-45), so no box advertises more
  slots without a measured or operator-set depth. R009 now sweeps 1–8 one
  depth at a time, then a coarse ladder of 12, 16, 24 and 32, plus the bound
  itself when it falls between rungs, still clamped to `memory_fit_cap`, the
  TTFT gates and the minimum aggregate-gain fraction. Each rung is a full serve
  restart, and the measured aggregate gain per added row past 8 is a few
  percent. Lab evidence: `docs/research/issue-1906/`. The coordinator still
  clamps advertised slots to its own configured ceiling. No JSON field or
  schema changes.
- **v0.22.15 (2026-10-09)** — Makes static-feed age advisory for the
  provider/autotune path (#1915). A signed, schema-valid, policy-compatible
  `autotune-candidates.json`, `demand-rank.json`, `rate-card.json`, or
  `autotune-artifacts.json` whose `generated_at` is 14 days old or older emits
  its stale warning as advisory telemetry only, including beyond 30 days. Age
  alone MUST NOT block paid recommendation, coordinator join, trigger baked
  fallback, disable artifact-derived matching/pricing/settlement, or require
  weekly restamping. The fail-closed checks for signature/sidecar, schema,
  signer equality where applicable, older-than-baked downgrade, future
  timestamp, policy/version mismatch, release binding, and primary-artifact
  consistency are unchanged. The weekly signed-feed renewal and the 6-hourly
  freshness alarm stay in place until the CLI carrying advisory age is the
  fleet's stable release, because earlier stable CLIs still enforce the old
  age rules; after that they can be retired.

- **v0.22.14 (2026-10-09)** — Calendar expiry no longer turns serving off.
  A continuous-batching policy's `expires_at` is structural only (it must
  follow `generated_at`); the decode path no longer rechecks it, and a release
  gate no longer fails on it, so a signed tuple keeps authorizing CB past the
  date. The future-dated `generated_at` check is unchanged. Rollback remains
  the local emergency-off override and a newer installed release that omits
  the tuple. The SPEC-031 native-MTP self-test bank window follows the same
  rule (SPEC-031 v0.3.6).

- **v0.22.13 (2026-10-09)** — CLI identity is recorded provenance, not an
  activation gate (#1893). A native-MTP admission entry's `provider_revision`,
  `source_commit`, `reproducible_build_sha256`, and `live_executable_cdhash`,
  and a continuous-batching policy entry's `provider_cli_version`,
  `live_executable_cdhash`, and `package_manifest_sha256`, record the build
  that qualified the tuple. They stay closed, validated, signed, and inside
  the canonical tuple digests, but a consumer MUST NOT require them to equal
  the running provider CLI's version, source commit, build digest, or
  CodeDirectory CDHash, and a release gate MUST NOT require a new entry per
  CLI release. A signed tuple authorizes its decode path under any signed CLI
  release that the network accepts. The decode-path identity stays pinned:
  model, tokenizer, chat template and artifact digests, hardware, metallib
  digest, kernel identifier, upstream MLX revision (`runtime_revision`), and
  the native-MTP target artifact. Runtime regressions are caught by the
  release canary and the SPEC-031-R033 native-MTP self-test canary.

- **v0.22.12 (2026-10-06)** — Names the R024 Stage A transport and the
  revocation publication (#1770). The "external release asset" is served by
  the static-feed origin on the coordinator buyer mux at
  `/v1/native-mtp-admission(.sig)`, `/v1/native-mtp-artifact-manifest`, and
  `/v1/native-mtp-selftest-bank(.sig)` from release-bound paths that load with
  the other feeds of the same release; a provider fetches the set, pre-checks
  the detached signature and `release_id`, and writes the exact bytes into a
  private per-release `0700` Application Support directory that the
  serve-path loader reads and fully re-verifies. A fetched set's projection
  manifest names the target and the MTP drafter by content-addressed
  durable-store path, `<owner>--<name>/<revision>/<snapshot-manifest sha256>`,
  resolved against the provider's durable model store root: the projected
  target must be the verified catalog artifact being served, and the drafter
  is fetched from its pinned Hugging Face revision and adopted only when its
  digest matches. A set placed next to the model bundle keeps precedence and
  keeps the bundle layout. The emergency-revocation feed is served at
  `/v1/native-mtp-revocations.<revocation_signer_key_id>.json(.sig)` from a
  directory of pre-signed bodies, one per slot of at most 10 minutes, so a
  freshly installed provider always sees an `issued_at` within 15 minutes;
  the coordinator selects the newest issued, unexpired, correctly signed slot
  and holds no key. The weekly signed renewal signs at least 14 days of slots.
  An emergency revocation is a replacement slot directory, signed off-host,
  whose generations exceed the current one and whose revoked set is a
  superset. No parser, binding, or fail-closed rule changes.

- **v0.22.11 (2026-10-05)** — Follows SPEC-048 0.1.23 (#1770). The pinned
  fused A3B MoE path now covers every call whose rows carry `1...7` tokens at
  any batch size, in chunks of at most seven flattened tokens, with stock only
  for prefill-shaped rows; the v0.22.10 description of a stock fallback above
  seven flattened tokens is retired. The same-setting rule is unchanged, and
  any R024 measurement, R015 result, journey, or release recorded under the
  earlier envelope cannot authorize or seed a tuple on the new pin. R024
  `proposal_depth` narrows from `1..16` to `1..6` so a native verification row
  (`proposal_depth + 1` tokens) never leaves the fused envelope when the
  scheduler reduces depth; the consumer applies the same bound to the MTP
  manifest's `max_proposal_depth` and `adaptation_max_depth`. Merge
  note: this branch drafted its #1770 entries as v0.22.6-v0.22.7 while
  origin/main used those numbers for #1816, so they are renumbered
  v0.22.9-v0.22.10. No content change to those entries.

- **v0.22.10 (2026-10-02)** — Binds native-MTP admission to the fused ordinary
  baseline (#1770). The pinned SPEC-048-R003 dependency makes its exact
  Qwen3.5/3.6 A3B fused small-token MoE path the default at flattened token
  counts `1...7`, with stock fallback above that bound. The fused path is
  batch-invariant and preserves expert selection but can change argmax at bf16
  near-ties. Therefore an R024 entry's `runtime_revision`,
  `provider_revision`, ordinary-baseline measurement, R015 evidence, journey,
  and release build MUST all use the same fused-kernel setting. A stock-kernel
  ordinary measurement cannot authorize or seed a tuple built on this pin.
  The revision bump intentionally invalidates prior KV disk-cache identities.

- **v0.22.9 (2026-10-02)** — Native-MTP signed prompt bound (#1770).
  SPEC-023-R024 entries gain the required `max_prompt_tokens` integer
  `1..1048576`, the SPEC-048-R004 prompt bound above which an otherwise
  eligible request selects ordinary. Before this the release envelope carried
  no prompt bound and consumers defaulted it to 1048576, so a tuple whose
  R015 evidence fails above a prompt length (Qwen3.6-35B-A3B at 8192 tokens)
  could not be admitted with that limit. It is part of the complete entry and
  therefore of `native_mtp_admission_tuple_sha256`; a missing, zero,
  non-integer, or out-of-range value fails the entry closed. The R024 field
  table now states the domains the consumer enforces: envelope identifiers
  are printable non-space ASCII, `source_commit` is a 40-hex SHA-1 object id,
  and `hardware_class` excludes `.` and `_`.

- **v0.22.8 (2026-10-01)** — #1816 freeze audit R1 (A-M7): §16.9 states that
  the pool-proven graduation path is specified but not executable. Until the
  SPEC-047-R012 aggregate, the SPEC-047-R011 probe-evidence record, and the
  generator's `macprovider.intake-decision.v2` exist, no key is pool-proven, the
  generator rejects every v2 decision, and an operator MUST NOT author one. No
  rule changes; CONFORMANCE keeps `SPEC-023-R026` and `SPEC-047-R012` pending.
  Merge note: the #1816 entries were drafted as v0.22.3-v0.22.5; origin/main
  used those numbers for native-MTP (#1770), so the #1816 entries are
  renumbered v0.22.6-v0.22.8 and the inline `[v0.22.4]`/`[v0.22.5]` tags in
  §16.2-§16.9 now read `[v0.22.7]`/`[v0.22.8]`. No content change.

- **v0.22.7 (2026-10-01)** — #1816 round-1 audit fixes to `SPEC-023-R026`.
  Hash-derived intake keys and the opt-in v2 offer-count frame move to their
  producer, SPEC-047-R009; the pool-proven aggregate is produced by
  SPEC-047-R012 (`model_admission_pool_proven.v1`), retained as
  `model-admission-pool-proven.json`, and re-derived under §16.8 rule 9, with
  an explicit suppressed representation. Pool-proven admission to `listed`
  now also requires a current passing SPEC-047-R011 known-answer evidence
  record. Listing keeps the pool bindings; only promotion to `recommendable`
  supersedes them. §16.2 lists four signals and §16.3 names the pool-proven term.

- **v0.22.6 (2026-10-01)** — Pool-proven catalog intake (#1816). Registers
  `SPEC-023-R026`: unmatched supported artifact pairs receive deterministic
  hash-derived intake keys; aggregate paid pool volume, distinct providers,
  and licence-on-file status become a bounded intake signal; an operator may
  add a proven model as `listed` in an out-of-band release. Promotion to
  `recommendable` remains an explicit operator decision under all existing
  gates, and permissionless global earning remains out of scope pending
  SPEC-036 compute integrity.
- **v0.22.5 (2026-10-01)** — Native-MTP sampled request profile (#1770).
  SPEC-023-R024 `request_feature_profile` is now the closed set
  `native_mtp_greedy_text_v1` | `native_mtp_sampled_text_v1`. The sampled
  profile admits SPEC-048-R004 sampled rows verified by SPEC-048-R005
  target-sample exact match; the greedy profile keeps them ordinary. The
  value is part of the complete entry and therefore of
  `native_mtp_admission_tuple_sha256`; any other value fails the entry closed.

- **v0.22.4 (2026-10-01)** — Native-MTP active-row bound (#1770).
  SPEC-023-R024 entries gain the required `max_native_active_rows` integer
  `1..8`, no larger than the entry's `qualified_slots`, consumed by the
  SPEC-048-R007 load gate. It is part of the complete entry and therefore of
  `native_mtp_admission_tuple_sha256`; a missing, zero, non-integer, or
  larger-than-slots value fails the entry closed.

- **v0.22.3 (2026-10-01)** — Native-MTP MLX affine 4-bit admission
  (#1770). SPEC-023-R024 now admits the closed `mlx_affine` quantization
  representation used by mlx-community 4-bit Qwen target and MTP artifacts,
  including the canonical representation manifest digest and sorted
  per-layer/unquantized exception arrays consumed by SPEC-048. Every signed
  R024 field is now enforced or recomputed: `hash_algorithm` states the
  `macprovider.snapshot-manifest.v1` value consumers already required (the
  table previously said `"sha256"`), `tokenizer_sha256` must equal the
  projected tokenizer digest, `cache_state_classes` is closed to the
  `mtp_state_class` values and must contain the admitted class, the
  exception-array grammar applies to every kind, and `base` binds a defined
  canonical representation digest.

- **v0.22.2 (2026-10-01)** — Default context memory residency now uses the
  verified artifact byte footprint when it is available (#1794). Catalog
  `min_ram_gb` remains the §5 eligibility gate and the conservative fallback
  when the verified artifact byte footprint is unavailable or unusable.

- **v0.22.1 (2026-09-30)** — Signed continuous-batching policy admits measured
  mixed cache identities (#1778). The closed `cache_class` enum for
  `continuous-batching-policy.json` now permits exactly `KVCacheSimple` and
  `mixed`, matching the current paged-KV runtime identities without weakening
  tuple digest, signer, provenance, or local-proof gates.

- **v0.22.0 (2026-09-30)** — Operator-pinned price for OpenRouter-listed rows
  (§3.3.2 rule 5a) and own-provider exclusion (rule 4). A Malibu row that
  OpenRouter lists beside other providers must be the cheapest listing on
  prompt and on completion; the rule-4 liquid-median mint does not guarantee
  that (Qwen3.6-35B-A3B minted `$0.1488`/`$0.80` per MTok while Darkbloom listed
  `$0.05`/`$0.70`). Any rule that derives our price automatically from the
  cheapest listing is steerable by whoever controls that listing (an inactive
  dump, a second identity) or the unkeyed snapshot, so the price is
  operator-authored and market data can only hold it.
  1. **Own providers never set a market reference.** Endpoints whose
     `provider_name` is in `openrouter_listing.excluded_provider_names` are
     dropped before the rule-4 liquid cohort and the distinct-provider quorum,
     in `compute` and in the proposal-only `propose` scan. Our own listing
     cannot feed back into our next price.
  2. **Operator pin.** A policy mapping MAY carry `openrouter_listed`, an
     operator-reviewed pin of the three credit rates plus an `evidence` note
     (snapshot date and cheapest listing observed). The pin is the row's
     published rate. Its cache-hit MUST equal `floor(prompt × cache_hit_fraction)`.
  3. **Advisory check, hold only.** At compute the row is **held** (proposal
     `blocked`, reason naming each offending listing; every other row is still
     proposed) when, on either axis, the pin is not strictly below every
     active, non-`:free`, non-own OpenRouter listing in the snapshot (liquid or
     not; a `$0` axis counts), or exceeds the rule-5 mint. The check never
     changes a price, so a manipulated listing or a rewritten snapshot can at
     most cause a hold or a false pass of an already-reviewed pin.
  4. **Pin above the mint holds, it does not fall back to the mint.** The pin
     may only lower the rule-5 market peg. A mint below the pin means the
     market moved since review; auto-applying that mint would reintroduce
     automatic market-derived movement on the listed row (a sybil-steerable
     lower median), so the operator re-reviews instead.
  5. **Evidence.** Snapshot schema 6 gains additive `pricing.listing_evidence`
     (`basis`, `excluded_provider_names`, canonical `listings` of every
     retained active listing with both prices and `request_count_last_30m` or
     `null`). `validate_snapshot` checks its shape and rejects an own provider
     in the liquid cohort. Under a policy with `openrouter_listing`, `compute`
     requires it on every active row and binds its exclusions to the policy.
  6. **Input bounds.** Money decimal strings longer than 64 characters, with
     more than 40 digits, an exponent below −40, or magnitude above 10^12 are
     rejected before any Decimal arithmetic or formatting. Legacy (schema 5)
     policies reject `openrouter_listed`.
  7. `SPEC-023-R008` amended; AC-MKT-14..AC-MKT-17. No published feed key,
     `rate-card.json` schema, coordinator, gateway, or CLI change: the pinned
     credits ship through the SPEC-023-R019 / SPEC-005-R013 pricing lane.
  8. **Residual.** `provider_name` is a display string; exclusion matches it
     exactly (no stable OpenRouter provider-entity id).

- **v0.21.3 (2026-09-30)** — Signed continuous-batching policy feed (#1778).
  Registers `SPEC-023-R025`: catalog releases now bind
  `continuous-batching-policy.json` (`macprovider.continuous-batching-policy.v1`)
  as a separate signed static feed with the same signer as
  `autotune-candidates.json`. The feed is release-bound by candidate catalog
  bytes, release ID, policy version, `release.json`, release ledger, and the
  generated Swift baked snapshot. The separate feed files remain release
  assets rather than members of the bridge-sensitive provider payload. Its default
  committed policy has an empty `entries` array until packaged Studio
  acceptance evidence exists. Future enabling entries must carry the exact
  FR-CB10 model/runtime/hardware identity and evidence digests; catalog
  `runtime_status`, family recognition, or autotune throughput evidence never
  authorizes CB by itself.

- **v0.21.2 (2026-09-28)** — Native-MTP complete-window byte closure (#1770).
  The signed `macprovider.native-mtp-admission.v1` sidecar now requires
  `mtp.complete_window_bytes_by_depth`, an exact positive, nondecreasing
  integer array indexed by proposal depth `0...max_proposal_depth`. It is
  included in `native_mtp_admission_tuple_sha256` and records qualification's
  conservative complete native-MTP round byte ceiling, covering target/MTP
  state, checkpoints, workspace, proposal span, and bonus-token position.
  Consumers fail closed unless the max-depth value multiplied by
  `qualified_slots` fits without integer overflow.

- **v0.21.1 (2026-09-28)** — Native-MTP live executable binding (#1770).
  The `macprovider.native-mtp-admission.v1` sidecar's `spec023` object now
  requires `live_executable_cdhash`, an exact lowercase 40-hex Mach-O
  CodeDirectory CDHash for the live executable that is permitted to consume the
  admission tuple. The value is authenticated by the detached sidecar
  signature, included in `native_mtp_admission_tuple_sha256`, and remains
  separate from `reproducible_build_sha256`, which continues to identify the
  installed build artifact bytes.

- **v0.21.0 (2026-09-27)** — Native-MTP signed admission (#1770).
  Registers `SPEC-023-R024` and the closed
  `macprovider.native-mtp-admission.v1` sidecar. Admission binds one release,
  one verified SPEC-010 artifact member, one runtime/build tuple, native MTP
  manifest/adapter/state, optional MLX-native MXFP8 representation, hardware
  and request profile, benchmark policy, and immutable evidence digests.
  Accelerated native-MTP measurements cannot seed or raise ordinary throughput
  gates.

- **v0.20.1 (2026-09-27)** — Safe recommendation probing (#1723).
  Registers `SPEC-023-R022`: a benchmarking `autotune --recommend` run stops
  an existing local provider before loading its first candidate and restores
  the launchd job afterward. `--apply` does not restart an old foreground
  serve, while `--check-only`, `--prefetch`, and `--freshness-check` remain
  read/download-only and never drain. AC-48 pins those boundaries.

- **v0.20.0 (2026-09-25)** — `omlx_loopback` on `mlx_safetensors`
  artifacts (#1690 M9, SPEC-010 1.14 R009(f)). §3.7.4: the adapter enum
  gains `omlx_loopback`, and the closed matrix lets an `mlx_safetensors`
  artifact allow `{mlx_cache, mlxlm_loopback, omlx_loopback}`. A `gguf`
  artifact MUST NOT allow `omlx_loopback`. AC-CAT-16 moves
  `mlx_safetensors` with `omlx_loopback` from illegal to legal. Listing
  `omlx_loopback` on the row's primary artifact is what admits the row's
  own snapshot pair for that runtime; listing only `mlxlm_loopback` does
  not. Rollout, enforced like v0.17.0: the release generator refuses to
  emit an artifact that allows `omlx_loopback` while its consumer floor is
  below v0.20.0 (`ARTIFACT_RUNTIME_SOURCE_MIN_CONSUMER`), because a
  consumer older than v0.20.0 rejects such a feed as
  `catalog_artifact_feed_integrity_failure`.
  This revision also completes the generator rollout of the v0.16.0
  `gguf` + `huggingface_revision` + `file_path` tuple: the generator now
  validates and emits that tuple and enforces its v0.16.0 consumer floor by
  source kind (`ARTIFACT_SOURCE_KIND_MIN_CONSUMER`).

- **v0.19.1 (2026-09-25)** — Records the v0.16.0 rollout state (#1690 M1,
  B3a). The v0.16.0 `gguf` + `huggingface_revision` + `file_path` tuple is
  implemented by the coordinator consumer (`buyer/catalog_artifacts_feed.go`)
  and, from this revision, by the provider CLI consumer
  (`phase3-binary/Sources/macprovider-cli/AutotuneArtifactFeed.swift`). The
  CLI resolves such an artifact by the `macprovider.gguf-file.v1` digest it
  computes over the served file, the same `(hash_algorithm, hash)` pair the
  coordinator resolves the member by. The release generator still refuses the
  tuple (`ARTIFACT_IDENTITY_MATRIX` in `scripts/catalog-release.py`); its
  consumer floor v0.16.0 gates `allowed_runtime_sources` only and never made
  the generator emit it. The rollout rule is unchanged: no release publishes
  the tuple until the generator implements it and every consumer reading that
  release is a v0.16.0 consumer. No schema or matching-rule change.
- **v0.20.2 (2026-09-27)** — Full-economics payout ranking (#1734 Step 4/5).
  Registers new requirement **`SPEC-023-R023`** (§4, acceptance criterion
  AC-49) and amends the v0.5 payout-first §4 Score-A `raw_score` payout term
  (the change-log line beginning "Rank by provider payout, not buyer
  throughput"; that rule owns no requirement ID, and R006/R007/R008 are the
  intake, RAM-class, and authoring rules respectively). That rule made the
  payout term `completion_rate_per_mtok × provider_share`: completion credits
  only, and it never applied `global_multiplier_ppm`. Live coding-agent traffic
  bills prompt and cached-prompt tokens alongside completion, so a
  completion-only rank underweights models whose earnings come substantially
  from prompt tokens and ignores the release-global multiplier entirely. The
  Score-A payout term becomes the provider's full economics — completion plus
  prompt today, with the cached-prompt term wired but dormant at C = 0.0:

  ```text
  payout = (completion_rate_per_mtok + R × effective_prompt_rate)
         × global_multiplier
         × provider_share
  effective_prompt_rate = (1 − C) × prompt_rate_per_mtok
                        + C × prompt_cache_hit_rate_per_mtok
  global_multiplier     = global_multiplier_ppm / 1_000_000
  provider_share        = provider_share_bps / 10_000
  ```

  Two named SPEC-023 constants:
  - **R** (prompt:completion token ratio) `= 0.5`. A representative
    coding-agent ratio: a live 9-case coding-agent workload measured prompt
    14,472 : completion 26,880 tokens ≈ 0.538, rounded to a stable documented
    `0.5`. R is a compile-time constant; recommendation stays deterministic,
    installed-only, and non-mutating — no live per-run benchmark number is ever
    threaded into the score.
  - **C** (prompt cache-hit fraction) `= 0.0` for this revision. The
    cached-prompt economics path is wired and present (agent traffic reuses a
    system-prompt prefix), but conservatively weighted at zero pending a
    measured cache-hit-rate signal, so `effective_prompt_rate ==
    prompt_rate_per_mtok` today.

  BOTH `global_multiplier_ppm` and `provider_share_bps` are applied to the
  payout term (the multiplier was previously ignored). Ranking is on the
  unrounded internal economics; the existing 6-decimal rounding is unchanged
  and still applied only at the `raw_score` / earning-potential JSON sinks.
  `measured_sustained_tps` and `max(demand_weight, cold_start_floor)` are
  multiplicative inputs to `raw_score` (not merely tiebreakers); rows with a
  genuinely equal unrounded `raw_score` fall through to `measured_sustained_tps`,
  then `max(demand_weight, cold_start_floor)`, then model key ascending; the §4.1 RAM-class demotion, §5 eligibility
  gates, tiebreak ordering, and every JSON output field are unchanged.
  Ranking uses this unrounded payout term throughout: the internal ordering
  score is compared unrounded, so two rows whose true economics differ by less
  than the 6-decimal JSON precision do not collapse into a rounded tie
  (`SPEC-023-R023`). Selector-policy only: reprices nothing, adds no catalog
  model, needs no signed-feed republish, and requires no coordinator/gateway
  (Go) change. AC-9 (highest `raw_score` eligible row) is unaffected in shape;
  the new acceptance criterion is AC-49.

- **v0.19.0 (2026-09-27)** — Catalog bytes from any host, verified only by
  the signed hash (#1737). Provider Macs in mainland China cannot reach
  huggingface.co: a first install died at `autotune --recommend --apply`
  (transport error, exit 6, rollback) and a staged snapshot that did not
  verify was deleted before the failed re-download. Registers
  `SPEC-023-R020` (§3.2.1 artifact byte sources: Hugging Face first, then
  content-addressed mirrors and an operator `HF_ENDPOINT`; a transport
  failure makes one candidate unavailable instead of failing the run; a
  verified durable copy needs no download; a snapshot that fails
  verification is quarantined in one bounded slot, not deleted) and
  `SPEC-023-R021` (§3.2.2 `models import`: offline adoption from a local
  directory or mirror tree). §3.2 `model_id` wording now names the model
  identity, not the byte host. No catalog, artifact-feed, rate-card, or
  wire schema changes: the signed row's `model_sha256` stays the only
  authority, and settlement, routing, and trust tiers are unchanged.

- **v0.18.2 (2026-09-25)** — `SPEC-023-R019` rules 7 and 12 tightened after
  the #1693 E2 re-run. Rule 7: State S also carries owner, group and mode of
  the base yaml, the window and every file of the `current` release; bytes
  equal to the prior with another owner or mode are reinstalled with the
  journal's, never skipped as prior; the journal also holds the Tier-2 trust
  root the lane's gate used (bytes + sha256), and recovery's full
  verify-directory of a terminal side uses that pinned root, never the
  verifier's default path. Rule 12: while the floor marker exists, a deploy's
  catalog-regression override is refused when the incoming release's rate rows
  differ from the live release's. No other normative change.

- **v0.18.1 (2026-09-24)** — `SPEC-023-R019` rule 2 clarified after the #1693
  fake-Pearl end-to-end run: a served name that resolved to `default` and
  now resolves to an added row whose key is exactly that name is the intended
  effect of adding the row and needs no acknowledgement; every other move (a
  removal, a capture of a normalized or differently spelled name, a move off a
  non-`default` row) still does. AC-CAT-28 follows. No other normative change.

- **v0.18.0 (2026-09-24)** — Pricing corrections through the catalog-content
  lane (#1693). New §3.7.10 registers `SPEC-023-R019`: a committed release
  whose rate-card change is limited to the three credit fields of `rows`
  entries, row additions, and row removals (never `default`) goes live without
  a runtime release, as one journaled, reversible host transaction that
  replaces the base-yaml `rewards.rate_card` block with the reviewed commit's
  block, activates the signed release, and applies both with one SIGHUP.
  The money semantics are SPEC-005-R013 (SPEC-005 v0.6.9); this requirement
  owns the host procedure: pricing scope, the effective-price diff over served
  models with the reviewed acknowledged-moves file, commit-bound verbatim block,
  one-writer rule, on-host splice with a yaml base-equivalence proof, operator
  diff acknowledgement, journal phases with recovery, pre-start recovery and a
  post-start closer, live evidence (gateway convergence alert-only), and
  rollback. `SPEC-023-R017` amended: rows-only pricing is eligible under R019
  (`catalog-content` plus a `pricing` object) instead of the `pricing` refusal
  lane; `usd_per_million_credits`, per-row `provider_share_bps` /
  `global_multiplier_ppm` changes are refused as `pricing-globals` (runtime
  lane); removing `default` is `invalid-release`; `policy_version` and schema
  changes stay `full-provider-app`. `SPEC-023-R016` amended to direct rows-only
  pricing drift to R019; renewal continuity, `SPEC-023-R013` retention, and
  `SPEC-023-R015` coverage are unchanged. §3.3.1 rule 9 cross-references R019.
  AC-CAT-27 is amended and AC-CAT-28 pins R019.

- **v0.17.1 (2026-09-25)** — The v0.17.0 rollout rule is mechanical (#1690 M8
  audit R1). The release generator carries a consumer floor
  (`ARTIFACT_FEED_CONSUMER_FLOOR` in `scripts/catalog-release.py`, v0.16.0)
  and refuses to emit an artifact that allows `mlxlm_loopback` while the
  floor is below v0.17.0. The floor is raised in a reviewed change only
  after every consumer implements v0.17.0. Consumers keep accepting the
  tuple. No schema or consumer change.

- **v0.17.0 (2026-09-24)** — `mlxlm_loopback` on `mlx_safetensors`
  artifacts (#1690 M8, SPEC-010 1.12 R009). §3.7.4: the adapter enum gains
  `mlxlm_loopback`, and the closed matrix lets an `mlx_safetensors` artifact
  allow `{mlx_cache, mlxlm_loopback}`. A `gguf` artifact MUST NOT allow
  `mlxlm_loopback`, and an `mlx_safetensors` artifact still MUST NOT allow
  any other loopback adapter. AC-CAT-16 moves `mlx_safetensors` with
  `mlxlm_loopback` from illegal to legal. Listing `mlxlm_loopback` on the
  row's primary artifact is what admits the row's own snapshot pair for
  that runtime. Rollout: consumers older than v0.17.0 reject a feed with
  the new value as `catalog_artifact_feed_integrity_failure`, so no release
  may publish one before every consumer implements v0.17.0.

- **v0.16.0 (2026-09-24)** — GGUF `huggingface_revision` source and a
  pool-scoped settlement exception (#1690 M3). §3.7.3/§3.7.4: a `gguf`
  artifact MAY carry `source_ref.kind: "huggingface_revision"` with a
  REQUIRED repository-relative `file_path` (forbidden on `mlx_safetensors`).
  The closed matrix gains that pairing, and AC-CAT-16 moves the tuple from
  illegal to legal. The `"sha256:" + hash` digest binding stays scoped to
  `ollama_library_tag`. "gguf cannot reach `settlement_capable`" stays true
  for global admission. A `gguf` member served by an allowlisted runtime MAY
  settle only at route time on a SPEC-042 Trusted Pool route
  (SPEC-047-R003(iv) pool clause, SPEC-022-R012), never through global
  admission. Rollout: current consumers reject a feed with the new tuple
  (`buyer/catalog_artifacts_feed.go:41-56`, `scripts/catalog-release.py`), so
  no release may publish one before every consumer implements v0.16.0. The
  MLX-snapshot leg for external runtimes stays deferred (SPEC-010 1.11
  R007(h)).

- **v0.15.2 (2026-09-23)** — No 4,000-token production context from an
  unknown bound (#1689). The live Qwen3.6-27B apply on a 256 GB Mac Studio wrote
  `max_context_override: 4000` because the KV-geometry reader required
  `hidden_size` to divide by `num_attention_heads` even when `head_dim` is
  declared (5120 / 24), so the memory bound was treated as unknown and the
  implementation fell back to its 4,000-token floor. §6 now defines the
  `serve_config.max_context_override` derivation: an unknown model or memory
  bound drops out of the minimum instead of becoming 4,000, a declared `head_dim`
  is used as declared, and hybrid stacks count only full-attention layers. An
  apply also records the generated value's provenance (SPEC-001 v1.9.23).
  Registers `SPEC-023-R018` (§9.3) and AC-47 for the derivation
  (`SPEC-023-R012` and AC-46 stay reserved for open PR #1677). AC-40 and
  R003 now name the R018 default as the uncalibrated context instead of the
  pre-v0.9.5 cap. R018 item 9 bounds the generated pair jointly: the context
  is sized for one full-context KV cache, so the emitted
  `max_concurrency_override` is the chip/RAM tier constant (or a calibrated
  depth) lowered to `memoryFitBatchDepth` at that context (signed GLM-4.5-Air
  on a 256 GB Ultra: 131,072 tokens × 5 slots, not × 8). Adoption refuses a
  signed pair above that cap (checked before the artifact is adopted into the
  durable store), a warm switch keeps the operator's slots and lowers the
  recomputed context instead, and `serve` lowers a generated context at start
  when the slots it runs do not fit; when even the 4,000-token floor does not
  fit those slots, both paths serve the floor with the slot count that fits
  there. The classic measured sweep writes its
  pair operator-owned, without a provenance record. `--check-only
  --installed-only` reads artifacts where they are and never adopts them. R009's "tier constant unchanged"
  and AC-44 now read through item 9; AC-47 adds a catalog-wide assertion. No
  JSON field, schema, or calibration rule changes.

- **v0.15.1 (2026-09-23)** — `SPEC-023-R010` implementation contract (#1705).
  The 2026-09-23 content cut rotated the fleet's CLI-baked document
  (`published-2026-09-02-gpt-oss-120b-v1`) out of the 3-deep `.previous-target`
  window and closed idle providers `4001 catalog_incompatible` until a restart,
  although their selected row was unchanged. §3.6.1 now names the concrete
  A-side source: `<autotune-root>/.row-continuity-target`, an operator-retained
  list of at most 8 `releases/<id>` lines that deploy and renewal never rotate.
  Each listed release is signature-verified against the configured keyring,
  tombstoned IDs are dropped, a failed entry admits nobody, and the coordinator
  never walks `releases/`. A provider admitted from it records admission mode
  `row_continuity`, never contributes an artifact identity set, and still
  receives the active catalog in its hello ack. The provider CLI SHOULD refetch
  the signed live catalog on `catalog_incompatible` and after an ack advertises
  a different current document, and adopt it only when the served row's
  `catalog_row_identity` (which binds the model hash and structured policy) is
  unchanged. Malibu does not present a catalog document rollover as a
  software update.

- **v0.15.0 (2026-09-23)** — Catalog activation, retention, and the
  catalog-content release lane (#1688). New §3.7.9 registers five requirements
  for how a signed catalog release goes live on the coordinator host, separately
  from how it is generated (§3.7.8): `SPEC-023-R013` one retained-window
  (`.previous-target`) retention/rollback rule with a single hardened writer,
  explicitly NOT a serving-compatibility guarantee (`SPEC-023-R010` stays the
  long-term primitive and is unchanged); `SPEC-023-R014` runtime-only deploys
  classify the pinned catalog against live content (equivalent / descends /
  regression) and never churn or silently regress it; `SPEC-023-R015` activation
  coverage over advertised `(catalog_release_id, catalog_candidate_sha256)` pairs
  (refuse-unless-logged-override for activations; publish-and-alert for freshness
  renewal, which cannot keep its release id under §3.7.8); `SPEC-023-R016`
  freshness-renewal continuity extended to Tier-2 content and `trusted-keys.json`
  bytes; `SPEC-023-R017` the operator catalog-content lane (content-gate
  eligibility, live-binary dry-load, shared lease, live evidence (a)–(e), and
  rollback). Pricing (rate-card row) changes are excluded from the lane and
  tracked in #1693. The lane never re-signs and signing keys never reside on the
  coordinator host. AC-CAT-23..AC-CAT-27 pin the behavior. Serving-closure and
  Tier-2 reload observability live in SPEC-008 v0.7.0 (`SPEC-008-R002`..`R004`).
  `SPEC-023-R012` is not used here because open PR #1677 claims it.
  Evidence (d) counts only post-SIGHUP `catalog_incompatible` rejections of
  keys the pre-activation validation admitted; rejections of keys that were
  already inadmissible are chronic diagnostics, not release failures.
- **v0.14.3 (2026-09-23)** — Identity is not settlement for loopback
  runtimes (#1694). §3.7.4 and AC-CAT-7(iii) now state that a `gguf`
  artifact stays a full SPEC-010-R007 identity member (matching, intake,
  `network_visible_unpriced`) but cannot reach `settlement_capable`. Every
  `gguf` source is a loopback runtime, and SPEC-047-R003(iv) v0.1.10 bars
  loopback from settlement until a later SPEC-047-R003 amendment names a
  coordinator-recorded trust binding and a trusted usage source. No feed
  schema, matrix, generator, or consumer change.
- **v0.14.2 (2026-09-22)** — Ultra ≥256 GB default `recommendedMaxBatch` is 8
  (#1669). Studio M3 Ultra 256 GB proved keyed 8-wide Coder-30B on live 8080
  (8/8 HTTP 200, overlap ~6s vs serial ~41s, memory pressure normal). Ultra
  128–255 GB stays 4. The served hard cap remains 8. Registers `SPEC-023-R011`.
- **v0.14.1 (2026-09-20)** — Row-continuity admission design for content-only
  catalog cuts (#1615). A provider's hello `catalog_release_id` is the signed
  candidate-catalog document selected at `serve` start, not proof that the Mac is
  serving a different model. A content publish MUST NOT require a provider restart
  when the selected row's identity and admission-authoritative policy are unchanged.
  New §3.6.1 and `SPEC-023-R010` define row-continuity admission: the coordinator
  may admit an older signed catalog document only from authenticated row-continuity
  evidence, only when the current catalog contains the same selected row identity
  and `PolicyEquivalent` structured policy, and never by walking arbitrary
  `releases/` directories. `.previous-target` remains a bounded rollback/deploy
  window, not the long-term serving-compatibility primitive. AC-CAT-22 pins the
  positive and fail-closed cases. This is a docs-and-governance design revision;
  implementation remains pending.

- **v0.14.0 (2026-09-19)** — Market-peg liquidity basis re-defined after OpenRouter removed per-endpoint 30-day volume (implemented on branch `feat/openrouter-catalog-pipeline`; NOT docs-only). OpenRouter's `GET /api/v1/models/{id}/endpoints` response no longer carries per-endpoint `completion_tokens_last_30d` (removed API-wide and confirmed absent from the documented `PublicEndpoint` schema, verified 2026-09-18). The v0.12.0 §3.3 rule 4 basis — **volume-weighted median gated by a 30-day completion-token floor** — is therefore uncomputable, and its own stated remedy ("extend the snapshot schema until [30-day tokens] are present") is impossible because the upstream source no longer publishes the field. v0.13.0 already shipped as the concurrency-calibration revision (SPEC-023-R009), so this market-peg change is v0.14.0.
  1. **New liquidity aggregator (supersedes v0.12.0 §3.3 rule 4).** The liquid price is the **UNWEIGHTED median** over eligible paid endpoints, **collapsed to ONE representative quote per distinct provider** (that provider's lowest), gated by per-endpoint 30-minute `perf_last_30m_by_workload.text_generation.request_count >= min_endpoint_request_count_30m` (policy default `30`), and requiring at least `min_distinct_providers` (policy default `2`) distinct providers or the key is illiquid. `request_count` gates **eligibility only; it is NEVER a median weight** — weighting by an API-controlled activity value is manipulable, whereas an unweighted median over collapsed distinct providers is not. Cheapest-print stays forbidden as the published rate [v0.22.0: still forbidden; an `openrouter_listed` row publishes an operator pin, and a held pinned row is the only per-row exception to whole-compute failure, rule 5a]; a mapped recommendable key with no priced result still fails the **whole compute** (no proposals).
  2. **This replaces the per-endpoint 30-day-token gate, NOT the demand signal.** OpenRouter still publishes per-**model** 30-day volume via `rankings-daily.total_tokens`; §3.4 / rule 5 / `or_completion_tokens_30d` demand is **unchanged**. Only the per-**endpoint** liquidity gate/weight moved to the 30-minute request-count basis. Malibu served-token counts remain forbidden as scoring or a market-pegged sign.
  3. **Snapshot provenance + policy binding.** The snapshot `liquidity_filter` records `liquidity_signal = "openrouter_request_count_last_30m"`, `price_median_method = "unweighted_over_active_endpoints"`, `minimum_request_count_last_30m`, `min_distinct_providers`, `distinct_provider_count`, and one `eligible_endpoint_liquidity` entry per distinct provider. `compute` MUST bind **both** the request-count floor and the distinct-provider quorum to the active policy: a snapshot priced under looser thresholds MUST NOT be repriced under a stricter policy. The snapshot also records `skipped_free_ranked_models` (each dropped `:free` ranked model with its original rank) so an observed-cohort shortfall is auditable: `observed_model_count + len(skipped_free_ranked_models) == requested_top_n`, and the market-peg gate asserts on that requested cohort.
  4. **Policy.** `scripts/openrouter_pricing_policy.json` gains `min_endpoint_request_count_30m` and `min_distinct_providers`; `policy_version` is `openrouter-market-feeds-v0.13.0`.
  5. **`SPEC-023-R008` / AC-MKT-3 amended** to the request-count basis; the "pretending a 30m throughput flag is a 30-day volume filter is non-compliant" prohibition of the prior rule 4 is **repealed for the per-endpoint liquidity gate specifically**, because the 30-day field it protected no longer exists upstream. AC-MKT-4/5 (credits, demand fields) are unchanged.
  6. **Non-earning proposer tool.** `scripts/openrouter_pricing_engine.py propose` emits an `openrouter-catalog-proposal` (`status: "proposal_only_never_applied"`) that ranks yield-first over MLX-servable candidates by capacity tier. It NEVER applies, signs, mints a `rate_class`, or feeds a release input; every recommendable promotion still requires an explicit §16 operator decision. Vision-language models served for text are flagged `manual_serving_verification_required`. It is a review input to §16 intake, not a pricing authority.
  7. **Residual (documented).** Pegging to a third-party oracle's `provider_name` strings is not fully Sybil-proof — one entity may appear under multiple provider names, and OpenRouter exposes no stable provider-entity id. Provider-collapse + the distinct-provider quorum **bound** this (the price cannot be steered by adding endpoints under one name, and a thin sub-quorum market prices nothing), but do not eliminate it; it is backstopped by trusting OpenRouter provider onboarding as the price oracle and by proposals never auto-applying.

- **v0.13.0 (2026-09-18)** — Guarded empirical concurrency calibration replaces the blind concurrency constant (#1589). Provider `max_concurrency_override` (= served `--max-batch` = advertised `slots_total`) was emitted by `autotune --recommend` from a fixed chip/RAM tier constant (`AutotuneRecommendHardware.recommendedMaxBatch`: M-Ultra≥128 GB → 4 flat regardless of 128/256/512 GB, model size, KV footprint, or the box's real GPU-compute/latency ceiling). That constant is never measured; SPEC-023 never governed the value. §9.2 adds an explicit, opt-in `--calibrate-concurrency` post-selection probe that measures the selected, already-verified signed artifact's **aggregate** decode throughput and per-stream tail latency across a bounded batch sweep on the specific box, and emits the empirically-best `max_concurrency_override` under a memory-fit hard upper bound and a tail-latency ceiling. New requirement `SPEC-023-R009`, output-contract field `concurrency_calibration`, acceptance criteria AC-43 and AC-44.
  1. **The constant is the default and the fallback, never removed.** Without `--calibrate-concurrency`, behavior and the §6 byte shape are unchanged: the RAM/chip tier constant still emits and applies exactly as before, and it is also the conservative fallback when the memory-fit bound cannot be computed (rule 1 below). It is NOT a floor on the calibrated value: an opt-in run MAY emit a value below the tier constant (down to 1) when the box cannot sustain the constant within the latency ceiling — that is the correct, safer outcome, not a regression. The opt-in probe only ever emits a value in the closed range `[1, min(memory_fit_cap, max_concurrency_override_limit = 8)]`, so it can neither exceed the served hard cap (`ProviderStatus.maxConcurrencyOverrideLimit`) nor advertise slots a box cannot host.
  2. **Aggregate, not single-stream.** Unlike the Stage-2 sweep — which measures serialized single-stream replicates and therefore cannot observe concurrency's aggregate effect — R009 drives `B` genuinely concurrent uncached probe streams at each candidate batch depth `B` and selects the depth that maximizes aggregate tokens/sec, tie-broken toward the LOWER depth (memory-risk posture, matching SPEC-029 FR-5). A depth is feasible only when every stream succeeds, no stop-token leaks, and per-stream p95 TTFT satisfies the buyer-facing ceiling AND does not regress the single-stream (`B=1`) p95 beyond a bounded factor. The probe measures whatever serve mode production will run: on today's independent single-stream path (SPEC-038 §1) the aggregate optimum is often low and honest; once continuous batching (SPEC-038/039) is enabled the same probe measures the shared-forward aggregate gain. The calibration is engine-agnostic by construction.
  3. **Scope boundary vs SPEC-029 and SPEC-028.** SPEC-029 owns the offline, class-stratified research sweep and the (still-unpublished, class-routed, deferred) `workload_profiles` catalog data; R009 owns a local, per-box, post-selection installer-path calibration analogous to the §9.1 `SPEC-023-R003` context calibration — the two are complementary, not the same artifact, and R009 publishes nothing to the fleet. When a draft model is configured, SPEC-028 FR-4 forces `effective_max_batch = 1`; R009 MUST pin the calibrated value to 1 in that case and MUST NOT sweep, exactly as serve preflight would downshift. This revision changes no catalog JSON, no rate card, no signed feed, and no coordinator/Go code; it is a provider-CLI recommendation-path change plus this governance.

- **v0.12.0 (2026-09-13)** — One OpenRouter snapshot authors rate-card and demand-rank (#1484). Docs-and-governance; no catalog JSON, generator, or CLI/Go code in this revision.
  1. **Four belts, not one lock.** FeedSchema-A/B, MoneyTable-A/B, and Score-A/B are named in §3.3.2. This revision does **not** add keys to **published** `rate-card.json` / `demand-rank.json`. v0.10.3 `AutotuneStrictJSON.exactKeys` and `catalog-release.py` `exact_keys` **reject** unknown keys; a published `source_snapshot` or `or_*` field is a fleet paid-recommend outage. Digest bind is unpublished `market-peg-bind.json` (`macprovider.market-peg-bind.v1`); it MUST NOT extend published `release.json` or v3 ledger exact-key sets.
  2. **Single market snapshot.** `scripts/openrouter_pricing_engine.py fetch` is the only market source. Policy MUST map every `recommendable` key, including Llama 3.2 3B / Llama 3.1 8B / Qwen3-8B. Compute emits proposals only (no apply). Retain-on-absence of the current rate-card row is **repealed** for a market-pegged compute. `catalog-release` MUST take the rate-card proposal as a named input and fail closed unless every recommendable published row's three credit fields equal the proposal.
  3. **Credits include × 1_000_000.** `credits_per_mtok = floor(or_liquid_usd_per_mtok × (1 - undercut) × 1_000_000 / usd_per_million_credits)`. `$0.08/M × 0.80 × 1e6 / 1.0 = 64000`. A 0-credit recommendable row fails closed. Cache-hit = `floor(prompt_rate_per_mtok × cache_hit_fraction)` with policy default `0.25`. One undercut for every mapping; `coding_specialist` does not select a second formula on a v0.12 cut.
  4. **Liquidity is numeric.** Default aggregator is volume-weighted median over paid `status==0` endpoints whose window completion tokens are `>= max(min_endpoint_completion_tokens, floor_fraction × model_tokens_30d)` with defaults `min_endpoint_completion_tokens = 1_000_000` and `floor_fraction = 0.05`. Cheapest-print is forbidden as the published rate [v0.22.0: unchanged; rule 5a pins are operator-authored, and listings only trigger a hold]. `:free` / zero-price dropped. A 1-token $0.33 quote MUST NOT become `or_liquid_*`. An illiquid recommendable key fails the **whole compute** (no proposals). Demotion from `recommendable` is a prior intake cut, not this compute.
  5. **Demand.** Proposals carry `or_completion_tokens_30d`, sourced from the OpenRouter `rankings-daily` `total_tokens` field — the only per-model 30-day volume OpenRouter publishes — as the demand proxy. `or_requests_30d` is informational only: it MUST be `0` when the ranking source does not expose per-model request counts (it does not today) and is never a scoring input. Published feeds at FeedSchema-A carry neither field. Score-A (shipped CLI) still multiplies by `demand_weight`; rewriting that field is **not** a 16 GB guarantee because `max(weight, cold_start_floor=0.15)` re-flattens small global shares. Score-B (FeedSchema-B CLI, later belt) uses `demand_share` among §4 `eligible_rows`. #1483 remains the 16 GB floor until Score-B. Malibu served-token counts MUST NOT enter scoring or a market-pegged sign.
  6. **SPEC-005 v0.6.7 lockstep.** MoneyTable-A: signed feed is authoring SoT; yaml is a required byte-parity copy; `RateFor` still reads yaml. MoneyTable-B: `RateFor` reads verified signed-feed bytes; yaml `default` + globals only. Class expansion MUST NOT fill a market-pegged recommendable row. Rule 8 byte-identical class-expansion carve-out does not apply to a market-pegged **repricing** cut. `SPEC-005-R010` stays the D1a wholesale unit.
  7. **`SPEC-023-R008`** with AC-MKT-1..AC-MKT-13. This revision ships FeedSchema-A + Score-A + MoneyTable-A. Score-B MUST NOT run against FeedSchema-A. Implementation is #1484. #1483 stays a separate 16 GB RAM-class rail.

- **v0.11.0 (2026-09-11)** — RAM-class recommendation rule (#1483). New §4.1 constrains the §4 `raw_score` argmax on 16 GB-class hardware: because the small-dense onboarding lane is priced at a single `$0.027/M` completion parity (Entry 116 Llama 3.2 3B, RESEARCH_227 Llama 3.1 8B, P2-02 Qwen3-8B all `completion_rate_per_mtok = 27000`) and throughput is a first-order term, the ~2× faster 3 GB onboarding SKU would otherwise out-score the eligible dense 8B rows on a 16 GB Mac even though 8B carries the higher demand weight (`0.45` vs `0.42`). §4.1: when `mac.ram_gb >= 16` and at least one eligible RAM-class-matched row (fixed floor `min_ram_gb >= 12`, i.e. the 16 GB-class dense floor `16 − safety_margin_gb`, a constant applied identically on 16/24/32/64 GB Macs — not a per-Mac `ram_gb − safety_margin_gb`) exists, an eligible RAM-class onboarding SKU (`min_ram_gb <= 4`) MUST NOT be `recommended_model` and is ranked below every eligible RAM-class-matched row; among those rows the §4 argmax and tiebreakers are unchanged (Llama 3.1 8B over Qwen3-8B). Hard §5 gates decide eligibility first, so the rule fires only while a RAM-class row is genuinely eligible — when every RAM-class row fails a hard gate (swap/thermal/buyer-TTFT/headroom) the onboarding SKU may again be the pick; advisory `tps_below_gate` / `ttft_above_gate` / `swap_observed_under_load` never send a 16 GB Mac back to 3B. The 8 GB path is unchanged (RAM-class rows are ineligible on 8 GB, so Llama 3.2 3B stays the SPEC-003 / Entry 116 onboarding default). The selected row keeps the stable `selected_best_expected_earning_potential` slug; the policy is surfaced on the demoted onboarding SKU via the new `lost_reason` value `deprioritized_ram_class_onboarding_sku`. Selector-policy only: reprices nothing, adds no catalog model, needs no signed-feed republish. New requirement `SPEC-023-R007`, acceptance criteria AC-41 and AC-42. (v0.22.57: the rule no longer assumes the parity pricing described here; see §4.1.)
- **v0.10.4 (2026-09-11)** — Intake signals sourced (BYOM v0.2 slice 5, #1453). SPEC-017 v0.2.1 §5.2b adopts the §16.2(a) `unmatched_model_request_count` field contract by amendment — the §16.7 precondition is met from that version and the signal MAY satisfy `INTAKE_BUYER_REQUEST_FLOOR`. Each coordinator-derived signal is bound to ONE authenticated source whose exact response bytes the operator retains outside the repository in the private intake audit store (new §16.8 rule 9) and whose SHA-256 the `*_source_sha256` digests cover: §16.2(a) from `GET /v1/stats/intake` (`macprovider.stats-intake.v1`, the LATEST complete aggregator window), §16.2(b) from SPEC-047 v0.1.6 `GET /admin/model-admission/intake` (`model_admission_intake_offer_counts.v1`), §16.2(c) from the same `/v1/stats/intake` response's `fleet_ram` histogram, evaluated conservatively by class floor (`fleet_fit_fraction_ppm = floor(floor(fraction × 1 000 000) / 50 000) × 50 000`, the exact ratio floored to a 5% grid because the manifest is public). **Normative changes, stated plainly:** (i) §16.2(a) item 9 — k-anonymity for a named bucket is a DISTINCT-PRINCIPAL count (at least `INTAKE_K_ANONYMITY_MIN` principal tokens contributed), not a request count, and a suppressed bucket is omitted from the wire rather than reported by key (AC-CAT-13 amended); (ii) §16.8 `signals` gains per-signal window fields (`unmatched_model_request_window_id`/`_start`/`_end`, `distinct_provider_offer_window_start`/`_end`, `fleet_fit_window_start`/`_end`) — `schema_version` stays `macprovider.intake-decision.v1` because no manifest has ever been committed (the ledger is v2 with no artifact-bound release); (iii) rule 2 — a source digest is non-null whenever the source was read, suppressed or empty results included, and null only when the source did not exist or was unavailable; the absent-reason enums gain `source_unavailable` (all three coordinator signals) and `incomplete_window` (buyer demand); (iv) rule 3 — staleness is checked per signal window; (v) rule 4 — for `unmatched_model_request_count` suppression is not key-attributable on the wire, so `unmatched_model_request_suppressed` is always `false` and an absent key records `no_observations`; (vi) new rule 9 — the exact source responses are retained in the operator's PRIVATE intake audit store (never in the public repository, which would republish a private endpoint) and the generator re-derives every recorded value from them (AC-CAT-21 amended); (vii) §16.4 — `INTAKE_K_ANONYMITY_MIN` is FIXED at 3 in this revision, not release-tunable, because both sources suppress against it and omit what a consumer would need to re-suppress; (viii) rule 3 — `observation_window_*` may be `null` when no windowed signal participates, and "one cadence period" is defined as 31 days; (ix) §16.2(b) — "active route, trust, payout, or registration sanction" is defined by the SPEC-047 v0.1.6 `provider_intake_sanctioned` predicate, cited by name. The generator validates `intake-decision.json` against §16.8 and re-evaluates §16.3 for every entry; `docs/runbooks/catalog-monthly-intake-release.md` is the §16.5 cadence runbook.
- **v0.10.3 (2026-09-10)** — Primary-only settlement lifted by SPEC-010 v1.7 R007 (BYOM v0.2 slice 3; resolves §13 Q14).
  1. `macprovider.gguf-file.v1` is now a canonical SPEC-010-R002 wire pair; §3.7.4 cites SPEC-010 rather than reserving the name.
  2. §3.7, §3.7.4, §3.7.7 R004, AC-CAT-7, and AC-CAT-17 no longer restrict `catalog_priced`, `settlement_capable`, the SPEC-010 wire pair, and SPEC-022 route-time binding to the primary artifact: any `verified` artifact of a `listed`/`recommendable` key that satisfies SPEC-010-R007 (exact pair match against the release-bound feed, six-value route-time evidence for a non-primary member, every tier and admission gate unchanged) may be a settlement identity. Pricing stays model-key scoped; no SPEC-005 change.
  3. §13 Q14 is resolved by reference to SPEC-010 v1.7.
  4. AC-CAT-7(i) scopes the hello leg to a serving runtime path (SPEC-010-R007(e)); the v0.10.3 CLI reports the GGUF pair in the offer only. The v0.10.0 change-log points 8–9 are annotated as historical.
- **v0.10.2 (2026-09-10)** — §6 output contract and §3.7.2 consumption scope reconciled with the §3.7 artifact feed (BYOM v0.2 slice 2c).
  1. §6 `warnings[]` now lists the four v0.10.0 artifact-feed codes (`catalog_artifact_feed_fallback_used`, `catalog_artifact_feed_integrity_failure`, `catalog_artifact_feed_update_required`, `catalog_artifact_feed_stale`) and scopes its blocking sentence: those codes are excepted by §3.7.6 rule 6 and never block a paid recommendation.
  2. §3.7.2 signer-identity equality: the `release.json` leg is checked at generation and by every consumer that holds the authenticated manifest (`verify`, the acceptance signer, the live coordinator release gate); a fetching CLI holds no authenticated manifest for a newer live release and enforces the two authenticated signers it holds (candidate feed and artifact feed), plus the manifest-bound signer compiled in beside its snapshot. The substance of AC-CAT-1 — a valid signature by a second concurrently trusted key fails — holds on every path. §3.7.6 class 2, the §3.7.7 R004 signer sentence, and AC-CAT-1 carry the same scoping and cross-reference §3.7.2 rather than restating an unscoped rule.
- **v0.10.1 (2026-09-09)** — Canonical artifact manifest path grammar hardening.
  1. `model_sha256` canonical manifest entries keep the existing `path LF size_decimal LF sha256_hex LF` serialization, but normalized POSIX relative paths containing C0 control characters or DEL are now forbidden.
  2. The CLI MUST enforce the same control-character rejection both when accepting remote snapshot paths for download and when inspecting the downloaded filesystem tree before hashing, closing ambiguous line-delimited manifest encodings without changing the digest format for valid snapshots.

- **v0.10.0 (2026-09-08)** — Catalog as a pipeline: artifact sets, class rate rows, listed-tier intake (BYOM v0.2 prerequisite).
  1. **A catalog model key now carries a SET of verified artifacts, not one.** New §3.7 defines a separate signed static feed (`autotune-artifacts.json`, served at `/v1/catalog-artifacts` with a detached `.sig`) whose per-model artifact entries each carry their own runtime format, quantization, immutable source reference, hash + hash algorithm, size, per-artifact `min_ram_gb`, allowed SPEC-046 runtime sources, and a `declared` / `verified` / `blocked` verification status. Pricing is **model-key scoped**: every artifact of a model key carries the same price. Settlement identity is not: in v0.10.0 only the model key's **primary** artifact — the `mlx_safetensors` entry named by `primary_artifact_id`, hashed under `macprovider.snapshot-manifest.v1`, whose `hash` is byte-identical to the candidate row's `model_sha256` — may reach `catalog_priced` or `settlement_capable`, be reported as the SPEC-010 `model_hash`/`model_hash_algorithm` wire pair, or bind a SPEC-022 route-time settlement snapshot. Every non-primary artifact of any format is a matchable identity that stays **unpriced and non-settling** pending the SPEC-010 amendment (§13 Q14). `mlx_safetensors` (hash = the existing SnapshotManifestV1 manifest digest) and `gguf` (hash = SHA-256 of the GGUF file bytes, which is what Ollama exposes as its layer digest) are the v0.10.0 formats. `verification_status: "verified"` is necessary but never sufficient for settlement; a `declared` or `blocked` artifact binds nothing at all. Within one artifact feed a `(hash_algorithm, hash)` pair MUST appear under exactly one model key and exactly one `artifact_id`, so a matched hash resolves to exactly one pricing identity.
  2. **The artifact set is a SEPARATE signed feed, never a new field in the candidate-catalog bytes.** §12.2 already documents the #813 forward-incompatibility trap: deployed coordinator Go validators and the CLI Swift strict decoders (`AutotuneStrictJSON.validateCandidate`) reject unknown candidate-row keys and would fail-close the fleet. §3.7 therefore binds the artifact feed to the candidate-catalog `release_id` and body digest instead, keeps the existing top-level `model_id` / `model_revision` / `model_sha256` unchanged as each row's primary MLX artifact for every v0.1 consumer, and requires that primary artifact to reappear in the artifact feed with an identical hash (consistency checked at generation and at consumption). A missing, stale, or untrusted artifact feed suppresses only the new artifact-derived capabilities; it MUST NOT block the v0.1 paid-recommendation or coordinator-join paths.
  3. **Pricing gains market-pegged model classes without touching billing.** New §3.3.1 adds a closed `rate_class` enum, carried on the artifact feed's model entry (for the same forward-compatibility reason as point 2) and expanded by the catalog release generator into the existing per-model `rows` of the PUBLISHED rate-card feed and the coordinator inline fallback rows. The published §3.3 rate-card schema is unchanged, so SPEC-005 §5.5 rate resolution (exact → normalized → `default`) is untouched and is NOT amended by this revision. An explicit model row always wins over class expansion, and the first release that introduces class expansion MUST publish byte-identical rate-card `rows`.
  4. **`listed` becomes the cheap intake tier.** §3.2 and new §16 make `listed` mean identity plus at least one verified artifact: discoverable, BYOM catalog-matchable, probe-eligible, and eligible for SPEC-047 `network_visible_unpriced` — but never a paid default and never requiring a rate class. `recommendable` additionally requires a `rate_class` that resolves to a rate row, plus the existing operator admission. Bench-provenance rules are unchanged and the §12 Stage-2 oMLX automation stays defined-but-deferred.
  5. **Catalog intake is a defined pipeline with named signals and thresholds.** §16 defines a monthly release cadence (out-of-band releases only for `blocked` transitions), three intake signals — buyer demand (the §3.4 OpenRouter demand-rank snapshot plus a new SPEC-017 aggregated unknown-model-key request count, specified here and to be implemented under SPEC-017 authority), aggregated provider supply from SPEC-047 admission events, and fleet hardware fit against per-artifact `min_ram_gb` — and an operator-tunable admission rule with stated defaults. It states how the `listed` tier and rank floors mitigate `RESEARCH_229` FM-1 (winner-take-all herding) and FM-2 (cold-start exclusion), and restates the non-goal: no open marketplace, no provider-set prices, non-catalog models stay non-earning (SPEC-047 §1).
  6. **New requirements and criteria.** `SPEC-023-R004` (artifact feed), `SPEC-023-R005` (class rate expansion), and `SPEC-023-R006` (listed-tier intake) are added with acceptance criteria AC-CAT-1..AC-CAT-21, four new §15 threat-model rows (artifact substitution, class mis-declaration, intake-signal gaming, unknown-model-key fanout), and §13 annotations. This is a docs-and-governance revision: it changes no catalog JSON, no generator code, and no Go/Swift code.
  7. **Safety invariants travel with the signals and schemas they protect.** §3.7.3 closes the artifact-feed schema explicitly at every level — top-level object, model entry, artifact entry, and each `source_ref` variant — so an unknown, missing, or wrong-typed field is `catalog_artifact_feed_integrity_failure` rather than a tolerated forward-compat field, tested by AC-CAT-1 and enforced at generation. §16.2(a) states the `unmatched_model_request_count` bounded-cardinality contract normatively here (eligible-request filtering, `NormalizeModelKey` before bucketing, a closed `[a-z0-9._/-]{1,128}` key grammar, `INTAKE_UNKNOWN_KEY_BUCKETS = 64` named buckets per window, a single `other_suppressed` overflow bucket, an `INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT = 10%` per-principal cap, k-anonymity suppression, and the rule that suppressed, overflow, and capped contributions never satisfy `INTAKE_BUYER_REQUEST_FLOOR`), requires SPEC-017 to adopt it by amendment before the signal may satisfy any intake floor, and adds AC-CAT-13 and the §15 unknown-model-key-fanout row. §3.7.4 narrows `declared` artifacts to operator backlog and review material only.
  8. **Activation, identity, and aggregation are pinned to what today's fleet and today's sibling specs actually accept.** New §3.7.8 defines the feed's `release.json` binding, the release-ledger feed-set evolution rule (four historical/intermediate sets stay permanently valid; a six-feed artifact-bound set is added and becomes mandatory from the activation release), and a §12.2-style **two-stage activation**: at Stage A the feed is generated, signed, served, baked, release-bound, and ledger-recorded but is NOT added to the compatibility-set manifest's exact nine-name `components.catalog.files` map, so a v0.10 payload installs on every already-shipped updater; Stage B may widen that map only after a bridge CLI has shipped stable AND previous-stable is at or after it. §3.7.4 adds a **closed artifact-identity matrix** binding `runtime_format` to its only legal `hash_algorithm`, `source_ref.kind`, and `allowed_runtime_sources` set, so an individually schema-valid but semantically inconsistent tuple is an integrity failure at generation and consumption. §3.7.4, §3.7.7, §13 Q14, AC-CAT-7, AC-CAT-17, and the SPEC-047-R003 amendment restrict `catalog_priced`/`settlement_capable`, the SPEC-010 wire pair, and SPEC-022 settlement bindings to the **primary artifact only** — a secondary MLX quantization is excluded on the same SPEC-010-R001/R004 ground as a GGUF artifact — so v0.10.0 is strictly consistent with SPEC-010 as it stands and needs no SPEC-010 amendment *(historical: lifted in v0.10.3 by SPEC-010 v1.7 R007)*. §3.3.1 removes `provider_share_bps`/`global_multiplier_ppm` from class rows (they are release-global values that the coordinator's `rewards.rate_card` rows cannot represent), states the exact JSON-to-YAML field mapping, and adds a generated-feed / billing-config parity release gate. §16.2(a) replaces exact-top-N semantics with one complete bounded model — a named Space-Saving summary with deterministic eviction, conservative-lower-bound floor semantics, saturating overflow counters, and opaque window-scoped HMAC principal tokens bounded per bucket — with `INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET` and `INTAKE_UNKNOWN_KEY_DISTINCT_CAP` added to §16.4. §3.7.6 makes a stale feed fail artifact-derived capability while staying selectable for diagnostics/fallback provenance, §12.2(b)(ii) narrows the `listed` prohibition to paid and default routing while keeping `omlx_seeded` rows fully local-only, and §3.2 states what `candidate` staging does and does not authorize.

  9. **Audit R3 closures: identity resolution, staging scope, and aggregation order.** The §3.7 introduction and changelog point 1 above are restated in primary-only terms, so no sentence in this revision implies that a non-primary artifact may settle *(historical: lifted in v0.10.3)*. §3.7.4 adds two normative feed invariants — **global artifact-hash uniqueness** (a `(hash_algorithm, hash)` pair appears under exactly one model key and one `artifact_id`, so a verified hash resolves to exactly one pricing identity and a provider-offered `catalog_model_key` is advisory), and **GGUF source-digest equality** (`source_ref.digest == "sha256:" + hash`) — and gives `artifact_id` a closed `^[a-z0-9][a-z0-9-]{0,63}$` grammar plus a reproducible cross-release rebinding check whose authority is the release ledger's recorded `(model_key, artifact_id, hash_algorithm, hash)` bindings (§3.7.8). The verified-primary requirement, §16.1's preconditions, and AC-CAT-11 are scoped to entry into `listed` or `recommendable`, so a `candidate` staging row may keep an all-`declared` artifact set while its `primary_artifact_id` must still name a schema-valid, identity-corresponding `mlx_safetensors` artifact. §16.2(a) gains an explicit five-step per-request processing order (S1 eligibility, S2 normalization, S3 grammar, S4 principal derivation and caps, S5 Space-Saving update) so capped and overflow contributions provably never enter a named bucket's count, and an eviction transfers only `victim_count - victim_error` into `other_suppressed`. AC-CAT-16 is extended and AC-CAT-18 and AC-CAT-19 are added.

  10. **Audit R4 closures: snapshot-bound artifact evidence, serialized wire shapes, and transient principals.** §3.7.2 makes "the same static-feed key" a CHECKED equality — the authenticated artifact sidecar `key_id` MUST equal both `release.json.feeds["autotune-artifacts.json"].signer_key_id` and the authenticated candidate-feed signer of that release, so a valid signature by a different but concurrently trusted rotation-bridge key is `catalog_artifact_feed_integrity_failure` at generation and at consumption (AC-CAT-1) — and names `artifact_feed_signer_key_id` alongside `artifact_feed_sha256`. §3.7.7 and the SPEC-047-R003 amendment require an artifact-derived binding to carry all six of `artifact_feed_sha256`, `artifact_id`, artifact `hash`, `hash_algorithm`, `artifact_feed_signer_key_id`, and the candidate-catalog body digest into the IMMUTABLE SPEC-022 route-time record, with settlement failing closed on missing, changed, cross-release, or wrong-signer evidence (AC-CAT-20); that extension is a SPEC-047-owned optional record and **SPEC-022's minimum snapshot field list is unchanged — SPEC-022 is not amended by this revision.** §3.7.8 defines release-ledger **schema version 3** (`macprovider.autotune-release-ledger.v3`): the artifact-bound release row is the exact closed set `{generated_at, policy_version, feeds, artifact_bindings, intake_decision_sha256}`, `artifact_bindings` is a canonically ordered, uniqueness-checked, complete array of closed `{model_key, artifact_id, hash_algorithm, hash}` objects, v1/v2 rows stay untouched and permanently valid, and the first artifact-bound release activates v3 for every later release (AC-CAT-19). §16.2(a) item 6 closes `other_suppressed` to exactly `{request_count, request_count_saturated, distinct_key_count, distinct_key_count_saturated}` with per-counter saturation flags, and item 10 and step S4 make the raw principal identifier **transient**: readable only while deriving `principal_token`, discarded before any intake-state mutation, and absent from every bucket, counter table, log, trace, diagnostic dump, and aggregator state (AC-CAT-13). §16.4 adds the SPEC-023-owned `INTAKE_K_ANONYMITY_MIN` (default 3) applying to BOTH `distinct_provider_offer_count` and the SPEC-017 unknown-key signal, requires `INTAKE_OFFER_FLOOR >= INTAKE_K_ANONYMITY_MIN`, forbids a suppressed provider count from satisfying the offer floor, and states that provider-offer intake is coordinator-owned SPEC-047 admission data available now rather than gated on the SPEC-017 amendment. New §16.8 defines the release-bound closed `intake-decision.json` manifest — evaluated signal values with authenticated source digests, observation window and as-of timestamps, suppression state, every §16.4 threshold, selected admission and fit clause, cold-start slot use, and the operator decision and role — digest-bound in the ledger row, so §16's reconstructibility claim holds from the release record alone (AC-CAT-21). §3.3.1 rule 3 names the never-published generator source artifact `rate-card-source.json` (`macprovider.rate-card-source.v1`) and closes its top-level key set (AC-CAT-9).
  11. **Independent review closures (2026-09-09, `/code-review ultra` on PR #1452).** §16.8 `intake-decision.json` gains a per-signal `*_absent_reason` field for every signal and a `promotion` object so that `promote_recommendable` entries and null signals are representable inside the closed schema (rules 2, 6, 6a; AC-CAT-21 extended); three editorial corrections (changelog AC range, §3.3.1 rule 3 wording, CONFORMANCE gap rationale).
- **v0.9.5 (2026-08-30)** — Guarded interactive-context calibration (#1201).
  1. Adds an explicit `--calibrate-context` post-selection probe that measures uncached prefill TTFT for the selected signed model artifact before config emission/application.
  2. Keeps the RAM/model-derived context cap as a hard upper bound while selecting the largest 1,000-token cell whose three-sample final p95 TTFT is at most 8,000 ms, measured with a one-token completion and an explicit 256-token prompt/format overhead reserve.
  3. The feature is operator opt-in in this revision. Installer activation remains blocked on signed physical journey evidence and owner approval; the pre-existing default path is unchanged.

- **v0.9.4 (2026-08-29)** — Thermal veto redefined as sustained throttle (#1269).
  1. **`thermal_throttle_detected` now means sustained thermal throttle, not any single throttling sample.** Computed over the SAME ~250 ms interval series already sampled for `swap_detected` (§ v0.9.0.2): `thermal_throttle_detected == true` only when at least 2 readable thermal samples are throttling (`.serious`/`.critical`) AND throttling readings are ≥50% of the readable (non-Unknown) thermal samples. A genuinely thermally-throttled node (sustained majority) still fails paid eligibility, including short probes that collect only the two synchronous samples.
  2. **Why.** The install-time recommendation probe runs while the Mac is hot from unpacking/verifying/signing, so a lone transient throttle amid a benign thermal fair/nominal oscillation flipped the old any-sample flag and hard-rejected otherwise-capable Macs at upgrade — the node was then rolled back to its prior release (the #1269 convergence blocker). The prior rule set the flag if ANY single sample throttled OR any sample's thermal state was unreadable.
  3. **Fail-closed narrowed.** `thermal_throttle_detected` fails closed to true only when the thermal state could not be read for the ENTIRE series (every sample unreadable, or an empty series). A single transient unreadable or throttling sample MUST NOT veto the paid path. This mirrors the v0.9.0 `swap_detected` fail-closed narrowing.
  4. **No wire/schema change.** The `thermal_throttle_detected` boolean field name, the candidate-benchmark shape, and the coordinator-facing evidence schema are unchanged; only the field's meaning tightens. The gate remains a hard block for paid recommendation.

- **v0.9.3 (2026-08-02)** — oMLX activation-gate hardening (#687, r5 convergence).
  1. **Provenance-erasure laundering closed.** The §12.2 activation gate now bans deriving a catalog row from oMLX data in ANY form before activation — not only the `omlx_seeded` schema but any value laundered into a `policy` / `measured_single_host` / other provenance label with `gate_seed` stripped. Authoring-process prohibition (AC-OMLX-16), plus an immutable provenance-lineage Stage-2 prerequisite §12.2(b)(v) so post-activation detection is possible.
  2. **Admission-subset digest defined.** New §3.6 defines `admission_policy_sha256`, a digest over the catalog EXCLUDING `bench_gate.min_sustained_tps`, `max_4k_ttft_ms`, `provenance`, and `gate_seed`. SPEC-032 verified-evidence admission matching uses THAT subset digest, not the full `candidate_catalog_sha256` (which stays cache/update-integrity only). This resolves the SPEC-032 admission self-contradiction and protects verified admission from advisory-only edits.
  3. **Quarantine phase-qualified.** §12.3/§3.5/AC-OMLX-2/AC-OMLX-10/AC-OMLX-15 now split by activation: PRE-activation any oMLX schema in a served catalog is globally fail-closed (the gate); POST-activation a per-row semantic oMLX error decodes successfully and quarantines ONLY that row. Whole-catalog `candidate_catalog_integrity_failure` stays reserved for signature, global-schema, and non-oMLX-row failures.
  4. **Docs only.** No Go/Swift code; governance manifest synced to matching versions.

- **v0.9.2 (2026-08-02)** — oMLX Stage-1 activation gate & forward-declaration (#687, r4 re-scope).
  1. **The oMLX schema is FORWARD-DECLARED, not activated.** `bench_gate.provenance.source == "omlx_seeded"`, `bench_gate.gate_seed`, and the `verified_provider_matrix` provenance value MUST NOT be emitted into any signed or served candidate catalog until the §12.2 activation gate is satisfied. This prevents the #813 forward-incompatibility trap: deployed coordinator Go validators and CLI Swift strict decoders would reject the new schema and fail-close the fleet.
  2. **Activation gate (§12.2).** All catalog consumers must accept the new schema without integrity failure (forward-compat), and the Stage-2 enforcement (admission-identity exclusion of advisory `bench_gate`, network-connected `recommendable`-only enforcement, row-scoped quarantine, evidence-bound `verified_provider_matrix` promotion, and immutable provenance lineage) must have shipped. Until then a signed/served catalog MUST NOT contain any `omlx_seeded` row (§12.2, AC-OMLX-11).
  3. **`verified_provider_matrix` is reserved and inert in Stage 1.** Any catalog row created or modified with `provenance.source == "verified_provider_matrix"` MUST be rejected at authoring/lint/signing; no such row may exist until Stage-2 evidence binding exists (AC-OMLX-12).
  4. **Field-laundering prohibition.** oMLX data MAY seed ONLY `bench_gate.min_sustained_tps` (plus its `gate_seed` metadata). It MUST NOT create or change `min_ram_gb`, `min_bandwidth_tier`, `runtime_status`, model identity, demand-rank, or rate-card/pricing/admission/routing fields (AC-OMLX-13).
  5. **`gate_seed.target_cell` is row-bound; invalid oMLX rows are row-scoped quarantined.** A seed targeting a different model than its row is a catalog-integrity failure (AC-OMLX-14); a single semantically-invalid oMLX row is row-scoped-quarantined and never fleet-blocking (§12.3, AC-OMLX-15).
  6. **Stage-2 prerequisites are declared, not implemented.** §12.2 lists the coordinator/CLI enforcement (i)-(v) as normative Stage-2 requirements; this amendment ships no Go/Swift code.

- **v0.9.1 (2026-08-02)** — oMLX-seeded provisional catalog gates (#687).
  1. **oMLX seeds are provisional only.** Unattested oMLX data MAY seed the STARTING advisory `bench_gate.min_sustained_tps` of a non-default provisional row only. It MUST NEVER set or hold a recommendable gate, raise a verified gate, hard-block a provider, or be sole or partial promotion evidence. Verified provider autotune is the only admission/promotion authority.
  2. **Promotion depends solely on verified measurements.** Promotion from `listed` to `recommendable` depends solely on `N = 3` verified provider autotune measurements on eligible hardware; the promoted gate is recomputed solely from those measurements, and the oMLX seed is discarded and is NEVER the pass/fail criterion for promotion.
  3. **`K` is an intra-cell observation count.** `K = 10` is the minimum post-dedup/outlier oMLX observation count WITHIN one normalized chip/RAM/model/quant/context cell (per `RESEARCH_231`'s ≥10-observations-per-cell percentile-reliability threshold), recorded as `gate_seed.observations_used_n`.
  4. **Catalog provenance is extended and laundering is fail-closed.** `bench_gate.provenance.source` gains `omlx_seeded` and `verified_provider_matrix`; `bench_gate.gate_seed` is REQUIRED on `omlx_seeded` rows and a catalog-integrity failure on any other row.
  5. **Cross-spec.** SPEC-032 no longer hard-gates admission on the advisory `bench_gate` drift targets; see SPEC-032 FR-HG3/FR-HG4 and §5/§12 below.
  6. **No Stage 2+ behavior ships here.** This is a Stage-1 normative governance change; it does not change catalog rows, implementation code, snapshot ingestion, pricing, or promotion automation. The concrete evidence-record (verified-measurement IDs), catalog generation, and promotion automation are deferred to a later stage.

- **v0.9.0 (2026-07-31)** — Swap veto redefined as sustained memory-pressure thrash.
  1. **`swap_detected` now means sustained CRITICAL memory pressure, not any pageout.** The signal is the macOS kernel memory-pressure verdict (`kern.memorystatus_vm_pressure_level`: 1 = Normal, 2 = Warning, 4 = Critical), read in-process across the probe. It replaces the machine-wide cumulative `Pageouts` counter, which on Apple Silicon counts healthy memory compression and is not process-scoped, so any incidental system paging during the probe flipped the old flag and false-rejected legitimate small-model providers (e.g. an 8 GB Mac on llama-3.2-3b).
  2. **Interval sampling.** The CLI samples the pressure level (and thermal state) as a SERIES at a fixed ~250 ms interval for the duration of the Stage 1 probe, plus one synchronous sample at probe start and one after the probe returns (always ≥2 samples). `swap_detected == true` only when at least 2 samples are Critical AND Critical readings are ≥50% of the readable (non-Unknown) samples. A genuinely thrashing node (the 32 GB M5 / #742 incident) still fails paid eligibility, including short probes that collect only the two synchronous samples.
  3. **Advisory WARNING-majority.** When at least 2 samples are Warning and Warning readings are ≥50% of the readable samples (without a Critical majority), `swap_detected` stays false and the CLI records an advisory `swap_observed_under_load` observation in local probe-safety telemetry; it does NOT block the paid path.
  4. **Fail-closed narrowed.** `swap_detected` fails closed to true only when the pressure level could not be read for the ENTIRE series (every sample unknown). A single transient unknown/warning sample MUST NOT veto the paid path.
  5. **No wire/schema change.** The `swap_detected` boolean field name, the candidate-benchmark shape, and the coordinator-facing evidence schema are unchanged; only the field's meaning tightens.

- **v0.8.6 (2026-07-29)** — Signed rate-card feed (B10).
  1. **Rate-card live bytes are signed.** `/v1/rate-card` is served from literal verified static bytes when configured, and `/v1/rate-card.sig` is a detached Ed25519 sidecar over those exact bytes.
  2. **Paid recommendation fails closed on rate-card trust failures.** Missing/malformed sidecars, unknown signers, bad signatures, schema failures, policy mismatch, stale/future/expired live bytes, or valid older-than-baked bytes fall back locally and emit rate-card integrity/update warnings that block paid recommendation.
  3. **The release manifest binds rate-card bytes.** `rate-card.json` is a first-class SPEC-023 feed member with its own projection-hash `version`, separate from the catalog release ID.

- **v0.8.5 (2026-07-29)** — A4 signed in-band provenance catalog release.
  1. **Current signed catalog carries explicit provenance.** The current release is `published-2026-07-29-inband-provenance-v1`; every `bench_gate` object in the signed candidate catalog includes machine-readable `provenance`.
  2. **Nil-provenance is retired for current releases.** Catalog-release verification, direct CLI catalog decoding, and current coordinator feed loading fail closed when `bench_gate.provenance` is absent. The exact signed July 10 recovery release remains a transition-only compatibility input for pre-activation live fetches and `previous-target` rollback loading; it is pinned by release id plus SHA-256 and MUST NOT generalize to new releases.
  3. **No new benchmark authority.** A4 signs the existing #744 provenance classifications in-band; it does not promote gate values to trusted post-#745 provider-run measurements.

- **v0.8.4 (2026-07-29)** — A2 signature-caveat reconciliation.
  1. **Catalog signature proof is bounded.** §3.2 now names exactly what the signed candidate catalog proves and what it does not prove, mirroring the SPEC-015 negative-list pattern.
  2. **No new trust authority.** The caveat does not change row eligibility, scoring, catalog bytes, signature verification, or coordinator admission behavior.

- **v0.8.3 (2026-07-29)** — Signed candidate-catalog row reconciliation (A8).
  1. **The normative row table follows the signed candidate catalog.** The §3.2 row table recorded the then-current `published-2026-07-10-catalog-recovery-v1` candidate catalog rows and gate values from `phase3-binary/dist/static/autotune-candidates.json`, which matched Pearl's live `/v1/autotune-candidates` bytes at the time.
  2. **Serving catalog reality is authoritative for row state.** All rows in that signed candidate catalog were `recommendable`; `qwen3-32b`, `qwen2.5-coder-32b-instruct`, and `google-gemma-4-26b-a4b-it` no longer retained the older `listed` / `blocked` table states.
  3. **The baked/live drift note is superseded.** The v0.2 historical baked/live divergence is no longer normative for the current release artifacts; the committed baked copy and served `/v1` candidate catalog are reconciled.

- **v0.8.2 (2026-07-29)** — Human transcript label honesty (A6).
  1. **Human transcript carries the same trust hints as JSON.** The happy-path transcript MUST print confidence, bench-gate provenance, and bench-gate drift for the selected recommendation.
  2. **Benchmarked count means local benchmark results.** The transcript count is the number of local benchmark result rows in the recommendation result, not the number of rendered eligible candidates.
  3. **Donor copy no longer names the deleted hourly gate.** Donor-mode fallback text MUST NOT reference the superseded hourly threshold.

- **v0.8.1 (2026-07-28)** — Default-tier fresh-install recovery (#786).
  1. **Coordinator default-rate semantics are restored for recommendation.** When exact and normalized rate-card lookup miss but the projection carries `rows.default`, the candidate remains rate-card-enabled and is priced against `default`.
  2. **The served model stays the catalog model.** The `default` row is only the pricing row; `recommended_model` / selected candidate model stay on the catalog key so the provider loads the intended snapshot.
  3. **Fallback is visible.** Recommendations that use this pricing fallback emit `rate_card_default_tier_used`. Specific exact or normalized rows still win and do not emit the warning.

- **v0.8 (2026-07-26)** — Selection-quality amendment (#744).
  1. **Paid ranking is measured earning opportunity per second.** §4 preserves v0.6 buyer-coverage economics and makes throughput part of `raw_score`, not a tiebreaker: provider completion payout × locally measured sustained TPS × demand floor/weight × bounded supply-deficit multiplier.
  2. **Buyer TTFT ceiling is separate from catalog drift.** `--buyer-ttft-ceiling-ms` is an operator-set paid recommendation ceiling. Values `>0` hard-veto paid rows whose measured p95 TTFT exceeds the ceiling and emit `buyer_ttft_ceiling_exceeded` when that leaves no eligible paid row. `0` disables it. This does not restore the old `--gate-ttft-ms` default; omitted `--gate-ttft-ms` on `--recommend` remains disabled.
  3. **`bench_gate` provenance is machine-readable.** Candidate catalog `bench_gate` now carries `provenance.source` plus optional `hardware`, `measured_at`, and `notes`. Current release values remain advisory drift signals unless/until promoted from trusted post-#745 provider runs.
  4. **Candidate JSON exposes drift.** Each candidate includes `bench_gate_provenance`, `bench_gate_drift`, and `buyer_ttft_ceiling_exceeded` so support tooling can distinguish bad catalog expectations from buyer-facing selection vetoes.
  5. **Static signer rotation is bridged, not activated.** At v0.8 publication time, the active v4 signing material was unavailable to that release session, so the v5 public key was release-pinned in the trusted keyring with bridge status while the live feed remained signed by `streamvc-autotune-static-v4`. A4 later published the in-band provenance release with the active v4 signer; the first v5-signed feed remains a separate activation after bridge adoption.

- **v0.7 (2026-07-25)** — Swap is a paid-path hard eligibility veto (#742).
  1. **`swap_detected == true` disqualifies paid recommendation.** Swap is a locally measured fact about the provider machine. **[amended v0.9: the signal is sustained CRITICAL memory pressure — ≥2 samples of `kern.memorystatus_vm_pressure_level` across the probe reading Critical AND Critical forming ≥50% of the readable samples — not the old machine-wide `Pageouts` delta.]** It needs no catalog threshold and applies on hardware never benchmarked in advance. A thrashing row MUST NOT become `recommended_model`.
  2. **§4 scoring untouched.** Ranking, demand weight, and payout-first order are unchanged; only §5 eligibility gains the swap gate.
  3. **Donor mode keeps swap advisory.** When no non-swapping paid row exists, the CLI falls to donor mode and MUST name swap in the transcript / candidate `why` / `swap_observed_under_load` warning. Donor commit still admits a swapping row when other donor gates pass.
  4. **No 60 s TTFT feasibility default on the paid path.** `autotune --recommend` MUST NOT default its probe TTFT ceiling to 60_000 ms. Omitting `--gate-ttft-ms` on `--recommend` disables that ceiling (`0`). Classic (non-recommend) Stage 1/2 retains the SPEC-013 60_000 ms default when the flag is omitted. Catalog `bench_gate` TPS/TTFT fields remain advisory.

- **v0.6 (2026-07-10)** — Catalog recovery, trust-state separation, and buyer-coverage scoring.
  1. **One release unit.** Candidate and demand JSON, exact-byte SHA-256 digests, detached signatures, trusted verifier keyring, baked Swift payload, and release manifest are generated and verified from one canonical release directory. Candidate and demand feeds in one release share `version`, `generated_at`, and `policy_version`.
  2. **Failure classes no longer collapse.** Transport/HTTP unavailability may use the baked release as `safe_offline_fallback`. Invalid signature, unknown key ID, malformed sidecar, or invalid schema emits an integrity warning; a valid but incompatible/older/future/expired feed emits update-required. Integrity and update-required states MUST NOT produce a paid recommendation or coordinator join.
  3. **Rotation bridge.** Clients and coordinators use a release-pinned verifier keyring and may trust v4 and v5 during the rotation window. Unknown key IDs fail closed. Retirement of v4 requires measured fleet adoption of a v5-capable binary, not merely publication of a v5-signed feed.
  4. **Buyer-coverage economics.** Ranking estimates operator earning opportunity as provider completion payout × measured TPS × demand floor/weight × bounded supply-deficit multiplier. Demand rows may carry `ready_provider_count` or an operator-computed `supply_deficit_multiplier`; missing supply data is neutral (`1.0`).
  5. **Buyer-serving state.** Local readiness or coordinator transport alone is insufficient. `buyer_serving` requires a locally ready paid model, a live-verified signed catalog, and an active coordinator admission. Offline fallback and donor modes remain explicitly local/non-buyer-serving.

- **v0.5 (2026-07-06)** — Payout-first scoring for beta supply growth.
  1. **Rank by provider payout, not buyer throughput.** `raw_score` becomes `completion_rate_per_mtok × provider_share` (credits per million completion tokens after the provider split). `demand_weight` and `measured_sustained_tps` are tiebreakers only, in that order, after payout score.
  2. **Remove diversification pool for beta.** v0.4's 85% band + `stable_hash(diversification_id) % len(pool)` pick is deferred until supply exceeds demand. `recommended_model` is the strict highest `raw_score` eligible row; `diversification_id` remains for cache identity only.
  3. **§5 eligibility unchanged.** RAM, bandwidth, thermal, rate-card, catalog, and benchmark gates still run before scoring.
  4. **Transcript copy.** Eligible-row `why` strings describe payout-per-token leadership, not demand-weighted throughput.

- **v0.4 (2026-07-06)** — Rate-card v4 pivot: SPEC-023 moves from hourly net capacity estimates to per-token transcript semantics.
  1. **Drop hourly-net projection.** `expected_net_usd_per_hour`, `assumed_utilization`, and `electricityUSDPerKWH` inputs are removed. Recommendations now use only real measured tokens from provider transcripts.
  2. **Remove paid threshold and starter tier.** The `$0.0050/hr` financial gate, paid vs. starter recommendation tiers, and two-path install transcript logic are superseded. v0.4 scoring uses a single pass: `score = demand_weight × completion_rate_per_mtok × measured_sustained_tps`.
  3. **Per-token payout semantics.** Provider earnings are deterministic real income: `sum(tokens × rate)` where rate is the per-token rate from the current rate card. Install transcript shows one outcome: recommended model or donor-mode fallback.
  4. **New scoring formula.** §4 replaces utility/hourly/utilization terms with token throughput: `score = demand_weight × completion_rate_per_mtok × measured_sustained_tps`. `raw_score` now uses `completion_rate_per_mtok` credits, not USD, for ranking independence from rate-card USD volatility.
  5. **Two outcomes only: recommended / donor.** When at least one row passes §5, the CLI recommends it with per-token rates. When none pass, the donor transcript applies. No starter tier and no `recommendation_tier` JSON field.

- **v0.3 (2026-07-06)** — Issue 411 promotes
  `nvidia/nemotron-3-nano-30b-a3b` from a baked diagnostic row to a
  signed-static, paid-yield candidate. The live demand rank records
  `rank=68`, `demand_weight=0.30`, `recommendable=true`, and
  `min_provider_target=20`; the live candidate catalog pins
  `mlx-community/NVIDIA-Nemotron-3-Nano-30B-A3B-4bit` at revision
  `832f602eba5d22436c258c1462bdedc5afddb42b` with artifact-set SHA-256
  `1bc78f214f9a042eaeb290b1fa4cb29915df1028f79d8479266349166c40a71f`.
  Because the local v3 signing private key was unavailable during this
  update, the static-feed keypair rotates v3 -> v4. New keyID:
  `streamvc-autotune-static-v4`; new base64 pubkey:
  `zTKDIdMmKKkO1Cgf5OdTzMOytVqW7U8SGsJ9XrzAltU=`.

- **v0.2 (2026-07-03)** — Two-part amendment ratifying the 5 client-side
  fixes shipped between v1.7.5 and v1.7.9 and the accompanying
  autotune-static keypair rotation.
  1. **`min_sustained_tps` and `max_4k_ttft_ms` are advisory QoS
     targets, not hard eligibility gates.** v1.7.9 (PR #335) reclassified
     these fields as soft signals — a benchmark below/above the target
     emits `.tps_below_gate` / `.ttft_above_gate` warnings but does not
     veto the recommendation. `thermalThrottleDetected` remains a hard
     block; the real financial gate stays `expected_net_usd_per_hour ≥
     paidThreshold ($0.005/hr)` **[superseded v0.4: removed per per-token payout pivot]**. `swapDetected` similarly went soft in
     v1.7.6 (`.swap_observed_under_load`). Motivation: on M-Base 32GB
     Tier C hardware (M5), every candidate had positive net income but
     was hard-blocked by TPS gates calibrated for M-Pro/M-Max. The
     first-install drop-out cliff (donor-mode-only recommendation
     despite paid eligibility) was closed by making the gates soft.
     The catalog field name `min_sustained_tps` is now semantically
     "advisory floor" rather than "hard minimum"; if a future policy
     ever wants a genuine hard floor, use a distinct field name (e.g.
     `hard_min_sustained_tps`) rather than overloading this one.
  2. **Static-feed keypair rotated v2 → v3.** New keyID
     `streamvc-autotune-static-v3`; new base64 pubkey
     `1qzXegR2OEu0TaQNWjUkN4PamQAHdpvBcYW/pJ4h6oE=` baked into
     `AutotuneRecommend.swift`. The v3 **private** key is held off-repo
     by the operator (default path
     `~/.config/macprovider/keys/autotune-static-v3.private.base64`,
     `chmod 0600`); the resign script at
     `scripts/resign-autotune-static.sh` refuses to run if the key
     file is world-readable. Runtime signature verification remains
     unchanged: the client then fetched from `coordinator.malibu.tech/static/*`,
     verifies against the baked v3 pubkey, and falls back to the
     compiled-in baked catalog on verification failure. Older v1.7.9-
     clients that still bake the v2 pubkey `sidecarIsValid`-fail on
     v3 sigs, fall back to their baked catalog, and stay online
     thanks to the v0.2 soft-signal gates above. See
     `phase3-binary/dist/static/keys/README.md` for the full trust
     model and the v3 → v4 rotation procedure.
  3. **Live catalog `min_sustained_tps` cuts.** With gates now
     advisory, the v3-signed live catalog at
     `coordinator.malibu.tech/static/autotune-candidates.json` was
     re-published with M-Base-realistic advisory values so
     `tps_below_gate` becomes a rare warning rather than the common
     case on M-Base hardware:

     | model                              | v2 (2026-07-02) | v3 (2026-07-03) | rationale |
     |------------------------------------|:---------------:|:---------------:|---|
     | qwen3-coder-30b-a3b-instruct       | 25              | **20**          | M5 measured ~23.4 tok/s cold-start; new gate has headroom |
     | openai/gpt-oss-20b                 | 30              | **15**          | M5 measured ~16.7 tok/s cold-start; large cut needed |
     | meta-llama/llama-3.1-8b-instruct   | 20              | **15**          | keep M-Base-lite (8/16GB) eligible |
     | qwen2.5-coder-32b-instruct         | 25              | **20**          | broaden eligibility while keeping M-Max/Ultra tier signal |
     | qwen3-32b                          | 15              | 15              | unchanged |

     Baked catalog values in `AutotuneRecommend.swift` mirror the live
     feed for the 4 M-Base-relevant rows we lowered (qwen3-coder-30b-a3b,
     openai/gpt-oss-20b, meta-llama/llama-3.1-8b, qwen2.5-coder-32b) so
     fallback semantics match the intended M-Base UX. At the time of the
     v0.2 amendment, baked and live intentionally drifted on two other axes
     (superseded by v0.8.3's signed-catalog reconciliation): (i) baked kept
     `runtime_status="listed"` (qwen3-32b, qwen2.5-coder-32b) and
     `runtime_status="blocked"` (google-gemma) rows that
     the live feed omits — baked serves as an offline superset for
     correct "listed but not currently sold" and "blocked pending
     migration validation/rate-card rollout" semantics. Nemotron moved to
     the live signed feed in v0.3 after runtime validation and rate-card
     rollout; (ii) baked keeps
     qwen3-32b at `min_sustained_tps=30`
     (M-Max floor) while live sets it to `15` (recommendable to
     M-Pro 48GB) — offline recommendation on a compiled-in fallback
     stays conservative.

- **v0.1 (2026-07-01)** — Initial lock. See §1-§10.

## 1. Mission

`autotune --recommend` scores rate-card-eligible models against the operator's detected Mac hardware, local benchmark results, the current rate card, and an operator-curated demand/supply signal, then recommends the eligible model with the strongest expected operator earning opportunity while preferentially filling buyer-facing supply deficits. It serves every new provider installer and every operator who runs `malibu-cli autotune --recommend` after install. Wave 0c lands now because beta launch readiness depends on a low-friction install path, a trustworthy catalog, and a first-model choice that improves both operator economics and buyer coverage.

## 2. Non-goals

- This SPEC does not solve "will buyers show up." It recommends a model from available market and hardware signals; it does not create market demand.
- This SPEC does not do continuous profit switching. A provider changes model only through an explicit recommendation apply or the stale-recommendation upgrade of `SPEC-023-R029` (§9.4). Coordinator SIGHUP, rate-card hot reload and market price changes do not by themselves start a re-tune. NiceHash QuickMiner-style profit switching stays out of scope.
- This SPEC does not change rate-card content. Wave 1 owns the rate-card rows and prices.
- This SPEC does not change gateway billing or coordinator settlement. Waves 0a/0b already shipped the money-path settlement and model-key normalization fixes.
- This SPEC does not add provider-side TPS reputation feedback to the coordinator. That is deferred to v0.2.
- This SPEC does not implement a live coordinator `/v1/demand-signal` endpoint. That is deferred to v0.2.
- This SPEC does not implement utilization-adjusted realized-earnings projection. That is deferred to v0.2 after real buyer history exists.
- This SPEC does not claim a live-buyer production incident as motivation. Per Decision Log Entry 95, the Wave 0a/0b urgency came from harness-driven pre-launch bug discovery; Wave 0c urgency comes from beta onboarding readiness.
- This SPEC does not inspect or depend on Darkbloom / `d-inference` source. Competitive framing uses only public-surface findings preserved in RESEARCH_230.

## 3. Inputs

### 3.1 Hardware properties

Hardware fields come from `MachineFingerprinter.sample()` plus local autotune benchmark measurements. The current code samples RAM, chip string, OS version, and binary version; SPEC-023 requires the implementation to extend or derive the remaining fields without weakening the existing sample.

Required hardware fields:

|| Field | Type | Source | Rule |
||---|---|---|---|
|| `ram_gb` | integer | `MachineFingerprinter.sample().ramGB` | Rounded unified memory in GiB. Must be at least `1`; unknown hardware is not represented as `0`. |
|| `chip` | string | `MachineFingerprinter.sample().chip` | Apple chip family or `"unknown"`. |
|| `os_version` | string | `MachineFingerprinter.sample().osVersion` | Used only for support/debug output. |
|| `binary_version` | string | `MachineFingerprinter.sample().binaryVersion` | Used for reproducibility and support/debug output. |
|| `bandwidth_tier` | string enum: `S`, `A`, `B`, `C`, `unknown` | derived from chip family / benchmark table | Unknown hardware maps to `C` for eligibility conservatism unless a benchmark-derived tier is available. |
|| `diversification_id` | string | HMAC-SHA256-derived provider ID if configured, otherwise HMAC-SHA256-derived stable machine identity | Input to deterministic diversification. Raw machine fingerprints MUST NOT be persisted, logged, emitted in JSON, included in support bundles, or sent to coordinator/gateway as part of v0.1 recommendation. |
|| `candidate_benchmarks[model_key].sustained_tps` | float | local autotune benchmark | Warm steady-state decode tokens/sec for each candidate. |
|| `candidate_benchmarks[model_key].ttft_ms` | integer | local autotune benchmark | Time to first token under the v0.1 benchmark prompt shape. |
|| `candidate_benchmarks[model_key].swap_detected` | boolean | local probe | **[amended v0.9 / #742]** True means sustained CRITICAL memory pressure across the probe (≥2 samples of `kern.memorystatus_vm_pressure_level` reading Critical AND ≥50% of the readable samples Critical); fails paid eligibility (hard block) and, when it leaves no paid row, emits `swap_observed_under_load`. Advisory Warning-majority is telemetry-only. Field name/type unchanged. Donor mode keeps swap advisory. |
|| `candidate_benchmarks[model_key].thermal_throttle_detected` | boolean | local probe | **[amended v0.9.4 / #1269]** True means SUSTAINED thermal throttle across the probe (≥2 readable thermal samples `.serious`/`.critical` AND ≥50% of the readable samples throttling); a hard block for paid recommendation. A lone transient throttle amid a benign fair/nominal oscillation does NOT set it. Fail closed to true only when the whole thermal series is unreadable. Field name/type unchanged. |

HMAC identity rules:

- The HMAC key MUST be a per-install local secret generated with a CSPRNG during first setup.
- The secret MUST be stored only in a local protected store: macOS Keychain when available, otherwise a root/operator-readable file with `0600` permissions under the macprovider config directory.
- The secret MUST NOT be sent to coordinator/gateway, emitted in JSON, logged, included in support bundles, or copied into `last-recommendation.json`.
- Diversification and cache identity MUST use separate domain labels, at minimum `macprovider-autotune-diversification-v1` and `macprovider-autotune-cache-identity-v1`, before HMAC-SHA256.
- If the local secret is missing or unreadable, the CLI MUST create a new secret and mark any prior recommendation cache stale because the derived identity changed.

Bandwidth tier rules:

- Tier order is `S >= A >= B >= C`; `unknown` is treated as `C` for eligibility.
- v0.1 derives `bandwidth_tier` from the normalized `chip` string before benchmark overrides:

|| Chip family match | bandwidth_tier |
||---|---|
|| `M3 Ultra`, `M4 Ultra`, or later `Ultra` | `S` |
|| `M1 Ultra`, `M2 Ultra` | `A` |
|| Non-Ultra chip of a known generation, by Apple's published memory bandwidth at its lowest configuration (v0.22.59): at least 273 GB/s (`M1`–`M5` `Max`, `M4 Pro`, `M5 Pro`) | `A` |
|| Non-Ultra chip of a known generation with at least 150 GB/s (`M1 Pro`, `M2 Pro`, `M3 Pro`, base `M5`) | `B` |
|| Other base chips, `unknown`, or unrecognized chip string | `C` |

- A benchmark-derived tier override MAY raise the chip-derived tier only when the benchmark table is compiled into the same binary release and the table row names the benchmark ID, threshold, and resulting tier. It MUST NOT lower a known chip-derived tier in v0.1.
- `min_bandwidth_tier` passes when `mac.bandwidth_tier >= model.min_bandwidth_tier` under the order above.

Optional hardware fields:

|| Field | Type | Rule |
||---|---|---|
|| `machine` | string | Human-readable Mac product name if available. |
|| `power_watts` | float | Used only when an electricity estimate is available. Absence must not fail recommendation. |
|| `measured_memory_pressure` | string enum | May be used for confidence. **[amended v0.7: runtime hard failures are `thermal_throttle_detected == true` and paid-path `swap_detected == true`]**. |
|| `benchmark_id` | string | Stable ID of the local benchmark run, included when available. |

### 3.2 Candidate/admission catalog

Candidate metadata is a separate signed control-plane input. Demand rank may score rows, but it never defines model download IDs, RAM gates, tier gates, benchmark gates, or runtime status.

Primary source:

```text
https://coordinator.malibu.tech/v1/autotune-candidates
```

Fallback source:

```text
baked autotune-candidates snapshot compiled into the installer/CLI release
```

Catalog selection happens before row eligibility. Transport failure, timeout, or unavailable HTTP response MAY select the baked catalog and MUST emit `candidate_catalog_fallback_used`; this state is `safe_offline_fallback` and MUST NOT claim buyer-serving readiness. Invalid signature, unknown signer, malformed sidecar, or invalid schema MUST additionally emit `candidate_catalog_integrity_failure`. A cryptographically valid but older-than-baked, future, or policy-incompatible catalog MUST emit `candidate_catalog_update_required`. A catalog whose `generated_at` is 14 days old or older MUST emit `candidate_catalog_stale`; the stale warning is advisory and MUST NOT block paid recommendation or coordinator join by itself, including beyond 30 days. Integrity and update-required warnings block paid recommendation and coordinator join. After selecting either a valid fetched catalog or the baked catalog for local diagnostics, a demand/rate-card row missing metadata in the selected catalog is ineligible and MUST NOT be downloaded or benchmarked. The baked catalog is part of the release artifact and is trusted only for that binary version.

**What the candidate-catalog signature proves.** A valid detached signature proves only that the
operator-controlled static-feed key signed the exact catalog bytes selected by the client or
coordinator, and that those bytes satisfy the schema and release-compatibility rules above. It
binds model keys to operator-curated metadata such as `model_id`, immutable `model_revision`,
canonical `model_sha256`, minimum RAM/bandwidth gates, advisory benchmark-gate metadata, and
`runtime_status` for that release.

**What the candidate-catalog signature does not prove.** The signature does **not** prove that a
provider actually downloaded, loaded, or served those weights; does not prove benchmark honesty;
does not prove hardware identity, Secure Enclave custody, Apple attestation, RAM capacity, thermal
behavior, or network admission; does not prove rate-card correctness; and does not prove that a
future provider heartbeat or request path still matches the row. Runtime enforcement remains owned
by the separate catalog/hash checks, hardware-evidence verifier, Tier-2 attestation surfaces,
autotune recommendation gates, and coordinator admission/routing logic named in their owning specs.

The v0.1 candidate catalog schema is:

```json
{
  "version": "string",
  "generated_at": "RFC3339 timestamp",
  "source": "operator_curated_autotune_candidate_catalog",
  "rows": {
    "<model_key>": {
      "model_id": "org/repo",
      "model_revision": "40-hex content commit",
      "model_sha256": "64-hex canonical artifact-set hash",
      "min_ram_gb": 0,
      "min_bandwidth_tier": "C",
      "bench_gate": {
        "min_sustained_tps": 69.0,
        "max_4k_ttft_ms": 0,
        "provenance": {
          "source": "omlx_seeded",
          "hardware": "string",
          "measured_at": "YYYY-MM-DD",
          "notes": "string"
        },
        "gate_seed": {
          "omlx_snapshot_id": "omlx-benchmark-snapshot-2026-07.json",
          "omlx_snapshot_sha256": "<64-hex digest of the immutable oMLX snapshot / observation manifest>",
          "target_cell": {
            "chip_normalized": "M4 Max",
            "ram_gb": 48,
            "model_key": "qwen3-32b",
            "quant": "4bit",
            "context": 4096
          },
          "board_release_tag": "v0.5.3",
          "board_p25_tg": 90.6,
          "engine_delta_applied": 0.85,
          "mtp_discounted": true,
          "observations_used_n": 12,
          "seeded_at": "2026-07-22T00:00:00Z"
        }
      },
      "runtime_status": "candidate",
      "notes": "string"
    }
  }
}
```

The `gate_seed` block is shown here only because this example row is
`omlx_seeded`; it MUST be absent on every other provenance source (see the
field rules below). All values above — including `min_sustained_tps` (shown as
`69.0`, the value the binding seed formula yields for these illustrative
`gate_seed` inputs), the `gate_seed` snapshot values (`board_p25_tg`,
`engine_delta_applied`, `observations_used_n`, `target_cell`, digests, tags,
timestamps) — are illustrative, not normative catalog values.

Field rules:

- `model_key` is the normalized key used for rate-card and demand-rank joins.
- `model_id` is the HuggingFace MLX model ID allowed for download/benchmark. It names the model identity and the default byte host; §3.2.1 lets the bytes come from other hosts because `model_sha256` alone decides whether they are the signed snapshot.
- `model_revision` is a content-addressed immutable model-host revision, such as a 40-hex HuggingFace repository commit. The CLI MUST download by this revision, not by a mutable branch or tag.
- `model_sha256` is a lowercase hex SHA-256 digest of the canonical artifact-set manifest for the release-pinned model snapshot. After downloading by `model_revision`, the CLI MUST reject the snapshot if any filesystem entry is not a regular file or directory; symlinks, hardlinks with link count greater than one, device nodes, sockets, FIFOs, absolute paths, path escapes, relative paths containing `..`, and relative paths containing C0 control characters (`U+0000` through `U+001F`) or DEL (`U+007F`) are forbidden. The CLI then enumerates every regular file, computes each file SHA-256, sorts entries by normalized POSIX relative path, serializes each entry as `path LF size_decimal LF sha256_hex LF`, concatenates those UTF-8 entries, and SHA-256s the concatenated bytes. A mismatch fails closed before benchmark, recommendation, local donor-mode commit, or provider run.
- SPEC-010 §3.7 owns the name `macprovider.snapshot-manifest.v1`, provider/coordinator wire fields, and comparison authority for this digest. This section defines the canonical manifest bytes only and MUST NOT be used as a second admission authority.
- Every downloadable row (`candidate`, `listed`, or `recommendable`) MUST include both `model_revision` and `model_sha256`. If either is absent, the row is ineligible before download or benchmark, including donor mode.
- `min_ram_gb` and `min_bandwidth_tier` are authoritative for §5. `bench_gate.min_sustained_tps` and `bench_gate.max_4k_ttft_ms` are advisory drift targets only; they do not veto paid or donor selection.
- `bench_gate.measured_sustained_tps` (v0.22.55) is OPTIONAL. When present it MUST be a finite JSON number greater than 0 (null, strings, booleans, zero and negatives are a catalog-integrity failure at CLI decode). It is a signed measured sustained decode TPS for the row and is read only by the SPEC-023-R029 step 2 download order; it is never a gate, it does not change §4 scoring of probed rows, and it is not part of the row identity or the admission-subset digest. A catalog without it decodes and orders exactly as before. CLIs before v0.22.55 reject any unknown `bench_gate` field and fall back to the baked catalog, so a signed release MUST NOT carry the field until every supported CLI reads it; until then `scripts/catalog-release.py` keeps refusing it.
- `bench_gate.provenance.source` is one of `measured_single_host`, `runtime_validated_only`, `policy`, `no_throughput_bench`, `never_benched`, `legacy_unverified`, `omlx_seeded`, or `verified_provider_matrix`. Optional `hardware`, `measured_at`, and `notes` explain where the advisory gate came from. Provenance is support/operator metadata and does not by itself admit or reject cached benchmarks. Newly generated catalog releases, direct CLI catalog decoding, and current coordinator feed loading MUST fail closed when `bench_gate.provenance` is absent. During A4 feed activation only, implementations MAY accept the exact `published-2026-07-10-catalog-recovery-v1` candidate catalog with SHA-256 `776182f6230eff098345b188322dba0c7fce47a6da46447432991ffdc37eabda` as a signed live fetch or `previous-target` rollback input; every other missing-provenance candidate catalog remains an integrity failure.
- `verified_provider_matrix` is the canonical provenance value denoting a gate recomputed solely from `N` verified provider autotune measurements on eligible hardware (§12 promotion). It is the required value a row promoted away from `omlx_seeded` MUST carry (§5, §12). Unlike `measured_single_host` (one host) or `runtime_validated_only` (no trusted throughput gate), it denotes the verified-provider matrix that is the sole promotion/admission authority for a formerly provisional row. It is RESERVED and inert in Stage 1: any newly created or modified row carrying `verified_provider_matrix` MUST be rejected at catalog authoring, lint, and signing until the Stage-2 evidence binding ships (§12.4, AC-OMLX-12).
- `bench_gate.gate_seed` is REQUIRED when `bench_gate.provenance.source == "omlx_seeded"` and MUST be absent for every other provenance source. The requirement is symmetric: a row with `bench_gate.provenance.source == "omlx_seeded"` and a missing, malformed, or incomplete `gate_seed` is a catalog-integrity failure at the SAME boundaries as the forbidden-seed-on-non-oMLX-row case — it MUST fail closed at catalog authoring, lint, and signing, and at CLI catalog decode (and is likewise ineligible before download or benchmark). A row whose `bench_gate.provenance.source != "omlx_seeded"` that nonetheless carries a `bench_gate.gate_seed` is equally a catalog-integrity failure that MUST fail closed at catalog authoring, lint, and signing, and at CLI catalog decode (it MUST NOT be treated as a benign extra field — carrying seed identity on a non-provisional row is exactly the provenance-laundering this rule closes). `gate_seed` records the oMLX snapshot and derivation inputs used to produce the provisional advisory `min_sustained_tps`; it is not runtime evidence and does not admit or promote a provider.
- `bench_gate.gate_seed.target_cell` is the canonical normalized cell identity the seed is derived from and MUST carry `chip_normalized`, `ram_gb`, `model_key`, `quant`, and `context`. It binds the seed to exactly ONE normalized chip/RAM/model/quant/context cell; `board_p25_tg` and `observations_used_n` are the p25 and observation count OF THAT ONE cell. `target_cell.model_key` MUST equal the enclosing catalog row's normalized `model_key`, and `target_cell` model/quant/context MUST be consistent with the row's model identity; a seed whose `target_cell` targets a different model than its row is a catalog-integrity failure (§12.4, AC-OMLX-14). `bench_gate.gate_seed.omlx_snapshot_sha256` is a lowercase 64-hex digest of the immutable oMLX snapshot / observation manifest the observations were drawn from, so a validator can pin the observation set. Observations spanning more than one normalized cell (a mix of chips, RAM classes, models, quants, or context lengths) MUST NOT be aggregated into one seed; a `gate_seed` whose observations are not all within its declared `target_cell` is a catalog-integrity failure.
- `bench_gate.gate_seed.observations_used_n` is a positive integer (`>= 1`; and it MUST be `>= K`, the §12 oMLX seed threshold). It is the minimum post-dedup/outlier oMLX **observation** count within the single `target_cell` above (not a count of distinct cells). `board_release_tag` MUST identify a stable oMLX release, not a `.dev` prerelease. `board_p25_tg` MUST be the filtered 4k-token, matching-quantization p25 generation (decode) throughput of that cell after duplicate and outlier handling. `engine_delta_applied` MUST record the runtime delta used by the §12 seed formula and MUST be the exact `engine_delta` value bound into that formula. `mtp_discounted` MUST be `true` when MTP or speculative-decode board rows were discounted; accelerated rows that cannot be excluded or discounted MUST NOT seed a gate.
- The seed formula is binding: `min_sustained_tps` on an `omlx_seeded` row MUST equal `max(8, floor(board_p25_tg * engine_delta_applied * 0.90))` exactly, using the row's own `gate_seed` values (§12). A `min_sustained_tps` that does not equal that computed value is a formula mismatch and a catalog-integrity failure (fail-closed per the semantic-failure rule below).
- Field-laundering is forbidden: oMLX data MAY seed ONLY `bench_gate.min_sustained_tps` and its `gate_seed` metadata. An `omlx_seeded` row (or its seed) MUST NOT create or change `min_ram_gb`, `min_bandwidth_tier`, `runtime_status`, model identity (`model_key`/`model_revision`/`model_sha256`), demand-rank, rate-card/pricing, or any admission/routing field; any such row is a catalog-integrity failure. An oMLX-derived `min_ram_gb` in particular is forbidden because SPEC-032 would consume it for `autotune_model_cap_exceeded` and hard-block a provider on unattested data (§12.4, AC-OMLX-13).
- `gate_seed` freshness reference: `seeded_at` is the seed derivation time and is the reference point for the §12 120-day date window (oMLX rows used for the seed MUST be dated within 120 days of, and on or after 2026-05-01 relative to, `seeded_at`). An `omlx_seeded` row whose `seeded_at` (or underlying board snapshot) is older than the 120-day freshness window is ineligible and MUST be re-seeded; a seed MUST NOT remain provisional indefinitely (§12).
- Semantic seed failures fail closed on the CATALOG/CLIENT paths only. A `.dev` `board_release_tag`, undiscounted MTP/speculative-decode source rows (`mtp_discounted` false while accelerated rows were used), duplicate or cross-bucket cells, an invalid/out-of-order/future `seeded_at` or `measured_at` timestamp, a stale-beyond-window seed, or a seed-formula mismatch is a catalog-integrity failure. Such a row MUST fail closed at catalog authoring, lint, and signing, and at CLI catalog decode, and MUST NOT be downloaded, benchmarked, donor-committed, or recommended (paid-default or donor selection). It is not merely "does not seed a gate" — it fails closed on every one of those paths. A row-level oMLX `gate_seed` integrity failure MUST NOT affect or block any provider's SPEC-032 verified-hardware coordinator admission: oMLX data (valid or invalid) NEVER hard-blocks a provider. Provider admission is governed solely by verified-hardware evidence (SPEC-032), which does not read `bench_gate` advisory/seed fields.
- `runtime_status` is one of `candidate`, `listed`, `recommendable`, or `blocked`. Only `recommendable` rows may become paid defaults, and the demand-rank row must also have `recommendable: true`.

**Ladder semantics (amended v0.10.0).** The four `runtime_status` values are a graduation ladder, not four unrelated labels. This revision makes `listed` the cheap intake tier so a model key can be admitted to the catalog for identity and discovery long before the operator is ready to make it a paid default:

|| `runtime_status` | Minimum requirements | What it grants | What it never grants |
||---|---|---|---|
|| `candidate` | Row identity only (`model_id` plus, for downloadable rows, `model_revision` and `model_sha256`). If the row has a §3.7 artifact-feed entry, its `primary_artifact_id` MUST name a schema-valid `mlx_safetensors` artifact whose `source_ref`, `hash_algorithm`, and `hash` correspond to the row's `model_id`/`model_revision`/`model_sha256`; that artifact and every other entry MAY all still be `declared`. | Operator staging of a row before its artifacts are verified; local diagnostics; local-only unpaid donor-mode selection under §7.2 and §8, authorized by the row's own signed `model_revision`/`model_sha256`. | Not BYOM catalog-matchable, not probe-eligible, never a paid default, never SPEC-047 `catalog_matched`, never `catalog_priced`, never `settlement_capable`. |
|| `listed` | Row identity, **plus at least one artifact with `verification_status == "verified"` in the §3.7 artifact feed**, plus the §16 intake rule. No `rate_class` and no rate row are required. | Buyer-visible discovery of the model key; SPEC-047 `catalog_matched` identity for a BYOM candidate whose artifact hash matches a verified artifact of this row; SPEC-047 `sandbox_probe_only` and `network_visible_unpriced` admission; donor-mode selection subject to §5 and AC-22. | Never a paid default, never `catalog_priced`, never `settlement_capable`, never priced buyer routing. A `listed` row carries no earning claim. |
|| `recommendable` | Everything `listed` requires, **plus a `rate_class` (§3.3.1) that resolves to a published rate-card row**, plus demand-rank `recommendable: true`, plus the existing operator admission and §5 gates. | Paid-default eligibility for `autotune --recommend`; SPEC-047 `catalog_priced` and, when SPEC-022 route-time and receipt preconditions hold, `settlement_capable`. | Nothing in this ladder relaxes §5, SPEC-022, SPEC-032, or SPEC-044 gates. |
|| `blocked` | Operator withdrawal for safety, licensing, runtime, or economics reasons. | Diagnostic display only. | Never downloaded, benchmarked, donor-committed, or recommended. |

**What `candidate` means, and what it does not (amended v0.10.0).** `candidate` is **operator staging**. It is the tier at which a row exists and can be worked on before the operator has confirmed its artifacts against real bytes, so a `candidate` row's §3.7 artifact-feed entries MAY all carry `verification_status: "declared"`. Three scoping rules follow and are normative:

1. The §3.7.4 verified-primary field rule and the §3.7.5 verified-primary consistency check both apply to candidate-catalog rows whose `runtime_status` is `listed` or `recommendable`. A `candidate` row is out of scope for the `verified` requirement in both. Its `primary_artifact_id` MUST still name a schema-valid `mlx_safetensors` artifact whose `source_ref`, `hash_algorithm`, and `hash` correspond to the row's `model_id`, `model_revision`, and `model_sha256`; that artifact MAY carry `verification_status: "declared"`.
2. The §16.1 P1 verified-artifact precondition is a precondition for **entering `listed`** (and therefore, transitively, `recommendable`). It is not a precondition for authoring a `candidate` row.
3. A `candidate` row is **never** BYOM-matchable, never probe-eligible, and never reaches SPEC-047 `catalog_matched`, `catalog_priced`, or `settlement_capable`. No provider-supplied artifact hash matches a `candidate` row, whatever the artifact feed says about it.

This does not change the §3.2 rule above that every downloadable row — `candidate`, `listed`, or `recommendable` — MUST include both `model_revision` and `model_sha256`. That rule governs **local download authorization by the row's own signed identity**, which is what §7.2 and §8 donor mode exercise on a `candidate` row and which is unchanged by this revision. The artifact feed's `declared` / `verified` distinction governs a different thing: whether an artifact-feed entry may act as a **network-visible catalog identity** for matching, pricing, or settlement. A `candidate` row is downloadable locally by its signed row hash and is simultaneously matchable by nobody over the network; those two statements are consistent because they are about different boundaries.

Graduation is monotonic in privilege but not in direction: a row may be demoted from `recommendable` to `listed`, or moved to `blocked` out of band, at any time (§16). Promotion from `listed` to `recommendable` for an `omlx_seeded` row remains governed by §5 and §12 and remains PROHIBITED in Stage 1; the v0.10.0 intake rule does not activate the §12 Stage-2 automation and does not create a second promotion authority.

**The candidate catalog gains no new fields in this revision.** `rate_class`, artifact sets, and intake metadata are deliberately NOT added to the candidate-catalog rows. The deployed CLI Swift strict decoder (`AutotuneStrictJSON.validateCandidate`) and the coordinator/generator validators enumerate the exact allowed row keys and fail closed on anything else, so a new candidate-row field would reproduce the #813 forward-incompatibility trap documented in §12.2 and fail-close the fleet. Those fields live in the separate signed artifact feed defined in §3.7, which every v0.1 consumer simply never fetches.

The table below lists the current `published-2026-07-29-inband-provenance-v1` signed candidate-catalog rows and gate values. The baked JSON release artifact MUST also include a release-pinned `model_revision` and `model_sha256` for every non-`blocked` row; the long immutable bindings are omitted from this table for readability.

The baked and served static candidate catalog MUST contain at least these rows:

|| model_key | model_id | min_ram_gb | min_bandwidth_tier | min_sustained_tps | max_4k_ttft_ms | runtime_status |
||---|---|---:|---|---:|---:|---|
|| `meta-llama/llama-3.1-8b-instruct` | `mlx-community/Meta-Llama-3.1-8B-Instruct-4bit` | 12 | `C` | 15 | 2500 | `recommendable` |
|| `openai/gpt-oss-20b` | `mlx-community/gpt-oss-20b-MXFP4-Q8` | 24 | `C` | 15 | 2500 | `recommendable` |
|| `qwen3-32b` | `mlx-community/Qwen3-32B-4bit` | 48 | `B` | 15 | 4000 | `recommendable` |
|| `qwen3-coder-30b-a3b-instruct` | `mlx-community/Qwen3-Coder-30B-A3B-Instruct-4bit` | 28 | `C` | 20 | 3500 | `recommendable` |
|| `qwen2.5-coder-32b-instruct` | `mlx-community/Qwen2.5-Coder-32B-Instruct-4bit` | 48 | `A` | 20 | 3500 | `recommendable` |
|| `google-gemma-4-26b-a4b-it` | `mlx-community/gemma-4-26b-a4b-it-4bit` | 28 | `C` | 10 | 3000 | `recommendable` |
|| `nvidia/nemotron-3-nano-30b-a3b` | `mlx-community/NVIDIA-Nemotron-3-Nano-30B-A3B-4bit` | 32 | `C` | 30 | 3000 | `recommendable` |
|| `meta-llama/llama-3.2-3b-instruct` | `mlx-community/Llama-3.2-3B-Instruct-4bit` | 4 | `C` | 15 | 2500 | `recommendable` |
|| `qwen3-8b` | `mlx-community/Qwen3-8B-4bit` | 12 | `C` | 15 | 4500 | `recommendable` |

The current signed catalog carries these in-band `bench_gate.provenance` classifications:

|| model_key | source | hardware | notes |
||---|---|---|---|
|| `meta-llama/llama-3.1-8b-instruct` | `no_throughput_bench` |  | #744 audit: gate row had no throughput benchmark. |
|| `meta-llama/llama-3.2-3b-instruct` | `no_throughput_bench` |  | #744 audit: gate row had no throughput benchmark. |
|| `openai/gpt-oss-20b` | `measured_single_host` | `M5 32GB` | #744 audit: measured single-host row; #745 blocks trusted gate re-derivation. |
|| `qwen3-32b` | `never_benched` |  | #744 audit: high-memory row was never benched; values unchanged. |
|| `qwen3-coder-30b-a3b-instruct` | `measured_single_host` | `M5 32GB` | #744 audit: measured single-host row; #745 blocks trusted gate re-derivation. |
|| `qwen2.5-coder-32b-instruct` | `policy` |  | #744 audit: gate set by operator policy to broaden eligibility. |
|| `google-gemma-4-26b-a4b-it` | `measured_single_host` | `M5 32GB` | #744 audit: measured single-host row; #745 blocks trusted gate re-derivation. |
|| `nvidia/nemotron-3-nano-30b-a3b` | `runtime_validated_only` |  | #744 audit: runtime validated only; no trusted throughput gate. |
|| `qwen3-8b` | `measured_single_host` | `M5 32GB` | #744 audit: measured single-host row; #745 blocks trusted gate re-derivation. |

`blocked` rows may be shown only as diagnostics when useful; they are never downloaded, benchmarked, or recommended by default. The current signed candidate catalog has no blocked rows; Gemma and Nemotron are `recommendable` after `mlx-swift-lm` runtime validation and coordinator rate-card rollout.

#### 3.2.1 Artifact byte sources (v0.19.0)

**SPEC-023-R020 — Hash-authoritative byte sources.** Where the bytes of a
signed row's snapshot come from is not an authority. Only the canonical
manifest digest above, compared with the signed row's `model_sha256`,
decides whether bytes are the signed snapshot.

1. The CLI MUST try `huggingface.co` first, by `model_revision`. When that
   fails for any reason other than the caller's deadline or cancellation,
   it MUST try, in order: content-addressed mirrors from
   `MACPROVIDER_MODEL_MIRRORS` (HTTPS base URLs), the Malibu mirror
   `https://models.malibu.tech`, then an `HF_ENDPOINT` whose host is not
   huggingface.co (the Hugging Face API and resolve layout on that host).
   Non-HTTPS bases and bases with credentials, query, or fragment are ignored.
   If no source delivers the snapshot, the diagnostic MUST identify each
   rejected operator-mirror entry by its one-based position and accepted URL
   shape, without echoing the raw value or any possible credential.
   After huggingface.co fails at the transport level once in a run, later
   snapshots in that run MAY try the fallback sources first and
   huggingface.co last.
2. A content-addressed mirror serves `<base>/<model_sha256>/manifest`, the
   exact canonical manifest bytes defined above, and
   `<base>/<model_sha256>/files/<relative path>` for each entry. The CLI MUST
   check that the manifest bytes SHA-256 to the signed `model_sha256` before
   fetching any file, MUST apply the path rules above to every manifest
   entry, and MUST reject a file whose size or SHA-256 differs from its
   entry. A mirror is never used for a row without `model_sha256`.
3. `HF_TOKEN` MUST be sent only to huggingface.co. A Hugging Face request
   may redirect only to the Hugging Face CDN hosts; a mirror request, for
   metadata and files alike, may redirect to any HTTPS host and never
   carries `Authorization`.
4. Every source writes into a fresh staging directory and publishes it by
   atomic move. The full canonical verification above still runs before
   benchmark, adoption, or serve; a mirror's per-file checks do not replace
   it.
5. On the recommend path, when no source delivers a candidate's snapshot,
   that candidate MUST be skipped as unavailable with its diagnostic, not
   fail the whole run. The caller's deadline and cancellation still stop the
   run. Upgrade prefetch stays fail-closed.
6. A verified durable-store copy of the pinned snapshot MUST satisfy the
   recommend path without a Hugging Face cache snapshot and without any
   download.
7. When an existing cache snapshot fails verification and its volume has at
   least three times the snapshot's size free, the CLI MUST move it into one
   quarantine slot per model repository
   (`models--<org>--<name>/macprovider-quarantine/`), replacing any earlier
   quarantined copy, instead of deleting it; with less room it deletes the
   snapshot as before, so repair never needs more disk than it used to. The
   slot is removed once a verified replacement is published.

#### 3.2.2 Offline import (v0.19.0)

**SPEC-023-R021 — `models import`.** `models import <key> --from <dir>`
MUST resolve the signed row the same way `models verify-artifact` does and
MUST NOT use the network for bytes. From a mirror tree (`manifest` plus
`files/`) it copies exactly the files the manifest names, after checking the
manifest against `model_sha256`. From any other directory it copies every
regular file, following symlinks (a Hugging Face cache snapshot links into
`blobs/`) and ignoring `.DS_Store` and `._*` platform metadata and a top-level `.cache/` (the download state `hf download --local-dir` writes). Copies are
new regular files in a staging directory outside the durable root. Only a
staging tree whose canonical digest equals `model_sha256` is adopted into
the durable store; a mismatch adopts nothing and exits 3. The command never
changes config or the active model.

### 3.3 Rate card

The recommendation engine fetches the current rate card from `https://coordinator.malibu.tech/v1/rate-card` and its detached sidecar from `https://coordinator.malibu.tech/v1/rate-card.sig`. Live rate-card bytes MUST be verified before paid recommendation uses them. Transport/HTTP unavailability may use the baked rate-card snapshot compiled into the installer/CLI release and emit `rate_card_fallback_used`; missing/malformed sidecar, unknown signer, invalid signature, invalid schema, policy mismatch, valid older-than-baked bytes, or future bytes MUST additionally emit `rate_card_integrity_failure` or `rate_card_update_required` as applicable and block paid recommendation. A rate card whose `generated_at` is 14 days old or older MUST emit `rate_card_stale`; the stale warning is advisory and MUST NOT block paid recommendation by itself, including beyond 30 days.

`GET /v1/rate-card` is a read-only coordinator endpoint. It MUST NOT alter billing, settlement, routing, provider state, request logs, `RateCardEntry`, settlement arithmetic, or coordinator-held signing material. It is public-read because it exposes only prices already used for buyer/provider economics; no provider or buyer credential is required. Production serves literal signed `rate-card.json` bytes loaded from disk after Ed25519 verification at startup. Unconfigured local/development coordinators may compute the same recommendation-only projection from `Rewards.RateCard`, `Rewards.ProviderShare`, `Rewards.GlobalMultiplier`, and `stats.rollup.usd_per_million_credits`; clients still require the sidecar before trusting live bytes.

Repository routing contract:

- The handler lives on the coordinator buyer HTTP mux (`buyer_port: 8443`), not the provider/operator mux (`provider_port: 8444`).
- Production nginx MUST include exact `location = /v1/rate-card` and `location = /v1/rate-card.sig` allow-through blocks before the generic `location /v1/ { return 404; }` block in `phase4-coordinator/dist/nginx-coordinator.malibu.tech.conf`.
- The nginx locations proxy to `http://127.0.0.1:8443/v1/rate-card$is_args$args` and `http://127.0.0.1:8443/v1/rate-card.sig$is_args$args`, forward `Host`, `X-Real-IP`, `X-Forwarded-For`, and `X-Forwarded-Proto`, and do not require `Authorization`.

The published rate-card JSON schema (FeedSchema-A, also the v0.10.3 closed set) is:

```json
{
  "version": "string",
  "policy_version": "autotune-policy-v1",
  "generated_at": "RFC3339 timestamp",
  "usd_per_million_credits": 1.0,
  "rows": {
    "<model_key>": {
      "prompt_rate_per_mtok": 0,
      "prompt_cache_hit_rate_per_mtok": 0,
      "completion_rate_per_mtok": 0,
      "provider_share_bps": 9000,
      "global_multiplier_ppm": 1000000
    }
  }
}
```

v0.10.3 `AutotuneStrictJSON.exactKeys` and `catalog-release.py` allow **exactly** those top-level keys and the five per-row credit/share/multiplier fields. A published feed carrying `source_snapshot` or any other extra key is `rate_card_integrity_failure` and **blocks paid recommendation**. FeedSchema-B MAY add `source_snapshot` to the published bytes only after a bridge CLI, a coordinator parser that allowlists the same keys, and previous-stable at or after that bridge have shipped — the artifact-feed Stage A/B pattern in §3.7.8. Until then the digest bind is an authoring-ledger field (§3.3.2 rule 1), not a served-feed field. `version` hashing in the four steps below is unchanged.

`prompt_rate_per_mtok`, `prompt_cache_hit_rate_per_mtok`, and `completion_rate_per_mtok` are coordinator credits per million tokens, matching `phase4-coordinator/internal/billing/formula.go::RateCardEntry` semantics and ledger `*_rate_per_mtok` columns. `usd_per_million_credits` is the active `stats.rollup.usd_per_million_credits` conversion used for recommendation math; v0.1 expects `1.0` but the signed endpoint value is authoritative. A model is rate-card-enabled for recommendation if lookup succeeds by exact key, by Wave 0b `normalizeModelKey`, or by the coordinator `default` row after those specific lookups miss. When the `default` row is used for a non-`default` candidate, `recommended_model` remains the catalog model key and the CLI emits `rate_card_default_tier_used`. Missing `provider_share_bps` or missing `prompt_cache_hit_rate_per_mtok` is non-compliant for fetched rate-card rows.

`version` is a recommendation-projection version, not the existing billing snapshot hash. It is the lowercase hex SHA-256 of the canonical projection bytes after config load:

1. Build a JSON object containing only `usd_per_million_credits`, `provider_share_bps`, `global_multiplier_ppm`, and `rows`.
2. Sort `rows` by normalized model key.
3. Serialize JSON with sorted object keys, no insignificant whitespace, decimal integers for all rates/BPS/PPM values, and decimal number syntax for `usd_per_million_credits`.
4. Exclude unrelated config and ledger fields, including `policy_version`, `generated_at`, quarantine/force-void state, request-log state, operator settings, and settlement runtime state.

#### 3.3.1 Class rate rows (v0.10.0)

Pricing is expressed by **model class**, market-pegged per the `RESEARCH_224` executive recommendation (anchor USD to buyer market price rather than to provider USD, with market-pegged completion credits per class). The mechanism is an authoring-time expansion. It changes no published feed schema and no billing code.

**SPEC-023-R005:** A catalog release MUST support class-declared pricing under all of the following rules.

1. **Closed class enum.** `rate_class` is one of `class-3b`, `class-8b`, `class-20b-moe`, `class-30b-moe`, `class-32b`, `class-70b`, `class-120b-moe`. The enum keys on parameter scale and dense-vs-small-active-MoE shape, because those two properties are what both the buyer market price and the §5 hardware gates actually track. Extending the enum is a SPEC-023 revision, not an operator edit. A `recommendable` row MUST declare a `rate_class`; a `candidate` or `listed` row MAY omit it.
2. **Where `rate_class` lives.** The model key's `rate_class` is carried on its §3.7 artifact-feed model entry. It MUST NOT be added to the candidate-catalog rows for the forward-compatibility reason stated in §3.2 and §12.2. If a future activation gate, mirroring §12.2, establishes that every deployed candidate-catalog consumer accepts unknown row keys, `rate_class` MAY additionally be mirrored into the candidate row; until then the artifact feed is its sole carrier.
3. **The rate-card SOURCE gains a `classes` block carrying credit rates ONLY.** The rate-card authoring source document (the catalog release generator's input) is a **named, versioned, never-published artifact**: `rate-card-source.json`, carrying `"schema_version": "macprovider.rate-card-source.v1"`. It is committed with the release inputs, is read only by the release generator, and is **never served at `/v1/rate-card`, never baked into a CLI release payload, never bound in `release.json`, and never recorded in the release-ledger feed set** — it is authoring input, not a published feed, and the published `rate-card.json` is materialised FROM it and is never equal to it. Its top level is the exact closed set `{schema_version, generated_at, policy_version, usd_per_million_credits, provider_share_bps, global_multiplier_ppm, rows, classes}`, where `usd_per_million_credits`, `provider_share_bps`, and `global_multiplier_ppm` are the **release-global** values rule 4 materialises onto every published row, `rows` is an object mapping a normalized model key to an explicit row carrying exactly the three credit-rate fields (v0.22.52: or a SPEC-005 exact model-key alias at exactly its target row's rates), and `classes` is the object defined in the rest of this rule. Both `rows` and `classes` MAY be empty objects but MUST be present. An unknown top-level key, a missing top-level key, a wrong-typed value, or a `rows`/`classes` entry carrying any field beyond the three credit-rate fields MUST fail the release closed before signing, exactly as an invalid published feed does (AC-CAT-9). Naming and closing the source schema is what makes class expansion reproducible from named release inputs and its test fixtures portable; it changes no published bytes. The `classes` object maps each `rate_class` to **exactly the three credit-rate fields** a §3.3 row prices with: `prompt_rate_per_mtok`, `prompt_cache_hit_rate_per_mtok`, and `completion_rate_per_mtok`. A class entry MUST NOT carry `provider_share_bps` or `global_multiplier_ppm`, and a release whose rate-card source declares either on a class MUST fail closed at generation.

   `provider_share_bps` and `global_multiplier_ppm` are **release-global values, not per-class and not per-model**. The coordinator holds them exactly once, as `rewards.provider_share` and `rewards.global_multiplier` (`phase4-coordinator/internal/config/config.go`, `RewardsConfig`), while every `rewards.rate_card` row in `phase4-coordinator/dist/coordinator.yaml` carries only the three credit fields (`RateCardEntry`). A per-class share or multiplier is therefore not representable in the billing fallback the expansion writes into, and permitting one would let signed recommendation economics diverge from actual coordinator billing while rule 6 keeps billing code untouched. The generator applies the release-global values to every expanded row at expansion time, and those values MUST equal the coordinator globals of the release being published (rule 9).

   The published, signed `rate-card.json` served at `/v1/rate-card` MUST remain exactly the §3.3 schema — `version`, `policy_version`, `generated_at`, `usd_per_million_credits`, and a flat `rows` map — with no `classes` key and no per-row class field. Each published row still carries `provider_share_bps` and `global_multiplier_ppm` as §3.3 requires; they are materialised from the release-global values and are identical across every row of a release.
4. **Expansion is the generator's job, and its field mapping is exact.** For every model key whose artifact-feed entry declares a `rate_class`, the catalog release generator MUST emit a concrete per-model row into the published `rate-card.json` `rows` map and into the coordinator inline fallback rows (`phase4-coordinator/dist/coordinator.yaml`, `rewards.rate_card:`), materialised from that class's values. The JSON-to-YAML mapping is exactly:

   | rate-card source / published `rows` field (JSON) | coordinator field (YAML) | Go binding | Scope |
   |---|---|---|---|
   | `prompt_rate_per_mtok` | `rewards.rate_card.<key>.prompt_credits_per_mtok` | `RateCardEntry.PromptCreditsPerMtok` | per row |
   | `prompt_cache_hit_rate_per_mtok` | `rewards.rate_card.<key>.prompt_cache_hit_credits_per_mtok` | `RateCardEntry.PromptCacheHitCreditsPerMtok` | per row |
   | `completion_rate_per_mtok` | `rewards.rate_card.<key>.completion_credits_per_mtok` | `RateCardEntry.CompletionCreditsPerMtok` | per row |
   | `provider_share_bps` | `rewards.provider_share` | `RewardsConfig.ProviderShare` | release-global; `bps / 10000` |
   | `global_multiplier_ppm` | `rewards.global_multiplier` | `RewardsConfig.GlobalMultiplier` | release-global; `ppm / 1000000` |

   The three credit values are integers on both sides and are copied without rounding, unit conversion, or defaulting; a generator that would have to round to emit a row MUST fail the release closed instead. The last two rows of the table are release-global on both sides and MUST NOT be written into any coordinator `rewards.rate_card` row. The model key used on both sides is the same normalized key (§3.3, SPEC-005 §5.5 `NormalizeModelKey`). Expansion MUST be deterministic and MUST be reproducible from the release inputs alone.
5. **Precedence: explicit model row beats class expansion.** When the rate-card source declares an explicit row for a model key, that row's three credit values are published verbatim — with the release-global `provider_share_bps` and `global_multiplier_ppm` materialised onto the published row as rule 4 requires — and the class expansion for that key MUST be discarded. Class expansion fills only keys that have no explicit row. The generator MUST fail closed on a key whose explicit row and class expansion disagree only through an ambiguous or partial override; an override is all-or-nothing per model key.
6. **Lookup order is unchanged; the money-table owner is SPEC-005-R011.** Because the published rate card still contains one concrete row per model key, SPEC-005 §5.5 resolution **order** — exact key, then `NormalizeModelKey`, then the `default` row — is unchanged. `rate_class` is never sent on the wire, never stored on a ledger row, and never read by `RateFor`. MoneyTable-A/B (SPEC-005 §5.6) name the **source** of that map. The v0.10.0 sentence "this revision does not amend SPEC-005" is historical.
7. **Invariant: a `recommendable` row MUST resolve to a rate row.** For every candidate-catalog row with `runtime_status == "recommendable"`, the published rate card MUST contain a row reachable by exact key or by `NormalizeModelKey` for that model key. Reaching only the `default` row does not satisfy this invariant at authoring time, even though §3.3 and AC-15 keep the `default` fallback available at runtime for fresh-install recovery. A release that violates this invariant MUST fail closed at generation.
8. **No silent class-expansion repricing.** The first catalog release that introduces class expansion as an **authoring refactor only** MUST publish a `rate-card.json` whose `rows` map is byte-identical to the immediately preceding release's `rows` map. A v0.12.0 **market-pegged** cut is a separate, explicitly reviewed **repricing** release and is exempt from that byte-identical invariant. On a market-pegged cut, `classes` MUST be `{}` or the generator MUST fail closed if any `recommendable` published row was materialised from a class rather than from the engine proposal. Exception (v0.22.25): a §3.3.2 rule 3 class-priced key is priced by its declared class or its `operator_rates`, never by the proposal. Retaining the previous rate-card row because a key is absent from the proposal is forbidden.
9. **Generated-feed / billing-config parity is a release gate, scoped by MoneyTable belt.** MoneyTable-A: before signing, the published `rate-card.json` `rows` map and coordinator `rewards.rate_card` MUST agree row-for-row under the rule-4 mapping (same key set, same three credit values), including extra/missing keys. MoneyTable-B: yaml MAY contain only `default`; extra per-model yaml keys fail config load; parity is signed feed vs the in-memory card `RateFor` uses. Either belt: `provider_share_bps` / `global_multiplier_ppm` MUST equal yaml globals after unit conversion. Under MoneyTable-A a committed release that changes only rate-card rows MAY go live without a runtime release only through `SPEC-023-R019` (§3.7.10), which installs the commit's yaml block verbatim and applies it with the signed card in one SIGHUP (SPEC-005-R013); a change to the globals stays a runtime release.

The intended v0.10.0 class assignment for the current signed catalog is recorded here as an illustrative operator mapping, not as normative catalog content: `class-3b` — `meta-llama/llama-3.2-3b-instruct`; `class-8b` — `meta-llama/llama-3.1-8b-instruct`, `qwen3-8b`; `class-20b-moe` — `openai/gpt-oss-20b`; `class-30b-moe` — `google-gemma-4-26b-a4b-it`, `qwen3-coder-30b-a3b-instruct`, `nvidia/nemotron-3-nano-30b-a3b`; `class-32b` — `qwen3-32b`, `qwen2.5-coder-32b-instruct`; `class-120b-moe` — `openai/gpt-oss-120b`; `class-70b` is reserved. **v0.12.0:** those class credit tables MUST NOT price a market-pegged recommendable row.

#### 3.3.2 OpenRouter market snapshot (v0.12.0)

**SPEC-023-R008:** Rate-card and demand-rank **authoring** for `recommendable` keys MUST follow this rule. Activation is four belts (do not overload artifact-feed Stage A/B):

| Belt | When | Published feed keys | `RateFor` source | Scoring demand term |
|---|---|---|---|---|
| FeedSchema-A | this CLI generation | v0.10.3 closed set only | (see MoneyTable) | Score-A |
| FeedSchema-B | after bridge CLI + coordinator parser + previous-stable | MUST add `or_completion_tokens_30d` on every recommendable row before Score-B may enable; MAY add `source_snapshot` / `or_requests_30d` | (see MoneyTable) | Score-B |
| MoneyTable-A | until coordinator PR | signed feed authors; yaml required parity copy | yaml | — |
| MoneyTable-B | separate coordinator PR | signed feed | verified signed-feed bytes; yaml `default`+globals only | — |
| Score-A | shipped CLI | — | — | `demand_weight` (existing formula) |
| Score-B | after FeedSchema-B | — | — | `demand_share` among §4 `eligible_rows` |

1. **One fetch, two proposals, no apply.** `fetch` writes a snapshot. `compute` reads that snapshot plus `scripts/openrouter_pricing_policy.json` and writes a rate-card proposal and a demand-rank proposal. The engine MUST NOT write published catalog files, MUST NOT write coordinator yaml, and MUST NOT sign. A mapped recommendable key outside the demand cohort is fetched and priced from its endpoints (rule 3). (v0.22.56) A mapped key with **no liquid paid endpoint** (rule 4), a mapped key the OpenRouter `/models` catalog does not list (rule 3), and a rule 5a advisory hold are **held**: compute emits the key in the rate-card proposal's `held` bucket (proposal schema 3) with `proposed_rates` equal to its exact current rate-card row and a reason, and prices every other key. (v0.22.57) Its demand-rank proposal row, and the row of every recommendable derived key, has `rank: null` and `demand_weight` equal to `min(its current demand_weight, the demand_weight of the lowest-ranked cohort key in the proposal)`, so a key with no demand signal is held on the cohort's scale and never outweighs a ranked key. Compute fails closed when a key must be held and no current demand rows are given, or when no mapped key has a demand rank. Non-null ranks in the proposal are unique. A held entry is an explicit proposal at the current rate, not a partial rate card and not retention-on-absence: the key is named in the snapshot and in the proposal, and rule 2 verifies the rate. A key that fails for any other reason (an inconsistent endpoint document, a static policy blocker, a derived row whose base has no rate) is `blocked` with no proposed rate, and rule 2 named ingest fails closed while a `recommendable` key is blocked. A derived row (rule 3) takes its base's proposed rates. A class-priced key (rule 3) is neither unmapped nor proposed.
2. **Named ingest.** `catalog-release` MUST take the rate-card proposal and demand proposal as named release inputs. It MUST recompute both from `(snapshot bytes, policy bytes, engine bytes)` and fail closed unless the three credit fields and Score-A `demand_weight` bytes-equal the recomputation. The bind is an **unpublished** sidecar `market-peg-bind.json` with `"schema_version": "macprovider.market-peg-bind.v1"` and the exact closed set `{schema_version, content_digest, policy_digest, engine_sha256, ranking_window_end_date}`. (v0.22.57) It is archived with the release's market inputs under `docs/research/openrouter-snapshots/<release_id>/` and is never committed in the signed catalog directory; it is never served at `/v1/*`, never baked into a CLI payload, and MUST NOT be added to published `release.json` exact keys or to a v3 ledger row (those closed sets stay `{schema_version, release_id, generated_at, policy_version, feeds}` and `{generated_at, policy_version, feeds, artifact_bindings, intake_decision_sha256}`). A later ledger v4 MAY hash this sidecar; this revision MUST NOT extend v3. `catalog-release` MUST fail closed on an unknown sidecar key, a missing required key, or `engine_sha256` that does not match the engine bytes it executed. (v0.22.56) The recomputation runs against the release's own rate card and demand feed. Every `held` and derived row's published rates MUST equal its proposed rates. When `generate` or `verify` is given the previous signed release, every held row MUST also equal the previous release's row, and every key with no demand rank in the snapshot MUST have `demand_weight` equal to `min(previous release weight, lowest cohort weight)`, so a hand-edited held rate or weight fails closed. (v0.22.57) Ingest compares both `demand_weight` and `rank` of every recommendable non-class-priced key, derived keys included, with the replayed proposal. A published demand feed whose non-null ranks are not unique fails validation. `verify` replays the peg when given `--market-peg-dir <dir>`, a directory holding `openrouter-rate-card-proposal.json`, `openrouter-demand-rank-proposal.json`, `openrouter-pricing-snapshot.json`, `openrouter_pricing_policy.json` and `market-peg-bind.json`; with `--previous-release-dir` it also checks held rows and held weights against the previous release, and without it prints a NOTICE that they were not checked. A market-pegged `generate` fails closed without `--previous-release-dir` once an artifact-bound release exists.
3. **Policy covers every recommendable key.** Including `meta-llama/llama-3.2-3b-instruct`, `meta-llama/llama-3.1-8b-instruct`, and `qwen3-8b`. The four-SKU policy is non-compliant. Rank `top_n` MUST NOT drop a mapped recommendable key: (v0.22.56) `fetch` requests the `/models/{id}/endpoints` document of every mapped key that the top-N cohort does not contain and that the OpenRouter `/models` catalog lists (a `:free` id is never fetched), and normalises it exactly as a cohort row (rule 4 filter, lower median, `excluded_provider_names`). The snapshot row carries `source_metadata.identity_resolution: "policy_mapped_outside_cohort"`, `demand.rank: null`, `demand.total_token_volume: "0"`, `demand.ranking_date` equal to the ranking window end date and `demand.ranking_model_permaslug` equal to its own id; it does not count toward `observed_model_count` or the contiguous cohort ranks. Snapshot generation fails closed unless the outside-cohort documents cover exactly those keys. (v0.22.56) Snapshot schema 7 records, in `source.fetch_metadata.mapped_models_not_listed`, the sorted unique mapped ids that are neither in the cohort nor fetched outside it. Validation fails closed unless that list is disjoint from the row ids and every mapped source id is a snapshot row or is in that list. A snapshot with a mapped key stripped out is invalid, not a held key. Schema 6 snapshots are not accepted.
   - **Derived rate rows (v0.22.56).** A key that is a variant or exact alias of a mapped model, with no OpenRouter market of its own, MAY be listed in the policy's optional `derived_rate_rows` array. Each entry is the exact closed set `{model_id, base_model_id, reason}`: `model_id` is the rate-card row, `base_model_id` is a mapped `canonical_model_id`, and `reason` is non-empty. An entry that is also mapped or class-priced, a base that is not mapped, a duplicate, or an unknown field fails validation. A derived row requires an exact rate-card row and gets its base's proposed rates (priced, unchanged or held), reported with `derived_from`. If the base has no proposed rate, the derived row is blocked. (v0.22.57) A `model_id` equal to, or normalizing to, a mapped `canonical_model_id` fails validation. A derived key has no market demand of its own; its demand row is held per rule 1, and it is excluded from rule 8's `default` minimum and from `min_provider_targets` derivation.
   - **Class-priced keys (v0.22.25).** A recommendable key with no OpenRouter market MAY instead be listed in the policy's optional `class_priced_models` array. Each entry is the exact closed set `{canonical_model_id, catalog_key, rate_class, reason}`: `catalog_key` is the candidate-catalog key, `canonical_model_id` is the rate-card row that prices it (the key itself or its `NormalizeModelKey`), `rate_class` is a §3.3.1 rule 1 class, and `reason` is a non-empty note saying why no market applies. An unknown or missing field, an unknown class, or a duplicate entry fails validation. Only a current (schema 6) policy may carry the array. (v0.22.60) An entry MAY also carry `operator_rates`, the exact closed set `{prompt_rate_per_mtok, prompt_cache_hit_rate_per_mtok, completion_rate_per_mtok}` of positive integer credits with the cache-hit rate not above the prompt rate. It is the operator-set price of that key and replaces its class rates.
   - **Coverage invariant.** Mapped market keys (`models[].canonical_model_id`) ∪ class-priced keys (`class_priced_models[].catalog_key`) ∪ the recommendable derived keys (`derived_rate_rows[].model_id`) MUST equal the recommendable keys, and the sets MUST be disjoint. A key that is both, or a recommendable key that is neither, fails compute (no proposals).
   - **Exclusion.** A class-priced key is priced only by its declared class, or by its `operator_rates` when the entry carries them. It is excluded from the rule 4 market peg, from the rate-card and demand-rank proposals (its operator-set demand-rank row is not replaced), from rule 8's `default` minimum, and from the OpenRouter listing (it carries no rule 5a pin). Its rate-card row is not reported as unmapped. Compute fails closed if the key does not resolve to its `canonical_model_id` row.
   - **No market repricing.** A market-pegged release MUST NOT change a class-priced row's price: rule 2 ingest fails closed unless the published row resolves, equals its class's rate-card-source rates (its `operator_rates` when the entry carries them), and, when the release binds an artifact feed, the policy `rate_class` equals the key's artifact-feed `rate_class`.
4. **Liquidity-filtered paid price.** [v0.14.0 — OpenRouter removed per-endpoint 30-day completion tokens; this rule supersedes the v0.12.0 volume-weighted basis, which is uncomputable.] Eligible endpoints: `status == 0`, strictly positive paid completion price, not `:free`, and a per-endpoint 30-minute text activity `perf_last_30m_by_workload.text_generation.request_count >= min_endpoint_request_count_30m` (policy default `30`). Collapse the eligible endpoints to **one representative quote per distinct provider** (the provider's lowest by completion then prompt). If fewer than `min_distinct_providers` (policy default `2`) distinct providers remain, the key is **illiquid**. (v0.22.57) A key outside the demand cohort (`identity_resolution: "policy_mapped_outside_cohort"`) is illiquid with fewer than **3** distinct liquid providers, whatever the policy quorum: a thin market with no demand signal does not move a price. **Compute `or_liquid_*` (proposal/snapshot only, not a published feed key) is the UNWEIGHTED median** (deterministic lower median) over the collapsed distinct-provider quotes' completion (and separately prompt) prices. `request_count` gates eligibility only and MUST NOT be used as a median weight (an API-controlled weight is manipulable; an unweighted median over collapsed distinct providers is not). Cheapest-print is forbidden as the published rate and as the rule-4 base. A rule-5a pin is operator-authored, not market-derived; the cheapest listing only feeds its advisory hold. Endpoints of `excluded_provider_names` providers are dropped before eligibility and quorum (v0.22.0). A 1-token $0.33 quote MUST NOT become `or_liquid_*` (it fails the request-count / distinct-provider gate). `compute` MUST bind both the request-count floor and the distinct-provider quorum recorded in each row's `liquidity_filter` to the active policy. (v0.22.56) A mapped recommendable key with no priced result (below the request floor, below the provider quorum, `:free`/zero-price only, a confirmed empty endpoint set, or absent from the OpenRouter `/models` catalog and recorded in `mapped_models_not_listed`) is **held** at its exact current rate per rule 1; every other key is still priced. Any other inconsistency in a key's endpoint document is a schema error, not a hold. Demotion from `recommendable` is a prior intake cut, not this compute. A market-pegged release prices every recommendable key: each is proposed, held at its verified current rate, derived, or class-priced. A blocked key still stops rule 2 ingest.
5. **Credit mint (SPEC-005 D6).** For prompt and completion:
   `credits_per_mtok = floor(or_liquid_usd_per_mtok × (1 - undercut) × 1_000_000 / usd_per_million_credits)`.
   Worked example: `$0.08/M × 0.80 × 1e6 / 1.0 = 64000`. A 0-credit recommendable row fails closed. `undercut` is `broad_fleet_undercut_fraction` (default `"0.20"`) for **every** mapping on a v0.12.0 cut — `coding_specialist` does not select a second formula. `prompt_cache_hit_rate_per_mtok = floor(prompt_rate_per_mtok × cache_hit_fraction)` with policy default `0.25`; fail closed if omitted, if `> prompt_rate`, or if `0` unless `cache_hit_fraction` is explicitly `0`. Do not fold `global_multiplier_ppm` into the mint; billing still applies it.
6. **48-hour stale.** A snapshot is stale iff digest-bound `ranking_window_end_date` is older than 48 hours. Mutating unbound `fetched_at` MUST NOT revive it. `content_digest` MUST include the ranking window dates.
7. **No installer live-fetch.** CLI and installer MUST NOT call OpenRouter.
5a. **OpenRouter listing pin (v0.22.0).** A mapping MAY carry `openrouter_listed` = `{prompt_rate_per_mtok, completion_rate_per_mtok, prompt_cache_hit_rate_per_mtok, evidence}`: positive integer credits reviewed by the operator, cache-hit equal to `floor(prompt × cache_hit_fraction)`, and a non-empty `evidence` note naming the reviewed snapshot and cheapest listing. Only a current (schema 6) policy with an `openrouter_listing` block may carry it.
   - The pin is the row's published rate. It is operator-authored; no market value is copied into it.
   - **Advisory hold.** The row is held when, on prompt or completion, the pin is greater than the rule-5 credits, or `pin × usd_per_million_credits / 1_000_000` is not strictly below the price of every entry of the snapshot's `pricing.listing_evidence.listings` (every `status == 0`, non-`:free`, non-excluded endpoint with a positive price on either axis, regardless of 30-minute activity; a `$0` axis always holds). A held row is emitted in the proposal's `held` bucket at its exact current rate with a reason naming each offending listing or the mint (v0.22.56; earlier revisions used `blocked` and failed ingest); `compute` still emits every other row, and rule 2 named ingest accepts the hold only at the verified current rate. The operator re-reviews and edits the pin or removes `openrouter_listed`. The check never changes a price.
   - A policy that declares `openrouter_listing` requires `listing_evidence` on every active snapshot row with `excluded_provider_names` equal to the policy's.
8. **`default` row.** A market-pegged cut MUST set `default` prompt, cache-hit, and completion credits equal to the mapped recommendable row with the **minimum** `completion_rate_per_mtok` (class-priced and derived rows are not candidates; a held mapped row is a candidate at its held rate). Recommendable keys still MUST NOT resolve only to `default` (rule 7).

### 3.4 Demand signal

The recommendation engine fetches `https://coordinator.malibu.tech/v1/demand-rank` and falls back to a baked snapshot when the signed feed fetch fails, times out, fails Ed25519 detached-signature verification, or fails schema validation. The demand signal is an **OpenRouter 30-day volume snapshot**, signed and served as static JSON. It is not a coordinator demand endpoint and MUST NOT be substituted with Malibu `/v1` served-token counts (those measure current supply, RESEARCH_229 FM-2 / FM-5).

The **published** demand-rank JSON schema at FeedSchema-A is the v0.10.3 closed set:

```json
{
  "version": "string",
  "generated_at": "RFC3339 timestamp",
  "source": "openrouter_completion_token_rank_operator_curated",
  "policy_version": "autotune-policy-v1",
  "cold_start_floor": 0.15,
  "diversification_band": 0.85,
  "rows": {
    "<model_key>": {
      "demand_weight": 0.0,
      "rank": null,
      "recommendable": false,
      "min_provider_target": 0,
      "ready_provider_count": 0,
      "supply_deficit_multiplier": 1.0,
      "min_dwell_hours": 0
    }
  }
}
```

Field rules:

- `version` is an opaque operator-controlled version string and must be persisted with the recommendation.
- `generated_at` must parse as RFC3339. A stale file is allowed in v0.1 but must add a warning when older than 14 days.
- `source` MUST remain `openrouter_completion_token_rank_operator_curated` on a market-pegged **published** feed so v0.10.3 `validated()` does not reject it. A market-pegged `catalog-release` MUST reject any other source, including `macprovider_buyer_supply_deficit_v1`.
- `cold_start_floor` must equal `0.15`.
- `diversification_band` must equal `0.85`.
- **Proposals** (not published FeedSchema-A bytes) MUST carry `or_completion_tokens_30d` and `or_requests_30d` as required non-negative integers (`0` means no history; do not omit). `or_requests_30d` is diagnostic and is **not** a `raw_score` input. If the rankings series has no request count, store `0`. FeedSchema-B MAY copy those fields onto published rows after the bridge CLI allowlists them.
- `rows.<model_key>.demand_weight` remains a finite number in `[0.0, 1.0]`. On a market-pegged cut it MUST equal `tokens_i / max(tokens_j for recommendable keys in this feed with tokens > 0)`, or `0` when `tokens_i == 0` (do **not** write `cold_start_floor` into `demand_weight`; Score-A already applies `max(weight, 0.15)`). A feed whose positive-token recommendable set is empty fails authoring closed (no divide-by-zero). Hand-typed 0.42/0.45 weights are non-compliant. Score-A `max(weight, 0.15)` **re-flattens** any SKU whose global max-norm is `< 0.15`; that is **not** a 16 GB guarantee. #1483 and Score-B are.
- `rows.<model_key>.rank` is either a positive integer OpenRouter completion-token rank or `null`.
- `rows.<model_key>.recommendable` is the operator's deployability switch.
- `rows.<model_key>.min_provider_target` is the desired buyer-ready provider floor.
- `rows.<model_key>.ready_provider_count` is optional, non-negative. When present and no explicit multiplier is supplied, the effective multiplier is `clamp(min_provider_target / max(ready_provider_count, 1), 0.5, 2.0)`.
- `rows.<model_key>.supply_deficit_multiplier` is optional and, when present, is authoritative in `[0.5, 2.0]`.
- `rows.<model_key>.min_dwell_hours` is optional in `[0, 720]`.
- When neither supply field is present, the effective supply-deficit multiplier is `1.0`.

### 3.5 Static JSON integrity

Fetched `rate-card.json`, `demand-rank.json`, and `autotune-candidates.json` MUST be verified before parsing into the recommendation engine:

1. Fetch `rate-card` and detached `rate-card.sig` from `https://coordinator.malibu.tech/v1/rate-card` and `https://coordinator.malibu.tech/v1/rate-card.sig`; fetch `autotune-candidates` and detached `autotune-candidates.sig` from `https://coordinator.malibu.tech/v1/autotune-candidates` and `https://coordinator.malibu.tech/v1/autotune-candidates.sig`; fetch `demand-rank` and detached `demand-rank.sig` from `https://coordinator.malibu.tech/v1/demand-rank` and `https://coordinator.malibu.tech/v1/demand-rank.sig`.
2. Parse the detached `{name}.sig` sidecar as UTF-8 JSON exactly in this shape:

```json
{
  "key_id": "streamvc-autotune-static-v4",
  "alg": "ed25519",
  "signature": "<base64>"
}
```

3. Verify `signature` as base64-encoded Ed25519 over the exact UTF-8 bytes of `{name}.json`.
4. Resolve `key_id` through the release-embedded trusted verifier keyring. The v0.6 rotation bridge contains `streamvc-autotune-static-v4` and the staged v5 verifier; unknown key IDs fail closed.
5. Parse `{name}.json` only after signature verification succeeds.
6. Reject the fetched file and use the baked snapshot only for local-safe behavior when the signature sidecar is missing/malformed, uses an unknown `key_id`, uses any `alg` other than `ed25519`, or fails verification; emit the corresponding integrity-failure warning and block paid recommendation/coordinator join.
7. Reject the fetched file and use the baked snapshot only for local-safe behavior when `generated_at` is older than the baked snapshot's `generated_at`; emit the corresponding update-required warning and block paid recommendation/coordinator join.
8. Emit `rate_card_stale` for stale `rate-card.json`, `demand_rank_stale` for stale `demand-rank.json`, or `candidate_catalog_stale` for stale `autotune-candidates.json`, but allow the fetched file when `generated_at` is 14 days old or older, including beyond 30 days.
9. Reject the fetched file and emit update-required when `generated_at` is more than 10 minutes in the future relative to the local clock.
10. Do not reject a provider/autotune static feed for age alone. Once `generated_at` crosses the 14-day stale boundary, the stale warning remains advisory for the life of the signed feed unless a non-age check in this list fails; there is no automatic 30-day expiry and no weekly restamp requirement.
11. Candidate and demand feeds selected as one live release MUST share `version`, `generated_at`, and `policy_version`; mixed releases fail closed.
12. `rate-card.json` is release-manifest-bound but versioned by the §3.3 recommendation projection hash, so its `version` MAY differ from the candidate/demand release ID. It MUST share the policy version expected by the baked rate-card snapshot.
13. **[v0.10.0, amended v0.22.13]** `autotune-artifacts.json` (§3.7) is fetched from `https://coordinator.malibu.tech/v1/catalog-artifacts` with its detached sidecar at `.../v1/catalog-artifacts.sig` and is verified through steps 2-5 above verbatim, using the same static-feed keyring. It shares the candidate release's `version`, `generated_at`, and `policy_version`, so rule 11 applies to it as well. Its failure classes are defined in §3.7.6 and differ from the feeds above in one respect: an artifact-feed failure fails closed for artifact-derived capabilities only and MUST NOT block paid recommendation or coordinator join. The shared age rules 8 and 10 apply to it as well.

oMLX schema and the whole-catalog integrity rule are phase-qualified by the §12.2
activation state. PRE-activation (before the oMLX schema is supported by every
consumer), any `omlx_seeded` row / `gate_seed` / `verified_provider_matrix` value
in a served catalog is treated as invalid/unknown schema and triggers a
whole-catalog `candidate_catalog_integrity_failure` (blocking paid recommendation
and coordinator join) — this is the activation gate working as intended.
POST-activation, a per-row semantic oMLX error decodes successfully at the
whole-catalog level and is row-scoped quarantined (§12.3), NOT a
`candidate_catalog_integrity_failure`. Whole-catalog integrity failure remains
reserved for signature failure, global-schema failure, a non-oMLX-row integrity
failure, or the pre-activation presence of the unsupported oMLX schema — never a
single post-activation malformed oMLX row.

Clients MUST keep a release-pinned verifier keyring. Key rotations require a bridge binary that embeds both old and new verifier keys before the feed signer changes. The old key remains trusted until operator telemetry establishes the retirement threshold defined by the release runbook.

### 3.6 Catalog digests: full-integrity vs admission-policy subset

Two distinct digests are computed over the selected candidate catalog, for two
distinct purposes. Conflating them is the SPEC-032 admission self-contradiction
this section resolves.

- `candidate_catalog_sha256` (the full hash, §9) is the lowercase hex SHA-256
  over the EXACT full catalog JSON bytes, including every `bench_gate` field
  (`min_sustained_tps`, `max_4k_ttft_ms`, `provenance`, `gate_seed`). It is used
  ONLY for cache identity, update/staleness detection, and byte-level feed
  integrity. It MUST NOT be used as the coordinator's verified-hardware admission
  match key, because it changes whenever an advisory-only field (including an
  `omlx_seeded` seed value) changes, which would spuriously invalidate a
  provider's verified admission.

- `admission_policy_sha256` (the admission-policy subset digest) is the lowercase
  hex SHA-256 over a canonical projection of the catalog that EXCLUDES the
  advisory `bench_gate.min_sustained_tps`, `bench_gate.max_4k_ttft_ms`,
  `bench_gate.provenance`, and `bench_gate.gate_seed` fields, and retains only the
  admission-authoritative fields (`model_id`, `model_revision`, `model_sha256`,
  `min_ram_gb`, `min_bandwidth_tier`, `runtime_status`, and `model_key`). It is
  computed by removing those excluded `bench_gate` sub-fields, sorting `rows` by
  normalized model key, and serializing with sorted object keys and no
  insignificant whitespace (same canonicalization discipline as §3.3).

SPEC-032's autotune hello-gate verified-evidence admission matching MUST match on
`admission_policy_sha256`, NOT on the full `candidate_catalog_sha256` (SPEC-032
FR-HG3/FR-HG4). This ensures (a) unattested oMLX advisory values are outside the
admission match entirely, and (b) a non-oMLX advisory-only edit (e.g. a drift
target adjustment) does not invalidate an otherwise-valid verified admission. The
implementation that computes `admission_policy_sha256` and matches admission on it
is Stage-2 prerequisite §12.2(b)(i); this section is the normative contract it
must satisfy.

#### 3.6.1 Row-continuity admission across catalog document rollover

Hello `catalog_release_id` identifies the signed candidate-catalog document a
provider process selected when `serve` started. It is document provenance and
diagnostic state; it is not, by itself, the serving model identity. A catalog
publish is therefore not allowed to kick an already-running provider merely
because the document release ID changed while the provider's selected model row
did not.

**SPEC-023-R010 — Row-continuity admission.** A coordinator MAY admit a provider
whose hello catalog document is older than the active current catalog, without
requiring a provider restart, only when all of the following are true:

1. The provider supplies a complete catalog envelope (`catalog_release_id`,
   `catalog_policy_version`, `catalog_signer_key_id`,
   `catalog_candidate_sha256`, and `catalog_row_identity`) for the document it
   selected at `serve` start. Partial catalog metadata remains incompatible.
2. The coordinator authenticates that older document through an explicit
   A-side row-continuity evidence source. Valid A-side sources are: a bounded
   operator-retained compatible-previous release; or a separately authenticated
   row-continuity record that carries the older document's release ID, body
   digest, signer key, policy version, selected model key, row identity, row
   `model_sha256`, and any SPEC-010-R007 artifact evidence needed for that row.
   The current signed catalog is only the C-side comparison input; it cannot
   authenticate A's release ID, body digest, signer, tombstone status, or
   artifact-feed lineage. The coordinator MUST verify the A-side record's
   signature/key lineage and MUST reject tombstoned release IDs. A directory
   walk over every `releases/` entry, or trusting an arbitrary release ID because
   files exist on disk, is non-conforming.
3. The active current catalog resolves the provider's `model_id` to a row whose
   row identity equals the older document's selected row identity, case-folded,
   and whose admission-authoritative structured policy is equivalent under
   `autotune.Catalog.PolicyEquivalent` (`draft_candidates` and
   `workload_profiles`, with omitted and explicit-null optional fields treated
   identically). The base serving fields (`model_id`, `model_revision`,
   `model_sha256`, `min_ram_gb`, `min_bandwidth_tier`, and `runtime_status`) are
   covered by the equal row-identity requirement, not by `PolicyEquivalent`.
4. The hello-gate, model-hash gate, route snapshot, and settlement path bind to
   the admitted row or artifact identity exactly as SPEC-010-R004/R007 require.
   Row-continuity admission authorizes only the same selected row identity. It
   MUST fail closed when the current row is absent, the row identity changes, the
   structured policy changes, an artifact-feed binding is unavailable or
   mismatched, the signer/key lineage is untrusted, or the older document is
   otherwise unverifiable.

`.previous-target` is a rollback and deploy-retention window for exact signed
release bytes. It MAY be used as one row-continuity evidence source, but it is
not the semantic compatibility primitive. The durable compatibility primitive is
the row identity plus `PolicyEquivalent` check above. A CLI baked catalog is not
hostile merely because it is not the newest document; it is admitted only through
the same row-continuity rule, and diagnostics SHOULD report it as
`baked_fallback` / refresh-recommended provenance rather than as
`catalog_incompatible` when the selected row is still current-equivalent.

**Row-continuity evidence source (v0.15.1).** The coordinator's
operator-retained A-side source is `<autotune-root>/.row-continuity-target`:
comment and blank lines are ignored, every other line is `releases/<id>` with
the same charset as `.previous-target`, and more than 8 lines or a malformed
line fails load closed (boot aborts; SIGHUP keeps the prior release). Deploy,
renewal, and rollback tooling MUST NOT rewrite it. Each listed release is
loaded through the same keyring-verified candidate-feed loader as
`.previous-target`; a release that is missing, unsigned, signed by an untrusted
key, tombstoned, or equal in version to the active release or to a release
already retained by another source is skipped and admits nobody. A provider
admitted from this source records `catalog_admission_mode = "row_continuity"`
with its hello `catalog_release_id` and `catalog_candidate_sha256` preserved, and
the coordinator logs `catalog_refresh_recommended`. Its document never
contributes an artifact identity set, so artifact-derived identity fails closed
and only the primary row binds (item 4). A release listed in both files is
admitted as `previous`. Row continuity is re-checked on every release publication, not only
at hello: after a catalog swap, a live session admitted from a document other
than the new active one is closed `catalog_incompatible` once its selected row
identity or `PolicyEquivalent` policy no longer equals the new active row. This
applies to `previous` and `row_continuity` sessions alike. The session is made
unroutable before its close is queued, and a catalog-bound session is registered
held out of routing (a registry flag, independent of its state, so a concurrent
drain or blacklist is never undone) and released only after it is re-checked
against the active release, so neither a pending close nor a publication racing
admission leaves a diverged session routable. A
`row_continuity` session whose evidence document no longer loads after a
publication is unverifiable and is closed the same way. Every pre-activation
validation root (deploy, renewal, and the catalog-content lane) carries the
live `.row-continuity-target`, so `--validate-autotune-release` reports those
releases with source `row_continuity`; that source is release-level and does
not prove each advertised row is still equivalent, which the post-publication
re-check enforces.

**Provider refresh (v0.15.1).** When the coordinator closes a hello with
`catalog_incompatible`, or an accepted hello ack advertises a
`catalog_candidate_sha256` other than the provider's own, the provider CLI
SHOULD refetch the signed live candidate catalog (rate-limited), verify it
exactly as at `serve` start, and adopt its envelope for the next hello only when
the row for the model it is serving has the same `catalog_row_identity` as the
envelope it already advertises (row identity binds `model_sha256`, the gate
fields, and the structured policy digest). It MUST NOT adopt unsigned data or a
changed row; a changed row still needs a restart.
**(v0.22.54)** The coordinator reads the envelope only from a session's first
frame, and a connected session sends no further hello, so an envelope staged
"for the next hello" after an accepted ack waited for a disconnect. On an
accepted hello ack the provider therefore waits for that refresh (bounded at
10 seconds) before it publishes any state or serves. When the refresh adopted
an envelope, the provider ends that session and reconnects at once, with no
failure backoff; the new hello carries the adopted envelope exactly as a
start would. A refresh still running past the bound keeps running and stages
its envelope for the next hello as before. The refresh reads the feeds past
the local HTTP cache (§3.8 rule 7).
Malibu MUST NOT label plain `catalog_incompatible` as a required software
update.

**SPEC-023-R011 — Ultra ≥256 GB default max batch is 8.** For chips whose
normalized name contains `ultra` and `memoryGB >= 256`,
`AutotuneRecommendHardware.recommendedMaxBatch` MUST return 8, still
clamped by `ProviderCapacity.maxConcurrencyOverrideLimit`. Ultra 128–255 GB
stays 4. This is the uncalibrated hardware-tier constant after Studio M3
Ultra 256 GB Coder-30B keyed 8-wide proof. `--calibrate-concurrency` MAY
still emit a lower value in `[1, 8]`, and the emitted uncalibrated value is
lowered by `SPEC-023-R018` item 9 when 8 full-context slots do not fit memory
(v0.15.2).

### 3.7 Catalog artifact feed (v0.10.0)

A catalog model key is one priced identity that MAY be served from more than one verified binary artifact. The `mlx-community/*-4bit` safetensors snapshot is one artifact; a GGUF blob served by a local Ollama or llama.cpp runtime under SPEC-046 is a different artifact of the same model. They have different bytes and different hashes, so a single `model_sha256` per row can never match both, and SPEC-047-R003's catalog binding is unreachable for every non-MLX BYOM candidate. §3.7 fixes that by giving each model key a SET of verified artifacts.

**Pricing is model-key scoped; settlement identity is artifact-scoped.** Two artifacts of one model key are priced identically, because price attaches to the model key (§3.3, §3.3.1). Settlement does not follow pricing. A settlement binding names one specific artifact `hash` together with its `hash_algorithm`. In v0.10.0–v0.10.2 the only artifact that could be named was the model key's **primary** artifact — the `mlx_safetensors` entry named by `primary_artifact_id`, `verified`, hashed under `macprovider.snapshot-manifest.v1`, whose `hash` is byte-identical to the candidate row's `model_sha256` — because SPEC-010 recognized only that identity. From v0.10.3, SPEC-010 v1.7 **R007** recognizes every `verified` artifact of a `listed`/`recommendable` key in the release-bound feed as a member of that key's identity set, so any such artifact may be named by a settlement binding when the R007 conditions hold: the provider's named `(hash_algorithm, hash)` pair equals that member exactly, the pair resolves to exactly one `(model_key, artifact_id)`, and — for every feed-derived binding, the primary included — the SPEC-047-R003 six values ride in the immutable route-time record (only a primary identity bound directly through the signed candidate row is exempt). `verified` remains necessary and never sufficient; every tier gate here and every SPEC-047 admission gate is unchanged.

**Every non-primary artifact — a `gguf` artifact and a secondary `mlx_safetensors` quantization alike — is a matchable identity, and from v0.10.3 an identity member under SPEC-010-R007.** When it is `verified` it may satisfy SPEC-047 `catalog_matched` and support `sandbox_probe_only` and `network_visible_unpriced`. A secondary `mlx_safetensors` artifact served by `mlx_cache` may advance further exactly as the primary does, because SPEC-010 (v1.7) recognizes a release-bound `verified` artifact-feed entry as an expected identity. **(v0.14.3)** Identity is not settlement for loopback runtimes: a `gguf` artifact, whose sources are all loopback, reaches at most `catalog_priced` while the SPEC-047-R003(iv) v0.1.10 loopback settlement bar holds (§3.7.4). Read every later "settlement binds the artifact hash" sentence in this SPEC as naming which fields a binding MUST record. Which artifacts are identity members is SPEC-010-R007's decision; which runtime sources may settle is SPEC-047-R003(iv)'s. Both are cited and never restated here.

**One `(hash_algorithm, hash)` pair belongs to exactly one model key.** Pricing is resolved by model key while a SPEC-047 catalog match is resolved by verified hash, so identical bytes appearing under two model keys would leave one matched candidate with two possible prices. §3.7.4 therefore makes global artifact-hash uniqueness a normative feed invariant, enforced at generation and at consumption.

#### 3.7.1 Why a separate feed, and not a candidate-catalog field

§12.2 records the #813 forward-incompatibility trap. The deployed CLI Swift strict decoder enumerates the exact allowed candidate-row keys (`model_id`, `model_revision`, `model_sha256`, `min_ram_gb`, `min_bandwidth_tier`, `bench_gate`, `runtime_status`, `notes`, `draft_candidates`, `workload_profiles`) and throws on any other key; the release generator and the coordinator feed validators enforce the same closed set. Publishing an artifact set as a new candidate-row field would therefore fail-close every deployed provider — integrity failure on the whole catalog, blocking autoupdate and coordinator join — which is the exact failure the oMLX activation gate exists to prevent.

The artifact set is consequently a **separate signed static feed**. Existing consumers never fetch it and are byte-for-byte unaffected; the candidate catalog keeps `model_id`, `model_revision`, and `model_sha256` unchanged as the row's primary MLX artifact for all v0.1 consumers.

#### 3.7.2 Feed identity, transport, and trust

```text
primary:   https://coordinator.malibu.tech/v1/catalog-artifacts
sidecar:   https://coordinator.malibu.tech/v1/catalog-artifacts.sig
file name: autotune-artifacts.json
fallback:  baked autotune-artifacts snapshot compiled into the installer/CLI release
```

The feed is signed by the same static-feed key as `autotune-candidates.json`, `demand-rank.json`, and `rate-card.json`, and it is verified through the §3.5 procedure verbatim: detached `{key_id, alg, signature}` sidecar, base64 Ed25519 over the exact UTF-8 bytes, `key_id` resolved through the release-embedded trusted verifier keyring, parse only after verification succeeds, and the same future/older-than-baked timestamp-validity rules. Nginx MUST expose exact `location = /v1/catalog-artifacts` and `location = /v1/catalog-artifacts.sig` allow-through blocks before the generic `location /v1/ { return 404; }` block, proxying to the coordinator buyer mux (`buyer_port: 8443`) with no `Authorization` requirement, exactly as §3.3 requires for the rate-card routes.

**Signer identity equality (normative).** "The same static-feed key" is a CHECKED equality, not an assumption. During a key-rotation bridge more than one key may be concurrently trusted by the release-embedded keyring, so unknown-`key_id` rejection alone does not establish that the artifact feed and the candidate catalog of one release were signed by the same operator key. At generation AND at consumption the authenticated artifact sidecar's `key_id` MUST equal the authenticated candidate-feed signer `key_id` for that same release; at generation and in every consumer that holds the authenticated `release.json` (`verify`, the acceptance signer, the live coordinator release gate) it MUST also equal `release.json.feeds["autotune-artifacts.json"].signer_key_id`. A fetching CLI holds no authenticated manifest for a newer live release: it enforces the two authenticated signers it holds, and for its compiled-in snapshot additionally the manifest-bound signer baked beside it (v0.10.2). Any mismatch — including a cryptographically valid signature made by a different but concurrently trusted key — is `catalog_artifact_feed_integrity_failure` (§3.7.6 class 2), never `catalog_artifact_feed_update_required`, the release fails closed before signing, and no artifact of that feed may be matched, displayed as catalog-verified, downloaded, prepared, probed, priced, or settled (AC-CAT-1).

`artifact_feed_sha256` is the lowercase hex SHA-256 over the exact selected feed JSON bytes, taken after fetched/baked selection and before parsing normalization. It is the "exact catalog body digest" that SPEC-047-R003 requires when an admission binds to an artifact from this feed. `artifact_feed_signer_key_id` is the `key_id` of the sidecar that authenticated those exact bytes, recorded only after the equality check above succeeds. Those two values, together with the artifact's `artifact_id`, `hash`, and `hash_algorithm` and the candidate-catalog body digest of the same release, are the six values SPEC-047-R003 requires an artifact-derived binding to carry into the immutable SPEC-022 route-time record (§3.7.7, AC-CAT-20).

#### 3.7.3 Schema

```json
{
  "version": "published-2026-09-02-gpt-oss-120b-v1",
  "generated_at": "RFC3339 timestamp",
  "policy_version": "autotune-policy-v1",
  "source": "operator_curated_autotune_artifact_catalog",
  "release_id": "published-2026-09-02-gpt-oss-120b-v1",
  "candidate_catalog_sha256": "<64-hex digest of the candidate-catalog bytes of this release>",
  "models": {
    "<model_key>": {
      "rate_class": "class-8b",
      "primary_artifact_id": "mlx-4bit",
      "artifacts": {
        "<artifact_id>": {
          "runtime_format": "mlx_safetensors",
          "quantization": "4bit",
          "source_ref": {
            "kind": "huggingface_revision",
            "repo_id": "mlx-community/Qwen3-8B-4bit",
            "revision": "545dc4251c05440727734bcd94334791f6ab0192"
          },
          "hash_algorithm": "macprovider.snapshot-manifest.v1",
          "hash": "1f591f9c4fb38d05ea2d879d89a6eeab485c23a04eb75e3e0a289db9d95ec877",
          "size_bytes": 4900000000,
          "min_ram_gb": 12,
          "allowed_runtime_sources": ["mlx_cache"],
          "verification_status": "verified",
          "verified_at": "2026-09-08",
          "notes": "string"
        },
        "gguf-q4-k-m": {
          "runtime_format": "gguf",
          "quantization": "Q4_K_M",
          "source_ref": {
            "kind": "ollama_library_tag",
            "library_tag": "qwen3:8b",
            "digest": "sha256:<64-hex GGUF layer digest>"
          },
          "hash_algorithm": "macprovider.gguf-file.v1",
          "hash": "<64-hex sha256 of the GGUF file bytes>",
          "size_bytes": 4900000000,
          "min_ram_gb": 12,
          "allowed_runtime_sources": ["ollama_loopback", "llamacpp_loopback"],
          "verification_status": "declared",
          "verified_at": null,
          "notes": "string"
        }
      }
    }
  }
}
```

All values above are illustrative, not normative catalog content.

**The feed schema is CLOSED at every level.** Each object below has an exact field set. A consumer MUST reject the feed — emitting `catalog_artifact_feed_integrity_failure` (§3.7.6 class 2) — when any object carries a field not listed for it, omits a REQUIRED field, or carries a field whose JSON type is not the one named. There is no forward-compatible "ignore unknown keys" mode for this feed: it is release-bound (§3.7.4), so a field the consumer does not recognise means the consumer and the feed disagree about the release, which is exactly the condition that MUST fail closed. Adding a field is a SPEC revision plus a generator and consumer release, never a silent feed change.

- **Top-level object.** REQUIRED: `version` (string), `generated_at` (string, RFC3339), `policy_version` (string), `source` (string), `release_id` (string), `candidate_catalog_sha256` (string, 64-hex lowercase), `models` (object). No other top-level field is permitted.
- **`models.<model_key>` object.** REQUIRED: `primary_artifact_id` (string), `artifacts` (object, non-empty). OPTIONAL: `rate_class` (string, a §3.3.1 enum value). No other field is permitted. `models` itself MUST be an object whose keys are normalized model keys and whose values are these objects.
- **`artifacts.<artifact_id>` object.** REQUIRED: `runtime_format` (string enum), `quantization` (string), `source_ref` (object), `hash_algorithm` (string enum), `hash` (string, 64-hex lowercase), `size_bytes` (integer > 0), `min_ram_gb` (number > 0), `allowed_runtime_sources` (array of strings, non-empty), `verification_status` (string enum), `verified_at` (string, RFC3339 `full-date` — exactly `YYYY-MM-DD`, ten characters, no time-of-day and no zone offset — or `null` exactly when `verification_status != "verified"`). OPTIONAL: `notes` (string). No other field is permitted.
- **`source_ref` object, `kind: "huggingface_revision"`.** REQUIRED: `kind` (string), `repo_id` (string), `revision` (string, 40-hex lowercase). **(v0.16.0)** `file_path` (string) is REQUIRED when the artifact's `runtime_format` is `gguf` and forbidden when it is `mlx_safetensors`. It is the repository-relative path of one complete single-file GGUF at `revision`, and MUST match `^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)*\.gguf$` in full, be at most 255 bytes, and contain no `.` or `..` path segment. No other field is permitted.
- **`source_ref` object, `kind: "ollama_library_tag"`.** REQUIRED: `kind` (string), `library_tag` (string), `digest` (string, `sha256:` followed by 64-hex lowercase). No other field is permitted.
- `source_ref.kind` is itself a closed enum. A `source_ref` whose `kind` is neither of the two variants above, or which carries one variant's fields under the other variant's `kind`, is a schema failure — not an unknown-but-tolerable reference type.

The release generator MUST apply these same closed field sets before signing, so an out-of-schema feed can never be published, and MUST fail the release closed rather than silently dropping an offending field.

#### 3.7.4 Field rules

- `source` MUST equal `operator_curated_autotune_artifact_catalog`. `policy_version` MUST equal the candidate catalog's `policy_version`.
- `version` and `release_id` MUST both equal the candidate catalog's `version` for the same release, and `generated_at` MUST equal the candidate catalog's `generated_at`. `candidate_catalog_sha256` MUST equal the full `candidate_catalog_sha256` (§3.6, §9) of the candidate-catalog bytes of that release. A feed that disagrees with the selected candidate catalog on any of these is a mixed release and MUST fail closed for every artifact-derived use (§3.7.6).
- `models.<model_key>` keys MUST use the same normalized model-key form as the candidate catalog and the rate card. A model key present in the artifact feed but absent from the candidate catalog is a feed-integrity failure.
- `rate_class`, when present, MUST be one of the §3.3.1 enum values. It MUST be present for every model key whose candidate row is `recommendable`.
- `primary_artifact_id` MUST name an entry in that model's `artifacts` map whose `runtime_format` is `mlx_safetensors`, and that entry's `source_ref.repo_id`, `source_ref.revision`, `hash_algorithm`, and `hash` MUST correspond to the candidate row's `model_id`, `model_revision`, `macprovider.snapshot-manifest.v1`, and `model_sha256` respectively. **The `verified` requirement on that entry is scoped by the row's `runtime_status`.** For a candidate-catalog row entering or held at `listed` or `recommendable`, the primary artifact's `verification_status` MUST be `verified` (§3.7.5, §16.1 P1). For a `candidate` row it MAY remain `declared` — that is exactly what operator staging means (§3.2) — but the entry MUST still be schema-valid and identity-corresponding as stated above: staging permits an unconfirmed hash, never an unnamed, absent, or mismatched primary artifact.
- **`artifact_id` grammar, stability, and historical authority (normative).** `artifact_id` is a stable, operator-assigned identifier scoped to one model key. Its grammar is closed: it MUST match `^[a-z0-9][a-z0-9-]{0,63}$` in full — lowercase ASCII letters, digits, and hyphens, first character alphanumeric, 1 to 64 characters. Any other value is `catalog_artifact_feed_integrity_failure` at generation and at consumption.

  An `artifact_id` MUST NOT be rebound to different bytes, and that prohibition is enforced from **named release inputs** rather than from operator memory. The catalog release generator MUST take **the previous release's signed artifact feed** as an input alongside the release ledger, and MUST fail the release closed when any `(model_key, artifact_id)` present in both feeds carries a `(hash_algorithm, hash)` that differs from its prior binding. Changing an artifact's bytes therefore requires a NEW `artifact_id`; the old id is retired by publishing it with `verification_status: "blocked"`, and a retired id MUST NOT be reintroduced later with different bytes. Removal is not an escape hatch: a `(model_key, artifact_id)` that appears in one release, is absent from a later feed, and then reappears bound to a `(hash_algorithm, hash)` other than its last recorded binding is a rebinding and fails the release closed exactly as an in-place change does.

  The authority for that comparison is durable and reproducible. The release ledger's artifact-bound feed-set row (§3.7.8) MUST record, for the release it describes, every `(model_key, artifact_id, hash_algorithm, hash)` binding the artifact feed publishes. The generator's prior-binding lookup is therefore reconstructible from the named release inputs alone — the ledger plus the previous release's signed feed bytes — so an auditor holding those inputs can detect a rebinding without trusting the generator that produced the release.
- `runtime_format` is a closed enum. v0.10.0 values are `mlx_safetensors` and `gguf`.
- `quantization` is an operator-curated label such as `4bit`, `8bit`, `MXFP4-Q8`, or `Q4_K_M`. It is descriptive metadata for display and fit reasoning; it is never an identity or trust input on its own.
- `source_ref` is a closed, content-addressed reference. `kind: "huggingface_revision"` requires `repo_id` and an immutable 40-hex `revision`, plus `file_path` for a `gguf` artifact (v0.16.0). `kind: "ollama_library_tag"` requires `library_tag` and an immutable `digest`. Mutable branches, tags without a digest, and any network location the coordinator could dereference are forbidden; `source_ref` is an identity descriptor, exactly as SPEC-047-R002 requires of `served_model_ref`.
- `hash_algorithm` is a closed enum. `macprovider.snapshot-manifest.v1` is the existing SPEC-010-R001 identifier, and its `hash` is the §3.2 canonical artifact-set manifest digest for the snapshot at `source_ref.revision` — for the primary artifact this is byte-identical to the candidate row's `model_sha256`. `macprovider.gguf-file.v1` is a canonical SPEC-010-R002 wire pair (v1.7, R007) and its `hash` is the lowercase hex SHA-256 of the complete GGUF file bytes — the value Ollama exposes as the model layer digest, which the CLI MUST recompute over the local bytes rather than adopt (SPEC-010-R007(a)). `hash` MUST be lowercase 64-hex.
- **Global artifact-hash uniqueness (normative).** Within one artifact feed, a `(hash_algorithm, hash)` pair MUST appear under **exactly one** model key and, within that model key, under exactly one `artifact_id`. A feed in which the same pair appears twice — under two model keys, or twice under one model key — is `catalog_artifact_feed_integrity_failure` (§3.7.6 class 2): the release generator MUST reject it before signing, and a consumer MUST reject the feed before any artifact from it binds anything. **This is a NEW check.** It is not supplied by the release generator's existing candidate-catalog conflicting-hash check, which rejects two DIFFERENT `model_sha256` values under one normalized `model_id` and says nothing about one hash appearing under two model identities (`scripts/catalog-release.py`); the two checks close opposite directions of the same seam and both MUST run. The invariant is what makes artifact matching resolvable: pricing is resolved by model key (§3.3, §3.3.1) while SPEC-047 `catalog_matched` is resolved by verified `(hash_algorithm, hash)`, so without it identical bytes could resolve to two model keys carrying two different rate rows and the price of a matched candidate would depend on an implementation's tie-break. With it, a verified `(hash_algorithm, hash)` resolves to exactly one `(model_key, artifact_id)`; that resolved `model_key` is the candidate's catalog pricing identity, and a provider-offered `catalog_model_key` is **advisory only** and MUST equal the resolved key or the match fails closed (SPEC-047-R001/R003 as amended in 0.1.3).
- **GGUF source digest binds the artifact hash (normative).** For an artifact whose `runtime_format` is `gguf` and whose `source_ref.kind` is `ollama_library_tag`, `source_ref.digest` MUST equal `"sha256:" + hash` — the same 64-hex lowercase digest, prefixed. Both fields describe the same bytes (the GGUF file, which is what Ollama exposes as its layer digest), so a feed in which they disagree binds two incompatible identities to one artifact even under a valid signature: the source reference would identify one blob while catalog matching trusted another digest. A mismatch is `catalog_artifact_feed_integrity_failure`, rejected by the release generator before signing and by the consumer **before** the artifact may satisfy SPEC-047 `catalog_matched` or any other artifact-derived capability. The closed identity matrix below validates field types and enum combinations; this rule is the value-level equality the matrix cannot express. **(v0.16.0)** A `gguf` artifact whose `source_ref.kind` is `huggingface_revision` has no source digest field. For it, `verified` means the operator confirmed that `hash` is the SHA-256 of the complete file at `file_path` in `revision`, which is that file's Hugging Face LFS `oid`. A GGUF split across several files is not one complete-file pair and MUST NOT be published.
- `size_bytes` is a positive integer count of the artifact's on-disk bytes, used for preparation estimates and SPEC-044 confirmation copy only.
- `min_ram_gb` is per-artifact, not per-model, because resident memory follows the quantization, not the parameter count. It has the same §5 semantics as the candidate row's `min_ram_gb`: it is the resident-fit floor excluding the fixed `safety_margin_gb = 4`. The primary artifact's `min_ram_gb` MUST equal the candidate row's `min_ram_gb`. A non-primary artifact MAY declare a different value.
- `allowed_runtime_sources` is a non-empty array drawn from the SPEC-046-R002 adapter enum (`mlx_cache`, `ollama_loopback`, `lmstudio_loopback`, `llamacpp_loopback`, `openai_compatible_loopback`, (v0.17.0) `mlxlm_loopback`, and (v0.20.0) `omlx_loopback`). It names which SPEC-046 discovery adapters MAY produce a candidate that matches this artifact. An `mlx_safetensors` artifact MUST allow only `mlx_cache`, (v0.17.0) `mlxlm_loopback`, and (v0.20.0) `omlx_loopback` (SPEC-010-R009). An artifact MUST NOT allow `openai_compatible_loopback` while carrying `verification_status: "verified"`, because an opaque OpenAI-compatible endpoint supplies no artifact bytes to hash.
- **Closed artifact-identity matrix (normative).** The four identity fields above are NOT independently valid: `runtime_format` determines the only legal `hash_algorithm`, the only legal `source_ref.kind`, and the only legal `allowed_runtime_sources` values. The complete cross-product (introduced in v0.10.0; v0.16.0 added the `gguf` `huggingface_revision` pairing and v0.17.0 added `mlxlm_loopback` to `mlx_safetensors`) is:

  | `runtime_format` | `hash_algorithm` | `source_ref.kind` | `allowed_runtime_sources` ⊆ |
  |---|---|---|---|
  | `mlx_safetensors` | `macprovider.snapshot-manifest.v1` | `huggingface_revision` | `{mlx_cache, mlxlm_loopback, omlx_loopback}` (v0.17.0 adds `mlxlm_loopback`, v0.20.0 `omlx_loopback`) |
  | `gguf` | `macprovider.gguf-file.v1` | `ollama_library_tag` or (v0.16.0) `huggingface_revision` with `file_path` | `{ollama_loopback, llamacpp_loopback, lmstudio_loopback, openai_compatible_loopback}` |

  Every artifact entry MUST match exactly one row of this table on all four fields. **Any other tuple is `catalog_artifact_feed_integrity_failure`**, rejected by the release generator before signing and by the consumer before any artifact from that feed binds anything — including, specifically, a `gguf` artifact declaring `macprovider.snapshot-manifest.v1`, an `mlx_safetensors` artifact declaring `macprovider.gguf-file.v1`, an `mlx_safetensors` artifact carrying `ollama_library_tag`, a `huggingface_revision` reference whose `file_path` presence does not match its format (present on `mlx_safetensors`, absent on `gguf`), an `mlx_safetensors` artifact allowing any loopback source other than `mlxlm_loopback` or `omlx_loopback`, and a `gguf` artifact allowing `mlx_cache`, `mlxlm_loopback`, or `omlx_loopback`. The matrix is closed in both directions: adding a runtime format, a hash algorithm, a source-reference kind, or a format/source pairing is a SPEC-023 revision plus a generator and consumer release, exactly as §3.7.3 requires of the schema itself. The two independent constraints stated elsewhere in this section — that an `mlx_safetensors` artifact MUST allow only `mlx_cache`, `mlxlm_loopback`, and `omlx_loopback`, and that a `verified` artifact MUST NOT allow `openai_compatible_loopback` (an opaque OpenAI-compatible endpoint supplies no artifact bytes to hash) — are restatements of and additions to this matrix, not exceptions to it: the second means the fourth column's `openai_compatible_loopback` entry is reachable only by a `declared` artifact.

  **Rollout of the v0.20.0 tuple (enforced).** The same rule for `omlx_loopback`: the release generator MUST refuse to emit an artifact whose `allowed_runtime_sources` contains `omlx_loopback` while its consumer floor is below v0.20.0 (`ARTIFACT_RUNTIME_SOURCE_MIN_CONSUMER`, `scripts/catalog-release.py`), and the floor is raised only in a reviewed change after every provider CLI and coordinator that reads the release implements v0.20.0.

  **Rollout of the v0.17.0 tuple (enforced, v0.17.1).** The release generator MUST refuse to emit an artifact whose `allowed_runtime_sources` contains `mlxlm_loopback` while its consumer floor (`ARTIFACT_FEED_CONSUMER_FLOOR`, `scripts/catalog-release.py`) is below v0.17.0. The floor MUST be raised only in a reviewed change, after every provider CLI and coordinator that reads the release implements v0.17.0. A consumer older than v0.17.0 rejects such a feed as `catalog_artifact_feed_integrity_failure`, which fails closed for artifact-derived use only.

  **Rollout of the v0.16.0 tuple (enforced from v0.20.0).** The coordinator consumer (`phase4-coordinator/internal/buyer/catalog_artifacts_feed.go`, `artifactIdentityMatrix`), provider CLI consumer (`phase3-binary/Sources/macprovider-cli/AutotuneArtifactFeed.swift`, `identityMatrix`), and release generator (`ARTIFACT_IDENTITY_MATRIX`, `scripts/catalog-release.py`) implement it. The generator MUST refuse to emit a `gguf` + `huggingface_revision` artifact while its per-source-kind consumer floor is below v0.16.0 (`ARTIFACT_SOURCE_KIND_MIN_CONSUMER`). A provider CLI built before v0.19.1 accepts a `gguf` artifact only with `ollama_library_tag`. Because the feed schema is closed, a consumer older than v0.16.0 rejects a whole feed that carries a `huggingface_revision` GGUF artifact as `catalog_artifact_feed_integrity_failure`. That fails closed for artifact-derived use only (§3.7.6 rule 6). A release MUST NOT publish such an artifact until every consumer that reads that release implements v0.16.0.

- `verification_status` is a closed enum: `declared`, `verified`, or `blocked`. `declared` means the operator has recorded the artifact's identity but has not confirmed the hash against real bytes. `verified` means the operator has confirmed that the recorded `hash` is the digest of the artifact obtained from `source_ref` under `hash_algorithm`. `blocked` means the artifact is withdrawn for safety, licensing, runtime, or economics reasons. `verified_at` is an RFC3339 `full-date`: exactly `YYYY-MM-DD` (the `2026-09-08` form used in the §3.7.3 example), never a full RFC3339 timestamp. A consumer MUST parse it as a date and MUST reject a value carrying time-of-day or a zone offset. It MUST be non-null exactly when `verification_status == "verified"`.
- **`verified` is necessary for every artifact-derived capability, and never sufficient for settlement.** Settlement additionally requires the SPEC-010-R007 expected-identity conditions (v0.10.3; primary-only before) (next bullet); this bullet states what `declared` and `blocked` exclude. A `declared` artifact MAY appear in operator backlog and review material only — the working list of artifacts an operator has recorded but not yet confirmed. It MUST NOT satisfy the §16.1 P1 intake precondition, MUST NOT contribute to admission at any tier, MUST NOT satisfy SPEC-047 `catalog_matched`, MUST NOT support `catalog_priced` or `settlement_capable`, MUST NOT be priced, and MUST NOT be downloaded or prepared as a catalog artifact. A key whose artifacts are all `declared` MUST NOT enter `listed` or `recommendable` (§16.1 P1, AC-CAT-11); it may exist only as an operator-staged `candidate` row, which reaches no SPEC-047 admission tier at all (§3.2). A `blocked` artifact MUST NOT be matched, displayed as available, downloaded, prepared, probed, or settled.
- **Which artifacts are identity members is SPEC-010's decision; which runtime sources may settle is SPEC-047-R003(iv)'s (v0.14.3).** In v0.10.0–v0.10.2 SPEC-010 v1.6 recognized exactly one identity per model key (the row's `model_sha256`), so only the artifact named by `primary_artifact_id` could reach `catalog_priced` or `settlement_capable`, be reported as the SPEC-010 wire pair, or bind a SPEC-022 route-time snapshot. SPEC-010 v1.7 **R007** recognizes every `verified` artifact of the release-bound feed as a member of the key's identity set — `macprovider.gguf-file.v1` is a canonical pair from v1.7 — so from v0.10.3 a non-primary artifact of either format may do all three when the R007 conditions hold (exact pair match, single resolution, six-value route-time evidence for every feed-derived binding). **(v0.14.3)** Identity is not settlement for loopback runtimes: every `gguf` artifact's sources are loopback (matrix above), and SPEC-047-R003(iv) v0.1.10 bars every loopback `runtime_source` from `settlement_capable` until a later SPEC-047-R003 amendment names a coordinator-recorded trust binding and a trusted usage source. Until then only an `mlx_safetensors` artifact served by `mlx_cache` can settle, and a `gguf` artifact's R007 identity reaches at most `catalog_priced`. **(v0.16.0, #1690) Pool-scoped exception.** That remains the global rule: a `gguf` artifact's candidate still never reaches `settlement_capable`. The one exception is route-time and pool-scoped. A `gguf` member served by a loopback runtime MAY bind a route-time settlement snapshot on a SPEC-042 Trusted Pool route whose signed v2 policy core allowlists that runtime, under the SPEC-047-R003(iv) pool route-time clause and SPEC-022-R012. It never settles on a global route and never through global admission. Every gate in this SPEC — `recommendable` for paid defaults, `listed` as unpriced intake, §5, §12 — is unchanged; the widening is one of identity, not of tier.

#### 3.7.5 Consistency with the candidate catalog

For every candidate-catalog row whose `runtime_status` is `listed` or `recommendable`, the artifact feed MUST contain a model entry under the same model key, whose `primary_artifact_id` artifact satisfies all of:

- `runtime_format == "mlx_safetensors"`;
- `hash_algorithm == "macprovider.snapshot-manifest.v1"`;
- `hash` exactly equal to the candidate row's `model_sha256`;
- `source_ref.kind == "huggingface_revision"`, `source_ref.repo_id` equal to the candidate row's `model_id`, and `source_ref.revision` equal to the candidate row's `model_revision`;
- `min_ram_gb` equal to the candidate row's `min_ram_gb`;
- `verification_status == "verified"`.

A `candidate` row is out of scope for this check (§3.2): its artifact-feed entries MAY all be `declared`, which is exactly what operator staging means. A `blocked` row is out of scope as before.

This consistency check MUST run at generation (the catalog release generator fails closed before signing) **and** at consumption (a consumer that fetches both feeds fails closed for artifact-derived use before binding anything). A model key whose primary artifact disagrees with its candidate row is an **artifact-feed integrity failure** — `catalog_artifact_feed_integrity_failure` (§3.7.6 class 2), exactly one class, never `catalog_artifact_feed_update_required` — because the two release-bound feeds of one release disagree about an identity, which is a corrupt release rather than a stale one. The operator MUST NOT paper over it by publishing a second hash under the same identity.

#### 3.7.6 Fallback, baked snapshot, and failure classes

The artifact feed follows the §3.5 failure-class separation, with one deliberate asymmetry: **artifact-feed failures never fail-close the v0.1 path.**

1. Transport failure, timeout, or an unavailable HTTP response MAY select the baked artifact-feed snapshot and MUST emit `catalog_artifact_feed_fallback_used`. Like every baked feed, the baked snapshot is part of the release artifact and is trusted only for that binary version.
2. A missing sidecar, malformed sidecar, unknown `key_id`, non-`ed25519` `alg`, invalid signature, invalid schema, or **signer-identity mismatch** — an authenticated sidecar `key_id` that is not equal to the authenticated candidate-feed signer of that release, or — in a consumer that holds the authenticated `release.json` — not equal to the artifact-feed `signer_key_id` it binds (the scoping is §3.7.2's), including a valid signature by a different concurrently trusted key — MUST emit `catalog_artifact_feed_integrity_failure`.
3. A cryptographically valid but older-than-baked, future, policy-incompatible, or release-mismatched feed (§3.7.4 binding rules) MUST emit `catalog_artifact_feed_update_required`. A §3.7.5 primary-artifact consistency failure is NOT in this class: it is `catalog_artifact_feed_integrity_failure` under class 2, so exactly one warning class describes it and one code is testable (AC-CAT-5).
4. A `generated_at` 14 days old or older MUST emit `catalog_artifact_feed_stale`. Stale bytes MAY still be selected and used for artifact-derived capabilities when every non-age validation in this subsection passes. The stale warning is advisory provider/autotune telemetry: it says the operator should consider publishing fresher bytes, but it is not a fallback trigger, not a join block, not an artifact-disable switch, and not a weekly restamp requirement. There is no maximum age at which `catalog_artifact_feed_stale` alone becomes `catalog_artifact_feed_update_required`; even a feed older than 30 days stays usable if signature, schema, signer equality, downgrade, future-time, policy, release binding, and primary-artifact consistency checks pass.
5. `catalog_artifact_feed_integrity_failure` and `catalog_artifact_feed_update_required` are **fail-closed for every artifact-derived capability**: no artifact from the feed may be matched, displayed as catalog-verified, downloaded, prepared, probed, priced, or settled while either warning is present. The consumer falls back to the candidate row's primary artifact identity, which the candidate catalog already carries. `catalog_artifact_feed_stale` is explicitly excluded from this fail-closed set.
6. Those same warnings **MUST NOT block paid recommendation, coordinator join, model download by the candidate row's own `model_revision`/`model_sha256`, or any other behavior the v0.1 feeds already authorize.** An absent artifact feed is indistinguishable from a v0.1 release for every existing code path. This is the whole reason the artifact set is a separate feed: a new capability may fail closed without taking the fleet with it.

The artifact feed is a first-class release-manifest member. Its `release.json` binding, its release-ledger feed set, and the staged activation that keeps it from fail-closing already-installed updaters are defined in §3.7.8.

#### 3.7.7 Requirement

**SPEC-023-R004:** A catalog release MUST publish a signed artifact feed satisfying §3.7.2 through §3.7.8. Every artifact entry MUST match exactly one row of the §3.7.4 closed artifact-identity matrix on `runtime_format`, `hash_algorithm`, `source_ref.kind`, and `allowed_runtime_sources`; any other tuple is `catalog_artifact_feed_integrity_failure` at generation and at consumption. Every candidate-catalog row whose `runtime_status` is `listed` or `recommendable` MUST have a model entry whose primary artifact is `verified` and byte-identical in identity to that row (§3.7.5), checked at generation and at consumption; a `candidate` row is out of that scope (§3.2). Within one artifact feed a `(hash_algorithm, hash)` pair MUST appear under exactly one model key and exactly one `artifact_id`; a duplicate is `catalog_artifact_feed_integrity_failure` at generation and at consumption, so a verified hash resolves to exactly one `(model_key, artifact_id)` and therefore to exactly one pricing identity, and a provider-offered `catalog_model_key` is advisory and MUST equal the resolved key or the match fails closed. For a `gguf` artifact whose `source_ref.kind` is `ollama_library_tag`, `source_ref.digest` MUST equal `"sha256:" + hash`; a mismatch is the same integrity failure, checked before `catalog_matched`. (v0.16.0) A `gguf` artifact whose `source_ref.kind` is `huggingface_revision` has no `source_ref.digest`; it MUST carry a valid `file_path`, and `verified` asserts that `hash` is the SHA-256 of that file at `revision`. `artifact_id` MUST match `^[a-z0-9][a-z0-9-]{0,63}$` and MUST NOT be rebound to different bytes within or across releases; the generator MUST take the previous release's signed artifact feed as an input and reject any changed `(model_key, artifact_id)` binding, and the release ledger MUST record every `(model_key, artifact_id, hash_algorithm, hash)` binding so that check is reproducible from named release inputs (§3.7.4, §3.7.8). Only artifacts with `verification_status == "verified"` may satisfy a SPEC-047 catalog match, and settlement MUST bind the artifact `hash` together with its `hash_algorithm` — for any `verified` artifact that satisfies SPEC-010-R007 (v0.10.3; primary-only before, see the paragraph below). Artifact-feed age is advisory after 14 days and never disables those artifact-derived capabilities by itself.

**From v0.10.3, any `verified` artifact of a `listed`/`recommendable` model key is an identity member under SPEC-010 v1.7 R007 and may bind `catalog_priced`; it may bind `settlement_capable` only when its runtime source is not a loopback adapter (v0.14.3: SPEC-047-R003(iv) v0.1.10 loopback settlement bar, so a `gguf` artifact never settles through global admission while that bar holds; v0.16.0: it MAY settle at route time on an allowlisting SPEC-042 Trusted Pool route only, under the SPEC-047-R003(iv) pool route-time clause).** SPEC-010-R001 still defines the canonical row identity and R004 keeps the admitted row as session authority; R007 adds the release-bound feed's `verified` artifacts as members of that key's identity set, names `macprovider.gguf-file.v1` as a canonical wire pair, and requires an exact pair match resolving to exactly one `(model_key, artifact_id)`, with the SPEC-047-R003 six values in the immutable route-time record for every feed-derived binding. Which artifacts are excluded, and what a failed artifact-derived verification leaves standing (the independent primary-row path), is stated once in SPEC-010-R007(b) and not restated here. Widening identity further is a SPEC-010 decision, never a SPEC-023 change.

**Artifact evidence is signer-bound at generation and snapshot-bound at settlement.** At generation and at consumption the authenticated artifact sidecar `key_id` MUST equal the authenticated candidate-feed signer `key_id` of that release, and wherever the consumer holds the authenticated `release.json` (generation, `verify`, the acceptance signer, the live coordinator release gate) it MUST also equal `release.json.feeds["autotune-artifacts.json"].signer_key_id` (§3.7.2, v0.10.2 scoping); any mismatch, including a valid signature by a different concurrently trusted key, is `catalog_artifact_feed_integrity_failure` (§3.7.2, AC-CAT-1). When a SPEC-047-R003 trusted binding references an artifact of this feed, the SPEC-022 route-time verification snapshot — or a separate immutable record the snapshot references by digest — MUST carry `artifact_feed_sha256`, `artifact_id`, the artifact `hash`, its `hash_algorithm`, `artifact_feed_signer_key_id`, and the candidate-catalog body digest, and settlement MUST fail closed on missing, changed, cross-release, or wrong-signer artifact evidence (AC-CAT-20). That snapshot extension is a **SPEC-047-owned optional record**; **SPEC-022's minimum route-time snapshot field list is unchanged and SPEC-022 is NOT amended by this revision.**

Artifact-feed transport failure, integrity failure, or update-required MUST fail closed for every artifact-derived capability and MUST NOT block any behavior the §3.2/§3.3/§3.4 feeds already authorize. Artifact-feed staleness is advisory only under §3.7.6 rule 4. The feed MUST be bound in signed `release.json` and recorded in the §3.7.8 artifact-bound release-ledger feed set, and its activation MUST be staged: at Stage A it MUST NOT be added to the compatibility-set manifest's `components.catalog.files` map, and Stage B is permitted only once a bridge CLI accepting the widened map has shipped AND the previous-stable self-update release is at or after that bridge version (§3.7.8).

#### 3.7.8 Release binding, ledger feed sets, and staged activation

**Release binding.** `release.json` — the catalog release manifest generated and validated by the catalog release generator (`scripts/catalog-release.py`), on which §3.5 rules 11-13 and the §3.3 rate-card binding already depend — MUST bind `continuous-batching-policy.json` by `sha256`, `bytes`, `version`, and `signer_key_id` alongside the existing feeds. Artifact activation additionally binds `autotune-artifacts.json` by the same fields, and the release ledger (`release-ledger.json`, validated by that same generator) MUST record the release with the matching feed set below. An artifact-bound ledger row MUST additionally record, for the artifact feed it binds, every `(model_key, artifact_id, hash_algorithm, hash)` binding the feed publishes, in the exact `artifact_bindings` wire shape defined below, so the §3.7.4 cross-release `artifact_id` rebinding check has a durable authority: the verdict is reconstructible from named release inputs alone — this ledger plus the previous release's signed feed bytes — and is auditable without trusting the generator that produced the release. The release-ledger authority is that generator's ledger validator; **§9 is "Re-tune cadence + UX" and defines no release ledger**, and any cross-reference to a "§9 release ledger" is an error. This subsection is the normative statement SPEC-023 contributes to the ledger's feed-set rule.

**Ledger feed-set evolution (normative).** The ledger validates each release's feed-name set against an exact allowed set. Historical sets stay valid forever, because published releases are immutable and their signatures cover the shape they were cut with; a new set is added, never substituted. v0.21.3 adds the CB-policy-bound set between the rate-card-bound and artifact-bound sets:

| Ledger feed set | Members | Status after v0.21.3 |
|---|---|---|
| Legacy (2-feed) | `autotune-candidates.json`, `demand-rank.json` | Historical; permanently valid; MUST NOT be re-validated against any later set |
| Tier-2-bound (3-feed) | legacy + `tier2-catalog.json` | Historical; permanently valid |
| Rate-card-bound (4-feed) | Tier-2-bound + `rate-card.json` | Permanently valid for releases cut before the activation release below |
| CB-policy-bound (5-feed) **[v0.21.3]** | rate-card-bound + `continuous-batching-policy.json` | MANDATORY for new releases that have not activated the artifact feed |
| Artifact-bound (6-feed) **[v0.21.3]** | CB-policy-bound + `autotune-artifacts.json` | Valid from the artifact activation release; MANDATORY for every release cut on or after it |

A release MUST use exactly one of these sets; a mixed or partial set fails the release closed. The **artifact activation release** is the first release published with the artifact-bound set, and from that release forward the artifact-bound set is the only set a NEW release may use — a later release that reverts to the CB-policy-bound or rate-card-bound set is a downgrade and MUST fail the release closed. The existing per-feed version rule is unchanged and extends to the new members: `continuous-batching-policy.json` and `autotune-artifacts.json` are release-train-versioned like the candidate and demand feeds (their `version` in `release.json`/`release-ledger.json` equals the `release_id`), unlike `tier2-catalog.json` and `rate-card.json`, which carry their own content identities. Tombstone and release-ID rebinding rules are likewise unchanged and apply to the CB-policy-bound and artifact-bound sets identically: a `release_id` observed bound to two differing feed digest sets is permanently rejected, and the CB policy and artifact feed `sha256` and `bytes` participate in that observed binding exactly as the candidate and demand digests do. The one-time v0.21.3 transition MAY enrich a pre-v0.21.3 rate-card-bound row with the default empty CB policy feed, and the release generator MAY regenerate an in-flight draft CB policy row to the exact runtime schema before publication, but it MUST NOT change any non-CB feed binding while doing so.

**Release-ledger schema version 3 (normative wire shape).** The ledger document (`release-ledger.json`) is versioned by its own `schema_version` string, following the naming the generator's validator already uses for `macprovider.autotune-release-ledger.v1` and `macprovider.autotune-release-ledger.v2`. v0.10.0 adds **`macprovider.autotune-release-ledger.v3`**. The document's top level stays the exact closed set `{schema_version, releases, tombstones}` that v2 defines, and the tombstone shape is unchanged.

v3 changes exactly one thing: the per-release row. A v1/v2 row is the exact closed set `{generated_at, policy_version, feeds}`. A **v3 artifact-bound row** is the exact closed set `{generated_at, policy_version, feeds, artifact_bindings, intake_decision_sha256}` — the v1/v2 set extended with `artifact_bindings` (this subsection) and `intake_decision_sha256` (§16.8). No other key may appear in a release row, and a row missing any key of its applicable set fails the ledger closed.

- **`artifact_bindings`** is a JSON array. Each element is the exact closed object `{model_key, artifact_id, hash_algorithm, hash}`, all four values strings: `model_key` is the SPEC-005 §5.5 normalized catalog model key; `artifact_id` matches the §3.7.4 grammar `^[a-z0-9][a-z0-9-]{0,63}$`; `hash_algorithm` is one of the §3.7.4 matrix algorithms; `hash` is lowercase 64-hex. An unknown key, a missing key, a wrong-typed value, or an out-of-grammar `artifact_id` fails the ledger closed.
- **Completeness.** The array MUST contain exactly one element per `(model_key, artifact_id)` pair the row's `autotune-artifacts.json` publishes, for EVERY artifact regardless of `verification_status` — a `declared` or `blocked` artifact is recorded exactly as a `verified` one is, because the rebinding check is about bytes-under-an-id and not about trust state. A row that omits any published pair, or records a pair the feed does not publish, fails the ledger closed.
- **Canonical ordering.** Elements are ordered ascending by `model_key` compared as UTF-8 bytes, then ascending by `artifact_id` compared the same way. The order is part of the wire shape, not a presentation choice: two conforming generators fed one feed emit byte-identical `artifact_bindings`.
- **Uniqueness.** Within one row, `(model_key, artifact_id)` MUST appear at most once and `(hash_algorithm, hash)` MUST appear at most once — the ledger mirror of the §3.7.4 global artifact-hash uniqueness invariant. A duplicate of either kind fails the ledger closed, so the row cannot record an ambiguity the feed itself forbids.
- **`intake_decision_sha256`** is the lowercase 64-hex digest of the release's committed §16.8 `intake-decision.json`, or `null` for a release that adds no `listed` row and promotes no row to `recommendable`. A release that adds or promotes a row while recording `null` fails the ledger closed.
- **Historical rows are untouched and permanently valid.** A row written under v1 or v2 keeps its exact `{generated_at, policy_version, feeds}` shape forever. It MUST NOT be rewritten, MUST NOT gain `artifact_bindings` or `intake_decision_sha256` retroactively, and MUST NOT be re-validated against the v3 row rules. Within one v3 document, `artifact_bindings` and `intake_decision_sha256` are REQUIRED exactly when the row's feed-name set is the artifact-bound six-feed set, and PROHIBITED otherwise; a historical-feed-set row carrying either key, or an artifact-bound row missing either, fails the ledger closed.
- **Activation.** The first release published with the artifact-bound feed set MUST be written into a ledger serialized as `macprovider.autotune-release-ledger.v3`, and from that release forward every NEW release row MUST be a v3 artifact-bound row; a later ledger serialized as v2, or a later release recorded without `artifact_bindings`, is a downgrade and MUST fail the release closed. A v3 reader MUST accept v1 and v2 documents by the rule above. A v2 reader is not required to accept a v3 document, and this is not a fleet fail-close: `release-ledger.json` is a release-host and audit artifact validated by `scripts/catalog-release.py`, never fetched, baked, or parsed by an installed provider.

AC-CAT-19 asserts this concrete representation — field set, types, ordering, uniqueness, completeness, historical-row invariance, and activation — and not merely that the bindings are "recorded".

**Staged activation across the signed update package (§12.2-style).** The deployed provider CLI validates a signed compatibility-set manifest whose `components.catalog.files` map is an **exact nine-name set** and rejects any additional key (`phase3-binary/Sources/macprovider-cli/CompatibilitySetManifest.swift`); the package generator and the acceptance-candidate validator enforce that same exact nine-name set and, separately, the versioned exact historical/current `release.json` feed sets (`scripts/compatibility-set-manifest.py`, `scripts/acceptance-candidate-metadata.py`). Adding a tenth name to `components.catalog.files` would make every ALREADY-INSTALLED updater reject the v0.10 payload **before** the new binary that understands it can run — a fleet-wide fail-close of exactly the class §12.2 exists to prevent, and the direct opposite of §3.7.6 rule 6. Activation is therefore staged:

- **Stage A — v0.10.0 (this revision).** The artifact feed is generated, signed, served at `/v1/catalog-artifacts` with its detached sidecar, baked into the CLI release payload as the §3.7.2 fallback snapshot, bound in signed `release.json`, and recorded in the release ledger's artifact-bound feed set — so it is fully release-bound and tamper-evident through that chain. It **MUST NOT** be added to the compatibility-set manifest's `components.catalog.files` map, and the exact nine-name catalog file set the deployed updater enforces MUST remain unchanged. The producer-side `release.json` `feeds` check in `scripts/compatibility-set-manifest.py` is widened to the six-feed artifact-bound set in the same implementation slice; that script runs on the release host and in acceptance, never on an installed provider, so widening it fails-closes no fleet member. A v0.10.0 release therefore validates and installs on every previously shipped updater, under the exact rules that updater already applies.
- **Stage B — a later revision, gated.** `autotune-artifacts.json` and its `.sig` MAY join `components.catalog.files` (raising it to an eleven-name set) only when BOTH of the following hold: (i) a **bridge CLI** that accepts the widened map has shipped as a stable release, and (ii) the release designated **previous-stable** for the self-update path is at or after that bridge version. Until both hold, Stage B is PROHIBITED. This mirrors the §12.2 Stage-1/Stage-2 gate exactly: the forward-declaration ships first, and the enforcement flips only once the fleet can already parse what is being enforced.

Stage A is a weaker binding than Stage B **for the compatibility-set manifest only**. It is not weaker for the feed itself: §3.7.2 signature verification, §3.7.4 release binding, §3.7.5 primary-artifact consistency, and the §3.7.6 failure classes all apply in full at Stage A, and every artifact-derived capability still fails closed on any of them.

#### 3.7.9 Catalog activation, retention, and the catalog-content lane (v0.15.0)

§3.7.8 governs how a release is generated, bound, and recorded. This subsection
governs how an already-signed, already-committed release becomes the live
catalog on the coordinator host (`/opt/macprovider/autotune/current`), how the
host retains older releases, and which operator lane may do it. Every writer
named here (the coordinator deploy, an on-demand freshness renewal, the host
updater, and the catalog-content lane) is bound by the same rules. None of
these rules signs anything: every lane activates bytes that were signed off-host,
signing keys MUST NOT be present on the coordinator host, and no activation path
MAY re-sign, restamp, or edit a feed on the host.

**SPEC-023-R013 — Retained-window retention and rollback rule.** The
coordinator host's `.previous-target` file is a retention and rollback window
of exact signed release directories. It is NOT a serving-compatibility
guarantee: whether an older release a provider advertises stays admissible
across document rollover is `SPEC-023-R010`'s row-continuity rule, which this
requirement neither implements nor replaces. The window MUST obey one rule:

1. **Bound.** The window holds at most three entries in addition to the active
   `current` target. Each entry is `releases/<single path segment>`.
2. **Prepend outgoing.** When activation replaces `current` (the outgoing
   release) with a different incoming release, the new window is the outgoing
   release followed by the existing entries, in order, truncated to three.
3. **No-op on same target.** When the incoming release equals the outgoing
   release, the window is left byte-for-byte unchanged (a redeploy of the same
   release consumes no slot).
4. **Incoming never retained.** The incoming release never appears in its own
   window; an existing entry equal to it is dropped.
5. **Dedupe.** An entry appears at most once; the first occurrence wins.
6. **Hardened atomic write with compare-and-swap.** The write opens the
   directory without following symlinks and requires every ancestor to be
   root-owned and not group/other-writable, refuses a non-regular or wrongly
   owned existing file, writes an exclusive temp file with fixed owner, group,
   and mode, fsyncs it, renames it atomically, and fsyncs the directory. The
   write MUST refuse unless the live `current` target equals the value the
   caller computed the window from (compare-and-swap on `current`). An empty
   window removes the file.
7. **One implementation.** Every writer (deploy, freshness renewal, the host
   updater, the catalog-content lane) MUST compute and write the window with the
   one shared implementation (`scripts/autotune_window.py`, shipped
   sha-verified with each consumer); an inline writer is non-conforming.
   Rollback restores the exact prior window bytes captured before the change.
8. **Multi-line readers.** Every reader of `.previous-target` (the coordinator
   loader, the host updater's snapshot reader, and the deploy's Tier-2
   migration reader) MUST accept a multi-line window.

Entries whose release id is tombstoned are skipped by the coordinator loader;
the writer does not filter them, so the tombstone list keeps one authority.

**SPEC-023-R014 — Runtime-only deploys do not churn or regress the catalog.**
A coordinator runtime deploy carries a catalog release pinned by its tag. Before
any host mutation the deploy MUST classify that pinned release against the live
`current` release by content:

- **equivalent** — every release file is equal once only renewal restamp fields
  are stripped, and the live Tier-2 catalog does not expire earlier than the
  tag's. The deploy MUST NOT activate the pinned release (no `current` swap, no
  window change) and MUST verify the live release after the restart.
- **descends** — the content differs, and the live content reconstructs a
  release row of the tag's release ledger modulo renewal restamp fields
  (including an uncommitted renewal id). The deploy reports the content change
  and activates under `SPEC-023-R013` and `SPEC-023-R015`.
- **regression** — the live content matches no row of the tag's ledger. The
  deploy MUST abort before any mutation unless the operator supplies an explicit
  override reason, which MUST be validated and appended as an audit record to
  the host's catalog-window override log before activation proceeds.

Activation MUST also refuse if `current` moved between the classification and
the swap. A malformed classifier input or output fails the deploy closed.

**SPEC-023-R015 — Activation coverage of advertised releases.** Before
activating a release that changes `current`, the activating lane MUST compute
the admissible set that would result (the incoming release, the
`SPEC-023-R013` window it would write, and the same-version restamps the
coordinator loader admits) and compare it with the
`(catalog_release_id, catalog_candidate_sha256)` pairs that connected providers
currently advertise in the coordinator's operator pool view (`/poolz`, read on
host loopback with the operator credential, which never appears in argv). A pair
not in the resulting admissible set is **uncovered**.

- A catalog activation (deploy `descends`/`regression`, or the catalog-content
  lane) MUST refuse before mutation when any pair is uncovered, or when coverage
  cannot be computed, unless the operator supplies an explicit override reason
  that is logged as for `SPEC-023-R014`. An unreachable or malformed `/poolz` is
  a refusal, never a pass.
- A freshness renewal MUST publish anyway, and MUST raise an operator-visible
  alert and append a coverage-loss audit record when a pair becomes uncovered or
  coverage is unknown. A renewal cannot keep its release id: the id is the
  candidate feed `version`, and §3.7.8 permanently rejects a `release_id`
  rebound to different bytes, so every renewal consumes a window slot. Blocking
  the renewal would instead risk the 30-day feed expiry that CLIs predating
  SPEC-023 v0.22.15 still enforce. The scheduled weekly renewal, its Tuesday
  watch and the 6-hourly freshness alarm are retired (v0.22.22, #1938): the CLI
  with advisory age (§3.7.6 rule 4, §3.5 rule 10) is the fleet's stable
  release, so a renewal is an on-demand operator step.

Coverage is a point-in-time check over connected providers. A provider that is
offline during activation and returns later on an older release is an accepted
gap of this requirement; `SPEC-023-R010` is the durable fix.

**SPEC-023-R016 — Freshness renewal stays freshness-only.** A freshness
renewal (the scheduled restamp that re-signs dates) MUST refuse, before any
host mutation, when the renewed release differs from the live release in
content. Content is compared per file after stripping only the fields a
renewal legitimately changes: for the candidate, demand, and rate-card feeds,
`version` and `generated_at`; for the artifact feed, its release-binding fields
and presence; for `tier2-catalog.json`, only `issued_at`, `expires_at`,
`signature`, `catalog_id`, and `version` (so every Tier-2 model entry must be
equal); and `trusted-keys.json` MUST be byte-equal. The check MUST run both
before and under the host lock, using the same shipped, sha-verified
implementation on both sides. Drift names the file and directs the operator to
the catalog-content lane (`SPEC-023-R017`) — its pricing path (`SPEC-023-R019`)
when the rate-card drift is limited to `rows` credit fields, row additions, and
non-`default` row removals — or to a runtime or full release (a
`usd_per_million_credits`, `provider_share_bps`, or `global_multiplier_ppm`
change). A renewal never carries a price change; the continuity rule above is
unchanged by v0.18.0.

**SPEC-023-R017 — Catalog-content release lane.** A committed catalog release
whose change is catalog content only MAY go live without a runtime or provider
app release, through the operator-local catalog-content lane
(`scripts/catalog-content-release.sh`), only when every rule below holds.

1. **Eligibility (content gate).** An offline gate classifies the release
   against live into exactly one lane and the lane proceeds only on
   `catalog-content`. Any other verdict names the more restrictive lane the
   change needs, most restrictive first:
   - `invalid-release` — the release fails `verify-directory` or the serving
     closure (`SPEC-008-R002`), or removes the rate-card `default` row.
   - `full-provider-app` — any change to release or feed `policy_version`,
     schema versions, feed `source`, signer key ids (including the Tier-2
     signature key), `trusted-keys.json` bytes, or whether the release is
     artifact-bound.
   - `pricing` (v0.15.0 only; retired by v0.18.0) — v0.15.0 refused every
     rate-card row change here. From v0.18.0 a rate-card diff limited to the
     three credit fields of `rows` entries, row additions, and non-`default`
     row removals is eligible: the gate yields `catalog-content` together with
     a `pricing` object `{changed, added, removed}` and the release proceeds
     only under `SPEC-023-R019`. Pricing MAY ride with non-pricing content in
     one release.
   - `unknown-predecessor` — the live content is not reconstructible, modulo
     renewal restamp, from a row of the release ledger.
   - `unverified-commit` — the release is not byte-equal to the files at a full
     40-hex commit that is an ancestor of `origin/main`, or that commit lacks
     the release ledger or the serving-exclusion list. The predecessor ledger
     and the exclusion list MUST be read from that reviewed commit, not from
     the operator's working tree. Review of `phase3-binary/catalog/**` and
     `phase3-binary/dist/static/**` is anchored by CODEOWNERS and branch
     protection.
   - `future-static-feed` — a static feed `generated_at` is more than 10
     minutes in the future. A feed that is merely 14 days old or older is a
     stale warning under §3.5 rule 8, not a content-lane refusal, including
     beyond 30 days.
   - `pricing-globals` (v0.18.0) — the rate-card diff changes
     `usd_per_million_credits` or any row's `provider_share_bps` or
     `global_multiplier_ppm`. These are coordinator globals (§3.3.1 rule 4,
     SPEC-005-R013 rule 5) and need a runtime release.
   - `pricing-unacked-move` (v0.18.0) — the effective-price diff
     (`SPEC-023-R019` rule 2) moves a served model onto `default` or onto a
     different rate row without a reviewed acknowledgement.
   - `freshness-or-noop` — no content change against live (use renewal, or do
     nothing).
   **Narrow native-binding assembly exception.** The `unverified-commit`
   byte-equality rule above MAY be satisfied by deterministic reproduction
   from a native-binding recipe committed at that reviewed `origin/main`
   ancestor, rather than by committing the post-cut signed bundle itself.
   This exception exists only for native-MTP bindings whose reviewed CLI
   identity is unavailable before that commit; it is not a general release
   directory override. The recipe MUST bind the exact committed predecessor,
   predecessor ledger and serving-exclusion list, the intended tuple/profile
   scope, every non-identity input, and the permitted identity substitutions.
   The assembler MUST independently verify the signed CLI identity and
   reconstruct every emitted member; activation MUST refuse unless the
   proposed signed bundle is byte-equal to that reconstruction. The bundle's
   signatures and existing wire schemas remain mandatory: the recipe adds no
   feed fields, signer keys or trust roots. Only the recipe-declared native
   bindings and the containing release metadata, signatures and ledger row
   necessary to bind them MAY differ from the reviewed inputs. Unrelated
   catalog, model inventory, prices, CB policy, trust roots and serving
   exclusions MUST remain unchanged. Unknown inputs, undeclared substitutions,
   extra bundle members or nonreproducible bytes yield `unverified-commit`.

   (v0.22.40) There is no identity-only rebind phase: SPEC-048 0.1.81 makes
   the decode-path binding provenance only, so a CLI cut publishes no native
   binding. An expanded GLM sampled profile MAY be assembled and published
   only after genuine SPEC-048-R005 token/state correctness evidence and
   passing formal SPEC-048-R015 qualification.
   When no such parent exists, the predecessor release MUST be byte-equal to
   the committed signed predecessor at the frozen reviewed source, including
   its complete feed inventory; the committed predecessor ledger is retained.
   The parent receipt MUST be null and the parent bundle absent. The assembler
   MUST still reopen full digest-matched LAB R005 and formal R015
   matrix/sustained, and independently authenticate the normal
   published candidate and serving proof. A supplied identity-only parent
   retains the existing exact identity/version and receipt checks. This path
   grants no pre-promotion publication or unchanged-decode qualification.
   Neither phase treats an assembly or offline projection as qualification.
   Every other R017 rule, signature check, ledger/predecessor check, pricing
   gate, CB gate, trust-root check and exact rollback requirement applies
   unchanged; the guarded phase retains SPEC-048-R013's exact signed
   binary/policy/self-test-bank rollback and recovery custody.

2. **Live-binary dry-load.** Before activation the lane MUST prove the release
   loads in the running coordinator binary, using that binary's offline
   validator (`SPEC-008-R004`) with the host's live configuration and the
   window the activation would write. Every retained entry MUST load. A
   validator that is absent from the running binary makes the lane NO_GO until
   a runtime release ships it.
3. **Preflight.** `--preflight` MUST print exactly one GO or NO_GO verdict that
   covers the content gate, the dry-load, `SPEC-023-R015` coverage, and a diff
   of the live coordinator configuration against the last applied
   configuration, and MUST mutate nothing. `--deploy` MUST re-run the same
   checks under the lease before mutating.
4. **Shared lease.** From activation through the evidence verdict and any
   rollback, the lane MUST hold the same host lock set the coordinator deploy
   and the host updater take (the updater lock and the coordinator-deploy lock),
   so a renewal, deploy, or updater run is refused while it is held. The lease
   has a maximum duration enforced by a watchdog, and the host-side lease
   holder stops any still-running command at its hard deadline. Every
   mutation and rollback runs inside the lock-holding process. Losing the
   lease leaves state unknown: the lane MUST NOT roll back from another
   session and MUST stop, naming the lease-lost runbook procedure. Every restore is a compare-and-swap on the expected live state.
   Activation reuses the renewal's shared activation implementation
   (`scripts/lib/autotune-activate.sh`), not a copy.
5. **Required live evidence.** After the `current` swap and SIGHUP, the lane
   MUST collect all of the following, and any failure triggers rollback:
   - (a) the coordinator (not a CDN or cache) serves the release's feed bytes
     and detached signatures exactly (four feeds, five when artifact-bound)
     and reports the incoming release id;
   - (b) a positive `autotune_feed_sighup_reload` success event carrying the
     expected release version and the expected `tier2_catalog_id` and
     `tier2_sha256` (`SPEC-008-R003`); any Tier-2, billing, or autotune
     "reload rejected" event after the SIGHUP is a failure;
   - (c) a canary provider is drained and restarted and passes the existing
     deploy custody checks (except the installed-byte comparison), reporting
     catalog source `coordinator` and the new
     `(catalog_release_id, catalog_candidate_sha256)`; when the canary's
     selected row hash changed, the canary applies the new row before restart;
   - (d) no new `catalog_incompatible` rejection, after the SIGHUP, of a
     `(catalog_release_id, catalog_candidate_sha256)` key that was in the
     admitted set validated for this release and window before activation,
     and no increase in catalog-unavailable providers over a 10-minute
     observation window (raw routing-eligible counts are not the measure).
     Rejections of keys already inadmissible before activation are logged as
     chronic diagnostics and do not fail (d): the release did not cause them,
     and failing on them would block every release while any stale provider
     remains connected;
   - (e) when the release makes a model newly buyer-serving, a strict-pinned
     buyer request to that model succeeds and produces its settlement row.
     **[v0.22.26]** When no connected provider serves that model, matched by
     served model hash (the new one, or the live one for a re-hash), model id,
     or candidate key in the coordinator's `/poolz` at preflight and again
     under the lease, (e) is owed rather than due: the preflight verdict and
     the deploy record the owed models, and the provider release that first
     serves the model owes the strict-pinned buyer request and settlement row
     (its canary acceptance). A provider that serves the model by the lease
     makes (e) due at activation; an unreadable or malformed `/poolz` fails
     closed.
6. **Rollback.** Rollback restores `current` and the exact prior window with
   compare-and-swap, still under the lease; restarts the canary onto the prior
   release; and re-sends SIGHUP. If that reload is rejected the lane alerts and
   performs a controlled coordinator restart; if that fails it stops and names
   the runbook procedure. The failed release MAY be retained in the window only
   when it passed integrity and evidence (a) and (b), the failure was not (d) or
   (e), and `/poolz` shows live providers already advertising it. Rollback MUST
   NOT evict a window entry that live providers advertise to make room.

Every override, refusal, and rollback MUST leave an audit record naming the
release ids and the reason. Nothing in this requirement relaxes §3.7.8
release-id binding, `SPEC-023-R004` artifact rules, or `SPEC-023-R010`.

#### 3.7.10 Pricing corrections through the catalog-content lane (v0.18.0)

Under MoneyTable-A (SPEC-005 §5.6) the coordinator bills from the base-yaml
`rewards.rate_card` rows and refuses any load whose rows differ from the
verified signed `rate-card.json` (SPEC-005-R011). A price correction therefore
changes two host artifacts that MUST move together. SPEC-005-R013 owns the
money invariants (I1–I5); this subsection owns the host procedure.

**SPEC-023-R019 — Rows-only pricing is one journaled, reversible host
transaction.** A committed catalog release whose rate-card change is eligible
under rule 1 MAY go live through the catalog-content lane
(`SPEC-023-R017`) without a runtime release only when every rule below holds.
`SPEC-023-R013` retention, `SPEC-023-R015` coverage, `SPEC-023-R016` renewal
continuity, and every `SPEC-023-R017` rule not amended here apply unchanged.

1. **Pricing scope.** Eligible: a `rate-card.json` diff limited to the three
   credit fields of `rows` entries, row additions, and row removals, plus
   renewal restamp fields; `verify-directory` and the §3.3.1 invariants still
   apply. Removing the `default` row is `invalid-release`. A change to
   `usd_per_million_credits` or to any row's `provider_share_bps` or
   `global_multiplier_ppm` is `pricing-globals` (runtime lane). A
   `policy_version` or schema change stays `full-provider-app`. The refusal
   lanes `pricing-globals` and `pricing-unacked-move` rank after
   `future-static-feed`, so `unverified-commit` and `future-static-feed` remain
   the reported lane when they also apply. Consumers of the gate verdict keep
   requiring `ok` with lane `catalog-content`.
2. **Effective-price diff over served models.** The operator acknowledges
   the effect on served models, not a row diff. The model set M is every
   catalog key and served `model_id` of the candidate, current, and
   retained-window releases, every row key of the live and candidate tables,
   and the distinct `request_log.model` values of the last 30 days. M is
   pinned at preflight (name set and digest ship with the verdict). For each m
   in M, old and new are the `RateFor` resolution (SPEC-005 §5.5) against the
   live and candidate tables, including the resolved row key; names outside
   the normalizer's key grammar are resolved by the coordinator binary's
   validator, never by a second normalizer. The diff lists every m whose
   resolved row key or any of whose three credits changes. A release in which
   some m moves onto `default` or onto a different row (a removal, or an added
   row that captures a normalized key) MUST be refused as
   `pricing-unacked-move` unless m is listed in
   `phase3-binary/catalog/autotune/acknowledged-pricing-moves.json`, read from
   the reviewed commit (CODEOWNERS-covered) and included in the shipped byte
   manifest. One move is exempt (v0.18.1): m resolved to `default` in the live
   table and resolves in the candidate to an added row whose key is exactly m
   (byte-equal, not normalized). That is the effect of adding the row; it is
   still listed in the diff. Under the lease the diff is recomputed over the pinned set plus
   newly seen names; only a new name with an unacknowledged move refuses, and
   a name leaving the 30-day window never invalidates the acknowledgement.
   `request_log.model` is buyer-controlled: control characters (C0, C1, DEL)
   MUST be rendered escaped (`\xNN`) in the diff and on the terminal, and the
   diff digest is computed over the escaped canonical JSON.
3. **Commit-bound verbatim block.** The only yaml bytes the lane installs are
   the `rewards.rate_card` block of `phase4-coordinator/dist/coordinator.yaml`
   at the release's reviewed commit, extracted by the rule-5 boundary. Its
   rows MUST equal the release's signed `rows` under the §3.3.1 rule-4 mapping;
   its sha256 is bound into the verdict and the shipped byte manifest and is
   re-verified under the lease. Price provenance comments live only inside
   that block. The tracked file is CODEOWNERS-covered.
4. **One writer.** While a pricing journal (`.pricing-txn`, rule 7) exists on
   the coordinator host, every writer of the live base `coordinator.yaml` or
   its overlay (the coordinator deploy, the host updater, the Tier-2
   activation and enforcement scripts and watchdog, deploy recovery, the
   freshness renewal, the content lane, and any manual SIGHUP procedure) MUST
   refuse, and each takes the lane's host lock set (updater lock, then deploy
   lock) for its read-modify-write and SIGHUP. The rule is one shared guard,
   and a static check fails any writer that lacks it. Preflight refuses unless
   the installed host copies of those writers hash to a guard-bearing version
   listed in the lane manifest. A SIGHUP from any source during the
   transaction can only apply the on-disk pair (prior, candidate, or a
   parity-rejected mixed pair), so it cannot violate SPEC-005-R013 I1.
5. **On-host splice and base-equivalence proof.** The candidate base yaml is
   built on the coordinator host; live yaml bytes MUST NOT leave the host
   (only digests and the rule-2 diff return). The splice replaces exactly the
   `rate_card:` child of the one column-0 `rewards:` mapping: the block runs
   from that line to the line before the first following line (comment or
   not) whose indent is at most the child's, or EOF; blank lines directly
   before the boundary stay outside. It refuses tabs, CRLF, BOM, multiple
   documents, anchors, aliases, tags, flow style inside `rewards`, and
   duplicate keys, and it asserts byte identity of everything outside the
   block. The authoritative proof is the running coordinator binary's
   validator: it parses the live base and the candidate with the
   coordinator's yaml parser, removes the `rewards.rate_card` value from both,
   and MUST find the remaining trees equal node by node (kind, tag, value,
   style, and mapping key order significant; comments and positions ignored),
   and MUST find the candidate's rate-card rows equal to the release rows
   under the rule-4 mapping. The same dry-load MUST pass runtime rate-card
   parity (SPEC-005-R013 I1) with the live overlay unchanged and report the
   candidate config digest, the expected billing-table digest, and the
   expected served-card digest. A parity mismatch is NO_GO with nothing
   mutated.
6. **Preflight and operator acknowledgement.** Preflight is read-only and
   additionally refuses when: foreign recovery state exists (deploy-recovery
   markers, an updater transaction, Tier-2 enforcement or watchdog
   transactions, or a pricing journal or journal temp directory whose owning
   process is live); the overlay carries any `rewards.rate_card`,
   `provider_share`, `global_multiplier`, or `usd_per_million_credits` key;
   the installed recovery helper, recovery units, coordinator guard drop-in,
   and their unit dependencies are missing or of unknown hash; the
   coordinator-served card, the on-disk `current` card, and the applied-config
   record's served-card digest disagree (prior state not settled); or the live
   base digest differs from the applied-config record. `--deploy` MUST carry
   the preflight's effective-diff digest, which the operator acknowledges after
   reviewing the shown price table; under the lease the lane re-runs every
   preflight check and refuses if any digest moved. A coordinator binary
   whose applied-config record lacks the billing-table, served-card, release,
   and billing-snapshot fields is NO_GO (pricing needs the enabling runtime
   release).
7. **Journal.** Before the first mutation, under the lease, the lane writes a
   durable root-only journal (`/opt/macprovider/.pricing-txn`, built in a
   same-directory temp directory, fsynced, renamed, parent fsynced) holding
   the exact prior and candidate yaml bytes with owner and mode, the exact
   prior window bytes or `absent`, and a manifest of every digest needed to
   recognize the prior and candidate states: yaml, overlay presence and
   digest, `current` target, window, and the full file-digest set of both
   releases, plus (v0.18.2) the Tier-2 trust root the gate verified with
   (bytes and sha256). State S is (base digest, overlay presence and digest,
   `current` target, window bytes, digest set of the `current` release), each
   file member with its owner, group, and mode (v0.18.2). Phases are
   written durably before each step: `prepared` → `mutating` → `hup-intent`
   → `verifying` → `verified`, or `rolling-back` → `rolled-back`, plus
   `restored-unverified` (rule 8). Every yaml install (forward, rollback,
   recovery) is a same-directory temp file with explicit owner, group, and
   mode taken from the journal, fsynced, renamed, parent fsynced; release
   directories and every `current` or window rename are fsynced. Restore
   order is always yaml, then `current`, then window. Stale journal temp
   directories whose owning process is gone are removed under the lock set.
   Recovery (`--recover-pricing-txn`, same locks, journal-only state):
   `verified` or `rolled-back` requires S to equal the candidate or prior
   respectively (release re-hashed and verified with the journal's pinned
   Tier-2 trust root) and then finalizes without a SIGHUP; any other phase
   restores each item by compare-and-swap (candidate → prior; prior bytes with
   the journal's owner and mode → skip; prior bytes with any other owner or
   mode → reinstalled with the journal's; anything else stops with the
   journal kept and an alert), then, if the coordinator runs, always sends one SIGHUP and
   finalizes only on positive live evidence — an applied-config record loaded
   after that SIGHUP whose config, billing-table, and served-card digests equal
   the prior values, and coordinator-served card bytes equal to the prior
   bytes. The journal is removed only after a terminal finalize.
8. **Pre-start recovery and closer.** The coordinator's pre-start recovery
   unit runs pricing recovery before deploy recovery. With a pricing journal
   present and the lock set free, a non-terminal phase is restored to the
   prior pair by the rule-7 compare-and-swap rules without a SIGHUP and the
   phase becomes `restored-unverified`; a repeated start re-runs the restore
   idempotently; `verified` or `rolled-back` is verified by bytes only
   against the journal digest sets (so an expired Tier-2 catalog never blocks
   boot) and finalized. A held lock set means a live holder: pre-start skips,
   and a boot on a mixed pair fails parity closed. Deploy pre-start recovery is
   a no-op while only a pricing journal exists, and fails when it holds its own
   marker alongside a pricing journal (a conflict named in the runbook). A
   compare-and-swap failure blocks start with a named runbook step.
   `restored-unverified` terminalizes by one rule, shared by operator
   recovery and a post-start closer unit: a `source=boot` record, or a record
   from recovery's own SIGHUP, loaded after the restore (bound to the boot id
   and a restore nonce, ordered by monotonic process start, never by wall
   clock alone), with config, billing-table, and served-card digests equal to
   the prior values and served card bytes equal to the prior bytes. The closer
   waits a bounded time for the boot record, serializes with operator
   recovery on the lock set, and alerts on failure.
9. **Publish.** Under the lease, after the `SPEC-023-R017` compare-and-swap on
   `current` and the gate re-check: phase `mutating` → yaml compare-and-swap
   (live equals prior) → durable candidate install → window write and
   `current` swap → final pre-signal compare-and-swap (S equals candidate) →
   phase `hup-intent` → one SIGHUP → phase `verifying`.
10. **Evidence.** `SPEC-023-R017` evidence (a)–(e) applies; (a) includes
    `/v1/rate-card` and `.sig`. Evidence (b) additionally requires an
    applied-config record with `source=sighup`, loaded at or after the
    SIGHUP, whose config digest equals the candidate, overlay unchanged,
    billing-table and served-card digests equal the expected values, and
    billing snapshot id greater than the prior; `autotune runtime economics
    reload rejected` is a rejection event. Before `verified`, still under the
    lease, S is re-read without following symlinks and MUST equal the
    candidate. Any failure rolls back. Gateway convergence (public card equals
    the release bytes within 660 s, SPEC-006-R008) is alert-only: it never
    rolls back a correct price (SPEC-005-R013 I3).
11. **Rollback.** On a post-mutation failure, or an interrupt or deadline while
    the lease is demonstrably held: phase `rolling-back` → yaml
    compare-and-swap restore (candidate → prior; prior → skip; anything else
    stops, alerts, and exits) → `current` compare-and-swap → exact prior
    window restore → final pre-signal compare-and-swap (S equals prior) → one
    SIGHUP → an applied-config record loaded at or after it with digests equal
    to the prior values and an advanced billing snapshot id, and served card
    equal to the prior bytes → phase `rolled-back` → finalize. A rejected
    SIGHUP falls back to the `SPEC-023-R017` controlled restart and requires a
    `source=boot` record equal to the prior; failing that, the lane stops with
    the journal kept and names the runbook procedure. Confirmed lease loss
    never rolls back: the lane stops, keeps the journal, and recovery runs after
    the lock set is reacquired. Rollback is proven by automated and harness
    tests; it is not drilled against production pricing.
12. **Runtime floor.** From the SIGHUP on, requests can be priced at a new
    rate generation, and only a #1693-capable coordinator prices wholesale
    history per generation (SPEC-005-R013 I5). So before the first pricing
    mutation the lane MUST durably write a root-owned floor marker
    (`<install root>/.pricing-runtime-floor`, recording the enabling commit)
    that is never rewritten or removed. While it exists, the deploy (incoming
    binary and rollback target), its crash recovery, and the Pearl updater
    (candidate and rollback target) MUST refuse, before any mutation, to
    install or restore a coordinator binary that lacks the pricing validator
    capability (`--validate-autotune-release --expect-base-equivalent`). Deploy
    scripts from tags older than #1693 cannot enforce this, so running one
    after enablement is prohibited by operator rule. While the marker exists,
    a deploy's catalog-regression override MUST also be refused when the
    incoming release's rate rows differ from the live release's (v0.18.2): it
    would move prices outside this lane.

Every refusal, override, recovery, and rollback MUST leave an audit record
naming the release ids, the effective-diff digest, and the reason. Nothing in
this requirement lets the lane sign, re-sign, or edit a feed on the host.

### 3.8 Signed release manifest (SPEC-023-R028, v0.22.42)

**SPEC-023-R028:** Every catalog release MUST carry one signature over its
`release.json`. A consumer that implements this revision MUST authenticate
a feed that the verified manifest binds by the feed's digest. It MUST fall
back to the per-feed sidecar when no verified manifest binds that feed, or
when the feed body still differs from the bound digest after one
cache-bypassing refetch (rule 4).

1. **Artifact.** `release.json.sig` is a detached sidecar in exactly the
   §3.5 rule 2 shape. It holds an Ed25519 signature over the exact bytes of
   the release's `release.json` (§3.7.8). Its `key_id` MUST equal the
   `signer_key_id` that `release.json` binds for `autotune-candidates.json`.
   Every bound feed other than `tier2-catalog.json` MUST name that same
   `signer_key_id`. `tier2-catalog.json` keeps its own Tier-2 signer and its
   own verification; the manifest binds only its digest.
2. **Signing and generation.** The signing step signs `release.json` after
   the generator's final rebind, so the signature covers the published
   bytes. When a `generate` run changes the `release.json` bytes, it removes
   the stale `release.json.sig`. The generator's `verify` and
   `verify-directory` verify `release.json.sig` when it is present. An
   unknown or retired key, a failed signature, or a feed entry bound to a
   different signer fails the release closed. `verify` reports a release
   without the sidecar, because releases cut before this revision have none.
3. **Release directory and transport.** `release.json.sig` sits beside
   `release.json` in the release directory. The catalog-content lane
   (§3.7.9) and the static-feed renewal copy it from the reviewed commit,
   and the reviewed-commit byte proof covers it. The coordinator reads both
   files from the directory that holds the configured candidate feed. It
   serves `release.json` at `/v1/catalog-release` and the sidecar at
   `/v1/catalog-release.sig`. When the sidecar is present, the coordinator
   MUST, before serving any feed:
   - verify it under the static-feed keyring;
   - require that its signer is the candidate catalog's signer;
   - require that `release_id` and `policy_version` equal the candidate
     catalog's;
   - require that every feed it serves (candidate catalog, demand rank, rate
     card, CB policy, artifact feed, native-MTP admission feed body) is bound
     with the served `sha256`, `bytes` and sidecar signer.

   Any mismatch, a malformed manifest or a key outside the closed key sets
   (with `bytes` an integer) fails the release dry-load
   (`--validate-autotune-release`) and the SIGHUP reload closed. At
   startup the coordinator logs the rejection as an error and treats the
   manifest as absent, so a bad manifest alone never keeps it down; every
   other feed error still fails startup. Both routes are served with
   `Cache-Control: no-cache`. When the sidecar is absent, both routes answer 404 and every feed is served exactly as
   before. A release installed by a path that does not yet carry the
   sidecar (for example a provider-release asset set fixed by §3.7.8 Stage
   A) serves no manifest; consumers then use the per-feed sidecars.
4. **Consumer verification.** A CLI that implements this revision fetches
   `/v1/catalog-release` and `/v1/catalog-release.sig` once per load from
   the same origin as the feeds. It verifies them under §3.5 rules 2-4 with
   the same release-pinned keyring and parses the manifest as a closed
   document: exactly `feeds`, `generated_at`, `policy_version`,
   `release_id` and `schema_version`, and each feed exactly `bytes`,
   `sha256`, `signer_key_id` and `version`.
   - The covered feeds are the candidate catalog, demand rank, rate card,
     artifact feed and CB policy.
   - When the verified manifest binds a feed body with equal `sha256` and
     `bytes`, the body is authenticated. Its signer is the entry's
     `signer_key_id`, and its per-feed sidecar is not fetched.
   - When the manifest binds the feed to other bytes, the consumer first
     refetches a cached manifest once, because the release may have rolled
     over between fetches. Feeds are served cacheable (`max-age`) while the
     manifest is `no-cache`, so after a rollover a locally cached body of
     the previous release can meet the new manifest. If the body still
     differs, the consumer refetches the feed body once, bypassing its
     local HTTP cache, and checks it against the manifest again. A match
     authenticates the refetched body, and the consumer uses those bytes.
   - If the refetched body still differs (or the refetch fails), the
     consumer verifies those exact bytes by their per-feed sidecar, which
     stays a valid trust root (rule 5). It fetches that sidecar past the
     local cache too when the body was refetched. Only when the sidecar
     also fails does the feed fail exactly as a per-feed signature failure
     does: same warning class, same fallback. A manifest mismatch alone
     never turns CB off.
   - When the manifest or its sidecar is missing, malformed or unverified,
     or does not bind the feed, the consumer verifies that feed by its
     per-feed sidecar as §3.5, §3.7 and §12.6 define.
   - Every non-signature check is unchanged: schema, policy version,
     timestamps, §3.5 rule 11 pairing, §3.7.2 signer equality, §3.7.5
     consistency and the §12.6 policy rules.
   - The native-MTP admission sidecar and its signed challenge bank keep
     their §12.5 signatures.
5. **Per-feed sidecars stay.** Until no connected CLI predates this
   revision, every release MUST keep shipping every per-feed sidecar, and
   the coordinator MUST keep serving them. A CLI that cannot fetch the CB
   policy signature turns CB off (§12.6). Removing the per-feed sidecars, so
   a release carries exactly one signature, is a later revision. That
   revision is made only after the lowest connected CLI version implements
   this one.
6. **Compatibility-set manifest.** `release.json.sig` MUST NOT join the
   provider payload's exact nine-name `components.catalog.files` map, for
   the §3.7.8 Stage A reason.
7. **Serve start reads past the local cache (v0.22.54).** The feeds are
   served cacheable (`max-age`), and rule 4 repairs a cached body only for a
   feed a served manifest binds. A `serve` start therefore fetches every
   feed body and sidecar it reads past its local HTTP cache, with the same
   rate-limit retries as any feed fetch, so it never pairs a cached
   candidate catalog of one release with a fresh CB policy of the next. The
   in-session catalog refresh (§3.6 provider refresh) fetches the same way.
   Every check of §3.5, §3.7, §12.6 and rule 4 applies unchanged to the
   fetched bytes.

AC-CAT-29 (`SPEC-023-R028`, signed release manifest): The generator's
`verify-directory` rejects a release directory whose `release.json.sig` is
forged, is from an unknown key, or is malformed. The manifest verifier
accepts a test-key signature over the exact manifest bytes. It rejects other
bytes, a key that no static feed entry names, an untrusted key, and a static
feed bound to another signer. The coordinator serves the signed manifest
and its sidecar byte-for-byte and answers 404 without the sidecar. It fails
closed on: a bad signature; an unknown key; a trusted key that is not the
candidate signer; a served feed whose digest differs or is unbound; a
static feed bound to another signer; another release; an unknown or missing
key; a non-integer `bytes`; and a sidecar without a manifest. At startup it
drops a rejected manifest, serves every feed and answers 404 on both
routes; the dry-load and SIGHUP reload still reject it. The CLI authenticates a bound feed from a
verified manifest without fetching its sidecar. On a bound digest mismatch
it refetches the feed body once past its local cache and accepts a
refetched body the manifest binds; a body that still mismatches is accepted
only through a valid per-feed sidecar over those exact bytes and is an
integrity failure otherwise. It falls back to the per-feed sidecar when the
manifest is absent or unverified, and refetches a stale cached manifest
once. The manifest parser accepts `bytes` only in integer spelling.

## 4. Formula (updated v0.12.0)

**Score-A (shipped CLI):** payout term amended by v0.20.2 (#1734) to full
unrounded economics — completion plus prompt (and cached-prompt behind C) with
both `global_multiplier_ppm` and `provider_share_bps` applied; the throughput,
demand-floor, and supply-deficit multipliers are unchanged:

```text
payout    = (completion_rate_per_mtok + R × effective_prompt_rate)
          × global_multiplier × provider_share
          # R = 0.5, C = 0.0 (see v0.20.2 change log)
          # effective_prompt_rate = (1 − C) × prompt_rate_per_mtok
          #                       + C × prompt_cache_hit_rate_per_mtok
          # global_multiplier = global_multiplier_ppm / 1_000_000
          # provider_share    = provider_share_bps / 10_000
raw_score = payout × measured_sustained_tps × cb_gain
          × max(demand_weight, cold_start_floor)
          × effective_supply_deficit_multiplier
```

Rewriting published `demand_weight` is **not** a 16 GB guarantee: `cold_start_floor = 0.15` lifts any global max-norm `< 0.15` back to 0.15, so Llama 8B and 3B can flatten again. #1483 is the Score-A belt.

**SPEC-023-R023 — Full-economics payout ranking.** The Score-A `raw_score` payout term MUST be the provider's full unrounded economics `(completion_rate_per_mtok + R × effective_prompt_rate) × global_multiplier × provider_share`, where `R` (the prompt:completion token ratio, a compile-time constant `= 0.5`) and `C` (the prompt cache-hit fraction, `= 0.0` for this revision) are named constants, `effective_prompt_rate = (1 − C) × prompt_rate_per_mtok + C × prompt_cache_hit_rate_per_mtok`, `global_multiplier = global_multiplier_ppm / 1_000_000`, and `provider_share = provider_share_bps / 10_000`. Both `global_multiplier_ppm` and `provider_share_bps` MUST be applied. Ranking MUST compare this payout (and the derived `raw_score`) on its **unrounded** value: two rows whose true economics differ by less than the 6-decimal JSON precision MUST NOT collapse into a rounded tie. The 6-decimal rounding is applied ONLY at the JSON-visible `raw_score` / earning-potential output fields, never to the ordering key. The full `raw_score` is this payout term multiplied by `measured_sustained_tps`, `cb_gain` (v0.22.59: the measured aggregate gain of this Mac's newest decided SPEC-038 FR-CB10 result for the row's `model_sha256` on its hardware class, measured by the current probe version (`cb-probe-v4`) only, clamped to `[1.0, granted slots]`; 1.0 for a stored refusal; for a row without such a result, the median of this Mac's current-probe granted gains, at least 1.0, so an unmeasured challenger is not ranked below a measured incumbent; 1.0 when this Mac has no current-probe grant), `max(demand_weight, cold_start_floor)`, and the bounded supply-deficit multiplier — throughput and demand are multiplicative score inputs, not merely tiebreakers. Ranking MUST compare the unrounded `raw_score`; rows with a genuinely equal unrounded `raw_score` then break by `measured_sustained_tps`, then `max(demand_weight, cold_start_floor)`, then model key ascending (the §4.1 8 GB Bonsai preference is the only override of this order). At `C = 0.0` the cached-prompt term is present but contributes nothing; a future revision setting `C > 0` from a measured cache-hit signal activates it without a formula change. Selector-policy only: this reprices nothing and requires no signed-feed or coordinator change.

**Score-B (FeedSchema-B CLI, later belt):** MUST NOT activate until FeedSchema-B has published `or_completion_tokens_30d` on every recommendable row (same bridge CLI + coordinator parser + previous-stable gate as AC-MKT-9). Until then the shipped CLI remains Score-A. When Score-B is active it ranks §4 `eligible_rows` using published `or_completion_tokens_30d`. If Score-B is active and that field is missing on any `eligible_row`, fail closed (do not 0-fill, do not emit `1/|n|`).

```text
eligible_rows = rows where:
  rate_card_enabled AND
  recommendable == true AND
  hardware_fits(model, mac) AND
  local_autotune_passes(model, mac)

provider_share(row) = provider_share_bps(row) / 10_000
tokens_30d(row) = or_completion_tokens_30d(row)   # required published integer under FeedSchema-B

positive = { j in eligible_rows | tokens_30d(j) > 0 }

demand_share(row | mac) =
  if positive is empty:
    fail closed                 # no rankable OpenRouter volume on this Mac
  else if tokens_30d(row) == 0:
    0                           # do not boost no-history above a 1-token peer
  else:
    tokens_30d(row) / sum(tokens_30d(j) for j in positive)

raw_score(row | mac) =
  completion_rate_per_mtok(row)
  × provider_share(row)
  × measured_sustained_tps(row, mac)
  × demand_share(row | mac)
  × effective_supply_deficit_multiplier(row)

recommended_model =
  eligible row with highest raw_score, breaking ties by:
    1. demand_share DESC
    2. measured_sustained_tps DESC
    3. model key ASC
```

Score-B share is among §4 `eligible_rows` on this Mac, not vs gpt-oss-120b. `cold_start_floor` is **not** applied as a Score-B share. Score-B retires `demand_weight` from `raw_score` in that CLI generation; the field remains on the feed for Score-A.

Constants locked in v0.6:

| Constant | Value | Rule |
|---|---:|---|
| `cold_start_floor` | `0.15` | From demand-rank JSON; schema validation fails if the fetched value differs. Score-A only: `max(demand_weight, floor)`. Not a Score-B share. |
| supply-deficit bound | `0.5...2.0` | Applied to explicit or provider-count-derived deficit multipliers. Missing supply data uses `1.0`. |
| `diversification_band` | `0.85` | Retained in demand-rank JSON schema for forward compatibility; **not used for recommendation pick in v0.5**. Re-enable when supply exceeds demand. |
| `provider_share` | `0.90` | Represented by rate-card row `provider_share_bps = 9000`; the row value is authoritative, but v0.5 rows are expected to use 0.90. |
| `tier_weight` | `1.0` | Applies to all rows and tiers in v0.5. Tier-specific calibration is deferred to v0.2 follow-up. |
| ranked output length | `5 (+1 donor fallback)` | The JSON `candidates[]` array defaults to the top 5 rows after ranking, including eligible rows first and then selected ineligible diagnostic rows only when no eligible row exists. When `donor_fallback_explanation` is present for a fallback outside those 5 rows, emit that donor fallback as one additional displayed candidate so the explanation remains bound to a visible model. |
| `diversification_id` | HMAC-derived stable ID | Used for recommendation-cache identity only in v0.5; does not alter `recommended_model` selection. |

**Real provider earnings** are recorded after tokens are served:

```text
real_earnings = sum over transcript entries of (token_count × rate_per_token)
```

Displayed candidate capacity is a per-token throughput estimate:

- `tokens_per_second` is the measured `sustained_tps` from local autotune benchmark.
- `platform_fee` is derived from the `provider_share` split at recommendation time.
- `raw_score` is for ranking only; the transcript must say the result is an estimate.

### 4.1 RAM-tier preference (v0.22.59)

The v0.11.0 RAM-class rule (#1483), which ranked the 8 GB onboarding SKU (Llama 3.2 3B) below every eligible 8B row on 16 GB-class Macs regardless of `raw_score`, is removed (#2548). Since the 2026-11-30 market reprice every row carries its own market rate, and the §4 `raw_score` (with `cb_gain`) ranks the rows: when the 3B row earns more on a Mac, it is recommended there.

**8 GB preference (SPEC-023-R007).** On exactly 8 GB hardware, the exact
case-normalized catalog key `prism-ml/ternary-bonsai-2-2b-mlx-2bit` ranks
before all other eligible rows only when it passes every existing §5 paid
eligibility gate. This is a stable per-row sort key, applied after eligibility;
all other eligible rows retain their economics order. A missing, candidate,
listed, blocked, unpriced, unverified, unfitting or unhealthy Bonsai row gains
no preference. The ordinary eligible ranking and incumbent fallback remain
available. Other hardware tiers, including the 16 GB+ rule above, are unchanged.
In particular a Bonsai row with `min_ram_gb <= 4` is an onboarding SKU under
that existing rule. This preference creates no signed catalog promotion and
remains ineffective until genuine catalog/demand promotion and local paid
eligibility are satisfied; SPEC-023 §16.3 and the campaign's actual buyer-UX
acceptance gates remain mandatory.

The winner retains `selected_best_expected_earning_potential` solely as the
legacy selection discriminator required by installed Malibu readers; under a
policy override it does not assert the maximum raw economic score. Its human
summary MUST say `Selected by the 8 GB model-tier preference after paid
eligibility checks.` Every displaced eligible row MUST use
`deprioritized_8gb_model_tier_preference` and explain the tier preference,
never falsely claim lower earnings. Candidate `why` MUST use the same truthful
policy summary for both winner and displaced rows. Numeric raw and earning scores remain
unchanged. Selected and alternative explanation bindings (§6) still apply.
The SPEC-003 8 GB default is conditional on these gates, with the existing
eligible model as fallback; changing this selector alone publishes no feeds.

## 5. Eligibility gates (mandatory pre-filter)

A row is eligible only if every gate passes:

1. `recommendable == true` in `demand-rank.json`.
2. `hardware_fits(model, mac)` passes.
3. `local_autotune_passes(model, mac)` passes.
4. The candidate catalog row has `runtime_status == "recommendable"`.
5. For PAID-DEFAULT selection, the candidate catalog row has `bench_gate.provenance.source != "omlx_seeded"`. This gate scopes ONLY the paid-default (recommended-model) path: an `omlx_seeded` row is never a paid default. It does NOT bar the row from local-only, unpaid donor selection, which MAY offer an `omlx_seeded` row with the mandatory provisional label (§7.2, §8).
6. The coordinator rate card has a row for the model either verbatim, through `normalizeModelKey`, or through the §3.3 `default` fallback after those specific lookups miss.

Rows with `bench_gate.provenance.source == "omlx_seeded"` are provisional rows. They MAY appear only with `runtime_status` equal to `candidate` or `listed`; they MUST NOT appear as `recommendable` and MUST NOT become paid defaults. They MAY still be selected in local-only, unpaid donor mode (§7.2, §8), which is not a paid-default and does not admit a network-connected paid provider. The oMLX seed MUST NOT be sole or partial evidence for promotion.

Promotion from `listed` to `recommendable` depends solely on at least `N` verified provider autotune measurements on eligible hardware as defined in §12; the oMLX seed is neither a pass/fail criterion for promotion nor an input to the promoted gate. On promotion, the advisory gate is recomputed solely from those verified provider measurements, `bench_gate.provenance.source` is set to `verified_provider_matrix` (§3.2), and `bench_gate.gate_seed` is removed.

**Promotion is DEFINED but PROHIBITED in Stage 1 (fail-closed deferral).** An `omlx_seeded` (or formerly-`omlx_seeded`) row MUST NOT be promoted to `recommendable` until the Stage-2 verified-evidence-record mechanism — signed immutable per-measurement references plus deterministic aggregation of the `N` verified provider autotune measurements — exists. The promotion transition and its target provenance (`verified_provider_matrix`) are specified here so the contract is complete, but the transition is inert and MUST NOT be exercised in Stage 1: with no verifiable evidence-record mechanism, a promotion cannot be proven backed by the `N` measurements, so it fails closed (stays `listed`). The evidence-record mechanism is deferred to a later stage.

Note: `bench_gate.min_sustained_tps` and `bench_gate.max_4k_ttft_ms` are advisory drift targets, never a coordinator admission veto. SPEC-032's autotune hello-gate no longer hard-gates admission on the advisory `bench_gate` (SPEC-032 FR-HG3/FR-HG4); any hard performance admission gate is a separate field backed by verified-provider evidence.

`hardware_fits(model, mac)` rules:

- v0.1 uses a fixed `safety_margin_gb = 4`.
- The signed candidate catalog must expose `model.min_ram_gb` as the resident-fit floor excluding this safety margin.
- The RAM headroom check is `model.min_ram_gb <= mac.ram_gb - safety_margin_gb`.
- The signed candidate catalog must expose `min_bandwidth_tier`. Dense 32B/70B and developer dense rows must honor their tier gates; small-active MoE rows may pass on Tier-C when RAM and local probes pass.
- Unknown hardware tier is treated as `C`; `min_bandwidth_tier` comparison uses the §3.1 order `S >= A >= B >= C`.

`local_autotune_passes(model, mac)` rules (v0.1 rules with v0.2 amendments applied — see change log v0.2 point 1):

- `sustained_tps >= model.bench_gate.min_sustained_tps` **[v0.2 amendment: advisory; missing emits `tps_below_gate` warning but does not veto eligibility]**.
- `ttft_ms <= model.bench_gate.max_4k_ttft_ms` **[v0.2 amendment: advisory; missing emits `ttft_above_gate` warning but does not veto eligibility]**.
- `swap_detected == false` **[amended v0.9 / #742: `swap_detected` == sustained CRITICAL memory pressure (≥2 samples Critical AND ≥50% of readable samples Critical) is a hard block for paid recommendation. When it causes no paid row to land, emit `swap_observed_under_load`. Advisory Warning-majority pressure does not set `swap_detected` and does not block (telemetry only). Fail closed to true only when the whole series is unreadable. Donor mode keeps swap advisory]**.
- `buyer_ttft_ceiling_ms == 0 OR ttft_ms <= buyer_ttft_ceiling_ms` **[v0.8 / #744: hard block for paid recommendation only. The operator-set ceiling protects buyer UX and is independent of catalog `bench_gate.max_4k_ttft_ms`. Enabling donor mode does not bypass the paid-path ceiling; donor fallback remains local-only and may still name a compatible row separately]**.
- `thermal_throttle_detected == false` **[amended v0.9.4 / #1269: `thermal_throttle_detected` == SUSTAINED thermal throttle (≥2 readable thermal samples `.serious`/`.critical` AND ≥50% of readable samples throttling) is a hard block for paid recommendation. A lone transient throttle amid a benign fair/nominal oscillation does NOT set it. Fail closed to true only when the whole thermal series is unreadable. Donor mode remains unaffected]**.
- The candidate benchmark must be from the current `benchmark_id` or from a cached run whose candidate catalog hash, binary version, model ID, and HMAC-derived hardware identity hash match and whose `generated_at` is no older than 7 days.
- There is no default 60_000 ms TTFT feasibility ceiling on the paid `--recommend` path. Omitting `--gate-ttft-ms` with `--recommend` disables that probe feasibility ceiling. Classic non-recommend Stage 1/2 retains the SPEC-013 default. The paid buyer-facing ceiling is the separate `--buyer-ttft-ceiling-ms` policy knob above.

In v0.4, there is no paid financial gate. All eligible rows proceed to recommendation regardless of earnings projections. Real earnings are recorded only after tokens are served.

## 6. Output JSON contract (`autotune --recommend`)

`autotune --recommend --json` MUST emit deterministic field order exactly as shown below. Unknown optional data uses `null`; fields are not reordered, renamed, or omitted, except for the opt-in `context_calibration` extension defined by SPEC-023-R003 and the opt-in `concurrency_calibration` extension defined by SPEC-023-R009. `context_calibration` appears immediately after `serve_config` only when `--calibrate-context` completes successfully; `concurrency_calibration` appears immediately after `context_calibration` (or, when `--calibrate-context` was not requested, immediately after `serve_config`) only when `--calibrate-concurrency` completes successfully. Both are absent otherwise, preserving the pre-v0.9.5 byte shape for ordinary runs. The explanation fields are additive `autotune_recommend.v1` extensions. Older v1 documents without them remain schema-decodable by Malibu for compatibility, but they are not valid recommendation display/adoption evidence for a non-null `recommended_model`; Malibu MUST reject recommended documents that lack selected/candidate explanation parity rather than rendering legacy free-text rationale as trusted recommendation evidence. Malibu treats this document family as advisory display evidence unless a later schema adds verifiable adoption authority; explanation parity alone is not one-click adoption authority.

```json
{
  "schema_version": "autotune_recommend.v1",
  "generated_at": "<RFC3339>",
  "hardware": {
    "machine": null,
    "chip": "<string>",
    "memory_gb": 0,
    "bandwidth_tier": "C",
    "detected": true,
    "os_version": "<string>",
    "binary_version": "<string>"
  },
  "inputs": {
    "rate_card_version": "<string>",
    "demand_rank_version": "<string>",
    "candidate_catalog_version": "<string>"
  },
  "recommended_model": "<model_key-or-null>",
  "prompt_rate_usd_per_million_tokens": null,
  "completion_rate_usd_per_million_tokens": null,
  "serve_config": null,
  "context_calibration": {
    "schema_version": "autotune_context_calibration.v1",
    "recommended_context": 8000,
    "safe_upper_bound": 50000,
    "minimum_context": 4000,
    "ttft_ceiling_ms": 8000,
    "quantum": 1000,
    "prompt_reserve_tokens": 256,
    "completion_tokens": 1,
    "measurements": []
  },
  "concurrency_calibration": {
    "schema_version": "autotune_concurrency_calibration.v2",
    "recommended_max_batch": 4,
    "tier_constant_max_batch": 4,
    "memory_fit_cap": 8,
    "hard_cap": 32,
    "ttft_ceiling_ms": 8000,
    "ttft_regression_factor": 1.5,
    "min_aggregate_gain_fraction": 0.15,
    "calibration_context_tokens": 200000,
    "probe_prompt_tokens": 1792,
    "prompt_reserve_tokens": 256,
    "completion_tokens": 1024,
    "draft_pinned": false,
    "measurements": []
  },
  "candidates": [
    {
      "rank": 1,
      "model": "<model_key>",
      "eligible": true,
      "prompt_rate_usd_per_million_tokens": 0.0,
      "completion_rate_usd_per_million_tokens": 0.0,
      "tokens_per_second": 0.0,
      "memory_headroom_gb": 0.0,
      "confidence": "low",
      "why": "<one-line reason>",
      "raw_score": 0.0,
      "explanation": {
        "summary": "<safe one-line rationale>",
        "warning_state": "ready",
        "measured_tps": 0.0,
        "throughput_source": "measured",
        "memory_fit": {
          "required_gb": 0,
          "total_gb": 0,
          "safety_margin_gb": 4,
          "headroom_gb": 0.0
        },
        "demand_signal": {
          "rank": null,
          "weight": 0.0,
          "recommendable": false,
          "min_provider_target": 0,
          "ready_provider_count": null,
          "supply_deficit_multiplier": 0.0
        },
        "rate_signal": {
          "prompt_rate_usd_per_million_tokens": 0.0,
          "completion_rate_usd_per_million_tokens": 0.0,
          "provider_share_bps": 0,
          "provider_completion_payout_usd_per_million_tokens": 0.0
        },
        "earning_potential": {
          "score": 0.0,
          "kind": "relative_ranking_score",
          "note": "Estimated earning potential only; actual rewards depend on buyer demand, uptime, accepted work, and settlement."
        },
        "local_health": {
          "warnings": []
        },
        "confidence": "low",
        "lost_reason": "<machine_reason_slug>"
      },
      "bench_gate_provenance": {
        "source": "policy",
        "notes": "#744 audit: gate set by operator policy to broaden eligibility."
      },
      "bench_gate_drift": [],
      "buyer_ttft_ceiling_exceeded": false
    }
  ],
  "warnings": [],
  "selected_explanation": null,
  "alternative_explanations": [
    {
      "rank": 2,
      "model": "<model_key>",
      "eligible": true,
      "lost_reason": "lower_expected_earning_potential",
      "summary": "<safe one-line rationale>",
      "expected_earning_potential_score": 0.0
    }
  ],
  "donor_fallback_explanation": null
}
```

Schema rules:

- `schema_version` is exactly `autotune_recommend.v1`.
- `generated_at` is RFC3339 UTC.
- `hardware.memory_gb` is an integer greater than or equal to `1`.
- `hardware.bandwidth_tier` is one of `S`, `A`, `B`, `C`, or `unknown`.
- `recommended_model` is a model key string when at least one eligible row exists; otherwise `null`.
- `prompt_rate_usd_per_million_tokens` and `completion_rate_usd_per_million_tokens` are USD/M rates for the selected recommendation, derived from rate-card credits and `usd_per_million_credits`. Both are `null` when `recommended_model` is `null`.
- `serve_config` is `null` in recommendation-only output when no apply-ready serving configuration has been attached. When present, it is the exact model/knob payload the installer can apply for the selected recommendation; donor outcomes keep `donor_mode = true`.
- Without `--calibrate-context`, `serve_config.max_context_override` is the `SPEC-023-R018` default (§9.3, v0.15.2): `min(RAM-tier default, declared model maximum, memory-safe context, SPEC-028 draft cap when a draft model is configured)`, where an unknown bound drops out and the 4,000-token floor never stands in for one. `serve_config.max_concurrency_override` is then bounded jointly with it (R018 item 9): at most `memoryFitBatchDepth` at that context. `--apply` records that the written value was generated in the config's `max_context_override_provenance` key (SPEC-001 v1.9.23 FR-20b).
- `candidates[]` default length is at most 5. It is sorted by eligibility first, then by the unrounded ordering score descending (the §4 `raw_score` economics compared before the 6-decimal JSON rounding, so two rows with an identical JSON-visible `raw_score` but different true economics still order by the true value), then `measured_sustained_tps`, then `max(demand_weight, cold_start_floor)`, then `model` lexicographically for deterministic ties; the §4.1 RAM-class demotion is the only override of this order. It MAY contain one additional donor fallback candidate when `donor_fallback_explanation` is present and the fallback is outside the default 5 rows.
- Candidate `prompt_rate_usd_per_million_tokens` and `completion_rate_usd_per_million_tokens` are USD display rates from the rate-card row used for that candidate.
- Top-level `prompt_rate_usd_per_million_tokens` and `completion_rate_usd_per_million_tokens` MUST be finite, non-negative, and equal to the selected candidate's candidate-level rates. When `selected_explanation` is present, they MUST also equal `selected_explanation.rate_signal.prompt_rate_usd_per_million_tokens` and `selected_explanation.rate_signal.completion_rate_usd_per_million_tokens`.
- `raw_score` is rounded to 6 decimal places in JSON.
- Candidate `explanation` is optional for legacy v1 decoding but MUST be present in newly emitted output for every displayed candidate. A Malibu consumer that displays a non-null `recommended_model` as recommendation evidence MUST require the selected candidate explanation and top-level `selected_explanation` to be present and semantically equal. Its fields are display-safe, machine-readable evidence for the candidate's rank and eligibility. `summary` is a safe one-line rationale from the CLI-owned template set and MUST NOT contain local paths, provider identity material, hardware identity material, HMAC/key material, or guaranteed/daily/hourly/weekly income claims.
- Candidate `explanation.measured_tps`, `explanation.memory_fit.headroom_gb`, `explanation.memory_fit.total_gb`, and `explanation.earning_potential.score` MUST match the candidate's `tokens_per_second`, `memory_headroom_gb`, detected `hardware.memory_gb`, and `raw_score` respectively. Consumers MUST reject contradictory explanation/candidate evidence rather than trying to reconcile it.
- `explanation.warning_state` is one of `ready`, `advisory`, or `blocked`.
- `explanation.throughput_source` is one of `measured`, `catalog_estimate`, or `unavailable`; `catalog_estimate` MUST be used when installed-only disclosure uses signed catalog estimates instead of a local throughput benchmark.
- `explanation.memory_fit` reports signed candidate memory requirement, detected total memory, the local safety margin, and computed headroom in GB.
- `explanation.demand_signal` reports the signed demand rank inputs used for relative ranking. Missing demand uses `rank = null`, `recommendable = false`, and `weight = 0.0`; it must be described as unavailable, not as live demand.
- `explanation.rate_signal` reports the rate-card row used for relative ranking. Provider payout values are per-million-token rates and MUST NOT be described as accrued rewards.
- `explanation.earning_potential.kind` is exactly `relative_ranking_score`. `explanation.earning_potential.note` is exactly `Estimated earning potential only; actual rewards depend on buyer demand, uptime, accepted work, and settlement.`
- `explanation.local_health.warnings` contains only stable local probe warning slugs such as `thermal_throttle_detected`, `thermal_throttled`, `swap_observed_under_load`, and `buyer_ttft_ceiling_exceeded`.
- `explanation.confidence` uses the same values as candidate `confidence`; installed-only catalog estimate disclosure may use `catalog_estimate`.
- `explanation.lost_reason` is a lowercase machine slug explaining why the candidate is selected, lower-ranked, or blocked.
- `selected_explanation` is `null` when there is no selected candidate. When present, it MUST be byte-for-byte semantically equal to the selected candidate's `explanation`.
- `alternative_explanations[]` is optional for legacy readers but newly emitted output SHOULD include non-selected displayed candidates. Each alternative explanation MUST bind to exactly one non-selected candidate with the same `model`, `lost_reason`, `summary`, and `earning_potential.score`.
- `donor_fallback_explanation` is `null` unless a donor fallback candidate is selected for display; when present it has the same object shape and safety constraints as candidate `explanation` and MUST bind to exactly one displayed candidate with a semantically equal candidate `explanation`.
- `bench_gate_provenance` is copied from the signed candidate catalog row for the displayed candidate. Missing signed-catalog provenance is a catalog integrity failure, not a display fallback, except for the exact A4 transition-pinned July 10 live fetch where clients may derive the display-only #744 provenance classification while retaining the original signed bytes as the selected catalog hash.
- When `bench_gate_provenance.source == "omlx_seeded"`, JSON and human output MUST make the provisional status explicit. The rendered text MUST state that the gate is oMLX-seeded, not macprovider-verified, and not eligible for paid-default recommendation until verified provider autotune promotion replaces the seed per §12.
- `bench_gate_drift` is a sorted array containing `tps_below_gate` and/or `ttft_above_gate` when local measured benchmark results diverge from the advisory catalog target.
- `buyer_ttft_ceiling_exceeded` is `true` when the candidate failed the paid-path buyer TTFT ceiling.
- `confidence` is:
  - `high` when rate-card fetch, signed demand-rank fetch, signed candidate-catalog fetch, and current local benchmark all used live/current data.
  - `medium` when rate card, demand rank, or candidate catalog used a valid baked fallback, or the benchmark used a valid cache.
  - `low` when both market inputs used baked fallback, hardware tier is unknown, or any non-fatal diagnostic warning affects the recommended row.
- The human transcript MUST render the selected candidate's `confidence`, `bench_gate_provenance`, and `bench_gate_drift` fields. Empty drift is rendered as `none`.
- `why` is a single line under 140 characters, contains no newline, and must not promise realized buyer demand.
- `warm_set` (v0.22.44) appears only when `--warm-set <model>` is given, which requires `--recommend` and cannot be combined with `--prefetch`, `--freshness-check` or `--recover-hardware-admission`. It is added as the last member of the object; without the flag the document is byte for byte what it is without this revision. Its value is the SPEC-001 §6.16 fit plan (`decision`, `reason`, `members`, `primary_fit`, `limit_bytes`, `required_bytes`, keys sorted) for the named model beside `serve_config.model` at `serve_config.max_context_override` and `serve_config.max_concurrency_override`, or `null` when `serve_config` is `null`. The plan is arithmetic only: it loads, evicts and downloads nothing and never lowers the recommended model. Human output adds the plan as one line.
- `warnings[]` is an array of stable machine-readable strings, sorted lexicographically. v0.6 adds `candidate_catalog_integrity_failure`, `candidate_catalog_update_required`, `demand_rank_integrity_failure`, and `demand_rank_update_required`; v0.8 adds `buyer_ttft_ceiling_exceeded`; v0.8.1 restores `rate_card_default_tier_used` as the visible signal for default-row pricing fallback; v0.8.6 adds `rate_card_integrity_failure`, `rate_card_update_required`, and `rate_card_stale`; v0.10.0 adds `catalog_artifact_feed_fallback_used`, `catalog_artifact_feed_integrity_failure`, `catalog_artifact_feed_update_required`, and `catalog_artifact_feed_stale` (§3.7.6). Any integrity/update-required warning of the §3.2–§3.4 feeds blocks a paid recommendation; the `catalog_artifact_feed_*` codes never do (§3.7.6 rule 6). For artifact-derived capabilities, only `catalog_artifact_feed_integrity_failure` and `catalog_artifact_feed_update_required` fail closed; `catalog_artifact_feed_stale` is advisory only (§3.7.6 rule 4).

## 7. Per-token payout semantics

In v0.4, provider earnings are fully determined by real delivered tokens and the per-token rate from the rate card:

```text
real_earnings = sum(tokens_served × rate_per_token_from_rate_card)
```

The install transcript shows a per-token rate at recommendation time and instructs the operator that the provider will earn `sum(tokens × rate)` deterministically.

### 7.1 Happy path (recommended model)

For `malibu-cli autotune --recommend`, use this text verbatim,
replacing braces with computed values:

```text
Detected {machine_or_chip}, {memory_gb} GB unified memory, Tier {bandwidth_tier}.
Benchmarked {benchmarked_count} local benchmark results against rate card {rate_card_version} and demand rank {demand_rank_version}.

Recommended: {recommended_model}
Rate: ${prompt_rate_usd_per_million_tokens} per million prompt tokens
      ${completion_rate_usd_per_million_tokens} per million completion tokens
Confidence: {confidence}
Bench gate provenance: {bench_gate_provenance}
Bench gate drift: {bench_gate_drift}
Real earnings scale with buyer demand and your uptime.

To apply this recommendation, rerun with --apply. Then start the provider with:
              malibu-cli serve
```

Happy path applies only when at least one recommendable model is eligible and clears all §5 gates.
After the CLI applies the recommendation, it replaces the final two lines above with:

```text
Configuration applied. Start the provider with:
              malibu-cli serve
```

The public `install.sh` wrapper may ask a separate service-start
confirmation after `--apply` succeeds, but that wrapper prompt is not part
of the `autotune --recommend` transcript and MUST NOT reuse the deleted
minimum-hourly-gate donor copy.

### 7.2 Donor-tier path

Use this text as the donor transcript, replacing braces with computed values.
When at least one candidate was disqualified for `swap_detected == true`, the CLI
MUST insert the optional swap diagnostic line shown below (including its trailing
blank line). When no swap disqualification applied, omit that line entirely so the
blank line after the "No catalog model..." sentence remains a single blank line.

```text
Detected {machine_or_chip}, {memory_gb} GB unified memory, Tier {bandwidth_tier}.
No catalog model currently fits this Mac for network serving.
{optional_swap_diagnostic}
Best compatible option: {best_compatible_model}
Recommendation: donor mode only

You can keep this Mac configured for donor-mode testing, but it is not expected to earn meaningful revenue on the current rate card.
Enable donor mode? [y/N]
```

`{optional_swap_diagnostic}` is either empty or exactly:

```text
At least one candidate was disqualified because swap was detected under probe load.

```

Donor-tier path applies when no row passes all §5 gates and only a donor-compatible non-default row remains available for explicit local donor-mode testing.

When the `{best_compatible_model}` shown in the donor transcript is an
`omlx_seeded` row, the transcript MUST additionally carry the provisional label
`oMLX-seeded; not macprovider-verified` for that row, so the operator sees that
the best compatible option is seeded from unattested community data and has not
been verified by macprovider.

## 8. Donor-mode UX

v0.1 locks an explicit local donor-mode override:

- CLI flag: `--donor-mode` as a boolean flag on the configuration/apply path.
- YAML config: `donor_mode: true` as a boolean.
- Install prompt default: No (`[y/N]`).

When `donor_mode == true`:

- The CLI may skip only the recommendability and demand-rank `recommendable == true` default-selection gate.
- The CLI MUST NOT bypass signed candidate-catalog presence, immutable model revision, canonical artifact-set digest check, `runtime_status != "blocked"`, model ID allowlist, RAM headroom, no-thermal, or runtime-support gates. Swap remains advisory for donor-mode commit (paid path hard-blocks swap per §5 / AC-12).
- A donor-mode row must have signed candidate metadata with `runtime_status` equal to `candidate`, `listed`, or `recommendable`; `blocked` rows remain forbidden.
- SPEC-023 does not add coordinator/gateway donor-routing or settlement behavior. Applying donor mode may write local config and status only; it MUST NOT auto-start or auto-register a network-connected paid provider for a non-recommendable donor row. Network-connected donor serving requires a separate donor-routing/settlement spec or build prerequisite.
- The CLI must print an explicit warning before commit:

```text
DONOR MODE: {selected_model} does not meet rate-card or hardware requirements on this Mac.
```

- `malibu-cli status` must show a `DONOR MODE` badge alongside the configured model while `donor_mode: true`.

## 9. Re-tune cadence + UX

**SPEC-023-R022 — Exclusive model residency during recommendation probes.**
A benchmarking `autotune --recommend` invocation MUST detect and stop a live
local provider before Stage 1 loads any candidate model, without requiring the
classic `--drain` flag. It MUST fail before probing when the live provider
cannot be stopped or its port remains occupied. At command exit it MUST restore
a launchd-managed provider, MUST arm an out-of-process launchd restore guard
before bootout, and MUST fail the command if in-process restoration fails. It
MAY restart a foreground serve only when
`--apply` was not requested, so applying a new recommendation cannot reload the
old foreground model. `--recommend --check-only`, `--prefetch`, and
`--freshness-check` MUST NOT stop or restart a provider.

**SPEC-023-R027 — Model-aware probe readiness and explicit candidate filters.**
Paid-yield recommendation probes (Stage 1, Stage 2, context calibration and
concurrency calibration) MUST allow a candidate that is still loading a
readiness budget of `max(120, min(1800, 10 × footprint_gib))` seconds.
`footprint_gib` is the verified artifact byte footprint divided by `2^30`;
when that footprint is unavailable, the signed candidate row's `min_ram_gb`
MUST supply the footprint estimate. Unknown or invalid size estimates MUST
retain the 120-second budget. Every wait MUST also be bounded by the
remaining overall `--max-duration` probe deadline where one is provided; a
shorter remaining deadline takes precedence over the readiness floor. The
longer budget MUST NOT delay detection of a crashed or exited provider:
readiness polling MUST retain its existing cadence, check child-process
liveness before and after each HTTP check, and fail immediately on an observed
exit. Small models
whose computed budget is at most 120 seconds retain the existing timeout.
A longer readiness budget changes neither memory-fit eligibility nor the
probe's inference, safety or response-validation gates.

`--candidate-models` MUST match each supplied entry against either the signed
candidate row's catalog key or its Hugging Face `model_id`, and MUST select
only those signed rows. Before downloading or probing, the command MUST
reject any entries that match no signed row with an explicit error naming
all unmatched entries, including when other supplied entries do match. A
matched row remains subject to every existing eligibility and trust gate;
this filter MUST NOT introduce unsigned candidates or bypass signed-row
validation.

`autotune --recommend` re-runs or prompts the operator in exactly these v0.4 cases:

1. Manual invocation: `malibu-cli autotune --recommend`.
2. `malibu-cli update` or installer rerun after install, when the live rate-card version, live demand-rank version, signed candidate-catalog version/hash, binary version, stable hardware identity hash, or benchmark age differs from stored recommendation state. That re-tune is the `SPEC-023-R029` upgrade (§9.4) over every signed row that fits this Mac. It MUST NOT be limited to re-confirming the incumbent model.
3. Installer rerun when no stored recommendation exists.

v0.4 explicitly does not re-run automatically on coordinator SIGHUP or rate-card hot reload. Coordinator broadcast of recommendation changes is deferred to v0.2 follow-up.

The CLI stores the last recommendation result at:

```text
~/.config/macprovider/last-recommendation.json
```

Stored state MUST include at least:

```json
{
  "generated_at": "<RFC3339>",
  "rate_card_version": "<string>",
  "demand_rank_version": "<string>",
  "candidate_catalog_version": "<string>",
  "candidate_catalog_sha256": "<hex>",
  "benchmark_id": "<string-or-null>",
  "benchmark_generated_at": "<RFC3339-or-null>",
  "binary_version": "<string>",
  "hardware_identity_hash": "<hex>",
  "recommended_model": "<model_key-or-null>",
  "recommended_bench_gate_provenance_source": "<string-or-null>",
  "recommended_gate_seed_identity": "<string-or-null>"
}
```

`hardware_identity_hash` is an HMAC-SHA256-derived local identity hash. It MUST NOT be a raw serial number, MAC address, device UUID, or unhashed hardware fingerprint.

`recommended_bench_gate_provenance_source` is the selected row's `bench_gate.provenance.source`; `recommended_gate_seed_identity` records the selected row's seed identity (at minimum `gate_seed.omlx_snapshot_id` and `gate_seed.seeded_at`) when the selected row is `omlx_seeded`, and is `null` otherwise. These fields let `malibu-cli status` render provisional oMLX provenance (AC-OMLX-6) without re-fetching the catalog. When `recommended_bench_gate_provenance_source == "omlx_seeded"`, `malibu-cli status` MUST render the exact label `oMLX-seeded; not macprovider-verified` alongside the configured model.

Stored hash/version derivation:

- `candidate_catalog_sha256` is the lowercase hex SHA-256 over the exact selected catalog JSON bytes after fetched/baked selection and before parsing normalization.
- `rate_card_version` is the `/v1/rate-card.version` recommendation-projection hash from §3.3. It MUST NOT reuse broader coordinator config or billing snapshot hashes that include unrelated ledger, quarantine, request-log, operator, or settlement state.
- `demand_rank_version` is the selected demand-rank JSON `version`; v0.4 does not require an additional stored demand-rank hash.

`malibu-cli status` MUST emit a stale-recommendation warning when the live rate-card version, demand-rank version, candidate-catalog version/hash, binary version, stable hardware identity hash, or benchmark freshness differs from this stored state:

```text
Recommendation stale: recommendation inputs changed since {generated_at}.
Run: malibu-cli autotune --recommend
```

### 9.1 Guarded interactive-context calibration

**SPEC-023-R003:** When `autotune --recommend --calibrate-context` is explicitly requested, the CLI MUST calibrate only the selected, already-verified signed model artifact. It MUST keep the `SPEC-023-R018` default context (§9.3) as a hard upper bound, use 4,000 tokens as the minimum, search in 1,000-token cells, and select the largest cell whose uncached-prefill p95 TTFT is no greater than 8,000 ms. Each measured request MUST use a one-token completion and fill the candidate context to its advertised boundary minus an explicit 256-token reserve for chat-template/token-estimation overhead. Search MAY use one sample per cell, but the final selected cell MUST pass three distinct uncached prompts. Prompt identity MUST differ between measured samples; the model/JIT MAY be warmed with a separate short prompt, but the measured long prompt MUST NOT be prewarmed. Sustained memory-pressure or thermal-throttle vetoes, malformed results, timeouts, interruption, a failing minimum, or a failing final validation MUST fail closed before recommendation state or config mutation. JSON and stored recommendation state MUST carry the calibration policy, prompt reserve, completion-token count, measurements, safe upper bound, and selected context. Without `--calibrate-context`, output shape MUST remain unchanged and the emitted context is the `SPEC-023-R018` default.

Automatic installer use of this requirement is not authorized by v0.9.5. It remains pending a signed `JOURNEY-PROVIDER-PREBETA-ADMISSION` result covering the selected hardware/model/context and an owner decision under issue #1201.

### 9.2 Guarded concurrency calibration

The served provider's concurrent request capacity — `max_concurrency_override`, which sizes the serve `--max-batch` semaphore and is advertised 1:1 to the coordinator as `slots_total` — is emitted by `autotune --recommend` from a fixed chip/RAM tier constant (`AutotuneRecommendHardware.recommendedMaxBatch`). That constant is not measured: it returns the same value for every box of a chip class regardless of installed memory, the selected model's weight and KV footprint, or the box's real GPU-compute and tail-latency ceiling. Memory is rarely the binding constraint at realistic contexts; the binding constraint is aggregate decode throughput under concurrency subject to acceptable tail latency, which can only be measured on the specific box. §9.2 makes that value measurable while keeping the tier constant as the default (when calibration is not run, bounded by `SPEC-023-R018` item 9) and the conservative fallback (when the memory-fit bound cannot be computed).

**SPEC-023-R009:** When `autotune --recommend --calibrate-concurrency` is explicitly requested, the CLI MUST calibrate only the selected, already-verified signed model artifact, after selection, before recommendation-state or config mutation. It MUST:

1. **Bound the search.** Compute a `memory_fit_cap` = the largest batch depth whose target-model weights plus per-slot KV cache at the recommendation's emitted production context (and emitted `kv_bits`) fit within the same memory-safety envelope §5/§9 already use, then clamp the search to the closed integer range `[1, min(memory_fit_cap, max_concurrency_override_limit)]`, where `max_concurrency_override_limit` is the served hard cap (32 since v0.22.16; 8 before). The calibrated value MUST NEVER exceed this range, so it can neither exceed the served hard cap nor advertise slots the box cannot host. When the verified model config or KV geometry cannot be read (so `memory_fit_cap` cannot be computed), the CLI MUST fall back to the CONSERVATIVE chip/RAM tier constant (`recommendedMaxBatch`), NOT the hard cap: a box whose memory fit cannot be proven MUST NOT be swept above the capacity it already advertises today, because over-advertisement risks a buyer-facing TTFT breach and thermal/swap pressure under real full-context traffic.
2. **Measure aggregate throughput under genuine concurrency.** For each swept batch depth `B` (starting at `B = 1` and increasing one depth at a time through `B = 8`, then over the ladder 12, 16, 24, 32 within the bound, plus the bound itself when it falls between rungs), the CLI MUST start a local, non-joining serve of the selected artifact at `--max-batch B` and the production calibration context, in the serve mode production will use, then hold `B` genuinely concurrent closed-loop workers against it: each worker issues a fresh request as soon as its previous one ends, worker arrivals are staggered (250 ms apart), and measurement covers a fixed window (90 s) after a warmup (30 s). Workers stop issuing at the window end. The CLI MUST record the **aggregate** decode tokens/sec as the generated tokens streamed inside the window divided by the window length, the per-stream p95 TTFT over requests that started inside the window (over every request when none did), where a request's TTFT is request start to its first streamed delta (a request with no streamed delta counts its whole duration; a decode start inferred from provider usage timing MUST NOT be used for TTFT, only to prorate a suppressed stream's tokens for throughput), and, as informational evidence only, the median per-stream decode rate over requests decoding inside the window. Single-stream serialized replicates MUST NOT be used to characterize a depth `B > 1`, because they cannot observe concurrency's aggregate effect. Each probe request MUST use a fixed synthetic agent-chat shape, not a context-filling prompt: `min(P, calibration context − prompt reserve − completion tokens)` uncached prompt tokens and a `C`-token completion, where `P` defaults to 1792 and `C` to 1024. No buyer-traffic data exists yet to choose the shape from; an operator MAY calibrate for a known workload with `--calibrate-concurrency-prompt-tokens P` and `--calibrate-concurrency-completion-tokens C` (each ≥ 1, each requiring `--calibrate-concurrency`). A calibration context that leaves no prompt room after the reserve and `C` fails closed. Prompt identity MUST differ between all requests. The memory-fit bound (step 1) stays computed at the full production context.
3. **Gate each depth.** A depth `B` is feasible only when every request in its run returns success, no stop-token leak occurs, the window yields measurable throughput, and its per-stream p95 TTFT is no greater than the buyer-facing TTFT ceiling. Memory fit (step 1) and this ceiling are the only bounds; no other latency or per-stream rate gate applies. A TTFT increase relative to `B = 1` MUST NOT reject a depth: under continuous batching any queued prefill raises TTFT, so a relative gate blocks every depth above 1–2 regardless of throughput. The buyer-facing TTFT ceiling is `min(--buyer-ttft-ceiling-ms, 8000)` ms when the operator sets `--buyer-ttft-ceiling-ms` (§5) and 8000 ms otherwise: an operator's stricter buyer SLO MUST tighten — never loosen — the calibration gate, so calibration cannot select a concurrency depth that breaches the ceiling paid selection already enforces. `B = 1` MUST be measured first and MUST pass, or the calibration fails closed.
4. **Select the empirical optimum.** The CLI MUST measure every ladder depth up to the bound, stopping only when a depth exceeds the TTFT ceiling (deeper depths are then not measured) or errors (step 6). A depth that fails to raise aggregate throughput MUST NOT stop the sweep. Among feasible depths, the CLI MUST select the depth with the highest aggregate tokens/sec, tie-broken toward the LOWER depth: it selects the lowest feasible depth whose aggregate is within the bounded aggregate-gain fraction (`min_aggregate_gain_fraction`, 0.15) of the highest feasible aggregate (memory-risk posture, matching SPEC-029 FR-5), so a few percent more aggregate does not add slots for noise.
5. **Respect the draft-model exclusion.** When a draft model is configured, SPEC-028 FR-4 pins `effective_max_batch = 1`; the CLI MUST NOT sweep, MUST emit `recommended_max_batch = 1` with `draft_pinned = true`, and MUST record the pin rather than a measured optimum.
6. **Fail closed.** Sustained memory-pressure or thermal-throttle vetoes (the same § v0.9.0 probe-safety assessment used elsewhere), malformed or non-finite metrics, timeouts, interruption, a failing `B = 1` baseline, or a serve/process failure MUST fail closed before recommendation state or config mutation, leaving the tier-constant recommendation unchanged.
7. **Persist the evidence.** JSON and stored recommendation state MUST carry the calibration policy (the memory-fit cap, hard cap, TTFT ceiling, minimum aggregate-gain fraction, calibration context, probe prompt tokens, prompt reserve, completion-token count), the tier-constant value it was compared against, the per-depth measurements (aggregate tokens/sec, per-stream p95 TTFT, informational median per-stream decode rate, pass/fail and reason), and the selected `recommended_max_batch`. When `--apply` is combined with `--calibrate-concurrency`, the applied served depth MUST be the calibrated `recommended_max_batch`; otherwise the emitted `serve_config` value is unchanged. A served depth above 8 MUST be written as `max_concurrency_override: 8` plus `max_concurrency_depth_override: <depth>` (v0.22.18), because pre-#1906 CLIs reject `max_concurrency_override` above 8 at startup and ignore unknown keys; an apply at 8 or below MUST remove `max_concurrency_depth_override`. The v2 record MUST also carry `ttft_regression_factor` fixed at 1.5 after `ttft_ceiling_ms` so a pre-v2 decoder can still load stored state; it gates nothing. Served slots above the coordinator's `pool.max_concurrency_ceiling` (default 32, SPEC-002 v1.6.45, the CLI's own row ceiling) are clamped there.

**Automatic application (v0.22.50).** The applied `max_concurrency_override` is a recommendation, not an owner setting. Ownership is the config key `max_concurrency_source` (`owner` | `autotune`); a config without it is autotune-derived, and a value from `MACPROVIDER_MAX_CONCURRENCY_OVERRIDE` or `--max-batch` is an owner value. An apply MUST remove `max_concurrency_source`, and an unknown value MUST fail config load. An owner value is served as written (bounded by the physical memory cap and signed policy ceiling). For an autotune-derived value, `serve` MUST serve 1 with a draft model configured (SPEC-028 FR-4), the CB emergency off set, or a rollout-off revocation whose model SHA-256, Metal library SHA-256, and kernel identifier all match the running build (a missing digest does not withhold); otherwise it MUST size the scheduler at the item 9 planned row count for this Mac — `max(full-context fit, or when geometry is unknown `clamp(usable_kv_bytes / 512 MiB, 1, 8)` rows (at most 3 on 8 GB) if `ram_gb > min_ram_gb + safety_margin_gb`, else the tier constant, paged fit)` (v0.22.59) — capped at a positive signed `max_served_slots`, and at `max_concurrency_override_limit` (32). The paged fit MAY only raise the count and MUST NOT lower any tier below its full-context fit. A 1-row result keeps the served context, except an Inkling continuous-batching row whose honest full-history cost exceeds the KV budget, which is served at the largest context where two paged-reservation rows fit (or one honest row when two do not, or when withheld, draft-pinned, emergency-off, or capped at 1). It serves the slot count the SPEC-038 FR-CB10 on-device self-check grants (1 until it decides, unless a signed positive policy entry gives a provisional grant at the configured count). The self-check result applies live and is stored per model, Metal library, kernel, hardware class and macOS build.

Without `--calibrate-concurrency`, output shape MUST remain unchanged: the §6 `concurrency_calibration` field is absent. When the tier constant is above 1, that constant emits and is lowered only by the full-context term of `SPEC-023-R018` item 9. When the tier constant is 1 without a draft model, `autotune --recommend` uses the item 9 paged-plan context whenever no context calibration override is set — across plain recommend, `--calibrate-concurrency`, and the `--calibrate-context` upper bound — and, when no concurrency calibration override is set, emits the item 9 paged-plan slot count as well. That command does not load the continuous-batching policy, so the emitted count is not capped by `max_served_slots`; `serve` applies that cap (automatic application above). Unknown geometry keeps the tier constant and context. A concurrency calibration override and a draft pin are not raised by the paged fit (v0.22.50). `--calibrate-concurrency` MAY be combined with `--calibrate-context`; when both run, context calibration completes first and its selected context is the calibration context the concurrency sweep measures against.

Automatic installer use of this requirement is not authorized by v0.13.0. It remains pending signed physical-hardware evidence (including a `JOURNEY-PROVIDER-PREBETA-ADMISSION`-class result on a representative multi-slot box, such as the live 256 GB M3 Ultra) and an owner decision under issue #1589. The pre-existing default path — the tier constant — is unchanged and remains the fleet default until that evidence and decision land.

### 9.3 Default serve context (v0.15.2)

**SPEC-023-R018 — Default serve context.** Without `--calibrate-context`,
`serve_config.max_context_override` MUST be `min(RAM-tier default, declared
model maximum, memory-safe context, draft cap)`, where:

1. The RAM-tier default is the context `serve` uses with no override for this
   Mac's memory.
2. The declared model maximum is read from the verified artifact `config.json`
   (top-level or `text_config` context fields), else a CLI-known bound for the
   model id.
3. The memory-safe context is `4000 + floor(usable_kv_bytes /
   kv_bytes_per_token)`, capped at 1,000,000, where `usable_kv_bytes` is three
   quarters of the RAM left after the verified artifact byte footprint and the
   §5 safety margin, and `kv_bytes_per_token = layers × kv_heads × head_dim ×
   2 × 2`. The verified artifact byte footprint is the byte total of the
   verified snapshot manifest / canonical artifact inspection; when that byte
   footprint is unavailable or unusable, the conservative fallback footprint is
   `catalog min_ram_gb` GiB. Catalog `min_ram_gb` remains the §5
   `hardware_fits` eligibility gate and is not the residency source once the
   verified artifact footprint is known. The memory-safe context is computed
   only from `config.json` bytes whose SHA-256 matches the verified artifact.
4. A declared `head_dim` MUST be used as declared; only a `head_dim` derived as
   `hidden_size / num_attention_heads` must divide exactly.
5. When the config declares `layer_types` for every layer, `layers` counts only
   the `full_attention` entries. A complete stack with no `full_attention`
   entry has `kv_bytes_per_token = 0`: the memory-safe term binds nothing and
   drops out of the minimum, like an unknown bound. An `inkling2_loop` config
   that builds `PagedKVInkling2Layout` does not use `num_hidden_layers` as
   `layers`. On the continuous-batching path `PagedKVCache` keeps full history
   for every attention visit — both global paged-attention visits and
   sliding-window visits (48 visits for Inkling 2 Mini) — so growth is
   `visits × kv_heads × head_dim × 2 × 2` bytes per token and fixed sliding
   window bytes are 0. Convolution tails are not priced. The serial
   `RotatingKVCache` keeps the fixed-window price (global visits growing and
   each sliding visit fixed at `sliding_window_size × kv_heads × head_dim × 2
   × 2`) via `inklingSerialRotatingKVPricing` and MUST NOT be used to size a
   continuous-batching row. Head geometry that cannot be read makes the whole
   memory term unknown; the planner MUST NOT count every declared layer as
   full attention, raise the row count, or clamp the context.
6. An unknown bound (no declared maximum, unverified or duplicated config bytes,
   unreadable or overflowing geometry) drops out of the minimum. The
   4,000-token floor is emitted only when the memory-safe term itself is 4,000;
   it MUST NOT stand in for an unknown model or memory bound.
7. `--apply` records the written value's provenance in the same config write,
   as the `max_context_override_provenance` key of `config.yaml` (SPEC-001
   v1.9.23 FR-20b, `recommendation_apply`); `serve_config` never carries it.
   A warm model switch recomputes a generated value with this same function
   (SPEC-001 FR-20b).
8. The draft cap is the SPEC-028 draft-enabled context cap for this Mac's
   memory tier (8,192 / 20,000 / 50,000 / 120,000 tokens), and applies only
   when the config names a `draft_model`; with none it drops out. With one,
   `serve_config.max_concurrency_override` is 1. Serve's spec-decode preflight
   exits `draft_model_capacity_shortfall` on a larger explicit override or more
   than one slot, so every writer of the value (this apply, the
   `models adopt-recommendation` context check, SPEC-001 FR-20b
   `provider context set` and the warm-switch recompute) applies the same term.
9. The context and slot count are bounded jointly. The context above is sized
   for ONE full-context KV cache. For `autotune --recommend`, a tier constant
   above 1, a concurrency calibration override, and a draft pin (1 slot) MUST
   be `max(1, min(slots, memory_fit_cap))`, where `memory_fit_cap` is the R009
   `memoryFitBatchDepth` at the emitted context: `floor(usable_kv_bytes /
   (kv_bytes_per_token × context + fixed recurrent bytes))`, the same
   `usable_kv_bytes` as item 3, from the same verified `config.json`. That
   path never lowers the context to make room for slots. When the tier
   constant is 1 and no draft model is configured, the uncalibrated serve
   context (used by plain recommend, `--calibrate-concurrency`, the
   `--calibrate-context` upper bound, and `models adopt-recommendation`) is
   the paged-plan context: it stays at the item 1–8 value unless the tier-1
   paged plan (`slots = max(full-context fit, or the v0.22.59 unknown-geometry
   rows, paged fit)`, capped at `max_concurrency_override_limit` with no policy cap,
   where `paged fit` is the largest `N` in `1...max_concurrency_override_limit`
   such that one row at the emitted context plus `N − 1` rows at 4,000 tokens,
   each plus fixed recurrent bytes, fit `usable_kv_bytes`) is at least 2 and
   the paged reservation does not fit (lowered, never below 4,000; dropping
   below 2 restores the incoming context), or the model is an Inkling
   continuous-batching layout whose single-row full-history cost exceeds
   `usable_kv_bytes`, in which case it emits the largest context in
   `[4000, context]` where two paged-reservation rows fit, or the largest
   context where one honest row fits when two do not. When no concurrency
   calibration override is set, tier-1 `autotune --recommend` (without draft)
   also emits that paged-plan slot count (raising Inkling to 2 when two
   paged-reservation rows fit); a concurrency calibration override keeps its
   calibrated slot count (bounded by `memory_fit_cap`) while retaining the
   same paged-plan context when uncalibrated. On `serve` (any tier, autotune-derived), the planned
   row count is `max(full-context fit, or when geometry is unknown 8 rows (3 on
   8 GB) if `ram_gb > min_ram_gb + safety_margin_gb`, else the tier constant,
   paged fit)` (v0.22.59), capped at a positive signed
   `max_served_slots`, and at 32 (and forced to 1 when withheld by a
   running-build revocation, draft-pinned, or emergency-off); a 1-row result
   keeps the incoming context except the Inkling honest-row clamp (and 2-row
   raise when not withheld, draft-pinned, emergency-off, or policy-capped at
   1). Unknown geometry keeps the tier constant and incoming context. Every
   path that writes or validates a generated pair uses this same contract:
   - `models adopt-recommendation` refuses, before the runtime prepares
     anything or a byte is written, a signed recommendation whose
     `max_concurrency_override` exceeds the slot cap at its signed context or
     whose uncalibrated `max_context_override` does not match the expected
     context (items 1–8 for tier > 1 or draft; the tier-1 paged plan context
     otherwise). The slot cap is the paged fit when the tier constant is 1,
     and `memory_fit_cap` otherwise (the tier constant when the fit is
     unknown). It never rewrites a signed value. Every signed identity,
     context, slot, and draft check runs on the verified artifact where it
     already is (a valid durable copy, else the Hugging Face snapshot); only
     an adoption that passes them copies a Hugging Face snapshot into the
     durable store.
   - `autotune --recommend --check-only --installed-only` reads the same
     identity without adoption and MUST NOT create or replace anything in the
     durable store (background checks never populate shared caches).
   - A warm-switch recompute (SPEC-001 FR-20b) of a generated context for an
     autotune-derived slot count uses that target's own planned row count
     (1 with a draft model, running-build revocation, or policy ceiling of 1),
     applies the target's signed ceiling and M1/M2 cap, and applies the same
     paged context rule (including the Inkling adjustment when allowed). An
     owner-pinned slot count keeps the pin (bounded by the target model's
     signed ceiling and physical memory cap) and the full-context bound: the
     context is the largest one at which that many full contexts fit, never
     below 4,000.
   - `serve` start (SPEC-001 FR-20b) applies the paged context rule to a
     `recommendation_apply` value for an autotune-derived slot count (which
     may raise an Inkling 1-row plan to 2 rows at a shorter context), and the
     full-context bound to an owner pin, when that count does not fit at the
     recorded value. A switch back to that model serves the bound pair. An
     operator-owned context value is never lowered.
   - Floor exception (owner pin / full-context bound on warm switch and `serve`
     start). When an owner-pinned slot count does not fit even at
     `min(context, 4000)`, the context MUST NOT be served as if it fit: it
     stays at `min(context, 4000)` and the served slot count is lowered to
     `max(1, memory_fit_cap)` at that context. `serve` writes a stderr warning
     naming both values and runs with the lowered count; `status --advanced`
     warns that slots were lowered while `config.yaml` keeps the configured
     count. A warm switch carries the lowered count for that target through
     the same knob path an adoption uses, and a switch back to the configured
     model restores the count serve started with. On the autotune paged path,
     a multi-row reservation that falls below 2 rows at `min(context, 4000)`
     drops to 1 row at the incoming context (or the honest Inkling context)
     rather than keeping a shortened floor context. No over-envelope pair is
     ever served on either path.
   - The classic measured sweep (`autotune --apply` without `--recommend`)
     emits a measured (context, slots) cell, not this generated pair, so its
     config write carries no provenance record (and removes an earlier one):
     the pair is operator-owned, kept across switches and restarts, and
     `provider context explain` and `status --advanced` warn when it does not
     fit memory.
   - `provider context set`/`explain` (SPEC-001 FR-20b) check the same
     three-quarters envelope for operator-chosen values, with the artifact's
     measured weight bytes in place of the catalog `min_ram_gb`. Where a
     signed row's `min_ram_gb` is at least its weights, a generated pair of
     more than one slot also passes that check; a single slot at the
     memory-safe context can exceed the three-quarters share by the KV of the
     4,000-token floor (item 3) while still fitting physical memory.

### 9.4 Stale-recommendation model upgrade (v0.22.43)

**SPEC-023-R029 — Stale-recommendation model upgrade.**
When the stored recommendation is stale or missing under §9, an existing
provider whose config carries a signed catalog identity MUST re-tune over
the whole signed catalog for its Mac and MUST switch to a strictly better
admitted model when one exists. `autotune --recommend --upgrade` is the
single entry point. The installer re-tune and `malibu-cli update` MUST both
use it.

1. **Candidates.** The run plans the incumbent row plus every signed row
   that passes the pre-benchmark §5 gates on this Mac: demand
   `recommendable`, `runtime_status == "recommendable"`, a rate-card row, a
   pinned revision and SHA-256, `min_ram_gb <= memory_gb - 4`, and the
   minimum bandwidth tier. A `model_id` shared by more than one signed row
   is not planned unless it is the incumbent, because prefetch requires an
   exact row match. The run MUST NOT restrict candidates to the incumbent,
   and it ignores `MACPROVIDER_CANDIDATE_MODELS` / `MACPROVIDER_MAX_MODEL_SIZE`.
   A non-incumbent row whose cached probe on this Mac (same catalog row,
   binary and hardware identity, within the §9 benchmark age) already fails
   the step 5 bench gate is not planned, because it can never be switched to;
   neither is a non-incumbent row whose rate-card match is the `default`
   tier (v0.22.51).
2. **Prefetch.** Every planned row is downloaded and hash-verified against
   its signed row while the incumbent keeps serving. Rows are fetched in
   order: the incumbent first, then the rest by estimated §4 ordering score
   (the row's cached probe TPS on this Mac, else its signed
   `bench_gate.measured_sustained_tps` when present (v0.22.55), else its
   catalog `min_sustained_tps` — for unmeasured `never_benched` /
   `runtime_validated_only` rows without `measured_sustained_tps`, sparse MoE
   rows are credited `2.5×` and large dense rows with `min_ram_gb >= 16` are
   discounted `0.25×` capped at `4.0` tok/s so uncalibrated dense floors do not
   exhaust the run download cap ahead of fast fitting MoEs, #2762), so the
   likely winners are fetched first. Every
   download MUST leave the advertised artifact size plus the upgrade's
   free-space floor, `max(memory_gb, 16)` GiB, available on its volumes, or
   it is refused before any byte is written. The floor is one memory's worth
   (half the run cap), so after any run the disk still holds room for one
   more model of the largest size the Mac serves. The first row refused for
   free space stops the run's downloads: rows already fetched are kept, and
   a later row is verified only when it is already on disk. A row whose
   Hugging Face metadata names a `model_type` the probe's path loader cannot
   build (the LLM type registry, or the VLM registry for
   `prism_hadamard_qwen35` and for the native-vision profile's row) is
   dropped before any byte is written; a row
   without that metadata is downloaded as before. One run MUST NOT download more than twice the Mac's
   memory in total (`2 × memory_gb` GiB, summed over advertised snapshot
   sizes and charged before a snapshot's first byte). Every planned
   challenger fits in memory, so the cap always admits the best-ordered
   challenger; a row the cap refuses is dropped like any failed prefetch,
   and artifacts already on disk are not charged. A row whose prefetch fails is dropped with a
   diagnostic, and a snapshot directory the run created for it is removed.
   The receipt records `downloaded_by_run: true` for each row this run
   downloaded: no copy of it existed before the run (durable store, Hugging
   Face snapshot or prefetch staging), and it now sits at its durable
   content-addressed path. The incumbent's
   artifact MUST verify; otherwise the run fails before the provider is
   stopped.
3. **Drain.** Every `--upgrade` run (with or without a receipt, prefetch or
   apply) holds an exclusive lock on `~/.config/macprovider/model-upgrade.lock`
   for the whole process. An attended run waits for it; an unattended run
   exits 75 before any download when another run holds it. When a provider is running, the run waits until it
   reports zero `requests_in_flight` and zero `requests_queued`, for at most
   600 seconds (the upper bound of `swap_drain_timeout_seconds`). A status
   read that fails is not idle. A provider never confirmed idle is not
   stopped; the run exits 75 and retries later. Right before the stop the
   run re-reads the persisted operator pause (the lifecycle state record;
   a record that exists but cannot be read counts as paused)
   and takes the SPEC-020 `maintenance` lifecycle lease, as an autoupdate
   does; a paused provider or a lease held by another operation is not
   stopped, and the run exits 75. The lease is renewed while held; a failed
   renewal marks it lost, and a run whose lease was lost writes no config
   (exit 75, the incumbent is restored). The lease is
   released right before the restart (the restarted provider takes its own
   startup lease) and on every exit. `SPEC-023-R022` residency then stops the provider
   through its normal SIGTERM drain and restores it on every exit: success,
   failure and interrupt. A foreground provider is restarted too, on the
   config this run leaves. The installer keeps its own cutover stop.
4. **Benchmark.** Probes use only the prefetched, verified artifacts, so
   nothing is downloaded while the incumbent is stopped. Each row runs the
   same Stage-1 admission as any recommendation: swap and thermal vetoes,
   the buyer-TTFT ceiling and the cached-evidence binding. A challenger
   whose probe fails (a load failure, an infeasible or invalid measurement,
   an unusable artifact) is dropped with a diagnostic, its download is
   removed at once under the step 6 rules, and the run probes the rest. A
   failed incumbent probe fails the run. A dropped row has no benchmark, so
   it is never eligible and the decision cannot switch to it. Outside an
   upgrade the same applies to a receipt-bound run, where only the single
   row of a single-row receipt is required. Each probe child is configured
   with its row's signed `model_id` as `model_catalog_model_id` (and no
   `model_catalog_key`), beside the verified artifact path and SHA-256, so
   it selects the loader serving selects for that row: the native-vision
   profile for Qwen2-VL, whose per-file pins stay the gate. A probe
   request's TTFT is request start to its first streamed delta, either
   `delta.content` or `delta.reasoning_content`, as in the R009
   calibration; a request with neither counts its whole duration. A
   feasible probe that misses the step 5 bench gate is probed once more
   with a fresh provider before it is recorded or cached; the re-measure
   replaces it only when it is itself feasible (v0.22.51).
5. **Decision.** The catalog bench gate is hard for the automatic switch for
   measured/policy rows: a row whose measured sustained TPS is below its
   `bench_gate.min_sustained_tps` (or not finite/positive), or whose 4k TTFT
   exceeds `bench_gate.max_4k_ttft_ms` (or is negative), MUST NOT be switched
   to. For unmeasured advisory rows (`bench_gate.provenance.source` in
   `never_benched` or `runtime_validated_only`, #2762), both the automatic
   switch gate (`clearsHardBenchGate`) and the step 4 re-probe check
   (`missesBenchGate`) evaluate against a hard runtime SLA floor instead of
   uncalibrated advisory defaults: zero swap and zero sustained thermal
   throttle, finite sustained TPS `>= 2.0`, and `0 <= ttft_ms <= 60_000`. The
   gate stays advisory for a manual `--recommend`, which still selects and
   reports such a row. Let I be the
   incumbent. The challengers are the eligible rows the engine orders ahead
   of I (every eligible row when I is not eligible), in engine order; rows
   failing the hard gate are skipped, and so is a challenger whose rate-card
   match is the `default` tier, whose score rests on a placeholder price
   (keep reason `challenger_priced_by_default_tier` when no other challenger
   wins; v0.22.51). The provider switches to the first
   challenger S for which one of these holds: I is absent from the signed catalog or not eligible; I is
   demoted by a §4.1 policy rule (RAM-class onboarding SKU or 8 GB tier
   preference) and S is not; or S's unrounded ordering score (§4) is
   strictly greater than I's. An equal score, or an order settled only by
   the TPS, demand or model-key tiebreakers, keeps I. No margin beyond
   strict greater-than applies. The client has no hysteresis constant, and
   the demand-rank `min_dwell_hours` field is not client selection policy.
   An automatic switch never gives up an acceleration S would not have
   (v0.22.59, #2762): a challenger is skipped when I holds an entry in the
   release's signed native-MTP admission set (matched by non-empty served model
   and artifact hash; malformed sidecar entries fail closed) and S does not —
   unless live local `/v1/status` (sampled before provider isolation)
   affirmatively confirms Native MTP is inactive/unqualified on this Mac for
   the served incumbent (when `/v1/status` is unavailable, starting, or reports
   `active` / `eligible` / `degraded_depth_zero`, preservation stays fail-closed
   per `SPEC-048-R013` and `inputsKey` hashes only the deterministic signed
   sidecar set) — or when I holds a positive, unrevoked
   entry in the live-verified continuous-batching policy, S's CB is not
   default-on (SPEC-038 v0.3.15 and v0.3.75: a row whose artifact a signed
   revocation names) and S holds no such entry (keep reason
   `challenger_lacks_incumbent_acceleration`). When the native-MTP set
   cannot be read from the feed or this Mac's materialized copy, no switch
   is made (keep reason `acceleration_admission_unverified`). A CB policy
   that is not live-verified loads as the empty selection, which admits
   and revokes nothing, so it blocks no switch. The inputs key carries the
   not-default-on set.
   When no challenger qualifies, I is kept.
6. **Apply.** On a switch, `ConfigApplier` writes S's row and removes
   `draft_model`, `draft_model_artifact_sha256` and `num_draft_tokens`: the
   benchmark ran without a drafter, and I's drafter need not match S's
   tokenizer. On a keep, the model does not change. When I passed admission
   in this run, I's own benchmarked row is re-applied, as the pre-v0.22.43
   re-tune did. Recommendation state and hardware evidence are written after
   the config apply and name the row served: S on a switch, I on a keep when I
   passed admission, and no model otherwise (the state stays stale). When any
   step fails (prefetch of I, drain, benchmark, decision or apply), the run
   writes no config and the provider is restored on its incumbent. On every
   exit after prefetch (including an exit 75, a failed stop, a receipt or
   input load failure and an interrupt), the run removes each artifact it
   downloaded (`downloaded_by_run`) except I's, an applied target's and the
   row the config file names when the cleanup runs (re-read then). A prefetch
   that ends in an error removes what it downloaded under the same rules. A removal is
   limited to the row's exact durable content-addressed path under the
   current signed row and never touches a path a kept row uses; the
   incumbent's artifact and any copy that existed before the run are never
   removed. With that durable copy goes the row's prefetch snapshot in the
   Hugging Face cache (`<revision>.macprovider-prefetch.<sha256>`, which the
   same download created), every blob it links that no other snapshot of the
   repo links, and the repo directories it leaves empty. Nothing at, inside
   or above a path the config serves from (`model_artifact_path` or an
   absolute `model`) is removed, nor a blob such a path links.
7. **Pins.** The upgrade never moves a provider whose config has
   `donor_mode: true`, `model_pinned: true`, a `pool_model_id`, or no
   signed catalog identity (`model_catalog_key` and
   `model_catalog_model_id` both absent). Such a provider keeps its model.
   `model_pinned` is the operator's own choice of model; older CLIs ignore
   the key, and a recommendation apply keeps it. These are the only model
   pins the CLI has;
   `draft_model` is not one (step 6). In every other case the upgrade is on
   by default.
8. **Entry points.** `--upgrade --apply` without a receipt runs steps 1–6 in
   one process. It returns without a change when the recommendation is
   fresh. `malibu-cli update` invokes it with the installed binary after
   every successful mutating update, because freshness is bound to that
   binary's version. The installer splits
   it: `--upgrade --prefetch --prefetch-receipt <path>` while the incumbent
   serves, then `--upgrade --apply --prefetch-receipt <path>` after its
   cutover stop. With a receipt, the benchmark set is exactly the receipt's
   rows. `--upgrade` cannot be combined with `--candidate-models`,
   `--check-only`, `--freshness-check`, `--recover-hardware-admission` or
   the calibration flags. `--donor-mode` requires a receipt.
9. **Unattended trigger.** The binary autoupdate (SPEC-020) swaps the
   binary and restarts the provider in-process; it does not run
   `malibu-cli update`, and a signed catalog release changes no binary. So a
   serving provider starts the check itself: 15 minutes after start and
   then every 6 hours, `serve` spawns
   `autotune --recommend --upgrade --apply --unattended` in its own session
   (so the step 3 stop of the provider's launchd job does not end it), with
   output appended to `~/Library/Logs/macprovider/model-upgrade.log`. No
   check starts for an autotune candidate serve, a `--no-join` serve, an
   `--isolate-lifecycle` serve, `donor_mode`, `model_pinned`, a
   `pool_model_id` or an operator-paused provider, nor from a serve that is not the provider
   `ProviderConflictDetector` would stop (the `live.malibu.provider` job,
   else the first foreground serve), compared by pid. The serve passes its
   pid (`--upgrade-parent-pid`, required with `--unattended`); the child
   exits 75 with nothing downloaded or stopped when the detected provider
   is not that pid, checked before any feed read and again at the stop. A
   provider that looks foreground while a system LaunchDaemon
   (`/Library/LaunchDaemons/live.malibu.provider.plist`) is installed is a
   headless provider that SIGTERM cannot stop: it starts no check and the
   child refuses it (`system_launch_daemon_provider`). Only the
   canonical installed binary is spawned. `--unattended` requires
   `--upgrade --apply` without a receipt and adds three gates after the
   freshness and pin checks:
   - **Recorded keep.** A completed run that kept I without writing a
     benchmarked row (so §9 state stays stale) records the inputs key; an
     unattended run for a recorded key exits 0 until the inputs change. A
     keep for `acceleration_admission_unverified` is not recorded, since a
     later check may read the admission sets; a
     `challenger_lacks_incumbent_acceleration` keep is recorded, since the
     admission sets are in the inputs key. A keep is recorded only when
     every row the run planned (step 1) has a benchmark and no probe
     diagnostic: a keep after a dropped download, the run cap, the disk
     floor, a failed probe, or a probe flagged for swap or thermal
     throttle may rest on a transient failure, so it is not recorded and
     the inputs are retried like a failed prefetch (v0.22.51).
   - **Stagger.** The inputs key is the SHA-256 over the signed candidate
     catalog, rate card and demand rank content digests (each feed's JSON
     without its top-level `generated_at` and `version`, keys sorted, so a
     pure re-stamp keeps the key), the CB policy and native-MTP admission
     sets the decision reads (the sorted admitted catalog keys of each, and
     the names of any set that could not be verified, so re-signing the
     same sets keeps the key), the §4 `cb_gain` of each row (v0.22.59, to
     six decimals) and the binary version, every input whose
     change makes §9 stale or changes the decision. The admission sets are
     loaded once, before the gate, and the same sets key the gate, the
     decision and the recorded keep. The run acts only from
     `anchor + offset`. `anchor` is the newest of the three feeds'
     `generated_at` and the time this binary version was first seen by the
     gate (persisted in the attempt record), but never later than the
     anchor in force when the gate first held this provider in the stagger
     since its last run: that anchor is persisted as `pending_anchor` in the
     attempt record and cleared when a run proceeds, so releases or
     re-stamps that come faster than the offset cannot hold a provider past
     it plus 48 hours (v0.22.51). `offset` is the first 8 bytes
     of `SHA-256(diversification_id "\n" inputs_key)` modulo 48 hours. Each
     input release therefore moves the fleet evenly over 48 hours, and the
     order changes with every release. Before its offset the run exits 0
     and the incumbent keeps serving.
   - **Retry.** Before prefetch the run records the inputs key and time in
     `~/.config/macprovider/model-upgrade-attempt.json`, which keeps the
     last 8 attempts. A later unattended run for an inputs key attempted
     within 24 hours waits, so a failing prefetch, a busy provider or a
     selection that flips between input sets is retried daily, not every
     check. When the record cannot be written, the run exits 75 before
     anything is downloaded or stopped.
   The installer and a manual `malibu-cli update` do not pass `--unattended`
   and are not staggered.

## 10. Goodhart mitigations

| ID | Mitigation | SPEC-023 implementation |
|---|---|---|
| M1 | Deterministic diversification | **[deferred v0.5]** v0.4's 85% pool + `stable_hash(...) % len(pool)` is suspended for beta supply growth. v0.5 uses strict payout-first argmax + tiebreakers; re-enable diversification when supply exceeds demand. |
| M3 | Cold-start floor | §3.4 and §4 lock `cold_start_floor = 0.15` as a demand-weight tiebreaker floor in v0.5. |
| M4 | Row lifecycle states | §3.2 and §3.4 lock `runtime_status` and `recommendable`; §5 requires both before default recommendations. **[extended v0.10.0]** §3.2's ladder table and §16 make `listed` the cheap intake tier — identity plus a verified artifact, never a paid default — so a new row accumulates evidence while visible and matchable but unpriced; §16.6 records how that tier plus rank floors address `RESEARCH_229` FM-1 and FM-2. |
| M7 | Rate-card version binding | §3.3, §6, and §9 persist `rate_card_version`. |
| M8 | Retune hint | §9 defines upgrade/manual triggers and stale status text. |
| M12 | Hard eligibility gates | §5 requires RAM, benchmark, no-swap, no-thermal, and rate-card gates before scoring. |
| M16 | Deployability gate | §3.2 and §3.4 define deployability via `runtime_status` + `recommendable`; §5 enforces both. |
| M18 | Full-utilization wording | §4 separates ranking from displayed capacity; §7 uses per-token rates only. |
| M20 | Static JSON demand control plane | §3.4 requires `coordinator.malibu.tech/v1/demand-rank` with baked fallback and version metadata. |

## 11. Acceptance criteria

AC-1: `malibu-cli autotune --recommend --json` output validates against `autotune_recommend.v1` for any Mac where `MachineFingerprinter.sample()` returns at least `ram_gb = 1`.

AC-2: JSON field order is deterministic and matches §6 exactly for stable diffs and snapshot tests.

AC-3: When all rows fail eligibility, JSON emits `recommended_model = null`, warnings include `no_eligible_model`, and human output uses the §7.2 donor-tier transcript.

AC-4 **[amended v0.6, v0.22.13]**: Transport/HTTP unavailability may use baked demand data with `demand_rank_fallback_used`. Invalid signature/key/sidecar/schema additionally emits `demand_rank_integrity_failure`; valid older-than-baked, future, or policy-incompatible data emits `demand_rank_update_required`. A selected demand feed whose `generated_at` is 14 days old or older, including beyond 30 days, emits `demand_rank_stale` only. Integrity/update-required warnings prevent a paid recommendation; `demand_rank_stale` does not.

AC-5 **[amended v0.8.6, v0.22.13]**: Transport/HTTP unavailability for `/v1/rate-card` or `/v1/rate-card.sig` may use the baked rate-card snapshot with `rate_card_fallback_used`. Invalid signature/key/sidecar/schema additionally emits `rate_card_integrity_failure`; valid older-than-baked, future, or policy-incompatible data emits `rate_card_update_required`. A selected rate card whose `generated_at` is 14 days old or older, including beyond 30 days, emits `rate_card_stale` only. Integrity/update-required warnings prevent a paid recommendation; `rate_card_stale` does not.

AC-6 **[amended v0.6, v0.22.13]**: Transport/HTTP unavailability may use the baked candidate catalog with `candidate_catalog_fallback_used`. Invalid signature/key/sidecar/schema additionally emits `candidate_catalog_integrity_failure`; valid older-than-baked, future, or policy-incompatible data emits `candidate_catalog_update_required`. A selected candidate catalog whose `generated_at` is 14 days old or older, including beyond 30 days, emits `candidate_catalog_stale` only. Integrity/update-required warnings prevent a paid recommendation and coordinator join; `candidate_catalog_stale` does not.

AC-7 **[amended v0.5]**: Repeated runs with identical hardware, catalog, rate-card, demand-rank, and benchmark inputs produce the same `recommended_model` (strict payout-first argmax + tiebreakers).

AC-8 **[deferred v0.5]**: Diversification distribution across synthetic provider IDs is suspended until supply exceeds demand.

AC-9 **[superseded v0.5]**: The 85% diversification band no longer applies. `recommended_model` is always the highest `raw_score` eligible row unless tiebreakers select among rows with a genuinely equal unrounded `raw_score`.

AC-10: A row with demand `recommendable: false` or candidate `runtime_status != "recommendable"` is never selected as the default recommendation.

AC-11: A row whose `model.min_ram_gb > mac.ram_gb - 4` fails `hardware_fits` and is not benchmarked. v0.4 has no arbitrary local-model or custom donor-mode path override; any donor-mode selection must still select a row from the signed selected candidate catalog and pass §3.2, §5, §8, and AC-22 controls.

AC-12 **[amended v0.9 / #742]**: A row whose local benchmark records `thermal_throttle_detected == true` fails paid eligibility (hard block). A row whose local benchmark records `swap_detected == true` — now defined as sustained CRITICAL memory pressure across the probe (≥2 samples of `kern.memorystatus_vm_pressure_level` reading Critical AND Critical forming ≥50% of the readable samples) — fails paid eligibility (hard block), MUST NOT become `recommended_model`, and emits the top-level `swap_observed_under_load` warning when the disqualification leaves no paid recommendation. Incidental single-sample pressure and Warning-majority-without-Critical-majority MUST NOT set `swap_detected` (the latter is recorded as advisory local telemetry only); `swap_detected` fails closed to true only when the entire sample series is unreadable. When every paid row fails for swap (or other §5 gates) the CLI falls to donor mode and the transcript / candidate `why` names swap.

AC-13 **[amended v0.2]**: A row whose benchmark misses `min_sustained_tps` or `max_4k_ttft_ms` emits `tps_below_gate` / `ttft_above_gate` warnings but does NOT fail eligibility on that basis alone.

AC-14: A buyer/model string that matches the rate-card only after `normalizeModelKey` is treated as rate-card-enabled and records the normalized key in the candidate model field.

AC-15 **[amended v0.8.1 / #786]**: A candidate that would match only the coordinator `default` rate-card row remains rate-card-enabled for recommendation after exact and normalized lookups miss. The recommendation MUST keep the candidate's catalog key as `recommended_model`, price the candidate with the `default` row, and emit `rate_card_default_tier_used`. Exact or normalized specific rows MUST win over `default` and MUST NOT emit the fallback warning.

AC-16: Missing candidate metadata, missing immutable `model_revision`, or missing canonical `model_sha256` for a demand/rate-card row makes the row ineligible before model download or benchmark.

AC-20: The happy-path transcript exactly matches §7.1 with per-token rate display.

AC-21 **[amended v0.7 / #742]**: The donor-tier transcript matches §7.2, including the conditional swap diagnostic when swap caused no paid row to land (AC-12).

AC-22 **[amended v0.7 / #742]**: `--donor-mode` allows a non-recommendable model to be locally committed only after printing the §8 warning, writing `donor_mode: true`, and verifying signed catalog metadata, immutable model revision, canonical artifact-set digest, `runtime_status != "blocked"`, model allowlist, RAM headroom, no-thermal-throttle, and runtime support. Swap remains advisory for donor-mode commit (paid path hard-blocks swap per AC-12); TPS/TTFT catalog gates remain advisory. Observing swap/TPS/TTFT emits warnings but does not block donor-mode commit.

AC-23: Applying donor mode for a non-recommendable row does not auto-start or auto-register a network-connected paid provider. Any network-connected donor serving is blocked until a separate donor-routing/settlement prerequisite exists.

AC-24: `malibu-cli status` shows `DONOR MODE` when `donor_mode: true`.

AC-25 **[amended v0.22.43]**: `malibu-cli update` and installer rerun compare stored `rate_card_version`, `demand_rank_version`, `candidate_catalog_version/hash`, `binary_version`, `hardware_identity_hash`, and benchmark age with live/current values. When any changed or expired, they run the `SPEC-023-R029` upgrade re-tune over every signed row that fits the Mac, not an incumbent-only re-confirmation.

AC-26: `malibu-cli status` emits the stale-recommendation warning in §9 when stored recommendation metadata differs from live metadata.

AC-27: The recommendation cache at `~/.config/macprovider/last-recommendation.json` is written after a successful recommendation and contains every field listed in §9 stored state.

AC-28: Raw hardware fingerprints, serial numbers, MAC addresses, device UUIDs, and the local HMAC secret do not appear in JSON output, logs, warnings, support bundles, or `last-recommendation.json`; only domain-separated HMAC-derived identifiers are persisted.

AC-29 **[amended v0.4]**: Human output uses per-token rate display only; no hourly projections are promised or implied.

AC-34: Static candidate and demand bytes, detached signatures, trusted keyring, baked Swift payload, and manifest are generated from one canonical release input and pass exact-byte parity plus signature verification in CI, packaging, and deploy preflight.

AC-35: A v5-bridge binary accepts both configured v4 and v5 key IDs, rejects every unknown key ID, and requires a canonical 64-byte Ed25519 signature.

AC-36: A candidate and demand pair with different `version`, `generated_at`, or `policy_version` is rejected as a mixed release.

AC-37: Ranking multiplies the provider payout term `(completion_rate_per_mtok + R × effective_prompt_rate) × global_multiplier × provider_share` (v0.20.2 `SPEC-023-R023`), measured TPS, demand floor/weight, and bounded supply-deficit multiplier; an unrelated catalog-row edit does not invalidate stable benchmark evidence for an unchanged row.

AC-38: `/v1/status` reports catalog trust and release identity. `buyer_serving` is emitted only when the model is locally ready, the live catalog is verified, and coordinator admission is active; Malibu update success uses that state rather than transport connectivity alone.

AC-30: v0.4 implementation does not add or require a coordinator `/v1/demand-signal` endpoint, provider quota policy, or automatic model switch.

AC-31: Static JSON whose `generated_at` is more than 10 minutes in the future relative to the local clock falls back to the baked snapshot and emits the matching fallback warning.

AC-32: A non-`blocked` candidate catalog row without immutable `model_revision` or without canonical `model_sha256` is not downloaded, benchmarked, recommended, or locally committed in donor mode.

AC-33: The local HMAC secret is generated with a CSPRNG, stored in Keychain or a `0600` local file, never emitted outside the host, and uses separate domain labels for diversification and recommendation-cache identity.

AC-34: After downloading a model by immutable `model_revision`, the CLI computes the canonical artifact-set hash exactly as specified in §3.2 and fails closed before benchmark, recommendation, local donor-mode commit, or provider run when it differs from catalog `model_sha256`.

AC-35: Bandwidth-tier eligibility is deterministic: a Tier-C Mac fails a row with `min_bandwidth_tier = "A"` when all other gates pass, while a Tier-A or Tier-S Mac passes that row when all other gates pass.

AC-36: A downloaded model snapshot containing symlinks, hardlinks with link count greater than one, special files, absolute paths, path escapes, or `..` path segments fails artifact verification before benchmark, recommendation, local donor-mode commit, or provider run.

AC-37 **[amended v0.8.6]**: Unauthenticated `GET https://coordinator.malibu.tech/v1/rate-card` and `GET https://coordinator.malibu.tech/v1/rate-card.sig` reach the coordinator buyer mux through nginx and return the §3.3 schema/sidecar; both nginx routes are declared before the generic `/v1/` 404 block.

AC-38: `rate_card_version` changes when the recommendation projection rows, provider share, global multiplier, or `usd_per_million_credits` change, and does not change when unrelated quarantine, request-log, operator, ledger runtime, or settlement runtime state changes.

AC-39: `candidate_catalog_sha256` is computed over the exact selected catalog JSON bytes, so changing catalog whitespace changes the stored hash while preserving schema validation behavior.

AC-40 (`SPEC-023-R003`): An explicit context-calibration run never exceeds the `SPEC-023-R018` default context as its upper bound, measures near the advertised boundary with one completion token and a 256-token overhead reserve, uses unique measured prompts, validates the final context with three samples, persists the evidence, and fails before state/config mutation when interrupted or when the minimum, safety checks, deadline, response validation, or final p95 TTFT ceiling fails. The same recommendation command without `--calibrate-context` preserves the pre-v0.9.5 output shape and emits/applies the `SPEC-023-R018` default context (AC-47).

AC-41 (`SPEC-023-R007`, v0.22.59 score ranks RAM tiers): On a Mac with `ram_gb >= 16` where Llama 3.1 8B (`min_ram_gb = 12`) and the Llama 3.2 3B row (`min_ram_gb = 4`) are both eligible under §5, `autotune --recommend` selects the row with the higher §4 `raw_score` (including `cb_gain`); no `deprioritized_ram_class_onboarding_sku` demotion applies. The selected row keeps `lost_reason = "selected_best_expected_earning_potential"`.

AC-42 (`SPEC-023-R007`, 8 GB path): On an 8 GB Mac the 12 GB rows are ineligible under `hardware_fits` (`12 > 8 − 4`), and the 8 GB Bonsai preference below is unchanged.

AC-43 (`SPEC-023-R009`, concurrency calibration measures aggregate throughput under bounds): An explicit `--calibrate-concurrency` run measures the selected already-verified artifact by holding `B` genuinely concurrent closed-loop workers at each swept batch depth `B` (never serialized single-stream replicates) with the configured synthetic request shape (`min(P, context − reserve − completion)` uncached prompt tokens and `C` completion tokens, defaults `P = 1792`, `C = 1024`, overridable by `--calibrate-concurrency-prompt-tokens` / `--calibrate-concurrency-completion-tokens`; distinct prompts) over a 30 s warmup and a 90 s measured window, records per-depth in-window aggregate tokens/sec, per-stream p95 TTFT, and (informational) median per-stream decode rate, measures every ladder depth up to the bound unless a depth exceeds the TTFT ceiling or errors, and selects the feasible depth with the highest aggregate tokens/sec — tie-broken toward the lowest feasible depth within the aggregate-gain fraction of that highest aggregate. The selected `recommended_max_batch` never exceeds `min(memory_fit_cap, max_concurrency_override_limit = 32)` and is never below `1`. A depth is feasible only when every request succeeds, no stop-token leak occurs, the window yields measurable throughput, and its per-stream p95 TTFT is within the buyer-facing ceiling; neither a TTFT increase over `B = 1` nor a slow per-stream decode rate rejects a depth. `B = 1` is measured first and must pass. Sustained memory-pressure/thermal vetoes, malformed/non-finite metrics, timeout, interruption, or a serve/process failure fail closed before recommendation-state or config mutation, leaving the tier-constant recommendation intact. JSON and stored state carry the policy, the tier-constant comparison value, the per-depth measurements, and the selected value; with `--apply`, the applied `max_concurrency_override` equals `recommended_max_batch`. When a draft model is configured, the run emits `recommended_max_batch = 1` with `draft_pinned = true` and performs no sweep (SPEC-028 FR-4).

AC-44 (`SPEC-023-R009`, opt-in and byte-shape preservation): The same recommendation command without `--calibrate-concurrency` preserves the pre-v0.13.0 output shape exactly — the `concurrency_calibration` field is absent. When the chip/RAM tier constant is above 1, that constant is emitted as `max_concurrency_override` and lowered only by the full-context term of `SPEC-023-R018` item 9. When the tier constant is 1 without a draft model, the command emits the `SPEC-023-R018` item 9 paged-plan context whenever context calibration is absent (including `--calibrate-concurrency` and the Inkling continuous-batching adjustment), and emits the paged-plan slot count whenever concurrency calibration is absent. The recommend command does not load the continuous-batching policy, so that emission is not capped by a signed `max_served_slots`; `serve` applies the cap (v0.22.50). Unknown geometry keeps the tier constant and context. A concurrency calibration override and a draft pin are not raised. `--calibrate-concurrency` MAY be combined with `--calibrate-context`; when both are requested, context calibration completes first and its selected context is the calibration context the concurrency sweep measures against, and both optional fields appear in the fixed §6 order (`context_calibration` then `concurrency_calibration`).

AC-45 (`SPEC-023-R011`, Ultra ≥256 GB default 8): `AutotuneRecommendHardware` for an Ultra chip with 256 GB or more returns `recommendedMaxBatch = 8`. The same Ultra chip with 128 GB or 192 GB still returns 4. The served hard cap is 32 (v0.22.16); only a `--calibrate-concurrency` measurement or an explicit operator value goes above the tier constant. A `--calibrate-concurrency` run MAY still emit a lower value.

AC-47 (`SPEC-023-R018`, default serve context): On a 256 GB M3 Ultra with the pinned Qwen3.6-27B artifact (`head_dim` 256 declared over 24 heads and `hidden_size` 5120, a `layer_types` stack with 16 `full_attention` layers, declared maximum 262,144), `autotune --recommend --apply` without calibration writes `max_context_override: 200000` (the RAM-tier default, the smallest term), never 4,000, and records `recommendation_apply` provenance as the config's `max_context_override_provenance` key. `kv_bytes_per_token` for that config counts 16 layers × 4 KV heads × 256 × 2 × 2. With no declared maximum and unprovable memory fit on a high-memory Mac the value is the RAM-tier default; with a known model bound below it, that bound. The 4,000-token value appears only when the memory-safe term is exactly 4,000 (no spare KV memory after the verified artifact byte footprint and the safety margin; when the footprint is unavailable, after the fallback `min_ram_gb` footprint and the safety margin). With a `draft_model` configured on the same Mac the apply writes `max_context_override: 120000` (the SPEC-028 draft cap) and `max_concurrency_override: 1`, and serve's spec-decode preflight accepts the written config. For every signed row of `autotune-candidates.json` on 256, 128, and 64 GB Macs whose eligibility gate passes, the generated pair satisfies `kv_bytes_per_token × context × slots + verified_artifact_bytes + safety_margin_bytes ≤ physical_memory_bytes` when verified artifact bytes are known, else `kv_bytes_per_token × context × slots + (min_ram_gb + safety margin) GB ≤ physical memory`; above one slot, `slots ≤ memoryFitBatchDepth(context)`. For matched-floor hosts, Llama 3.1 8B on a 16 GB Mac and Llama 3.2 3B on an 8 GB Mac MUST use the verified artifact byte footprint rather than double-counting catalog headroom as residency, so they MUST NOT collapse to the 4,000-token floor when the verified artifact leaves spare KV memory. Signed GLM-4.5-Air on a 256 GB Ultra emits 131,072 tokens × 5 slots (tier constant 8) and the pinned Qwen3.6-27B still emits 200,000 × 8. `models adopt-recommendation` refuses GLM-4.5-Air at 131,072 × 6 on that Mac, and a warm switch to it with 8 configured slots serves the largest context that fits 8 slots.

AC-48 (`SPEC-023-R022`, exclusive model residency): Plain benchmarking
`autotune --recommend` stops a detected launchd-managed or foreground provider
before Stage 1 even when `--drain` is absent, fails before probing if the port
stays open, and restores the provider afterward. Launchd restoration is guarded
across abrupt CLI exit and an in-process restore error fails the command. An
applying run never restarts the old foreground model. `--check-only`, `--prefetch`, and
`--freshness-check` do not invoke the stop/restore path.
  AC-49 (`SPEC-023-R023`, full-economics payout ranking): The Score-A `raw_score` payout term is `(completion_rate_per_mtok + R × effective_prompt_rate) × global_multiplier × provider_share` with `R = 0.5`, `C = 0.0` (`effective_prompt_rate = prompt_rate_per_mtok`), `global_multiplier = global_multiplier_ppm / 1_000_000`, and `provider_share = provider_share_bps / 10_000`. A row with a higher `prompt_rate_per_mtok` but an equal `completion_rate_per_mtok`, equal measured TPS, equal demand, and equal `global_multiplier_ppm` ranks strictly higher than before (prompt economics now enter the score); scaling the whole card's `global_multiplier_ppm` scales every payout term by that factor without changing the eligible order; a row with a nil rate-card row scores `0`. Ranking compares the unrounded ordering score, so two rows whose true economics differ by less than `1e-6` (identical rounded `raw_score`) rank by true economics — the higher true payout wins even against a lower-payout peer with higher TPS — and only rows with a genuinely equal unrounded `raw_score` fall through to the tps → demand → model-key tiebreakers. The 6-decimal rounding is applied only to the JSON-visible `raw_score` / earning-potential fields.

AC-50 (`SPEC-023-R027`, model-aware readiness): The real Stage-1 probe and
provider-readiness path, driven by a fake clock and fake child provider,
accepts a large signed candidate that becomes ready after 120 seconds but
before its size-derived budget and overall deadline. A child that exits
before readiness fails within one polling interval even when its model has
a longer budget. Budget coverage verifies the 120-second floor,
1,800-second ceiling, artifact-size precedence, signed-RAM fallback and
remaining overall deadline.

AC-51 (`SPEC-023-R027`, candidate filters): A signed candidate can be selected
by catalog key or Hugging Face `model_id`. A filter containing unmatched
entries fails explicitly and names every unmatched entry, even alongside a
valid key; it does not silently return `no_eligible_model`.

AC-52 (`SPEC-023-R029`, stale-recommendation upgrade): A strictly better
admitted row (higher unrounded ordering score, or the incumbent demoted by a
§4.1 policy rule) produces a switch. An equal score, or an incumbent that is
still the selected row, keeps the incumbent. A better row whose prefetch
failed or whose benchmark failed admission keeps the incumbent, and its own
row is the only config target. A failed incumbent prefetch fails the run.
`donor_mode`, `model_pinned`, `pool_model_id` and a config without signed
catalog identity keep the model. A probe stream whose first delta is
`reasoning_content` ends its TTFT there. The installer stale re-tune passes `--upgrade` to both the
prefetch and the apply calls, with no `--candidate-models` allowlist. A
challenger measured below its `min_sustained_tps` or above its
`max_4k_ttft_ms` is never switched to, while manual `--recommend` still
selects it; when no challenger clears the gate the incumbent is kept.
Prefetch fetches the incumbent first and then rows by estimated score, a
download without room for its size plus the free-space reserve is refused
and leaves no directory, and after the decision only the run's own
unselected `downloaded_by_run` snapshots are removed, each with its
Hugging Face prefetch snapshot and the blobs only it links, never a path or
blob the served model uses. An upgrade download leaves its size plus
`max(memory_gb, 16)` GiB free, the first row refused for space stops the
downloads and keeps the rows already fetched, and a row whose Hub
`model_type` the probe cannot load is refused before download. A failed
challenger probe drops and cleans that row and the run continues; a failed
incumbent probe fails the run. The provider is
stopped only after it reports idle, and it is restarted after success,
failure and interrupt. A run whose downloads reach `2 × memory_gb` GiB drops
the remaining rows and keeps the incumbent's verification. An unattended run
exits without a change before its stagger offset, and again within 24 hours
of an attempt on the same catalog and binary; its offsets are stable per
provider, spread across the 48-hour window and reordered by a new catalog.
The stagger anchors on the newest feed release or the first sighting of
a binary, so a rate-card-only or binary-only change also waits for the
offset, but a provider already waiting keeps its earlier anchor; an unwritable attempt record stops the run, and an input set tried
within 24 hours, even after a flip to another set, waits. A held upgrade lock
or lifecycle lease, a persisted operator pause, or a provider never confirmed
idle (a status error is not idle) exits 75 without a stop. This run's
unselected downloads are removed after a failed stop too. A keep writes state
naming the incumbent, a challenger lacking the incumbent's signed CB or
native-MTP admission is not switched to, a switch removes `draft_model`, and
a source fallback charges the download budget once and a source failure with
no further source to try keeps its charge. The serve trigger is
suppressed for donor, pool, operator-paused, `--no-join`,
`--isolate-lifecycle` and autotune-candidate serves and for a serve that is
not the detected provider; its child leads its own session and exits 75
without a stop when the detected provider is not its parent pid. An
unverified CB policy or unreadable native-MTP set keeps the incumbent. The
installer's receipt steps take the upgrade lock and wait for it. Cleanup
keeps the row the config names at cleanup time. A keep that wrote no row
holds its inputs until their content or the binary changes. An unreadable
lifecycle state counts as paused, and a lost lease blocks the apply.

AC-OMLX-1: A row with `bench_gate.provenance.source == "omlx_seeded"` and `runtime_status == "recommendable"` is rejected by catalog validation.

AC-OMLX-2: A row with `bench_gate.provenance.source == "omlx_seeded"` and a missing, malformed, or incomplete `bench_gate.gate_seed` is a catalog-integrity failure rejected fail-closed at catalog authoring, lint, and signing (the same authoring boundaries as the forbidden-seed-on-non-oMLX-row case, AC-OMLX-7). At CLI/coordinator decode the effect is phase-qualified (§12.3): PRE-activation the mere presence of the unsupported oMLX schema is a whole-catalog integrity failure; POST-activation the malformed row decodes successfully and is row-scoped quarantined (excluded from download/benchmark/donor/recommendation), never a whole-catalog failure and never blocking coordinator join or SPEC-032 admission.

AC-OMLX-3: `autotune --recommend` never selects an `omlx_seeded` row as the default recommendation.

AC-OMLX-4: In Stage 1, promotion of an `omlx_seeded` (or formerly-`omlx_seeded`) row to `recommendable` is PROHIBITED and fails closed (the row stays `listed`) because the Stage-2 verified-evidence-record mechanism (signed immutable per-measurement references + deterministic aggregation) does not yet exist, so no promotion can be proven backed by the `N = 3` verified measurements. The transition is DEFINED but inert. When that mechanism exists, promotion is refused unless at least `N = 3` verified provider autotune measurements on eligible hardware exist and promotion depends solely on those measurements: the oMLX seed is NEVER the pass/fail criterion and is NEVER an input to the promoted gate — the promoted `min_sustained_tps` is recomputed solely from the `N` verified measurements, the promoted row has `bench_gate.provenance.source == "verified_provider_matrix"`, and it carries no `gate_seed`. A promotion computed by testing verified runs against the provisional oMLX gate, that reuses the oMLX seed value in the promoted gate, or that is performed before the Stage-2 evidence-record mechanism exists, is rejected.

AC-OMLX-5: Seeded `min_sustained_tps` equals `max(8, floor(board_p25_tg * engine_delta_applied * 0.90))` computed from the row's own `gate_seed` values; a row whose stored `min_sustained_tps` does not equal that computed value is rejected as a catalog-integrity failure. (This AC is NOT satisfied by always emitting `8`: a well-formed seed whose computed value exceeds 8 MUST store that higher value, and a row that stores `8` when the formula yields a higher number is rejected.) A seed derived from a `.dev` oMLX board release or from undiscounted MTP/speculative-decode observations is rejected.

AC-OMLX-5a (positive fixture): A well-formed `omlx_seeded` row with `board_p25_tg = 90.6`, `engine_delta_applied = 0.85`, `observations_used_n >= K`, a stable (non-`.dev`) `board_release_tag`, `mtp_discounted = true`, and a `seeded_at` within the freshness window computes `min_sustained_tps == max(8, floor(90.6 * 0.85 * 0.90)) == 69` and is accepted (as `candidate` or `listed`).

AC-OMLX-5b (K rejection): An `omlx_seeded` row with `gate_seed.observations_used_n < K` (`K = 10`) is rejected — ineligible and fail-closed before download or benchmark.

AC-OMLX-5c (cross-cell rejection): An `omlx_seeded` row whose `gate_seed` observations span more than one normalized cell — a mix of chips, RAM classes, models, quants, or context lengths not all within its declared `gate_seed.target_cell` — is rejected as a catalog-integrity failure, even when the aggregate `observations_used_n >= K`. `observations_used_n` is bound to the single `target_cell`.

AC-OMLX-6: Recommendation JSON, human `autotune --recommend` output, and `malibu-cli status` surface oMLX provenance as provisional and not macprovider-verified. `malibu-cli status` reads the persisted recommendation state (§9), which retains the selected row's `bench_gate.provenance.source` and `gate_seed` identity, and MUST render the exact label `oMLX-seeded; not macprovider-verified` for a selected `omlx_seeded` row.

AC-OMLX-7 (no laundering): A catalog row whose `bench_gate.provenance.source != "omlx_seeded"` that carries a `bench_gate.gate_seed` is a catalog-integrity failure, rejected fail-closed at catalog authoring, lint, and signing, and at CLI catalog decode.

AC-OMLX-8 (no raise, no hard-block): An `omlx_seeded` gate never raises a gate whose provenance is verified provider/local evidence and never causes a provider hard-block. The advisory `bench_gate.min_sustained_tps`/`max_4k_ttft_ms` are never a coordinator admission veto; any hard performance admission gate is backed by verified-provider evidence, not the advisory `bench_gate` (see SPEC-032 FR-HG3/FR-HG4 and §5).

AC-OMLX-9 (TTFT not tightened): `max_4k_ttft_ms` is never tightened from oMLX PP/prefill proxy data; a seeded row either inherits an existing conservative TTFT value or leaves TTFT unset for advisory warning only until verified provider autotune supplies measured TTFT.

AC-OMLX-10 (semantic-failure fail-closed): An `omlx_seeded` row with a `.dev` `board_release_tag`, undiscounted MTP/speculative-decode source, duplicate/cross-bucket cells, an invalid/out-of-order/future timestamp, a `seeded_at` older than the 120-day freshness window, or a seed-formula mismatch is a catalog-integrity failure that blocks catalog authoring/lint/signing and is excluded from download, benchmark, donor selection, and recommendation. Its decode-time effect is phase-qualified (§12.3): PRE-activation the unsupported oMLX schema is a whole-catalog integrity failure; POST-activation the row decodes successfully and is row-scoped quarantined (not a whole-catalog failure). In neither phase does it block, gate, or otherwise affect any provider's SPEC-032 verified-hardware coordinator admission — oMLX data (valid or invalid) never hard-blocks a provider.

AC-OMLX-11 (Stage-1 activation-gate safety boundary): Before the §12.2 activation gate is satisfied, a signed or served candidate catalog contains NO `omlx_seeded` row; a release process that publishes or serves an `omlx_seeded` row (or any `gate_seed` / `verified_provider_matrix` value) into a signed/served catalog before all activation-gate conditions (forward-compat across coordinator Go validators and CLI Swift decoders, plus the shipped Stage-2 enforcement (i)-(v)) are met is a release-process violation and is rejected.

AC-OMLX-12 (`verified_provider_matrix` reserved): Any newly created or modified catalog row with `bench_gate.provenance.source == "verified_provider_matrix"` is rejected at catalog authoring, lint, and signing. In Stage 1 no such row may exist; the value is inert until the Stage-2 verified-evidence-record mechanism ships.

AC-OMLX-13 (field-laundering forbidden): An `omlx_seeded` row (or its `gate_seed`) that creates or changes any field other than `bench_gate.min_sustained_tps` and its `gate_seed` metadata — in particular `min_ram_gb`, `min_bandwidth_tier`, `runtime_status`, `model_key` / `model_revision` / `model_sha256`, demand-rank, or rate-card/pricing/admission/routing fields — is a catalog-integrity failure. Specifically, an oMLX-derived or oMLX-modified `min_ram_gb` (which SPEC-032 would use for `autotune_model_cap_exceeded`) is rejected.

AC-OMLX-14 (seed↔row binding): An `omlx_seeded` row whose `gate_seed.target_cell.model_key` does not equal the enclosing row's normalized `model_key`, or whose `target_cell` model/quant/context is inconsistent with the row's model identity, is a catalog-integrity failure.

AC-OMLX-15 (row-scoped quarantine, not fleet-blocking): POST-activation (§12.3), a single semantically-invalid `omlx_seeded` row is row-scoped quarantined — excluded from download, benchmark, donor selection, and recommendation — and does NOT cause a whole-catalog decode/integrity failure, does NOT block coordinator join, and does NOT affect SPEC-032 admission. PRE-activation, by contrast, any oMLX schema in a served catalog is a whole-catalog fail-closed integrity failure (the gate). Whole-catalog `candidate_catalog_integrity_failure` (AC-6) remains reserved for signature failure, global-schema failure, a non-oMLX-row integrity failure, or the pre-activation presence of the unsupported oMLX schema.

AC-OMLX-16 (no-oMLX-derivation gate — anti-erasure-laundering): Before the §12.2 activation gate is satisfied, a signed or served catalog row whose value is DERIVED from oMLX data is a gate violation regardless of its `provenance.source` label — including a row labeled `policy`, `measured_single_host`, or any non-`omlx_seeded` value with `gate_seed` removed. The signer attests no row was oMLX-derived pre-activation; post-activation, immutable provenance lineage (§12.2(b)(v)) records any oMLX origin so an oMLX-derived value cannot be relabeled to escape the oMLX restrictions, and may transition only to evidence-bound `verified_provider_matrix`.

AC-CAT-1 (`SPEC-023-R004`, feed trust and closed schema): A fetched `autotune-artifacts.json` whose sidecar is missing or malformed, whose `key_id` is unknown to the release-pinned keyring, whose `alg` is not `ed25519`, whose signature fails, or whose schema is invalid emits `catalog_artifact_feed_integrity_failure`; no artifact from that feed is matched, displayed as catalog-verified, downloaded, prepared, probed, priced, or settled while the warning is present. Transport/HTTP unavailability instead selects the baked artifact snapshot with `catalog_artifact_feed_fallback_used`. "Schema is invalid" is tested explicitly against the §3.7.3 closed field sets: for each of the top-level object, a `models.<model_key>` object, an `artifacts.<artifact_id>` object, and each `source_ref.kind` variant, a feed carrying one unknown field, a feed omitting one REQUIRED field, and a feed carrying one field at the wrong JSON type each emit `catalog_artifact_feed_integrity_failure` — a cryptographically valid signature over those bytes does not rescue any of them. A `source_ref` whose `kind` is unknown, or which carries one variant's fields under the other's `kind`, fails the same way. The release generator rejects each of those same shapes before signing. **Signer identity is tested as an equality, not as keyring membership:** an artifact feed carrying a cryptographically VALID Ed25519 signature made by a **different but concurrently trusted key** — a second `key_id` present in the release-pinned keyring, as during a rotation bridge — whose `key_id` therefore differs from the authenticated candidate-feed signer `key_id` of the same release (and, for a party that holds the authenticated `release.json`, from `release.json.feeds["autotune-artifacts.json"].signer_key_id` — the §3.7.2 scoping), fails closed at BOTH ends: the generator rejects the release before signing, and a consumer holding both feeds emits exactly `catalog_artifact_feed_integrity_failure` — never `catalog_artifact_feed_update_required` — and matches, displays, downloads, prepares, probes, prices, and settles nothing from that feed. A feed whose sidecar `key_id` equals both bindings validates (§3.7.2).

AC-CAT-2 (`SPEC-023-R004`, no fleet fail-close): With the artifact feed absent, stale, integrity-failed, or update-required, `autotune --recommend` produces exactly the recommendation, JSON shape, warnings, and coordinator-join outcome it produces on a v0.9.5 release for the same inputs, apart from the artifact-feed warning itself. No artifact-feed failure class blocks paid recommendation, coordinator join, or model download by the candidate row's own `model_revision`/`model_sha256`. A stale artifact feed whose signature, schema, signer equality, downgrade, future-time, policy, release binding, and primary-artifact consistency checks pass also remains usable for artifact-derived matching/pricing/settlement.

AC-CAT-3 (`SPEC-023-R004`, no candidate-row schema change): The published candidate catalog of a v0.10.0 release contains no `rate_class`, artifact-set, or intake field, and decodes without error under the pre-v0.10.0 CLI Swift strict decoder's exact allowed row-key set. A release whose candidate catalog carries any additional row key is rejected at generation.

AC-CAT-4 (`SPEC-023-R004`, release binding): An artifact feed whose `version`, `release_id`, `generated_at`, `policy_version`, or `candidate_catalog_sha256` disagrees with the selected candidate catalog is a mixed release, emits `catalog_artifact_feed_update_required`, and fails closed for every artifact-derived capability.

AC-CAT-5 (`SPEC-023-R004`, primary-artifact consistency): For every candidate row whose `runtime_status` is `listed` or `recommendable`, the artifact feed's `primary_artifact_id` artifact is `mlx_safetensors`, `macprovider.snapshot-manifest.v1`, `verified`, and equal to that row's `model_sha256`, `model_id`, `model_revision`, and `min_ram_gb`. A release violating this fails closed at generation before signing, and a consumer holding both feeds fails closed for artifact-derived use before binding anything. The emitted warning is exactly `catalog_artifact_feed_integrity_failure` and never `catalog_artifact_feed_update_required` (§3.7.6 rule 3), so one code is asserted by both the generator test and the consumer test. A `candidate` row whose artifacts are all `declared` is NOT a consistency failure and produces no warning: it is out of scope for the `verified` requirement of both §3.7.4 and §3.7.5. Its `primary_artifact_id` is still asserted to name a schema-valid `mlx_safetensors` artifact whose `source_ref.repo_id`, `source_ref.revision`, `hash_algorithm`, and `hash` correspond to the row's `model_id`, `model_revision`, and `model_sha256`; a `candidate` row whose primary artifact is absent, of the wrong format, or identity-mismatched fails closed at generation exactly as a `listed` row does.

AC-CAT-6 (`SPEC-023-R004`, verified-only settlement): A `declared` or `blocked` artifact never satisfies a SPEC-047 catalog match, never supports `catalog_priced` or `settlement_capable`, and is never downloaded or prepared as a catalog artifact. A settlement binding records the artifact `hash` together with its `hash_algorithm`, never the hash alone.

AC-CAT-7 (`SPEC-023-R004`, GGUF identity under SPEC-010-R007 — v0.10.3), three separable assertions: **(i) reporting** — the CLI computes `macprovider.gguf-file.v1` over the complete local GGUF bytes it resolved for the runtime instance and reports it as the SPEC-010 `model_hash`/`model_hash_algorithm` wire pair in the offer (`artifact_hashes`), and in hello once a serving runtime path binds a GGUF file (SPEC-010-R007(a), (e) — the v0.10.3 CLI has no such runtime path, so its hello reports the primary row only); this holds before any request snapshot or settlement exists, and a digest adopted from a runtime report rather than recomputed is a reporting failure on its own. **(ii) matching** — an artifact with that algorithm AND `verification_status == "verified"`, whose `hash` exactly equals the reported digest, of a candidate row whose `runtime_status` is `listed` or `recommendable`, is the candidate's catalog identity (SPEC-010-R007(b)(c)) and reaches `catalog_matched`, `listed` intake, `sandbox_probe_only`, and `network_visible_unpriced`; a `declared` or `blocked` artifact, an inexact digest, a `candidate` or `blocked` row, or a feed that is integrity-failed, update-required, or of another release yields no artifact-derived match at all (AC-CAT-6, §3.2, §3.7.6 rule 5) — the independent primary-row path keeps its own outcome. A feed that is stale by age alone still matches when every non-age validation passes (§3.7.6 rule 4). **(iii) settlement** — on a `recommendable` row that identity may further reach `catalog_priced`. Two cases are separate. **Global admission:** it reaches `settlement_capable` and binds a global SPEC-022 route-time settlement snapshot only when its `runtime_source` is not a loopback adapter (v0.14.3: never, for a `gguf` artifact). **Pool route (v0.16.0):** a `gguf` member served by a loopback runtime that an active SPEC-042 v2 policy allowlists binds a route-time settlement snapshot on that pool's routes only, through the SPEC-047-R003(iv) pool route-time member derivation, while its candidate stays `catalog_priced`. In both cases it binds only when the route-time record carries the SPEC-047-R003 six values, settlement re-verifies them, and every other SPEC-047/SPEC-022 admission and receipt gate holds; missing settlement evidence prevents settlement without invalidating a valid (ii) match, and a `listed` row stops at `network_visible_unpriced` regardless.

AC-CAT-8 (`SPEC-023-R005`, published schema unchanged): The published `rate-card.json` of a class-expanded release validates against the §3.3 schema with no `classes` key and no per-row class field, and its recommendation-projection `version` is computed by the unchanged §3.3 algorithm.

AC-CAT-9 (`SPEC-023-R005`, precedence and expansion): A model key with an explicit rate-card source row publishes that row verbatim and discards its class expansion; a model key with only a `rate_class` publishes a concrete row materialised from that class into both the published rate card and the coordinator inline fallback rows, under the exact §3.3.1 rule-4 field mapping. A rate-card source whose `classes` block declares `provider_share_bps` or `global_multiplier_ppm` on a class fails the release closed. Expansion is deterministic and reproducible from the release inputs alone. **The authoring source schema is closed and is tested as such:** a `rate-card-source.json` (§3.3.1 rule 3, `schema_version: "macprovider.rate-card-source.v1"`) carrying one unknown top-level key, omitting one required top-level key of the exact set `{schema_version, generated_at, policy_version, usd_per_million_credits, provider_share_bps, global_multiplier_ppm, rows, classes}`, carrying one top-level value at the wrong JSON type, declaring an unknown `schema_version`, or carrying a `rows` or `classes` entry with any field beyond the three credit-rate fields each fails the release closed at generation before signing; a source with `rows` and `classes` both present and empty is valid. The published `rate-card.json` is materialised from that source and is never byte-equal to it, and the source is never served, baked, bound in `release.json`, or recorded in the release-ledger feed set.

AC-CAT-10 (`SPEC-023-R005`, no silent class-expansion repricing and no orphan `recommendable`): The first **authoring-refactor** class-expansion release publishes a `rate-card.json` whose `rows` map is byte-identical to the preceding release's `rows` map. A **market-pegged** cut is exempt and MUST change credits per §3.3.2. A release in which any `recommendable` candidate row resolves to no rate-card row by exact key or `NormalizeModelKey` fails closed at generation. SPEC-005 §5.5 lookup **order** is unchanged; the money-table owner is SPEC-005-R011.

AC-CAT-11 (`SPEC-023-R006`, tier boundary): A key admitted as `listed` is discoverable, is SPEC-047 `catalog_matched` when a BYOM candidate's artifact hash equals one of its verified artifacts, is eligible for `sandbox_probe_only` and `network_visible_unpriced`, requires no `rate_class` and no rate row, and is never selected as `recommended_model` and never reaches `catalog_priced` or `settlement_capable`. A key lacking any `verified` artifact MUST NOT enter `listed` or `recommendable`; it may exist only as a `candidate` staging row, which is not BYOM-matchable and reaches no SPEC-047 admission tier at all (§3.2, §16.1 P1). Authoring that `candidate` row with an all-`declared` artifact set is valid and emits no warning.

AC-CAT-12 (`SPEC-023-R006`, signals are floors and promotion is manual): Each intake signal is evaluated as a threshold test whose result is boolean; no signal value orders admitted keys, contributes to `raw_score`, or promotes a row. `distinct_provider_offer_count` counts distinct providers, excludes sanctioned providers, and is reported as suppressed below the SPEC-023-owned `INTAKE_K_ANONYMITY_MIN` (§16.4, default 3) rather than as a small number. A suppressed provider count never satisfies `INTAKE_OFFER_FLOOR` — it is not unsuppressed, not read as "at least k", and not added back for the comparison — and a release configured with `INTAKE_OFFER_FLOOR < INTAKE_K_ANONYMITY_MIN` fails closed at generation. This signal is coordinator-owned SPEC-047 admission data and is usable for intake with no SPEC-017 amendment, unlike `unmatched_model_request_count`. Promotion from `listed` to `recommendable` requires an explicit operator admission in addition to every §16.3 promotion condition (the key was `listed` in a prior release or **[v0.22.61]** was absent from or `candidate` in the previous release and is admitted in the same release with a complete admission record, its `rate_class` resolves to a published rate row, its demand-rank row is `recommendable`, and its bench provenance is not `omlx_seeded`), and no `omlx_seeded` row is promoted. **[v0.22.25]** No listed-dwell duration is a promotion condition.

AC-CAT-13 (`SPEC-023-R006`, bounded unknown-model signal): `unmatched_model_request_count` satisfies the §16.2(a) field contract. Requests that are unauthenticated, rejected before model resolution, or flagged test/synthetic/internal contribute to no bucket. Keys are bucketed only after SPEC-005 `NormalizeModelKey`, and only when the normalized key matches `[a-z0-9._/-]{1,128}` in full; an over-long or out-of-grammar key creates no named bucket. The §16.2(a) per-request processing order is asserted step by step: an ineligible request (S1) contributes to nothing at all, an out-of-grammar key (S3) and a capped or overflow-principal contribution (S4) contribute to `other_suppressed` ONLY and never reach the item-4 update, and only an S1-through-S4 survivor performs the Space-Saving update (S5) — an implementation that increments a named entry first and subtracts capped traffic afterwards fails this criterion. Retention uses the §16.2(a) item-4 Space-Saving summary at capacity `INTAKE_UNKNOWN_KEY_BUCKETS` (default 64) with the specified deterministic victim and tie rules: two runs over the same request order produce the identical summary, and a key whose true count exceeds one 64th of the window's eligible request volume is monitored. **Resource bounds are proven, not asserted.** Under adversarial distinct-key fanout (millions of distinct eligible keys in one window) the test measures that total aggregator memory stays at or below `INTAKE_UNKNOWN_KEY_BUCKETS` summary entries plus `INTAKE_UNKNOWN_KEY_BUCKETS * INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET` principal counters plus the two `other_suppressed` counters, and that per-request work is constant. Under adversarial distinct-PRINCIPAL fanout against a single key (millions of distinct principals) the same bounds hold, and overflow principals beyond `INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET` contribute only to `other_suppressed`. Only the conservative lower bound `count - error` is compared against `INTAKE_BUYER_REQUEST_FLOOR`; a bucket whose upper-bound `count` clears the floor while its lower bound does not, does not clear it. `other_suppressed` is the exact closed object `{request_count, request_count_saturated, distinct_key_count, distinct_key_count_saturated}` — four fields, no fifth, no bare `saturated` key — each counter saturating at its §16.4 cap and setting its OWN boolean flag, so a test can tell which counter saturated; a bucket carrying an unknown, missing, or wrong-typed field is rejected as malformed, and neither counter ever clears a floor. An eviction transfers only the victim entry's non-inherited contribution `victim_count - victim_error` into `other_suppressed.request_count`, so a count inherited through a chain of evictions is added there exactly once. One principal's contribution to one bucket in one window is capped at `INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT` of `INTAKE_BUYER_REQUEST_FLOOR`, with the excess discarded into `other_suppressed` and no per-principal breakdown emitted or retained. A bucket below the effective k-anonymity floor (`INTAKE_K_ANONYMITY_MIN`, §16.4, or a higher SPEC-017 value) is reported as suppressed — **[v0.10.4]** measured as DISTINCT principal tokens, and — because SPEC-017 v0.2.1 emits a bucket only when it ALSO clears `INTAKE_BUYER_REQUEST_FLOOR` (a stricter rule than this item requires, stated in SPEC-017 §5.2b.4) — one principal making 3, 10, or the full cap of requests for a key leaves that key absent from the emitted bytes while the omitted-bucket count records it; three distinct principals satisfy only the distinct-principal condition and the key stays absent until its lower bound also clears the floor; at the defaults, ten principals contributing the per-principal cap make it present. A single principal generating any volume of requests for one key never clears the floor, `other_suppressed` never clears it, and a suppressed bucket never clears it. No buyer account, API key, IP address, prompt, completion, or per-request row exists at any stage, **and no item-7 opaque principal token appears in any emitted or retained record**; `window_key` and every derived token are destroyed at window close, so tokens from two windows for the same principal do not correlate. **Raw principal identifiers are asserted TRANSIENT, not merely unemitted:** immediately after the S4 token derivation for a request, the test asserts that no raw principal identifier is reachable from any aggregator state — no bucket, counter table, principal table, cached field, log line, trace span, or metric label — and that a serialized diagnostic dump of the aggregator taken at that instant contains no raw principal identifier. An implementation that keeps the raw identifier alongside its token for the life of the window fails this criterion even though it emits no identity. Until SPEC-017 adopts this contract by amendment, a field of this name satisfies no intake floor.

AC-CAT-14 (`SPEC-023-R005`, generated-feed / billing-config parity): For a class-expanded release, the published `rate-card.json` `rows` map and the coordinator inline fallback `rewards.rate_card` rows published with it have the same normalized key set and, per key, `prompt_rate_per_mtok == prompt_credits_per_mtok`, `prompt_cache_hit_rate_per_mtok == prompt_cache_hit_credits_per_mtok`, and `completion_rate_per_mtok == completion_credits_per_mtok`. The release's `provider_share_bps / 10000` equals the published `rewards.provider_share` and its `global_multiplier_ppm / 1000000` equals the published `rewards.global_multiplier`. No coordinator `rewards.rate_card` row carries a share or multiplier field. A mutation of any one of those values on either side — a changed credit value, an extra or missing key, a per-row share, or a global that disagrees with the coordinator configuration — fails the release closed at generation before signing.

AC-CAT-15 (`SPEC-023-R004`, staged activation and previous-stable self-update): A v0.10.0 release payload — artifact feed generated, signed, served, baked, bound in `release.json`, and recorded in the §3.7.8 artifact-bound ledger feed set — is validated and installed by the LAST pre-v0.10 updater through the previous-stable self-update path, with no compatibility-set-manifest rejection and no rollback. The signed compatibility-set manifest of that release carries the unchanged exact nine-name `components.catalog.files` set, and a release that adds `autotune-artifacts.json` to that map is rejected at generation while Stage B is ungated. Stage B is permitted only when a bridge CLI accepting the widened map has shipped as stable AND the previous-stable release is at or after that bridge version; a Stage-B release cut with either condition unmet fails closed. The ledger accepts the legacy two-feed, Tier-2-bound three-feed, rate-card-bound four-feed, and continuous-batching-policy-bound five-feed historical/intermediate sets unchanged, accepts the artifact-bound six-feed set, and rejects a mixed or partial set, a post-activation release that reverts to the five-feed set, and a `release_id` observed bound to two differing feed digest sets.

AC-CAT-16 (`SPEC-023-R004`, closed artifact-identity tuple): Every artifact entry matches exactly one row of the §3.7.4 matrix. Each of the following illegal tuples emits `catalog_artifact_feed_integrity_failure` at consumption and is rejected by the generator before signing, even with a valid signature over the bytes: `mlx_safetensors` with `macprovider.gguf-file.v1`; `gguf` with `macprovider.snapshot-manifest.v1`; `mlx_safetensors` with `source_ref.kind == "ollama_library_tag"`; `gguf` with `source_ref.kind == "huggingface_revision"` and no `file_path` (v0.16.0); `mlx_safetensors` whose `huggingface_revision` reference carries `file_path` (v0.16.0); `mlx_safetensors` whose `allowed_runtime_sources` contains any loopback adapter other than `mlxlm_loopback` (v0.17.0) and `omlx_loopback` (v0.20.0); `gguf` whose `allowed_runtime_sources` contains `mlx_cache`, `mlxlm_loopback`, or `omlx_loopback`; and any `verified` artifact whose `allowed_runtime_sources` contains `openai_compatible_loopback`. A legal `mlx_safetensors` tuple (including one allowing `mlxlm_loopback`, v0.17.0, or `omlx_loopback`, v0.20.0), a legal `gguf` tuple under `ollama_library_tag`, and (v0.16.0) a legal `gguf` tuple under `huggingface_revision` with a valid `file_path` all validate. A `file_path` that is absolute, contains a `.` or `..` segment, or does not end in `.gguf` is the same integrity failure. **Value-level source binding is tested alongside the tuple:** a `gguf` artifact with `source_ref.kind == "ollama_library_tag"` whose `source_ref.digest` is not exactly `"sha256:" + hash` — a differing digest, a missing `sha256:` prefix, an uppercase digest, or a digest naming a different blob — emits `catalog_artifact_feed_integrity_failure` at consumption BEFORE the artifact may satisfy `catalog_matched`, and is rejected by the generator before signing; such an artifact whose `source_ref.digest` equals `"sha256:" + hash` validates. **(v0.16.0)** A `gguf` artifact with `source_ref.kind == "huggingface_revision"` and a valid `file_path` validates with no `source_ref.digest`. The same artifact carrying a `digest` field is rejected as a closed-schema failure. The generator's verification step records that `hash` equals the SHA-256 of `file_path` at `revision` (the file's LFS `oid`), and a mismatch fails the release before signing.

AC-CAT-17 (`SPEC-023-R004`, artifact-set settlement identity — v0.10.3): A **secondary `mlx_safetensors` artifact** — `verified`, correctly declaring `macprovider.snapshot-manifest.v1`, differing from the primary only in quantization and therefore in `hash` — is a member of its key's identity set under SPEC-010-R007 exactly as the primary is: with an exact pair match and the six-value route-time evidence it reaches `catalog_priced`, `settlement_capable`, the SPEC-010 wire pair, and the SPEC-022 binding on a `recommendable` row. A primary identity bound directly through the signed candidate row needs no six-value record (SPEC-010-R001); a binding that references the artifact feed — the feed's primary entry included — carries and re-verifies all six (SPEC-047-R003, AC-CAT-20). An unavailable, integrity-failed, or update-required feed leaves the row-bound primary path verifying exactly as before while every artifact-derived verification fails (SPEC-010-R007(b), §3.7.6 rules 5–6); age-only staleness does not. A provider pair that matches no member — a hash of neither the primary nor any `verified` secondary — is unverified, and a provider-asserted `catalog_model_key` that disagrees with the key the pair resolves to fails closed (SPEC-010-R007(c)).

AC-CAT-18 (`SPEC-023-R004`, one hash resolves to one pricing identity): An artifact feed in which the same `(hash_algorithm, hash)` pair appears under two different model keys emits `catalog_artifact_feed_integrity_failure` at consumption and is rejected by the generator before signing, and it does so whether or not the two model keys resolve to the same rate row — a duplicate pair under two keys carrying DIFFERENT rate rows is the case that must fail, and it fails as a feed-integrity error rather than by selecting either price. The same pair appearing twice under ONE model key, under two `artifact_id`s, fails identically. No artifact of a rejected feed reaches `catalog_matched`. In a conforming feed a verified `(hash_algorithm, hash)` resolves to exactly one `(model_key, artifact_id)`, and that resolved model key is the pricing identity: a provider-offered `catalog_model_key` naming any other key fails the match closed rather than overriding or selecting, and a provider-offered key equal to the resolved key changes nothing about the outcome (SPEC-047-R001/R003 as amended in 0.1.3). This check is asserted to run in ADDITION to the release generator's existing candidate-catalog conflicting-hash check, which rejects two different `model_sha256` values under one normalized `model_id`; neither check subsumes the other and a release fails closed on either.

AC-CAT-19 (`SPEC-023-R004`, `artifact_id` grammar and cross-release binding history): An `artifact_id` that does not match `^[a-z0-9][a-z0-9-]{0,63}$` in full — uppercase, an underscore, a leading hyphen or digit-free symbol, an empty string, or 65 characters — emits `catalog_artifact_feed_integrity_failure` at consumption and is rejected by the generator before signing. Cross-release: given the previous release's signed artifact feed and the release ledger as generator inputs, a release that reuses a `(model_key, artifact_id)` with a `(hash_algorithm, hash)` differing from that pair's last recorded binding fails closed at generation; a release that publishes NEW bytes under a NEW `artifact_id` while retiring the old id with `verification_status: "blocked"` succeeds; and a release that removes a `(model_key, artifact_id)` from one feed and reintroduces the same pair in a later feed bound to different bytes fails closed exactly as an in-place change does, so removal is not an escape hatch. **The concrete ledger wire shape is asserted, not merely its intent.** A release-ledger document serialized as `macprovider.autotune-release-ledger.v3` (§3.7.8) is validated field by field: an artifact-bound release row is the exact closed set `{generated_at, policy_version, feeds, artifact_bindings, intake_decision_sha256}`, and a row with an unknown key, a missing key, or a wrong-typed value is rejected. `artifact_bindings` is an array whose elements are the exact closed object `{model_key, artifact_id, hash_algorithm, hash}` of four strings, with `artifact_id` matching `^[a-z0-9][a-z0-9-]{0,63}$`, `hash_algorithm` from the §3.7.4 matrix, and `hash` lowercase 64-hex. Completeness, ordering, and uniqueness are each tested: a row omitting any `(model_key, artifact_id)` the feed publishes — including a `declared` or `blocked` artifact — or recording a pair the feed does not publish is rejected; elements out of ascending `model_key` then `artifact_id` UTF-8 byte order are rejected, and two conforming generators over one feed emit byte-identical `artifact_bindings`; a repeated `(model_key, artifact_id)` and a repeated `(hash_algorithm, hash)` are each rejected. `intake_decision_sha256` is a 64-hex digest or `null`, and a release that adds a `listed` row or promotes a row while recording `null` is rejected (§16.8). **Historical rows are invariant:** a v1 or v2 row keeps its exact `{generated_at, policy_version, feeds}` shape, is accepted unchanged by a v3 reader, is rejected if it gains `artifact_bindings` or `intake_decision_sha256`, and is never re-validated against the v3 row rules; conversely an artifact-bound row missing either key is rejected. **Activation is tested in both directions:** the first artifact-bound release is written into a v3-serialized ledger, a later release recorded without `artifact_bindings` or in a v2-serialized ledger is rejected as a downgrade, and the tombstone shape is unchanged across v2 and v3. The rebinding verdict is then reproducible by an auditor from this ledger plus the previous release's signed feed bytes alone, without re-running the generator that produced the release.

AC-CAT-20 (`SPEC-023-R004`, artifact evidence is snapshot-bound at settlement): For a request attempt whose SPEC-047-R003 trusted binding references a §3.7 artifact, the SPEC-022 route-time verification snapshot — or a separate immutable record the snapshot references by digest — carries all six of `artifact_feed_sha256`, `artifact_id`, the artifact `hash`, its `hash_algorithm`, `artifact_feed_signer_key_id`, and the candidate-catalog body digest of that release, and settlement re-verifies them against the snapshot rather than against any current feed. Four negative cases each fail closed at settlement — no buyer-final debit, no default paid routing, no positive provider settlement, no settlement ledger row: **missing** (the snapshot carries none of the six values for an artifact-derived binding, or its referenced record does not resolve to the digest the snapshot recorded); **changed** (any one of the six values differs from the snapshot's, the artifact `hash` included); **cross-release** (an `artifact_feed_sha256` or candidate-catalog body digest from a different release than the snapshot recorded, tested with an artifact `hash` that still matches, so the release binding and not the hash is what fails it); and **wrong-signer** (an `artifact_feed_signer_key_id` differing from the snapshot's, including a cryptographically valid signature by a different concurrently trusted key). An implementation that stores artifact evidence only in mutable admission state while persisting a candidate-only route snapshot fails this criterion. Settlement does not consult a current artifact feed, `release.json`, or keyring to repair evidence the snapshot lacks. **SPEC-022's minimum route-time snapshot field list is unchanged**: the extension is the SPEC-047-owned optional record SPEC-047-R003 defines, carried under the snapshot binding SPEC-022's receipt profile already requires, and this criterion asserts that no SPEC-022 amendment is needed for it.

AC-MKT-1 (`SPEC-023-R008`, one snapshot): `compute` whose policy covers every `recommendable` key emits a rate-card proposal and a demand-rank proposal, or emits neither. Unmapped key, ranking window older than 48 hours, or 0-credit recommendable row: no proposals. (v0.22.56) An illiquid or unlisted mapped key does not stop compute: it is a `held` entry at its exact current rate. A derived key counts toward coverage through `derived_rate_rows` and is proposed at its base's rates. v0.22.25: a `class_priced_models` key counts toward coverage and gets no proposal row; a key both mapped and class-priced, a recommendable key in neither set, an entry with an unknown field or an unknown `rate_class`, or a class-priced key not resolving to its `canonical_model_id` row: no proposals.

AC-MKT-2 (`SPEC-023-R008`, no apply): the engine writes only under `--output-dir`. It does not modify published catalog files or `coordinator.yaml`.

AC-MKT-3 (`SPEC-023-R008`, liquidity) [v0.14.0 request-count basis]: a `:free` or zero-price endpoint never becomes compute `or_liquid_*`. An endpoint whose 30-minute `text_generation.request_count` is below `min_endpoint_request_count_30m` never becomes `or_liquid_*` (a 1-token $0.33 endpoint fails the gate). A key served by fewer than `min_distinct_providers` distinct providers after per-provider collapse is illiquid and is held at its exact current rate (v0.22.56; earlier revisions emitted no proposals). The **unweighted lower median** over the collapsed distinct-provider quotes passing the request-count gate is the **proposal** liquid price used to mint the three published credit integers; `request_count` is eligibility only and is never a median weight; cheapest-print is not the rate (v0.22.0: an `openrouter_listed` row is priced at its operator pin and market data can only hold it, AC-MKT-14..17; `excluded_provider_names` endpoints never enter the cohort). `compute` rejects a snapshot whose recorded `minimum_request_count_last_30m` or `min_distinct_providers` differs from the active policy. Those `or_liquid_*` names MUST NOT appear on published feed JSON at FeedSchema-A.

AC-MKT-4 (`SPEC-023-R008`, credits): for `$0.08/M` liquid completion, undercut 0.20, `usd_per_million_credits=1.0`, proposal `completion_rate_per_mtok = 64000`. Prompt uses the same mint. Cache-hit = `floor(prompt × 0.25)` unless policy names another `cache_hit_fraction`. No `$0.027` overlay. `coding_specialist` does not change the undercut on this cut.

AC-MKT-5 (`SPEC-023-R008`, proposal demand fields): every recommendable demand **proposal** row carries `or_completion_tokens_30d` (sourced from the OpenRouter `rankings-daily` `total_tokens` field, the sole per-model 30-day volume OpenRouter publishes) and `or_requests_30d` as integers (`0` allowed). `or_requests_30d` is informational and MUST be `0` when the ranking source exposes no per-model request count (it does not today); it is never a scoring input. Published FeedSchema-A demand-rank bytes do **not** contain those keys or `source_snapshot`.

AC-MKT-6 (`SPEC-023-R008`, recompute bind): `catalog-release` fails closed unless it recomputes both proposals from snapshot+policy+engine **bytes** and the three credit fields plus Score-A `demand_weight` match (v0.22.57: and every recommendable demand row's `rank`). The unpublished `market-peg-bind.json` (`macprovider.market-peg-bind.v1`) is present, closed, and `engine_sha256` matches the executed engine. A published `release.json` or v3 ledger row that gains bind fields fails generation.

AC-MKT-7 (`SPEC-023-R008`, Score-B 16 GB, FeedSchema-B only): this AC applies only after FeedSchema-B publishes `or_completion_tokens_30d`. Fixture tokens 67000000 / 6100000000 / 1300000000, completion credits 264000 / 64000 / 64000, TPS 38 / 17 / 8 for 3B / Llama 8B / Qwen3-8B, all three eligible: Score-B `recommended_model` is Llama 3.1 8B. 8 GB fixture with only 3B eligible: 3B. Score-B MUST NOT run against FeedSchema-A bytes. This AC does **not** claim Score-A picks 8B.

AC-MKT-8 (`SPEC-023-R008`, no live OR, no Malibu circular demand): CLI/installer never call OpenRouter. A market-pegged `catalog-release` rejects `source=macprovider_buyer_supply_deficit_v1` and rejects demand rows whose token fields were copied from coordinator served-token stats.

AC-MKT-9 (`SPEC-023-R008`, FeedSchema-A): a signed published `rate-card.json` or `demand-rank.json` carrying `source_snapshot` or `or_*` before the bridge CLI+coordinator parser+previous-stable gate fails generation. A v0.10.3 `decodeDemandRank` / `decodeRateCard` of the first market-pegged **published** bytes succeeds.

AC-MKT-10 (`SPEC-023-R008`, no class fallback): a market-pegged cut that materialises any recommendable row from `classes` instead of the proposal fails generation. v0.22.25: a §3.3.2 rule 3 class-priced key is the exception, and its published row MUST equal its class's rate-card-source rates (its `operator_rates` when the entry carries them) and, when the release binds an artifact feed, its policy `rate_class` MUST equal its artifact-feed `rate_class`, or generation fails.

AC-MKT-11 (`SPEC-023-R008`, MoneyTable-A parity): extra or missing yaml per-model keys vs the published feed, or a three-credit disagreement, fails generation.

AC-MKT-12 (`SPEC-023-R008`, retain-on-absence repealed): a mapped key absent from the top-50 cohort is fetched outside the cohort and priced (rule 3); it never keeps the previous `$0.027` row silently. (v0.22.56) A schema-7 snapshot that neither carries a mapped key as a row nor names it in `mapped_models_not_listed` fails validation. A named unlisted or illiquid key is a `held` entry at its exact current rate, which rule 2 checks against the published row and, given the previous release, against that release's row; a hand-edited held rate fails ingest.

AC-MKT-13 (`SPEC-023-R008`, default minima): mapped completions `{64000, 136000}` ⇒ published `default.completion_rate_per_mtok == 64000` and default prompt/cache-hit equal that same min-completion row's prompt/cache-hit. `1000000` default completion fails. MoneyTable-A yaml `default` must byte-equal the signed-feed `default`.

AC-MKT-14 (`SPEC-023-R008`, operator pin): with pin `47500/665000/11875` and the 2026-09-30 market (Darkbloom `$0.05/$0.70`, liquid or not, plus nine liquid quotes) the proposal publishes exactly the pin, `$0.0475`/`$0.665` per MTok. An unflagged row is unchanged.

AC-MKT-15 (`SPEC-023-R008`, advisory hold): a listing at or below the pin on either axis, active or inactive, a `$0` axis listing, or a rule-5 mint below the pin holds only the listed row (`held` at its current rate since v0.22.56, reason names the listing or the mint) while every other row is proposed. An active dumper, an inactive calibrated dumper, two sybil identities, a sybil-steered lower median, or a coherently rewritten snapshot yields either exactly the pin or a hold, never another price.

AC-MKT-16 (`SPEC-023-R008`, own-provider exclusion): an `excluded_provider_names` endpoint at any price and activity changes no proposed rate in `compute`; own listing plus one competitor is illiquid in `compute` and unpriced in `propose`. A snapshot whose liquid cohort holds an excluded provider fails validation.

AC-MKT-17 (`SPEC-023-R008`, evidence and inputs): `listing_evidence` with unknown fields, non-canonical order, or an excluded provider in `listings` fails `validate_snapshot`; a snapshot without it, or with exclusions different from the policy, is not priced under a policy with `openrouter_listing`. Decimal strings such as `1e-1000000`, `1e9999999`, over 64 characters, or over 40 digits are rejected before arithmetic. A pin that is not an exact object, lacks evidence, has non-positive credits, or a cache-hit other than `floor(prompt × cache_hit_fraction)`, and a legacy policy carrying `openrouter_listed`, fail policy validation.

AC-MKT-18 (`SPEC-023-R008`, thin markets and held demand, v0.22.57): a mapped key outside the cohort with 2 distinct liquid providers is a `held` entry at its exact current rate even when the policy quorum is 2; with 3 it is priced; a cohort key with 2 is priced. Every held key and every recommendable derived key has demand `rank: null` and `demand_weight == min(current weight, weight of the lowest-ranked cohort key)`; a published feed with two rows at the same non-null rank fails validation; a demand row whose `demand_weight` or `rank` differs from the replayed proposal fails ingest. `verify --market-peg-dir <dir> --previous-release-dir <dir>` replays the peg and checks held rows against the previous release; `verify` without the previous release prints a NOTICE; a market-pegged `generate` after an artifact-bound release without `--previous-release-dir` fails.

AC-CAT-21 (`SPEC-023-R006`, intake decisions are reconstructible from the release record): A release that admits a key to `listed` or promotes a key to `recommendable` commits an `intake-decision.json` (§16.8, `schema_version: "macprovider.intake-decision.v1"`) whose lowercase 64-hex digest is recorded as `intake_decision_sha256` in that release's §3.7.8 ledger row; a release that changes a row's tier without a committed manifest, or whose ledger row records a digest that does not match the committed bytes, fails closed at generation. The manifest is closed at every level: an unknown key, a missing key, or a wrong-typed value at the top level, inside `thresholds`, inside a `decisions` element, or inside its `signals` object fails the release closed. `thresholds` contains every §16.4 knob at the value in force for the release, with no omissions and no additions. `decisions` contains exactly one entry per added or promoted key and none for any other key, each recording the evaluated signal values with the authenticated source snapshot digests they were read from, an absent signal as `null` with a closed `*_absent_reason`, the observation window bounds and `as_of` timestamp, the per-signal suppression state, the selected `admission_clause` and `fit_clause`, `coldstart_slot_used`, `listed_since` (non-null exactly for `promote_recommendable`; **[v0.22.61]** `admit_recommendable` carries both the admission fields and the `promotion` object), and the `operator_decision` and `operator_role`. A manifest that names a suppressed signal as its `admission_clause`, that sets `coldstart_slot_used` on more entries than `INTAKE_COLDSTART_SLOTS`, or whose observation window ends more than one §16.5 cadence period before `as_of` fails closed. The manifest carries no provider id, pseudonym, hardware fingerprint, buyer account, API key, IP address, raw principal identifier, or §16.2(a) item-7 principal token in any field, hashed or otherwise. Given the manifest, its ledger-recorded digest, the release's signed feeds, and the retained intake audit store responses (rule 9), an auditor with access to the private intake audit store re-evaluates the §16.3 rule for every changed key and reaches the same verdict without re-running the generator. **[v0.10.4]** The test set MUST also cover rule 9 and the fixed floor: a recorded `*_source_sha256` that does not equal the retained file's digest fails closed; a retained source file the manifest does not cite fails closed; a missing audit store fails closed; a source whose `k_anonymity_min` is not 3, or a manifest `INTAKE_K_ANONYMITY_MIN` other than 3, fails closed; a manifest `thresholds` value that differs from the selected window's `parameters` fails closed; a source file with an unknown key fails closed; a recorded `distinct_provider_offer_count`, `fleet_fit_fraction_ppm`, or `unmatched_model_request_count` that the committed bytes do not reproduce fails closed; a non-null unmatched signal whose window is open, incomplete, or not the latest complete window fails closed; `unmatched_model_request_suppressed: true` fails closed against a `macprovider.stats-intake.v1` source; a null signal with a null digest whose reason is neither `spec017_amendment_not_landed` nor `source_unavailable` fails closed; and a manifest whose per-signal windows disagree with the committed sources, or whose `observation_window_*` envelope is not the min/max of them, fails closed. The test set MUST also cover: an `admit_listed` entry with a `null` `openrouter_demand_rank`, `distinct_provider_offer_count`, and `fleet_fit_fraction_ppm` each carrying its own non-null `*_absent_reason` (accepted); the same entry with a `null` signal and a `null` `*_absent_reason` (fails closed); a non-null signal with a non-null `*_absent_reason` (fails closed); and one `promote_recommendable` entry with `signals`, `admission_clause`, and `fit_clause` `null` and a complete `promotion` object (accepted) versus the same entry carrying an `admission_clause` value or a `null` `promotion` (fails closed). **[v0.22.25]** The test set MUST also cover: a `promotion` object carrying the removed `listed_days_elapsed` (fails closed); and a `thresholds` object carrying the removed `INTAKE_MIN_LISTED_DAYS` (fails closed). **[v0.22.61]** The test set MUST also cover: an `admit_recommendable` entry with a complete admission record and a complete `promotion` object for a key absent from the previous release or `candidate` in it (accepted); the same entry for a key `blocked` in the previous release (fails closed); the same entry without its admission half or without its `promotion` (fails closed); a `promote_recommendable` entry for a key absent from the previous release (fails closed); and an `admit_recommendable` entry for a key `listed` in the previous release (fails closed).

AC-CAT-22 (`SPEC-023-R010`, row-continuity admission): With current release C
and older signed release A, a provider whose hello carries A's complete catalog
envelope is admitted without restart when an authenticated row-continuity evidence
source proves A's selected row for the provider's `model_id`, C resolves that
same model to an equal `catalog_row_identity`, and A's selected row is
`PolicyEquivalent` to C's row. The provider's admission mode records that it was
admitted by row continuity, diagnostics preserve A's release ID and full catalog
body digest, and the hello ack still advertises C as current so the provider can
refresh opportunistically. The negative matrix MUST cover: missing any hello
catalog field; no authenticated evidence for A; tombstoned A; signer/key lineage
mismatch; current row absent; row identity mismatch; policy mismatch in
`min_ram_gb`, `runtime_status`, `draft_candidates`, or `workload_profiles`;
artifact-derived identity requested without authenticated artifact evidence for
A; and an implementation that finds A only by walking arbitrary `releases/`
directories. Every negative case fails closed as catalog-incompatible, or the
more specific already-defined hard-close reason, and does not fall back to
buyer-routable admission. A CLI baked-catalog hello for A is accepted by the same
positive rule when row-continuity evidence proves equivalence and is reported as
baked fallback / refresh recommended, not as hostile unknown catalog state.

AC-CAT-23 (`SPEC-023-R013`, retained-window rule): With `current` = X and window
`[A, B, C]`, activating Y writes `[X, A, B]`; activating X again leaves the file
byte-for-byte unchanged; activating A writes `[X, B, C]` (incoming dropped,
order kept); a duplicate entry is written once. A write whose expected `current`
differs from the live one, a symlinked file, root, or ancestor, a group-writable
ancestor, a wrongly owned file, a four-entry existing window, or a malformed
entry is refused with no change. Output of the shared writer is accepted by the
coordinator's previous-release loader. The host updater writes through the same
rule and its rollback restores the exact prior multi-line window. No other
`.previous-target` writer exists in deploy, renewal, or updater code.

AC-CAT-24 (`SPEC-023-R014`, runtime-only deploy): A tag whose release equals
live modulo renewal restamp is `equivalent` and the deploy leaves `current` and
the window untouched; a tag whose Tier-2 expires later than live's is not
`equivalent`; a live release whose content reconstructs a tag ledger row,
including a renewed id not in the ledger, is `descends`; a live release outside
the tag ledger, or a renewed live release with changed content, is `regression`
and aborts before mutation unless an override reason is supplied and logged.
Malformed inputs fail closed.

AC-CAT-25 (`SPEC-023-R015`, activation coverage): A provider advertising a
release that stays `current`, in the window, or a same-version restamp is
covered; a provider on a release the activation drops, or on a known release id
with a different candidate sha, is uncovered. An uncovered pair, a missing or
malformed `/poolz`, or an unloadable window entry refuses a catalog activation
unless an override is logged. A freshness renewal with the same uncovered pair
publishes, raises a warning, and appends a `renewal_coverage_loss` record; a
provider parked on one release is uncovered on the fourth renewal. A
CLI with advisory static-feed age (SPEC-023 v0.22.15) is not uncovered by crossing 30
days; renewals are on demand since v0.22.22.

AC-CAT-26 (`SPEC-023-R016`, renewal continuity): A renewal whose only
differences are the stripped restamp fields passes. A renewal that changes any
Tier-2 model entry, or any byte of `trusted-keys.json`, is refused before
mutation and names the file; the under-lock recheck on the host runs the same
shipped implementation.

AC-CAT-27 (`SPEC-023-R017`, catalog-content lane): A non-pricing content change
committed on `origin/main` whose live predecessor is in the ledger is
`catalog-content`. Each of: an unsigned change, a policy, signer, or keyring
change, a rate-card globals change or `default` removal (v0.18.0; a rows-only
rate-card change is AC-CAT-28), a stale or future candidate feed, an unknown
predecessor, a serving-closure failure, a commit off `origin/main`, bytes
differing from the commit, an extra uncommitted file, or a commit lacking the
ledger or exclusion list yields its named lane and no activation. A release the
running binary's validator rejects, including an unloadable retained entry, is
NO_GO. A renewal or deploy attempted while the lane holds the lease is refused.
Each evidence failure (a)–(e) and a rejected post-rollback SIGHUP drive the
rollback path, and a failed release is retained only under rule 6.
**[v0.22.26]** A newly buyer-serving model that no connected provider serves
at preflight and under the lease yields a GO verdict listing it in
`buyer_serving_e2e_owed`; the same release with a connected provider serving
that model (by hash, model id, or candidate key) is NO_GO on (e), and one that
starts serving it between preflight and the lease stops the deploy before any
mutation.

For the native-binding assembly exception, a reviewed recipe reproduced from
its exact committed inputs and an independently verified signed CLI identity
passes only when every emitted member matches byte-for-byte and the selected
publication phase's gates pass. A modified recipe, predecessor, ledger,
exclusion list, undeclared member or identity substitution, unrelated content
change, failed signature, or mismatched regenerated byte is refused before
mutation. An acceptance candidate cannot expand a greedy tuple's request
scope; an expanded sampled GLM bundle without its final tag/recommendation,
R005 proof or formal R015 matrix/sustained proof is
refused. These cases retain the same rollback and evidence obligations.

AC-CAT-28 (`SPEC-023-R019`, pricing through the content lane): A committed
release changing only row credits, adding a row, or removing a non-`default`
row is `catalog-content` with a `pricing` object; removing `default` is
`invalid-release`; a `usd_per_million_credits`, `provider_share_bps`, or
`global_multiplier_ppm` change is `pricing-globals`; a `policy_version` or
schema change is `full-provider-app`; a removal that moves a served model onto
`default`, or an added row that captures a served model other than its own
key moving off `default` (v0.18.1), is
`pricing-unacked-move` unless acknowledged in the reviewed file; an added row
whose only capture is its own key is `catalog-content` with no
acknowledgement; a commit
block whose rows differ from the signed rows is refused. The splice refuses
every rule-5 malformation and preserves bytes outside the block; the
base-equivalence proof rejects any non-rate-card node, tag, style, or order
change and accepts comment-only differences. Parity mismatch, a missing or
mismatched acknowledgement digest, foreign recovery state, an unknown
installed-writer hash, or yaml or overlay moved under the lock refuses with
no bytes changed. A rejected SIGHUP, a half-applied reload, an evidence
(a)–(d) failure, and an interrupt in each phase restore yaml, `current`, and
window together with a record equal to the prior; a gateway that has not
converged only alerts; lease loss keeps the journal and recovery restores it;
a crash or reboot at every journal write, fsync, rename, or signal ends with
either no journal and nothing mutated or the exact prior state restored, and
`restored-unverified` finalizes only on a matching boot record. Every writer
refuses while a journal exists.


## 12. oMLX-seeded provisional catalog gates


oMLX community benchmark data is self-reported and unattested. It MAY inform
the starting advisory `bench_gate.min_sustained_tps` of a non-default candidate
catalog row only when the row remains provisional. It MUST NOT set or hold the
`bench_gate` of a `recommendable` row, raise a gate whose provenance is verified
provider/local evidence, hard-block a provider, or serve as the sole (or partial)
evidence for promotion to `recommendable`. Because the advisory `bench_gate` is
never an admission veto, SPEC-032's hello-gate no longer hard-gates admission on
`bench_gate.min_sustained_tps`/`max_4k_ttft_ms` (SPEC-032 FR-HG3/FR-HG4); a hard
performance admission gate is a separate field backed by verified-provider
evidence.

An oMLX-seeded row MUST use `bench_gate.provenance.source == "omlx_seeded"` and
MUST include `bench_gate.gate_seed` per §3.2. oMLX-seeded rows MAY appear only
with `runtime_status` equal to `candidate` or `listed`; they MUST NOT appear with
`runtime_status == "recommendable"`.

An oMLX-seeded `min_sustained_tps` MUST be derived from the filtered oMLX
distribution, not copied directly from board TG. The relationship is binding
(a mismatch is a catalog-integrity failure, §3.2):

```text
min_sustained_tps == max(8, floor(board_p25_tg * engine_delta_applied * 0.90))
```

where `board_p25_tg` is the filtered 4k-context, matching-quantization p25
generation (decode) throughput of the target normalized cell after duplicate
and outlier handling, and `engine_delta_applied` is the row's
`gate_seed.engine_delta_applied` (the current tracked stable oMLX release's
macprovider runtime delta). The date-window reference point for the filter
below is the row's `gate_seed.seeded_at`.

`RESEARCH_231`'s "never below 75% of local median when local bench exists"
clause is intentionally not carried into this formula: an oMLX-seeded row
by definition has no qualifying local or verified-provider benchmark for
that model/hardware bucket yet (§3.2, §5) — if one existed, the row would
not need an oMLX seed. The clause is preserved as a candidate v0.2 input if
a future workflow ever re-seeds a row that already has partial local
evidence.

The seed is usable only when at least `K = 10` oMLX **observations** remain
within the target normalized chip/RAM/model/quant/context cell after duplicate
collapse and outlier trimming (`gate_seed.observations_used_n >= K`); `K` is an
intra-cell observation count, not a count of distinct cells. Observations used
for the seed MUST be 4k-context, matching-quantization observations, dated
within 120 days of `gate_seed.seeded_at`, and dated on or after 2026-05-01.
Name-only aliases, community merges, and non-matching artifacts MUST NOT seed a
gate. A seed whose `seeded_at` or board snapshot is older than the 120-day
freshness window is stale: the row is ineligible and MUST be re-seeded from a
fresh oMLX snapshot rather than remaining provisional indefinitely (§3.2).

`engine_delta` MUST reflect the current tracked stable oMLX release and the
macprovider runtime delta. `.dev` oMLX board releases MUST NOT be used as seed
authority. If MTP or speculative-decode rows are present, the seed MUST use
non-accelerated rows or explicitly discount accelerated rows; undiscounted
accelerated rows MUST NOT seed a gate.

`max_4k_ttft_ms` MUST NOT be tightened from oMLX PP/prefill proxy data. A seeded
row may inherit an existing conservative TTFT value or leave TTFT unset for
advisory warning only until verified provider autotune supplies measured TTFT.

Promotion from `listed` to `recommendable` depends solely on at least `N = 3`
verified provider autotune measurements on eligible hardware. The oMLX seed is
NEVER the pass/fail criterion for promotion and is NEVER an input to the
promoted gate: the promoted `min_sustained_tps` (and any `max_4k_ttft_ms`) is
recomputed solely from those `N` verified provider measurements. On promotion,
the operator MUST recompute the advisory gate from the verified provider
measurements alone, set `bench_gate.provenance.source` to
`verified_provider_matrix` (§3.2), and remove `bench_gate.gate_seed`. The oMLX
seed is discarded at promotion.

**Promotion is PROHIBITED until the Stage-2 evidence-record mechanism exists
(fail-closed deferral).** The concrete evidence-record binding the `N` verified
measurements — signed immutable per-measurement references plus deterministic
aggregation of those measurements — is deferred to a later stage. Until that
mechanism exists, a promotion cannot be verifiably proven backed by the `N`
measurements, so promotion MUST NOT be performed: the transition and its target
provenance (`verified_provider_matrix`) are fully specified here, but in Stage 1
the transition is inert and any attempted promotion fails closed (the row stays
`listed`). A row is promoted only once the Stage-2 mechanism can prove the `N`
verified measurements back the recomputed gate.

### 12.1 K/N threshold justification

The `RESEARCH_231` prompt asked for cells that are "statistically reliable enough" to inform catalog rows, and explicitly required conservative calibration: p25-based gate slack, uncertainty bands, and advisory-only treatment until macprovider repros the result. `RESEARCH_231`'s `n >= 10` is a per-cell sample-size threshold: a normalized chip/RAM/model/quant/context cell is percentile-reliable enough to seed a p25-based gate only once it holds at least 10 oMLX observations after duplicate collapse and outlier trimming. We adopt `K = 10` as exactly that minimum intra-cell observation count (`gate_seed.observations_used_n`); it is the number of observations required WITHIN the one target cell, not a requirement that 10 distinct cells exist or agree. A cell with fewer than 10 post-dedup/outlier observations does not clear the memo's percentile-reliability bar and MUST NOT seed a gate.

`N` serves a different purpose than `K`. Whereas `K` is the intra-cell sample size that makes a single oMLX cell's p25 statistically usable as a provisional seed, `N` counts repeated verified provider autotune measurements on eligible hardware before replacing provisional oMLX evidence with verified-provider evidence. The purpose of `N` is to reduce the likelihood that a single anomalous benchmark run (for example due to transient system load, thermal state, or other run-to-run variability) determines promotion of a catalog row.

### 12.2 Stage-1 forward-declaration & activation gate

The oMLX-seeded schema defined by this SPEC — `bench_gate.provenance.source ==
"omlx_seeded"`, the `bench_gate.gate_seed` object, and the
`verified_provider_matrix` provenance value — is **FORWARD-DECLARED** in Stage 1.
It defines the normative contract but is **NOT activated**: it MUST NOT be
emitted into any signed or served candidate catalog until the activation gate
below is satisfied. This is deliberate. The deployed coordinator Go feed
validators and CLI Swift strict decoders were built before this schema and
fail-close on unknown provenance/`gate_seed` shapes; publishing an `omlx_seeded`
row into a live signed catalog now would reproduce the #813
forward-incompatibility trap and fail-close the fleet (integrity failure on the
whole catalog, blocking autoupdate and coordinator join).

**Activation gate — all of the following are required before any `omlx_seeded`
row may appear in a signed or served candidate catalog:**

(a) **Forward-compat across every consumer.** Every catalog consumer — the
coordinator Go feed validators AND the CLI Swift strict decoders — accepts the
new schema (`omlx_seeded`, `gate_seed`, `verified_provider_matrix`) without
integrity failure.

(b) **Stage-2 enforcement has shipped.** The following are normative Stage-2
requirements the implementation MUST satisfy (they cross-reference the r3 audit's
implementation findings; none is implemented by this docs-only amendment):

  (i) **Admission-identity excludes advisory fields.** Coordinator admission
  identity / verified-evidence match MUST NOT include the advisory
  `bench_gate.min_sustained_tps` / `max_4k_ttft_ms`, `bench_gate.provenance`, or
  `bench_gate.gate_seed`; a separate admission identity (SPEC-032 FR-HG3/FR-HG4,
  §5) is enforced instead, so unattested oMLX data can never hard-block a
  provider.

  (ii) **Network-connected PAID providers are `recommendable`-only.** The
  coordinator enforces `runtime_status == "recommendable"` for paid or default
  buyer routing; provisional rows are never a paid default and never
  buyer-routable for paid traffic. **[amended v0.10.0]** The scope of that
  prohibition now differs by tier, because §3.2 makes `listed` the cheap intake
  tier:

  - A `candidate` row and every `omlx_seeded` row — at any `runtime_status` —
    remain **local-only and never buyer-routable at all**: no paid routing, no
    default routing, no SPEC-047 sandbox probe, and no
    `network_visible_unpriced` visibility. The Stage-1 prohibition on promoting
    an `omlx_seeded` row is unchanged.
  - A `listed` row that is not `omlx_seeded` is prohibited from **paid and
    default buyer routing only**. It MAY reach SPEC-047 `sandbox_probe_only`
    and `network_visible_unpriced`, and it MAY be `catalog_matched` against a
    `verified` artifact, exactly as the §3.2 ladder and §16.3 state. It MUST
    NOT reach `catalog_priced` or `settlement_capable`, carries no earning
    claim, and is never selected as `recommended_model`.

  Nothing here relaxes the Stage-1 oMLX gate: `omlx_seeded` provenance keeps the
  stricter, local-only rule regardless of tier.

  (iii) **Row-scoped quarantine (§12.3).** An invalid `omlx_seeded` row is
  row-scoped quarantined and MUST NOT cause whole-catalog decode/integrity
  failure, block coordinator join, or affect SPEC-032 admission.

  (iv) **Evidence-bound promotion.** `verified_provider_matrix` promotion is
  bound to the Stage-2 verified-evidence-record mechanism (signed immutable
  per-measurement references + deterministic aggregation, §5/§12); until it
  exists the value is reserved and inert.

  (v) **Immutable provenance lineage.** Every catalog row carries an immutable
  provenance lineage such that a row ever derived from oMLX data retains that
  lineage regardless of its current `provenance.source` label. A lineage-marked
  row may transition ONLY to evidence-bound `verified_provider_matrix` (never to
  `policy`, `measured_single_host`, or any other label that would erase the oMLX
  origin). This makes the authoring-process prohibition below detectable
  post-activation by tooling, not merely a process promise.

**No-oMLX-derivation gate (broadened — closes provenance-erasure laundering).**
Before the activation gate is satisfied, NO catalog row may be DERIVED from oMLX
data in ANY form. This is broader than banning the `omlx_seeded` schema: a
catalog author MUST NOT ingest or derive any field value (a `min_sustained_tps`,
a `min_ram_gb`, a tier, or anything else) from oMLX community data into a signed
or served catalog — not as an `omlx_seeded` row, and not laundered into a
`policy` / `measured_single_host` / any other provenance label with the
`omlx_seeded` marker and `gate_seed` stripped. All oMLX restrictions in this SPEC
key off the oMLX-derived nature of a value, not merely off the current
`provenance.source` string; stripping the label does not launder the value out
of scope. This is an authoring-process prohibition consistent with the
signer-trust model: the operator who signs the catalog attests that no row in it
was derived from oMLX data before activation (AC-OMLX-16).

Until the gate is satisfied, a signed or served candidate catalog MUST NOT
contain any `omlx_seeded` row NOR any row derived from oMLX data under any other
label. Publishing or serving such a row before the gate is a **release-process
violation**. This is the Stage-1 safety boundary (AC-OMLX-11 / AC-OMLX-16): the
contract is fully specified so Stage-2 can build to it, while the live fleet sees
no schema change and cannot be fail-closed by it.

### 12.3 Quarantine, phase-qualified by activation

The handling of an `omlx_seeded` row splits on the §12.2 activation state, and
the two phases MUST NOT be conflated:

**PRE-activation (the gate).** No consumer supports the oMLX schema yet, so ANY
`omlx_seeded` row (or `gate_seed` / `verified_provider_matrix` value) present in a
signed or served catalog is globally rejected and fail-closed — it is a
whole-catalog integrity failure (`candidate_catalog_integrity_failure`) that
blocks paid recommendation and coordinator join, exactly as §3.5 and AC-6 already
require for unknown/invalid schema. This IS the activation gate: an oMLX schema
must never reach the pre-activation fleet, and if one does, fail-closed rejection
is correct. (This is also why the gate forbids emitting such rows at all, §12.2.)

**POST-activation (row-scoped quarantine).** Once activated (§12.2) every consumer
decodes the oMLX schema successfully. A semantically-invalid `omlx_seeded` row
(any §3.2 catalog-integrity failure: malformed/incomplete `gate_seed`,
seed-formula mismatch, `.dev` board, undiscounted acceleration, cross-cell
observations, stale-beyond-window seed, or a mis-bound `target_cell`) then
decodes SUCCESSFULLY at the whole-catalog level and MUST be **row-scoped
quarantined**: that single row alone is excluded from download, benchmark, donor
selection, and recommendation, and MUST NOT be emitted as an active row. A single
invalid oMLX row MUST NOT cause a whole-catalog decode or integrity failure, MUST
NOT block coordinator join, and MUST NOT affect any provider's SPEC-032
verified-hardware admission.

This reconciles with the §3.5 static-feed integrity contract and AC-6:
whole-catalog admission failure (`candidate_catalog_integrity_failure`, blocking
paid recommendation and coordinator join) remains reserved for **signature
failure, global-schema failure, a non-oMLX-row integrity failure, or (pre-activation
only) the mere presence of the not-yet-supported oMLX schema**. Post-activation, a
single malformed `omlx_seeded` row is row-scoped-quarantined, never fleet-blocking.
(The post-activation row-scoped-quarantine enforcement is Stage-2 prerequisite
§12.2(b)(iii); this subsection is the normative obligation it must satisfy.)

### 12.4 Field-laundering prohibition, reserved provenance & seed↔row binding

**Field-laundering prohibition.** oMLX data MAY seed ONLY
`bench_gate.min_sustained_tps` (together with its `bench_gate.gate_seed`
metadata). It MUST NOT create or change `min_ram_gb`, `min_bandwidth_tier`,
`runtime_status`, model identity (`model_key`, `model_revision`, `model_sha256`),
demand-rank fields, rate-card / pricing fields, or ANY admission/routing field.
This is load-bearing: an oMLX-derived `min_ram_gb`, for example, would flow into
SPEC-032's capacity ceiling and let `autotune_model_cap_exceeded` hard-block a
provider on unattested community data — exactly the invariant violation this
prohibition forecloses (AC-OMLX-13).

**`verified_provider_matrix` reserved in Stage 1.** No catalog row may carry
`bench_gate.provenance.source == "verified_provider_matrix"` yet, because the
Stage-2 evidence binding that justifies it does not exist. Any newly created or
modified catalog row using that provenance value MUST be rejected at catalog
authoring, lint, and signing (AC-OMLX-12). The value is inert until Stage-2
evidence binding ships; it closes the provenance-laundering path at the
schema/signing layer, not merely in prose.

**Seed↔row binding.** `bench_gate.gate_seed.target_cell.model_key` MUST equal the
enclosing catalog row's normalized `model_key`, and the cell's model / quant /
context MUST be consistent with the row's own model identity. A `gate_seed`
whose `target_cell` targets a different model than the row that carries it is a
catalog-integrity failure (AC-OMLX-14).

Therefore `N = 3` is adopted as a conservative verification policy rather than a value derived from the oMLX dataset. One run cannot distinguish a repeatable result from a transient outlier, while two runs provide no tie-break when they disagree. Three independent verified provider autotune measurements provide a majority-consistency check before promotion while keeping verification operationally practical.

### 12.5 Native-MTP admission sidecar (SPEC-023-R024)

Native-MTP catalog eligibility is carried only by a detached, signed sidecar
whose decoded top-level object is the exact closed set below. It is not a
provider assertion and does not modify the existing candidate/artifact feed
schema.

```text
schema_version = "macprovider.native-mtp-admission.v1"
release_id: 1..128 printable non-space ASCII bytes (0x21-0x7e), equal to release.json version
issued_at: RFC3339 UTC seconds
expires_at: RFC3339 UTC seconds; issued_at < expires_at (structural only, v0.22.20)
signer_key_id: 1..128 printable non-space ASCII bytes (0x21-0x7e)
challenge_bank_signer_key_id: 1..128 printable non-space ASCII bytes (0x21-0x7e)
revocation_signer_key_id: 1..128 printable non-space ASCII bytes (0x21-0x7e)
entries: array[1..256]
```

`expires_at` is structural only (v0.22.20, #1938). The provider MUST NOT
reject or disable an admission because the wall clock has passed it, and MUST
NOT bound the `issued_at`..`expires_at` window. A signed admission keeps
authorizing its tuples until a superseding release replaces it, the emergency
revocation feed below revokes a tuple, or emergency-off is set. Signers and the
coordinator still keep the window at 90 days or less while CLIs that predate
v0.22.20 (which enforce `expires_at > now` and the 90-day bound) remain in the
fleet. With the scheduled renewal retired (v0.22.22), an operator re-signs the
admission on demand before its `expires_at` only if such CLIs still serve
native MTP then.

Every entry is the exact closed object below. `sha256` means lowercase 64-hex;
`short_string` means 1..128 UTF-8 bytes with no control character; integers are
unsigned JSON integers and never floats.

| Field | Type / closed rule |
|---|---|
| `model_key`, `artifact_id` | existing SPEC-023 grammars |
| `hash_algorithm` | exactly `"macprovider.snapshot-manifest.v1"`, the §3.7.4 `mlx_safetensors` algorithm of the bound artifact-feed member; `artifact_hash` is that member's `hash` |
| `artifact_hash`, `artifact_manifest_sha256`, `tokenizer_sha256` | `sha256`; `tokenizer_sha256` MUST equal the tokenizer digest in the signed artifact projection manifest, or the entry fails closed |
| `decode_path` | exactly `"native_mtp"` |
| `mtp_manifest_sha256` | `sha256` |
| `mtp_family_adapter`, `mtp_state_class` | `short_string` |
| `mtp_head_count` | integer `1..16` |
| `proposal_depth` | integer `1..6`: a native verification row carries `proposal_depth + 1` target tokens and MUST stay inside the SPEC-048 fused MoE envelope of seven tokens per row |
| `complete_window_bytes_by_depth` | exact array length `proposal_depth + 1`, indexed by proposal depth `0...proposal_depth`; every value is a positive JSON integer no larger than the consumer `Int.max`, values are monotonically nondecreasing, and the last value multiplied by `qualified_slots` MUST fit without integer overflow |
| `runtime_revision`, `provider_revision` | `short_string` |
| `source_commit` | full lowercase SHA-1 Git object id, exactly 40 hex characters (a SHA-256 object-format repository needs a consumer amendment first) |
| `reproducible_build_sha256` | `sha256` |
| `live_executable_cdhash` | exact lowercase 40-hex Mach-O CodeDirectory CDHash of the signed executable that qualified this tuple; recorded provenance only (v0.22.13) |
| `decode_path_digest`, `metallib_sha256` | optional, both or neither (v0.22.30): `sha256` of the SPEC-048-R013 decode-path manifest digest and of the Metal library the tuple qualified on. Recorded provenance only (v0.22.40, SPEC-048 0.1.81): an entry matching this Mac on them (with `runtime_revision`, `hardware_class`, `ram_bytes`, `qualified_slots`) is preferred, otherwise the model-keyed entry is used; a mismatch never refuses native MTP. The SPEC-048-R016 on-device self-check decides |
| `cache_state_classes` | sorted unique array `1..16`; every element is an `mtp_state_class` value (`stageable_rewindable` or `hybrid_stageable_rewindable`) and the array MUST contain the entry's `mtp_state_class`, which the runtime matches against the loaded model |
| `hardware_class` | lowercase ASCII matching `^[a-z0-9][a-z0-9-]{0,63}$`, the canonical form of the host chip name |
| `ram_bytes` | exact physical RAM integer `> 0`, not a minimum |
| `qualified_slots` | integer `2..8`, exact admitted slot count |
| `max_native_active_rows` | integer `1..8`, no larger than `qualified_slots`; the SPEC-048-R007 load bound above which the tuple serves ordinary decode |
| `max_prompt_tokens` | integer `1..1048576`; the SPEC-048-R004 prompt bound, in target-tokenizer tokens after chat templating, above which an otherwise eligible request selects ordinary |
| `request_feature_profile` | exactly `"native_mtp_greedy_text_v1"` (greedy rows only) or `"native_mtp_sampled_text_v1"` (greedy rows plus SPEC-048-R004 sampled rows verified by SPEC-048-R005 target-sample exact match) |
| `decrease_threshold_ppm`, `increase_threshold_ppm` | integers `0..1000000`, strictly increasing |
| `max_verification_positions_per_committed_milli` | integer `1000..4000` |
| `throughput_delta_ppm` | signed integer result from the frozen R015 cell for this exact tuple |
| `benchmark_policy_sha256` | `sha256` |
| `challenge_bank_sha256` | `sha256` of the release-bound SPEC-031-R033 challenge bank |
| `fit_evidence_sha256`, `quality_evidence_sha256`, `correctness_evidence_sha256`, `state_rollback_evidence_sha256`, `batch_evidence_sha256`, `performance_evidence_sha256`, `security_negative_evidence_sha256` | `sha256` of immutable canonical evidence bytes |
| `quantization` | closed object below |
| `ordinary_baseline` | closed object below |

`quantization` is exactly `{kind, packed_data_dtype, packed_layout,
scale_dtype, scale_layout, block_size_elements, alignment_bytes, padding_rule,
unquantized_exceptions, per_layer_exceptions,
representation_manifest_sha256}`. `kind` is `base`, `mlx_mxfp8`, `mlx_affine`, or
`mlx_mxfp4_mxfp8`. `packed_data_dtype` is `none|uint8|uint32`; `packed_layout` is
`none|mlx_array_native_v1`; `scale_dtype` is
`none|float16|float32|bfloat16|uint8`; `scale_layout` is `none|per_block`;
`block_size_elements` is null or integer `1..1024`; `alignment_bytes` is null
or a power of two `1..4096`; `padding_rule` is
`none|zero_pad_to_alignment`; and the manifest is a lowercase `sha256`.

Each exceptions field is sorted bytewise, unique, and contains at most 1024
entries (v0.22.27; 256 before). Every entry is exactly `target/<module>` or `mtp/<module>` and the
full prefixed entry is 1..128 printable ASCII bytes; `<module>` is the exact
config module key, which SPEC-048-R002 requires to be the pinned loader's
post-sanitize module path (a standalone drafter key therefore carries its
`mtp.` prefix), and contains no slash. This grammar applies to every
quantization kind. The
`per_layer_exceptions` array names every per-module quantization override in
the target and MTP configs; override widths are `4`, `5`, `6`, or `8` bits
(v0.22.27; `4` or `8` before) and group sizes are `32`, `64`, or `128`. Any
other width fails closed. The `unquantized_exceptions` array names every
config entry whose value is exactly `false`. For `mlx_mxfp4_mxfp8`, it also
names loader-defined floating module exceptions (including head, embeddings,
compressor, router and Markov/confidence weights) which the observer verifies
as unpacked floating tensors. Consumers MUST fail closed above
the array bound, on unsorted or duplicate arrays, on an invalid prefix, or when
the arrays do not match the observed target/MTP artifacts.

`base` requires the three layout/dtype values `none`, numeric fields null,
`padding_rule=none`, empty exception arrays, and a
`representation_manifest_sha256` equal to SHA-256 of the canonical bytes
`{"mtp":{"dtype":"bfloat16"},"schema":"macprovider.native-mtp-representation.v1","target":{"dtype":"bfloat16"}}`,
recomputed by the consumer from target and MTP artifacts observed as
unquantized bfloat16 with no config overrides or `false` entries. `mlx_mxfp8` requires `uint8`,
`mlx_array_native_v1`, non-`none` scale fields, non-null numeric fields, and
passes the SPEC-048-R012 `1.01x` perplexity, one-point task, 5% fit-error, and
10% system-headroom bounds. `mlx_affine` requires `packed_data_dtype=uint32`,
`packed_layout=mlx_array_native_v1`, `scale_dtype=bfloat16`,
`scale_layout=per_block`, `block_size_elements` equal to the global group size
`32`, `64`, or `128`, `alignment_bytes=null`, and `padding_rule=none`. v0.1
admits only global width `4`, represented to the runtime as
`mlx_affine_4bit` for both target and MTP, except (v0.22.45) an entry whose
`mtp_family_adapter` is `gemma4_mtp_v1`: its `mlx_affine` names an MLX affine
8-bit target with no config overrides or `false` entries and the unquantized
bfloat16 assistant embedded in the target artifact (SPEC-048-R002),
represented as `mlx_affine_8bit` (target) and `bf16` (MTP). Its exception
arrays MUST be empty, and its representation manifest is the form below with
`"target":{"bits":8,"group_size":G,"overrides":{},"unquantized":[]}` and
`"mtp":{"dtype":"bfloat16"}`. Compressed-tensors FP8, TorchAO
FP8, GGUF, a name containing `FP8`, or another microscaling format is invalid.

`mlx_mxfp4_mxfp8` requires `packed_data_dtype=uint32`,
`packed_layout=mlx_array_native_v1`, `scale_dtype=uint8` (E8M0 block scales),
`scale_layout=per_block`, `block_size_elements=32`, `alignment_bytes=null`,
and `padding_rule=none`. SPEC-048-R002/R012 owns the exact DeepSeek DSpark
module mapping: MXFP4 routed experts and MXFP8 attention/shared/main
projections, with floating exceptions. The consumer recomputes its canonical
representation manifest and validates each header pair; config labels alone
are insufficient. Target-embedded MTP uses a shared-target marker rather than
duplicating weights in the representation. This exact vendor representation
adds no independent generic MXFP8 admission and changes no existing Qwen/GLM
entry. Signing requires the combined correctness, throughput, TTFT and memory
proof in SPEC-048; no pending evidence placeholder is releasable.

For `mlx_affine`, `representation_manifest_sha256` is SHA-256 of the UTF-8
bytes of the canonical representation manifest:

```json
{"mtp":{"bits":B,"group_size":G,"overrides":{"<module>":{"bits":b,"group_size":g}},"unquantized":["<module>"]},"schema":"macprovider.native-mtp-representation.v1","target":{"bits":B,"group_size":G,"overrides":{"<module>":{"bits":b,"group_size":g}},"unquantized":["<module>"]}}
```

The canonical form uses sorted object keys at every depth, no insignificant
whitespace, UTF-8 encoding, decimal JSON integers only, the exact schema string
shown above, the top-level key order `mtp`, `schema`, `target` as a consequence
of sorted keys, and
sorted unique `unquantized` arrays. `overrides` contains every config override
except entries set to `false`, keyed by the unprefixed module name and valued
as exactly `{bits,group_size}`. The global `{bits,group_size}` are the observed
global config values for the target or MTP artifact. Recomputing this canonical
manifest from the observed artifacts MUST produce the signed digest exactly.

`ordinary_baseline` is exactly `{decode_path, runtime_revision,
provider_revision, artifact_hash, qualified_slots, measurement_sha256,
aggregate_tps_milli}`: `decode_path` is `ordinary`, revisions are
`short_string`, hashes are `sha256`, slots equal the entry's slots, and
`aggregate_tps_milli` is a positive integer. This ordinary measurement is the
only one eligible to seed or raise ordinary throughput gates.

Entries are unique and sorted bytewise by `(model_key, artifact_id,
hardware_class, ram_bytes, qualified_slots, proposal_depth, quantization.kind)`.
Two entries with the same key are a global schema failure. The artifact fields
MUST equal one `verified` artifact-feed member and its candidate-catalog
release binding in this exact release; `declared` or `blocked` is ineligible.

**Canonical tuple identities.** Implementations MUST use the following two
domain-separated identities; the generic names `tuple_id`,
`native_mtp_tuple_digest`, and `runtime_tuple_digest` are forbidden in this
profile because they do not say which identity layer they bind.

1. `native_mtp_admission_tuple_sha256` is SHA-256 over the UTF-8 bytes
   `macprovider.native-mtp-admission-tuple.v1\n` followed by RFC 8785 JCS of
   the exact closed object `{schema_version,release_id,sidecar_sha256,entry}`.
   `schema_version` is exactly
   `macprovider.native-mtp-admission-tuple.v1`, `release_id` is the enclosing
   sidecar value, `sidecar_sha256` is SHA-256 of the exact authenticated
   sidecar JSON bytes before parsing normalization, and `entry` is the complete
   selected closed entry above with no field removed, renamed, or defaulted.
   The `entry.live_executable_cdhash` field is part of this canonical object:
   a sidecar omitting it or using uppercase/non-hex/wrong-length text MUST
   fail closed. `reproducible_build_sha256` remains the qualifying build's
   artifact byte digest and MUST NOT be substituted for the CodeDirectory
   CDHash. **[v0.22.13]** `provider_revision`, `source_commit`,
   `reproducible_build_sha256`, and `live_executable_cdhash` are recorded
   provenance of the qualifying build. A consumer MUST NOT compare them with
   the running provider CLI's source commit, build digest, or CDHash, and MUST
   NOT select or reject an entry on them; `runtime_revision` MUST still equal
   the running build's upstream MLX revision.
   The `entry.complete_window_bytes_by_depth` array and the
   `entry.max_native_active_rows` integer are likewise part of the
   canonical object; every indexed value MUST be encoded deterministically, with
   no defaulting from `proposal_depth` or runtime heuristics.
   This is the stable identity used by admission, evidence, revocation, and
   release records.
2. `native_mtp_runtime_tuple_sha256` is SHA-256 over the UTF-8 bytes
   `macprovider.native-mtp-runtime-tuple.v1\n` followed by RFC 8785 JCS of the
   exact closed object `{schema_version,native_mtp_admission_tuple_sha256,
   provider_id,assigned_id,target_generation,served_snapshot_id}`.
   `schema_version` is exactly `macprovider.native-mtp-runtime-tuple.v1`;
   provider and assignment identifiers use their existing authenticated wire
   grammars; `target_generation` is an unsigned 64-bit integer; and
   `served_snapshot_id` is the lowercase 64-hex digest of the immutable served
   snapshot. This request-lifetime identity is used by coordinator canaries and
   diagnostic probes. No consumer may substitute one identity for the other or
   reconstruct either from a partial field list.

The detached signature envelope and canonicalization rules MUST be identical
to the current signed static-feed envelope, including strict unknown-field,
duplicate-key, type, length, ordering, trusted-key, and signature validation.
The signature covers the complete canonical sidecar bytes. The decoded body's
`signer_key_id` MUST equal the detached envelope's authenticated `key_id`, and
that same id MUST equal both the candidate-feed signer and
`release.json.feeds["native-mtp-admission.json"].signer_key_id`; a valid
concurrently trusted rotation key is insufficient. The asset names are
`native-mtp-admission.json` and `.sig`.

`challenge_bank_signer_key_id` and `revocation_signer_key_id` each pin one
specific currently trusted key, not merely membership in the release keyring.
The corresponding body and detached envelope MUST both authenticate as that
exact key. A valid signature by the admission signer, a rotation-bridge key, an
old key, or any other concurrently trusted key is an integrity failure unless
its id is the one pinned for that artifact. Rotation requires a newly signed
admission sidecar/release that names the successor key; there is no multi-key
overlap for one admission identity. Old and new admission identities resolve
key-id-qualified challenge/revocation assets independently during the bridge.

This amendment introduces `macprovider.autotune-release-ledger.v4`; it does
not alter v3. A native-MTP v4 row is exactly `{generated_at, policy_version,
feeds, artifact_bindings, intake_decision_sha256,
native_mtp_admission_sha256}`. Its `feeds` exact set is the existing five-feed
artifact-bound set plus `native-mtp-admission.json`, and the new digest is
lowercase 64-hex equal to that feed record's SHA-256. Historical v1/v2/v3
documents and rows validate byte-unchanged and reject every v4 field; v4
rejects a five-feed row or any missing/extra field. After the first six-feed v4
release, a later release cannot downgrade to v3 or five feeds.

`release.json` carries the new ordinary feed record
`{bytes,sha256,version,signer_key_id}`, with `version == release_id`. Stage A
generates, signs, serves as an external release asset, and ledger-binds the
sidecar, but MUST NOT add the sidecar pair to `components.catalog.files` or a
provider payload; a compatible CLI remains ordinary when the external asset is
missing or invalid. The asset is served on the coordinator buyer mux at
`/v1/native-mtp-admission` and `.sig`, beside its projection manifest
(`/v1/native-mtp-artifact-manifest`) and signed self-test challenge bank
(`/v1/native-mtp-selftest-bank` and `.sig`), from release-bound paths loaded
and cross-checked with the candidate catalog of the same release. The
provider fetches the set from the static-feed origin, verifies the detached
signature under the release signer and the body `release_id`, and writes the
exact bytes into a private per-release `0700` Application Support directory
(files `0600`), which the serve-path loader then reads and re-verifies in
full. Because the set cannot carry weights, a fetched set's projection
manifest names `target` and `mtp` by their content-addressed paths in the
provider's durable model store, `<owner>--<name>/<40-hex revision>/<snapshot
manifest sha256>` (the store's own `/` to `--` escaping, which is exact
because Hugging Face repository ids never contain `--`), with `tokenizer` and
`manifest` inside them; these paths resolve against the durable store root,
not the member directory. The projected target MUST be the verified catalog
artifact the provider serves. The provider fetches the drafter from that
pinned revision when the store holds no copy with that digest, and adopts it
only after its snapshot-manifest digest matches; any failure leaves the
provider ordinary. This is the content-addressed SPEC-023 member route of
SPEC-048's separately stored MTP artifact. **[v0.22.27]** For an embedded
(`checkpoint_mtp`) adapter the projected `mtp` member is the target directory
itself (same path and digest) and no drafter is fetched. A set whose entries
name more than one `model_key` carries the SPEC-048 0.1.35 v2 projection
manifest keyed by `model_key`; a single-model set keeps the v1 form. Every projected byte is still
verified and loaded only from the private capture; the unmanifested-file
sweep applies to the bundle layout only, since the store root holds other
models. A set placed next to the model bundle keeps precedence and keeps the
bundle layout. Stage B may add the pair only after a bridge CLI accepts the
final enlarged exact catalog-file set and the previous-stable floor is at that
bridge. The exact target set depends on whether the artifact-feed pair has also
completed its own Stage B; no implementation may hardcode an assumed 11- or
13-file count outside the versioned exact-set manifest.

The loader rejects cross-release replay, missing sidecar, tuple-field
mismatch, unresolved/non-verified artifact, or evidence digest absent from the
release evidence bundle. One entry whose tuple/evidence fails is tuple-scoped
disabled; top-level schema, ordering/uniqueness, signature, signer equality, or
release/ledger binding failure rejects the entire sidecar. Journey and final
three-lane review digests are deliberately not inside this pre-journey sidecar;
SPEC-048-R014 binds them later, avoiding a self-hash cycle.

**Emergency tuple revocation.** Native MTP additionally requires a verified
detached-signed `native-mtp-revocations.json` operator feed. Its decoded body is
the exact closed object `{schema_version,generation,issued_at,expires_at,
signer_key_id,revoked_admission_tuple_sha256}`:

- `schema_version` is exactly `macprovider.native-mtp-revocations.v1`;
- `generation` is an unsigned 64-bit integer that strictly increases whenever
  the body changes;
- timestamps are RFC3339 UTC seconds with
  `issued_at < expires_at <= issued_at + 1 hour` (structural only since
  v0.22.23: `expires_at` never stops a verified body from applying);
- `signer_key_id` is 1..128 ASCII bytes; and
- `revoked_admission_tuple_sha256` is a bytewise-sorted unique array of at most
  4096 lowercase 64-hex admission-tuple identities.

The feed uses the same canonicalization, detached envelope, trusted static-feed
keyring, and strict parser as the admission sidecar. Its body
`signer_key_id` and authenticated envelope `key_id` MUST both equal the exact
`revocation_signer_key_id` pinned by the selected admission sidecar. The asset
is fetched from the canonical operator origin under the key-id-qualified name
`native-mtp-revocations.<revocation_signer_key_id>.json` plus `.sig`; a valid
signature by every other key, including a concurrently trusted bridge key, is
an integrity failure. The provider MUST fetch it at startup and at least every
15 minutes and reject a smaller generation, a revoked-set regression,
duplicate-key or unknown-field body, invalid signature, signer mismatch, or
future-issued body. It MUST NOT reject a body, or turn native MTP off, because
`expires_at` has passed (v0.22.23, #1938, AGENTS.md rule 10): it fails to
last-known. When the origin is unreachable or a fetched body is rejected, the
provider keeps enforcing the revoked set of the newest verified body it holds
and keeps native MTP on; a newer verified generation replaces it at the next
poll. A later accepted feed's revoked array MUST
be a superset of the last accepted array for that signer: revocation of one
admission identity is permanent. Restoration requires a new release/sidecar
and therefore a new `native_mtp_admission_tuple_sha256`; omission from a later
feed never unrevokes the old identity.

Publication: the canonical origin serves
`/v1/native-mtp-revocations.<revocation_signer_key_id>.json` and `.sig` from a
directory of pre-signed bodies, one per slot of at most 10 minutes with
`issued_at` at the slot start, choosing the newest issued, correctly signed
slot, also after its `expires_at` (`Cache-Control: no-store`). Signing keys
stay off the coordinator host. Slots are published on demand
(`scripts/publish-native-mtp-revocations.sh`, also run by a feed restamp of a
native-bound release); there is no scheduled signer (v0.22.23). An emergency
revocation is a replacement
directory, signed off-host, whose generations exceed every served generation
and whose revoked set is a superset; providers adopt it at their next poll.

The monotonic anchor is the macOS Keychain generic-password item with service
`macprovider.native-mtp-revocation-generation` and account equal to the pinned
signer key id. Its value is the exact closed record `{generation,body_sha256,
revoked_set_sha256}`. The authenticated feed cache is a provider-owned `0600`
file below the non-repository Application Support directory. Update order is:
write and `fsync` a same-directory temporary cache, atomic-rename and `fsync`
the directory, then atomically replace the Keychain anchor; the new feed is not
eligible for selection until both stores agree. On restart, a higher valid
cache may finish an interrupted Keychain update; an anchor ahead of, missing
from, or inconsistent with the cache fails native MTP closed until a feed at
least as new is freshly fetched. If the anchor is missing while an admission
sidecar is installed, cached bytes are forbidden: recovery requires an online
fetch of a verified body from the canonical TLS origin, of any age (v0.22.23).
Residual risk: a provider with no anchor (fresh install or lost Keychain item)
trusts the newest body the authenticated origin serves, so an attacker who
controls that origin can hand it an older signed revoked set; once a provider
holds an anchor, no replayed body can remove a revocation it already enforces. Key rotation uses a separate account and cannot copy or lower the old
account. Acceptance MUST cover crashes at every update boundary, restored
filesystem snapshots, missing/corrupt Keychain or cache state, and old-key
replay. The newest verified cached body stays usable after its `expires_at`.
Native MTP stays off only while no usable authenticated state exists: no body
has ever been verified (no anchor and no reachable origin), or the local store,
cache or anchor fails its integrity checks; ordinary and classic decode remain
available. An unreachable origin or a rejected network body is never such a
state once a verified body is held.
Decode-path selection MUST check the current revocation set immediately before
admitting a native row. A listed identity disables only that exact admission
tuple and prevents new native rows immediately. Already-admitted rows stop at
the next committed-token scheduler boundary, no later than one target forward:
a pre-output row may take the exact-state ordinary fallback, while a row that
has emitted output terminates through the existing non-settling post-output
failure path without retry or stitching. A revocation cannot be cleared by
replaying an older generation. This mutable emergency feed is intentionally outside the immutable
release ledger: the ledger authenticates what was released, while this feed can
withdraw a released tuple without minting a new binary or catalog release.

Native-MTP and native-MTP-plus-MXFP8 measurements are accelerated results.
They MUST NOT seed, raise, or replace an ordinary catalog throughput gate. If
accelerated observations enter a mixed external dataset, the generator MUST
exclude them or apply the predeclared discount required by §12; relabeling them
as ordinary is an integrity failure. A valid sidecar grants only SPEC-048
eligibility: activation still requires that spec's current conformance,
journey, release-candidate, and local runtime gates.

Acceptance MUST cover byte-stable generation; historical v1/v2/v3 preservation;
v4 exact-row/feed/digest and downgrade rules; signature/signer equality;
release.json/ledger/candidate/artifact binding; every field mismatch; expiry;
duplicate/order/length/bound failure, including a 1024-entry exceptions
array that validates and a 1025-entry one that fails, and 5- and 6-bit
overrides that validate while 2-, 3-, and 7-bit overrides fail (v0.22.27);
missing evidence; unknown field; wrong type; cross-release replay; an MXFP8 lookalike; accelerated gate seeding; Stage
A previous-stable update with unchanged payload map; premature Stage B failure;
bridge-qualified Stage B success for the exact final map; both canonical tuple
digests and domain separation; source Git-object-id length; challenge-bank and
work-amplification bounds; and emergency-revocation signing, signer equality,
polling, expiry, rollback, replay, tuple scoping, and fail-closed unavailability.

### 12.6 Signed continuous-batching policy feed (SPEC-023-R025)

Continuous-batching production authorization is carried only by
`continuous-batching-policy.json`, a separate static feed with
`schema_version: "macprovider.continuous-batching-policy.v1"`. The feed MUST be
signed by the same static-feed signer as the release's
`autotune-candidates.json`, listed in `release.json`, recorded in
`release-ledger.json`, published as a release/static asset, and baked into the
generated Swift catalog snapshot. Until a bridge CLI expands the compatibility
set, the separate policy files MUST NOT join the provider payload's exact
nine-name `components.catalog.files` map; the installed binary already carries
the release-bound snapshot and uses the verified live feed as runtime authority.
A valid signature from a different
concurrently trusted key is a mixed-release integrity failure.

The feed is a closed-schema JSON object with exactly
`{schema_version, release_id, policy_version, generated_at, expires_at,
candidate_catalog_sha256, signer_key_id, entries}`. It is release-bound by exact
candidate-catalog bytes (`candidate_catalog_sha256`), release ID,
`generated_at`, `policy_version`, `expires_at`, and the authenticated
`signer_key_id`. It is not an extension of candidate rows, and it MUST NOT make
`runtime_status: "recommendable"`, model-family recognition, an autotune
throughput probe, or descriptor membership sufficient for production CB.

The committed default policy is explicit no-op authority: `entries: []`, with a
future `expires_at` and the same signer key id as `autotune-candidates.json`.
An enabling entry MAY be published only after reviewed packaged acceptance
evidence exists on the operator-designated qualification hardware. A
release-mode lab binary packaged with its matching runtime/Metal resources
MAY qualify the exact measured hardware/model/runtime tuple; the Studio is
not a substitute for measuring the target memory class. Lab qualification
does not waive release review, local admission, or live paid-serving proof,
and does not authorize an unsigned or unreleased binary to join production.
Enabling entries are authored only through the
closed `continuous-batching-policy-source.json` release input; the release
generator derives `tuple_sha256`, validates the resulting published feed, and
MUST NOT silently replace an authored entry with the default empty policy.
The source has exactly `{schema_version, entries}`, with `schema_version`
`macprovider.continuous-batching-policy-source.v1`; each source entry has the
published entry shape except that `tuple_sha256` is forbidden because it is a
release-derived identity. Each published entry MUST bind the exact FR-CB10 identity:
`tuple_sha256`, `model_key`, `model_id`, `model_sha256`, `tokenizer_sha256`,
`chat_template_sha256`, `cache_class`, `kv_dtype`, `requires_moe`,
`hardware_class`, `metallib_sha256`, `kernel_identifier`, `rollout`,
`cached_turns_accepted`, and `provenance`. `provenance` is the closed object
`{source, status, evidence_id, package_manifest_sha256,
studio_campaign_sha256, provider_cli_version, live_executable_cdhash}`.
**[v0.22.28]** An entry MAY also carry `max_served_slots`, a JSON integer
from 1 to 32: the SPEC-038 FR-CB11 served-slot ceiling for that model
artifact. Any other type or value MUST be rejected. When present it is part
of the `tuple_sha256` identity; when absent the entry's identity is unchanged.
The release generator MUST refuse to emit or assemble a policy carrying it
while its CB policy consumer floor (`CB_POLICY_CONSUMER_FLOOR`) is below
v0.22.28; the floor MUST be raised only in a reviewed change, after every
provider CLI and coordinator that reads the release implements v0.22.28.
`tuple_sha256` is computed over the release-bound root identity and the entry
with `tuple_sha256` removed, under the domain
`macprovider.continuous-batching-policy-tuple.v1`. For the current runtime
descriptor contract, `model_id` MUST equal `model_key`; `model_sha256` binds
the candidate row; and `cache_class` MUST be either `KVCacheSimple` or `mixed`,
the two cache identities the current paged-KV runtime can measure and admit.
**[v0.22.13]** `provider_cli_version`, `live_executable_cdhash`, and
`package_manifest_sha256` are recorded provenance of the qualifying build: a
consumer MUST NOT require them to equal the running CLI's version, CDHash, or
package digest, and a release gate that requires a baseline to stay covered
checks only the decode-path tuple, rollout, and qualified provenance source
and status, never a per-release CLI identity.
**[v0.22.29]** For an `operator_review` lab qualification, the legacy
`package_manifest_sha256` records SHA-256 of the exact qualifying executable
bytes, and `live_executable_cdhash` records that executable's CodeDirectory
CDHash, including an ad-hoc identity when that is what was measured. Neither
field may borrow the identity of a different signed release. The legacy
`studio_campaign_sha256` records SHA-256 of the immutable raw qualification
record bytes identified by `evidence_id`; for an on-device self-check campaign
this is the final `cb-self-check.json`, without JSON reserialization. Retain
that record and its build/resource identities for review. These clarifications
add no feed field and do not raise the consumer floor.
Unknown, missing, stale, unsigned, wrong-signer, malformed, future-dated,
catalog-mismatched, or tuple-identity-mismatched policy cannot authorize CB;
the policy bytes recorded for one release are immutable. **[v0.22.14]**
`expires_at` MUST follow `generated_at` but is not an activation gate: the
decode path and release gates MUST NOT turn CB off or fail because the date
has passed. A new release may omit an old tuple, but affects a provider only
after that release is installed. The local emergency-off override is the immediate rollback path.
A mutable, rollback-protected remote revocation feed is outside v1 rather than
being implied by an unauthenticated notion of a "later" replacement.
SPEC-038 local parity, row-isolation, and load-time attach probes remain
mandatory and fail closed.

**[v0.22.24] Revocation-only policy (SPEC-038 v0.3.15).** The schema is
unchanged and old policy files still parse, but the policy no longer grants
CB. Every tuple the local SPEC-039 engine admits is covered unless an entry
with `rollout: "off"` names its `model_sha256`, `metallib_sha256` and
`kernel_identifier` (hardware class does not narrow a revocation); each Mac
then qualifies batching with the SPEC-038 FR-CB10 on-device self-check. A
positive entry is only a provisional grant for its model artifact until that
Mac's self-check decides, plus the exact-tuple `cached_turns_accepted` grant
and, from v0.22.28, its optional `max_served_slots` ceiling (SPEC-038 FR-CB11),
which only lowers the served count.
A missing, stale, unsigned, wrong-signer, malformed, future-dated or
catalog-mismatched policy revokes nothing (it no longer means "CB off").
`catalog-release.py` writes the structural `expires_at` as
`9999-12-31T23:59:59Z`.

## 13. Open questions / v0.2 candidates

Q1: Live coordinator `/v1/demand-signal` endpoint and switch trigger. v0.2 may use local attempted-demand stats only after at least 60 days history, 50M paid or auth-valid requested completion-token equivalent, 5 buyer accounts or partner keys with non-test traffic, and no single buyer contributing more than 50% of model demand. **[v0.12.0]** OpenRouter 30-day tokens in the signed demand-rank feed are the v1 demand source (RESEARCH_229 option b). That does not close Q1. Malibu served counts remain forbidden as a scoring input.

Q1a **[new v0.10.0, partially answering Q1]**: §16.2(a) introduces `unmatched_model_request_count`, an aggregated coordinator count of buyer requests for unknown model keys, specified here and owned by SPEC-017. It is an INTAKE input only — it admits a key to `listed`, and it never enters `raw_score`, `demand_weight`, or any recommendation or switch decision. The original question, whether a live coordinator demand endpoint should become a recommendation input under the history/volume/concentration bar above, remains OPEN and unchanged.

Q2: Tier-specific `tier_weight` calibration. v0.4 locks all tier weights to `1.0`.

Q3: Provider TPS reputation downweighting from production traffic.

Q4: Utilization-adjusted realized-earnings projection once buyer history exists.

Q5: Coordinator broadcast of "recommendation changed" on hot reload, with provider auto-prompt.

Q6: Per-provider quota / coverage allocation policy.

Q7: Collusion detection / cartel monitoring.

Q8: Cross-Mac transfer of recommendation, such as an operator cloning config to a second Mac.

Q9: Donor-mode time-limited grant of token rewards and any `TOKEN_NAME` ledger interaction.

Q10: Static JSON key rotation policy after the release-pinned Ed25519 v0.4 key ages out.

Q11: How to represent model quality and buyer-acceptance scores without creating a new Goodhart target.

Q12 **[scoped v0.10.0]**: Whether minimum provider coverage targets should become an active recommendation input once provider-count telemetry exists. v0.10.0 uses aggregated provider-supply counts (§16.2(b)) as a catalog INTAKE floor only; they do not enter §4 scoring or §5 eligibility. The recommendation-input question remains OPEN.

Q13: Adaptive `N` for oMLX-seeded promotion. Replace fixed `N = 3` with a minimum and maximum of verified provider autotune runs. The promoted gate would still be recomputed solely from the verified sustained-TPS distribution (never from, nor tested against, the provisional oMLX seed — consistent with §12 and AC-OMLX-4); promotion would trigger once a one-sided ~95% lower confidence bound on the verified sustained-TPS distribution is high enough to set the recomputed `verified_provider_matrix` gate with confidence. If unmet after 7 runs, the row remains `listed`. (Like fixed `N`, this remains subject to the Stage-1 prohibition until the Stage-2 evidence-record mechanism exists.)

Q14 **[new v0.10.0, broadened; RESOLVED v0.10.3 by SPEC-010 v1.7 R007 (epic #1453 slice 3): both gaps below are closed — `macprovider.gguf-file.v1` is a canonical R002 pair and a release-bound `verified` artifact-feed entry is an expected identity under R001/R004/R007; the v0.10.0 text is kept as the record of why the restriction existed]**: **SPEC-010 multi-artifact identity.** SPEC-010 is the sole authority for model identity, and it currently recognizes exactly one identity per catalog model key: SPEC-010-R001 defines `macprovider.snapshot-manifest.v1` as the `model_sha256` **of the exact signed candidate-catalog row**, and SPEC-010-R004 keeps that same row as session authority for later heartbeats and settlement snapshots. §3.7 gives a model key a SET of artifacts, so two distinct gaps open at once, and v0.10.0 closes both by restriction rather than by amending SPEC-010:

- **(a) Algorithm gap.** `macprovider.gguf-file.v1` is not a canonical wire pair named by SPEC-010-R002, so no `gguf` artifact can be a SPEC-010 `model_hash`/`model_hash_algorithm` pair.
- **(b) Non-primary-artifact gap.** Even an artifact using a SPEC-010-named algorithm is not the SPEC-010 identity unless its digest IS the candidate row's `model_sha256`. A **secondary `mlx_safetensors` quantization** has different bytes and therefore a different snapshot-manifest digest, so it fails SPEC-010-R001/R004 for the same structural reason a GGUF artifact does — the algorithm exclusion does not cover it, and naming a GGUF algorithm would not fix it.

v0.10.0 therefore restricts `catalog_priced` and `settlement_capable` to the **primary artifact only** (§3.7.4, §3.7.7 R004, AC-CAT-7, AC-CAT-17, SPEC-047-R003 as amended in 0.1.3), which makes this revision strictly consistent with SPEC-010 as it stands and requires no SPEC-010 amendment. Every non-primary artifact of every format reaches at most identity, discovery, `listed` intake, `sandbox_probe_only`, and `network_visible_unpriced`. The open question is whether SPEC-010 should be amended — naming a GGUF algorithm under R002 **and** recognizing a release-bound, `verified` artifact-feed entry as an expected identity under R001/R004 — so that non-primary artifacts can settle. That is a SPEC-010 decision, owned by the BYOM v0.2 epic's SPEC-010 slice, not a SPEC-023 or SPEC-047 one.

*Status (v0.16.0):* a `gguf` member served by an allowlisted runtime may settle at route time on a SPEC-042 Trusted Pool route only (#1690). Global admission is unchanged.

*Status (v0.14.3):* resolved for identity by SPEC-010 v1.7 R007 in v0.10.3, which closes gaps (a) and (b). Settlement is further bounded by runtime source: SPEC-047-R003(iv) v0.1.10 keeps loopback-served members, and so every `gguf` artifact, out of `settlement_capable` until a trusted usage source exists (#1694).

Q15 **[new v0.10.0]**: Reconciling the catalog rows that currently price away from their §3.3.1 class peers — `qwen2.5-coder-32b-instruct` against `qwen3-32b` within `class-32b`, and the three `class-30b-moe` rows against each other. §3.3.1 rule 8 keeps them as explicit model overrides so class expansion cannot silently reprice live money-path traffic. Whether to converge them onto class rates, and at which release, is an operator pricing decision that needs its own reviewed release.

Q16 **[new v0.10.0]**: Whether to mirror `rate_class` (and eventually artifact identity) into the candidate-catalog rows behind an activation gate mirroring §12.2, once every deployed candidate-catalog consumer accepts unknown row keys. That would collapse two feeds back into one at the cost of a fleet-wide forward-compat rollout; v0.10.0 takes the separate-feed path specifically to avoid that rollout.

Q17 **[new v0.10.4]**: Coordinator-signed intake source envelopes. §16.8 rule 9 retains the exact `/v1/stats/intake` and `/admin/model-admission/intake` response bytes in the operator's private intake audit store, which lets an auditor with access re-derive every recorded value, but bearer authentication proves the caller to the coordinator and not the response's origin to a later reader: the retained bytes are what the operator says the coordinator served. A coordinator-signed envelope over each intake response (a detached signature by an operator-held coordinator signing key, verified by the generator before the digests are recorded) would close that gap; it needs a key-management decision and belongs to a later revision.

## 14. Differentiation framing

macprovider's provider-install UX sits in a gap left by most decentralized GPU networks. Vast, RunPod, io.net, Akash, Aethir, Render, and Bittensor generally expose raw capacity, bids, node eligibility, subnet incentives, or buyer-selected workloads; their public provider flows do not show an installer-time recommendation that says "given this hardware, run this model to earn the most." That difference follows from their market structure: the buyer brings a container, manifest, render job, or subnet task, while the provider supplies capacity or competes under a protocol.

The closest competitive exception is Darkbloom. Its public pages show an Apple-Silicon inference network, a CLI provider install path, and an earnings calculator that auto-selects the "most profitable" model for a chosen Mac hardware profile. macprovider should not claim the whole idea is unobserved. The sharper wedge is that SPEC-023 makes the recommendation local, installer-integrated, benchmark-backed, and machine-readable via `autotune --recommend`, rather than only a web estimate.

The right UX lineage is not generic cloud hosting. It is staking calculators and mining profitability calculators: ranked yield options, transparent assumptions, power/rate inputs, confidence, and stale-data warnings. macprovider has the same shape: detected hardware plus measured tokens/sec plus a per-model rate card plus demand assumptions yields a ranked recommendation.

This will not create demand where none exists. SPEC-023 answers "which model should this provider run, given known rates and measured local performance?" It does not answer "will buyers show up?" The UX must say that clearly: per-token rates are set by the rate card, and real earnings = tokens served × rate.

## 15. Threat model

| Threat | Capability | v0.4 defense | Deferred |
|---|---|---|---|
| Static JSON tampering | DNS, CDN, or static-host compromise attempts to alter demand weights, `recommendable`, or candidate gates | §3.5 Ed25519 detached signatures, release-pinned public key, fallback to baked snapshot on invalid/missing signed data | Key rotation automation in v0.2 |
| Static JSON replay | Attacker serves an old but once-valid static file | §3.5 rejects provider/autotune static files older than the baked snapshot and files more than 10 minutes in the future, but age alone after 14 days emits advisory stale warnings only: `candidate_catalog_stale`, `demand_rank_stale`, `rate_card_stale`, or `catalog_artifact_feed_stale`. The age warning remains advisory beyond 30 days and does not block paid recommendation, coordinator join, baked fallback selection, or artifact-derived capabilities by itself. | Transparency log or monotonic operator epoch in v0.2 |
| Untrusted candidate metadata or mutable model artifact | Malicious metadata points to oversized/unsafe model, weak gates, or a mutable model-host branch that changes after signing | §3.2 signed candidate catalog, allowlisted model IDs, immutable `model_revision`, required canonical `model_sha256`, and missing metadata/digest fail-closed before download/benchmark | Richer artifact transparency log in v0.2 |
| Provider benchmark gaming | Provider optimizes or tampers with local benchmark | §5 requires CLI-owned benchmark, sustained TPS, TTFT, no-swap, no-thermal checks; production TPS reputation deferred | Coordinator production feedback in v0.2 |
| Donor-mode abuse | Operator commits non-recommendable row and receives paid buyer traffic | §8 keeps donor mode local-only for non-recommendable rows and blocks network-connected paid registration until a separate donor-routing/settlement prerequisite exists | Explicit donor traffic class or rewards policy in v0.2 |
| Fingerprint leakage | Stable hardware identity links provider across runs or support bundles | §3.1 and §9 require per-install-secret, domain-separated HMAC-derived identities only; AC-28 and AC-33 ban raw fingerprints and HMAC secrets in persisted/output paths | Formal privacy review if identities become network-visible |
| Misleading earnings claims | Provider interprets displayed tokens/sec as guaranteed realized income | §6 and §7 show per-token rate and per-token formula only; AC-29 enforces transparency | Utilization-adjusted realized projection in v0.2 |
| Clean-room violation | Competitive framing accidentally depends on Darkbloom source | §2 and §14 restrict Darkbloom references to public surfaces only | None; source inspection remains prohibited |
| Artifact substitution **[v0.10.0]** | An operator error, a compromised authoring host, or a mutable upstream reference binds a model key to bytes that are not the intended model — a second artifact published under an existing `artifact_id`, a GGUF whose declared hash is not the digest of the served file, or a `declared` artifact promoted to `verified` without confirmation | §3.7.4 requires content-addressed immutable `source_ref`s (40-hex HF revision or an immutable Ollama digest), gives `artifact_id` a closed `^[a-z0-9][a-z0-9-]{0,63}$` grammar and forbids rebinding it to differing bytes — enforced against the previous release's signed feed and the release ledger's recorded `(model_key, artifact_id, hash_algorithm, hash)` bindings, so removal-and-reintroduction is not an escape hatch and an auditor can reproduce the verdict from named inputs; binds a `gguf` artifact's `source_ref.digest` to `"sha256:" + hash` so a source reference cannot name one blob while matching trusts another; makes a `(hash_algorithm, hash)` pair globally unique within one feed so identical bytes cannot present two pricing identities; and admits only `verified` artifacts to matching/pricing/settlement; §3.7.5 requires the primary artifact to be byte-identical in identity to the signed candidate row and checks it at generation AND consumption; §3.7.6 fails closed for every artifact-derived capability on integrity/update-required; §3.7.4's closed artifact-identity matrix forbids semantically inconsistent tuples (a `gguf` artifact declaring the MLX snapshot algorithm, an `mlx_safetensors` artifact allowing a loopback adapter) that would otherwise be individually schema-valid; SPEC-047-R003 still requires exact catalog-body digest plus artifact hash and algorithm before `catalog_priced`/`settlement_capable`; and from v0.10.3 SPEC-010-R007 decides which artifacts are identity members (and, from v0.14.3, SPEC-047-R003(iv) v0.1.10 bars loopback-served members, so every `gguf` artifact, from settlement): an exact `(hash_algorithm, hash)` pair match against the release-bound feed resolving to one `(model_key, artifact_id)`, with the SPEC-047-R003 six values in the immutable route-time record for every feed-derived binding, so a substituted artifact of any format settles only if its bytes are the ones the signed feed publishes under that `artifact_id` — the ledger's rebinding check and the transparency of `artifact_bindings` are what make a substitution visible | Artifact transparency log and multi-party artifact attestation in a later revision |
| Class mis-declaration **[v0.10.0]** | A `rate_class` is assigned to the wrong class — by operator error or by an authoring-path compromise — so a model is published at another class's price, silently repricing live money-path traffic | §3.3.1 rule 1 closes the class enum in this SPEC so classes cannot be invented at authoring time; rule 5 makes an explicit model row always win, so no class edit can move a key that carries an override; rule 7 fails the release closed when a `recommendable` row resolves to no rate row; rule 8 requires the first class-expansion release to publish byte-identical rate-card `rows`, so the mechanism cannot itself be a repricing event; the published rate card is signed and release-bound (§3.3, §3.5), and §3.3.1 rule 6 keeps `rate_class` off the wire and out of the ledger entirely | Per-class price-change review gate and a rate-card diff attestation in the release runbook |
| Intake-signal gaming **[v0.10.0]** | A provider or buyer inflates an intake signal to force a model into the catalog — mass BYOM offers for one key, synthetic buyer requests for an unknown model key, or coordinated rank manipulation upstream | §16.2 counts distinct providers rather than offers, excludes sanctioned providers, caps each signal's contribution, and treats every signal as an admission FLOOR rather than a weight, so no amount of signal ranks a row above another; §16.3 admits only to `listed`, which is never a paid default and carries no earning claim, so a gamed intake buys discovery and probe eligibility, not revenue; §16.3 keeps `recommendable` behind the unchanged operator admission, `rate_class` assignment, and §5 gates, so no automated signal can promote a row; §16.1 requires a verified artifact before any intake, so a model with no real bytes cannot enter at all | Buyer-side abuse scoring on unmatched-model-key requests beyond the §16.2(a) per-principal cap, once SPEC-017 implements the signal |
| Thin-book / manipulated OpenRouter print **[v0.14.0]** | A low-volume paid endpoint lists Llama 3.2 3B at $0.33/M while Llama 8B clears at $0.08/M (cheapest-print 1:1 makes 3B look more valuable); OR a party inflates one endpoint's activity, or spins up many endpoints under one provider, to drag the pegged median | §3.3 rule 4 (v0.14.0): eligibility gated by a per-endpoint 30-minute `text_generation.request_count` floor (`min_endpoint_request_count_30m`, default 30) — 1-token / dead endpoints excluded; `request_count` is NEVER a median weight (so inflating one endpoint's activity does nothing); endpoints are collapsed to ONE quote per distinct provider (so adding endpoints under one provider is one vote); a distinct-provider quorum (`min_distinct_providers`, default 2) makes a thin sub-quorum market price nothing; the price is the UNWEIGHTED lower median over collapsed distinct providers; cheapest-print forbidden as the base and as the published rate (v0.22.0 rule 5a: `openrouter_listed` rows use an operator pin; listings only trigger a per-row hold, never a price change); own providers excluded from every reference (v0.22.0); `compute` binds both thresholds to the active policy; Score-B `demand_share` among §4 `eligible_rows`; Score-A is **not** the 16 GB guarantee (#1483) | Residual: not fully Sybil-proof against one entity under multiple `provider_name` strings (no stable provider-entity id upstream); bounded by the quorum + provider-collapse, backstopped by trusting OpenRouter provider onboarding and proposals never auto-applying (§16 operator decision) |
| Unknown-model-key fanout **[v0.10.0]** | A buyer, a compromised integration, or an unauthenticated caller sends requests naming very many distinct or very long unknown model strings — to exhaust stats storage and rollup parser work, to bury a real signal under noise, or to walk one chosen key over `INTAKE_BUYER_REQUEST_FLOOR` from a single account | §16.2(a) makes the field contract normative in this SPEC rather than leaving it behind the §16.7 ownership boundary: only auth-valid non-test requests count; keys are bucketed only after `NormalizeModelKey` and only when they match the closed `[a-z0-9._/-]{1,128}` grammar; retention is a named fixed-memory Space-Saving summary of capacity `INTAKE_UNKNOWN_KEY_BUCKETS` (default 64) with deterministic eviction, so per-request work and total memory are constants rather than functions of distinct-key volume, and only its conservative lower-bound count may clear a floor; everything else collapses into one key-free `other_suppressed` bucket whose two counters saturate at stated caps and never clear a floor; principal accounting uses an opaque window-scoped HMAC token, bounded at `INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET` (default 64) tokens per bucket with overflow principals contributing only to `other_suppressed`, and the per-window key and every derived token are destroyed at window close; one principal contributes at most `INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT` (default 10%) of the floor to one bucket per window, so clearing the floor needs at least ten independent principals; suppressed, overflow, capped, and upper-bound counts never satisfy the floor; §16.7 holds the signal absent for intake until SPEC-017 adopts the contract by amendment; and §16.3 admits only to `listed`, which pays nothing | Buyer-side abuse scoring and reputation-weighted principals once SPEC-017 implements the signal |

## 16. Catalog intake pipeline (v0.10.0)

§16 defines how a model key gets INTO the catalog, on what evidence, and on what cadence. Before this revision the answer was "the operator adds a row when the operator decides to," and each addition was a full signed release cut. The mechanism below does not automate that decision — it makes the inputs to it explicit, bounded, and auditable, and it gives the operator a cheap tier (`listed`) that admits identity without committing to price.

**Non-goal, restated.** This is not an open marketplace. Providers do not set global prices, do not admit models globally, and do not gain a global earning path by supplying a signal. A genuinely novel non-catalog model has no global earning path in v0.1; SPEC-042/SPEC-047 may authorize creator-attested earning on one pool's routes, but that does not make the model a catalog identity. §16 widens *which models the operator can cheaply admit as catalog identities*; it does not widen *who decides*. Permissionless global earning remains out of scope until SPEC-036 compute integrity can support it.

### 16.1 Intake preconditions

No model key may enter `listed` — and therefore, transitively, `recommendable` — unless all of the following hold. These are preconditions, not signals; no amount of demand or supply substitutes for them. They are **not** preconditions for authoring a `candidate` staging row (§3.2): a `candidate` row is network-invisible, reaches no SPEC-047 admission tier, and is governed by the §3.2 row-identity rules and the §3.7.4 identity-correspondence rule alone.

- **P1 — Verified artifact.** At least one artifact for the key has `verification_status == "verified"` in the §3.7 artifact feed, with an immutable content-addressed `source_ref` and a hash under a §3.7.4 algorithm. This is a precondition for **entering `listed`**. It is not a precondition for authoring a `candidate` row, whose artifact entries MAY all be `declared` (§3.2, §3.7.4).
- **P2 — Runtime support.** The current CLI release can load at least one verified artifact of the key through an `allowed_runtime_sources` adapter that SPEC-046-R002 permits.
- **P3 — Licensing and safety.** The operator has recorded that the model's licence permits paid third-party serving, and the key is not `blocked`.
- **P4 — Identity hygiene.** The normalized model key does not collide with, shadow, or normalize onto an existing catalog key under SPEC-005 §5.5 `NormalizeModelKey`, and the release generator's existing shadowing and conflicting-hash checks pass. The §3.7.4 **global artifact-hash uniqueness** invariant also holds: no `(hash_algorithm, hash)` this key publishes appears under any other model key of the same artifact feed. That is a NEW generator check and is distinct from the existing candidate-catalog conflicting-hash check, which only rejects two different `model_sha256` values under one normalized `model_id`.

### 16.2 Intake signals

Four signals feed the intake decision: (a)-(c) below and, **[v0.22.7]** (d) the §16.9 pool-proven evidence. Each is an aggregate; none carries provider or buyer identity, and none is a score that ranks rows against each other.

**(a) Buyer demand.**

- `openrouter_demand_rank` — the existing §3.4 operator-curated OpenRouter completion-token rank for the key, or `null` when the key is unranked. This is an EXTERNAL prior: it measures buyer demand in the wider market, not macprovider's own served traffic, which is what makes it usable for a key macprovider has never served.
- `unmatched_model_request_count` — **a new signal, specified here and to be implemented under SPEC-017 authority.** It is the count of buyer requests whose requested model string resolved to no admitted catalog key, aggregated per normalized requested model key over the SPEC-017 rollup window. Until SPEC-017 implements it, this signal is simply absent and the intake rule falls through to its other terms; its absence MUST NOT block intake. **[adopted v0.10.4]** SPEC-017 v0.2.1 §5.2b is that implementation and that amendment: the signal is read from `GET /v1/stats/intake` (`macprovider.stats-intake.v1`), which serves complete 30-day windows only, from exactly ONE `unmatched_models.windows` entry selected DETERMINISTICALLY — the window with the latest `window_start` whose `window_end` is within one §16.5 cadence period (31 days) before `as_of` — as that entry's bucket `lower_bound` for the normalized key; the operator never chooses among windows, an open or incomplete window is never evidence (`unmatched_model_request_absent_reason: "incomplete_window"` when no complete window qualifies), and a key with no emitted bucket records `"no_observations"` (SPEC-017 omits sub-k buckets from the wire, so suppression is not key-attributable and `unmatched_model_request_suppressed` is `false`). The selected window's `window_id`, `window_start`, and `window_end` are recorded in the manifest (§16.8 rule 3), and its `parameters` MUST equal the manifest `thresholds` they correspond to. Windows are SPEC-017 §3.2a aggregator epochs and are never summed or merged across a close.

**`unmatched_model_request_count` field contract (normative).** The requested model string is buyer-controlled, so an unbounded key space would let any caller mint arbitrarily many rollup buckets — both a storage-and-parser pressure surface and an intake-gaming surface. The safety invariants therefore travel WITH the field rather than staying behind the §16.7 ownership boundary. SPEC-017 owns the wire shape, the endpoint, the rollup window, and the k-anonymity floor value; SPEC-017 MUST adopt this exact contract by amendment before the signal may satisfy any intake floor, and until that amendment lands the signal MUST be treated as absent for intake purposes (§16.7). An implementation MUST satisfy all of:

1. **Eligible requests only.** The counter counts only auth-valid, non-test buyer requests: a request that fails authentication, is rejected before model resolution, or is flagged as test/synthetic/internal traffic MUST NOT contribute to any bucket.
2. **Normalization before bucketing.** The requested model string is normalized with SPEC-005 §5.5 `NormalizeModelKey` BEFORE any bucket is created or incremented. Buckets are keyed by the normalized key; the raw buyer-supplied string is never a bucket key and is never persisted.
3. **Closed key grammar and byte limit.** A normalized key is eligible for its own bucket only when it matches the closed grammar `[a-z0-9._/-]{1,128}` in full. A request whose normalized key exceeds 128 bytes, or contains any byte outside that set, MUST NOT create or increment a named bucket; it is counted only in `other_suppressed` (item 6).
4. **Bounded retention: a named fixed-memory heavy-hitter algorithm.** Named buckets MUST be produced by the **Space-Saving** stream-summary algorithm (Metwally, Agrawal, El Abbadi) with capacity `INTAKE_UNKNOWN_KEY_BUCKETS` — default `64`, operator-configured. The summary holds at most that many entries; each entry carries a monitored normalized key, a `count`, and an `error` (the count it may have inherited from an evicted key). On an **intake-eligible contribution** — a request that has passed steps S1 through S4 of the per-request processing order stated after item 10, which is the only point at which this update runs:
   - if the key is already monitored, that entry's `count` increments by one;
   - else if the summary holds fewer than `INTAKE_UNKNOWN_KEY_BUCKETS` entries, a new entry is created with `count = 1` and `error = 0`;
   - else the **victim** entry is evicted and its key replaced by the new key, with `count = victim_count + 1` and `error = victim_count`. The victim is the entry with the smallest `count`; ties are broken by the largest `error`, then by monitored key ascending. This replacement rule is deterministic and normative, so two conforming implementations fed the same request order produce the same summary.

   Total memory and per-request work are therefore bounded by `INTAKE_UNKNOWN_KEY_BUCKETS` and are independent of distinct-key volume. The bound is enforced at ingest, not at emission: an implementation MUST NOT materialise unbounded distinct keys and then trim.
5. **Only a conservative LOWER BOUND may clear a floor.** An entry's conservative lower-bound count is `count - error`. **That value, and only that value, MAY satisfy `INTAKE_BUYER_REQUEST_FLOOR`.** The `count` field is an upper bound and MUST NOT satisfy any floor. The emitted signal MUST carry the lower-bound count for each retained bucket and MAY additionally carry `count` and `error` as diagnostics; emission order is by lower-bound count, highest first, ties broken by key ascending. This SPEC makes **no** claim that the retained set is the exact highest-count `INTAKE_UNKNOWN_KEY_BUCKETS` keys of the stream. It is the Space-Saving monitored set, whose two relevant guarantees are that any key whose true count exceeds `window_eligible_request_total / INTAKE_UNKNOWN_KEY_BUCKETS` is monitored, and that a monitored key's lower bound never exceeds its true count. Intake is a floor test and never an ordering (§16.3, §16.6), so an approximate set with a never-over-counting lower bound is exactly sufficient — and it is the reason a bounded exact top-N, which is not implementable in bounded state, is not required.
6. **Single overflow bucket, saturating counters.** One `other_suppressed` bucket exists per window. It absorbs every eligible request whose key is ineligible under item 3, the **non-inherited** part of every count evicted from the summary under item 4 — `victim_count - victim_error`, because a victim's inherited `error` was already absorbed here when the entry it was inherited from was evicted and MUST NOT be added a second time — and every contribution discarded under items 7 and 8. The bucket is a **closed object carrying exactly these four fields and no other**, and it never carries key material:

   ```json
   {
     "request_count": 0,
     "request_count_saturated": false,
     "distinct_key_count": 0,
     "distinct_key_count_saturated": false
   }
   ```

   `request_count` and `distinct_key_count` are non-negative integers; `request_count_saturated` and `distinct_key_count_saturated` are booleans, `false` by default. Both counters are **saturated counters**: `request_count` saturates at `2^53 - 1`, and `distinct_key_count` saturates at `INTAKE_UNKNOWN_KEY_DISTINCT_CAP` (default `10000`); on reaching its cap a counter stops incrementing and its OWN flag is set `true`. The flags are **per counter, never a single shared `saturated` field**, so a reader can tell which counter saturated; an emitted bucket carrying a bare `saturated` key, an unknown key, a missing key, or a wrong-typed value is a malformed intake record. `distinct_key_count` is a **key-churn indicator** — one increment per summary eviction plus one per ineligible-key request — not an exact distinct-key cardinality; no cardinality sketch is required, and no exact distinct-key count is promised anywhere in this contract. `other_suppressed` MUST NOT satisfy `INTAKE_BUYER_REQUEST_FLOOR` or any other floor under any circumstances, saturated or not.
7. **Per-principal contribution cap, accounted by an opaque window-scoped token.** Within one retained bucket and one rollup window, a single principal — buyer account, partner key, or source class — contributes at most `INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT` of `INTAKE_BUYER_REQUEST_FLOOR` (default `10%`, i.e. 25 requests at the default floor of 250). Contribution beyond the cap is discarded for intake purposes and is added to `other_suppressed.request_count`. Principal accounting MUST use an **opaque, window-scoped, keyed token** and never a principal identifier: `principal_token = HMAC-SHA-256(window_key, "macprovider.intake.unknown_model_principal.v1" || principal_identifier)`, truncated to 16 bytes, where `window_key` is a cryptographically random per-window key generated at window open, held only in private aggregator memory, never persisted, never emitted, and **destroyed at window close together with every token derived from it**. Tokens are therefore not comparable across windows by construction, and a token is not reversible to the principal.
8. **Bounded principal cardinality.** At most `INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET` distinct principal tokens — default `64`, operator-configured — are tracked per retained bucket per window, each with one small counter. A principal whose token is not already tracked when a bucket is at that limit is an **overflow principal**: its requests contribute only to `other_suppressed.request_count`, never to that bucket's count, and therefore can never satisfy a floor. Total principal-accounting state is bounded by `INTAKE_UNKNOWN_KEY_BUCKETS * INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET` counters and per-request principal work is one HMAC plus one bounded lookup, both independent of distinct-principal volume. When a bucket is evicted under item 4, its principal table is destroyed with it.
9. **Suppression, and what may never clear a floor.** A bucket whose post-cap lower-bound count is below the **effective k-anonymity floor** — `INTAKE_K_ANONYMITY_MIN` (§16.4, default `3`), or a higher value SPEC-017 selects — is reported as suppressed rather than as a small number, exactly as `distinct_provider_offer_count` is in §16.2(b). **[v0.10.4]** The floor is a DISTINCT-PRINCIPAL floor for this signal: a retained bucket is suppressed unless at least `INTAKE_K_ANONYMITY_MIN` distinct item-7 principal tokens have contributed to it in the window, whatever its request count, because a request-count floor would let one principal make a buyer-chosen string visible with three requests. The distinct-principal cardinality is internal and never emitted. Because the bucket key is buyer-supplied data, a suppressed bucket is OMITTED from the wire entirely — the emitted record carries only the number of omitted buckets — rather than reported by key with a null count. `INTAKE_BUYER_REQUEST_FLOOR` may be satisfied ONLY by a retained bucket's post-cap, post-suppression **lower-bound** count. `other_suppressed` MUST NOT satisfy it, a suppressed bucket MUST NOT satisfy it, an upper-bound `count` MUST NOT satisfy it, discarded over-cap contributions MUST NOT be added back for the comparison, and overflow-principal contributions MUST NOT be added back either. A key that would clear the floor only because one principal exceeded its cap, or only on its upper-bound count, has not cleared it.
10. **No identity, no rows, no tokens on the wire; raw principals are TRANSIENT.** Aggregated counts only: no buyer account, API key, IP address, prompt, or completion content, and no per-request rows, at any stage — ingest, storage, rollup, or emission. The item-7 cap is a counting rule, not a retention licence. **Neither a raw principal identifier NOR an item-7 opaque token may appear in an emitted or retained intake record**, in any field, hashed or otherwise.

    The raw principal identifier is further bounded in TIME, not only in reach. A raw principal identifier MAY be read transiently ONLY while deriving `principal_token` at step S4 of the processing order below. It MUST be discarded before any intake-state mutation — before the item-8 principal-table lookup or insert, before the item-7 cap comparison mutates a counter, and before any item-4 Space-Saving update — and it MUST NOT be stored in a bucket, a counter table, a principal table, a log line, a trace span, a metric label, a diagnostic dump, a crash artifact, or any other aggregator state. Only `principal_token` and its one bounded counter may persist for the rollup window, and both are destroyed at window close along with `window_key`. The aggregator therefore holds no linkable identity between two requests of one principal, and a process-memory or diagnostic-dump compromise taken at any moment after S4 yields tokens that are not reversible to a principal and not comparable across windows (AC-CAT-13).

    The `other_suppressed` bucket's exact closed four-field shape is item 6's; no intake record may carry a fifth field there, and no per-principal breakdown is emitted or retained anywhere.

**Per-request processing order (normative).** The items above are constraints, not a sequence, so the order in which they apply is stated here and is binding. For each buyer request, an implementation MUST perform exactly these steps, in this order, and MUST NOT reach a later step when an earlier one has already routed the request:

- **S1 — Eligibility and authentication filter (item 1).** A request that fails authentication, is rejected before model resolution, or is flagged test/synthetic/internal contributes to NOTHING — not to a named bucket, and not to `other_suppressed`. It leaves the pipeline here.
- **S2 — Normalization (item 2).** Apply SPEC-005 §5.5 `NormalizeModelKey` to the requested model string. The raw string is never a bucket key and is never persisted.
- **S3 — Grammar and byte-limit check (item 3).** If the normalized key does not match `[a-z0-9._/-]{1,128}` in full, the request contributes to `other_suppressed` (item 6) ONLY. It creates and increments no named bucket, and the pipeline stops here for that request.
- **S4 — Principal derivation and cap check (items 7 and 8).** Derive the opaque window-scoped `principal_token` (item 7). The raw principal identifier is read ONLY for that derivation and MUST be discarded the moment the token exists — before the item-8 lookup below, before any counter is compared or incremented, and before any state this step or S5 mutates (item 10). No later step of this order, and no state any step of it writes, may hold or re-read the raw identifier. Check the per-bucket principal bound (item 8) and the per-principal contribution cap (item 7) for the bucket this key would target. An overflow-principal contribution, and any contribution beyond the cap, is added to `other_suppressed.request_count` (item 6) ONLY. Such a contribution **MUST NOT** reach step S5: it never increments a named entry's `count`, never affects that entry's `count - error` lower bound, and therefore can never move a bucket toward `INTAKE_BUYER_REQUEST_FLOOR`. The pipeline stops here for that request.
- **S5 — Space-Saving update (item 4).** Only a contribution that survived S1 through S4 is intake-eligible. Apply the item-4 Space-Saving update — increment, insert, or evict-and-replace — for that contribution, and increment the corresponding principal counter under item 8. Any eviction the update causes transfers `victim_count - victim_error` into `other_suppressed` under item 6.

The cap and bound are therefore an admission filter ahead of the summary, never a post-hoc adjustment of it. An implementation that increments a named entry first and subtracts capped traffic afterwards does not conform: the item-5 lower bound would then have counted traffic the floor rules forbid, and AC-CAT-13's single-principal invariant would not hold.

**(b) Provider supply.**

- `distinct_provider_offer_count` — the number of DISTINCT providers whose SPEC-047 admission events record an offer naming this catalog key or a served model reference that matches one of its verified artifacts, over the trailing 30 days. Derived from coordinator admission events, aggregated only: no provider id, pseudonym, hardware fingerprint, or per-provider row may appear in the intake record. Offers from providers under an active route, trust, payout, or registration sanction MUST be excluded (SPEC-047-R009, the aggregate authority; SPEC-047-R007 for the offer path). **[v0.10.4]** "Under an active route, trust, payout, or registration sanction" is DEFINED, for this signal, by the SPEC-047 v0.1.6 closed current-state predicate `provider_intake_sanctioned(provider_id, at)` — route: admission rejection or canary sanction; trust: no active hardware-trust root; payout: vacuous until SPEC-016 defines a per-provider payout sanction; registration: a revoked provider token with no active token — evaluated at the aggregate's build time, so a provider sanctioned after offering is excluded with every offer it recorded. The count MUST be reported as **suppressed** below the effective k-anonymity floor — `INTAKE_K_ANONYMITY_MIN` (§16.4, default `3`) — so a two-provider interest cannot be read back as an identification of those providers. `INTAKE_K_ANONYMITY_MIN` is **owned by SPEC-023**, not borrowed from SPEC-017: it is the minimum that applies to BOTH this signal and the §16.2(a) `unmatched_model_request_count` signal. SPEC-017 MAY select a HIGHER floor for the signal it owns and MUST NOT select a lower one (§16.7); it never lowers the floor applied here.
- **A suppressed provider count satisfies nothing.** `INTAKE_OFFER_FLOOR` may be satisfied only by an UNSUPPRESSED `distinct_provider_offer_count`. A suppressed count MUST NOT be treated as "at least k", MUST NOT be unsuppressed for the comparison, and MUST NOT satisfy the offer floor under any circumstances. `INTAKE_OFFER_FLOOR >= INTAKE_K_ANONYMITY_MIN` MUST hold in every configuration; a release whose configured offer floor is below the effective k-anonymity floor fails closed at generation, because such a configuration would make the floor satisfiable only by counts the privacy rule forbids reporting.
- **This signal is available NOW.** `distinct_provider_offer_count` is derived from coordinator-owned SPEC-047 admission events, which are coordinator admission data and not a SPEC-017 stats field. It is therefore NOT gated on the SPEC-017 amendment that §16.7 requires before `unmatched_model_request_count` may satisfy any floor: provider-supply intake is usable in the first release that implements §16, with the SPEC-023-owned `INTAKE_K_ANONYMITY_MIN` as its suppression floor. **[sourced v0.10.4]** The signal is read from SPEC-047 v0.1.6 `GET /admin/model-admission/intake` (`model_admission_intake_offer_counts.v1`, trailing 30 days, sanction-excluded, suppressed below `k_anonymity_min`), whose counting rule — the offer-time `intake_model_key` resolution of the offer's signed artifact hashes against every candidate-catalog row and verified artifact names the key (so a key the catalog has not yet admitted is countable); a provider counts only while eligible (unsanctioned and, where hardware trust is operated, holding an active trust root); later withdrawal or revocation does not un-count — is the one authority for "an offer naming this catalog key or a served model reference that matches one of its verified artifacts".

**(c) Hardware fit.**

- `fleet_fit_fraction(artifact)` — the fraction of providers active in the trailing 30 days whose reported `ram_gb` satisfies the §5 headroom rule for that artifact: `artifact.min_ram_gb <= ram_gb - safety_margin_gb`, with `safety_margin_gb = 4`. Computed per artifact, because §3.7.4 makes `min_ram_gb` per-artifact. A key's fit is the maximum over its verified artifacts. **[sourced v0.10.4]** The fleet input is the SPEC-017 v0.2.1 §5.2b.6 `fleet_ram` histogram of the same `/v1/stats/intake` response: active providers bucketed by unified-memory class floor, classes below `k_anonymity_min` suppressed. The fraction is evaluated conservatively from that object — `Σ provider_count` over unsuppressed classes with `ram_gb_floor − safety_margin_gb ≥ artifact.min_ram_gb`, divided by `provider_total`; a suppressed class contributes zero fit and stays in the denominator — and recorded as `fleet_fit_fraction_ppm = floor(floor(fraction × 1 000 000) / 50 000) × 50 000` — the exact ratio floored to a 50 000 ppm (5%) grid, because the manifest is public while the fleet count is not, and an exact ppm over a small `provider_total` reproduces the ratio (583 333 ppm is 7 of 12) — compared against `INTAKE_FLEET_FIT_MIN_PCT × 10 000` (the threshold is a percentage; the recorded value is ppm; 25% is 250 000 ppm); `fleet_fit_absent_reason: "no_observations"` when `provider_total` is zero. The histogram is materialized once per 30-day period (SPEC-017 §5.2b.6), so two reads within one period carry identical `fleet_ram` bytes.
- `tier_target` — the operator's named hardware-tier target for the release, an explicit statement of which part of the fleet the release is trying to serve. Its default is stated in §16.4.

**(d) Pool-proven evidence [v0.22.7].** `pool_proven_evidence`, defined and consumed only under §16.9 (`SPEC-023-R026`). It is absent for every key without an exact artifact pair in the SPEC-047-R012 aggregate, and its absence blocks nothing.

### 16.3 The intake rule

**SPEC-023-R006:** Catalog intake MUST follow this rule. Its thresholds are operator-tunable release policy; the rule's shape, its preconditions, and its tier boundary are normative.

**SPEC-023-R008:** A market-pegged catalog release in **this** revision MUST ship FeedSchema-A + Score-A + MoneyTable-A: author per-model prices and demand from one OpenRouter snapshot under §3.3.2 / §3.4 / §4, no apply, published feed keys unchanged, yaml byte-parity, `RateFor` still yaml. Score-B and FeedSchema-B are later belts and MUST NOT be enabled against FeedSchema-A bytes. Malibu served-token counts MUST NOT enter scoring or a market-pegged sign. Issue #1483 remains a separate 16 GB RAM-class safety rail.

**Admission to `listed`.** A model key MAY be admitted as `listed` in a release when P1-P4 hold AND at least one of the following demand-or-supply terms is satisfied:

- `openrouter_demand_rank != null AND openrouter_demand_rank <= INTAKE_DEMAND_RANK_MAX`; or
- `distinct_provider_offer_count >= INTAKE_OFFER_FLOOR`; or
- `unmatched_model_request_count >= INTAKE_BUYER_REQUEST_FLOOR`; or
- **[v0.22.7]** the key's artifact is *pool-proven* under §16.9 (`SPEC-023-R026`), which carries its own additional preconditions;

AND at least one of the following fit terms is satisfied:

- `fleet_fit_fraction >= INTAKE_FLEET_FIT_MIN_PCT`; or
- the key's best-fitting verified artifact fits the release's declared `tier_target`.

`listed` grants exactly what §3.2's ladder table says it grants: discovery, SPEC-047 `catalog_matched` identity against a verified artifact hash, `sandbox_probe_only` and `network_visible_unpriced` admission, and nothing that pays. **No `rate_class` and no rate-card row is required to be `listed`.** This is the point of the tier: identity is cheap, price is a commitment.

**Promotion to `recommendable`.** A `listed` key, or a key this release admits, MAY be promoted only when all of:

- **[v0.22.61]** it is `listed` in a prior release, OR it was absent from the previous release or `candidate` in it and this release admits it under the admission rule above and promotes it in the same release (§16.8 `admit_recommendable`; such a key meets every admission AND every promotion condition below). A key `blocked` in the previous release MUST be admitted as `listed` first;
- it declares a §3.3.1 `rate_class` that resolves, by explicit row or class expansion, to a published rate-card row (§3.3.1 rule 7);
- its demand-rank row carries `recommendable: true` (§3.4, §5);
- the §3.2 bench-provenance rules and the §5 eligibility gates are satisfied unchanged — in particular an `omlx_seeded` row MUST NOT be promoted, and the §12 Stage-2 promotion automation remains defined-but-deferred and is NOT activated by this revision;
- the operator explicitly admits it. **Promotion is an operator decision. No combination of §16.2 signals promotes a row automatically.**

**Demotion and blocking.** The operator MAY demote `recommendable` to `listed`, or move any row to `blocked`, at any time and for any reason, without satisfying any threshold. Withdrawal is always cheaper than admission.

### 16.4 Thresholds and defaults

| Knob | Default | Rationale |
|---|---:|---|
| `INTAKE_DEMAND_RANK_MAX` | `100` | An external-market rank floor generous enough to admit real buyer demand for models macprovider has never served (FM-2), narrow enough to exclude the long tail. Rank is a floor, never a weight. |
| `INTAKE_OFFER_FLOOR` | `3` | Three DISTINCT providers independently offering the same key is real supply-side signal and is at or above the effective k-anonymity floor. One or two providers is an anecdote and is reported as suppressed. `INTAKE_OFFER_FLOOR >= INTAKE_K_ANONYMITY_MIN` MUST hold; a configuration below it fails the release closed (§16.2(b)). |
| `INTAKE_K_ANONYMITY_MIN` | `3` **(fixed in v0.10.4)** | The SPEC-023-owned k-anonymity floor, applying to BOTH `distinct_provider_offer_count` (§16.2(b)) and the SPEC-017-owned `unmatched_model_request_count` (§16.2(a) item 9). **[v0.10.4] Exception to the release-policy rule below: this knob is NOT operator-tunable in this revision.** Both sources suppress against it and omit the cardinality a consumer would need to re-suppress at a higher floor, so a release that records any other value fails closed at generation, and raising it requires a lockstep amendment of this SPEC, SPEC-017, and SPEC-047. An aggregate below it is reported as suppressed rather than as a small number, and a suppressed aggregate satisfies no floor. Three is the smallest value at which an aggregate cannot be read back as "this one provider" or "these two providers", and it is the floor the intake rule's own `INTAKE_OFFER_FLOOR` default already assumes. SPEC-017 MAY require a higher floor for the signal it owns and MUST NOT require a lower one (§16.7); no SPEC-017 amendment is needed for this default to apply to provider-offer intake. |
| `INTAKE_BUYER_REQUEST_FLOOR` | `250` | Roughly 0.2% of the trailing-30-day paid request volume at the time of this revision (~130k requests). Low enough to notice a real unserved model, high enough that incidental typos and single-integration probing do not clear it. |
| `INTAKE_UNKNOWN_KEY_BUCKETS` | `64` | Space-Saving summary capacity: the number of named unknown-model-key buckets retained per rollup window (§16.2(a) item 4). The requested model string is buyer-controlled, so the bucket count must be a constant rather than a function of traffic. 64 is far more than the number of models a monthly intake review can consider, and it sets the algorithm's guarantee: any key exceeding 1/64 of the window's eligible request volume is monitored. Everything else collapses into `other_suppressed`. |
| `INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET` | `64` | Distinct principal tokens tracked per retained bucket per window (§16.2(a) item 8). Bounds principal-fanout state at `INTAKE_UNKNOWN_KEY_BUCKETS * INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET` = 4096 counters in the default configuration, independent of how many principals a caller can mint. At the default cap of 25 requests per principal, 64 tracked principals is more than twice the ten independent principals the floor already requires, so the bound cannot silently suppress a genuine multi-buyer signal. |
| `INTAKE_UNKNOWN_KEY_DISTINCT_CAP` | `10000` | Saturation point for `other_suppressed.distinct_key_count` (§16.2(a) item 6). The counter is a key-churn indicator, never a floor input, so it needs an upper stop rather than accuracy; saturating flags "fanout is happening" without a cardinality sketch and without unbounded state. |
| `INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT` | `10%` | Maximum share of `INTAKE_BUYER_REQUEST_FLOOR` that one principal — buyer account, partner key, or source class — may contribute to one bucket in one window (§16.2(a) item 7, applied at step S4 of the §16.2(a) processing order); 25 requests at the default floor. Clearing the floor therefore requires at least ten independent principals, which makes a single integration's traffic — accidental or deliberate — structurally unable to admit a key. **[v0.10.4] Bounded at 10:** the value is in `[1, 10]` and a release or coordinator configuration above it fails closed — the "ten independent principals" property is the privacy argument, not a default. |
| `INTAKE_FLEET_FIT_MIN_PCT` | `25%` | A key must be servable by a meaningful minority of the active fleet, or it is a catalog row nobody can fill. |
| `tier_target` | `<= 16 GB` | The live fleet is dominated by 8-16 GB Macs (13 of 24 observed hardware profiles), while only 3 catalog rows fit at or under 16 GB. The default target is therefore the under-covered small-RAM tier until that is no longer true. |
| `INTAKE_COLDSTART_SLOTS` | `1` | Per release, the operator MAY admit up to this many new `listed` rows on P1-P4 plus the fit term alone, with no demand-or-supply term, when the declared `tier_target` is under-covered. The slot is a **discretionary permission, not a reservation**: it permits an admission the demand-or-supply disjunction would otherwise refuse; it never obliges the operator to admit anything, and an unused slot does not accumulate. This is the explicit cold-start escape hatch (FM-2). |
| `INTAKE_POOL_PAID_REQUEST_FLOOR` | `100` | **[v0.22.7, §16.9]** Buyer-final, positively credited, undisputed pool-manifest requests for one exact artifact pair in the trailing 30 days. Sized so a pool-proven key has served real paid traffic across at least `INTAKE_OFFER_FLOOR` distinct owner accounts, not a single trial. |

Every threshold above except `INTAKE_K_ANONYMITY_MIN` (fixed at 3 in v0.10.4, see its row) is release policy the operator may change; each change MUST be recorded in the release notes for the release that applies it. Release notes alone do not make an intake decision reconstructible, because the decision also depends on the signal VALUES it was taken against; §16.8 defines the release-bound record that carries those values, and reconstructibility is claimed there and only there.

### 16.5 Cadence

Catalog releases that ADD or PROMOTE rows run on a **fixed monthly cadence**. Batching intake into one dated release keeps the expensive part of a catalog change — the signed release cut, the fixture churn documented in the release runbook, the fleet-wide feed rollout — to a predictable twelve times a year instead of once per model.

**Out-of-band releases are permitted only for `blocked` transitions** — withdrawing a row for safety, licensing, runtime breakage, or economics. An out-of-band release MUST NOT add a new row, promote a row, change a `rate_class`, or change a published rate. Withdrawal must never wait for a cadence; admission must never jump one.

### 16.6 Goodhart mitigations for intake

`RESEARCH_229` names the two failure modes an intake signal is most likely to reproduce. Both are addressed structurally, not by tuning.

**FM-1 — winner-take-all herding on rank.** The memo's scenario is that a strong rank signal collapses every provider's recommendation onto one row and destroys catalog coverage. Intake cannot reproduce it, because every §16.2 signal is a **floor, not a weight**: a key either clears `INTAKE_DEMAND_RANK_MAX` or it does not, and clearing it by a wide margin buys nothing extra. Intake produces a SET of admitted keys, never an ordering, and it never touches §4's `raw_score`. The existing M3 cold-start floor and M4 lifecycle-state mitigations are unchanged. Most importantly, intake admits to `listed`, and a `listed` row is never a paid default — so even a fully gamed intake signal cannot herd a single provider's recommendation, let alone the fleet's. The one place rank could still herd is promotion to `recommendable`, and that is gated on an explicit operator decision (§16.3) rather than on any threshold.

**FM-2 — cold-start exclusion for new rows.** The memo's scenario is a demand signal defined as macprovider's own served traffic, which is structurally zero for any model the fleet cannot yet serve, so the row is never installed, never served, and never demanded — a self-fulfilling exclusion. Four properties of §16 break that loop:

1. The primary demand term is `openrouter_demand_rank`, an EXTERNAL market prior. A model macprovider has never served can clear it on day one.
2. `unmatched_model_request_count` counts authenticated requests whose normalized key is **not a `listed` or `recommendable` row** of the admitted catalog release (SPEC-017 §5.2b.2 — a catalog property, not a pool one: an admitted key no provider serves is capacity, a served non-catalog key is demand). It is the inverse of a served-traffic metric: it goes UP precisely for the models the cold-start loop would otherwise silence.
3. The demand-or-supply terms are a disjunction, so provider-side interest alone (`distinct_provider_offer_count`) can admit a key with no buyer history at all — which is exactly how a BYOM candidate becomes a catalog identity.
4. `INTAKE_COLDSTART_SLOTS` **permits** up to one `listed` admission per release on hardware-fit and verified-artifact evidence alone, so an under-covered hardware tier can be filled with no demand evidence whatsoever. It is a discretionary operator permission and not a reserved slot (§16.4): the cold-start loop is broken by the fact that a route exists at all, not by an obligation to use it every release.

The `listed` tier is itself the deepest mitigation for both modes: it lets a model accumulate real evidence — providers offering it, buyers requesting it, probes exercising it — while it is visible and matchable but not yet priced. That is the observation window the cold-start loop previously had no way to open.

### 16.7 Ownership boundary

§16 is catalog-admission policy owned by SPEC-023. It does not create a routing rule (SPEC-002), a billing rule (SPEC-005), an admission state (SPEC-047-R001), a receipt or settlement rule (SPEC-022), or a buyer-visibility rule (SPEC-006, SPEC-047-R005). The `unmatched_model_request_count` signal is specified here but is OWNED by SPEC-017: its wire shape, redaction, k-anonymity floor value, rollup window, and endpoint are that SPEC's to define, and this section is the contract that implementation must satisfy.

That ownership split does not send the field's safety invariants away with it. The §16.2(a) field contract — eligible-request filtering, `NormalizeModelKey` normalization before bucketing, the closed `[a-z0-9._/-]{1,128}` key grammar, the named Space-Saving summary at capacity `INTAKE_UNKNOWN_KEY_BUCKETS` with its deterministic eviction and its conservative-lower-bound floor semantics, the single `other_suppressed` overflow bucket in its exact closed four-field shape `{request_count, request_count_saturated, distinct_key_count, distinct_key_count_saturated}` with per-counter saturation flags (item 6), the `INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT` per-principal cap accounted through an opaque window-scoped token bounded at `INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET`, the transient-only handling of the raw principal identifier and the destruction of that token key at window close (item 10), suppression at or above `INTAKE_K_ANONYMITY_MIN`, and the rule that suppressed, overflow, capped, and upper-bound counts never satisfy `INTAKE_BUYER_REQUEST_FLOOR` — is normative HERE, because it is what makes the signal safe to admit a catalog identity on. **SPEC-017 MUST adopt that exact contract by amendment before `unmatched_model_request_count` may satisfy any intake floor.** Until that amendment lands, the signal is absent for intake purposes even if some implementation emits a field of that name, and the intake rule falls through to its other demand-or-supply terms. **Whether the amendment has landed is read from `specs/CONFORMANCE.json`** — the SPEC-017 version of record there at or above `0.2.1` — never from a manifest's own claim: from that version the generator REJECTS `unmatched_model_request_absent_reason: "spec017_amendment_not_landed"` (an unreadable endpoint is `source_unavailable`), and before it the generator rejects a non-null buyer-demand signal. **[v0.10.4]** SPEC-017 v0.2.1 is that amendment (§5.2b adopts items 1–10 and S1–S5 verbatim, fixes the eligibility flags, principal, window, wire shape, endpoint, and a k-anonymity floor of 3). From a coordinator serving SPEC-017 v0.2.1, the signal MAY satisfy `INTAKE_BUYER_REQUEST_FLOOR`; against an older coordinator it stays absent with `unmatched_model_request_absent_reason: "spec017_amendment_not_landed"`. SPEC-017 remains free to specify a stricter bound, a lower cap, or a higher k-anonymity floor; it may not specify a weaker one, and in particular it may not specify a k-anonymity floor below `INTAKE_K_ANONYMITY_MIN` (§16.4), which is SPEC-023's own minimum and is not delegated. That ownership split covers `unmatched_model_request_count` ONLY: `distinct_provider_offer_count` (§16.2(b)) is coordinator-owned SPEC-047 admission data, is not a SPEC-017 stats field, and is therefore usable for intake without waiting for any SPEC-017 amendment.

### 16.8 Intake decision record (release-bound)

Recording the §16.4 thresholds in release notes says what the rule WAS; it does not say what the rule was applied TO. An intake decision also depends on the evaluated signal values, the window they were measured over, whether a signal was suppressed, which admission clause was selected, and whether a cold-start slot was used. Those are the inputs an auditor needs to re-run the §16.3 rule and reach the same verdict, and none of them survives in release notes. §16.8 defines the record that carries them.

**The `intake-decision` manifest.** A release that admits any key to `listed` or promotes any key to `recommendable` MUST commit an `intake-decision.json` with the release inputs, and MUST record its lowercase 64-hex digest as `intake_decision_sha256` in that release's §3.7.8 ledger row. It is authoring and audit evidence, not a served feed: like `rate-card-source.json` (§3.3.1 rule 3) it is **never served, never baked into a CLI release payload, and never bound in `release.json`**, so it adds no feed name to any exact-set check. Its authority is the ledger digest.

The manifest is a **closed schema at every level**. An unknown key, a missing key, or a wrong-typed value MUST fail the release closed before signing, exactly as an invalid feed does.

```json
{
  "schema_version": "macprovider.intake-decision.v1",
  "release_id": "published-2026-09-02-gpt-oss-120b-v1",
  "generated_at": "RFC3339 timestamp",
  "thresholds": {
    "INTAKE_DEMAND_RANK_MAX": 100,
    "INTAKE_OFFER_FLOOR": 3,
    "INTAKE_BUYER_REQUEST_FLOOR": 250,
    "INTAKE_UNKNOWN_KEY_BUCKETS": 64,
    "INTAKE_UNKNOWN_PRINCIPALS_PER_BUCKET": 64,
    "INTAKE_UNKNOWN_KEY_DISTINCT_CAP": 10000,
    "INTAKE_UNKNOWN_KEY_PRINCIPAL_CAP_PCT": 10,
    "INTAKE_K_ANONYMITY_MIN": 3,
    "INTAKE_FLEET_FIT_MIN_PCT": 25,
    "INTAKE_COLDSTART_SLOTS": 1,
    "tier_target": "<= 16 GB"
  },
  "decisions": [
    {
      "model_key": "<normalized model key>",
      "action": "admit_listed",
      "observation_window_start": "RFC3339 timestamp",
      "observation_window_end": "RFC3339 timestamp",
      "as_of": "RFC3339 timestamp",
      "signals": {
        "openrouter_demand_rank": 42,
        "demand_rank_absent_reason": null,
        "demand_rank_source_sha256": "<64-hex digest of the signed demand-rank feed bytes>",
        "distinct_provider_offer_count": 4,
        "distinct_provider_offer_suppressed": false,
        "distinct_provider_offer_absent_reason": null,
        "distinct_provider_offer_source_sha256": "<64-hex digest of the privately retained model_admission_intake_offer_counts.v1 response bytes>",
        "distinct_provider_offer_window_start": "RFC3339 timestamp",
        "distinct_provider_offer_window_end": "RFC3339 timestamp",
        "unmatched_model_request_count": null,
        "unmatched_model_request_suppressed": false,
        "unmatched_model_request_absent_reason": "incomplete_window",
        "unmatched_model_request_source_sha256": "<64-hex digest of the privately retained macprovider.stats-intake.v1 response bytes>",
        "unmatched_model_request_window_id": null,
        "unmatched_model_request_window_start": null,
        "unmatched_model_request_window_end": null,
        "fleet_fit_fraction_ppm": 300000,
        "fleet_fit_absent_reason": null,
        "fleet_fit_source_sha256": "<64-hex digest of the same privately retained macprovider.stats-intake.v1 response bytes>",
        "fleet_fit_window_start": "RFC3339 timestamp",
        "fleet_fit_window_end": "RFC3339 timestamp"
      },
      "admission_clause": "provider_offer",
      "fit_clause": "fleet_fit",
      "coldstart_slot_used": false,
      "listed_since": null,
      "promotion": null,
      "operator_decision": "admitted",
      "operator_role": "<operator role identifier>"
    },
    {
      "model_key": "<normalized model key>",
      "action": "promote_recommendable",
      "observation_window_start": null,
      "observation_window_end": null,
      "as_of": "RFC3339 timestamp",
      "signals": null,
      "admission_clause": null,
      "fit_clause": null,
      "coldstart_slot_used": false,
      "listed_since": "RFC3339 timestamp",
      "promotion": {
        "rate_class": "class-8b",
        "rate_row_resolved": true,
        "rate_card_source_sha256": "<64-hex digest of the rate-card-source.json bytes>",
        "demand_rank_recommendable": true,
        "demand_rank_source_sha256": "<64-hex digest of the signed demand-rank feed bytes>",
        "bench_provenance_source": "measured_single_host",
        "operator_admission_reference": "<release-notes anchor or ticket id, no identity>"
      },
      "operator_decision": "promoted",
      "operator_role": "<operator role identifier>"
    }
  ]
}
```

**Field rules (normative).**

1. **One entry per changed key.** `decisions` MUST contain exactly one element for every key the release adds as `listed` or promotes to `recommendable`, and no element for any other key. `action` is the closed enum `admit_listed` | `promote_recommendable` | `admit_recommendable` **[v0.22.61]**: `admit_listed` for a key absent from the previous release and `listed` now, `promote_recommendable` for a key `listed` in the previous release and `recommendable` now, and `admit_recommendable` for a key absent from the previous release, or `candidate` in it, and `recommendable` now (listed and promoted in one release). A key `blocked` in the previous release that is `recommendable` now fails closed: it takes `admit_listed` first. The generator reads the previous release's per-key `runtime_status` from the same authenticated previous catalog that gives its tiers and fails closed when it cannot. A release that changes a row's tier without a matching entry fails closed at generation. Demotions and `blocked` transitions need no entry: withdrawal satisfies no threshold and is always cheaper than admission (§16.3).
2. **Evaluated values or authenticated digests, never both absent.** Each signal is recorded as the VALUE the decision was taken against, together with the digest of the authenticated snapshot that value was read from. **[v0.10.4]** Each `*_source_sha256` is the lowercase 64-hex SHA-256 of the EXACT bytes of that source: `demand_rank_source_sha256` over the signed `demand-rank.json` bytes bound in the release, `unmatched_model_request_source_sha256` and `fleet_fit_source_sha256` both over the one `GET /v1/stats/intake` response body the decision read (the two digests of one entry are therefore equal when both signals are present), and `distinct_provider_offer_source_sha256` over the `GET /admin/model-admission/intake` response body. A digest is **non-null whenever its source was read** — a suppressed, empty, or incomplete result is still a result of an authenticated response and keeps that response's digest — and `null` only when the source did not exist or could not be read (`spec017_amendment_not_landed`, `source_unavailable`); `unmatched_model_request_source_sha256` and `fleet_fit_source_sha256` are therefore equal whenever both are non-null. Every signal has its own `*_absent_reason` field, present in every `admit_listed` and `admit_recommendable` entry: `demand_rank_absent_reason` (closed enum `unranked`), `distinct_provider_offer_absent_reason` (`suppressed` | `no_observations` | `source_unavailable`), `unmatched_model_request_absent_reason` (`spec017_amendment_not_landed` | `suppressed` | `no_observations` | `incomplete_window` | `source_unavailable`), and `fleet_fit_absent_reason` (`no_observations` | `source_unavailable`). `source_unavailable` records that the source endpoint was disabled, stale (503), unauthorized, or unreachable at `as_of`; `incomplete_window` that the `/v1/stats/intake` response held no complete window qualifying under §16.2(a); `suppressed` on the unmatched signal is unreachable from a SPEC-017 v0.2.1 source (which omits sub-k keys) and is retained for a source that reports suppression per key. A signal that was not available is recorded as `null` with its `*_absent_reason` set to one of its enum values; the `*_absent_reason` field is `null` exactly when the signal value is non-null and non-null exactly when the value is `null`, so an absent signal can be neither silently omitted nor recorded without its reason. Rules 2, 4, and 6 govern the `signals` object, `admission_clause`, `fit_clause`, and `coldstart_slot_used` of `admit_listed` and `admit_recommendable` entries; for `promote_recommendable` entries see rule 6a.
3. **Windows and as-of are explicit, per signal.** Each coordinator-derived signal carries its OWN window in `signals`: `distinct_provider_offer_window_start`/`_end` (the SPEC-047 response's `window_start`/`window_end`), `fleet_fit_window_start`/`_end` (the `/v1/stats/intake` `fleet_ram` bounds), and `unmatched_model_request_window_id`/`_start`/`_end` (the selected SPEC-017 complete window's `window_id` and bounds; `window_end` is that window's recorded close, never `null` for a non-null signal); the offer and fleet pairs are `null` exactly when their signal's `*_source_sha256` is `null`; the unmatched triple is non-null exactly when a complete SPEC-017 window was SELECTED under §16.2(a) — so it is non-null for a `no_observations` result read from a selected window, and `null` (with a non-null digest) for `incomplete_window`, and `null` (with a null digest) for `spec017_amendment_not_landed` and `source_unavailable`; a non-null unmatched signal value requires all three non-null. The top-level `observation_window_start` is the earliest and `observation_window_end` the latest of the non-null signal window bounds — the envelope, recorded for readers, never a substitute for the per-signal bounds — and both are `null` exactly when the entry has no non-null windowed signal (a `demand_rank` + `tier_target` admission, or a `promote_recommendable` entry); `as_of` is when the operator evaluated the signals; all are RFC3339 UTC with second precision in the one form `YYYY-MM-DDTHH:MM:SSZ` (no offset, no fraction), in the manifest and in every retained source, so a window recorded here equals its source's window by byte equality; a served SPEC-017 window is exactly 30 days and a response holds at most three, and the generator rejects any other form. **One cadence period is 31 days** (31 × 86 400 seconds, the longest calendar month): a decision in which ANY non-null signal's window ends more than 31 days before `as_of` fails closed: stale evidence is not evidence.
4. **Suppression state is recorded, and a suppressed signal decides nothing.** `distinct_provider_offer_suppressed` and `unmatched_model_request_suppressed` record whether the aggregate was below the effective k-anonymity floor (§16.2(b), §16.2(a) item 9). A suppressed signal MUST record `null` as its value — never the small number it suppressed — and MUST NOT be named as `admission_clause`. A manifest naming a suppressed signal as the selected clause fails closed. **[v0.10.4]** The manifest is public while both coordinator sources are private, so it never distinguishes "one or two providers" from "none" for a named key: `distinct_provider_offer_suppressed` and `unmatched_model_request_suppressed` are always `false`, a suppressed SPEC-047 row and an absent row both record `null` with `distinct_provider_offer_absent_reason: "no_observations"`, and a key with no SPEC-017 bucket records `no_observations` likewise. The `suppressed` absent-reason values and the two boolean fields stay in the closed schema for a source that may report key-attributable suppression to a private reader; against the v0.10.4 sources they are unreachable, like `offer_rejected` in SPEC-047.
5. **Every §16.4 knob is recorded, at the value in force for THIS release.** `thresholds` is a closed object containing every knob of the §16.4 table, with no omissions and no additions. Adding a knob to §16.4 in a later revision extends this object and bumps `schema_version`. **[v0.22.25]** Removing a knob narrows this object in place under the current `schema_version` values: v0.22.25 removed `INTAKE_MIN_LISTED_DAYS` from both v1 and v2 without a version bump, because the generator validates only the release's own committed manifest, and a historical manifest stays bound by its §3.7.8 ledger digest and validated by the generator at its release commit. A manifest that still carries a removed knob fails the closed schema.
6. **Selected clause and cold-start use are explicit (`admit_listed`).** For an `admit_listed` entry, `signals` is the closed object above, `admission_clause` is the closed enum `demand_rank` | `provider_offer` | `buyer_request` | `coldstart_slot` and names the ONE demand-or-supply term the operator relied on, `fit_clause` is `fleet_fit` | `tier_target`, and `promotion` is `null`. `coldstart_slot_used` is `true` exactly when `admission_clause` is `coldstart_slot`, and at most `INTAKE_COLDSTART_SLOTS` entries of one release may set it. `listed_since` is the RFC3339 time the key entered `listed`, REQUIRED and non-null for `promote_recommendable` (the record of when the key entered `listed`; it is not after `as_of`) and `null` for `admit_listed` and `admit_recommendable`. **[v0.22.61]** An `admit_recommendable` entry satisfies this rule exactly as an `admit_listed` entry does, except that `promotion` is the rule 6a object and `operator_decision` is `promoted`.
6a. **Promotion entries record what promotion actually depends on.** §16.3 makes promotion an operator decision that no §16.2 signal produces, so a `promote_recommendable` entry MUST set `signals`, `admission_clause`, and `fit_clause` to `null`, `coldstart_slot_used` to `false`, and `promotion` to a closed object with exactly: `rate_class` (a §3.3.1 enum value), `rate_row_resolved` (MUST be `true`; a promotion whose rate class does not resolve to a published rate row fails closed, §3.3.1), `rate_card_source_sha256`, `demand_rank_recommendable` (MUST be `true`, §3.2), `demand_rank_source_sha256`, `bench_provenance_source` (a §3.2 `bench_gate.provenance.source` value other than `omlx_seeded`, §12), and `operator_admission_reference` (a release-notes anchor or ticket id carrying no identity), plus, only on a first promotion whose buyer-UX conformance record is owed, `conformance_owed: true` (§16.11 rule 4; the key's one optional member, whose only value is `true`). Every key of every `decisions` element is present in every entry — the closed schema is the same for both actions; which fields are `null` is fixed by `action`, and an entry whose null pattern does not match its `action` fails closed. **[v0.22.61]** An `admit_recommendable` entry carries this `promotion` object, validated by every condition above, together with the rule 6 admission fields; missing either half fails closed.
7. **The operator decision is named.** `operator_decision` is the closed enum `admitted` | `promoted` (`promoted` for `promote_recommendable` and `admit_recommendable`), and `operator_role` names the operator role that took it. Promotion remains a human decision no signal makes (§16.3); this field records that it was taken, not that it was derived.
8. **No identity, ever.** The manifest carries aggregates and digests only. No provider id, pseudonym, or hardware fingerprint; no buyer account, API key, or IP address; no raw principal identifier and no §16.2(a) item-7 principal token, in any field, hashed or otherwise. It is a release artifact, and the §16.2 privacy invariants apply to it exactly as they apply to the aggregator that produced its inputs.
9. **[v0.10.4] Source responses are retained privately and re-derived.** A digest alone proves which bytes were read, not what they said, so every coordinator source the manifest cites is retained byte-exact — but NOT in the repository: `/v1/stats/intake` is private to allow-listed keys and `/admin/model-admission/intake` to operator credentials, and this repository is public, so committing either response would republish what those credentials protect. The sources live in the operator's **private intake audit store**, a directory outside the repository (`$MACPROVIDER_INTAKE_AUDIT_DIR/<release_id>/`, default `~/.config/macprovider/intake-audit/<release_id>/`, mode `0700`): `stats-intake.json` (the one `macprovider.stats-intake.v1` response) and `model-admission-intake.json` (the one `model_admission_intake_offer_counts.v1` response); the demand-rank source is the release-bound signed `demand-rank.json` itself. The manifest and its digests are the public record; the retained bytes are the operator's attestation of what the coordinator served. **Retention lifecycle.** Each source file is fetched with `Accept-Encoding: identity` (a non-identity `Content-Encoding` is rejected) and written byte-exact, as the unmodified body octets, into `<release_id>/` BEFORE the manifest is authored — the manifest's digests are computed from the retained file, never from a transient buffer — and the store is append-only: a retained file is never modified. **Permissions and retention.** Every file is mode `0600` under a `0700` directory (the generator refuses a retained file readable by group or others); each release's files are kept for at least 24 months after the release's ledger row is written and for as long as any later release still lists the key it admitted, whichever is longer, and are deleted no later than 36 months after the last release that lists that key — the store holds private coordinator data (partner-private demand aggregates, operator-private supply aggregates) and is not retained indefinitely; the store is included in the operator's encrypted backup so a single disk loss does not destroy reconstructibility. Deleting or altering a retained file does not change the public record but breaks reconstructibility for that release; an auditor detects it because a manifest `*_source_sha256` no longer matches any retained source file, and the operator MUST record such a loss in the release notes of the next release. The generator reads the store through `--intake-audit-dir` and MUST verify that each recorded `*_source_sha256` equals the SHA-256 of the committed file, MUST parse each file under its closed schema (rejecting an unknown key), and MUST re-derive every recorded signal value, suppression flag, absent reason, and window from those bytes — the §16.2(a) window selection, the bucket lower bound, the §16.2(b) row, the §16.2(c) class-floor fraction — failing the release closed on any disagreement. A digest that names no retained file, a retained file the manifest does not cite, or a missing audit store when any decision cites a coordinator source, fails closed. This record is an OPERATOR ATTESTATION: bearer authentication proves the caller to the coordinator, not the response's origin to a later auditor, so an auditor with access to the store re-evaluates what the operator retained, and coordinator-origin provenance (a signed response envelope) is a later revision's concern, recorded in §13 Q17.

**Reconstructibility.** With this manifest, its ledger-recorded digest, and the release's signed feeds, an auditor can re-evaluate the §16.3 rule for every key the release changed and reach the same verdict without trusting the generator that produced the release — the same standard §3.7.8 sets for the cross-release `artifact_id` rebinding check. That is where the reconstructibility claim of §16 lives; §16.4's release-notes rule alone does not carry it (AC-CAT-21).

### 16.9 Pool-proven intake and graduation (SPEC-023-R026)

**Implementation status [v0.22.19].** The producers and the consumer exist: the coordinator serves the SPEC-047-R012 `GET /admin/model-admission/pool-proven` aggregate, records the SPEC-047-R011 `model_admission_probe_evidence.v1` known-answer evidence and links it from pool bindings, and `scripts/catalog-release.py` validates `macprovider.intake-decision.v1` and `macprovider.intake-decision.v2`. `catalog-release.py intake-pool-proven-value --release-id <id> --model-key <key> [--artifact-hash <hex>]` prints the closed pool-proven value for a key from the retained frame and the committed artifact feed source, so the operator records the frame and the decision but never assembles the value by hand. A pool model reaches the global catalog through this clause or through the existing §16.1-§16.5 intake; its pool earning is unaffected meanwhile (SPEC-042-R015).

**Ownership.** SPEC-047 owns the producers: the offer-time hash-derived `intake_model_key` (`artifact/<artifact_hash_algorithm>/<artifact_hash>`) and the opt-in `model_admission_intake_offer_counts.v2` frame (SPEC-047-R009), the pool-proven aggregate `model_admission_pool_proven.v1` (SPEC-047-R012), and the known-answer evidence record `model_admission_probe_evidence.v1` (SPEC-047-R011). This section owns only how the release generator consumes them and the catalog decision. A generator that reads the v2 offer-count frame MUST treat a hash-derived key only as an exact artifact pair, never as a catalog identity, and MUST reject an unknown schema. A v1 frame stays valid for releases that do not use hash-derived keys.

**Source retention.** A release that cites pool-proven evidence retains the one SPEC-047-R012 response byte-exact as `model-admission-pool-proven.json` in the private intake audit store, under every §16.8 rule 9 obligation (identity encoding, retention before authoring, append-only, `0600`/`0700`, retention lifetime, closed-schema parse, and re-derivation). The generator MUST re-derive every recorded value from that file, select the row for the exact pair, and fail closed on any disagreement, on a missing row, or on a frame whose `generated_at` is more than 24 hours older than, or later than, the release's `generated_at` (the intake decision's `generated_at`). Every recorded value is compared type-exactly with the derived one. **[v0.22.19]** The pair MUST be the `hash_algorithm`/`hash` of a `verified` artifact of the decision's `model_key` in the artifact feed, and the retained frame is parsed closed: rows ascend by algorithm then hash, both counts are null exactly when suppressed, an unsuppressed `distinct_provider_count` is at least `k_anonymity_min`, and a non-null `probe_evaluated_at` lies in the frame's trailing 30 days.

**Pool-proven value.** The closed value recorded for one key is exactly:

```json
{
  "artifact_hash_algorithm": "macprovider.gguf-file.v1",
  "artifact_hash": "<64 lowercase hex>",
  "paid_request_count": 120,
  "distinct_provider_count": 4,
  "suppressed": false,
  "license_id": "Apache-2.0",
  "probe_evidence_digest": "<64 lowercase hex>",
  "probe_evaluated_at": "RFC3339 UTC",
  "window_start": "RFC3339 UTC",
  "window_end": "RFC3339 UTC",
  "source_sha256": "<64 lowercase hex>"
}
```

The first eight fields are the R012 row verbatim, including its nullability: when `suppressed` is `true`, `paid_request_count` and `distinct_provider_count` are `null`, and a suppressed value satisfies no floor. `license_id`, `probe_evidence_digest`, and `probe_evaluated_at` are nullable exactly as in R012. `window_start` / `window_end` are the frame's window, and `source_sha256` is the SHA-256 of the retained file.

**Admission.** A key is *pool-proven* when all of the following hold:

- P1-P4 (§16.1), with P3 satisfied by the operator's reviewed licence record for the recorded non-null `license_id`;
- `suppressed` is `false`, `paid_request_count >= INTAKE_POOL_PAID_REQUEST_FLOOR` (default `100`, §16.4), and `distinct_provider_count >= INTAKE_OFFER_FLOOR`;
- `probe_evidence_digest` is non-null, so a current passing SPEC-047-R011 known-answer record exists for the exact pair; and
- the explicit operator decision recorded in the intake decision below.

An operator MAY publish an out-of-band release that adds only pool-proven keys as `listed`, plus the necessary signed artifact/feed/ledger records; this is the sole addition exception to §16.5. It MUST NOT promote a row, change a rate, or make a row recommendable. Safety blocking remains allowed in the same release. **Pool earning through graduation.** Admitting the pair as `listed` (or authoring a `candidate` row for it) does not end its pool bindings: those tiers pay nothing (§3.2), so SPEC-042-R015 keeps the pool binding as the pair's paid path. Only promotion to `recommendable`, with a verified member usable by a bound runtime class, supersedes the binding for that class (SPEC-047-R011 `pool_manifest_catalog_superseded`) and hands the pair to the catalog path, so earnings move from pool price to catalog price without a gap. A `recommendable` pair can no longer be a pool entry.

**Intake decision v2.** A release that selects the pool-proven clause MUST use `macprovider.intake-decision.v2`. Relative to v1, each `admit_listed` and `admit_recommendable` decision adds nullable `pool_proven_evidence` with exactly the closed value above, and `admission_clause` gains `pool_proven`; the field is non-null exactly when the clause is `pool_proven`, and null for every other clause and every `promote_recommendable` decision. The `thresholds` object adds `intake_pool_paid_request_floor` (the §16.4 `INTAKE_POOL_PAID_REQUEST_FLOOR`, an integer >= 1), present exactly in v2. **[v0.22.19]** P3 for a pool-proven key is satisfied only when the recorded `license_id` is non-null; the operator's reviewed licence record for that identifier remains an operator obligation the generator does not see. Version 1 remains valid for releases that do not select the clause. A generator or verifier MUST reject an unknown field, a v1 record selecting `pool_proven`, a `pool_proven` decision with a missing, suppressed, or null-probe value, a value whose `source_sha256` names no retained file, or a non-pool decision carrying the value.

**Graduation to `recommendable`** still requires every §16.3 promotion condition, a prior release in which the key was `listed` or **[v0.22.61]** a same-release admission recorded as `admit_recommendable`, a published rate row, bench provenance, demand-rank eligibility, and an explicit operator decision. Neither pool paid volume, provider count, nor a passing probe auto-promotes a model. Pool earning is creator-scoped evidence, not permissionless global earning; the latter remains out of scope until SPEC-036 compute-integrity requirements are normatively adopted and implemented.


### 16.11 Buyer-UX conformance gate (v0.22.31, #2107)

`scripts/buyer_ux_conformance.py run` checks one served model through the
gateway the way agentic coding clients use it and writes its record to
`phase3-binary/catalog/autotune/buyer-ux-conformance.json`
(`macprovider.buyer-ux-conformance.v1`, keyed by catalog key). The checks:

| Capability | Checks (all must pass) |
|---|---|
| base (always) | `stop_sequences`, `context_limit_error` (readable 4xx with a code), `finish_reason` (`length` at `max_tokens`) |
| `tools` | `tools_auto` (each call has a non-empty unique `id` and `type:"function"`), `stream_tool_deltas` (an id on each call's first delta, indexes 0..n-1, arguments concatenate to JSON, no reasoning markup in the assembled content, usage chunk), `tool_round_trip` |
| `tool_choice` `required` / named | `tools_required` / `tools_named` (`unsupported` when the model does not serve the mode) |
| `reasoning` | `no_reasoning_leak` (no `<think>` in content; a reasoning model returns `reasoning_content` and `reasoning_tokens`, where "reasoning model" is the model contract's family derivation, not the `/models` flag) |
| `response_format` | `json_object` |
| `/v1/messages` | `messages_beta_thinking` (an `anthropic-beta` header and `thinking`; a reasoning model leads with a thinking block) |
| `/v1/responses` | `responses_function_tool` |

A record's `capabilities` are derived from its checks and nothing else. Two
rules bind them:

1. **Promotion.** `validate_intake_promote_entry` refuses
   `promote_recommendable` unless the key's record exists, was taken against
   the key's served model (its `model` equals the candidate row's served
   model id, compared case-insensitively), its base checks pass, and every
   capability its served model advertises (the coordinator's family
   derivation) passes. The check is `require_buyer_ux_conformance`.
2. **Publication.** The coordinator loads the file from
   `routing.buyer_ux_conformance_path` at start and again on every SIGHUP
   (v0.22.33). It removes from `/v1/models` every capability a recorded
   model failed. A model without a record keeps the derived set. A file
   that is missing, unreadable, malformed or larger than 4 MiB changes
   nothing: the records already in force stay (at start there are none),
   the error is logged, and the coordinator keeps running; the rest of a
   SIGHUP reload still applies. `/healthz` reports
   `buyer_ux_conformance_reloads: true`, the SHA-256 of the file in force
   (`buyer_ux_conformance_sha256`, omitted when none is) and the number of
   models it records (`buyer_ux_conformance_records`).
3. **Delivery.** The file is not a member of the signed catalog release
   and is not signed. It only removes capabilities from the buyer-facing
   list: it carries no price, admission, trust or provider input, and no
   provider CLI reads it. Making it a signed feed would change the release's
   signer set, which `content-gate` assigns to the full provider-app lane,
   so every record change would need a CLI release. Its integrity is the
   reviewed commit, as for `release.json` and `trusted-keys.json`: on Pearl,
   `scripts/ops/catalog-activate.sh` step `buyer_ux_conformance` compares
   origin/main's `buyer-ux-conformance.json` with the `/healthz` digest. When
   they differ it installs that file (root-owned, coordinator group, mode
   0640) at `/opt/macprovider/buyer-ux-conformance.json`, adds
   `routing.buyer_ux_conformance_path` to `coordinator.yaml` in place under
   both Pearl locks, and sends one SIGHUP. A runtime without the reload gets
   one restart instead. Runtime and catalog deploys do not touch the file.
4. **Owed on a first promotion (v0.22.34).** A gateway record needs the
   model served, and only a `recommendable` row serves gateway traffic, so a
   key's first promotion cannot carry a record taken through the gateway. Such
   a promotion, one whose key has no record yet, MAY set
   `promotion.conformance_owed: true` (§16.8 rule 6a). The generator then
   accepts it only when the record file carries a top-level `owed` entry for
   the key, `{"model": <served model id>, "release_id": <promoting release>}`,
   whose `model` equals the candidate row's served model id
   (case-insensitively) and whose `release_id` equals the promoting release. A record that exists always decides: a promotion
   whose record exists and fails is refused with or without the marker. While
   no record names an owed model, the coordinator advertises the base
   capability set only for it on `/v1/models`: `tools: false`, an empty
   `tool_choice`, `reasoning: false` and `response_format: false` (and no
   `tools`, `tool_choice`, `parallel_tool_calls`, `reasoning_effort` or
   `response_format` in `supported_parameters`). `/healthz`
   `buyer_ux_conformance_records` counts every model the file caps, owed
   masks included, so activation tooling can tell a runtime that applies owed
   entries from one that ignores them; `catalog-activate.sh` step
   `buyer_ux_conformance` refuses to report a file with owed entries as in
   force on a runtime that ignores them. After the promoting release is live,
   step `buyer_ux_conformance_owed` stays open until origin/main's record file
   holds a record for every owed key that passes as rule 1 requires and step
   `buyer_ux_conformance` has installed that file. The owed entry may stay
   after the record lands; the record decides.

Live runs happen after a release, against the gateway, as an intake step: for
a key already serving through the gateway, before its promotion entry is
written; for a first promotion, after the promoting release is live, with the
record owed under rule 4. The checker is unit-tested against recorded
responses.
