# Coordinator Release Train — Pearl coordinator / gateway

> **Catalog lane moved to MalibuAI/malibu-core (2026-12-11).** Cutting, signing, renewing, revocation publishing and activation run from malibu-core's `scripts/catalog-content-release.sh`, `scripts/renew-autotune-static-feed.sh`, `scripts/resign-autotune-static.sh`, `scripts/publish-native-mtp-revocations.sh` and `scripts/ops/catalog-activate.sh`; the copies here refuse to run (`catalog-activate.sh` keeps only the read-only `status` and `next` and the `_gateway-proof` that `cli-release.sh` runs). Start from the [catalog release decision tree](https://github.com/MalibuAI/malibu-core/blob/main/docs/runbooks/catalog-release-decision-tree.md).

## Merged, waiting for the next Pearl runtime

- **Open (epic #2617):** turn payouts on. SPEC-016 §9 first: a funded payout wallet with a tested backup, two independent RPC providers, payout limits and alerts. Done when `payout.enabled` is true and a provider has received a USDC payout confirmed on Base.

## Pearl runtime `v1.8.325` — LIVE (2026-12-07)

- **Deployed:** `6ce5a9e0f`, release run `47731870742`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `v1.8.325`, `buyer_hold: false`, no pending stats migrations.
- **Included (PR #2701, `Related: #2688`, `Related: #2682`, merged `6ce5a9e0f`):** Router Backend Phase B — per-model `base_url` / `api_key` (`env:`) / `allow_spillover` configuration with per-upstream circuit breakers, Apple Silicon first -> routed spillover on funded prepaid/allowance accounts with zero-prior-dispatch double proof and cross-path `(account_id, request_id)` dedupe, signed `HttpOnly` `mp_demo_session` (`v2`) cookie binding with `/24` IPv4 / `/64` IPv6 subnet fallback, and `demand_events.served_path = 'routed'` preservation.
- **Catalog & rate card:** signed catalog `published-2026-12-07-router-backend-phase-b-v309` activated via `scripts/ops/catalog-activate.sh` (`CATALOG_PRICING_ACK=a08765a1dd9c64081027f8fab41df3ed754dd3a6b4bc6f4e634980b05ed19f31`, `live_verified`, canary admitted on `v309`, `52` priced rate-card rows plus `default`).
- **Gateway `router_backend`:** activated in Pearl `gateway.yaml` via `PEARL_RUNTIME_TASK=router-backend scripts/ops/pearl-runtime.sh` (`17` models: `4` Phase A + `12` Phase B routed models + `1` `zai-org/glm-5.3-flash-uncensored` spillover entry, config sha256 `ff85d5f9f33b`).
- **Live checks verified:** `GET /v1/models` returns `20` models for funded buyers; `7/7` funded prepaid probes returned HTTP 200 across all 6 new Phase B routes (streaming & non-streaming) plus local Apple Silicon `zai-org/glm-5.3-flash-uncensored`; `routed_holds` closed cleanly (`11` closed, `0` open), `/v1/balance` settled `651` micro-credits across requests `efd4630f-affe-490c-8902-9abfac3f744b`, `9ef5a1f7-7d15-4775-8ce3-4ca60b638493`, `7cf787f6-1592-42d8-a2a6-74bffebca472`, `9abf992a-2e8b-4bf0-a094-958ec978acbe`, `fa182b56-d16d-429f-897a-3fba6b4cab13`, and `118efa05-be0d-4f0b-bb47-5aa4d840ded7`, `demand_events` recorded `served_path = 'routed'`, and `/v1/stats/overview` reported `routed_requests_total: 11`. `POST /auth/demo-session` returned HTTP 201 with `Set-Cookie: mp_demo_session` (`HttpOnly; Secure; SameSite=Lax`), valid cookie chat returned HTTP 200, and empty cookie failed closed with HTTP 401 (`invalid_demo_token`). **Open nginx follow-up:** align `phase5-gateway/dist/nginx-api.malibu.tech.conf` (`proxy_pass_header Access-Control-Allow-Origin` + `Access-Control-Allow-Credentials`) for cross-origin browser credential requests because `stats-proxy-public.conf` hides those headers at shared `http` scope.

## Pearl runtime `v1.8.324` — LIVE (2026-12-07)

- **Deployed:** `d86506f65`, release run `47713512399`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `v1.8.324`, `buyer_hold: false`, stats migrations `35/35` (`035_routed_billing_charges` applied). Measured apply downtime `77 s`, buyer-visible downtime `89 s`.
- **Included (PR #2692, `Related: #2688`, merged `6b1dfb2be`):** Phase A router-only `POST /v1/chat/completions` and `GET /v1/models` merge, isolated routed billing (`routed_holds` / `routed_billing_charges`, advancing `billing_compat_contract` to `8` on first real insert), and `billingmirror` stats (`035_routed_billing_charges`).
- **Catalog & rate card:** signed catalog `published-2026-12-06-router-backend-phase-a-v308` activated via `scripts/ops/catalog-activate.sh` (`CATALOG_PRICING_ACK=441bc3a120c0a9313f74619a8062c650c1e9c3e3c0425899e1f2a6e2719da854`, `live_verified`, `gateway_proof` HTTP 200 request `aedf70f7-a492-4b80-a259-599142e3e1bf`); `https://api.malibu.tech/v1/rate-card` serves all 4 Phase A rows (`deepseek/deepseek-v4.1-flash-uncensored`, `moonshotai/kimi-k3.1-pro-uncensored`, `qwen-4-35b-a3b-uncensored`, `zai-org/glm-5.3-uncensored`).
- **Gateway `router_backend`:** activated in Pearl `gateway.yaml` via `PEARL_RUNTIME_TASK=router-backend scripts/ops/pearl-runtime.sh` (`4` models, config sha256 `d2fe686b7cc4`, `tier1_disclosure.routed_backend.enabled: true`).
- **Live checks verified:** `GET /v1/models` returns all 4 Phase A models; `GET /v1/stats/overview` exposes `routed_*` metrics; Phase A fail-closed `403` guards verified for wholesale (`d8f2435a-f3bd-4ebf-9c58-250d63c96a36`) and unfunded/free-tier (`212f46dd-9712-4dba-bcaa-dd717cee744c`) buyers; local `qwen3-8b` non-regression returned HTTP 200.
- **Funded routed probe verified (`Related: #2688`):** funded prepaid `POST /v1/chat/completions` probes returned HTTP 200 across all 4 Phase A models with clean buyer headers — `deepseek/deepseek-v4.1-flash-uncensored` non-streaming (`069f9902-ba17-4383-aaa4-ef02b72bf43b`) and streaming (`b2cf0658-de0c-450a-afaf-3d66ea74d15f`), `moonshotai/kimi-k3.1-pro-uncensored` (`d3a56247-dc67-4b07-9a39-3dcbd6f32f7a`), `qwen-4-35b-a3b-uncensored` (`2efd5dbe-27b2-44ff-8dc7-c99bb4f2a2c3`), and `zai-org/glm-5.3-uncensored` (`a08796f5-bc04-4741-b364-e9703824cd48`). All 5 `routed_holds` closed (`0` open), `routed_billing_charges` recorded `5` settled charges totaling `94` gross credits (`241` prompt tokens, `23` completion tokens), `/v1/balance` settled with `held: 0.000000` and `spent: 0.000094`, `billing_compat_floor` advanced to `8`, and `GET /v1/stats/overview` reported `routed_requests_total: 5`, `routed_tokens_in_total: 241`, `routed_tokens_out_total: 23`.

## Pearl runtime `v1.8.322` — LIVE (2026-12-06)

- **Deployed:** `0236c66af`, release run `47625102256`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `v1.8.322`, no stats migrations pending. Buyers were held for 97 s. Live check passed: buyer chat completions through the gateway returned 200 after the apply (request `99bf398b-675a-4014-82a6-8e47ef155696`).
- The first apply stopped in preflight with nothing swapped and the buyer hold released: the stats billing mirror unit files were missing from Pearl's systemd directory. They were restored from `phase4-coordinator/dist/` (timer left disabled, as before), and the second apply passed.
- [PR 2686](https://github.com/Augustas11/macprovider/pull/2686) (Related: #2675), merged 2026-12-06 as `2d673e9f1`: the coordinator bills a `tool_calls_dropped` turn (SPEC-018 v0.3.29 §3.1.1) like a completed reply with the provider's `normal_done` receipt, sets `X-Should-Retry: false` and never fails it over; the gateway passes it through billed and its id-less dedupe replays it. Inactive until providers send the code, which ships in the next CLI cut. **Open** live check after that cut: an auto-mode tools request whose calls are all dropped returns the named `tool_calls_dropped` error once, with a verified receipt, a provider credit and one buyer debit.
- [PR 2674](https://github.com/Augustas11/macprovider/pull/2674), merged 2026-12-06 as `5a2ca973e`: the gateway stream ceiling adds the prompt's prefill allowance (SPEC-006 v0.9.98), so a cold ~100K+ token prompt with a small `max_tokens` is no longer cut with `request_timeout` at 300 s mid-prefill; relay-blind envelopes use their declared input bound. **Open** live check: a cold 122K-token GLM stream with `max_tokens` 8 gets its first token instead of `request_timeout` at 300 s (no buyer has sent one yet; not run synthetically).

## Pearl runtime `v1.8.321` — LIVE (2026-12-05)

- **Deployed:** `e7e7d3abe`, release run `47577354955`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `v1.8.321`, no stats migrations pending. Measured apply downtime 75 s; buyers held 84 s. Live check passed: one buyer chat completion through the gateway returned 200 (request `245ecc15-b18c-4087-8ea7-658aa0d91ae7`).
- [PR 2667](https://github.com/Augustas11/macprovider/pull/2667) (Related: #2617), merged 2026-12-05 as `2751a42ce`: payout transactions are signed over the nine EIP-1559 fields (SPEC-016 v0.1.27 §6.3.1), the runner lease heartbeat keeps running during a cycle and a lost lease stops the cycle, each broadcast skips an abandoned attempt, and confirming a payout fills an empty `broadcast_at_utc` so the daily cap counts it. Inactive while `payout.enabled` is false.
- [PR 2663](https://github.com/Augustas11/macprovider/pull/2663), merged 2026-12-05 as `0bffc7ab6`: provider reconnect overflow slots, stats rate limits ahead of database work, and settlement of provider-ended cancels. The stats nginx snippets and the no-store 429 header were installed on Pearl by hand after the apply (the updater does not ship nginx): `nginx -t` passed, nginx reloaded, stats endpoints answer 200.
- [PR 2670](https://github.com/Augustas11/macprovider/pull/2670), merged 2026-12-05 as `9c4f0d06e`: gateway prompt-cache keys and duplicate-request replay are scoped per credential; all Go modules on Go 1.26.11. The first request per conversation after deploy is a prefix-cache miss.

## Pearl runtime `v1.8.319` — LIVE (2026-12-05)

- **Deployed:** `152a735e8`, release run `47473858956`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `v1.8.319`. Buyers were held for about 90 s.
- [PR 2655](https://github.com/Augustas11/macprovider/pull/2655), merged 2026-12-05 as `152a735e8`: `limits.model_shared_concurrency` caps the requests that all unlisted accounts may have running on one model (SPEC-006 v0.9.96). Pearl's `gateway.yaml` sets it for `zai-org/glm-5.3-flash-uncensored`. Live check passed: six parallel requests from one unlisted account ran four and refused two with the capacity 429 after 10 s.
- The same PR carries catalog `published-2026-12-05-glm-uncensored-price-v306`, activated before this runtime through `scripts/ops/catalog-activate.sh` (pricing-only): `zai-org/glm-5.3-flash-uncensored` is $0.096 / $0.024 / $0.32 per 1M tokens, equal to `zai-org/glm-5.3-flash`. `https://api.malibu.tech/v1/rate-card` serves it.

## Pearl runtime `v1.8.318` — LIVE (2026-12-05)

- **Deployed:** `90db663c9`, release run `47467074909`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`. Buyers were held for 87 s. Live checks passed: `/account` answers 404, `/docs` redirects, sign-in opens the console, and a normal key reports `daily_tokens_limit` 100000.
- [PR 2649](https://github.com/Augustas11/macprovider/pull/2649) (Related: #2601), merged 2026-12-05 as `a227189a9`: dollar caps for hosted swarms, `latency_ms` per seat in the usage read, and councils that fail when a cap skipped a judge. **Open** live check: a capped two-seat `POST /v1/swarm/completions` through the gateway returns `complete_total_usd_micro`, and `GET /v1/swarms/{swarm_id}/usage` shows `latency_ms` for both seats.
- [PR 2651](https://github.com/Augustas11/macprovider/pull/2651) (Related: #2636), merged 2026-12-05 as `af56c9ed0`: billing and gateway names for Qwen3.8-27B Uncensored and Venice Uncensored 24B. Catalog v305 (both `listed`) went live at 11:08 local time and v307 ([PR 2656](https://github.com/Augustas11/macprovider/pull/2656), both `recommendable`) at 12:14, through `scripts/ops/catalog-activate.sh`. Live check for Qwen3.8-27B Uncensored passed: one buyer request through the gateway returned 200 (request `54f0d6bf-7a97-4315-b93d-86a531a8b04d`). **Open:** no provider serves Venice Uncensored 24B yet, so its buyer request and the owed buyer-UX conformance runs for both models are still to do.
- [PR 2652](https://github.com/Augustas11/macprovider/pull/2652), merged 2026-12-05 as `b1c64a611`: the coordinator sends a WebSocket output ceiling of at least 2 (SPEC-002 v1.6.46).
- The old `api.malibu.tech/account` page is removed (SPEC-006 v0.9.95): the console at `https://malibu.tech/console` is the account UI. Live check: `https://api.malibu.tech/account` answers 404, `https://api.malibu.tech/docs` redirects to `https://malibu.tech/docs/getting-started/api-key`, and `https://api.malibu.tech/auth/github/start` opens the console's sign-in.

## Pearl runtime `v1.8.317` — LIVE (2026-12-05)

- **Deployed:** `02eb6ec35`, release run `47346509700`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `v1.8.317`, no buyer hold. Buyers were held for 87 s.
- [PR 2644](https://github.com/Augustas11/macprovider/pull/2644), merged 2026-12-04 as `0c30c163c`: `malibu-connector` can serve vLLM, and bills cached prompts and cancelled requests.
- [PR 2647](https://github.com/Augustas11/macprovider/pull/2647), merged 2026-12-04 as `a80776371`: buyers can prepay with USDC on Base (SPEC-052), one pool model name can cover several builds, and a reported token count is bounded by the generated text. Live checks passed: `GET /v1/balance` reports payments open, a top-up request returns the payment terms, and a paid GLM request settled as verified under the new bound.
- **Open:** no real top-up has run, and no pool with two builds under one name has been online.
- **Rollback:** an older gateway gives accounts whose id starts with `prepaid_` the normal free quota. After rolling forward, an account whose prepaid marker was cleared must open its balance once.
- **Connector engines:** a pool manifest may now allow `tensorfold_loopback`. `vllm_loopback` waits until the rollback target is `v1.8.317` or newer.

## Pearl runtime `v1.8.315` — LIVE (2026-12-04)

- **Deployed:** `dcb4915eb`, release run `47299336469`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `v1.8.315`, no buyer hold. Buyers were held for 63 s.
- [PR 2643](https://github.com/Augustas11/macprovider/pull/2643), merged 2026-12-04 as `dcb4915eb`: `malibu-connector` can serve a Trusted Pool through TensorFold (`tensorfold_loopback`). Live checks passed: a paid GLM request settled as verified, and a TensorFold selection outside a pool is refused.
- **Open:** no paid TensorFold request has run on the live network. No pool manifest may allow `tensorfold_loopback` until the rollback target is `v1.8.315` or newer, because `v1.8.314` cannot replay it. That holds since `v1.8.317`. Next: one API-key request through the live gateway, served by TensorFold, ends in a verified receipt, a provider credit and a quota debit.

## Pearl runtime `v1.8.314` — LIVE (2026-12-04)

- **Deployed:** `a8a5ac8b3`, release run `47281927891`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `v1.8.314`, no buyer hold. The gateway was stopped for 50 s.
- **Live checks passed:** a two-agent swarm with `max_total_tokens` ran both agents (PR 2639). A streamed tool call debited and credited the same 27 completion tokens (PR 2641). Three API-key requests served by llama.cpp on an RTX 5080 each ended in a verified receipt, a provider credit and a settled debit (PR 2642).
- [PR 2639](https://github.com/Augustas11/macprovider/pull/2639) (Related: #2601), merged 2026-12-04 as `7d6bc4ead`: verified agent usage counts toward a swarm's `max_total_tokens`, so the swarm no longer stops after its first agent. Live check: a two-agent `POST /v1/swarm/completions` with `max_total_tokens` runs both agents.
- [PR 2641](https://github.com/Augustas11/macprovider/pull/2641), merged 2026-12-04 as `90b003a05`: buyers are debited the same completion count the provider is credited for, and streamed text, tool calls and reasoning sent in one event are no longer cut. Live check: for a streamed tool call, the buyer's debited completion equals the completion the provider credit is priced on, and the credit is not clamped below the reported count.
- [PR 2642](https://github.com/Augustas11/macprovider/pull/2642), merged 2026-12-04 as `8c5a5a286`: `malibu-connector` lets a Linux machine with an NVIDIA GPU serve a Trusted Pool through llama.cpp. No coordinator or gateway change; this tag gives the connector its release id. Live check: one API-key request through the live gateway ends in a verified receipt, a provider credit and a quota debit.

## Pearl runtime `v1.8.313` — LIVE (2026-12-04)

- **Deployed:** `2a507ac30`, release run `47232384144`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `v1.8.313`, no buyer hold. Buyers were cut off for at most 70 s.
- [PR 2634](https://github.com/Augustas11/macprovider/pull/2634) (Related: #2560): requests with `reasoning_effort` reach GLM and Inkling again instead of getting HTTP 400. Live check: a `reasoning_effort` request and a `/v1/messages` request with thinking on both succeed on both models.
- [PR 2604](https://github.com/Augustas11/macprovider/pull/2604) and [PR 2629](https://github.com/Augustas11/macprovider/pull/2629) (Related: #2601): the gateway runs a whole swarm from one request. Live check: `GET /v1/swarms/available` lists six swarm types, and a two-agent `POST /v1/swarm/completions` returns its answer and token counts. Open: with `max_total_tokens` set, a swarm stops after its first agent with `budget_exceeded`, because the gateway confirms token counts only after the answer (`usage_complete` stays false).
- [PR 2632](https://github.com/Augustas11/macprovider/pull/2632): Go dependency updates in the coordinator and gateway.

## Pearl runtime `v1.8.311` — LIVE (2026-12-03)

- **Deployed:** `0d04a0b59`, release run `47096785966`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `v1.8.311`, no buyer hold.
- [PR 2624](https://github.com/Augustas11/macprovider/pull/2624): `GET /v1/openrouter/models` lists GLM-5.3-Flash Uncensored and Inkling 2 Mini Uncensored, plus every other priced model while a provider serves it. Live check: both show `is_ready: true`.
- [PR 2615](https://github.com/Augustas11/macprovider/pull/2615) (Related: #2552): a posture earns `code_bound_attested` only when the coordinator holds the attestation of the asserting key, and the directory log reads a bounded number of rows. Live check: all four connected providers match their stored attestation, and the log shows no `attestation_missing` rejection.
- [PR 2623](https://github.com/Augustas11/macprovider/pull/2623) (SPEC-049 0.10.0, Related: #2552): the coordinator accepts, verifies and reports the `privacy-code-bound-v2` statement. v1 still decides the label. Providers send v2 from the next CLI and Malibu.app release.
- [PR 2621](https://github.com/Augustas11/macprovider/pull/2621) (SPEC-006 v0.9.87, Related: #2552): the public privacy and docs pages state the 12-hour conversation cache. Live check: `https://api.malibu.tech/privacy` says 12 hours. Open: use the same wording on partner pages that repeat the statement.
- [PR 2619](https://github.com/Augustas11/macprovider/pull/2619): the payout runner, the abandon endpoint and the reorg check no longer ask the database pool for a second connection while they hold one. Inactive today because `payout.enabled` is false.

## Pearl runtime `v1.8.310` — LIVE (2026-12-03)

- **Deployed:** `7447f639f`, release run `47052925898`, approved by `antfleet-ops`, applied via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `v1.8.310`, no buyer hold.
- [PR 2614](https://github.com/Augustas11/macprovider/pull/2614), merged as `7447f639f`: the coordinator never returns a SQLite connection to its pool with an open transaction.

## Streaming finish bytes after an error frame (Related: #2583) — live in `v1.8.310`, probe not run

- Gateway `streamOrdering` clears `split` when an error frame replaces a held finish, so the next finish whose `finish_reason` does not change is forwarded as the provider's raw bytes. `tools` stays set: a later `stop` is still rewritten to `tool_calls`, and a later `length` with a tool delta still fails as an incomplete tool call.
- **Live:** in Pearl runtime `v1.8.310` ([PR 2608](https://github.com/Augustas11/macprovider/pull/2608)). Probe, not yet run: an error frame, then a new finish with the same `finish_reason` and no tool delta, keeps that finish's raw bytes ahead of `data: [DONE]`. Provider trace notes ride the next CLI cut (`docs/releases/cli-release-train.md`); no catalog rebind.

## Pearl runtime `v1.8.309` — LIVE (2026-12-03)

- **Deployed:** Pearl runtime `v1.8.309` (`43de55269`, release run `47046312088`, approved by `antfleet-ops`, applied and committed via `scripts/ops/pearl-runtime.sh`; coordinator and gateway both report `ok` `v1.8.309`, `pool_ready: 2`, `gateway_buyer_hold: false`, no pending stats migrations).
- **Live changes included in `v1.8.309`:**
  - [PR 2584](https://github.com/Augustas11/macprovider/pull/2584) (Related: #2579), merged 2026-12-02 as `601b0a010`: swarm-aware affinity routing and fail-closed per-swarm usage rollup (`GET /v1/swarms/{swarm_id}/usage`).
  - [PR 2599](https://github.com/Augustas11/macprovider/pull/2599) (Related: #2560), merged 2026-12-03 as `2b1148aba`: coordinator/gateway Tracks 1–5 (`verification_tier`, `probed_capabilities`, `$0` owner self-probe, asymmetric custom price notice, scoped host tokens). Remaining non-runtime follow-ups: publish refreshed `frontdoor/provider-portal`, `frontdoor/console`, and `docs/agent-onboarding/SKILL.md` + `.well-known/skills/index.json` to `get.malibu.tech`; provider CLI / `Malibu.app` half rides the next CLI cut after `v1.8.308`.

## Private-stream buyer sidecar — merged, buyer-side rebuild pending

- [PR 2606](https://github.com/Augustas11/macprovider/pull/2606) (Related: #2552), merged 2026-12-03 as `7fab17c47`: finished private streams settle normally instead of being recorded as a client disconnect. Live step: rebuild the buyer-side `malibu-privacy-proxy` and repeat the streaming check.

## Provider slot ceiling 32 in the template (SPEC-002 v1.6.45, Related: #2548) — merged with the #2548 campaign PR, already live

The coordinator code default and `phase4-coordinator/dist/coordinator.yaml` set `pool.max_concurrency_ceiling` to 32, the provider CLI's own row ceiling (`maxConcurrencyOverrideLimit`), instead of 8. Live Pearl's preserved `coordinator.yaml` has carried 32 since 2026-10-15 (Pearl config backups from that date on), and the running coordinator booted with it, so there is no live step and no restart: the change makes the tracked template, the reconcile check and the tests match live. Reconcile now reports an explicit live value other than 32 (for example 8 or 4) as unknown drift.

## Pearl runtime `v1.8.307` — LIVE (2026-12-02)

- **Deployed:** Pearl runtime `v1.8.307` (`98b9d6013`, release run `46784192218`, applied and committed via `scripts/ops/pearl-runtime.sh`, `rollback_point_verified: success`; Postgres stats migration `034_app_attest_key_rotation` applied cleanly with zero downtime via `stats_migrate` — 34/34 applied).
- **Live changes included in `v1.8.307`:**
  - Gateway embedded public pages (`f604a1c87`, Related: #2552): `https://api.malibu.tech/privacy` and `https://api.malibu.tech/docs` updated for live `operator_constrained_beta_v1`, `code_bound_attested`-only routing, transparency log, offline-signed `cdhash` manifest, and provider hardening (verified live with `Cache-Control: no-cache`).
  - [PR 2573](https://github.com/Augustas11/macprovider/pull/2573) (Fixes #2564), merged 2026-12-02 as `51627ba4d`: `malibu-privacy-proxy` emits canonical lowercase UUIDv4 `X-Request-ID` matching the sealed envelope `request_id`.
  - [PR 2576](https://github.com/Augustas11/macprovider/pull/2576) (Fixes #2563, Related: #2552), merged 2026-12-02 as `98b9d6013`: append-only Postgres App Attest key rotation (`034_app_attest_key_rotation`), `POST /v1/providers/app-attest/challenge` optional `{"rotate": true}`, `PrivacyAuthority.InvalidateCodeBoundKeyCache`, and CLI/`Malibu.app` rotation client (provider CLI/`Malibu.app` half rides the next CLI cut after `v1.8.305`).
  - [PR 2562](https://github.com/Augustas11/macprovider/pull/2562) (Related: #2560), merged 2026-12-02 as `bda8f79c5`: scoped host tokens, probed capabilities, two-tier BYOM verification, owner live self-probe, and asymmetric price-change notice (provider CLI half rides the next CLI cut after `v1.8.305`).

## Provider hosting DX, scoped host tokens, probed capabilities, BYOM tiers & owner self-probe (Related: #2560) — LIVE in Pearl runtime `v1.8.307` (2026-12-02)

- [PR 2562](https://github.com/Augustas11/macprovider/pull/2562) (Related: #2560), merged 2026-12-02 as `bda8f79c5` (25/25 CI checks green, 4-lane audited PASS):
  - **Scoped host credentials (Track 5a):** idempotent `ALTER TABLE provider_tokens ADD COLUMN token_scope TEXT NOT NULL DEFAULT 'provider_full'` migration, least-privilege `provider_host` scope mintable via `coordinator-cli issue-token --scope`, scope preservation across `MintProviderTokenAppTrack` and `MintBootstrapToken` reissues, and `403 token_scope_insufficient` enforcement on `POST /providers/{id}/payout-address` and `GET /providers/{id}/payout-address/challenge`.
  - **Live capability probing (Track 2):** `probed_capabilities` (`tools`, `json_object`, `json_schema`, `logprobs`, `reasoning`) across `ws` (`hello`/`auth_request`/`heartbeat`), `pool.Provider` (`ProbedCapabilitiesReported` fail-closed withdrawal), and model-scoped `buyer` routing (`filterProbedCapabilityCandidatesForModel`).
  - **Two-tier BYOM verification (Track 1):** `verification_tier` (`verified` | `custom`) on `ws`/`pool`/`buyer`; excludes `custom`-tier providers from unpinned global/pool routing, public `/v1/models`, and queued unpinned dispatch while keeping explicit `X-MacProvider-Provider` pins routable; heartbeats cannot self-promote `custom` to `verified`.
  - **Owner live self-probe & asymmetric price-change notice (Track 4a/4b):** `POST /v1/providers/owner-self-probe` (`__Host-mp_session` per SPEC-014 v0.11 + `Content-Type: application/json` / `Sec-Fetch-Site: same-origin` CSRF guards, ownership-verified via `provider_ownership`, sliding-window rate-limited, `zero_charge`/`zero_credit`/`zero_emission`) and `billing.EvaluateCustomPriceChange` (instant price cuts, 24h-delayed price hikes with zero-timestamp and upper-bound guards).
- **Live step:** next Pearl runtime cut after `v1.8.306` via `scripts/ops/pearl-runtime.sh status`, then `next --run` (coordinator source + idempotent `provider_tokens.token_scope` column migration; no gateway source change required). Provider CLI half (`malibu-cli skill`, `self-test --live`, `ProbedCapabilities.swift`, `PrefixCacheSharePolicy.swift`) rides the next CLI cut after `v1.8.305` (`docs/releases/cli-release-train.md`); also publish refreshed `docs/agent-onboarding/SKILL.md` + `.well-known/skills/index.json` to `get.malibu.tech`.

## Privacy activation (#2552) — LIVE in Pearl runtime `v1.8.306` + CLI/Malibu.app `v1.8.305` (2026-12-01)

- [PR 2553](https://github.com/Augustas11/macprovider/pull/2553) (PR 1a, Related: #2552), merged 2026-12-01 as `ca1942d47` (4-lane audited PASS): normative specs (`SPEC-006`, `SPEC-015`, `SPEC-022`, `SPEC-040`, `SPEC-041`, `SPEC-049`), default-on fail-soft privacy class on gateway and coordinator (`privacy_class_unavailable` when unconfigured), account-level `accounts.privacy_required` (`ALTER TABLE` migration, default `0`), retirement of plain SPEC-041 when privacy class is enabled, and `code_bound_attested`-only routing.
- [PR 2554](https://github.com/Augustas11/macprovider/pull/2554) (PR 1b, Related: #2552), merged 2026-12-01 as `986d9e297`: canonical `MPD1`/`MPR1` padding in `relayblind/padding.go`, `relay-blind-client` defaults, and `malibu-privacy-proxy` loopback sidecar.
- [PR 2555](https://github.com/Augustas11/macprovider/pull/2555) (PR 2, Related: #2552), merged 2026-12-01 as `9292a622c`: provider hardening (`PrivacyLockedBuffer` `mlock`/`memset_s`, Mach crash-report opt-out, `RLIMIT_CORE=0`, `PT_DENY_ATTACH`, privacy stderr `request_id` redaction, `scripts/check-hardened-runtime.sh`).
- [PR 2556](https://github.com/Augustas11/macprovider/pull/2556) (PR 3, Related: #2552), merged 2026-12-01 as `31824f9c2` (4-lane audited PASS): buyer-side Apple App Attest bundle emission (`privacy_app_attest_attestations` populated from onboarding `AppAttestAttestationSink` with `enrolled_at_unix`), RFC 6962 transparency-logged online directory (`privacy_directory_log`, `GET /v1/privacy-class/directory/log`, Ed25519 STH), offline-signed approved `cdhash` list, and removal of `operator_pin` / `provider_se_public_keys` config override.
- [PR 2557](https://github.com/Augustas11/macprovider/pull/2557) (PR 4, Related: #2552), merged 2026-12-01 as `03980102c` (4-lane audited PASS): per-account keyed HMAC-SHA256 for `prompt_hash`, `output_hash`, `body_sha256`, and `raw_body_hash` with rolling-upgrade compatibility (`output_hash_keyed` column, `hmacv1:` wallet replay prefix) and out-of-DB `MACPROVIDER_CONTENT_HASH_MASTER_KEY` mixing.
- **Live rollout (2026-12-01):**
  - Provider CLI & `Malibu.app` `v1.8.305` (`332bb33c0`, `code_cdhash: 1a5739c87c3af9114eeed212b6208e489ecb194b`, acceptance run `46627589607`, promotion run `46665511409`, verify-live-rollout run `46667892394`) promoted, recommended on Pearl, and mirrored byte-identically to `https://download.malibu.tech/releases/v1.8.305/`.
  - Pearl updater bundle refreshed to `v1.8.303` (`add424d1a`); legacy `privacy_class.provider_se_public_keys` removed from `/opt/macprovider/coordinator.yaml`; `MACPROVIDER_CONTENT_HASH_MASTER_KEY` configured in `/etc/macprovider/coordinator.env`; `PEARL_UPDATER_SERVICE_HEALTH_TIMEOUT_S` raised to `180` in `/etc/macprovider/pearl-updater.conf` for first-boot SQLite migrations on the 9.3 GB DB.
  - Pearl coordinator & gateway runtime `v1.8.306` (`216f926b7`, release run `46673871978`) applied and committed via `scripts/ops/pearl-runtime.sh` (`rollout_completed: success`, `rollback_point_verified: success`, `coordinator` and `gateway` both report `v1.8.306`).
  - **Live encrypted buyer probe PASS (`2026-12-01T16:02Z`):** `relay-blind-client` -> `https://api.malibu.tech` (`chatcmpl-c852a249523043fd9a002b41767d3c86`, `mlx-community/Inkling-2-Mini-oQ4e-mtp`) verified `privacy_class: operator_constrained_beta_v1`, `assurance: code_bound_attested`, buyer-side Apple App Attest CBOR chain (`team_id=YF7XNRJUG4`, 5,817-byte attestation), Ed25519 STH + RFC 6962 transparency log (`tree_size: 5`, `log_index: 4`, `root_hash: fd59a099...`), offline-signed `privacy-approved-cdhashes-v1` (`v1.8.305` `1a5739c87c3af9114eeed212b6208e489ecb194b`, no expiry), `MPD1`/`MPR1` padded E2E encryption, and `journal_canary_hits=0 db_canary_hits=0` across Pearl logs and SQLite DBs.
  - **Follow-up issues filed from live rollout:** `#2563` (CDHash-bound App Attest key rotation across `Malibu.app` upgrades, `AKSError=-536362989`) and `#2564` (`malibu-privacy-proxy` `X-Request-ID` header matching sealed envelope `request_id`, needed before setting `accounts.privacy_required = 1` on Dextr's `acct_dextr_chat_ff12e5b9`).

## Pearl runtime v1.8.297 and v1.8.298 (2026-11-24)

- v1.8.297 (tag on `8912277b4`, release run 45378449233) applied 11:05Z through `scripts/ops/pearl-runtime.sh`; it carries the Inkling 2 Mini billing alias from PR 2486.
- v1.8.298 (tag on `bb67a9bb2`, release run 45385393018) applied 11:39Z; it adds the DaisyRose-27B billing alias and reasoning/tool family entries from PR 2477. Health: coordinator and gateway report v1.8.298.
- v1.8.297 was tagged while PR 2477 was mid-rebase, so two buyer holds ran 34 minutes apart. Lesson: hold a runtime tag until every ready PR that touches coordinator or gateway aliases has merged.
- Remaining live step: `scripts/ops/catalog-activate.sh` for `published-2026-11-24-daisyrose-27b-listed-v296` (Inkling 2 Mini and DaisyRose rows), then the 1.8.297 CLI cut (`docs/releases/cli-release-train.md`).

## Release coordination update — 2026-10-29

Provider CLI 1.8.277 is promoted; its shipped changes, native-MTP runtime rebind
and release-match guard are recorded in the
[dated release notes](provider-cli-1.8.277-notes.md). Provider promotion does not
establish that every pending coordinator/gateway change below is deployed.

`7c55c5ed2` adds coordinator support for the next CLI's conversation-cache
counters: bounded per-model telemetry history across disconnects and admin
reporting of observed-window rates. Include it in the next coordinator runtime
update as well as the next provider cut; neither side alone establishes the
complete telemetry path. Counters are observe-only and do not change routing,
billing or qualification. Live telemetry acceptance remains pending.

The next provider cut changes the embedded decode digest and therefore needs
its own native-MTP identity rebind. Catalog activation must match the final
signed release, including `runtime_revision`; the release-match guard in
`7848d292b` / `2b0161a7c` rejects stale or ambiguous entries. `0933ce211`
waives only the specifically authorized serving-journey export, not qualification
or release-match gates. These catalog/tooling changes are not evidence of a
coordinator runtime deployment or sampled GLM admission.

## Quota and allowance 429s typed `insufficient_quota` (SPEC-006 v0.9.82, SPEC-050 v0.1.3) — merged 2026-11-21, not live

[PR 2461](https://github.com/Augustas11/macprovider/pull/2461) merged as `4b6942e51`. The `quota_exhausted` (gateway and coordinator) and `allowance_exhausted` (coordinator) 429s carry error type `insufficient_quota`. Codes, `retryable: false` and headers are unchanged. Codex reports these as its quota error instead of "exceeded retry limit". On `/v1/messages`, `allowance_exhausted` maps to `rate_limit_error` (was `api_error`). No schema change, no wire change, no provider CLI change.

Live step: the next Pearl runtime through `scripts/ops/pearl-runtime.sh status`, then `next --run` (coordinator and gateway source change, no schema change; state the about 1-2 min coordinator downtime first). Live probe: an account past its daily quota gets `429` with `"type":"insufficient_quota","code":"quota_exhausted"` from `/v1/chat/completions`.

## A self-degraded provider returns while a chat is forwarded to it — live in v1.8.292 (merged 2026-11-16)

Issue #2399. Coordinator: a `degraded` provider with no coordinator hold (for example the first-token stall hold of PR 2378) that sends a `ready` or `busy` `state_update` leaves `degraded` on it even while a chat the coordinator forwarded is still running on it. The coordinator keeps owning the seat count while chats are forwarded: the provider returns as `busy` or `ready` from that count, never from its own `slots_free`, and free seats never exceed `slots_total` minus the forwarded chats. A heartbeat's `ready` does not lift `degraded` while chats are forwarded, so wake warm-up (SPEC-002 FR-P8) still waits for its own exit. Recovery and breaker holds, coordinator drains and thermal reports are unchanged. No schema change, no wire change, no provider CLI change.

Live step: the next Pearl runtime through `scripts/ops/pearl-runtime.sh status`, then `next --run` (coordinator source change, no schema change; state the about 1-2 min coordinator downtime first). Live probe: a provider that trips its first-token stall watchdog and recovers is reported in service again (`/poolz` `ready` or `busy`, `in_service: true`) on its next state update while its held request is still running.

## Native-MTP canary steps logged on the coordinator (SPEC-031-R033, SPEC-048-R016) — live in v1.8.292 (merged 2026-11-16)

[PR 2405](https://github.com/Augustas11/macprovider/pull/2405) (Related: #2404). The coordinator logs one structured line each for canary challenge sent (challenge id, request id, deadline, bank release id), challenge send failure, result received (outcome, reason, decode path, diagnostic), canary timeout, and native-MTP tuple disable sent (reason). Canary behaviour is unchanged: one timeout still disables the tuple, as SPEC-048-R016 requires.

Live step: the next Pearl runtime through `scripts/ops/pearl-runtime.sh status`, then `next --run` (coordinator source change, no schema change; state the about 1-2 min coordinator downtime first). Live probe: a provider with native-MTP admission starts; the coordinator log shows `native_mtp_canary_challenge_sent` followed by `native_mtp_canary_result_received` with outcome `pass`, and native MTP stays enabled past the first canary. A `native_mtp_canary_timeout` instead shows which challenge went unanswered.

## Several models per provider session (SPEC-001 R016 to R019, SPEC-002 R011) — merged 2026-11-16, not live

[PR 2386](https://github.com/Augustas11/macprovider/pull/2386) merged as `354f13dd2` (Related: #2338). Coordinator: strict decode of a provider's `warm_models`; a session with at least two loaded, hash-verified members gets one pool entry per model with its own slots, routing, pins and queue; `served_model_id` on dispatch; `model_not_loaded` before the first byte fails over without settlement; compute-integrity sanctions per model, keyed on the catalog row. A provider with one loaded model is handled as today. Gateway: counts a multi-model session once; `/v1/models` and earnings per model. Schema: one defaulted column, `served_model_dispatch`, on the two route-snapshot tables (additive).

Live step: the next Pearl runtime through `scripts/ops/pearl-runtime.sh status`, then `next --run` (coordinator and gateway source change, additive schema change; state the about 1-2 min coordinator downtime first). No provider advertises a second model until a CLI cut carries the provider half (see the CLI release train), so this runtime changes nothing for the current fleet. Live probe after both: one provider serves buyer requests for two catalog models through the gateway in the same minute, with a receipt and billing row per model.

## Messages sessions partitioned by `metadata.user_id`; `cache_read_input_tokens` (SPEC-006 v0.9.81) — merged 2026-11-15, live in v1.8.290

PR #2377 (`589fd8d24`), issue #2365. Live in v1.8.290 (2026-11-15 14:17 WITA); its own live probe (a follow-up Messages turn reporting `cache_read_input_tokens`) is not recorded here yet.

- Gateway: `/v1/messages` partitions the auto-prefix conversation-cache key by `metadata.user_id` (trimmed, 1–256 bytes), as Chat and Responses partition by `prompt_cache_key`. Lab, GLM, 16 sessions on one system prompt: follow-up first-token median 138.4 s to 34.6 s, conversation-cache hits 0 to 48.
- Gateway: `/v1/messages` usage reports observed cached prompt tokens as `cache_read_input_tokens`; `input_tokens` excludes them. Billing is unchanged.

Live step: the next Pearl runtime through `scripts/ops/pearl-runtime.sh status`, then `next --run` (gateway source change, no schema change). Live probe: two `/v1/messages` turns with the same `metadata.user_id` and a shared system prompt; the second reports a non-zero `cache_read_input_tokens`.

## Relay-blind retry message and LFM tool feed (SPEC-041-R007, SPEC-018) — live in v1.8.290 (merged 2026-11-14)

PR #2375 (`a8c2e6157`), epic #2355. Live in v1.8.290 (2026-11-15 14:17 WITA).

- Gateway: a retryable relay-blind refusal (`relay_blind_provider_unsupported`, `key_expired`, `decrypt_failed`, `metadata_rate_limited`) tells the buyer to retry with a new reservation and envelope; permanent codes keep "do not reuse its envelope". Status, `retryable`, `Retry-After` and `retry_action` are unchanged.
- Gateway: the OpenRouter model feed advertises `tools` for `lfm2.5-24b-a2b`, matching the coordinator's tool-grammar family.

Live step: the next Pearl runtime through `scripts/ops/pearl-runtime.sh status`, then `next --run` (gateway source change, no schema change). Live probe: a relay-blind reservation for MiniMax M3.1-Flash against a provider that does not declare the family returns the retryable 503 with the new message.

## Pearl runtime v1.8.293 (2026-11-17)

**Live 2026-11-17 08:32 WITA** (tag `v1.8.293` at `047d3813d`, release run 43987129299, applied through `scripts/ops/pearl-runtime.sh`). It carries the coordinator half of PR 2407 (`0621e5dc7`, Related: #2404). The coordinator `/healthz` was unreachable for about 80 seconds during the apply; coordinator and gateway `/healthz` report `v1.8.293` with no buyer hold.

A provider NAK whose `in_reply_to` is `native_mtp_canary_request_v1`, received
while the provider's tuple has a canary in flight, ends that canary at once as
a failure: event `native_mtp_canary_nak` (code, challenge id, request id), the
exact tuple is disabled with reason `nak_<code>` (wire disable reason
`mismatch`), and the 60 s timeout no longer runs. The `provider nak` line gains
`in_reply_to`, and every canary result rejection path logs
`native_mtp_canary_result_rejected` with a reason (SPEC-031 v0.3.10).

Live probe, not yet observed: a NAKed canary shows `native_mtp_canary_nak` in the coordinator journal in the same
second as `native_mtp_canary_challenge_sent`. No canary has been NAKed since the apply, and none is provoked for the record.

## Pearl runtime v1.8.292 (2026-11-16)

**Live 2026-11-16 22:51 WITA** (tag `v1.8.292` at `c17feb3ec`, release run 43888372416, applied through `scripts/ops/pearl-runtime.sh`). It carries PR 2403 (a self-degraded provider returns to service while a chat is forwarded to it; `ade936f03`, issue 2399) and the coordinator half of PR 2405 (native-MTP canary challenge, result, timeout and disable are logged; `c17feb3ec`, Related: #2404). The apply held buyers with 503 for about two to three minutes; coordinator and gateway `/healthz` report `v1.8.292` with no buyer hold.

## Pearl runtime v1.8.291 (2026-11-16)

**Live 2026-11-16 15:29 WITA** (tag `v1.8.291` at `e7dde22b2`, release run 43821206016, applied through `scripts/ops/pearl-runtime.sh`). It carries the coordinator and gateway half of PR 2386 (several models per provider process; additive schema change) and the billing and gateway aliases for the abliterated MiniMax M3.1-Flash row from PR 2392. The apply held buyers with 503 for about two minutes; coordinator and gateway `/healthz` report `v1.8.291` with no buyer hold. Remaining live steps that depended on it: catalog activation of the PR 2392 release and then of the PR 2394 release through `scripts/ops/catalog-activate.sh` (see `docs/releases/catalog-release-train.md`), and the provider half of PR 2386 with the next CLI cut.

## Pearl runtime v1.8.290 (2026-11-15)

**Live 2026-11-15 14:17 WITA** (tag `v1.8.290` at `5b02aa48b`, release run 43683666990, applied through `scripts/ops/pearl-runtime.sh`). It carries PR 2385 (Nemotron 3.5 Bolt billing alias and gateway model key), PR 2374 (busy providers are not degraded), PR 2377 (Messages sessions partitioned by `metadata.user_id`, `cache_read_input_tokens` reported) and PR 2375 (MiniMax M3.1-Flash follow-ups).

Measured from the updater audit log (UTC): buyer hold set 06:15:43, coordinator stop 06:15:58, coordinator start 06:17:00, gateway start 06:17:07, buyer hold removed 06:17:09. Coordinator down 62 s; buyers held about 86 s.

Live probe for PR 2374, taken 14:25 WITA with every slot of a model's two providers busy: `GET /v1/stats/routability` reported that model `redundant` with `slots_free: 0` and the summary `models_degraded: 0`; gateway `/v1/status` reported `up`, `pool.busy: 2`, `pool.degraded: 0` and the model `no_free_slots`; coordinator `/healthz` reported `pool_busy: 2`.

## Nemotron 3.5 Bolt billing alias and gateway model key — live in v1.8.290 (merged 2026-11-15)

PR 2385 (`61c3d02c3`), Related: #2329. Live in v1.8.290.

- Coordinator: the served artifact id of Nemotron 3.5 Bolt resolves to its rate-card row (`class-120b-moe`) in `internal/billing/formula.go`.
- Gateway: the same model key in `internal/config/model_key.go`, the demand-telemetry allowlist and the store allowlist.

The Bolt catalog release `published-2026-11-15-nemotron-3.5-bolt-listed-v289` was activated on 2026-11-16 through `scripts/ops/catalog-activate.sh`; see `docs/releases/catalog-release-train.md`.

## Busy providers are not "degraded" (SPEC-017 v0.2.2, SPEC-002, SPEC-006) — live in v1.8.290 (merged 2026-11-14)

PR #2374 (`cdf46f633`), issue #2371. Live in v1.8.290; the live probe is recorded in the v1.8.290 section above.

- Stats routability: a provider that is in service (routable, busy on every slot, or in a thermal or queue-full hold) is `online`; models are `redundant`, `operational`, `unknown` or `offline`; models and the network are never `degraded`.
- Coordinator `/healthz` gains `pool_busy`; `/poolz` gains `in_service`; `/v1/pool/check` reports busy as `busy`.
- Gateway `/v1/status` gains `pool.busy`; an all-busy network is `up` and an all-busy model is `no_free_slots`. A wallet-session allowlist naming an all-busy model is accepted (it was refused with 403).

Live step: cut and apply the next Pearl runtime through `scripts/ops/pearl-runtime.sh status`, then `next --run`. Gateway source changes; no schema change, so about 1-2 minutes. Live probe: with every slot of a model's providers busy, `GET /v1/stats/routability` reports the model `operational` or `redundant` with `slots_free: 0`, `/v1/status` reports `up` and `pool.busy`, `/healthz` reports `pool_busy`.

## Pearl runtime v1.8.288 (2026-11-14)

Live. Signed tag `v1.8.288` on `e955d0761`, [runtime release run 43580106254](https://github.com/Augustas11/macprovider/actions/runs/43580106254), applied with `scripts/ops/pearl-runtime.sh` (`status`, then `next --run` per step).

Measured from the updater audit log (UTC): gateway stop 09:29:03 to gateway start 09:30:37, apply downtime 94 s; buyer hold 09:28:57 to release 09:30:53, buyer-visible downtime 116 s. The candidate changed the schema fingerprint, so buyers were held until the serving gates passed. Rollback-point verification ran afterwards with services up and ended 09:37:50.

After the apply: coordinator and gateway `/healthz` report `v1.8.288`, `buyer_hold` false; a buyer chat completion through the gateway returned HTTP 200; `demand_events` carries the new serving-telemetry and serving-path columns (#2340, #2342). The provider-reported timing fields and the serving-path label fill once providers run CLI 1.8.289 (live 2026-11-15). `/v1/catalog-release` answers 404 until a catalog release ships a signed manifest (#2334).

Carried by this runtime: #2334, #2339, #2340, #2342, #2344, #2368 (and the test-only and template-only parts of #2151 and #2316); see the contents table below.

## Pearl runtime v1.8.288 — contents (live 2026-11-14)

Tracked before the release (`scripts/ops/pearl-runtime.sh status` on 2026-11-14): coordinator and
gateway were on `v1.8.286` and `v1.8.288` was the next unused tag on origin (see the
Consumed identities row in `cli-release-train.md`).

Order agreed on 2026-11-14: Pearl runtime `v1.8.288` first, then the catalog
activation of the MiniMax M3.1-Flash release, then the provider CLI cut. The
live coordinator accepts the next CLI's new fields and the next coordinator
works with 1.8.287 providers, so the order is free for everything except
MiniMax: the #2344 routing gate sends MiniMax only to providers on the next
CLI, and MiniMax is not served yet, so putting the runtime first opens no gap.
This also keeps the ops order (catalog activation before the CLI cut).

The table lists every merge on `main` since tag `v1.8.286` that touches
`phase4-coordinator/`, `phase5-gateway/` or `phase7-verify/`
(`git log v1.8.286..origin/main`), in merge order. #2151 and #2316 are in
CLI tag `v1.8.287` but not in any runtime tag, so they are not live on Pearl.
No change touches `phase7-verify/`.

Schema: `scripts/pearl-database-schema-fingerprint.py` gives `e8cb7479…` at
`v1.8.286` and `11d078bf…` at `30fdbe2cf`. Per
`docs/runbooks/pearl-coordinator-rollout.md`, a different fingerprint means
buyers are held with 503, typically about 1-2 minutes (last measured:
v1.8.286 80 s; v1.8.288 94 s apply, 116 s buyer hold); buyers stay held
until the serving gates pass. State that before the apply. No numbered migration or `.sql` file
changes. The gateway adds nullable `demand_events` columns at startup in
`phase5-gateway/internal/storage/sqlite/migrate.go`.

| PR | Runtime-side change | DB / schema | Config keys / nginx | Live probe |
|---|---|---|---|---|
| [#2151](https://github.com/Augustas11/macprovider/pull/2151) (`2a07d60d5`) | Test only: `phase4-coordinator/dist/test/deploy_catalog_verifier_closure.test.sh` pins its catalog fixture to the commit of the published `release.json`. No coordinator or gateway code. | none | none | none |
| [#2316](https://github.com/Augustas11/macprovider/pull/2316) (`6df6ac945`) | Checked-in config templates only: `latest_binary_version` 1.8.281 to 1.8.283 in `phase4-coordinator/coordinator.yaml.example`, `dist/coordinator.yaml` and `dist/coordinator.yaml.example`. No code. Live already recommends 1.8.287 (`cli-release.sh status`). | none | template value only | none |
| [#2334](https://github.com/Augustas11/macprovider/pull/2334) (`d3b136de1`) | Coordinator verifies an optional signed catalog release manifest (`release.json.sig`, SPEC-023 §3.8) and serves `GET /v1/catalog-release` and `/v1/catalog-release.sig`. A manifest rejected at boot is logged and treated as absent; a SIGHUP reload rejects it. `deploy-pearl-vps.sh` stages the signature when the tag carries one. | none | nginx: two `location =` blocks for `/v1/catalog-release` (+ `.sig`) in `dist/nginx-coordinator.malibu.tech.conf` | Per the CLI train row: a provider on CLI 1.8.289 verifies a feed through the signed manifest. That needs a catalog release that carries `release.json.sig`. No tracked file has that name on `main` at `30fdbe2cf`. |
| [#2340](https://github.com/Augustas11/macprovider/pull/2340) (`af2d17d7a`) | [Gateway serving telemetry](#gateway-serving-telemetry-spec-006-r028--live-in-v18288-merged-2026-11-13). The gateway also reads the provider usage fields `macprovider_queue_ms`, `macprovider_first_token_ms`, `macprovider_first_answer_ms` and `macprovider_decode_ms` (from #2332). | Gateway `demand_events`: `gw_first_reasoning_ms`, `gw_first_answer_ms`, `gw_output_tps_millitokens`, `streaming_mode`, `serving_engine`, `provider_reported_queue_ms`, `provider_reported_first_token_ms`, `provider_reported_first_answer_ms`, `provider_reported_decode_ms` | none | `/admin/demand-latency?window=24h` shows a sample for the model of one streamed request |
| [#2339](https://github.com/Augustas11/macprovider/pull/2339) (`ba2732c4c`) | [Measured decode reorder and routed-throughput floor](#measured-decode-reorder-and-routed-throughput-floor-spec-002-r005--live-in-v18288-merged-2026-11-13). The measured decode signal comes from the coordinator's own request phase timing. It does not come from the heartbeat. | none | none (wiring in `cmd/coordinator/main.go` only) | `/poolz` rows carry `routed_throughput_source` |
| [#2342](https://github.com/Augustas11/macprovider/pull/2342) (`423f49ded`) | [Serving-path label](#serving-path-label-on-the-internal-gateway-hop-spec-002-r007-spec-006-r028--live-in-v18288-merged-2026-11-14). The coordinator adds `served_path` (raw JSON, `omitempty`) to `InferenceResponseEnd` and checks it. An absent report gives no header. | Gateway `demand_events`: `served_path`, `served_rows` | none | `served_path_cells` entry in `/admin/demand-latency?window=24h` once providers run CLI 1.8.289 (live 2026-11-15) |
| [#2344](https://github.com/Augustas11/macprovider/pull/2344) (`14c223516`) | MiniMax M3 tool grammar `minimax` in the coordinator. Every MiniMax M3 request, plain chat included, goes only to providers that serve its model output (`providerServesModelOutput`). The same gate covers relay-blind and privacy-class reservations. The gateway's OpenRouter tool-family list adds `minimax-m3` / `minimax_m3`. | none | none | Per the CLI train row: a MiniMax request served by a provider on CLI 1.8.289 (live 2026-11-15). A provider on 1.8.287 gets no MiniMax traffic once this runtime is live (retryable 503 `tool_grammar_provider_unavailable`). |
| [#2368](https://github.com/Augustas11/macprovider/pull/2368) (`0f25e99cd`) | [Agent-client terminal and retry shapes](#agent-client-terminal-and-retry-shapes-spec-006-v0979-spec-040-v0110--live-in-v18288-merged-2026-11-14). Gateway: Responses truncated stream fails, `quota_exhausted` permanent, wallet cap `budget_reached` on `/v1/responses`, `reasoning.effort` `max`. Coordinator: test only. | none | none | one `/v1/responses` request with `reasoning.effort: "max"` reaches the provider as `reasoning_effort: "max"` (provider request log) |
|## Agent-client terminal and retry shapes (SPEC-006 v0.9.79, SPEC-040 v0.1.10) — live in v1.8.288 (merged 2026-11-14)

Related: #2360, #2361, #2362, #2363. PR #2368 merged as `0f25e99cd`.
- `/v1/responses` stream that closes with neither `[DONE]` nor a
  `finish_reason`: `response.failed` (`invalid_provider_response`), settled
  as `invalid_provider_response`, kept out of the id-less dedupe cache.
- `quota_exhausted`: `retryable: false` at the gateway, as at the
  coordinator; `X-RateLimit-Reset` names the refill, no `Retry-After`.
- Wallet session cap spent by settled usage on default-mode
  `/v1/responses`: 400 `budget_reached` (Codex stops on it); in-flight-only
  blocks and other endpoints keep 402 `wallet_session_exhausted`.
- `/v1/responses` forwards `reasoning.effort` `max`.

Audit: four lanes, gate met after one fix round. Conformance: SPEC-006-R002
is `pending` until its commit evidence is renewed from `0f25e99cd`.

Live in Pearl runtime v1.8.288 (2026-11-14).


## Serving-path label on the internal gateway hop (SPEC-002-R007, SPEC-006-R028) — live in v1.8.288 (merged 2026-11-14)

Related: #2341. PR #2342 merged as `423f49ded`. A provider may report
`served_path` (path and mean active rows) on its end frame; the coordinator
validates it and passes it to the gateway as
`X-MacProvider-Internal-Served-Path`, header or trailer, only for a
completed request that is neither relay-blind nor privacy-class and that
carries the gateway's internal bearer. The gateway stores `served_path` and
`served_rows` on the demand row and `/admin/demand-latency` gains
`served_path_cells`. The value is self-reported and is a label only.

Audit: four lanes, gate met.

Live step: the same Pearl runtime release as the two entries below, through
`scripts/ops/pearl-runtime.sh status`, then `next --run` (gateway source
changes, so the buyer-hold path applies: typically about 1-2 minutes). Labels
stay NULL until providers run a CLI that carries the provider side (CLI
1.8.289, live 2026-11-15, see `cli-release-train.md`). After both: one streamed request
through the gateway, then `/admin/demand-latency?window=24h` shows a
`served_path_cells` entry for its model.

## Measured decode reorder and routed-throughput floor (SPEC-002-R005) — live in v1.8.288 (merged 2026-11-13)

Related: #2321. PR #2339 merged as `ba2732c4c`. The objective sort still
runs on the heartbeat estimate; candidates whose measured decode signal is
fresh are then reordered by routed throughput among the positions fresh
candidates already hold, inside blocks with equal other sort keys. With
zero or one fresh candidate the order is unchanged. The
`min_provider_throughput_tps` floor compares routed throughput. The
measured store is keyed by the served model and shared by buyer routing,
`/poolz` and the explorer, which gain measured fields (operator-only).
Pinned requests record no observation, and an attempt whose buyer-blocked
time is at least 5% of its decode window yields no decode sample.

Audit: four lanes plus two re-checks, gate met at `b8b897de5`.

Live step: the next Pearl runtime release through
`scripts/ops/pearl-runtime.sh status`, then `next --run`. No database
schema change on its own ("Same fingerprint: about 1–2 minutes of
coordinator/gateway restart"), but it rides the same release as the
gateway telemetry below, whose gateway source change takes the longer
buyer-hold path. After the apply: `/poolz` rows carry
`routed_throughput_source`, and the routing-decision log shows
`throughput_source: "measured"` for a provider with fresh samples.

## Gateway serving telemetry (SPEC-006-R028) — live in v1.8.288 (merged 2026-11-13)

Related: #2320, #2341. PR #2340 merged as `af2d17d7a`. The gateway records
time to first reasoning delta, time to first answer delta and an answer
rate (answer bytes / 4, minus one, over the first-to-last answer delta
window) for incrementally streamed requests, in new nullable
`demand_events` columns, with a `serving_engine` label read from the
route-trace header. `GET /admin/demand-latency` (operator-only) returns
p50 and p95 per model and engine. The two older columns keep being
written and are legacy. The coordinator is unchanged.

Audit: four lanes plus one re-check, gate met at `8474776f4`.

Live step: the next Pearl runtime release through
`scripts/ops/pearl-runtime.sh status`, then `next --run`. This changes
`phase5-gateway/` source, so the database schema fingerprint changes; per
`docs/runbooks/pearl-coordinator-rollout.md` that is the path where buyers
are held with 503, typically about 1-2 minutes (last measured: v1.8.286
80 s; v1.8.288 94 s apply, 116 s buyer hold); buyers stay held until the
serving gates pass. State that to the operator before the apply. The added columns are
nullable, so a rollback to the previous binary keeps working. After the
apply: one streamed request through the gateway, then
`/admin/demand-latency?window=24h` shows a sample for its model.

## Pearl runtime v1.8.286 (2026-11-12)

Applied 2026-11-12 06:55 UTC through `scripts/ops/pearl-runtime.sh`
(release run 43170001669). The coordinator and gateway report v1.8.286 and
`/healthz` is ok. The updater bundle from v1.8.286 is installed
(`PEARL_RUNTIME_TASK=updater-bundle`), which completes both live steps of
#2296 below. From the next apply on, the gateway buyer hold and the
schema-aware rollback are in effect. #2314's canonical JSON int64 boundary
fix is live in the coordinator.

## Rollback keeps buyer rows: gateway buyer hold and schema-aware rollback — live in v1.8.286 (2026-11-11)

Related: #2296. The gateway gains an in-memory buyer hold (503 with
`Retry-After` for new buyer requests; the ops canary is admitted) and the
updater decides by database schema whether a failed rollout keeps the live
databases (schema unchanged) or holds buyers until every serving gate passes
and may restore (schema changed or unknown). SPEC-006-R027 is pending until the
live step below is done.

Live step, in this order:

1. Cut and apply the next runtime release through
   `scripts/ops/pearl-runtime.sh` (`status`, then `next --run`). This first
   apply still runs under the previously installed updater, so it has the old
   rollback behaviour.
2. Install the updater bundle from the new tag
   (`PEARL_RUNTIME_TASK=updater-bundle`). From the next apply on, the new
   rollback rule and the stated buyer-visible downtime are in effect.

## Gateway releases orphaned reservations at startup — live in v1.8.285 (merged 2026-11-10)

#2274 merged as `7a793fe1b`, an ancestor of runtime tag `v1.8.285`.

Related: #2268. The gateway now expires, before it listens, the active quota
reservations without a settlement hold and the active concurrency reservations
that a previous gateway process left behind (SPEC-006 v0.9.74 §7.2). A request
admitted during a gateway shutdown no longer blocks every runtime drain until
the 24 h reaper. Live step: the next `scripts/ops/pearl-runtime.sh` apply after
it merges (`status`, `next`, `next --run`; state the downtime first). The apply
that installs it still drains under the old binary, so a row orphaned before
then is cleared only by the first restart of the new gateway.

## On-request reasoning capability and Messages `disabled` to `none` — live in v1.8.285 (merged 2026-11-10)

#2275 merged as `189ed310c`, the commit runtime tag `v1.8.285` points at.

Related: #2269. The coordinator advertises `capabilities.reasoning` for
Qwen3.5, Qwen3.6, Qwen3.8 and Nemotron-3 when an eligible native provider runs
CLI 1.8.285 or later, and the gateway maps `/v1/messages` `thinking: disabled`
to `reasoning_effort` `none` (was `low`) (SPEC-006 v0.9.75). Live step: the
next `scripts/ops/pearl-runtime.sh` apply after it merges, together with
#2268 (`status`, `next`, `next --run`; state the about 1-2 min coordinator
downtime first, per `docs/runbooks/pearl-coordinator-rollout.md`). This
runtime must be live before the CLI cut that carries #2269 is promoted: a
provider on that cut turns thinking on for an explicit `low`, so the old
gateway's `disabled` to `low` mapping would bill thinking the buyer asked to
drop. If the runtime train takes tag `v1.8.285`, the first CLI is 1.8.286,
which still meets the 1.8.285 floor.

## Pearl runtime v1.8.284 (2026-11-10)

**Live 2026-11-10 06:45 WITA** (tag `v1.8.284` at `9cbdbf3a5`, release run 42713237490). It carries the #2244 aliases that price and limit the uncensored GLM-5.3-Flash served id (`Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2`) as `zai-org/glm-5.3-flash-uncensored` in the coordinator (`internal/billing/formula.go`) and the gateway (`internal/config/model_key.go`). v1.8.282 lacked them, so it settled that id at the `default` rate and held it to the 32,768 gateway-wide output cap. The apply took about 3 minutes of network down. v1.8.283 is the staged provider CLI identity, not a runtime tag.

## Next Pearl runtime v1.8.282 — contents and order (2026-11-08)

**Live 2026-11-09 07:31 WITA:** coordinator and gateway run v1.8.282, and the
`stream-ceiling` task set the GLM-5.3-Flash output limit to 65,536. The GLM CLI
cut is next. Before a runtime apply, stop long-running gateway work such as
audits: the updater needs zero active reservations for 5 seconds inside its
90-second drain.

Contents of that runtime (live before: v1.8.279): it carries the merged
#2250 (C2P sequence order), #2258 (coordinator half, `peer_close_<code>`),
#2248 (FR-26 reference scorers) and
[#2252](https://github.com/Augustas11/macprovider/pull/2252) (merged
`e37897126`, Related: #2247: reload `compatibility_set` on SIGHUP instead of
restarting, and reject a reload that changes startup-only config). It also takes
[#2267](https://github.com/Augustas11/macprovider/pull/2267) (merged `59715cd4b`,
Related: #2260: GLM-5.3-Flash per-model output limit above the gateway-wide 32K
`max_tokens` cap, advertised on `/v1/models`). The runtime must go before the
GLM CLI cut. After the v1.8.282 apply, the live step that sets the limit to
65,536 is `PEARL_RUNTIME_TASK=stream-ceiling scripts/ops/pearl-runtime.sh next --run`.

Order: #2260 merges (or the cut is ready without it) → `scripts/ops/pearl-runtime.sh`
(`PEARL_RUNTIME_VERSION=v1.8.282`, `status`, `next`, `next --run`; state the
about 1-2 min downtime first) → `PEARL_RUNTIME_TASK=stream-ceiling
scripts/ops/pearl-runtime.sh next --run` sets the gateway's GLM-5.3-Flash
output limit (`limits.model_max_output_tokens`) to 65536 (one gateway
restart) → the GLM CLI cut, which then reloads the
compatibility set without a restart.
Not in this runtime: the #2236 gateway demand-telemetry change (waits on its
lab memory measurement) and the #2244 / #2236 `coordinator.yaml` rows, which go
through `scripts/ops/catalog-activate.sh`.

## Provider WebSocket read-fail reason names the peer close code — live in v1.8.282 (merged 2026-11-08)

| PR | Issue | Coordinator change | Status |
|---|---|---|---|
| [#2258](https://github.com/Augustas11/macprovider/pull/2258) (`13a24a45e`) | Related: #2246 | `providerWSReadFailReason` reports a peer WebSocket close as `peer_close_<code>` (for example `peer_close_1001`) instead of `read_failed` | Merged; not yet in the Pearl runtime. The provider half ships in the next CLI cut |

Deploy: include `13a24a45e` in the next reviewed Pearl runtime through
`scripts/ops/pearl-runtime.sh status`, `next`, `next --run` (state the
downtime first). Log-only; no routing or billing change.

## C2P frames sealed and queued in sequence order — live in v1.8.282 (merged 2026-11-08)

| PR | Issue | Coordinator change | Status |
|---|---|---|---|
| [#2250](https://github.com/Augustas11/macprovider/pull/2250) (`85cc7c465`) | Related: #2245 | Encrypted-leg C2P frames are sealed and queued under one lock, so concurrent dispatches reach the provider in sequence order; a sealed frame that fails to queue (inference, losslessness probe or native-path probe) ends the session with `c2p_frame_not_sent` instead of leaving it a sequence ahead | Merged; not yet in the Pearl runtime |

Deploy: include `85cc7c465` in the next reviewed Pearl runtime through
`scripts/ops/pearl-runtime.sh status`, `next`, `next --run`, per
[the Pearl rollout runbook](../runbooks/pearl-coordinator-rollout.md) (state
the downtime first). Coordinator-only; no CLI cut needed.

Live acceptance: zero `tier2_aead_decrypt_failed` provider closes following
`aead_rekey_committed` across a day of encrypted-leg traffic.

## SPEC-036 FR-26 reference scorers — live in v1.8.282 (2026-11-07)

#2248 merged as `d30d591dc`, an ancestor of runtime tag `v1.8.282`.

| PR | Issue | Coordinator change | Status |
|---|---|---|---|
| [#2248](https://github.com/Augustas11/macprovider/pull/2248) | Related: #1644 | Reference scorer sessions (`compute_score_reference`) are scorer-only: excluded from listing, capacity, slot queue, shard groups, relay-blind/privacy counts and public pool stats. `compute_integrity.scoring.reference_operators` (`github:<id>` / `provider:<id>`) admits operator-designated reference scorers to cross-provider scoring alongside peers. Reference-only failures set `review_pending` (no state change, no hold) instead of auto-confirming; `POST /admin/compute-integrity/<provider_id>/confirm-failure` confirms and `clear` clears (clearing a `recovering` key leaves its recovery hold for the operator to release). New metric label `scorer_kind`, gauge `compute_integrity_review_pending`. Empty `reference_operators` = current behaviour | campaign PR pending merge; Pearl runtime rollout pending |

Deploy order (each step through `scripts/ops/` only):

1. Include the merged FR-26 commit in the next reviewed Pearl runtime: `scripts/ops/pearl-runtime.sh status`, `next`, `next --run`, per [the Pearl rollout runbook](../runbooks/pearl-coordinator-rollout.md). State the expected downtime before applying.
2. Set the reference operator list: `PEARL_RUNTIME_TASK=compute-integrity-reference-operators COMPUTE_INTEGRITY_REFERENCE_OPERATORS=<keys> scripts/ops/pearl-runtime.sh status`, then `next`, then `next --run` (validated, compare-and-swap, one restart). On a coordinator older than FR-26, `status` blocks with "release the runtime first" and `next --run` changes nothing; `COMPUTE_INTEGRITY_REFERENCE_OPERATORS=none` removes the list. Runbook: [compute-integrity private corpus, "Reference scorers"](../runbooks/compute-integrity-private-corpus.md).
3. CLI cut carrying scorer-only mode (tracked in [cli-release-train.md](cli-release-train.md)), then enable it on the reference Mac(s).
4. Live acceptance: a reference scoring result in `compute_integrity_scoring_jobs_total{scorer_kind="reference"}` for a key that previously had `no_scorer`. Confirm any `review_pending` failure before the next weekly settlement (credits settled during review stay paid).

Rollback: disable scorer-only mode on the reference Macs before running a coordinator below FR-26.

## Coding-agent privacy — in runtime v1.8.279 (2026-10-26; live acceptance below still open)

| PR | Issue | Coordinator/gateway change | Status |
|---|---|---|---|
| [#2165](https://github.com/Augustas11/macprovider/pull/2165) | #2157 (closed on operator instruction; release work tracked here) | Signed Chat/Responses/Messages capability and exact reservation/route/envelope family binding across coordinator and gateway; original content stays encrypted through relays and conversion occurs only in the provider. Legacy ordinary Chat-only pins remain supported. | merged (`dae190161`); matching Pearl runtime and signed CLI/app rollout pending |

`antfleet-ops` approved and merged the exact reviewed head after all 28 checks in
[CI run 40282107873](https://github.com/Augustas11/macprovider/actions/runs/40282107873)
passed. Include `dae190161f6b50680640cec77b81f82ad8b1e41b` in the next reviewed
Pearl runtime source and coordinate with the
[CLI release acceptance](cli-release-train.md#coding-agent-privacy-release-acceptance--issue-2157).
A gateway/coordinator deployment alone does not supply the encrypting consumer
or the new provider runtime; a CLI/app cut alone does not deploy relay support.

Use `scripts/ops/pearl-runtime.sh status`, then `next` / `next --run`, following
[the Pearl rollout runbook](../runbooks/pearl-coordinator-rollout.md). State the
expected downtime before applying the runtime. Preserve existing Chat-only
reservations and reject unsigned, unsupported or substituted endpoint families.
Keep privacy bodies opaque at both relays and retain at-most-once dispatch,
no failover and terminal postdispatch uncertainty.

After both reviewed/signed releases are deployed, record real multi-turn Codex
and Claude Code production tasks launched from Malibu.app, authenticated privacy
and required assurance labels, relay-envelope/log proof and existing billing/
receipt/settlement results. Verify `code_bound_attested` on supported macOS 27
hardware when required; provider-runtime plaintext access remains explicit.
Align public disclosures with the capabilities actually deployed: the #2159
Chat/reference-client-only copy below describes the earlier class and must not
be treated as acceptance for managed Responses/Messages support. Record the
runtime identity and evidence in both trains before marking this row shipped.
No signed rollout or real-agent production acceptance is claimed yet.

## Provider-only Messages compatibility — source merged (2026-10-26)

[#2161](https://github.com/Augustas11/macprovider/pull/2161) merged as
`9678fc21d` after all 28 checks in
[CI run 40261607346](https://github.com/Augustas11/macprovider/actions/runs/40261607346)
passed; `antfleet-ops` approved and merged it. Issue
[#2160](https://github.com/Augustas11/macprovider/issues/2160) is closed.

This adds `/v1/messages` to the provider loopback server so local Claude Code
sessions share the existing model runtime, local priority and unbilled accounting.
It changes no coordinator/gateway runtime code and adds no Pearl runtime payload.
The next provider CLI/app cut carries it; a Pearl runtime release alone does not
enable the endpoint. Track its signed-release and real paying-buyer acceptance in
the [CLI release train](cli-release-train.md#next-cli-release--net-changes-vs-18272-tracked-2026-10-26).
Studio lab acceptance passed, but no live deployment is claimed by this merge.

## Public privacy disclosures — in runtime v1.8.279 (2026-10-26)

| PR | Issue | Coordinator/gateway change | Status |
|---|---|---|---|
| [#2159](https://github.com/Augustas11/macprovider/pull/2159) | #2156 | Gateway-embedded `/privacy`, `/docs`, and account disclosures distinguish default plaintext routing from the opt-in SPEC-049 privacy class. Matching signup-console copy and SPEC-006 preserve provider-runtime plaintext access, relay-visible metadata, assurance limits, ZDR, retention, and training disclosures. | merged (`2236eb74a`); Pearl runtime deployment pending |

CI run [40259134915](https://github.com/Augustas11/macprovider/actions/runs/40259134915)
passed on attempt 2; `antfleet-ops` approved and merged the PR. This is a
release-content handoff, not live-page acceptance. Include `2236eb74a` in the
next reviewed Pearl runtime source. The gateway embeds these Markdown templates;
a provider CLI/app release alone does not publish them.

Use `scripts/ops/pearl-runtime.sh status`, then `next` / `next --run`, following
[the Pearl rollout runbook](../runbooks/pearl-coordinator-rollout.md). Refresh
live runtime and consumed tag identities before selecting the release tag and
state the expected downtime before applying it.

After deployment, inspect the public `/privacy` and `/docs` pages.
Confirm they distinguish default plaintext access from opt-in, chat-completions-only
privacy using the encrypting `relay-blind-client`; the gateway and coordinator
cannot read privacy-class request or response content, while the provider runtime
still reads plaintext to infer. Check that the copy does not promise provider-blind inference or encryption
that excludes the provider, and that ZDR, retention, and training limits remain
explicit. Record
the runtime identity and public-page result here before marking this row shipped.

## Qwen2-VL-2B promotion (#2016)

Operator decision 2026-10-17: promote `mlx-community/qwen2-vl-2b-instruct-4bit`
(`mlx-community/Qwen2-VL-2B-Instruct-4bit` at `01af461c`) to `recommendable`
for the `qwen2vl-inline-v1` native image profile. The operator also removed the
SPEC-023 listed-dwell rule (SPEC-023 v0.22.25); the key was listed in the prior
release `published-2026-10-17-qwen2vl-listed-v1`. Promotion release:
`published-2026-10-17-qwen2vl-recommendable-v1`, rate row `qwen2-vl-2b-instruct`
(class-3b small-dense parity: 13500 / 3375 / 27000 credits per Mtok), Tier-2
catalog `macprovider-tier2-model-catalog-2026-10-17-qwen2vl-v1`. Newly
buyer-serving, and no connected provider can serve it until the provider CLI that
selects the vision profile by catalog identity is released, so it ships through
the catalog-content lane with evidence (e) owed (SPEC-023 v0.22.26): the CLI
train's canary and the #2016 live acceptance owe its buyer request and settlement
row. The runtime lane cannot carry it: it adds a rate-card row the live
`rewards.rate_card` lacks.

## CLI 1.8.223 compatibility target — 2026-10-08 00:42 UTC

Pearl's compatibility target now matches its advertised provider version:
`Augustas11/macprovider:v1.8.223@9c8c87dbff8ee00ba2c72f7923e1dce268c42e78`.
All eight accepted identities were preserved, including the previous target
207. Candidate configuration validation passed with the service environment.
The coordinator-only restart loaded the new configuration at 00:42:12 UTC;
its applied hash matched the live file. Restart invocation through the first
healthy local response took 13.303 seconds; exact external downtime was not
sampled. Both public health endpoints passed afterward, with eight providers
connected, four ready, and no degraded trust authority.

The prior target 207 would cause the consumer updater's exact compatibility
target check to reject a prepared 223 package. This gate is now aligned.
Studio's separate Keychain access/backend migration remains unresolved, and
native MTP remains off.


## CLI 1.8.223 compatibility admission — 2026-10-08 00:21 UTC

Pearl now accepts the signed release compatibility identity
`Augustas11/macprovider:v1.8.223@9c8c87dbff8ee00ba2c72f7923e1dce268c42e78`.
The exact identity was read from the verified public release manifest. The
existing target and seven accepted identities were preserved; the accepted
list now contains eight entries. This admits 223 without promoting the
compatibility target from 207.

The candidate configuration passed validation with the coordinator service
environment before the one-entry edit. A coordinator-only restart loaded the
updated configuration at 00:21:07 UTC. Its applied configuration hash matched
the live file. Restart invocation through the first healthy local response
took 28.134 seconds; precise external downtime was not sampled. Subsequent
public coordinator and gateway health checks passed on 1.8.223, with five
providers connected, three ready, and trust authority not degraded.

This change does not resolve Studio's auto-update eligibility: its signed
1.8.217 logs show an operator-managed update skip because its credential
backend is `protected_file`. Native MTP remains off pending the supported
provider upgrade and release-bound activation policy/evidence.


**This file is the single source of truth for Pearl coordinator releases** (the
coordinator and gateway binaries plus the Pearl-side deploy assets). The
provider CLI has its own train: `docs/releases/cli-release-train.md`. Work
happens across many sessions and agents: read this file before cutting or
applying a coordinator release, and update it in the same commit or PR after any
release-affecting action. If reality and this file disagree, fix this file.

## Next coordinator release — net changes vs live v1.8.259 (tracked 2026-10-19)

Live on Pearl: runtime **v1.8.259** (coordinator + gateway), recommending CLI 1.8.258.
No coordinator/gateway PR has merged since; start rows here when one does.

| PR | Issue | Coordinator/gateway change | Status |
|---|---|---|---|

## GLM-5.3-Flash signed CB ceiling live — 2026-10-20

Catalog `published-2026-10-20-glm53-flash-cb-ceiling-v1` (#2073, merge `7ae0f02c4`) is live
through the catalog-content lane (`scripts/ops/catalog-activate.sh`,
`CATALOG_CANARY_RECOVERY_SECONDS=900`): SIGHUP 23:55Z, no coordinator restart; evidence
(a)–(d) passed by 00:25Z; (e) not required. The CB policy consumer floor is `(0, 22, 28)`, and
the GLM-5.3-Flash entry carries `max_served_slots: 4`. The canary reports CB `granted` with
served slots 4 under the signed policy. The owed GLM-5.3-Flash `buyer_serving_e2e` (since
`published-2026-10-18-glm53-flash-recommendable-v1`) is recorded: a paid gateway request
attributed to the canary's coordinator session, with its ledger row billed at 18,500 / 88,000
credits per Mtok.

Canary owner pin: removing `max_concurrency_override` / `max_concurrency_source` was tried
and rolled back. Without the pin, the provider plans its rows from the signed ceiling (4), and
its startup preflight refuses the configured `continuous_batch_queue_limit` 16 (must be
<= 8 for 4 rows). The provider crash-looped until the config backup was restored, and GLM
had no serving provider for about 34 min. The pin stays (it equals the ceiling). A signed
ceiling below half a provider's configured queue limit must not stop that provider from
starting; the CLI should clamp the queue limit to the planned rows.

## Runtime v1.8.259 — 2026-10-19 23:05Z

Signed tag `v1.8.259` on `e80adfc6b`, [run 39338547867](https://github.com/Augustas11/macprovider/actions/runs/39338547867)
(`production-release` approved through `antfleet-ops`), applied with the signed updater
through `scripts/ops/pearl-runtime.sh`. It ships the coordinator and gateway halves of
#2064 (signed CB `max_served_slots` in the feed validator) and #2065 (`X-MacProvider-Origin:
coordinator` on every HTTP-direct dispatch, buyer-safe ownership routing, the stake identity
cache and the gateway read pool for the routing identity). #2050's coordinator half was
already live in v1.8.255.

- **Downtime.** Gateway stopped 23:05:33Z and started 23:07:24Z (1 min 51 s); coordinator
  stopped 23:05:33Z (drained by 23:06:03Z) and started 23:07:22Z. Public TLS health and the
  ready-provider floor passed at 23:08:11Z, about 2 min 38 s after the stop. The updater
  then verified its rollback point and exited successfully at 23:15Z with traffic up.
- **After.** Both health endpoints report v1.8.259; the providers reconnected at their
  pre-apply readiness and the canary came back `buyer_serving` with its CB grant
  unchanged. No stats migration was pending.
- **Ownership routing.** Buyer traffic kept serving after the apply with zero
  `buyer_ownership_refused` events.
- **Billing.** A paid gateway request on `zai-org/glm-5.3-flash` billed at 18,500 prompt /
  88,000 completion credits per Mtok, the `rewards.rate_card` row.
- **Origin marker.** Proven by the shipped binary and its tests
  (`TestHTTPCanaryAndWarmupCarryCoordinatorOriginMarker`, the local-preempted retry tests).

#2064 deploy order, continued: with CLI 1.8.257+ and this runtime live, the CB policy
consumer floor moves to `(0, 22, 28)` and the catalog that signs GLM-5.3-Flash's ceiling (4)
ships in the same PR (`published-2026-10-20-glm53-flash-cb-ceiling-v1`, catalog-content
lane).

## Next coordinator release — net changes vs live v1.8.247 (tracked 2026-10-16)

Live on Pearl: runtime **v1.8.247** (coordinator + gateway), recommending CLI
1.8.242. Already live and not repeated here: #2020 (#2014) and #2022 (#2016) in
v1.8.246; #2023 (#1355) in v1.8.246; #2024 (#1911/#2017) in v1.8.247.

| PR | Issue | Coordinator/gateway change | Status |
|---|---|---|---|
| #2025 | #2015 | Authenticated fleet KV persistence (merged after v1.8.247) | merged |
| #2027 | #1979, #1793 | Retention "drained" means caught up (reachable under steady intake); ledger-rollup started log line | merged |
| #1986 | #1644 | Cross-provider scoring, coordinator side (inert until a private corpus is installed on the coordinator host) | merged |
| #2026 | #2018 | Responses API parity, gateway side if any | merged |

## How to track the next coordinator release

The table below is the net change against the **live** Pearl coordinator/gateway.
The latest one is "Pearl runtime v1.8.288 — contents" at the top of this
file (live `v1.8.288` per `scripts/ops/pearl-runtime.sh status` on 2026-11-14).

1. A PR that changes what Pearl runs **merges**. Add one row the same day,
   with status `merged`. That covers:
   - `phase4-coordinator/` (binary, config, `dist/` units, nginx, deploy scripts);
   - `phase5-gateway/`;
   - `ops/pearl*`;
   - the catalog/feed tooling that deploy ships (`scripts/catalog-release.py`,
     `scripts/autotune_window.py`, `scripts/lib/`,
     `scripts/catalog-verifier-bundle.txt`).
2. A PR is open but not merged. Status `in progress`; it is **not** in the
   next cut.
3. A coordinator release is cut and applied. Move the live row, delete the shipped
   rows, and start a new table.

Do not list spec-only or CONFORMANCE-only PRs. List catalog-content releases
under "Catalog on Pearl", not as coordinator rows: since #1706 they do not need a
coordinator release (see "Which lane" below).

## Core rules (do not violate)

- **Coordinator tags share the `v1.8.N` namespace with CLI candidates.** For
  example, `v1.8.176`, `v1.8.181` and `v1.8.186` are CLI candidate numbers.
  - Take the next unused number.
  - Record it here and in the CLI train, so the two trains never reuse a tag.
  - Check with `git tag -l 'v1.8.*' | sort -V | tail`, and read both train files.
- **A coordinator release never changes the provider binary recommendation.**
  `recommended_binary_version` stays at the promoted CLI stable (live
  1.8.287 per `scripts/ops/cli-release.sh status` on 2026-11-14) until the CLI
  train promotes.
- **One cut of current `main`.**
  - Do not dual-dispatch `pearl-runtime-release.yml` from two sessions.
  - Record owner, payload and tag here before and after apply.
- **Build from a signed tag on `main`.** `pearl-runtime-release.yml` (environment
  `production-release`) builds `coordinator-linux-amd64` and
  `gateway-linux-amd64` from an existing tag, with `-X main.version=<tag>`.
- **Apply from a clean checkout of that tag.**
  - `phase4-coordinator/dist/deploy-pearl-vps.sh` for the coordinator, and
    `phase5-gateway/dist/deploy-pearl-vps.sh` for the gateway.
  - Only the full deploy script installs the `dist/` assets: systemd units,
    nginx, and the catalog verifier bundle. A binary-only swap leaves those at
    their previous version (see "Open Pearl actions").
- **A runtime-only updater apply is the narrow lane when only coordinator or
  gateway binaries changed and catalog activation must remain held.** It must
  use a signed `pearl_runtime` prerelease and leaves Pearl's live catalog path
  unchanged. Do not follow it with a full deploy when that would activate a
  held catalog descendant.
- **Money-path, auth, gateway router and coordinator changes go through PR
  review** before they can be cut (AGENTS.md).

## Which lane (since #1706)

Full decision tree: `docs/runbooks/catalog-release-decision-tree.md`.

| Change | Lane |
|---|---|
| Coordinator/gateway code, config template, units, nginx, deploy scripts | **This train** (coordinator release) |
| Catalog content only: model hash/row/Tier-2 correction, same policy/keys/signers | Catalog-content lane (`scripts/catalog-content-release.sh`), no coordinator release |
| Re-hash of a buyer-serving row, or a newly buyer-serving model | Catalog-content lane when no connected provider serves the model: evidence (e) (strict-pin buyer request + settlement row) is owed by the provider release that first serves it (SPEC-023 v0.22.26). While a connected provider serves it, the content preflight is `buyer_serving_e2e` NO_GO and the release ships on **this train** |
| Rate-card rows (pricing) | This train, until #1693 lands (in progress: after its enabling coordinator release, rows-only corrections move to the catalog-content lane; `usd_per_million_credits` / share / multiplier stay on this train) |
| Weekly feed freshness | Automatic renewal (Wednesday); never a coordinator release |
| `policy_version`, keyring, CLI payload | Full provider-app release (CLI train) |

A coordinator deploy compares the tag's catalog with live (`compare-live`):
- `equivalent`: keeps live.
- `descends`: activates the tag's catalog.
- `regression`: aborts unless `CATALOG_REGRESSION_OVERRIDE_REASON` is set (the override is logged).

## Live on Pearl

Current state, 2026-11-14 (`scripts/ops/pearl-runtime.sh status`): coordinator
and gateway **v1.8.288** (release run 43580106254), `/healthz` 200, gateway
buyer hold off, no coordinator or gateway change on `main` after the tag. The rollout narratives and the
v1.8.236 table below are historical.

### Runtime rollout — 2026-10-06

Owner: Codex privacy/Pearl handoff session (`codex/privacy-pearl-20261006`).
Applied runtime identity: **v1.8.220**; CLI candidate 219 is already staged.
Payload: current reviewed `main`, including #1872 privacy capacity waiting.
Preflight at takeover: coordinator and gateway both report **v1.8.218**;
catalog is `published-2026-10-01-artifact-feed-activation-v1`; recommendation
remains 1.8.207. Both deployment locks are free and disk has 114 GB available.
Use the signed runtime updater only. Expected outage is about two minutes for
a required DB copy plus 40 seconds for restart; an unchanged signed schema
fingerprint permits skipping the copy. Catalog activation is a separate gate.
Signed tag **v1.8.220** targets `6d49a4f16`; local `git verify-tag` passed.
Runtime [run 37468267969](https://github.com/Augustas11/macprovider/actions/runs/37468267969)
was approved through `antfleet-ops` under explicit operator instruction and
published successfully at 13:14:48Z. The signed updater plan passed; apply
started at 13:15:29Z and reported `rollout_completed success` at 13:18:43Z.
Both public health endpoints report v1.8.220. The DB copy was required because
the old durable release record had no schema fingerprint. Gateway stopped at
13:15:39Z and started at 13:18:27Z (2m48s); public TLS health was verified at
13:18:43Z (3m04s from stop). Coordinator stopped at 13:16:08Z and started at
13:18:20Z (2m12s). Catalog and recommendation remain unchanged; no provider
process was restarted and the concurrency-8 buyer runner remained active.

Loaded privacy verification: a fresh-session stream canary with the normal
five-minute client budget passed, printed **`privacy class satisfied`**, and
returned `ready`, `finish_reason=stop`, and usage 20 prompt / 1 completion token.
The durable reservation is `terminal / relay_blind_satisfied`; elapsed time was
216 seconds (13:24:20Z–13:27:56Z), with dispatch at 13:24:21Z. The concurrency-8
buyer runner remained active. This confirms successful privacy under load.
Non-stream canaries hit the bounded capacity queue and correctly returned
`relay_blind_provider_unsupported`, rather than posture-stale; non-stream
success remains unproven. No free-slot observation was seen during a bounded
20-observation follow-up, with the runner unchanged. An earlier stream with an artificially short
90-second client budget timed out as `relay_blind_execution_uncertain` and
was not replayed. Batching remains off under the empty signed policy.

The updater's post-commit snapshot `quick_check` is still running after serving
gates completed. It checks the static rollback snapshot, not the live DB; no
passing result is claimed yet. Runtime health is green. Follow-ups for CLI
overlay support and the public SPEC/Entry 249 operator-ID scrub are combined in
[PR #1875](https://github.com/Augustas11/macprovider/pull/1875): targeted tests,
spec index/governance, and all three full-diff audits passed (0 Critical/High/Medium).
Required GitHub CI and independent PR review remain pending. This code is not
in v1.8.220, so the deployed privacy CLI still needs the prepared effective YAML.

Probed 2026-10-10 (`/healthz`). Older rollout narrative below is historical.

| Field | Value |
|---|---|
| Coordinator | **v1.8.236** @ `bb17a3ab4`. Signed runtime updater completed 2026-10-10 (installed 04:12Z, updater unit `Result=success`); public `/healthz` reports `v1.8.236`. |
| Gateway | **v1.8.236**. **Never run the gateway `deploy-pearl-vps.sh`**; use the signed runtime updater for binary-only releases. |
| Release | [Pearl runtime v1.8.236](https://github.com/Augustas11/macprovider/releases/tag/v1.8.236), immutable runtime-only prerelease, applied through `scripts/ops/pearl-runtime.sh`. |
| Compatibility admission | `compatibility_policy_mode: repository` (#1919): any well-formed release from this repository connects; 42 exact revocations (the v1.8.34–v1.8.123 seed) applied by the CLI train's `revocation_seed` step on 2026-10-10 04:51Z. |
| `recommended_binary_version` | 1.8.232 (CLI train owns this) |
| Updater snapshot retention | 1 (only the newest rollback snapshot is kept; set 2026-10-10, see #1793) |
| Includes | Reviewed `main` through `bb17a3ab4`: #1919 repository admission, #1934 release-identity automation, #1937 attested-hardware auto-trust, plus everything in v1.8.231–v1.8.235. |
| nginx | `/v1/stats/routability` route added on Pearl 2026-09-24 10:24Z, additively and verbatim from `phase4-coordinator/dist` (backups `*.bak-routability-20260924T102404Z`). Pearl's nginx still lags the repo on `/v1/catalog-artifacts`, `/v1/portal/session` and `/v1/provider/malibu-reward-audit`, and carries a hand-deployed `/v1/provider/model-admission/` (BYOM) route the repo lacks, so **do not copy the repo site file over it**. |

Signed prerelease `v1.8.189` at `0ac51afa` exists and is immutable, but it was
**not applied**. Its full deploy failed closed before any Pearl mutation because
repository-level catalog verification was invoked from a history-free bounded
archive (#1717). #1718 fixed that deploy boundary; replacement runtime
`v1.8.190` was signed and applied successfully. The next runtime tag is reserved
as `v1.8.191` for the post-v1.8.190 changes listed below.

**2026-09-25 v1.8.194 apply (partial).** The signed updater applied the v1.8.194 binary pair at 03:05Z (`rollout_completed success`; updater reinstalled from the tag first). The full `deploy-pearl-vps.sh` at 03:22Z reached `compare-live` = `descends` with 0 uncovered providers, then failed its SPEC-023 exact-byte canary and **rolled back** at about 03:35Z. There was about 30 s of public 502 during the rollback restart. Why: the canary Mac `mp-26592d…` runs CLI 1.8.123. Its `~/macprovider/catalog-release` holds the Sep 8 baked `published-2026-09-02-gpt-oss-120b-v1` files, and only a signed CLI payload writes that directory, so no restart can make it byte-equal to the new release. Live now: coordinator/gateway v1.8.194 binary, catalog still `published-2026-09-23-tier2-buyer-closure-v1`. `stats-inventory-sync` is left stopped by the rollback: #1738 migration 030 is applied and the old sidecar is held. Recover per the coordinator-deploy-recover runbook. #1735 catalog activation still needs a canary whose installed CLI payload carries `published-2026-09-25-artifact-hash-correction-v1` (superseded by #1816: the canary now proves the live process loaded the release from the coordinator, not installed bytes). Fleet impact of the attempt: the new catalog was live 03:31:04–03:35:11Z. Coordinator-sourced providers picked it up, and after the rollback the Studio mp-5aad… was closed 3 times with `4001 catalog_incompatible` (03:35:51–03:37:27Z) until it refetched the old release. No closes after 03:37:40Z. By 03:45Z all 5 providers were back and `current` on `published-2026-09-23-tier2-buyer-closure-v1`, with no model-admission revocations. A rolled-back activation therefore briefly kicks every provider that fetched the new release. Providers load the coordinator's live signed catalog, and a baked catalog is only a fallback, so a CLI carrying a newer baked catalog advertises whatever Pearl serves.

**2026-09-25 catalog deploy, v1.8.196–v1.8.200.** Taken over from the #1735 session. The #1735 catalog went live only with v1.8.200. Each earlier attempt hit a separate deploy-tooling defect:
- **v1.8.196.** The exact-byte canary built its expected set from 7 of the 9 files the Mac proof hashes, missing the rate card and its sidecar, so it could never pass. Fixed by #1746.
- **v1.8.196 retry.** The canary passed, but the new `stats-billing-mirror` unit read the empty `/var/lib/macprovider/request-log.sqlite`, and its initial run aborted the deploy. Fixed by `c6c32692`, which reads `coordinator.db`.
- **v1.8.197.** Codex R1 found that the unit also listed `coordinator.db` in `InaccessiblePaths`. Fixed by `ee061fc3`; R2 passed.
- **v1.8.198.** The root disk was 100% full because the updater keeps every transaction snapshot. Staging vanished, and the watchdog restore failed with ENOSPC; it recovered after space was freed. On retry the canary passed, but the stats smoke hit the post-restart `stats_stale` 503. Fixed by `4936a062` (bounded 360 s retry).
- **v1.8.199.** #1719's billing migration ran a whole-DB `PRAGMA quick_check` (4.8 GB) before listening, and the updater health window rolled it back, with about 8 min of coordinator downtime. Fixed by `ca809589` (schema-only verification).
- **v1.8.200.** Applied with the updater health timeout temporarily at 300 s, then restored to 60. The deploy completed.

The canary Mac mp-26592d… now runs signed CLI candidate v1.8.195, whose payload `catalog-release/` is byte-identical to this release. Pearl `accepted_ids` carries `v1.8.195@03627cda…` in place of v1.8.172 (backup `coordinator.yaml.bak-accept-195-20260925T054520Z`).

### Recent coordinator releases

This table stops at v1.8.259. Later runtime tags, from the Release Pearl runtime runs: v1.8.278 (`b872fb48a`), v1.8.279 (`ecd6ecbeb`), v1.8.282 (`201a4b2e8`), v1.8.284 (`9cbdbf3a5`), v1.8.285 (`189ed310c`, run 42777723025) and v1.8.286 (`745d82fb3`, run 43170001669). Dated entries above record their contents.

| Tag | Commit | Head PR |
|---|---|---|
| v1.8.259 | `e80adfc6b` | #2064 CB `max_served_slots` feed validator, #2065 origin marker and buyer-safe ownership routing — **live** 2026-10-19 23:07Z, about 2 min of gateway/coordinator 502 during the apply |
| v1.8.241 | `6e6b24211` | #1982 retention drain (watermark laps, run budget), #1981 per-request footprint (SPEC-022 R-15.10), #1967 privacy slot-aware selection, #1968 App Attest verifier + challenge/submit, #1962 native-MTP canary visibility, #1975 bootstrap SQL refusals — **live** 2026-10-13 08:31Z, about 3.5 min of coordinator 502 during the apply |
| v1.8.239 | — | #1909 settlement-evidence retention, #1950 pool-proven rollup, #1944 expiry removal |
| v1.8.236 | `bb17a3ab4` | #1919 repository admission (exact revocations), #1934 release-identity automation, #1937 attested-hardware auto-trust |
| v1.8.235 | `74e6f3684` | #1935 per-provider earnings rollup (#1925) |
| v1.8.234 | `702c33788` | #1910 |
| v1.8.233 | `06713f727` | #1926 provider read timeouts (#1925) |
| v1.8.231 | `bb42c3d16` | #1923 BYOM polish, #1916 coordinator teardown, #1921 |
| v1.8.229 | `9e8751b72` | #1908 BYOM creator self-serve |
| v1.8.228 | `78cd2868c` | #1900 |
| v1.8.227 | `fbb96363e` | runtime re-cut, no coordinator/gateway source change vs v1.8.226 |
| v1.8.226 | `c05002c9b` | runtime re-cut, no coordinator/gateway source change vs v1.8.225 |
| v1.8.225 | `c51c45dcc` | #1749 privacy, #1770, #1871, #1875, #1876, #1883, #1890, #1892, #1894 |
| v1.8.221 | `2fa09b09a` | #1874 |
| v1.8.220 | `6d49a4f16` | #1872 privacy capacity waiting |
| v1.8.218 | `e158347ef` | Previous live runtime; October 1 artifact-feed activation |
| v1.8.211 | `5550efd4` | #1833 crash-safe bounded settlement maintenance — **live** |
| v1.8.210 | `6756706b` | #1831 bounded SQLite evidence maintenance; also #1801, #1812, #1818 and runtime dependency updates |
| v1.8.209 | `5245dc9f` | #1804 Qwen3.6 OpenRouter capabilities |
| v1.8.208 | `bc276ea5` | #1783 (#1752 operator drain) |
| v1.8.206 | `40ed8752` | #1779 (#1775 money-writer starvation), #1781 (updater snapshot timeout), #1782 (gateway schema-15 upgrade); also carries #1754, #1763, #1769, #1732, #1658 |
| v1.8.205 | `3ca8e792` | rolled back: gateway schema-15 migration (`no such column: operator_review`) |
| v1.8.204 | `dfd1586f` | rolled back: updater snapshot integrity_check exceeded 300 s |
| v1.8.200 | `ca809589` | #1719 (#1690) with the quick_check fix; #1738, #1741, #1744 catalog, #1746 and the deploy fixes |
| v1.8.199 | `4936a062` | #1719; binary rolled back by the updater (startup quick_check), never live |
| v1.8.196–v1.8.198 | `1148185e`, `c6c32692`, `ee061fc3` | binaries applied by the updater; each full catalog deploy rolled back (see note above) |
| v1.8.194 | `98ff77ca` | #1744 (#1735) binaries only; full deploy rolled back on the canary |
| v1.8.193 | `9e5aac90` | #1713 (#1689) coordinator side; `fe4b4a0c` |
| v1.8.191 | `98e3e4af` | #1728 settlement-hold recovery |
| v1.8.190 | `0a63ddab` | #1718 deploy-boundary replacement; also includes #1714/#1715 and the feed-bundle fix |
| v1.8.188 | `57022da8` | #1711 WAL maintenance no longer starves completed buyer work |
| v1.8.187 | `afbee248` | #1710 recover held settlements after transient finality failures |
| v1.8.185 | `a89bef31` | #1704 receipt verification off the contended money writer |
| v1.8.183 / v1.8.184 | `b0ebce88` | #1699 route-snapshot evidence pressure (two tags on one commit) |
| v1.8.182 | `710255f4` | #1692 signed Tier-2 buyer identity coverage (17 models) |
| v1.8.180 | `34a835e1` | #1686 Qwen3.6 artifact identity |
| v1.8.179 | `3554fedd` | #1685 buyer settlement evidence classification |
| v1.8.178 | `6cb08488` | #1684 serving after delayed WS occupancy reports |
| v1.8.177 | `025036b2` | #1674 four seats admit four chats after late busy report |

## Catalog on Pearl

Catalog-content and pricing rollout state is tracked in
`docs/releases/catalog-release-train.md`. This section records Pearl's currently
served catalog state and coordinator-train interactions.

| Field | Value |
|---|---|
| `autotune/current` | `published-2026-09-25-artifact-hash-correction-v1` (activated 2026-09-25 about 10:13Z) |
| Tier-2 catalog | `macprovider-tier2-model-catalog-2026-09-25-artifact-hash-correction-v1`, 17 models, expires **2026-12-25** |
| Retained window | `…2026-09-23-tier2-buyer-closure-v1`, `…2026-09-22-qwen36-27b-hash-fix-v1`, `…2026-09-19-openrouter-priced-v1` |

The Tier-2 `expires_at` is structural only from the coordinator that carries
#1938 (SPEC-008 v0.7.1): past that date the catalog stays active and reloads.
The coordinator running before that deploy still deactivates it on
2026-12-25, so deploy #1938 before then; no re-sign is needed after it.
Release tooling still writes a future `expires_at` on each new catalog.

**First artifact-feed activation (GGUF), cut but not deployed.** #1830 merged
the signed `published-2026-10-01-artifact-feed-activation-v1` release. It has
17 model keys and 18 artifacts: the measured MLX primary for every key plus the
verified `meta-llama/llama-3.2-3b-instruct` / `gguf-q4-k-m` secondary from
`bartowski/Llama-3.2-3B-Instruct-GGUF@5ab33fa9`, restricted to
`llamacpp_loopback`. The release is signed by
`streamvc-autotune-static-v4`, uses the v3 release ledger, and does not change
the rate card.

Activation is now an operations gate, not a catalog-authoring task:

1. Cut the reviewed coordinator/gateway runtime from a `main` commit that
   contains #1830. The updater must install the v2-capable gateway while it is
   stopped, start the #1830 coordinator with that gateway unavailable, then
   start the new gateway. A #1830 coordinator refuses pool-model dispatch to a
   gateway that does not negotiate `spec022-route-snapshot-v2`.
2. Add the exact `/v1/catalog-artifacts` and
   `/v1/catalog-artifacts.sig` locations additively to Pearl's operator vhost;
   never replace that vhost with the repository template. Run `nginx -t`
   before reloading.
3. Deploy the signed release through the Pearl updater. It writes
   `autotune.catalog_artifacts_path` and
   `autotune.catalog_artifacts_sig_path`, verifies the public endpoints serve
   the exact signed bytes, and rolls back on mismatch. A full
   `deploy-pearl-vps.sh` activation instead requires both keys to exist in the
   on-disk coordinator config before the run.
4. Cut the reviewed signed Malibu.app and standalone CLI from the merged line.
   This is required for compiled-in artifact identity and the provider-facing
   propose/withdraw flow, although the deploy canary itself reads the live
   coordinator release.

A coordinator older than the #1719 build cannot start on a feed that carries
`file_path`, so every coordinator rollback afterwards needs runbook §9 step 4a.
CLIs before #1754 (SPEC-023 v0.19.1) reject a feed with the GGUF Hugging Face
tuple as `catalog_artifact_feed_integrity_failure`. That fails closed for
artifact-derived features only, but the CLI train should ship a #1754-bearing
candidate first. That ordering is about old CLIs' artifact-derived features,
not the deploy canary: since #1816 the `deploy-pearl-vps.sh` and Pearl updater
canaries no longer compare the canary Mac's CLI-installed `catalog-release/`
bytes. They require the live process to report the new release loaded from the
coordinator (`state: live_verified`, `source: coordinator`) and bound to the
coordinator-admitted envelope, so the cut does not need a CLI baking it on the
canary. Production activation has not started.

The scheduled feed renewal on 2026-09-23 **failed closed**, with no mutation. The
renewal shipped only `catalog-release.py` to Pearl, so the under-lock
continuity-check could not import `openrouter_pricing_engine.py`. It is fixed on
`main` in `314d3fbc` (see the table below). The live feed still dates from the
v1.8.182 release on 2026-09-23, so the 30-day provider freshness limit falls
around 2026-10-23. The fix took effect at the next renewal. The scheduled
renewal has since been retired (#1938); a restamp is on demand
(`scripts/renew-autotune-static-feed.sh`).

## v1.8.241 rollout notes — 2026-10-13

- One-time steps before the apply: the two `location = /v1/providers/app-attest…` nginx blocks (vhost backup kept), stats migration `031_hardware_trust_app_attest_auto` (shipped in v1.8.239 but never applied, because the runtime updater does not run `stats-migrate`; tooling gap #1984), then the `app_attest_recorder` step.
- After the apply: `/v1/providers/app-attest/challenge` answers 401 without a provider token; three `hash_required_provider_excluded` lines at reconnect (pre-existing, none after 08:33Z).
- Pending live checks: the first nightly retention run on the drain code (03:00 UTC), then the one-time `retention-vacuum-conversion` task once a run reports `backlog_drained=true`; >1 enrolled provider serving private traffic (#1967).

## Tool selection — in runtime v1.8.246 and later (merged 2026-10-15)

`33b6a3238` is an ancestor of tags `v1.8.246` and `v1.8.247`, not of `v1.8.245`.

| Payload | State |
|---|---|
| [PR #2020](https://github.com/Augustas11/macprovider/pull/2020), related issue #2014 | Merged as `33b6a3238c31b934ba2cef10e62814091092efbd`; coordinator and gateway changes await a signed runtime release |
| Live runtime observed by `scripts/ops/pearl-runtime.sh status` on 2026-10-15 | Coordinator and gateway `v1.8.245`; source differs from this merged payload |
| Release identity | Unassigned; refresh both trains and remote tags before selecting the next unused shared version |
| Acceptance | Required implementation CI and three audit lanes passed; hardware and signed-candidate buyer acceptance deferred at operator request |

The coordinator no longer rewrites required/named selections to `auto`. It
validates requests and preserves supported selections through dispatch, using
current loaded-model/runtime capability records to filter providers during
routing, queue resume, reconnect, failover and final dispatch. Missing/legacy
capabilities support existing `auto` behavior only. Incompatible explicit modes
are rejected before generation where possible, with provider-side validation
retained as a second boundary.

Returned provider data is checked before success: declared/selected function,
strict arguments and supported schema, complete envelopes, bounded output,
serial/parallel cardinality and `none`'s zero-call rule. Guaranteed streaming
output is withheld until validation; raw fragments are validated without the
ordinary auto-mode overlap repair. Unsupported requests fail with HTTP 400;
invalid generated output fails with HTTP 502 or a terminal stream error, never
a successful prose fallback. Existing cancellation, resource accounting and
settlement handling remain in place.

Gateway Chat Completions, Responses and enabled Messages preserve the same
contract in streaming and non-streaming translations, including named tools,
serial/parallel policy and terminal failure handling. Public capability
metadata reflects eligible provider enforcement claims rather than parser
acceptance. Exact native `mlx-community/Qwen3.6-35B-A3B-4bit` / `mlx_cache`
supports required/named; other native models support none/auto; loopback and
legacy providers retain auto only. Relay-blind/encrypted requests are excluded.
See the [full contract](../tool-selection.md) and
[matching CLI release entry](cli-release-train.md#tool-selection--merged-awaiting-a-later-candidate-2026-10-15).

Rollout uses `scripts/ops/pearl-runtime.sh status`, then `next`, then one
documented `next --run` step at a time from reviewed `origin/main`. Before a
Pearl mutation, follow the [rollout runbook](../runbooks/pearl-coordinator-rollout.md)
and state its expected downtime. The runtime and a signed provider candidate
containing this merge must both be present before live acceptance can establish
the guarantee; existing CLI candidate 1.8.242 at `27ae5dc84` predates it.

Deferred acceptance must prove required/named/none/auto across the buyer
endpoints, compatible-provider selection and explicit rejection when no
compatible provider exists, invalid-output streaming/non-streaming failures,
and cancellation/disconnect settlement behavior. Confirm the live capability
projection against the serving model/runtime. Retain existing signed evidence;
SPEC-010-R003 and SPEC-047-R003's changed mapped paths remain pending their
applicable acceptance. No runtime release, Pearl apply, catalog activation or
provider recommendation change was performed for this entry. Issue #2014 stays
open until hardware and authorized signed-candidate live acceptance pass.

## Next coordinator release — tag unassigned, net changes vs v1.8.241

Merged, waiting for this train:
- [x] #2314 (Related: #2312) — live in runtime v1.8.286 (2026-11-12); canonical JSON: whole numbers at or above 2^63 no longer overflow to 2^63−1; exact int64 guard in coordinator `jcs` and `computeintegrity` and in the `phase7-verify` canonicalizer (merge `e2e9f0be3`). Live step: the next coordinator runtime update through `scripts/ops/pearl-runtime.sh status` then `next --run`; the verifier change ships with the next phase7-verify build. In-range output is unchanged, so no stored digest changes.
- [x] #1983 privacy reject reasons (SPEC-049-R030) and in-band identity key rotation (R031), coordinator and gateway side: merge `723ea9c5f` is an ancestor of runtime tag `v1.8.247`.

## Earlier plan: net changes vs v1.8.236 (shipped in v1.8.237 / v1.8.239 / v1.8.241)

One runtime train, applied **after** the next CLI release (#1944's deploy order puts the CLI first). Expected downtime: one signed-updater apply. Measured with the short-quiesce updater: about 1.5 to 3 min of gateway/coordinator restart (v1.8.259 about 2 min 38 s to public health, v1.8.284 about 3 min, v1.8.285 about 90 s; see the entries above and `docs/runbooks/pearl-coordinator-rollout.md`). The older 15-20 min figure came from the pre-short-quiesce v1.8.216-v1.8.218 rollouts and does not apply to the current updater.

Merged, waiting for this train:
- [x] Shipped in **v1.8.237** (live 2026-10-10 07:05Z): #1942 coordinator log level (#1940 closed after the live check), #1945 BYOM catalog graduation, the #1943 on-call key digest in the coordinator environment.

To bundle when merged:
- [x] #1944 — merged 2026-10-10 as `3833ae851`; calendar-expiry removal, coordinator side (Tier-2 catalog expiry shape-only, autotune evidence supersession, trusted-pool on-call / grace warnings instead of unrouting).
- [ ] CB/MTP self-check bundle (branch `cli/auto-cb-slots`) — coordinator side of the native-MTP canary.

Configuration riding the same restart:
- [ ] `MACPROVIDER_SPEC043_ONCALL_AUTHORITY_KEY_SHA256` from #1943 in the coordinator launch environment, then sign and upsert the on-call readiness record (`signed-journey.yml (journey=oncall-readiness)`, `coordinator-cli trust-pool-oncall upsert`).
- Not in this train: `production_activation` (#1880 step 4). Both active candidate pools were retired on 2026-10-10, but activation waits for a hardware-backed production pool root key; the custody disclosure must state real custody, and `software` is rejected.

Not in this train: #1909 settlement-evidence retention (own train when ready).

## Earlier: net changes vs v1.8.211 (historical)

`v1.8.211` was applied through the signed runtime-only updater on 2026-10-02.
The 24-hour baseline window completed after **2026-10-03 13:12:23 UTC** and was
closed out on 2026-10-04. Positive-credit payability remained 400/400 in both
the newest and aged cohorts, the receipt-audit outbox reached zero pending, and
route-journal durability held. Issue #1775 is therefore closed; the broader
capacity and datastore migration work remains tracked by #1793.

The October 4 reconciliation error is a historical-rate compatibility defect,
not evidence of SQLite corruption: internally consistent settled credits were
compared with the current rate card. Four September 28 probe credits are a
separate historical evidence gap: recovery recreated their credits from
`request_log`, but no attempt-output or receipt evidence survived, so they
remain intentionally nonpayable. Neither residual indicates a fresh-cohort
payability regression.

The next tag must be selected only after checking the shared coordinator/CLI
namespace.

| Net change in coordinator / gateway / Pearl assets | Status | PR |
|---|---|---|
| Ordinary chat prompt billing cap adds 64 tokens of chat-template headroom so short prompts within the cap bill the provider-reported count. Missing-usage estimates and buyer-authorized relay-blind caps stay unchanged; inflated reports remain bounded. Coordinator-only behavior change; gateway already has the allowance and no provider CLI update is required. | merged `e23afb5a4` 2026-10-10; runtime release and rollout pending. Required CI and three audit lanes passed. | [#1936](https://github.com/Augustas11/macprovider/pull/1936) ([#1905](https://github.com/Augustas11/macprovider/issues/1905)) |
| Selected-pool model listings contain only that pool's eligible entries; successful disclosure binds to the actual served route, and pool-model refusals omit pool disclosure and blank unserved model logs. Add authenticated source verification and atomic no-dispatch closure exports with strict registry parsing, one export snapshot, and settlement-write fences. The exporter remains disabled and fails closed until reviewed production provenance is wired. | merged `00700349b` 2026-10-07; not released or deployed by this change | [#1883](https://github.com/Augustas11/macprovider/pull/1883) ([#1880](https://github.com/Augustas11/macprovider/issues/1880)) |
| Pool-scoped BYOM: admit, disclose, route and settle non-catalog models inside Trusted Pools; add route-snapshot v2, non-creator member payment, bounded pool pricing, artifact-feed activation, updater rollback/preflight support, and provider proposal surfaces. | Merged as `7b5c2bc6c` on 2026-10-05; bounded production canary completed under #1816; full signed pool-model acceptance remains in #1880 | [#1830](https://github.com/Augustas11/macprovider/pull/1830) / [#1816](https://github.com/Augustas11/macprovider/issues/1816) |
| Stage 3B deployment tranche: ship the merged Stage 3A money-path evidence journal so provider credit and compact attempt-output evidence commit atomically in SQLite; initialize indexed bounded materialization, poison-safe retention, receipt-time on-demand projection, fail-closed evidence checks, and journal health metrics on Pearl. | Stage 3A implementation merged as `502516d52` 2026-10-03; Stage 3B deployment not live | [#1835](https://github.com/Augustas11/macprovider/pull/1835) |

### BYOM canary completion and #1880 follow-ups

[#1816](https://github.com/Augustas11/macprovider/issues/1816) is closed for the
bounded operator-run production canary. The 2026-10-07 recapture passed all ten
native/GGUF paid-path checks, the in-flight attestation-removal zero-bill fence,
role-state observations, rollback preflight, and restart checks. The complete
signed pool-model journey failed; no pool-model conformance promotion or
unrestricted product launch is claimed. See the
[completion handoff](../handoffs/1816-completion-20261007.md).

[#1883](https://github.com/Augustas11/macprovider/pull/1883) implements listing,
disclosure, eligibility-copy, and authenticated evidence foundations. Its merge
does not deploy those changes or complete the production journey. Remaining
source provenance enrollment, gateway refusal/pre-quota proof, accounting and
lifecycle findings, guided approval/recovery, actual scoped earnings visibility,
adapter proof, and explicit catalog graduation are tracked in
[#1880](https://github.com/Augustas11/macprovider/issues/1880).

The original rollout sequence below remains the historical launch plan. Fresh
release/acceptance work and any resulting conformance promotion belong to
#1880 and require reviewed released code and complete signed evidence.

1. **Close the launch gates.** Land the post-#1830 hardening PR: production
   Trusted Pool activation now requires an out-of-database manifest-acceptance
   high-water witness, startup/replay fail closed if `coordinator.db` rolls back
   below that witness, the gateway strictly parses the embedded pool segment in
   pool model IDs, and `phase7-verify` enforces the full `pool_model_id`
   grammar. Fresh signed journey evidence for the new #1830 requirements and
   affected SPEC-046/SPEC-047 rows still belongs to the reviewed Pearl release
   and live production canary, not a local branch.
2. **Prepare Pearl without enabling traffic.** Add the artifact-feed nginx
   locations, configure all six
   `trusted_pools.pool_model_pricing_bounds` values and required
   `provider_owner_account_ids`, verify atomic SIGHUP reload, and prepare one
   creator plus one non-creator canary member. Recompute pricing bounds from
   the rate card that will be live; do not copy stale example values blindly.
3. **Cut and apply one reviewed release.** Use the next unused shared tag and
   include #1830 with the other rows in this train. Apply through the
   transactional updater using the safe mixed-version sequence above. Run
   `coordinator pool-rollback-preflight` before any rollback, and keep pools
   paused until the updater transaction commits.
4. **Cut the signed provider release.** Ship Malibu.app and the standalone CLI
   from the reviewed merged line. Never attach an ad-hoc or locally signed
   provider build to the live coordinator.
5. **Run the bounded production canary.** Propose and accept one non-catalog
   GGUF/llama.cpp model and one non-catalog native MLX model. Prove the pool
   `/v1/models` view and “pool-attested, not network-verified” disclosure,
   streaming and non-streaming buyer requests, enforce-mode receipt finality,
   and ledger credit to the member that served each request. Prove neither
   model is globally routable.
6. **Exercise failure boundaries before widening.** Rotate and revoke entries
   with traffic in flight, restart each component in the documented order,
   reconcile holds, and perform the rollback drill without lost rows or
   resurrected authority. Observe binding churn, route-fence failures,
   pool-model 503s, route-snapshot pressure and settlement-hold age. Pass 38's
   isolated Lima 503 (48/49 rollover requests settled, followed by recovery)
   was accepted for merge, but a production recurrence must be attributable.
7. **Widen only after evidence is signed.** Attach fresh complete acceptance evidence to
   #1880, update CONFORMANCE, and then expand creators/providers. Global catalog
   graduation remains a separate explicit decision: implement the
   SPEC-047-R012 aggregate, SPEC-047-R011 probe-evidence record and
   `macprovider.intake-decision.v2`; permissionless global earning remains out
   of scope until compute-integrity attestation exists.

### Stage 3B deployment and acceptance sequence

Stage 3B names the production deployment and acceptance tranche for the merged
Stage 3A implementation; it is not a second implementation or a historical
evidence backfill.

1. **Use the completed v1.8.211 baseline as the comparison point.** Preserve
   the recorded 400/400 positive-credit cohorts, zero-pending audit outbox,
   route-journal durability counters, and buyer health. Do not treat the seven
   historical settled-credit rate mismatches or the four probe-era evidence
   gaps as fresh Stage 3B regressions.
2. **Cut one reviewed runtime-only release from current `main`.** Select the
   next unused shared `v1.8.N` tag, reserve it in both release trains, build the
   signed coordinator/gateway pair through `pearl-runtime-release.yml`, obtain
   the protected-environment approval, and run the independent repository
   release verifier. Preserve the live catalog, provider recommendation,
   operator nginx, and normal 60-second updater health setting.
3. **Apply Stage 3B through the transactional updater.** Record the preflight
   disk budget and rollback snapshot, apply once, and prove local/public health,
   provider recovery, buyer serving, schema initialization, updater
   `already_current`, and no armed transaction. Any restart establishes a new
   24-hour acceptance boundary.
4. **Run the Stage 3B evidence window.** Require zero hot-path write failures,
   zero terminal evidence loss or false missing-evidence refunds, bounded
   journal pending age, zero unacknowledged poison growth, materialization that
   keeps pace with arrivals, and an audit outbox whose drain rate exceeds its
   arrival rate. Track historical reconciliation compatibility separately so an
   old settled-credit rate comparison cannot be mistaken for journal failure.
   Also prove settlement catch-up completes and record buyer latency before
   declaring the SQLite stage complete.
5. **Then begin Stage 4 under #1793.** Land the Postgres ledger/evidence schema,
   migration and reconciliation tooling, and async dual-write while SQLite
   remains read-authoritative. No production schema migration, read switch, or
   settlement cutover occurs before the protected staging run sustains 30
   requests/s for 24 hours with parity and rollback evidence. Read, settlement,
   and hot-path cutovers remain separate later gates; retention/export,
   backup/restore, updater snapshot retention, and operator runbooks remain
   Stage 6.

**2026-10-02 v1.8.211 apply.** The protected release built the immutable signed
runtime from exact tag commit `5550efd47`; repository verification passed and
the runtime-only lane preserved the provider recommendation, operator nginx,
and live catalog. The first apply failed closed at 12:51Z because creation of
the new recovery/outbox indexes on the 9+ GB money database exceeded the normal
60 s coordinator health window. The updater rolled coordinator and gateway
back to v1.8.210, restored serving and provider readiness, and left no armed
transaction. Following the bounded precedent used for v1.8.200, the service
health window was temporarily raised to its supported 300 s maximum. The
second transaction created its snapshot at 13:08:49Z, completed one-time store
initialization in about 204 s, began listening at 13:12:23Z, and passed local
and public health, provider recovery, serving, TLS identity, and ready-provider
gates at 13:12:30Z. The configured health window was then restored to 60 s;
the updater reports `already_current` and no transaction is armed.

Immediate evidence at 13:14Z: six of seven providers were policy-ready; the
outbox gauge was fresh and declined from the pre-release 210,406 rows to
170,402, with 8,642 rows drained since process start and 106 poisoned rows
still open. Short 200 ms drain attempts recorded 425 successes and 131 deadline
errors, so the drain is making progress but has not yet proven sustained
capacity. Route evidence recorded 37 durable journal inserts, 727 successful
materializations and one materializer error; primary route inserts recorded 35
successes and two errors. The bounded weekly settlement catch-up is active but
still reports more historical unmarked windows after each four-window pass.
The failed and successful attempts retained two new 12 GB rollback snapshots;
68 GB remained free. This production observation does not satisfy #1793's
30 requests/s for 24 hours acceptance gate or close its retention, backlog,
SLO, Postgres, and rollback work.

**2026-10-02 v1.8.210 apply.** The protected release built the signed runtime
pair from exact tag commit `6756706b`; the repository release verifier passed,
and Pearl's updater completed the schema-15-to-17 transaction with an 11 GB
rollback snapshot. Public coordinator and gateway health both reported
`v1.8.210`, the updater reported `already_current`, services were active, and
the live catalog symlink remained
`published-2026-09-25-artifact-hash-correction-v1-d9e402203f81679e`.
Demand telemetry recorded three privacy-bucketed paid smokes: one served Llama
request, one capacity-constrained Qwen request, and one unknown-model request.
The new checkpoint owners were non-busy and successful; all 78 observed billing,
settlement-output and settlement-receipt transactions succeeded. Route snapshot
materialization recorded 163 successes and one classified deadline error, while
the durable journal recorded 89 successes. The outbox drainer demonstrated its
bounded five-batch catch-up (five consecutive 100-row batches), but its
stats/prune queries continued to hit short deadlines and later drain passes were
skipped under active buyer traffic. The initial zero-pending gauge was therefore
stale, not proof of an empty backlog: a direct indexed count at 09:22Z found
210,406 pending rows, 106 unacknowledged poisoned rows, and 756,281 retained
rows. The deferred billing startup scan also reached its designed 30 s timeout
after listeners were already serving. Durable evidence and buyer serving stayed
healthy, but the growing historical outbox remains open scaling work under
#1793 rather than a quiet-rollout or backlog-closure claim.

## Open Pearl actions (not new code)

- **Short chat prompt billing headroom — merged, rollout pending (#1905 / #1936).** Include `e23afb5a4` in the next reviewed signed coordinator runtime through `scripts/ops/pearl-runtime.sh` (`status`, then `next`; `next --run` executes one documented step). After rollout, verify a short chat whose provider-reported prompt count exceeds the bare byte estimate but fits within `estimateTokens(req.raw) + 64`: buyer usage and `ledger_request_credits.charged_prompt_tokens` must match, and the signed receipt must verify without changing the credited prompt. Existing regression evidence proves reported 62 bills 62, exact-cap 79 bills 79, and report 1079 bills 79; missing-usage estimation remains bare. This records merged code and its release acceptance check, not a completed live rollout. No historical ledger repricing is included.
- **Gateway settlement trailers enforced (2026-09-25 about 10:21Z).** The #1690 session set `coordinator.require_settlement_trailers: true` in `/opt/macprovider/gateway.yaml` (backup `gateway.yaml.bak-require-trailers-20260925T102055Z`) and restarted the gateway. Proof requests settled with hold 0 and `spec022_verified`, with no `missing_settlement_finality_trailer`.
- **Coordinator start-to-listen budget — code merged, rollout pending.** v1.8.198 takes 25–44 s from start to listen on Pearl, against the updater's 60 s health window. #1763 makes the timestamp normalization and prompt-token split repairs one-shot and moves the settlement startup scan behind the listeners under a 30 s timeout. The next coordinator release must prove listener timing and check for `billing startup scan failed` before this action is closed; a timed-out scan is recovered by the existing nightly/admin reconcile paths.
- **Held reservation backlog — bounded code merged, operator drain pending (#1752).** The 2026-09-25 snapshot found 47,408 `status=active AND settlement_hold=1` reservations: 46,028 on `acct_902fdfc…` (likely the synthetic buyer) and 1,368 on the OpenRouter account, dating back before 09-11, with none new since 10:00Z on 09-25. #1763 prevents repeated full sweeps by selecting due rows, persisting backoff/review state and exposing backlog age/count telemetry, but deliberately does not move money or release quota for ambiguous rows. After the release is live, audit the backlog categories, resolve them through the operator procedure, and record the drain evidence on #1752.
- **Raw coordinator config boundary — code merged, rollout pending.** #1763 keeps the raw Pearl `coordinator.yaml` and overlay on Pearl during deploy validation/migration; only sanitized normalized projections leave the host. Confirm the next full deploy reports exact remote config hashes and completes its config-mode/C2 precheck without creating local raw-config artifacts.
- **Auto-prefix cache billing — code merged, rollout pending (#1769 / #1768).** After the coordinator rollout, send a growing multi-turn streaming conversation with `stream_options.include_usage`. On a warm first attempt, verify that flat `usage.cached_prompt_tokens` is positive and equals `usage.prompt_tokens_details.cached_tokens`; then confirm the matching `ledger_request_credits.cached_prompt_tokens` is positive, the prompt charge uses the uncached-at-prompt-rate plus cached-at-cache-hit-rate split, and the billing-time routing decision records the same effective cached count. `sticky_result = no_key` is expected for this authenticated cache-only path and must not quarantine the row. A provider CLI or gateway rollout is not part of this fix.
- **Pearl updater snapshot retention (2026-09-25).** `macprovider-pearl-update` keeps every transaction snapshot under `/var/lib/macprovider-pearl-updater/transactions` (about 6 GB each, a DB copy) with no retention. It filled `/` to 100%. 29 old snapshots were removed at about 09:03Z, and v1.8.197 onwards remain. Each apply also stops the coordinator for about 6 min while it copies the DB. Both need an updater change: retention, plus a snapshot that doesn't block serving.

These came with #1706 but are not active on Pearl, because the recent releases
were applied as binary swaps. Evidence: the live unit file is dated 2026-07-23,
while the binary is dated 2026-09-23.

1. **Install the current `macprovider-coordinator.service`**, which adds
   `RuntimeDirectory=macprovider`. Without it the coordinator cannot write
   `/run/macprovider/coordinator-applied-config.json`: the record is missing
   today, so the catalog-content lane's `config_applied` preflight is **NO_GO**.
   The next full `deploy-pearl-vps.sh` run from a tag ≥ `2b352720` installs it.
2. **Reinstall the Pearl updater** (`PEARL_RUNTIME_TASK=updater-bundle scripts/ops/pearl-runtime.sh`)
   so it ships the full verifier bundle and `autotune_window.py`. Its installed
   scripts are still `catalog-release.py` and `sign-catalog.go` only. The updater
   timer is disabled, so this is not urgent on its own — but it becomes a
   **prerequisite of the #1693 enabling rollout** (step 1 there; pricing preflight
   hashes the installed updater, watchdog and guard module).
3. After (1), run `scripts/catalog-content-release.sh --preflight --commit
   <main sha>` once to confirm the lane reaches GO on a real content change.
4. **After the coordinator carrying #1714 is live (≥ `3abf42a8`)**, list the
   fleet's CLI-baked catalog as row-continuity evidence. Until then, idle
   1.8.123 providers on the baked `published-2026-09-02-gpt-oss-120b-v1` are
   kicked (`4001 catalog_incompatible`) by every content cut until Malibu
   restarts. The 2026-09-23 recurrence was #1705.
   - Confirm `/opt/macprovider/autotune/releases/published-2026-09-02-gpt-oss-120b-v1*`
     still has `autotune-candidates.json` + `.sig`.
   - Write that `releases/<dir>` line to
     `/opt/macprovider/autotune/.row-continuity-target` (at most 8 lines;
     deploy, renewal and rollback never rewrite it), then SIGHUP the coordinator.
   - Verify: the journal shows no `autotune row-continuity catalog … ` load
     error, and `/admin` shows those providers with
     `catalog_admission_mode = row_continuity`.
   - Exact commands: `docs/runbooks/autotune-feed-renewal.md` → "Row-continuity
     evidence".
   - Add a line for each future CLI whose baked catalog the fleet still runs.
     Remove a line once no provider advertises that release.
   - SPEC-023-R010 stays `pending` in CONFORMANCE until a content cut is
     observed that does not kick unchanged-row providers.

## Apply checklist (per coordinator release)

1. All in-scope rows above are `merged`; no row you need is `in progress`.
2. Pick the next unused `v1.8.N` (check both trains), create a signed tag on
   the `main` tip, and dispatch `pearl-runtime-release.yml` once.
3. Apply through `scripts/ops/pearl-runtime.sh`: run `status`, then `next`, then
   `next --run` one documented step at a time, from reviewed `origin/main`
   (AGENTS.md rule 8). State the expected downtime first. Steps, preflight and
   rollback: `docs/runbooks/pearl-coordinator-rollout.md`. Do not call the
   deploy scripts or the updater directly.
4. Verify:
   - `/healthz` on coordinator and gateway reports the tag;
   - the deploy's catalog step logged `equivalent`, `descends`, or an
     intentional override;
   - the retained window still holds the immediate predecessor;
   - `scripts/ops/pearl-runtime.sh status` reports the release live with no pending step.
   - if the release includes #1936, the short-chat usage, charged prompt, and
     verified receipt pass the prompt-headroom check above.
   - if the release includes #1769, the warm-turn buyer usage and matching
     ledger/routing evidence pass the auto-prefix cache-billing check above.
5. Update this file: "Live on Pearl", "Recent coordinator releases", and reset the
   net-changes table. Put an entry in the CLI train only if the tag number or
   the recommendation matters there.

## Session protocol

- Update this file when a coordinator-affecting PR merges, a coordinator tag is cut or
  applied, or a catalog-content release goes live. If the update is **only**
  this file (or other docs), land it by its own small PR (`main` is protected
  and accepts no direct pushes; see `AGENTS.md`). If it rides with a code
  change, put it in that PR.
- If a live incident needs a hotfix coordinator cut, record the owner and the tag
  here **before** dispatch, so a parallel session does not cut the same number.
