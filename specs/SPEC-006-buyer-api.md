# SPEC-006 - Buyer API Gateway: Mac Provider's first public buyer surface

**Version:** 0.9.101 (2026-12-07, Router Backend Phase B: per-model overrides, Apple Silicon spillover, and demo-session cookie binding)
**Depends on:** SPEC-001 v1.9.56, SPEC-002 v1.6.33, SPEC-003 v0.7, SPEC-004 v0.3.2

**Change log v0.9.101 (2026-12-07, Related: #2688, Related: #2682):** Amend `SPEC-006-R030` and `§6.8` for Router Backend Phase B and edge-resilient demo sessions. Adds optional per-model `router_backend.models[].{base_url, api_key, allow_spillover}` overrides, per-upstream circuit breakers isolated by endpoint URL, and opt-in Apple Silicon-first → routed spillover (`allow_spillover: true`) on gateway model-slot saturation or coordinator `503`/`429` saturation when BOTH `!priorProviderDispatch` and `X-MacProvider-Settlement-No-Prior-Dispatch == "1"` hold (refunding local reservations before routed dispatch and falling back to the original saturation response if routed billing declines). Updates `POST /auth/demo-session` to also issue a signed `HttpOnly` `mp_demo_session` session-binding cookie (`v: 2`, domain-separated HMAC, failing closed if invalid/mismatched; `/24` IPv4 and `/64` IPv6 subnet fallback without a cookie) with `Access-Control-Allow-Credentials: true` on demo-capable allowlisted origins.

**Change log v0.9.100 (2026-12-06, Related: #2688):** Add `SPEC-006-R030` (Router Backend Phase A) and amend §1.6 and §5.5.1. Configures router-only catalog models served via the gateway's outbound router adapter on `POST /v1/chat/completions` and discovered in `GET /v1/models` for authenticated prepaid (`SPEC-052`) and stake-allowance (`SPEC-050`) accounts. Requests to router-only models refuse demo, free donation, `WalletSession` (`mps_`), Trusted Pool, `relay_blind`/privacy-class, and wholesale postpaid callers fail-closed; accept and clamp `max_completion_tokens`; strip caller identifiers (`user`); force `store: false`; isolate prefix cache keys with a rotating HMAC key; zero client-visible `usage.prompt_tokens_details.cached_tokens`; journal holds write-ahead before dispatch (`0` retries); and surface `GET /v1/receipts/{request_id}` with `receipt: "none"` and `settlement_outcome: "gateway_metered"`. §1.6 property 13 discloses that router-only requests traverse the external router backend in plaintext with no hardware attestation, no signed provider receipt, and gateway-metered settlement.

**Change log v0.9.99 (2026-12-06, Related: #2675):** Amend the retryability classes and §13.4. `tool_calls_dropped` (SPEC-018 §3.1.1) is permanent (`retryable:false`): the model ran the turn and it is billed, and the identical request may fail the same way. Its non-streaming HTTP 502 carries `X-Should-Retry: false` on Chat Completions, Responses and Messages, and the gateway's id-less dedupe keeps it, streamed or not, as a delivered answer, so an identical id-less retry is replayed or refused as the durable duplicate, never run or billed again. §13.4's "502: retry" excludes it.

**Change log v0.9.98 (2026-12-06):** Amend §17.5.1 and SPEC-006-R026. The stream ceiling now adds the prompt's prefill allowance, `ceil(estimated_prompt_tokens / first_token_prefill_tokens_per_second)` seconds, to both the max_tokens term and its `coordinator_request_seconds` floor, still capped by `stream_ceiling_max_seconds`. Before, a cold 122K-token GLM prompt with `max_tokens` 8 got the 300 s floor while its first-token phase allowed 1520 s, so the ceiling cut the stream mid-prefill with `request_timeout`. A relay-blind envelope uses its validated `input_token_upper_bound` as the prompt estimate. Structured-output streams keep the SPEC-019 300 s sub-ceiling.

**Change log v0.9.97 (2026-12-05):** Amend §1.3 and SPEC-006-R012/R014 (§5.4.1). The `conv:` key is now scoped to the credential that sent the request as well as the account: the API key id (`key:<key_id>`) or the wallet session id (`wallet_session:<session_id>`). Two keys or wallet sessions of one account therefore never share a provider prompt cache, so one cannot read cache hits or timing to test guesses about the other's prompts. The HMAC now length-prefixes each field under the domain `spec006-v0.8-sticky-conversation-v2`. On Chat and Responses, a string `user` field (trimmed, non-empty, at most 256 bytes) also partitions the auto-prefix tag, so an app that names its end users keeps their cached prefixes apart. The gateway's id-less duplicate replay is keyed per API key too. Deploying this changes every key once: provider caches and any sticky entries start cold.

**Change log v0.9.96 (2026-12-05):** Amend §5.4 gateway request caps. `limits.model_shared_concurrency` limits how many requests the accounts it does not list may together have in flight on one model. No entry means no change.

**Change log v0.9.95 (2026-12-05):** §5.9, §6.1, §12, §15 and the OAuth acceptance cases. The gateway no longer serves `/account`; the console at `https://malibu.tech/console` is the account UI. A GitHub sign-in starts in the console and always returns to an address in `auth.oauth.return_to_allowlist`, and `public.account_path` is gone. §1.6, §12.5, §13: the docs live at `https://malibu.tech/docs`, and the gateway's `/docs` redirects there. The buyer disclosure rules apply to that console, which is maintained and checked in its own repository.

**Change log v0.9.94 (2026-12-05):** Amend §5.3 `/v1/models` `capabilities.reasoning`. Two builds that ship the Qwen3.8-27B template have their own provider floor for `reasoning`: DaisyRose-27B needs CLI 1.8.297 or later, and the uncensored Qwen3.8-27B needs CLI 1.8.317 or later. An older CLI answers a `high` request without thinking.

**Change log v0.9.93 (2026-12-04, Related: #2601):** Add SPEC-006-R029. `POST /v1/swarm/completions` and `POST /v1/swarm/batch/completions` accept an optional `max_total_usd_micro`, a fail-closed dollar cap next to `max_total_tokens`, and report `usd_micro` per seat and `complete_total_usd_micro` when it is set. `GET /v1/swarms/{swarm_id}/usage` reports `latency_ms` per seat. `GET /v1/swarms/available` lists the supported `caps`. Two results change for calls that use only `max_total_tokens`: a council whose judges were skipped by the cap now fails instead of passing, and a task where no seat ran reports complete totals of 0 instead of null.

**Change log v0.9.92 (2026-12-04):** §5.4.3. A pool model name shared by several builds is served by one of them (SPEC-042-R015). §7.7 and §5.5: the SPEC-052 prepaid balance (`/v1/balance`), `402 insufficient_balance` and `billing_class` `prepaid`. Payment UI and docs for it are allowed.

**Change log v0.9.91 (2026-12-04):** §5.4.2 and §8.3. The engine selector gains `vllm`, mapped to `vllm_loopback` (SPEC-010-R009(h)). It is non-native like the other external engines.

**Change log v0.9.90 (2026-12-04):** §5.4.2 and §8.3. The engine selector gains `tensorfold`, mapped to `tensorfold_loopback` (SPEC-010-R009(g)). It is non-native like the other external engines.

**Change log v0.9.89 (2026-12-04):** §17.7 states that a verified request's completion debit is the coordinator finality's, clamped as SPEC-005 §6.1 clamps the provider credit. No gateway change.

**Change log v0.9.88 (2026-12-03):** §5.3.2. `/v1/openrouter/models` follows the live network. Two rows are always listed, paid, with no free alias: `Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2` (slug `z-ai/glm-5.3-flash-uncensored`, never the standard model's `z-ai/glm-5.3-flash`) and `aug11/Inkling-2-Mini-oQ4e-mtp-uncensored`. Every other model a provider serves is listed while it is served and has its own positive rate-card row, so a new model needs no gateway release. Rows with no capacity omit `capacity` instead of declaring 0, which schema 2.4 rejects. This supersedes the v0.9.40 rule that only an operator-chosen set is listed.

**Change log v0.9.87 (2026-12-03, Related: #2552):** §1.6 property 12. The disclosed conversation-cache TTL and file retention match the provider default: 12 hours, and 3 days on older provider versions.

**Change log v0.9.86 (2026-12-01, Related: #2552):** Amend §5.4.4 (`SPEC-006-R019`). Adds an account-level `privacy_required` setting. For accounts with `privacy_required` enabled, an absent `X-MacProvider-Privacy-Mode` header defaults to the SPEC-049 privacy class (`relay_blind_required` with privacy-class marker), plaintext bodies are refused with 400 `privacy_mode_unsatisfied`, and plain SPEC-041 envelopes without the SPEC-049 privacy-class marker are refused. Once the SPEC-049 privacy class is enabled on the gateway, plain SPEC-041 without the privacy-class marker is retired as a buyer-selectable mode, so `relay_blind_required` always hides both request and response content from network relays. Gateway `features.relay_blind_requests` and `features.privacy_class` default on.

**Change log v0.9.85 (2026-11-29, Related: #2530):** §5.3.2. `/v1/openrouter/models` declares `response_format` and `structured_outputs` for a row whenever the coordinator's `/v1/models` capability object carries `response_format: true` for it, without the SPEC-019 §4 `qwen2.5` / `qwen3` / `llama-3.3` substring filter. Every provider renders structured output: the provider's schema-instruction renderer (`StructuredOutputRenderer`) has a generic family besides the Qwen and Llama-3.3 ones SPEC-019 §4 names, and the coordinator already advertises the capability for every native provider. The v0.9.40 and v0.9.64 change-log entries keep their historical text; this entry supersedes their family bound. The filter is latent today, because the listing set is only Qwen3.6-35B-A3B, but would have hidden structured output from any other listed row. Tool descriptors keep the SPEC-018 family predicate.

**Change log v0.9.84 (2026-11-29, Related: #2530):** §5.4. An authenticated or demo request whose Chat Completions `max_tokens`, Responses `max_output_tokens` or `/v1/messages` `max_tokens` exceeds the model's output limit (`limits.model_max_output_tokens`, else `limits.max_tokens_per_request`, never above the demo cap for a demo caller) is clamped to that limit instead of answered `400 max_tokens_exceeded`. A 64,000-token request was refused on the 1M-context rows without a raised limit (Sage S2.1 Flash, DeepSeek-V4-Flash, MiniMax-M3.1, Inkling 2 Mini). The body stays buyer-authored (it is in the receipt prompt hash); the clamped budget is what the gateway reserves, forwards as `X-MacProvider-Internal-Max-Output-Tokens`, derives the stream ceiling from, and bounds usage by, so the provider never generates past it and billing never exceeds it. A negative value is still refused with `400 max_tokens_exceeded`. The coordinator reads the same clamped budget: where the body's `max_tokens` exceeds the authenticated `X-MacProvider-Internal-Max-Output-Tokens`, its phase classification and its streaming over-generation byte ceiling use the header value. Relay-blind envelopes are unchanged: their `max_output_tokens` is bound into the sealed envelope, so a value above the cap is still refused.

**Change log v0.9.83 (2026-11-29, Related: #2536):** §5.5. `GET /v1/usage` implements the `window` parameter (`today`, `7d`, `30d`; anything else is 400 `invalid_window`) and returns `window` and `window_start`; a window never starts before the gateway's kept demand rows (14 days). `quota` adds `resets_at`, `concurrency_limit` and `request_rate_per_second`. `models` is filled from the caller's own demand rows over the window, failed attempts included (`failed_requests`, `cached_prompt_tokens`). New `recent_requests`: the caller's newest 20 demand rows with time, model, stream, token counts, `result`, `failure_reason` and `total_latency_ms`. New `billing_class` (`donation` or `wholesale_postpaid`); `daily_tokens_limit` is now the limit enforced for the account, wholesale included. `keys` uses the §5.5 field names. No prompt, output, request id, provider, pool or routing label is returned. Relay-blind and privacy-class requests write no demand row and so do not appear. Reads are capped at 30 a minute per account. The Malibu app's Usage screen reads this endpoint.

**Change log v0.9.82 (2026-11-21):** §7.7. The `quota_exhausted` and `allowance_exhausted` 429s carry error type `insufficient_quota` instead of `rate_limit_exceeded` (gateway) or `rate_limit_error` (coordinator). Codes, `retryable: false`, and headers are unchanged. Codex rust-v0.168.0 to v0.171.0 maps a 429 of type `insufficient_quota` to its quota error ("Quota exceeded. Check your plan and billing details."; app-server `usageLimitExceeded`). Before, these 429s already ended the turn, since they carry no `Retry-After` (v0.9.79), but Codex reported them as "exceeded retry limit, last status: 429 Too Many Requests".

**Change log v0.9.81 (2026-11-15, Related: #2365):** Amend SPEC-006-R014 (§5.4.1). A `/v1/messages` request partitions the auto-prefix tag by `metadata.user_id` exactly as Chat and Responses do by `prompt_cache_key` (same 256-byte bound, same hash), because Anthropic Messages has no `prompt_cache_key` and agents such as Claude Code send one `metadata.user_id` per session. Measured on an M3 Ultra with GLM-5.3-Flash, 8 concurrent sessions sharing one system prompt: follow-up first-token time median 68.5 s and 0 conversation-cache hits with one shared key, 17.5 s and 24 of 24 hits with per-session keys. `metadata` is still never forwarded. Requests without a usable `user_id` keep the unpartitioned tag. An app that sends one `user_id` per end user gets one partition per user. `/v1/messages` usage (non-streaming body and the streaming `message_delta`) now reports the observed cached prompt tokens (the SPEC-006-R013 value) as `cache_read_input_tokens`, and `input_tokens` excludes them, as Anthropic reports usage: `input_tokens + cache_read_input_tokens` equals the provider prompt tokens. The `message_start` estimate is unchanged and carries `cache_read_input_tokens: 0`; an out-of-range cached count reports 0, as on Chat. `cache_creation_input_tokens` is not reported. Billing is unchanged; it settles from the provider chat usage, not from the translated body.

**Change log v0.9.80 (2026-11-14, PR #2374, Related: #2371):** §5.6 `/v1/status` counts providers **in service** (SPEC-002 v1.6.35 FR-B1, `/poolz` `in_service`; routable, or busy on every slot or under a capacity hold). `idle` and `degraded` are decided by that count, so a network whose providers are all busy is `up`. A provider in service but full is counted in `total_providers` and `pool.busy` and lists its model. `availability` is `no_awake_provider` only when no provider for the model is in service; a model whose providers are all busy is `no_free_slots`, never "warming up". `pool.degraded` counts only the `degraded` state. Per-model `degraded` follows FR-B1. Faulted rows (unavailable, draining, degraded) of a model that has a provider in service count toward that model's FR-B1 total only; they list no model and add to no exposed count. `slots_free` counts routable rows only. A model with no provider in service has no row against a coordinator that reports `routing_eligible`. A summary-only reply derives `pool.busy` from `summary.in_service` minus `ready` and puts the rest in `unavailable`.

**Change log v0.9.79 (2026-11-14, Related: #2360, #2362, #2363):** Three agent-client fixes. (1) `/v1/responses` streaming: an upstream stream that closes with neither `[DONE]` nor a `finish_reason` ends in `response.failed` with `error.code` `invalid_provider_response` (retryable), never `response.completed`, as `/v1/messages` already refused it. Like `/v1/messages`, the request settles with outcome `invalid_provider_response` and the stream is kept out of the id-less dedupe cache, so a retry is dispatched again. (2) `quota_exhausted` is `retryable: false` at the gateway, as at the coordinator: the daily quota refills only at the next UTC day. `X-RateLimit-Reset` names the refill and no `Retry-After` is sent: agent clients such as Codex sleep until a `Retry-After` deadline without a cap, so a day-long one would hang them instead of stopping them. The relay-blind `quota_exhausted` refusal now carries the `X-RateLimit-*` headers too. (3) `/v1/responses` forwards `reasoning.effort` `max` as `reasoning_effort` `max` (the SPEC-018 §3.12 set) instead of dropping it.

**Change log v0.9.78 (2026-11-13, Related: #2341):** SPEC-006-R028 adds two labels to the demand row, `served_path` and `served_rows`, read only from the coordinator's internal `X-MacProvider-Internal-Served-Path` (SPEC-002-R007) after an exact grammar check, as a response header or trailer. Unlike `serving_engine` they describe the provider that served after a failover and the path and rows it reported for that request; the value is self-reported and unverified. Both are nullable; absent means no valid value arrived. The gateway, not the column, enforces the path vocabulary. The value never reaches a buyer: the gateway's `X-MacProvider-*` response strip removes it, the gateway forwards no coordinator trailer, and a buyer-supplied copy is stripped at ingress. `GET /admin/demand-latency` keeps `cells` unchanged and adds `served_path_cells`, p50 and p95 per requested model, served path and row band. The labels never enter the R028 quantities or any routing input, and `served_path_cells` are not qualification or campaign goal-metric evidence.

**Change log v0.9.77 (2026-11-13, Related: #2320):** Add SPEC-006-R028, the gateway's serving telemetry quantities. For incrementally relayed streams the gateway records the gateway time to first reasoning delta and the gateway time to first answer delta, both from the gateway's request start to the receipt of the first upstream Chat Completions delta of that kind, identically for Chat Completions, Responses and Messages; `content` inside `<think>` tags counts as reasoning. The gateway output rate is the SPEC-002-R005 output estimate of the answer deltas over the gateway's first-to-last answer delta window, clamped at 2000 tokens/s; no provider-reported token count enters it. Whitespace-only text never sets either first-delta instant. Buffered streaming modes and non-streamed requests record all three absent; relay-blind and privacy-class requests write no demand row. Each row carries the validated streaming mode, a serving-engine label taken only from the validated SPEC-002-R007 route trace (the first-selected provider's engine family), and may carry bounded provider-reported timing labels. p50 and p95 per model and serving engine are read by an operator-key admin read; buyers never see them. None of these quantities is the SPEC-002-R005 routing TTFT, decode rate or service rate, and none feeds routing. The pre-existing demand-row `time_to_first_token_ms` and `output_tps_millitokens` stay, unchanged and named legacy. §16.3 points to R028.

**Change log v0.9.76 (2026-11-11):** Add SPEC-006-R027, the rollout buyer hold: an in-memory, operator-toggled gateway mode that answers new buyer requests with `503` `public_api_paused` and `Retry-After: 30`, lets in-flight requests finish, admits the rollout buyer canary by the sha256 of its API key, is read with an operator-key `GET /admin/buyer-hold`, and is reported in `/healthz` as `buyer_hold`. Starts held while the updater's runtime drop-in sets the start variable; no timer. §2.7 points to it.

**Change log v0.9.75 (2026-11-10, Related: #2269):** Amend §5.3 `/v1/models` `capabilities.reasoning`. Besides the families whose template always reasons (GLM-5, gpt-oss, DeepSeek-V4; provider CLI 1.8.262 or later, gpt-oss at any version), `reasoning` is true for Qwen3.5, Qwen3.6, Qwen3.8 and Nemotron-3 when an eligible native provider runs CLI 1.8.285 or later. That floor is the first CLI tag cut after this change, which renders thinking on for an explicit `reasoning_effort` (SPEC-018 v0.3.16 §3.12); if the Pearl runtime train takes v1.8.285 for this coordinator/gateway change, the first such CLI is 1.8.286, which still satisfies the floor. For these families `reasoning` means reasoning on request: a request without `reasoning_effort` (or with `none`) still answers without thinking. Qwen3-8B, GLM-4.5 and Gemma-4 stay `reasoning: false`, as the provider cannot split their thinking output. A buyer-UX conformance record still caps the capability (SPEC-023 §16.11). Amend §5.4a `/v1/messages` `thinking`: `disabled` maps to `reasoning_effort` `none` (was `low`), because an explicit `low` now turns thinking on for a template with a thinking switch. On GLM-5.3 and gpt-oss `none` renders as `low`, the same prompt as before; on DeepSeek-V4 and the Solstice GLM-5.3-Flash template `none` selects their thinking-off prompt. Enabled and adaptive are unchanged.

**Change log v0.9.74 (2026-11-10, Related: #2268):** Amend §7.2. On startup, before it accepts connections, the gateway expires the active quota reservations without a settlement hold, and the active concurrency reservations, that a previous gateway process left behind. A request admitted while the gateway shut down otherwise stayed active until the 24 h reaper, and every runtime drain counted it as in-flight. The quota transition is the reaper's (`expired`, zero settled tokens); settlement holds stay with the SPEC-022 reconciler and wallet-session reservations with their own recovery.

**Change log v0.9.73 (2026-11-08, Related: #2260):** Amend §5.4 gateway request caps and §5.3 `/v1/models`. `limits.model_max_output_tokens` maps a model id to an output limit (1..262144) that replaces `limits.max_tokens_per_request` for that model on Chat Completions, Responses (`max_output_tokens`) and `/v1/messages`. Keys match the coordinator's model equivalence (`NormalizeModelKey`), so one entry covers the model's accepted aliases; two keys naming one model are a config error. A model without an entry keeps the gateway-wide cap, so behaviour is unchanged until an operator sets one. The tracked `gateway.yaml.example` sets `zai-org/glm-5.3-flash: 65536` (the provider's 262144-token paged-KV pool shared by 4 CB rows leaves about 65K prompt plus output per row), and the Pearl stream-ceiling ops task adds or raises that entry in the live config. An omitted `max_tokens` still resolves to `limits.max_tokens_per_request` (or the model limit when lower), so the default quota reservation and stream ceiling stay bounded; the demo cap is never raised. Each `/v1/models` entry carries `max_output_tokens`, top level and in `capabilities`, equal to the limit chat admission enforces. Relay-blind envelope bounds keep the gateway-wide cap.

**Change log v0.9.72 (2026-10-31, Related: #2192):** Amend SPEC-006-R026. A provider holds a tool call until it is complete (SPEC-018), so a tool-only turn sent no frame for 9-51 s under concurrent prefill and decode-idle cut it. Streaming requests now send `X-MacProvider-Decode-Progress: 1`, and the gateway consumes the coordinator's `: macprovider-decode-progress` comment (SPEC-001-R015): it re-bases an armed decode-idle deadline, never arms one, and is never forwarded. Buyer bytes are unchanged. The decode-idle deadline also allows one shared-provider prefill of the served context: served context tokens / `first_token_prefill_tokens_per_second`, capped by `timeouts.decode_idle_shared_prefill_max_ms` (default 60000; 0 disables it without changing first-token scaling), and never below `streaming_idle_ms`. Missing context metadata takes the cap.

**Change log v0.9.71 (2026-10-31, Related: #2192):** Amend SPEC-006-R014 (§5.4.1). When a Chat or Responses request carries a string `prompt_cache_key` of at most 256 bytes, the auto-prefix tag is partitioned by it, so concurrent agent sessions that share one scaffold no longer share one provider conversation key. Sharing a key serialized their turns on the provider and evicted each other's cached prefix. Requests without the field keep the v0.9.31 tag. The Responses translation does not forward the field in the chat body.

**Change log v0.9.70 (2026-10-29):** Clarify terminal stream ordering, context-overflow errors for agent compaction, and discovery of existing model aliases. These changes do not establish deployed compatibility or expand routing equivalence.

**Change log v0.9.69 (2026-10-26, Related: #2156):** Scope §1.6, §5.10, and §22 plaintext and non-claim disclosures to default mode. Public privacy, docs, and signup disclosures distinguish the opt-in SPEC-049 privacy class without changing its claims, assurance labels, routing, or retention contract.

**Change log v0.9.68 (2026-10-24, Related: #2107):** Registers
`SPEC-006-R025` and `SPEC-006-R026`. `/v1/responses` no longer discards model reasoning. Provider
`reasoning_content` is returned as a Responses `reasoning` output item
(`reasoning_text` content) ahead of the turn's message and calls, streamed as
`response.reasoning_text.delta`, and `output_tokens_details.reasoning_tokens`
carries the provider's sanitized count. A `reasoning` input item becomes
`reasoning_content` on the assistant message built from the next assistant
output item, so interleaved-thinking models (DeepSeek-V4, GLM-5.3) see their
own reasoning in a tool loop instead of re-reasoning every round. This
replaces the v0.9.63 rule "Prior `reasoning` items are dropped". On
`/v1/messages`, assistant-history `thinking` block text becomes that turn's
`reasoning_content` (replacing v0.9.63 "accepted and dropped";
`redacted_thinking` stays dropped), and Chat Completions assistant
`reasoning_content` is forwarded unchanged. Billing is unchanged: reasoning
tokens stay inside `completion_tokens`. R026: every streaming buyer, not only
wholesale accounts, receives `: keepalive` SSE comments, and the first-token
deadline grows with the estimated prompt
(`first_token + prompt / first_token_prefill_tokens_per_second`, default
100 tok/s, capped by `stream_ceiling_max_seconds`), so a long agent prompt is
not cut during prefill.

**Change log v0.9.67 (2026-10-24, Related: #2107):** Registers
`SPEC-006-R024`. The gateway streaming ceiling default
(`timeouts.stream_ceiling_max_seconds`) rises from 900 s to 3600 s, so a full
32k-token reasoning answer from a slow serial provider is not cut mid-answer.
A plain stream cut at its ceiling now ends with a standalone SSE error
envelope `code: "request_timeout"` (`api_error`, `retryable: false`) and
`data: [DONE]`; `/v1/messages` emits it as an Anthropic `event: error`. It was
`provider_timeout`, and a frame torn by the cut could hide the envelope. The
usage row still settles as `provider_timeout` under §17.7 (new §17.7.1 named
mapping). First-token, decode-idle and structured-output timeouts are
unchanged. The gateway non-streaming wall and header timeout move only with
the SPEC-002 C2 relations (Pearl: 3660 s), and
`quotas.reservation_max_age_hours` must outlive the longest request bound.

**Change log v0.9.66 (2026-10-24, Related: #2107):**
- §17.1 `413 request_too_large`: before writing the 413, the gateway drains
  the rest of the oversized body, bounded to 8 MiB in total and a 5 s read
  deadline where the connection supports one. Rejecting with the body unread
  made net/http reset the connection, and nginx (streaming `/v1/` bodies)
  answered 502 instead of the 413. Limits and status codes are unchanged.

**Change log v0.9.65 (2026-10-24, Related: #2107):**
- §5.4a `/v1/messages` `thinking`: `enabled` with `budget_tokens` below 16384
  (or absent) and `adaptive` map to `reasoning_effort` `medium`; larger
  budgets map to `high`. Enabled or adaptive thinking never maps to `low`:
  the GLM-5.3 template renders `low` as "Reasoning Effort: Low" and the model
  then skips reasoning, and an omitted effort becomes the provider's `low`
  default when tools are declared (SPEC-018 §3.12). `medium` selects each
  catalog reasoning template's default level. `disabled` stays `low`; no
  `thinking` forwards no `reasoning_effort` and returns no thinking block.
- `signature`: thinking blocks carry `"signature": ""` (non-streaming) and are
  closed with an empty `signature_delta` (streaming). The Anthropic SDKs type
  the field as a string and accept the empty value. The gateway signs no
  reasoning, so it never emits a value that a client could mistake for a
  verifiable Anthropic signature. Thinking blocks a client echoes back are
  dropped before dispatch, so the signature is never checked.

**Change log v0.9.64 (2026-10-23, Related: #2107, post-merge re-audit):**
- §17.9 settlement: a coordinator `503 tool_grammar_provider_unavailable` is
  settled like `503 no_provider_available`. The gateway refunds it with a
  zero-token audit row only when the coordinator's no-prior-dispatch marker is
  present and no earlier gateway attempt of the request dispatched a provider;
  otherwise it settles through the finality-aware path as
  `upstream_provider_error`. It is not retried as a no-provider outcome.
- §5.3.2 `/v1/openrouter/models`: `tools`, `tool_choice` and
  `response_format`/`structured_outputs` are projected from the coordinator's
  `/v1/models` capability object for the model (provider eligibility and
  buyer-UX conformance masking applied), bounded by the SPEC-018 and SPEC-019
  family predicates. A capability the coordinator withholds is never
  advertised; a model the coordinator lists without capabilities advertises
  base parameters only; an unreadable coordinator `/v1/models` fails the
  document with `503 coordinator_unavailable`.

**Change log v0.9.63 (2026-10-22, #2107 — agentic coding clients):**
- §5.4a `/v1/messages`: `anthropic-beta` headers and unknown top-level keys are accepted and ignored (never forwarded); a case variant of a known key stays a 400. `thinking` is accepted: `enabled` maps to `reasoning_effort` (`budget_tokens` < 4096 `low`, < 16384 `medium`, else `high`), `disabled` to `low`, `adaptive` to the template default. With thinking enabled, provider `reasoning_content` becomes a leading `thinking` block (streamed as `thinking_delta`, closed with an empty `signature_delta`); without it reasoning is dropped. Assistant-history `thinking`/`redacted_thinking` blocks are accepted and dropped; `cache_control` is accepted on `tool_use`/`tool_result` blocks. `tool_choice: {"type":"any"}` maps to `required`.
- `/v1/responses`: `custom` tools (also inside `namespace`) are served as a function with one string argument `input` (a declared grammar is shown in the description, not enforced); `custom_tool_call`/`custom_tool_call_output` history round-trips; a call to a custom tool is returned as a `custom_tool_call` item (streamed whole). `local_shell` and `local_shell_call` items are refused with 400 `unsupported_tool_type`. OpenAI-hosted tools (`web_search`, `file_search`, `code_interpreter`, `image_generation`, `mcp`, …) are not offered to the model and are named in the `X-Malibu-Unserved-Tools` response header. Prior `reasoning` items are dropped; other unknown input items are a 400. `reasoning.effort` is forwarded as `reasoning_effort` for every value of the SPEC-018 §3.12 set, `max` included (v0.9.79).
- §5.3 `/v1/models`: each model entry carries `capabilities` (`tools`, `tool_choice` modes, `reasoning`, `response_format`, `vision`, `context_length`) and `supported_parameters`, derived from the predicates the coordinator and provider enforce (SPEC-018 §3.1/§3.11/§3.12). `tool_choice` lists `auto` plus the modes an eligible provider declares; `tools` for a family an older provider did not parse, and `reasoning`, need a provider CLI at 1.8.262 or later, so metadata never runs ahead of the fleet. The gateway re-emits both after type-checking and drops malformed values.
- `/v1/responses` named `tool_choice` may select a `custom` tool (`{"type":"custom","name":…}`).
- §17: a post-commit provider failure terminal SSE frame carries `error.reason`, the provider's bounded snake_case end status (or `provider_disconnected`), and names it in the message, so a buyer can tell a context overflow from a crash. The code (`upstream_provider_error` at the gateway) and settlement are unchanged.

**Change log v0.9.62 (2026-10-21, native sampling extensions, Related: #2054):**
The existing authenticated chat contract defines validated explicit top-k and
repetition controls, full-prompt request-local history, and unsupported-route
refusal/fallback. Defaults stay unchanged; implementation is not qualification.

**Change log v0.9.59 (2026-10-15, Related: #2016):**
Registers `SPEC-006-R022` (§5.4.5): bounded inline images for native Qwen2-VL
Chat Completions, ordered content preservation, exact qualified-capacity
routing, and media accounting. Responses, Messages, encrypted requests and
unsupported combinations retain explicit rejection. Implementation support
is not hardware qualification or live buyer acceptance.

**Change log v0.9.58 (2026-10-15, capability-bound tool selection, Related: #2014):**
- §5.4 tool selection (`SPEC-006-R021`) preserves `none`, `required` and named
  requests through translation and dispatch, filters by loaded model/runtime
  capability, and fails unsupported requests explicitly. It no longer rewrites
  `required` or a named selection to `auto`.
- §5.6 status exposes per-model `tool_choice_modes` from eligible provider
  capability claims; §5.3.2's OpenRouter string enum adds `none`/`required`
  only when backed by that compatible capability. A named function remains an
  object selection, not an enum string. Legacy providers preserve only the
  pre-existing `auto` behavior. These fields do not establish hardware
  qualification, deployment or released-provider acceptance.

**Change log v0.9.57 (2026-10-15, issue #1793 — request metadata retention):**
- §5.10 `/privacy` now names the shipped 14-day default of the coordinator
  `storage.request_log_retention_days` (SPEC-005 §2.1b) and states that an
  account's successful requests are kept as per-day, per-model totals for
  wholesale partner statements, with no request ids, prompts, or outputs.
- §5.5.1 receipt retrieval keeps following the `request_log` lifetime, now 14
  days by default; an older request id answers 404, as an unknown one does.

**Change log v0.9.56 (2026-10-15, issue #1985 — pool-scoped privacy class):**
- §5.4.4 (`SPEC-006-R019`): a SPEC-049 privacy-class envelope with an authorized Trusted Pool selection satisfies both `relay_blind_required` and `owned_provider` (SPEC-049-R032). `relay_blind_required` with a pool selection stays refused for a plain SPEC-041 envelope. The effective mode is `relay_blind_required`, and a pool-scoped privacy-class response carries a fourth fixed disclosure string. The other three strings are unchanged.

**Change log v0.9.55 (2026-10-15, public-repo cleanup):** Editorial, no normative change: generic wording for the third-party marketplace seller integration.

**Change log v0.9.54 (2026-10-14, issue #1570 — OpenRouter readiness):**
- Prompt-token estimates (§7.2.1). `ceil(bytes/4)` under-counted token-dense
  prompts (digits, code, JSON, emoji), so honest provider counts above the
  reservation were clamped and the buyer was charged less than the provider's
  count. It over-counted Cyrillic, CJK and indented code, so the coordinator
  context check rejected prompts a provider could serve.
- The prompt reservation (gateway) and the provider `prompt_tokens` bound
  (coordinator) are now the larger of `ceil(bytes/4)` and a class-weighted
  upper estimate, plus 64. No hold shrinks. Prompt holds grow to about 1.8x
  the tokenizer count on prose and code and about 4.5-5x on Chinese and
  Russian prose, in exchange for a bound that covers every calibration corpus.
- Coordinator routing and provider preflight use a class-weighted central
  estimate that stays at or below the tokenizer count on realistic text.
- The billed fallback estimates (`ceil(bytes/4)` with no provider usage) are
  unchanged.
- OpenRouter document (§5.3.2): `max_context_length` is the largest context a
  serving provider grants, including one that is full. Unavailable, draining
  and otherwise ineligible providers no longer raise it.
- Streaming terminal errors (§17.7.1 named mappings). A coordinator
  post-commit terminal frame with code `provider_error` reaches the buyer as
  `upstream_provider_error` (`api_error`), and `provider_disconnected` keeps
  its code (`server_error`), with gateway-owned messages, instead of being
  rewritten to `stream_malformed`. Settlement is unchanged
  (`stream_malformed`). Unknown codes stay `stream_malformed`.
- Streaming deadlines. The gateway decode-idle deadline (`streaming_idle_ms`)
  MUST be armed by the first content-bearing frame, not when the coordinator
  commits headers. Before that frame the provider is in admission and prefill,
  which the first-token deadline (`first_token_seconds`) and the stream ceiling
  bound. Arming decode-idle at commit made a long prefill expire as
  `decode_idle`, so a prefill-sized `streaming_idle_ms` was needed and
  decode-idle protection was lost. Operators size `first_token_seconds` for the
  longest prompt served and keep `streaming_idle_ms` at its bounded default.

**Change log v0.9.54 (2026-10-14, public-repo cleanup):** Editorial, no normative change: generic wording for the third-party marketplace seller integration; drops the removed phase5-onboarding directory from a naming note.

**Change log v0.9.53 (2026-10-13, issue #1062 — SPEC-050 stake allowance):**
- §5.12 adds the `/v1/stake` account surface, a service-token proxy to the
  coordinator owned by SPEC-050-R011.
- §7.4 runs SPEC-050 allowance admission before quota availability for API-key
  plaintext and relay-blind requests. An allowance-funded request does not
  count against the daily token quota (SPEC-050-R007).
- §7.7 adds `429 allowance_exhausted` and `503 allowance_unavailable`
  (SPEC-050-R007, SPEC-050-R014). Wallet-session and demo traffic are unchanged.

**Change log v0.9.52 (2026-10-13, issue #1991 — buyers never receive provider identity):**
- §5.4: no buyer-facing response on any path (success, stream, error, relay-blind, id-less retry replay) carries `X-Provider-Id`, `X-Provider-Assigned-Id`, `X-Provider-Fingerprint`, `X-Route-Provider`, `X-MacProvider-Provider`, `X-MacProvider-Route`, `X-MacProvider-Session`, or any equivalent provider or assigned-session identifier in a response header. The gateway deletes them at the buyer boundary, which supersedes the earlier gateway-emitted `X-Provider-Id` attribution header. Operators attribute a request to a provider from the coordinator `request_log` (keyed by the echoed `X-Request-ID`) and logs, never from the buyer response. No wire field is added.

**Change log v0.9.51 (2026-10-13, issue #1355 — buyer privacy mode and route trace):**
- §5.4.4: registers `SPEC-006-R019`. `X-MacProvider-Privacy-Mode` takes `pool` (default), `relay_blind_required` (the SPEC-041 envelope, fail closed: plaintext or a pool selection is 400 `privacy_mode_unsatisfied`) or `owned_provider` (an authorized Trusted Pool selection is required). Invalid values are 400 `invalid_privacy_mode`. Responses carry the effective mode and a fixed disclosure string that never overclaims. Pool-scoped privacy stays undefined (#1985) and fails closed.
- §5.4.4: registers `SPEC-006-R020`. The gateway forwards `X-MacProvider-Route-Trace` (SPEC-002-R007) only as an exact match of its closed grammar.

**Change log v0.9.50 (2026-10-11, issue #1911 — pinned slot-queue lane):**
- §7.8: the per-provider slot queue is FIFO within each of two lanes. Plaintext requests use one lane with the existing cap. Relay-blind and privacy-class chats waiting on their reserved session use a pinned lane governed by SPEC-049-R029, capped at half the plaintext cap. While both lanes wait, queue grants alternate. Plaintext deadlines, admission, direct dispatch and the capacity shed are unchanged.

**Change log v0.9.49 (2026-10-09, issue #1906 — capacity shed is a retryable 429):**
- §7.8 / §17.3: when the model has at least one serving-capable provider but every such provider is full, the coordinator returns `429` with `code: no_provider_available`, `type: rate_limit_exceeded`, `retryable: true` and `Retry-After: 1`. Full means the bounded slot queue expired or was at its cap, coordinator reservations already claim every free seat, or the provider refused with `error_queue_full` or relay backpressure and no alternate route exists. `503 no_provider_available` stays the answer when no serving-capable provider exists. The 429 is a pre-dispatch outcome: dispatched attempts behind it stay unbilled `503` attempt rows and the response keeps the no-prior-dispatch marker.
- §17.9: the gateway passes the coordinator capacity `429` through to every buyer, public and wholesale, with `Retry-After`, refunds it under the same no-prior-dispatch proof as the `503`, and retries it under `retry_503.retry_no_provider_available`. The wholesale `503`→`429` rewrite is unchanged.
- §7.8: the per-provider waiter cap is 4 or the provider's advertised `slots_total`, whichever is larger. A provider `error_queue_full` refusal holds that provider's routing only until its next forwarded completion (or a ready report when nothing is in flight) and returns the refused seat to the coordinator count. While other forwarded chats are open on that provider, the refused request waits in its slot queue for at most one queue deadline. While forwarded chats are in flight a provider report never lowers the coordinator count; after they finish, one lower ready report is ignored and the next consecutive one applies. Refusal and thermal reports lower it at once.
- Pinned requests whose target is full or reservation-blocked shed with the same `429`.
- §7.8 version skew: the coordinator writes the capacity `429` only when the request carries `X-MacProvider-Capacity-Shed-429: 1`, which the gateway sends on every coordinator chat hop. Without it (an older gateway, or a direct buyer-port caller) the coordinator answers the same outcome with the pre-v0.9.49 `503 no_provider_available`, same message, request-log status and no-prior-dispatch marker, so either deploy order is safe.
- §7.8 carries one canonical capacity status table; §2.12, §5.4, §17 and the refund text defer to it.

**Change log v0.9.48 (2026-10-09, issue #1880 — creator self-serve proxy):**
- §5.11 adds `/v1/creator/*`, the authenticated SPEC-043 0.3.0 self-serve creator surface. The gateway authenticates the caller's own account API key, drops client-supplied principal headers, and forwards a verified principal to the coordinator's service-token internal creator mount. It changes no buyer chat, quota, or money path.

**Change log v0.9.47 (2026-10-07, issue #1880 — coordinator no-dispatch source exports):**
- §5.4.3.2 defines a private operator-authenticated coordinator export for strictly bounded no-dispatch terminals, with immutable source provenance, atomic terminal fencing and closed fact projections. This does not promote acceptance or permit raw rejected-input disclosure.

**Change log v0.9.46 (2026-10-07, issue #1880 — source-export authenticity foundation):**
- §5.4.3.1 defines the producer-signed export envelope and reviewed key registry used as an authenticity building block for pool-model evidence. An authenticated envelope alone proves no refusal, accounting outcome, complete snapshot, or conformance. This version introduces no producer endpoint and no exception to SPEC-017 unserved-input redaction.

**Change log v0.9.45 (2026-10-07, issue #1880 — pool view and refusal isolation):**
- Clarifies SPEC-006-R018: an authorized pool view contains only that pool's current model entries, excluding global catalog rows and model classes. Pool-model disclosure is committed only for a successfully served response and uses the actual immutable route snapshot. Refusals carry neither pool-model header. SPEC-017 unknown-model redaction and pre-quota pool selection remain unchanged.

**Change log v0.9.44 (2026-10-05, issue #1851 — relay-blind settled disclosure):**
- §1.6 properties 7 and 9 gain the SPEC-022 v0.3.0 R-10.6 and R-10.7 buyer
  disclosure. A relay-blind request is charged only on `relay_blind_settled`,
  and any other terminal outcome releases or refunds its reservation. The new
  `relay_blind_settled` label is a charged relay-blind settlement lane and is
  never reported as verified. Copy only; no API, quota, or money change.

**Change log v0.9.43 (2026-10-01 — pool-attested models, #1816):**
- Registers `SPEC-006-R018` (§5.4.3): the buyer API surface for SPEC-042-R015 pool models. The default `/v1/models` never lists them; an authenticated pool-selected view lists only that pool's entries with a closed `macprovider_pool_model` object (pool-attested, not network-verified; engine set; exact artifact pair; creator-signed price; manifest provenance). Responses served for a pool model carry closed `X-MacProvider-Model-Disclosure` and `X-MacProvider-Pool-Manifest-Core-Digest` headers. Moved here from the SPEC-043-R014 draft; SPEC-043 keeps the creator and launch disclosure promise.

**Change log v0.9.42 (2026-09-30 — per-request output cap default):**
- `limits.max_tokens_per_request` default raises from 4096 to 32768. The cap bounds generated
  output only; reasoning models (qwen3.6, gpt-oss) exhaust 4096 before the visible answer.
  Reservation, reject-not-clamp, and demo cap (512) are unchanged. Production Pearl was
  hot-fixed to 32768 in the installed gateway config on 2026-09-30.

**Change log v0.9.41 (2026-09-30, reservation-bound provider output):**
For each canonical chat request, the gateway forwards its resolved completion
budget as authenticated `X-MacProvider-Internal-Max-Output-Tokens`. This is the
explicit accepted `max_tokens`, or `limits.max_tokens_per_request` when omitted
(the demo cap applies to demo traffic). The request body remains unchanged so
SPEC-015 prompt hashes and buyer signatures remain stable. Coordinator/provider
dispatch must apply this ceiling before generation, preventing provider credit
or compute from exceeding the gateway's reserved completion budget. Deploy the
provider first, then coordinator, then gateway; roll back in reverse. Older
coordinators/providers safely ignore the additive authenticated metadata but do
not enforce it, so the money-path gate is not complete until all three are live.

**Change log v0.9.40 (2026-09-30, OpenRouter Qwen3.6-only listing):**
- `GET /v1/openrouter/models` publishes the operator-chosen OpenRouter listing set, not every recommendable catalog row. The set is exactly `mlx-community/Qwen3.6-35B-A3B-4bit` (slug `qwen/qwen3.6-35b-a3b`), paid only, with no free alias. This supersedes the v0.9.29 "every live recommendable catalog model" rule. Reason: the operator lists only Qwen3.6-35B-A3B on OpenRouter. Llama 3.2 3B has low demand at its price, and a listed row that cannot serve tool traffic hurts OpenRouter tool routing. Every catalog row stays routable on `POST /v1/chat/completions`.
- Historical tool descriptors were `tools` (`boolean`) and `tool_choice` (`enum` `["auto"]`) for SPEC-018 §3.8 families only. v0.9.58 supersedes that auto-only description: §5.3.2 keeps the family predicate and derives additional string modes from compatible live provider claims; §5.4 forbids weakening `required` or named selections to `auto`.
- Structured-output descriptors: a text output modality MUST declare `structured_outputs` (`boolean`) and `response_format` only for a row whose modelID matches the SPEC-019 §4 family-rendering predicate (today the same `qwen2.5` / `qwen3` / `llama-3.3` substrings; the two predicates are kept separate because SPEC-018 and SPEC-019 govern them independently). Other rows MUST omit both. `response_format` is an object on the wire, so it uses the OpenRouter schema-2.4 `object` descriptor: `{"type":"object","properties":{"type":{"type":"enum","values":["text","json_object","json_schema"]},"json_schema":{"type":"unknown"}}}`. The OpenRouter provider guide defines `object` as "Nested object with per-key descriptors" and `unknown` as accepted but not machine-described. The guide's own example declares `tools` and `structured_outputs` as `boolean`.
- `response_format.json_schema` stays SPEC-019 strict-only. This change does not relax that.
- The dual paid/free projection rule stays for a listing that declares a free alias. The current set declares none. `SPEC-006-R010` stays pending.

**Change log v0.9.39 (2026-09-27, issue #1768 — auto-prefix cached-token billing):**
- Authenticated non-demo auto-prefix reuse remains non-sticky and continues to use
  `X-MacProvider-Internal-Conv-Cache`, but a valid first-attempt provider report now appears in
  both OpenAI `prompt_tokens_details.cached_tokens` and the billing-aligned flat
  `cached_prompt_tokens`. The coordinator prices those tokens at the SPEC-005 cache-hit rate.
- Demo, retry, invalid-count, and unmarked non-hit behavior is unchanged. Registers
  `SPEC-006-R017`.

**Change log v0.9.38 (2026-09-25, issue #1690 M9 — oMLX):**
- §5.4.2: the closed selector vocabulary gains `omlx`, mapped to the runtime class `omlx_loopback` (oMLX, SPEC-046-R009, SPEC-010-R009(f)). It is non-native like the other external engines.
- §8.3: `X-MacProvider-Engine` is also forwarded when its value is byte-exactly `omlx_loopback`.
- `SPEC-006-R016` stays pending. Pricing is unchanged.

**Change log v0.9.37 (2026-09-25, issue #1690 M9 — LM Studio):**
- §5.4.2: the closed selector vocabulary gains `lmstudio`, mapped to the runtime class `lmstudio_loopback` (LM Studio, SPEC-046-R009, SPEC-010-R007(i)). Like the other external engines it is non-native: 503 `engine_unavailable` without a Trusted Pool, and on a pool route only where the active allowlist has the class (SPEC-042-R014).
- §8.3: `X-MacProvider-Engine` is also forwarded when its value is byte-exactly `lmstudio_loopback`.
- `SPEC-006-R016` stays pending. Pricing is unchanged.

**Change log v0.9.36 (2026-09-24, issue #1693 — public rate-card staleness bound):**
- `SPEC-006-R008` (public rate-card) now states the gateway half of the SPEC-005-R013 I3 propagation contract (SPEC-005 §13.2): the gateway caches `/v1/rate-card` and `/v1/rate-card.sig` as one unit for at most 300 s and forwards the coordinator's `Cache-Control: public, max-age=300`, so the gateway plus one direct client cache trail a coordinator price change by at most 600 s. No other cache is bounded; the feed stays a recommendation feed and buyer billing never reads it. No wire change; this pins today's behavior.

**Change log v0.9.35 (2026-09-24, issue #1690 M8 — more engines):**
- §5.4.2: the closed selector vocabulary gains `mlxlm`, mapped to the runtime class `mlxlm_loopback` (`mlx_lm.server`, SPEC-046-R009, SPEC-010-R009). Like `llamacpp` and `ollama`, it is non-native: 503 `engine_unavailable` without a Trusted Pool, and on a pool route only where the active allowlist has the class (SPEC-042-R014).
- §8.3: `X-MacProvider-Engine` is also forwarded when its value is byte-exactly `mlxlm_loopback`.
- `SPEC-006-R016` stays pending. Pricing is unchanged.

**Change log v0.9.34 (2026-09-24, issue #1690 M7 — buyer engine selection):**
- New §5.4.2: a buyer MAY name the inference engine with the request header `X-MacProvider-Engine-Select`, closed vocabulary `native | llamacpp | ollama`, mapped to the SPEC-046-R002 runtime classes `mlx_cache`, `llamacpp_loopback`, `ollama_loopback`. Exact match only; there is no prefer mode. Absent means today's behavior.
- An unknown or conflicting value is 400 `invalid_engine_selection`. A non-native engine without a Trusted Pool selection is 503 `engine_unavailable`: global routes stay native-only. On a pool route the coordinator filters candidates by the coordinator-recorded runtime class (SPEC-042-R014). Both codes are `retryable: false`, and a request is never silently served by another engine.
- The gateway forwards the selection only as the internal `X-MacProvider-Internal-Engine` (runtime class) under the service-token bearer. Responses carry `X-MacProvider-Engine` with the served runtime class; it joins the §8.3 response-pass-through allowlist with a closed-value guard.
- Buyer docs say that engines differ and point to the M0 benchmark numbers. Pricing is unchanged: a request is priced by its model row (SPEC-005), whatever the engine.
- Registers `SPEC-006-R016` (pending). Not promoted.

**Change log v0.9.33 (2026-09-24, issue #1697 — buyer disclosure copy):**
- Authenticated `GET /v1/models` `tier1_disclosure`, authenticated `GET /v1/usage` `settlement_disclosure`, `/docs`, and the console MUST describe excluded paid paths as legacy direct provider tunnels and the coordinator buyer listener that bypass the gateway paid ledger. They MUST NOT name provider hostnames, internal coordinator URLs, or spec document IDs.
- Verified-model settlement and compute-integrity behavior is unchanged: enforce mode is still receipt-bound for covered paid entrypoints, observe mode is still disclosure-only, and buyer-visible compute-integrity settlement effect stays unavailable until live policy activation. The legacy direct-tunnel paths are not retired.
- Amends the buyer copy under `SPEC-006-R004` and `SPEC-006-R005`. No new requirement. Not promoted. The relay-blind disclosure version token is unchanged.

**Change log v0.9.32 (2026-09-22, issue #1669 — accept-release + one-decode queue):**
- Coordinator-local reservation of advertised `slots_free` MUST be released once the selected provider has accepted the request (successful WS relay start, or HTTP response headers). In-flight occupancy after accept is the provider heartbeat, not a second coordinator lease held for the rest of the stream. Failover/retry still MUST release before selecting the next route.
- The bounded pre-dispatch slot queue deadline MUST be no longer than 10 seconds (one 30B decode). The v0.9.26 3-second cap shed OpenRouter soak while the Mac was still decoding. Immediate overflow shed for non-wholesale reservation pressure is unchanged.
- Registers `SPEC-006-R015`.

**Change log v0.9.31 (2026-09-20, auto-prefix system+tools scaffold):**
- Auto-prefix conversation tags (SPEC-006-R012) now hash the **stable scaffold** when one exists: messages before the first `role=="user"` turn, plus a non-empty `tools[]` array. Unique first-user questions that share that scaffold MUST mint the same `auto.prefix.*` tag so provider ConversationCache LCP can skip-prefill the shared system+tools prefix. This MUST NOT enable SPEC-004 sticky affinity. HMAC, `account_id` scoping, demo exclusion, and `X-MacProvider-Internal-Conv-Cache` transport are unchanged.
- User-only requests with no tools keep the v0.9.28 first-user hash so unrelated chats do not collapse onto one key.
- Residual: if the buyer system prompt is unique per session (timestamps, session ids), the scaffold hash still misses across `--no-session` runs; ConversationCache LCP cannot skip a volatile prefix. Registers `SPEC-006-R014`.

**Change log v0.9.30 (2026-09-20, OpenAI nested cached_tokens):**
- Buyer `POST /v1/chat/completions` usage (streaming terminal chunk included) MUST include OpenAI `prompt_tokens_details.cached_tokens` reporting observed provider prefix reuse, including conversation-cache-only auto-prefix hits that are not sticky-creditable. Flat `cached_prompt_tokens` stays the billing-aligned SPEC-024 field (`0` unless sticky hit). Canonical rules live in SPEC-024 v0.2.3 §8 / SPEC-024-R002 and SPEC-005 v0.6.8 §5.3.1. Registers `SPEC-006-R013`.
- `/v1/responses` `input_tokens_details.cached_tokens` MUST use the same observed value.

**Change log v0.9.29 (2026-09-20, OpenRouter catalog listing):**
- `GET /v1/openrouter/models` MUST publish one paid schema-2.4 row for every live recommendable catalog model that has a complete positive coordinator rate-card row. The current live catalog is the 17-row `published-2026-09-19-openrouter-priced-v1` cut.
- Dual Llama 3B paid/free SKUs are unchanged: the free alias still emits only when that pool has enough ready-slot capacity to split without double-counting.
- `is_ready` remains live free-slot truth. Catalog rows with zero current ready providers stay on the document with `is_ready: false` and MUST advertise 0 request/concurrency/token-per-minute capacity. The document MUST NOT invent `is_ready: true`. Warm-provider redundancy is not a listing gate.
- Qwen3-8B and other priced catalog ids MUST no longer stay off this document until more than one warm ready provider.

**Change log v0.9.28 (2026-09-20, auto-derive prefix-cache conversation keys):**
- Authenticated non-demo `POST /v1/chat/completions` (including translated `/v1/messages` and `/v1/responses` paths that share `handleChat`) MUST derive a prefix-cache conversation tag when no sticky buyer tag produced a key. The tag is `auto.prefix.` + `hex(sha256(canonical_messages_prefix)[:16])` where the prefix is messages from the start through and including the first `role=="user"` message (case-insensitive).
- Gateway derives the tag and calls the existing `deriveConversationKey` HMAC (same `spec006-v0.8-sticky-conversation-v1` scope from §1.3). Sticky-path keys (buyer `X-MacProvider-Conversation` when sticky is on) still travel as `X-MacProvider-Internal-Conv`. Auto-prefix keys travel as `X-MacProvider-Internal-Conv-Cache` so coordinator `applySticky` / `stickyStore` never see them.
- This MUST NOT enable SPEC-004 sticky affinity by itself. Coordinator `applySticky` remains gated on `routing.sticky_enabled` **and** reads only `X-MacProvider-Internal-Conv`. The auto-prefix key flows through ConversationCache only; it does not pin a provider.
- Buyer-facing disclosure: `/v1/models tier1_disclosure.prefix_cache`, `/privacy`, `/docs`, and the console MUST state that authenticated non-demo chat sends the serving Mac an opaque HMAC conversation identifier for KV reuse. This closes the v0.9.8 SPEC-024 FR-CI10a gap for auto-prefix traffic (provider receipt of the identifier and independent TTL). Cross-provider linkability of a sticky-path `conv:` key remains the tracked residual when sticky is later enabled.
- Registers `SPEC-006-R012`.
- Demo traffic MUST NOT receive a prefix-cache key (unchanged demo isolation).
- When `routing.sticky_enabled=true` and the buyer sent a valid `X-MacProvider-Conversation` tag and coordinator sticky metadata agrees, the sticky key wins; auto-prefix is a fallback only when no sticky key is derived.
- Narrows the v0.8 "gateway MUST NOT create a conversation key otherwise" sentence: that MUST NOT applies to **sticky-affinity keys** only. Prefix-cache auto keys (this version) MAY be created for authenticated non-demo chat without the buyer header and without `sticky_enabled`.
- Explicitly carves the v0.8 sentence that rejected gateway-managed request-shape hashing: that rejection remains for sticky cookies / sticky identity. Prefix-cache auto tags (reserved `auto.prefix.*` namespace, MUST NOT mint cookies, HMAC keyed on authenticated `account_id`) are the v0.9.28 exception.

**Change log v0.9.27 (2026-09-18, OpenAI-compat tool_call_id rewrite):**
- `POST /v1/chat/completions` (and translated `/v1/messages` / `/v1/responses` bodies) rewrite inbound `messages[].tool_calls[].id` and `role:"tool".tool_call_id` values that do not already match SPEC-018 AC-31 `^call_[A-Za-z0-9]{16,64}$` to a deterministic `call_` + 32 lowercase hex SHA-256 prefix before coordinator validation. Empty or missing IDs still fail with `invalid_tool_call_id`. Matching assistant/tool IDs in the same request stay paired. Already-valid IDs MUST be forwarded unchanged.
- Registers `SPEC-006-R011`. Coordinator and provider SPEC-018 AC-31 validators stay strict on the rewritten body.

**Change log v0.9.26 (2026-09-14, OpenRouter overflow shedding):**
- The bounded slot queue distinguishes heartbeat-visible busy providers from coordinator-local reservation pressure. A non-pinned request MAY wait up to 3 seconds when an otherwise eligible provider reports `slots_free=0`, or while that provider is draining already admitted zero-slot waiters; requests that would exceed already reserved positive free slots with no existing zero-slot queue MUST shed immediately as retryable `no_provider_available`. This preserves OpenRouter benchmark smoothing without hiding true saturation overflow behind long queue waits.
- The OpenRouter filing probe records benchmark request exceptions and batch timeouts as structured failures so `--continue-on-error` always produces an evidence artifact.

**Change log v0.9.25 (2026-09-14, wholesale bounded queue smoothing):**
- Named wholesale `mp_` accounts (`auth.wholesale_account_ids`) participate in the same bounded coordinator pre-dispatch slot queue as other non-pinned traffic. This preserves gateway `429 no_provider_available` capacity shedding for OpenRouter while allowing the queue to smooth transient `slots_free=0` races during benchmark traffic.
- Pinned provider/session requests still MUST NOT enter the bounded slot queue.

**Change log v0.9.24 (2026-09-13, OpenRouter schema-2.4 native rows):**
- `GET /v1/openrouter/models` now uses the current OpenRouter model document format for new provider integrations: each model row carries `schema_version: "2.4"`, typed `input_modalities` and `output_modalities`, modality-owned `pricing` and `capacity`, root request/concurrency capacity, an honest volunteer-fleet `deployment_region`, and no `datacenters` entry unless operator-verified geography metadata exists.
- The legacy row fields `architecture`, `context_length`, root `cost_usd`, flat `supported_sampling_parameters`, `supported_features`, and `capacity_tpm` remain forbidden on this OpenRouter ingest path. Public `/v1/models` is unchanged.
- `/privacy` MUST name the shipped 90-day default coordinator `storage.request_log_retention_days` window while continuing to disclose plaintext volunteer-Mac processing and `compliance.zdr=false`.

**Change log v0.9.23 (2026-09-11, OpenRouter join on the live pool):**
- Additive unauthenticated `GET /v1/openrouter/models` schema-2.4 document. Public `GET /v1/models` is unchanged (OpenAI list + integrity/`tier1_disclosure`). OpenRouter ingest MUST NOT be served the sanitized public list.
- Dual Llama 3B SKUs: paid pool id `mlx-community/Llama-3.2-3B-Instruct-4bit` and free alias `mlx-community/Llama-3.2-3B-Instruct-4bit-free` that routes to the same pool after `NormalizeModelKey` strips `-free`. Qwen3-8B stays off this document until more than one warm node.
- Named wholesale `mp_` accounts (`auth.wholesale_account_ids`): no 100k/day cap; coordinator `503 no_provider_available` becomes gateway `429`; always emit a final stream `usage` chunk; gateway-only SSE comment keepalives. SPEC-001 FR-5 keepalives stay on the provider binary.
- Chat remains `POST /v1/chat/completions` on `api.malibu.tech`. No second host and no `/partner/openrouter` remap.
- Public `GET /privacy` retention page (`compliance.zdr` is false; prompts are plaintext on provider Macs).
- Registers `SPEC-006-R010`. Wholesale USD statements remain SPEC-005 D1a.

**Change log v0.9.22 (SPEC-041 composition):** Reserves the authenticated public relay-blind reservation route and SPEC-041 typed errors/metadata. Success and errors carry requested/effective privacy outcome, exact request-only scope, settlement labels, and retry action in the specified headers/JSON/SSE locations. Public relay-blind responses MUST NOT emit `X-Provider-Id` or equivalent stable provider identity. Buyer-supplied internal wallet-session/execution-auth headers are stripped and trusted values overwritten after authentication. Plaintext APIs remain unchanged while the draft feature is off.

**Change log v0.9.21 (2026-08-18, issue #1023 — close requirement-ID migration):**
- Accepts `SPEC-006-R001`..`SPEC-006-R009` as the exhaustive evidencable
  conformance units for this spec. `requirement_id_migration` is `complete`.
  R004–R009 stay pending until a signed journey-result promotes them. No
  wire-contract or settlement-matrix change. Do not promote from this close.

**Change log v0.9.20 (2026-08-18, issue #1023 — remaining conformance unit IDs):**
- Registers `SPEC-006-R004`..`SPEC-006-R009` in `specs/CONFORMANCE.json` as
  pending anchors for models disclosure, usage, status, kill switches,
  public rate-card/stats, and demo isolation. No wire-contract or
  settlement-matrix change. `requirement_id_migration` remains `pending`.
  Do not promote.

**Change log v0.9.19 (2026-08-18, issue #1042 — buyer receipt metadata retrieval):**
- §2.2 and new §5.5.1 expose authenticated `GET /v1/receipts/{request_id}` on the buyer host. The response is a metadata view (`schema_version: macprovider.buyer-receipt-view.v1`, `surface: metadata`): hashes, terminal/settlement outcome, and pending/quarantined visibility. It is not signed proof and MUST NOT include raw prompts, raw outputs, or the v0.4 wire envelope.
- Owner API-key or operator may retrieve; demo tokens MUST 403; authenticated non-owners MUST 403; unknown ids MUST 404; unauthenticated MUST 401. Retention equals the coordinator `request_log` / settlement-verdict lifetime. GET is idempotent. Rate limits match authenticated `GET /v1/usage` plus `kill_switch.all_public_api`. Responses MUST be `Cache-Control: no-store`. SPEC-022-R006 stays pending until a signed paid-path capture records `buyer_receipt_retrieval_exposed=true`.

**Change log v0.9.18 (2026-08-17, issue #931 — settlement-integrity disclosure framing):**
- Adds a `settlement_integrity` disclosure object to the existing `/v1/models tier1_disclosure.verified_model_settlement` and `/v1/usage settlement_disclosure` surfaces. The object consolidates the near-term buyer-facing framing: settlement-integrity labels are receipt-bound for covered paid entrypoints under SPEC-022 enforce mode, SPEC-036 compute integrity is sampled/overt distribution-drift gate logic, and buyer-visible compute-integrity settlement effect remains unavailable until live policy activation, conformance reconciliation, and production verification explicitly make it available.
- §1.6, §5.3.1, and §13.5 now carry the explicit claim limit: settlement-integrity labels MUST NOT be described as proof of honest computation, hardware integrity, binary integrity, private inference, or malicious-provider resistance.

**Change log v0.9.17 (2026-08-17, issue #614 — preliminary paid-path conformance unit IDs):**
- Registers `SPEC-006-R001`..`SPEC-006-R003` in `specs/CONFORMANCE.json` as
  pending preliminary conformance anchors for the paid buyer-path #614 slice.
  These IDs group existing normative obligation areas without changing them:
  authenticated API-key chat (`R001`), buyer-visible error envelope (`R002`),
  and quota reservation/refund (`R003`). Remaining SPEC-006 clause migration
  is issue #1023. No wire-contract or settlement-matrix change.

**Change log v0.9.16 (2026-08-17, issue #1009 — buyer compute-integrity unavailable status):**
- §5.3 and §5.3.1 now include buyer-visible compute-integrity status fields for `/v1/models`. Because no live per-model telemetry source is wired into the buyer models surface yet, entries MUST expose `compute_integrity.status: "unavailable"` with `live_telemetry_available: false` rather than deriving observing, warn-only, enforcing, quarantined, blocked, stale, or expired states from static spec/package availability.
- The disclosure vocabulary distinguishes unavailable, observing, warn-only, enforcing, quarantined, blocked, and stale/expired labels while preserving the SPEC-036 boundary: sampled/overt distribution-drift readiness telemetry is not proof of honest computation, hardware integrity, runtime binary integrity, private inference, or malicious-provider resistance.

**Change log v0.9.15 (2026-08-17, issue #969 — streaming failover disclosure boundary):**
- §1.6, `/v1/models`, `/v1/usage`, and docs disclosure examples now state the shipped streaming boundary explicitly: failover is transparent only before response bytes are committed; after the first buyer-visible SSE event, a provider disconnect terminates the stream with `provider_disconnected` and the buyer may retry as a new request that is independently billable with its own reservation and settlement.
- The settlement language still preserves the SPEC-022 per-attempt invariant for any future resume/failover protocol that spans multiple provider attempts: buyer debit is limited to delivered, receipt-verified output prefixes and overlapping output must not be double-charged.
- No coordinator or gateway runtime behavior changes.

**Change log v0.9.14 (2026-08-16, issue #1004 — public rate-card and stats overview on `api.malibu.tech`):**
- §2.2 and §4.2 now include unauthenticated `GET /v1/rate-card`, `GET /v1/rate-card.sig`, and `GET /v1/stats/overview` on the buyer host, plus the compatibility alias `GET /v1/network-stats` (same body as overview). These payloads already existed on coordinator/stats vhosts; buyers using `base_url=https://api.malibu.tech/v1` could not read them because the gateway mux never mounted the paths.
- These buyer-host feeds remain public API under §9.2: `kill_switch.all_public_api` MUST 503 them. Only `/v1/status` stays carved out.
- §4.2 MUST NOT list gains `GET /v1/stats/leaderboard` and other SPEC-017 partner/exact-$ projections. Those stay off the buyer host.

**Change log v0.9.13 (2026-07-30, issue #829 — experimental Anthropic Messages facade):**
- Adds an operator-gated `features.anthropic_messages_enabled` flag, default `false`. When disabled, `POST /v1/messages` is not mounted. When enabled, the gateway accepts a narrow Anthropic Messages compatibility subset and translates it through the existing billed `POST /v1/chat/completions` path; it is not a separate proxy, ledger, routing, or settlement implementation.
- Supported Anthropic request features are text `system`, text `messages[]`, assistant `tool_use`, user `tool_result`, `tools[].input_schema`, `max_tokens`, `stream`, `tool_choice`, `stop_sequences`, `temperature`, and `top_p`. Unsupported Anthropic features such as images, documents/files, server tools, beta headers, thinking, and `top_k` fail before provider dispatch.
- The facade best-effort infers `stop_reason: "stop_sequence"` for OpenAI-compatible providers that collapse custom stop matches to `finish_reason: "stop"` only when the returned visible text still has a request `stop_sequences[]` suffix to match and remove. If the provider strips the stop string before returning text and reports only `finish_reason: "stop"`, the matched sequence is not derivable and the facade reports `end_turn` with `stop_sequence: null`.
- Settlement disclosure includes `POST /v1/messages` only when the feature is enabled, because the facade reuses the same reservation, quota, settlement, sticky routing, cancellation, request-id, and id-less replay path as chat completions. This does not certify full Claude Code or Anthropic SDK product compatibility beyond the supported wire subset.

**Change log v0.9.12 (2026-07-15, runbook item 22 — cross-spec 404/known-model reconciliation):**
- § 17.2 clarified: a provider's "seen" model list is the union of its served `model_id` and its declared `supported_models` (SPEC-010 v1.5 R-3.3.4, authoritative; SPEC-002 v1.5.4 R-3.X.6). A declared-but-cold model is therefore *known* → `503 no_provider_available` via § 17.3, not `404 model_not_found`. § 17.3 and § 2.12 name declared models alongside served/seen. Already the shipped coordinator behavior (`ModelKnown()` unions declared `supported_models`; #555); changes no dispatch outcome, only the error code a declared-but-cold request receives. Docs-only. Resolves the SPEC-010 R-3.3.4 carried cross-spec-inconsistency note. **(v0.9.11 is the in-flight item-20 change on PR #594; this v0.9.12 entry sequences after it — merge #594 first.)**

**Change log v0.9.11 (2026-07-14, runbook item 20 — retryability classification + transport symmetry):**
- § 5.2 abuse-limit exception gains `signup_rate_limited` (gateway): a per-IP daily account-creation cap (`oauth.go createSignupAccount`, `SignupAccountsPerIPPerDay` over a 24h window) that ships **no** `Retry-After`/reset header and sits **outside** the `/v1/chat/completions` 30-RPS account clamp — the same shape as `feedback_rate_limited` / `oauth_state_rate_limited` / `demo_session_rate_limited`. Reclassified from `retryable:true` to `false` (moved from `gatewayRetryableByCode` to `gatewayPermanentCodes`); #548 left it `true` only because the round-3 SECURITY-MEDIUM revert didn't name it. **Buyer-visible envelope change:** the `signup_rate_limited` 429 now carries `retryable:false`. The header-agreement note's "converse does not hold" example was repointed from `signup_rate_limited` to the retryable `502` availability codes (`provider_error` / `upstream_provider_error`), which genuinely carry no `Retry-After` because `setGatewayRetryAfter` attaches one only to `503`/`504` and the fixed-window codes; the note now also records that the capacity-pause codes DO ship `Retry-After: 30` (they are not headerless).
- § 5.2 Overrides + "Known carried items" (2): the coordinator's **streaming** SSE terminal-error writer now honors the provider-supplied `inference_response_end.retryable` override the **non-streaming** writer (`writeProviderStructuredOutputError`) already did — via new `writeSSEErrorWithRetryable` at the synthesized-terminal-error site — so a buyer sees the identical `retryable` verdict for the same terminal structured-output outcome on both transports. Carried item (2) marked RESOLVED. Mirrors SPEC-019 §8. No settlement/money-path change.

**Change log v0.9.10 (2026-07-14, runbook item 18 — pre-dispatch route_snapshot_failed settlement):**
- § 17.7 quota-refund matrix gains a `500 route_snapshot_failed` row: a genuine no-provider failure is a **no-charge refund** (was: settled on the prompt estimate — SPEC-022 "Known limitations (A)", now resolved), gated on the coordinator's POSITIVE `X-MacProvider-Settlement-No-Prior-Dispatch` marker plus no finality header plus no gateway-retry prior dispatch. The coordinator stamps that marker centrally (`noPriorDispatchResponseWriter`) on any terminal response written while no provider has been **billably credited** for the request. "Credited" is the LEDGER-EXACT signal, not a request-log ordinal: `providerCredited` is set inside `recordRow` the instant a provider-bound billable row persists (`providerAssignedID != "" AND status != 503`), and `dispatchedThisAttempt` (reset per attempt, set before the provider relay) covers the current terminal attempt whose own billing row is recorded AFTER its write on the WS paths — a dispatched attempt whose terminal status is non-503 WILL be billed, so it is left unmarked; a dispatched attempt that terminates 503 (queue-full / relay-unavailable) is NOT billed and stays marked. This replaces the earlier `attemptN == 0` source, which over-counted (incremented on non-billed 503 rows → over-charge) and under-covered (incremented after the terminal WS write → under-charge). The positive-marker design (not absence-of-negative) makes a gateway-first deploy / coordinator rollback safe — an unmarked response settles on the estimate. Two unmarked/settled cases preserve provider work credited in `observe` mode: (1) coordinator-internal failover (marker withheld once a provider is credited); (2) gateway retry of an unmarked earlier response — a provider-dispatched `provider_*` 502 or a `no_provider` 503 from failover exhaustion after a billed attempt (a genuinely cold retried 502/503 is marked and does not poison the refund). § 17.1 notes the coordinator `500 route_snapshot_failed` is passed through verbatim. **Coordinator + gateway behavior change — deploy coordinator first, roll back in reverse.** SPEC-022 item (A) reconciled to resolved.

**Change log v0.9.9 (2026-07-14, SPEC-018 AC-45 gateway-strip reconciliation):**
- Added `X-MacProvider-Streaming-Mode` to the § 5.4 response-pass-through allowlist (and its outbound-strip-summary duplicate). The coordinator has always set this SPEC-018 AC-45 buyer-visible streaming-mode diagnostic on streaming `200` responses, but the gateway's blanket `X-MacProvider-*` strip removed it before the buyer on `api.malibu.tech`, making AC-45's "header absent" fail condition live in production. The gateway now forwards it, validated against AC-45's closed enum (`incremental` / `buffered_kill_switch` / `buffered_provider_downgrade`) and dropped otherwise (defense-in-depth against header-content injection past the strip). Resolves runbook item 15 / the SPEC-018 v0.2.4 "Known open gap" note. No wire-contract change beyond un-stripping an already-specified header; the header remains observation-only.

**Change log v0.9.8 (2026-07-12, SPEC-024 prefix-cache provider-visibility carve-out):**
- Narrowed § 1.3 Tier-2 survivability invariant (b): the raw buyer tag / `account_id` remain unrecoverable by the provider (one-way HMAC, non-side-channel-derivable), but the *derived opaque* `conv:` value MAY be provided to the provider in the inference request for provider-local prefix caching (SPEC-004 v0.3.2 FR-SR-2 / SPEC-008 v0.4.1 §2.2). No wire-contract change.
- **R2-audit reconciliation (2026-07-12, spec-only).** Swept residual text that still forbade the carve-out: the § 1.3 "provider-side caching remains guarded" clause now permits derived-key-scoped provider-local prefix caching; the `DELETE /v1/sticky` lifecycle bullet distinguishes the coordinator sticky **map** (buyer-purgeable) from the **provider-local** KV cache (independent TTL, not buyer-purgeable); the tag-trim step records the shipped Go `strings.TrimSpace` **Unicode** semantics (vs an ASCII-only reimplementation); invariant (b) and § 5.3.1 now disclose **cross-provider linkability**; § 5.3.1 adds a disclosure-completeness MUST-close item for provider receipt/retention. Bumped the SPEC-004 dependency to v0.3.2.
- **R3-audit reconciliation (2026-07-12, spec-only).** Two residual occurrences fixed: § 5.4.1's tag-trim rule still said "ASCII whitespace" (now Unicode `strings.TrimSpace`, matching § 1.3); and the § 1.3 "buyer-triggered deletion" lifecycle precondition addressed for the not-directly-purgeable provider KV cache.
- **R4-audit correction (2026-07-12, spec-only).** The R3 buyer-deletion reconciliation **overstated** the control (it claimed `DELETE /v1/sticky` "severs routing" / "halts extension" of the provider cache). Corrected to the honest position: because the derived key is deterministic and post-delete normal selection (SPEC-004 FR-SR-3) can re-route to the same provider and re-populate under the same key, buyer deletion is **neither a direct nor a reliable indirect** provider-cache purge — the provider entry's only dependable bound is its own TTL/LRU. Recorded as a genuine § 1.3 lifecycle-guard residual gap under option (a) (SPEC-024 v0.2 §13 / FR-CI10a), not papered over.
- **R5-audit correction (2026-07-12, spec-only).** The R4 honesty fix exposed that the § 1.3 terminal "any cache not meeting ALL conditions MUST NOT ship" rule would then forbid the very design option (a) ratifies. Carved that rule for the option-(a) provider-local cache.
- **R6-audit correction (2026-07-12, spec-only).** The R5 carve-out named only **one** partially-met condition (deletion); the audit noted **disclosure** is a **second** partial residual — the base sticky-affinity disclosure ships and stays hard-required, but the option-(a)-specific extensions (provider receipt/retention/non-purgeability + cross-provider linkability) are not yet disclosed (§ 5.3.1 MUST-close). The carve-out now names **both** residuals as knowingly-accepted/tracked, keeps the base disclosure + all crypto/scoping conditions hard-required, and drops a drifted hard line-number citation.

**Change log v0.9.7 (2026-07-06, issue #375 — gateway per-account admission guard):**
- Gateway enforces a per-account request-start token bucket before
  forwarding `/v1/chat/completions` to the coordinator. Default steady
  rate is `quotas.account_request_rate_per_second: 30` per gateway
  instance; default
  authenticated account concurrency is now `quotas.account_concurrency:
  4`. Both remain operator-configurable in `gateway.yaml`.
- The request-start token bucket is a non-authoritative abuse-shedding
  guard. Persistent daily token quota and in-flight concurrency
  reservations remain storage-backed and authoritative for money-path
  accounting. Process restart may reset the request-start bucket; it
  MUST NOT mint quota, bypass auth, or affect settlement.
- Fast request-start rejection returns `429` with `Retry-After` and
  OpenAI-compatible `X-RateLimit-*-Requests` headers; the gateway emits a
  structured log line with `request_id`, `account_id`, `limit_rps`, and
  `retry_after_s` for operator triage.

**Change log v0.9.6 (2026-07-06, issue #374 — bounded coordinator slot queue):**
- Non-pinned no-slot routing may use SPEC-002 v1.5.3's bounded
  coordinator-side pre-dispatch slot queue before returning 503. The
  queue is not unbounded gateway queueing; it is capped per
  `provider_id`, FIFO, and deadline-bound.
- Pinned provider/session requests retain immediate 503 behavior when
  the pinned target has no free slot.
- `queue_wait_ms` is a latency diagnostic and refund/billing-neutral:
  queue dwell does not create token usage, buyer debit, or provider
  payout by itself; expired queued 503s remain failed/refunded requests.

**Change log v0.9.5 (2026-07-02, issue #295):**
- § 17.7.1 clause 1 tightened: the standalone envelope now literally forbids the `choices` and `usage` KEYS (regardless of value shape), plus duplicate top-level keys and duplicate immediate `error.*` fields (including `error.code`, `error.type`), plus trailing garbage. Duplicate keys DEEPER inside `error.*` sub-objects (e.g. `error.details.foo.k` twice) are outside the corroboration trust gate and NOT required to reject — no smuggling risk. Earlier "no usage field with non-zero token counts" wording drifted from the gateway's producer-side enforcement and from the #232 harness-side corroboration, opening JSON smuggling shapes (`usage:null`, `usage:{}`, duplicate `choices`/`usage`/`error.code`, non-enumerated usage subfields like `total_tokens`, invalid trailing bytes). Aligned to what the token-level parser and buyer's OpenAI SDK actually see.
- Dropped hard-coded line-number citation on `writeProviderDisconnectedSSE` reference (function-name reference only, matching clause 4 pattern; line numbers drift as code around them changes).

**Change log v0.9.4 (2026-07-01, SPEC-015 v0.4):**
- § 1.6 and § 5.3.1 now disclose the SPEC-015 v0.4 / SPEC-022 model-verification limit: v0.4 settlement receipts verify the provider-reported request-start model hash against the route-time catalog snapshot, but do not detect a provider falsifying its own loaded-model hash measurement.
- The `/v1/models tier1_disclosure` example adds `model_verification_limit` so buyer/product surfaces can show the caveat alongside model identity and Tier 2 disclosure text.

**Change log v0.9.3 (2026-06-30, issue #278):**
- § 7.2 streaming settlement now also clamps the *upward*-correction direction (provider's reported completion_tokens is *under* the gateway's byte-based observation) using the SAME pure-absolute window `2 < overshoot ≤ 20`. In-window upward gaps settle at the provider-reported count with `token_source = "provider_reported"` (the provider's tokenizer is authoritative on its own output when the disagreement is small). Below 2 tokens: still trust the byte estimate (existing behavior, byte-based observation drives settlement). Above 20 tokens: still trust the byte estimate (stream-truncation / zero-report-fraud guard). Clamp window constants `clampFloorTokens=2`, `clampCeilingTokens=20` are shared between both directions — no direction-specific tuning.
- § 17.7 settlement matrix row 200 and § AC-37 acceptance criteria updated to describe the symmetric clamp shape in both directions.
- Live surfacing: scenario 07 of the 2026-06-30 v0.4 baseline rerun caught +6 / +7 / +9 / +9 over-bills across 4 of 40 successful streaming pairs on `augustass-macbook-air × Qwen3-32B-4bit` after PR #262 closed the downward channel. Gateway's `ceil(content_bytes / 4)` estimator runs ~7-15% high on English Qwen3-32B output; provider's tokenizer is authoritative. Surfaced as `token_source = "gateway_estimated"` rows that override the (correct) provider report. Fix mirrors PR #262 on the opposite branch of `settleReported`.

**Change log v0.9.2 (2026-06-29, issue #255):**
- § 7.2 streaming settlement now clamps provider-reported completion_tokens down to the gateway's byte-based observed value when the over-report falls inside the pure-absolute window `2 < overshoot ≤ 20` ("Streaming over-report clamp" subsection). Below 2 tokens: trusted as benign tokenizer noise. Above 20 tokens: trusted as density mismatch (byte-based observation is unreliable on dense content; clamping would risk under-billing). Clamped rows record `token_source = "gateway_estimated"` and preserve provider-reported `prompt_tokens`; gateway emits a structured log line carrying `request_id`, `account_id`, `reported`, `observed`, `overshoot`, `window_floor`, `window_ceiling`, `outcome` for audit triage.
- § 17.7 settlement matrix row 200 and § AC-37 acceptance criteria updated to reference the new clamp policy.
- Live surfacing: scenario 07 of the 2026-06-29 v0.3 baseline rerun caught +4 / +5 / +7 over-bills on `air5 × Qwen2.5-Coder-7B-Instruct-4bit`. Provider-side tokenizer counted EOS / chat-template stop tokens that never streamed as delta content.

**Change log v0.9.1 (2026-06-29, issue #211):**
- Gateway MUST forward `X-MacProvider-Account: <subject.AccountID>` on
  every forwarded buyer request — both the sticky and non-sticky
  routing paths. The pre-v0.9.1 gateway emitted this header only
  inside the sticky-routing conditional, leaving the non-sticky hot
  path account-blind; the coordinator could not attribute the
  resulting `request_log` row to the gateway account, breaking the
  composite `(account_id, external_request_id)` reconciliation key
  introduced in SPEC-002 v1.5.0. Bearer subjects forward
  `subject.AccountID = authn.Bearer.AccountID`; demo subjects
  forward `subject.AccountID = "demo:" + authn.DemoPayload.IP`.
- Gateway MUST pair `X-MacProvider-Account` with the upstream
  `Authorization: Bearer <UpstreamCoordinatorBearer>` header on
  every forward. The coordinator treats `X-MacProvider-Account` as
  an internal-routing header (see
  `phase4-coordinator/internal/buyer/server.go`
  `hasInternalRoutingHeader` / `internalBearerAuthorized` /
  `selectProviderExcluding`) and rejects buyer-port requests
  carrying it without the gateway-service-token bearer with
  `400 invalid_request`. Pre-v0.9.1 only the sticky path set the
  bearer (because only the sticky path set the account header);
  v0.9.1 hoists both together. Sticky-specific state — the
  `X-MacProvider-Internal-Conv` conversation key — remains gated
  by the sticky conditional and is still suppressed for demo
  traffic. (Caught by the issue-#211 R1 security audit; without
  this pairing every non-sticky chat would 400 against any
  v0.9.x+-aware coordinator.)
- Dependency bump SPEC-002 v1.3.4 → v1.5.0 to record the
  coordinator-side composite-key contract.

**Change log v0.9:**
- SPEC-015 v0.1.3 absorption: adds `X-MacProvider-Receipt` to the
  documented response-pass-through allowlist so the gateway forwards
  provider-issued non-streaming inference receipt headers unchanged.
  The inbound buyer request header strip rules are unchanged, and no
  second receipt-related `X-MacProvider-*` response header is added.

**Change log v0.8.3:**
- Enumerates the § 17.7 context-cancel refund invariant already enforced by gateway code: cancelled or timed-out buyer connections at quota or concurrency reservation gates MUST refund reservations before return and MUST NOT write a 500 to the dead connection.

**Change log v0.8.2:**
- Adds the SPEC-005 v0.3 X-1 quota-settlement row for SPEC-001 null-usage errors (`error_model_not_loaded`, `error_context_exceeded`, `error_queue_full`, `error_internal`): buyer quota debit is none, matching SPEC-005 zero provider credit and preserving H-005 zero-delta. Adds AC-NULL-USAGE-REFUND.

**Change log v0.8.1:**
- Audit-driven patch closing findings from the independent v0.8 audit. (A1, MAJOR) Restored the v0.7 "**before authentication**" header-strip rule that v0.8 had inadvertently weakened to "before coordinator forwarding"; added a normative WARN audit event on observed buyer-supplied `X-MacProvider-Internal-Conv`. (M1) Replaced the "ignore or reject" ambiguity with a normative **silent ignore** when `sticky_enabled: false`, so portable buyer SDKs that always include the header don't break against operators on the default-off posture. (M2) Constrained the HMAC secret-rotation overlap window to `DELETE /v1/sticky` lookups only; routing-time sticky-key derivation MUST use only the current secret (closes a silent TTL-extension path during rotation). (A2) Operationalized the F-1.5 Tier-2 survivability clause with four concrete invariants a future SPEC-008 audit MUST verify. No new wire-contract changes; no SPEC-001 movement.

**Change log v0.8:**
- Enables SPEC-004 v0.2 Pillar A by satisfying the § 1.3 sticky-caching guard for coordinator-internal sticky affinity: single-account ownership, explicit lifecycle, HMAC-SHA256 account-scoped key derivation, conditional buyer disclosure, and Tier-2 survivability are now normative requirements.
- Chooses `X-MacProvider-Conversation` as the buyer-supplied opaque conversation tag, derives `routing_internal.conversation_key` in the reserved `conv:` namespace, and transports it only on the gateway-to-coordinator hop as `X-MacProvider-Internal-Conv` with external nginx/header-stripping requirements.
- Refreshes the Tier 1 disclosure surfaces in § 1.6 and § 5.3.1 so sticky affinity disclosure is conditional on `routing.sticky_enabled: true`, while the default `sticky_enabled: false` posture preserves v0.7 buyer-visible behavior.
- Adds PG-9 to the production launch gate checklist for sticky disclosure parity across signup, docs, `/v1/models`, and SDK README surfaces before production operators enable sticky affinity.
- Adds the SPEC-004 v0.2 sibling relationship note: SPEC-004 owns routing-side sticky behavior, while SPEC-006 v0.8 owns gateway derivation, transport, disclosure, and satisfaction of the v0.7 preconditions.

**Change log v0.7:**
- Adds sleep-tolerant `/v1/status` semantics for Phase 7 P1: coordinator reachable with zero ready providers is `status: "idle"`, not `down`; `down` is reserved for coordinator/control-plane unreachability. Per-model status rows now include `ready_provider_count`, `available`, and `availability` so front doors can distinguish "available", "no awake provider", and "no free slots" without deriving competing rules. Front-door copy MUST render `idle` as a friendly no-awake-provider state, not as an outage.

**Change log v0.6:**
- Closes H-001 (privacy claims exceed enforcement), H-004 (model integrity is provider-reported), and H-006 (sticky caching forward-looking guard) from the 2026-05-29 independent security audit. Six additions: § 1.6 plaintext-to-provider disclosure (4 normative properties); § 5.3.1 `/v1/models` extension with `tier1_disclosure` block; § 5.3 model identity provider-reported note; § 1.3 sticky-caching guard; § 19 expectation-drift audit category; § 22 production launch gate checklist (8 items adapted from audit recommendations). Sibling patches (SPEC-001 v1.2.4 + SPEC-002 v1.1.5) close H-002 and H-003. H-005 (billing settlement) is largely already covered by D-CROSS-1 (refund matrix) + SPEC-001 v1.2.3 cancel-usage normative; verification deferred to BUILD_PHASE5 Phase C end-to-end test. No code changes; v0.6 implementation contract for BUILD_PHASE5 expanded by these additions.

**Change log v0.5:**
- Closes F-606-V3-1 and F-606-V3-2 from `specs/FIX_SPEC_006_V0_5_PROMPT.md`, the SPEC-006 follow-up filed by `specs/FIX_SPEC_001_V1_2_3_PROMPT.md`: streaming cancellation settlement now prefers SPEC-001 v1.2.3 provider-reported cancel `usage` from phase3-binary v1.2.4 (commit c94da11, tag v1.2.4) and falls back to byte estimation for pre-v1.2.4 providers; AC-37 now covers both actuals and fallback branches.

**Change log v0.4:**
- Closes SPEC-006-only regression findings F-606-V2-1 and F-606-V2-2 from `specs/SPEC-CROSS-006-v2-audit.md`: per-model degraded now cites SPEC-002 v1.1.4 § 4, FR-B1 without restating the rule, and AC-26, AC-29, AC-30, and AC-34 now spell out both branches with status, body shape, and verification commands.

**Change log v0.3:**
- Closes SPEC-006 cross-spec findings F-606-1 through F-606-8 from `specs/SPEC-CROSS-006-audit.md`: outbound coordinator header scrubbing, streaming disconnect estimation, per-model degraded cross-reference, `/poolz` gateway config, 502 error normalization, SPEC-003 audit-category inheritance, cross-spec governance wording, and status cache staleness.
- Encodes D-CROSS-1, D-CROSS-2, D-CROSS-3, D-CROSS-4, D-CROSS-5, and D-CROSS-6 for the coordinated release set, and folds in the narrow `specs/SPEC-006-v0-2-audit.md` AC fixes: AC-26 uses `GET`, AC-27 proves the 60-second bound, and AC-26 through AC-37 state status codes, response bodies, and verification commands.

**Change log v0.2:**
- Closes the cross-model audit in `specs/SPEC-006-audit.md`: 1 CRITICAL, 21 MAJOR, 9 MINOR findings, and 2 operator questions.
- Locks D1 v1 single-instance SQLite deployment, D2 HMAC-SHA256 demo tokens, and D3 streaming/error quota reservation and settlement policy.
- Adds precision for OAuth callback allowlisting and scopes, OpenAI request fields, API key entropy, revocation latency, feedback scope and summaries, capacity signal measurement, quota reservations, kill-switch persistence, provider-pinning header stripping, and failure-mode accounting.
- Adds AC-26 through AC-37 for the new security, lifecycle, feedback, capacity, provider-transparency, demo-token, and quota-settlement requirements.

**Change log v0.1:**
- Initial draft following design exploration in specs/design/spec-006/SPEC-006-design.md.
- Locked design choices captured from operator pre-commitments (see Section 2).
- Defines the separate Go gateway service at phase5-gateway/ and the buyer-facing HTTP surface at https://api.malibu.tech.
- Defines authentication, key issuance, quota enforcement, usage accounting, feedback capture, status transparency, kill switches, capacity-burst protection, storage contracts, front-door contracts, instrumentation, failure modes, audit categories, and acceptance criteria.
- Defers implementation to a later BUILD_PHASE5 or BUILD_PHASE6 prompt.

---

## Preliminary conformance unit IDs

SPEC-006 v0.9.59 registers `SPEC-006-R001`..`SPEC-006-R022` in
`specs/CONFORMANCE.json`. R001–R003 remain the paid-path chat, error, and
quota units. R004–R009 group additional existing obligation areas without
changing them:

- `SPEC-006-R001` — authenticated API-key paid chat entrypoint
  (`POST /v1/chat/completions`, §5, §6).
- `SPEC-006-R002` — buyer-visible error envelope and retryability
  (`error.code` / `error.retryable`, §5.2, §17).
- `SPEC-006-R003` — quota reservation, settlement, and refund on the chat
  path (§7, §17.7).
- `SPEC-006-R004` — `GET /v1/models` and tier-1 disclosure (§5.3). Buyer copy names no internal host and no spec document ID (v0.9.33).
- `SPEC-006-R005` — authenticated `GET /v1/usage` (§5.5), including `settlement_disclosure` with the same buyer-copy limit (v0.9.33).
- `SPEC-006-R006` — public `GET /v1/status` (§5.6).
- `SPEC-006-R007` — gateway kill switches (§2.7).
- `SPEC-006-R008` — unauthenticated public rate-card and stats overview
  (§2.2, §4.2); public rate-card cache bound of at most 300 s at the gateway
  plus the forwarded `max-age=300` (§2.2, v0.9.36; SPEC-005-R013 I3).
- `SPEC-006-R009` — demo-token traffic isolation from paid quota (§3.6).
- `SPEC-006-R010` — OpenRouter schema-2.4 models document (fixed and served
  rows, SPEC-018 tool and SPEC-019 structured-output descriptors), wholesale
  partner chat flags, dual SKU alias ids (§2.2, §5.3.2, §7.8, §17.9).
- `SPEC-006-R011` — OpenAI-compat tool_call_id rewrite before coordinator
  validation (§5, v0.9.27).
- `SPEC-006-R012` — Auto-derive prefix-cache conversation key for authenticated
  non-demo chat completions when no sticky buyer tag produced a key; forwarded
  as `X-MacProvider-Internal-Conv-Cache` so SPEC-024 ConversationCache can populate
  across tool turns without sticky routing (§5.4.1, v0.9.28).
- `SPEC-006-R013` — Buyer chat-completions usage includes OpenAI
  `prompt_tokens_details.cached_tokens` for observed prefix reuse (§5.4, v0.9.30;
  SPEC-024 §8).
- `SPEC-006-R014` — Auto-prefix tags hash the stable system+tools scaffold when
  present so unique user questions share a ConversationCache key (§5.4.1, v0.9.31);
  a buyer `prompt_cache_key` partitions the tag per session (v0.9.71); on
  `/v1/messages`, `metadata.user_id` does the same (v0.9.81); keys are scoped
  per credential and a Chat/Responses `user` partitions the tag (v0.9.97).
- `SPEC-006-R015` — Coordinator slot reservation is released on provider accept;
  occupancy after accept is the consumed pool snapshot plus heartbeat; bounded
  slot-queue deadline is at most 10 seconds (§7.8, v0.9.32).
- `SPEC-006-R016` — Buyer engine selection: `X-MacProvider-Engine-Select`
  closed vocabulary, `invalid_engine_selection` / `engine_unavailable`,
  internal `X-MacProvider-Internal-Engine` transport, and the
  `X-MacProvider-Engine` served-class disclosure (§5.4.2, §8.3, v0.9.34;
  SPEC-042-R014).
- `SPEC-006-R017` — Buyer usage exposes an authenticated auto-prefix cache hit
  in both the OpenAI nested field and the billing-aligned flat field (§5.4,
  v0.9.39; SPEC-024-R003).
- `SPEC-006-R018` — Pool-attested model buyer surface: pool-scoped
  `/v1/models` view, creator-signed price disclosure, and response disclosure
  headers for SPEC-042-R015 entries (§5.4.3, v0.9.43; SPEC-005-R015,
  SPEC-043-R014).
- `SPEC-006-R019` — Buyer privacy mode: `X-MacProvider-Privacy-Mode` closed
  vocabulary mapped onto existing relay-blind and Trusted Pool paths, fail-closed
  codes, and the effective-mode disclosure headers (§5.4.4, v0.9.51).
- `SPEC-006-R020` — Route trace forwarding: the gateway forwards only an exact
  SPEC-002-R007 `X-MacProvider-Route-Trace` value (§5.4.4, v0.9.51).
- `SPEC-006-R021` — Selection-preserving tool dispatch and model/runtime
  capability projection (§5.4, §5.3.2, §5.6; SPEC-018-R006).

- `SPEC-006-R022` — Native inline-image Chat Completions, exact qualified
  capacity, immutable media binding and accounting (§5.4.5).

- `SPEC-006-R029` — Hosted swarm token and dollar caps, and per-seat latency in
  the swarm usage read (v0.9.93).
- `SPEC-006-R030` — Router Backend Phase A: router-only chat completions,
  isolated routed billing, and privacy-preserving passthrough (v0.9.100,
  `Related: #2688`).

`requirement_id_migration` is `complete`. R004–R022 are not promoted from
this close. Signed journey-result evidence is still required before any of
those rows can become conformant.

## 1. Scope

### 1.1 Mission

SPEC-006 defines Mac Provider's first public buyer-facing surface.

The buyer-facing surface is a free, capped, OpenAI-compatible API for a live volunteer Mac pool.

The public API is served by a separate Go gateway service in `phase5-gateway/`.

The canonical buyer URL is:

```text
https://api.malibu.tech
```

The gateway fronts the Phase 4 coordinator and exposes only buyer-safe endpoints.

The coordinator remains a router.

The coordinator remains responsible for provider WebSocket admission, provider pool state, routing, preflight, request forwarding, SSE relay, and request logging.

The gateway is responsible for buyer identity, buyer API keys, quota, public status shaping, user feedback, kill switches, capacity-burst controls, and public error normalization.

### 1.2 In scope

SPEC-006 covers:

- A separate Go gateway service under `phase5-gateway/`.
- Public endpoint routing at `api.malibu.tech`.
- Public `/v1/models`.
- Public `/v1/chat/completions`.
- Experimental operator-gated public `/v1/messages` facade.
- Public `/v1/usage`.
- Public `/v1/status`.
- Public authenticated `/v1/feedback`.
- GitHub OAuth account creation.
- Optional email magic-link account creation if a practical free tier is available.
- API key issuance, hashing, revocation, and regeneration.
- Default account daily token quota.
- Unauthenticated demo quota.
- Per-account concurrency cap.
- Per-IP signup issuance limit.
- Per-request `max_tokens` cap.
- Public provider transparency rules.
- Status endpoint aggregation rules.
- Gateway kill switches.
- Capacity-burst tier escalation.
- User feedback rating capture and aggregation.
- Front-door contract for the existing Vercel demo.
- Single-page documentation contract.
- Storage interface and SQLite v1 schema requirements.
- Configuration shape in `gateway.yaml`.
- Instrumentation and metrics.
- Failure-mode mapping and OpenAI-shaped error envelopes.
- Acceptance criteria and deterministic verification steps.
- Audit categories for future review.

### 1.3 Out of scope for v1

SPEC-006 v1 explicitly does not specify:

- Stripe.
- Public-buyer metered payment, paid plans, or card checkout.
- Public-buyer invoicing (wholesale partner USD statements are SPEC-005 D1a, operator-issued, not a SPEC-006 Stripe rail).
- Refunds.
- Provider payout.
- Revenue share.
- Provider tipping.
- Donations.
- Donation button.
- "Support us" link.
- Payment-adjacent UI.
- Captcha-first signup.
- Full chart-based dashboard.
- Email reports.
- Weekly digests.
- Vision endpoints.
- Embeddings endpoints.
- Reranking endpoints.
- Batch jobs.
- Dedicated capacity reservation.
- Tool execution.
- Strict schema-enforced structured outputs.
- Prompt moderation.
- Content classification systems.
- Complex abuse-scoring ML.
- Long buyer-side queueing.
- Mintlify-style docs platform.
- ReadMe-style docs platform.
- GitBook-style docs platform.
- Multi-region coordinator deployment.
- Cloudflare Workers deployment.
- Vercel Functions deployment.
- Lambda@Edge deployment.
- Multi-surface brand architecture.
- Separate docs subdomain.
- Separate status subdomain.
- Bring-your-own-key support.
- Custom model upload.
- Enterprise tier.
- SOC 2.
- HIPAA.
- Compliance certifications.

These items belong to v0.2, SPEC-005, SPEC-007, or later specs.

**v0.9.60 fleet persistence amendment (SPEC-037-R014).** The historical
non-buyer-purgeable limitation below applies to legacy hot-cache providers.
A provider advertising `fleet_cache_protocol: 1` may receive durable reuse
eligibility only through authenticated coordinator grants. `DELETE /v1/sticky`
must durably revoke every registered account scope, including cache-only scopes,
and report pending until the serving providers acknowledge local hot/disk purge.
Disconnected providers reconcile before further eligible grants. Fresh inference
may continue while cache eligibility is denied. The published disclosure in §1.6
must distinguish this protocol from legacy independent-TTL hot caches. Privacy
requests receive neither grants nor reusable cache state. SPEC-037 §10 owns
revocation, retention and format details; no billing computation changes.

**Provider-side caching remains guarded.** Prompt-result cache, arbitrary provider-side request state retention, or any cache not explicitly covered by this section remains OUT OF SCOPE. SPEC-006 permits SPEC-004 coordinator-internal sticky affinity, using a gateway-derived `routing_internal.conversation_key` in the reserved `conv:` namespace. **(Narrowed, v0.9.8 — SPEC-024 prefix-cache carve-out:)** provider-*local* prefix caching **keyed on that derived `conv:` value** is now additionally permitted (SPEC-024 v0.2 §11–§12; SPEC-004 v0.3.2 FR-SR-2 / SPEC-008 v0.4.1 §2.2). The guard below still applies to it: the derived key remains account-scoped and unforgeable, the provider never learns the raw tag/`account_id`, and the provider cache carries no account dimension of its own (SPEC-024 v0.2 §11). Sticky affinity is disabled by default (`routing.sticky_enabled: false`) and MUST NOT change buyer-visible behavior unless an operator explicitly enables it.

The § 1.3 guard is satisfied for SPEC-004 v0.2 Pillar A only if all of the following remain true:

- The cache is buyer-owned, single-tenant, non-transferable across buyers. **(v0.9.8 precision:)** "buyer-owned" here is the **account-scoping** sense — a cache entry holds exactly one account's data and is non-transferable across buyers — **not** literal buyer custody or deletion-control: the option-(a) provider-local KV is provider-retained and not buyer-purgeable (see the deletion bullet below).
  - v0.8 satisfaction: `routing_internal.conversation_key` MUST be scoped to exactly one authenticated `account_id`. The gateway MUST refuse to derive or forward a conversation key when the request cannot be attributed to one account or when any input attempts to bind the key to more than one account. Cross-account spoofing MUST be structurally impossible at the gateway by deriving the `conv:` value from the authenticated `account_id`, not from buyer-trusted account claims.
- The cache has explicit lifecycle: creation, eviction, and buyer-triggered deletion. **(v0.9.8 — provider-local prefix cache; honest limitation:)** this precondition is fully satisfied only for the **coordinator sticky map** (`DELETE /v1/sticky` purges it directly). It is **NOT** fully satisfied for the **provider-local KV cache**, and v0.2 does not pretend otherwise: because the derived `conv:` key is **deterministic** (same account + tag ⇒ same key, next bullet) and post-deletion **normal** selection (SPEC-004 FR-SR-3) MAY still route to the same provider, that provider can reuse and **re-populate** its entry under the same key after a delete. So buyer deletion is **neither a direct nor a reliable indirect** purge of provider-local state — the provider entry's **only** dependable bound is the provider's own TTL/LRU (SPEC-024 v0.2 §11 FR-CI4). This is a genuine **residual gap in the § 1.3 lifecycle guard under option (a)**, recorded (not papered over) as the SPEC-024 v0.2 §13 / FR-CI10a disclosure-completeness item; closing it would require a provider-side conv-key purge primitive (not shipped).
  - v0.8 satisfaction: the gateway MUST create a conversation key on an authenticated buyer request that includes a valid `X-MacProvider-Conversation` tag when `routing.sticky_enabled: true`, and MUST NOT create a **sticky-affinity key** otherwise. **(v0.9.28 narrowing:)** That MUST NOT applies specifically to sticky-affinity keys. Prefix-cache auto keys (reserved `auto.prefix.*` namespace, SPEC-006-R012) MAY be created for authenticated non-demo chat completions without the buyer header and without `routing.sticky_enabled`; they do not pin a provider and do not enable SPEC-004 sticky affinity. Coordinator eviction is governed by SPEC-004 v0.2 `routing.sticky_ttl_s`, `routing.sticky_max_entries`, TTL expiry, and LRU behavior; the gateway MUST cite that coordinator TTL as the authoritative sticky retention window in buyer-facing disclosure. Buyers MUST be able to trigger account-scoped deletion with `DELETE /v1/sticky`, which is authenticated, idempotent, purges all sticky entries for the caller's account, and returns `{ "purged": true, "entries": N }`. **(v0.9.8 clarification:)** `DELETE /v1/sticky` purges the **coordinator sticky map** only. The **provider-local** prefix-cache entry keyed on the same `conv:` value is a separate store bounded by the provider's own TTL and LRU (SPEC-024 v0.2 §11 FR-CI4, shipped default 43,200 s); it is **not** buyer-purgeable and is not governed by the coordinator TTL — its reuse-eligibility ends when the provider TTL/eviction lapses, independent of the sticky-map deletion. This lifecycle split is a SPEC-024 v0.2 §13 disclosure-completeness item.
- Tenant isolation is cryptographically enforced; cache keys include account ID plus per-request entropy.
  - v0.8 satisfaction: the gateway MUST derive the opaque suffix with HMAC-SHA256 over the authenticated `account_id`, the sending credential (v0.9.97) and the buyer-supplied conversation tag; the tag is the buyer-provided per-request entropy for this guard. Two gateway instances MUST derive byte-identical keys for identical inputs and different keys across accounts and across credentials of one account. The normative algorithm is:
    1. Authenticate the request and obtain canonical `account_id`.
    2. Read the buyer tag from `X-MacProvider-Conversation`.
    3. Reject tags shorter than 1 byte, longer than 128 bytes after trimming leading/trailing whitespace, or containing characters outside `[A-Za-z0-9._:-]`. **(v0.9.8 byte-fidelity note:)** the shipped gateway trims with Go `strings.TrimSpace`, which strips **Unicode** whitespace (e.g. NBSP `U+00A0`), not only ASCII; a reimplementation that trims only ASCII whitespace can diverge on tags wrapped in Unicode whitespace (accepted+normalized by the shipped gateway, rejected by an ASCII-only trimmer). This affects only within-account tag canonicalization; cross-account isolation is unaffected because `account_id` is inside the HMAC regardless.
    4. Construct `domain = "spec006-v0.8-sticky-conversation-v2"` and `cache_scope`, the credential that sent the request: `"key:" || key_id` for an API key, `"wallet_session:" || session_id` for a wallet session. **(v0.9.97:)** two credentials of one account derive different keys, so they never share a provider prompt cache.
    5. Construct `message = lp(domain) || lp(account_id) || lp(cache_scope) || lp(buyer_tag)`, where `lp(x)` is the 8-byte big-endian byte length of `x` followed by the bytes of `x`.
    6. Compute `digest = HMAC-SHA256(MACPROVIDER_KEY_HASH_SECRET, message)`.
    7. Encode the digest with unpadded base64url and emit `routing_internal.conversation_key = "conv:" || encoded_digest`.
    `MACPROVIDER_KEY_HASH_SECRET` rotation MUST follow the existing gateway key-hash secret rotation cadence. During rotation, implementations MAY accept the previous secret for `DELETE /v1/sticky` lookups only (so a buyer can purge keys derived under the prior secret), provided single-account scope is preserved; **routing-time sticky-key derivation MUST use only the current secret** so the rotation overlap window cannot silently extend the effective sticky TTL. The raw buyer tag and raw account ID MUST NOT appear in coordinator logs as the opaque suffix. Because `account_id` and `cache_scope` are inside the HMAC message and the secret is gateway-held, a tag collision between two accounts, or between two credentials of one account, cannot create the same `conv:` value by construction.
- Buyer-facing disclosure explicitly states cache existence and retention semantics.
  - v0.8 satisfaction: when and only when `routing.sticky_enabled: true`, the § 1.6 production disclosure, `/v1/models tier1_disclosure.sticky_affinity`, single-page docs, signup flow, and operator-distributed SDK READMEs MUST disclose sticky affinity, the `sticky_ttl_s` retention window, and the privacy tradeoff that related requests are preferentially routed to one provider during that window.
- The cache survives the Tier 1 to Tier 2 transition with privacy guarantees that match Tier 2 trust controls.
  - v0.8 satisfaction: sticky semantics MUST NOT depend on plaintext-only provider assumptions. A future SPEC-008 Tier-2 attestation/encryption regime MUST preserve account scoping, TTL expiry, buyer-triggered deletion, and the `conv:` namespace without exposing raw buyer tags or account IDs to providers. Concrete invariants a Tier-2 audit MUST verify survive: (a) `account_id` remains inside the HMAC message and cross-account `conv:` collision remains structurally impossible; (b) **(narrowed, v0.9.8 — SPEC-024 prefix-cache carve-out)** the raw buyer tag and `account_id` remain **unrecoverable** by the provider — the `conv:` value is a one-way account-scoped HMAC and is NOT reconstructable by the provider from side-channel traffic — **but** the *derived opaque `conv:` value* MAY be explicitly provided to the provider in the inference request for provider-local prefix caching (SPEC-024 v0.2 §11–§12; SPEC-004 FR-SR-2 / SPEC-008 §2.2 carve-out); the provider thereby learns a stable per-conversation identifier (the correlation sticky affinity already grants, and — because the key is forwarded on cache misses and re-routes — potentially across more than one provider over the conversation's life) but never the raw values; (c) `DELETE /v1/sticky` remains account-scoped and authenticated (coordinator sticky map only — the provider-local prefix cache has an independent, non-buyer-purgeable TTL, see the lifecycle bullet above and SPEC-024 v0.2 §13); (d) TTL expiry remains coordinator-enforced (not provider-self-reported). Tier-2 work MAY change provider-leg confidentiality, but it MUST NOT weaken (a), (c), or (d), nor the raw-value-unrecoverability half of (b).

Any partial implementation of caching that does not meet ALL of the above MUST NOT ship. This is a forward-looking guard against the H-006 audit finding. **(v0.9.8 — option (a) carve-out, resolving the guard-vs-ratification tension:)** this MUST-NOT-ship rule governs the v0.8 **coordinator-internal sticky affinity** in full — all conditions above remain hard requirements for it. For the **option-(a) provider-local prefix cache**, the account-scoping, key-unforgeability, no-independent-account-dimension, and Tier-1→Tier-2 survivability conditions all hold and remain hard-required. **Two conditions are only partially met, and both are knowingly-accepted, operator-ratified (option (a), 2026-07-12), and explicitly tracked — not treated as unmet guards that block shipping:**
1. **Buyer-triggered deletion** — fully enforced for the coordinator sticky **map** (`DELETE /v1/sticky`); the provider-KV layer has **no** direct buyer purge (deterministic key + post-delete same-provider re-population), bounded only by provider TTL/LRU (see the lifecycle bullet above).
2. **Buyer-facing disclosure** — the **base** disclosure (sticky affinity exists, the `sticky_ttl_s` retention window, and the preferential-routing/correlation tradeoff) **is** shipped and remains **hard-required**. The **option-(a)-specific extensions** — provider *receipt* and *independent, non-purgeable retention* of the derived identifier, and *cross-provider linkability* — are **not yet** in the shipped buyer disclosure and are tracked as a **MUST-close** completeness item (§ 5.3.1; SPEC-024 v0.2 §13 / FR-CI10a).

Both residuals are recorded (not papered over) as SPEC-024 v0.2 §13 / FR-CI10a disclosure-completeness items; closing them needs a provider-side conv-key purge primitive and the extended disclosure copy (neither shipped). The MUST-NOT-ship rule continues to bar in full any provider-side cache that fails account-scoping, key unforgeability, the no-independent-account-dimension property, or the **base** disclosure obligation.

### 1.4 Relationship to SPEC-001

SPEC-001 defines the provider-side Phase 3 binary and the local OpenAI-compatible inference shape.

SPEC-006 MUST preserve SPEC-001 v1.2.2 behavior for:

- `/v1/models` model identifiers.
- Tolerance for `/` and `\/` in model IDs.
- `/v1/chat/completions` request body semantics.
- ASCII case-insensitive model identifier matching.
- Streaming SSE behavior.
- Syntactic acceptance of normal OpenAI chat fields forwarded to providers.

SPEC-006 MUST NOT modify SPEC-001.

SPEC-006 MAY add stricter public gateway limits before forwarding, including `max_tokens` caps, quota checks, auth checks, and kill switches.

### 1.5 Relationship to SPEC-002

SPEC-002 defines the Phase 4 coordinator.

SPEC-006 layers on top of SPEC-002. The base relationship was established in SPEC-002 v1.1.5; the current SPEC-006 v0.9.12 depends on SPEC-002 v1.5.4 (bounded slot queue plus the account-scoped reconciliation key lineage — see header `Depends on` line and §6 forward-header rule).

SPEC-006 MUST preserve SPEC-002's router-only charter.

SPEC-006 MUST NOT move buyer identity, quota state, account session state, or public signup flows into the coordinator.

SPEC-006 MUST require the coordinator buyer listener to be reachable only from localhost after migration.

SPEC-006 MUST require the gateway to use a configurable coordinator backend list.

SPEC-006 MUST NOT expose SPEC-002 operator endpoints at `api.malibu.tech`.

SPEC-006 normatively cannot mutate SPEC-001 or SPEC-002 during SPEC-006-only implementation or fix cycles.

Cross-spec audit cycles MAY propose coordinated patches across multiple specs. When those patches land, all affected specs bump versions in lockstep; the cross-spec FIX prompt is the governance vehicle, not unilateral SPEC-006 edits.

### 1.6 Tier 1 disclosure: plaintext cooperative inference

SPEC-006 default mode is Tier 1 cooperative inference. The following default-mode disclosures do not replace the opt-in SPEC-049 privacy-class claims and limitations:

1. **In default mode, buyer prompts and provider responses are plaintext to the gateway and the serving Mac.** Providers can technically observe prompts and outputs that route through their machine. This is acceptable for cooperative deployments where buyer and provider have an established trust relationship; it is NOT a private-inference guarantee.
2. **Default mode provides no hardware attestation or runtime integrity check on providers.** The coordinator admits providers based on `provider_id` match (pinned tier) or rate-limited provisional admission. Once admitted, the provider runtime is trusted to faithfully serve requests; this API does NOT cryptographically verify this.
3. **Model identity is provider-reported.** `/v1/models` distinguishes provider-reported model IDs, catalog-known hash status, and settlement-enforced receipt matching. Settlement enforcement applies only to included paid entrypoints in enforce mode after a receipt matches the route-time catalog snapshot; excluded paths are legacy direct provider tunnels and the coordinator buyer listener that bypass the gateway paid ledger, unless those paths are separately disabled or migrated behind the gateway paid ledger. Mixed pools are not described as fully verified.
4. **v0.4 settlement receipts verify the provider-reported request-start model hash against the route-time catalog snapshot.** They do not detect a provider falsifying its own loaded-model hash measurement.
5. **Settlement-integrity labels are receipt-bound for covered paid entrypoints while verified-model settlement is in enforce mode: a settlement-capable receipt must match the route-time catalog snapshot before buyer debit or provider settlement can finalize.** In observe mode, this label is disclosure-only and does not change buyer debit or provider payout. Compute integrity is a sampled, overt distribution-drift gate with observe, warn-only, and enforce-mode logic; buyer-visible compute-integrity settlement effect remains unavailable until live policy activation, conformance reconciliation, and production verification explicitly make it available. Do not describe settlement-integrity labels as proof of honest computation, hardware integrity, binary integrity, private inference, or malicious-provider resistance.
6. **Observe mode may record receipt and model-hash diagnostics, but it cannot claim verified model integrity and it does not change buyer debit or provider payout.** Enforce mode may settle only covered paid entrypoints listed in this disclosure whose settlement-capable receipt reaches verified finality; mixed pools are not described as fully verified.
7. **Pending means quota or balance can remain reserved while receipt verification is incomplete.** Non-verified terminal outcomes release or refund that reservation. A relay-blind request is charged only on relay_blind_settled; any other terminal outcome releases or refunds its reservation. pending: receipt verification is still incomplete and the reservation is not final usage. verified: a settlement-capable receipt matched the route-time catalog snapshot and can finalize buyer debit and provider settlement. quarantined: not charged because model-integrity or receipt verification failed; this is not labeled as buyer fault. zero_settled: not charged because no billable verified work was produced; this is not labeled as buyer fault. relay_blind_settled: charged under the relay-blind settlement lane. Model identity is checked against the signed catalog exactly as for plaintext routing, and usage is provider-signed and capped by the buyer's declared bounds. A relay-blind request is never reported as verified and never counted as verified work.
8. **Buyer cancel, gateway timeout, provider error, or upstream disconnect can create a partial charge only when a settlement-capable receipt binds the delivered output prefix and partial usage.** Streaming failover is transparent only before response bytes are committed. After the first buyer-visible SSE event, a provider disconnect terminates the stream with `provider_disconnected` and the buyer may retry as a new request. That retry is a separate billable request with its own reservation and settlement; cross-request overlapping output is not deduplicated. Settlement remains limited to delivered, receipt-verified output prefixes and must not double-charge overlapping output if a future resume or failover protocol spans multiple provider attempts; verified here means receipt-bound under the provider-reported-hash caveat above.
9. **Buyer receipt and status surfaces expose pending, verified, quarantined, zero_settled, and relay_blind_settled labels without raw prompts or raw outputs.**
10. **Default mode makes NO private-inference, hardware-attestation, runtime-binary-attestation, provider-private-prompt, untrusted-provider, malicious-output-prevention, or provider-falsified-model-measurement detection claims. The opt-in privacy class has the separate, limited protections described on /privacy.** Any buyer-facing language, including front-door copy, docs, error messages, API responses, marketing material, and this spec, MUST be consistent with these limitations.
11. **When sticky affinity is enabled for an account, related requests are preferentially routed to one provider for up to `routing.sticky_ttl_s`.** That provider can observe and correlate more of the buyer's traffic than under default round-robin routing. This disclosure is required only when `routing.sticky_enabled: true`; with the default `routing.sticky_enabled: false`, there is no sticky routing and no new sticky-specific privacy posture beyond properties 1-10 and 12.
12. **Authenticated non-demo chat completions may let the serving Mac reuse an encrypted provider-local KV cache under an opaque HMAC conversation identifier. Reuse remains bounded by the conversation-cache TTL (12 hours by default); encrypted files are cleanup-bounded by the configured retention (12 hours by default) and cleanup does not extend reuse. Older provider versions may use up to 3 days for both. The identifier does not pin routing or reveal your account id to the provider. DELETE /v1/sticky durably revokes registered cache scopes; its response remains pending while a disconnected provider or coordinator restart delays provider acknowledgement. GET /v1/sticky reports whether acknowledgements remain pending without starting another revocation.**
13. **Router-only catalog models are dispatched through the gateway's outbound router adapter rather than a local Mac provider. Prompts and responses are plaintext to the gateway and the external router backend. External routers provide no hardware attestation and emit no signed provider settlement receipts (`receipt: "none"`, settled as `gateway_metered` from gateway-observed usage). The gateway strips caller `user` labels, sets `store: false`, sends an opaque per-credential rotating HMAC `prompt_cache_key`, and scrubs `usage.prompt_tokens_details.cached_tokens` to `0` so shared-credential prefix caching cannot be probed across callers.**

These limitations are deliberate. Tier 2, a future SPEC-008 milestone and not in current Tier 1 scope, would add hardware attestation, provider-leg encryption, model catalog enforcement, and untrusted-provider safety. Properties 1-10, 12, and 13 remain normative for default mode; SPEC-049 governs the opt-in privacy class. Property 11 is conditional on `routing.sticky_enabled: true`.

Production gate: this disclosure MUST appear in substantively equivalent language in:

- The front-door signup flow before the user receives an API key: one prominent paragraph.
- The docs at `https://malibu.tech/docs`: the API key page, which has the curl and SDK examples.
- The `/v1/models` response as a top-level `tier1_disclosure` field with the same plaintext-to-provider wording.
- The README.md of any client SDK distributed by the operator.

When `routing.sticky_enabled: true`, the same appearance points MUST also include the sticky affinity disclosure in property 11. When `routing.sticky_enabled: false`, operators are not required to surface sticky-specific disclosure language beyond `/v1/models tier1_disclosure.sticky_affinity.enabled: false`.

### 1.7 Relationship to SPEC-003

SPEC-003 made provider onboarding easy through distribution and lifecycle tooling.

SPEC-006 makes buyer onboarding easy through web identity, immediate key issuance, examples, and low-friction quota-limited API access.

SPEC-006 inherits SPEC-003's lesson that the actual user-shaped path must be integration-tested, not only code-reviewed.

### 1.8 Relationship to SPEC-004, SPEC-005, and SPEC-007

SPEC-004 v0.2 defines the routing-side contract for smart routing and sticky affinity, including `routing_internal.conversation_key`, the reserved `conv:` namespace, ε-cohort sticky promotion, breaker composition, sticky TTL, and the rule that sticky keys MUST NOT be accepted from direct buyer traffic. SPEC-006 v0.8 fulfills the gateway side of that contract: deriving the account-scoped conversation key, transporting it to the coordinator, disclosing the privacy posture, and satisfying the v0.7 § 1.3 sticky-caching preconditions. Pillar A implementation may proceed only when SPEC-004 v0.2 and SPEC-006 v0.8 are both audited ACCEPT and a SPEC-004 build prompt for Pillars B/C/D/A is run.

SPEC-005 rewards, payouts, provider contribution economics, and any payment-adjacent flows remain out of scope.

SPEC-007 marketplace or third-party marketplace seller integration remains out of scope.

SPEC-006 MAY record data that later specs use, such as provider contribution counters and user feedback ratings.

SPEC-006 MUST NOT create buyer-visible payout, earning, donation, or payment promises other than the SPEC-052 balance.

### 1.9 Critical constraints

SPEC-001 and SPEC-002 are locked and unchanged during SPEC-006-only implementation and fix passes.

SPEC-006 layers on top of the SPEC-002 coordinator. (Current dependency: SPEC-002 v1.5.4; base relationship established in v1.1.5 — see §1.5 and the document header `Depends on` line.)

Cross-spec dependencies are read-only references.

SPEC-006 MUST NOT propose unilateral changes to SPEC-001 or SPEC-002 outside a coordinated cross-spec audit/fix cycle.

OpenAI compatibility is normative.

Any OpenAI Python or JavaScript SDK call against `https://api.malibu.tech/v1/chat/completions` with a valid bearer key MUST succeed for supported models.

Deviation from OpenAI's chat completion request/response shape MUST be documented as a known divergence.

The d-inference source is clean-room for SPEC-006.

SPEC-006 authors and implementers MUST NOT inspect d-inference source while drafting or implementing this gateway.

Buyer-facing responses MUST NOT include provider hostnames, internal coordinator URLs, operator keys, signing keys, stable provider IDs, or any other buyer-visible secret.

Buyer-facing disclosure prose on `/v1/models` `tier1_disclosure`, `/v1/usage` `settlement_disclosure`, the docs, and the console MUST NOT name provider hostnames, internal coordinator URLs, or spec document IDs. Describe excluded legacy direct-tunnel paths, verified-model settlement, and compute integrity in plain language. Spec document IDs remain in implementer comments and in non-buyer sections of this spec. This amendment does not rename the pre-existing relay-blind compatibility token `spec-041-v0.1`.

The gateway MUST be horizontally scalable from day 1.

The gateway MUST forbid in-process authoritative quota, concurrency, billing, or session state. Non-authoritative process-local request-start buckets are allowed only for preflight abuse shedding as described in §4.6 and §7.3.

The gateway MUST require data layer abstraction.

SPEC-006 v1 deploys as a single gateway instance with SQLite on Pearl VPS.

The stateless-handlers requirement preserves multi-instance feasibility but is not exercised in v1.

See Section 14.2 for the storage layer's role in this constraint.

Usage events, feedback events, and audit logs MUST be append-only.

No hot-path storage design MAY require row updates for usage, feedback, or audit history.

Bearer-token validation MUST be achievable in less than 1 ms p95 against the storage layer.

M4 and M1 partner Macs currently serving direct buyers at `m4.malibu.tech` and `m1.malibu.tech` remain operational.

Gateway does not intercept those legacy direct-tunnel paths.

---

## 2. Locked decisions

This section reproduces the operator's pre-commitments from `specs/BUILD_SPEC_006_PROMPT.md` "Locked design choices."

Cross-references have been updated to match this document's section numbering.

Punctuation has been normalized for prose flow.

Substantive content is unchanged.

Any apparent semantic divergence from the BUILD prompt is a bug to be fixed in subsequent revisions.

This section is read-only design input and MUST NOT be treated as a place to propose alternatives.

### 2.1 Architecture

- **Separate Go gateway service** at `phase5-gateway/` (consistent with the existing `phase3-binary/` and `phase4-coordinator/` naming). Binds its own port; separate systemd unit; its own deployment artifact.
- **Coordinator stays router-only.** SPEC-002 v1.1.3's "coordinator is a router" charter is preserved. Coordinator's buyer port (currently bound `0.0.0.0:8443`) MUST be rebound to `127.0.0.1:8443` as part of this migration. All public `/v1/*` traffic goes through gateway.
- **Designed for 10K-Mac scale.** Specifically:
  - Stateless request handlers. No in-process rate-limit counters, no in-process session caches, no in-process quota state.
  - Data layer abstracted behind a Go interface (`AuthStore`, `UsageStore`, etc.). Concrete v1 implementation: SQLite at Pearl VPS. Migration targets (Cloudflare D1, PostgreSQL, Workers KV) MUST require zero changes outside the storage package.
  - Schema designed for global replication. API keys MUST be immutable once issued. Usage events MUST be append-only with monotonic timestamps. No row updates in the hot path.
  - Coordinator backend MUST be a configurable list, not a hardcoded URL. v1 has one entry (`http://127.0.0.1:8443`); future entries will be regional coordinators.
  - No long-lived TCP connections in gateway. Each buyer HTTP request is one-shot. SSE streams flow through but the gateway handler is request-scoped (no shared goroutines holding socket state across requests).
  - Sub-millisecond auth check. Bearer token validated by indexed single-key lookup in the store.

### 2.2 Public API surface

- Canonical buyer URL: `https://api.malibu.tech`.
- Internal coordinator URL: `https://coordinator.malibu.tech` stays in service for M4/M1 legacy direct-tunnel buyer paths and operator endpoints (`/admin/*`, `/poolz`, `/healthz`).
- Endpoints exposed at `api.malibu.tech`:
  - `GET /v1/models`
  - `GET /v1/openrouter/models` (unauthenticated schema-2.4 partner ingest document; not a replacement for `/v1/models`)
  - `POST /v1/chat/completions` (including SSE streaming via `stream: true`)
  - `POST /v1/messages` only when `features.anthropic_messages_enabled` is true
  - `GET /v1/usage`
  - `GET /v1/receipts/{request_id}` (authenticated metadata-only retrieval; owner API-key or operator)
  - `GET /v1/status`
  - `GET /v1/rate-card` and `GET /v1/rate-card.sig` (unauthenticated public recommendation feed; same bytes as coordinator)
    - **Staleness bound (v0.9.36, `SPEC-006-R008`).** The gateway MUST NOT serve a cached rate-card body or signature older than 300 s, MUST cache and refresh the body and its signature as one unit, and MUST forward the coordinator's `Cache-Control` header (`public, max-age=300`) unchanged. A coordinator price change is therefore visible through the gateway plus one direct client cache that honors `max-age` within 600 s. This is the gateway half of the SPEC-005 §13.2 propagation contract (SPEC-005-R013 I3), which SPEC-005 owns; further caches are unbounded, and the feed is informational — buyer billing never reads it.
  - `GET /v1/stats/overview` (unauthenticated public SPEC-017 snapshot; same body as stats host)
  - `GET /v1/network-stats` (compatibility alias for `/v1/stats/overview`)
  - `POST /v1/feedback`
  - OAuth callbacks at `/auth/github/callback` (and `/auth/email/callback` if email magic link is implemented)
  - Signup/key-management UI in the console at `https://malibu.tech/console`
  - Public privacy and retention page at `/privacy`
- Endpoints NOT exposed at `api.malibu.tech` (kept internal):
  - `/admin/*`, `/poolz`, `/healthz`, `/ws/provider` -- all remain on coordinator port.
  - `GET /v1/stats/leaderboard` and other SPEC-017 partner / exact-$ projections.

### 2.3 Identity

- **GitHub OAuth is the primary identity method.** Web-app credentials, one-click flow, account created on first successful callback.
- **Email magic link is the secondary method** if it can be implemented cheaply on a free tier (Resend, SendGrid, Postmark; choose whichever has the lowest operator-onboarding cost). If no free tier is practical for v1, defer email magic link to v0.2 and ship GitHub OAuth only.
- One account per identity. Multiple API keys per account permitted (default: one active key on signup, regeneration/revocation available).
- Key shape: prefix `mp_`, followed by high-entropy random secret (specified in Section 6.4). Server stores only a hash (SHA-256 or HMAC). Full key shown once at issuance, never re-displayable.

### 2.4 Quotas

- **Default daily quota: 100,000 total tokens per account per day.** Adjustable in `gateway.yaml` without code change.
- **Wholesale partner accounts** listed in `auth.wholesale_account_ids` MUST NOT be bound by that 100,000/day cap. Reservations and settlement still run so usage is metered for SPEC-005 D1a. Public accounts are unchanged.
- **Unauthenticated demo quota: 1,000 total tokens per IP per day.** Demo traffic is allowed via specific endpoints (chat playground through front door) and a tiny `X-Demo-Token` header sourced from the Vercel demo's session cookie.
- **Per-account concurrency cap: 2 concurrent requests** at v1. Adjustable.
- **Per-IP signup issuance: 3 accounts per IP per day** (Sybil defense).
- **Per-request `max_tokens` cap: 32,768** at v1. Adjustable.

### 2.5 Provider transparency

- Buyers see: model identifiers, `provider_count`, `total_slots`, `max_context_tokens`, aggregated degraded state.
- Buyers do NOT see: stable provider IDs (`m4-anon`, `augustass-macbook-air`, etc.), hostnames, IP addresses, geographic location of providers.
- Provider metadata in `/v1/models` MUST be aggregated. If 3 providers serve the same model, the buyer sees one entry with `provider_count: 3`, not three entries.

### 2.6 Status transparency

- `GET /v1/status` returns:
  - Coordinator health (up/degraded/down)
  - List of available models with current `provider_count`, `total_slots`, `slots_free`
  - Aggregate pool state: total providers, ready count, draining count, unavailable count
  - Network-wide degraded flag (true if `ready < some_threshold`)
- Status MUST NOT expose:
  - Individual provider hostnames or IDs
  - Provider RAM/CPU specs
  - Operator identity

### 2.7 Kill switches

Two operator-controlled flags, both stored in `gateway.yaml` (or runtime via a `/admin/kill-switch` endpoint requiring operator key):

- `kill_switch.demo_only` -- when true, unauthenticated demo traffic returns 503 immediately; authenticated API traffic continues.
- `kill_switch.all_public_api` -- when true, ALL public API requests return 503 with a friendly "beta paused" message. Used for capacity-burst Tier 3 and incident response.

Both flags MUST be togglable without restarting the gateway.

A third, runtime-only switch, the rollout buyer hold, is specified in SPEC-006-R027. It is never stored in `gateway.yaml`.

### 2.8 Capacity-burst protection

The operator has pre-committed:

- **Monthly cash absorption cap: $500/month.** Encoded in `gateway.yaml` as `capacity.monthly_budget_usd: 500`.
- **NO Tier-3 deprecation clause.** The spec does NOT contain a MUST-execute-shutdown branch. The operator chooses iteration over deprecation.
- **Replacement falsification mechanism: in-session user rating.** See Section 11.

Tiered escalation requirements:

- **Tier 1 (close signups)** fires when ANY of:
  - Pearl VPS sustained CPU >70% for 4 hours
  - Coordinator memory >80%
  - Bandwidth >70% of VPS quota
  - Any provider explicitly requests reduced load (signaled via `/admin/provider-feedback` endpoint or operator email)
  - Projected monthly cost reaches 80% of `capacity.monthly_budget_usd`
  Action: signup page returns "closed" status; existing users continue at current quotas.

- **Tier 2 (quota tighten)** fires when Tier 1 is active for 7+ days AND any signal still firing.
  Action: reduce all account daily quotas by 50% (via config); banner on front door indicates capacity tightening.

- **Tier 3 (hard pause)** fires when ANY of:
  - Monthly cost exceeds `capacity.monthly_budget_usd`
  - 2 or more providers drop within a 48-hour window
  - Operator self-reports reactive-ops time >70% of any week (via `/admin/operator-load` endpoint)
  Action: `kill_switch.all_public_api` set true; API returns 503 with beta-paused message; pool gets to rest.

- **Capacity expansion (optional positive branch)** is available at any tier: operator can raise budget cap, upgrade Pearl VPS, recruit more providers. Choosing this branch reverses the tier without requiring root cause resolution.

### 2.9 User feedback

- **Rating scale: 1-4** (1=bad, 2=average, 3=good, 4=excellent).
- **Capture mechanisms (both required for v1):**
  - **(B) API endpoint `POST /v1/feedback`** -- optional, per-session or per-request. Request body: `{ "rating": 1-4, "comment": "optional free text", "request_id": "optional reference to a prior completion" }`. Authenticated (bearer token required). Idempotent if `request_id` is provided.
  - **(C) Dashboard widget at `/v1/usage` (or the console)** -- persistent 1-4 rating widget, captures "how is your experience overall" not per-request.
- **Chat playground bonus capture (not normative but recommended):** the existing Vercel demo MAY prompt the user for a 1-4 rating after N exchanges. Implementation deferred to front-door work.
- **Aggregation:** ratings are stored as append-only events with timestamp, account_id (or anonymous for chat playground), rating, comment. Operator-readable aggregation endpoint at `/admin/feedback-summary`.
- **Iteration signal:** if the 7-day rolling distribution shifts toward 1-2 (bad/average) for any 2-week window, the operator MUST review root cause. The mechanical threshold is specified in Section 11.6. No MUST-pivot trigger (operator chose iteration), but the rating data is the primary feedback channel replacing the falsification framework's "deprecate" clause.

### 2.10 Donation link

Not in v1.

Do not include a donation button or "support us" link. The only payment UI is the SPEC-052 balance.

If users ask, operator can point them at a future SPEC-005 rewards discussion.

### 2.11 North-star metric

Time to first successful API call (visit -> key issuance -> first successful `/v1/chat/completions` 200 response).

The gateway MUST instrument this from the front door's "Get API key" click through the first non-error completion.

The metric MUST be reportable as a 7-day rolling distribution with median (p50) and p95.

### 2.12 Failure modes

- `404` -- model unknown (model not in any provider's served, declared `supported_models`, or recently-seen list — see § 17.2).
- `503` -- model known but no serving-capable provider available (a declared-but-cold model is *known*, so 503 here, not 404).
- `429 no_provider_available` -- model known with serving-capable providers that are all full (§7.8 capacity shed and status table).
- `502` -- selected provider failed mid-request.
- `504` -- provider exceeded timeout.
- `401` -- invalid or missing bearer token.
- `403` -- valid token but disabled/blocked.
- `429` -- quota exhausted, with `X-RateLimit-Reset` header.
- All error responses MUST use OpenAI-shaped error envelope:

```json
{"error":{"message":"...","type":"invalid_request_error","code":"..."}}
```

- All responses MUST include rate-limit headers when applicable:
  - `X-RateLimit-Limit`
  - `X-RateLimit-Remaining`
  - `X-RateLimit-Reset`

No unbounded queueing.

For non-pinned requests, the coordinator MAY wait in the bounded
pre-dispatch slot queue described in section 7.8. If no slot becomes
available before that deadline, return 503.

Streaming cancellation: when client disconnects mid-SSE, gateway MUST cancel the upstream request to coordinator within 500ms.

### 2.13 Provider-relationship hooks

- No compensation change in v1.
- Add provider contribution counters (per-provider: requests served, prompt tokens, completion tokens) if the data already exists in coordinator's request log. Expose at `/admin/provider-contributions` for operator visibility only.
- Do NOT expose provider earnings, individual revenue, or any payout fields. Those are SPEC-005 scope.

### 2.14 Front door

- Existing demo at `web-three-lime-59.vercel.app` becomes the front door.
- Updates required:
  - Repoint chat backend from `m4.malibu.tech` / `m1.malibu.tech` direct tunnels to `https://api.malibu.tech/v1/chat/completions` (via demo-only unauthenticated quota).
  - Add "Get API key" flow (GitHub OAuth, optionally email).
  - Add `/account` page showing usage, quota remaining, regenerate key, revoke key.
  - Add single-page docs section: curl examples, OpenAI Python and JavaScript SDK snippets, error code explanations, quota docs, "real Macs, sometimes asleep" caveats.
  - Add /status panel showing live pool state.
  - Add rating widget (capture mechanism C).
- The spec MUST define the front-door contract (what data it consumes from gateway, what URLs it calls). Front-door implementation is a separate work item; spec only defines the contract.

### 2.15 Documentation

Single-page docs inside the front door are required.

Required content:

- Get a key (OAuth flow walkthrough).
- List models (`GET /v1/models` curl + OpenAI SDK).
- Chat completion (`POST /v1/chat/completions` curl + OpenAI Python + OpenAI JavaScript).
- Streaming example.
- Usage check (`GET /v1/usage`).
- Error code explanations.
- Quota explanation and reset behavior.
- Network-state caveat.
- Feedback (`POST /v1/feedback`).

Do NOT adopt a docs platform.

---

## 3. Terms and definitions

### 3.1 Gateway

The gateway is the public Go service deployed from `phase5-gateway/`.

The gateway accepts buyer HTTP requests, authenticates or classifies them, enforces quotas and kill switches, forwards eligible inference requests to a coordinator backend, and shapes public responses.

### 3.2 Coordinator

The coordinator is the SPEC-002 router service in `phase4-coordinator/`.

The coordinator maintains the provider pool and routes inference to providers.

The coordinator is not the public account system.

### 3.3 Buyer

A buyer is any external user or integration calling the public gateway.

The term "buyer" does not imply payment in SPEC-006 v1.

### 3.4 Account

An account is a stable identity record created through GitHub OAuth or optional email magic link.

An account owns API keys, quota, usage events, and feedback events.

### 3.5 API key

An API key is a bearer secret with prefix `mp_`.

The gateway shows the full key once at issuance.

The storage layer stores only a hash or HMAC of the secret.

### 3.6 Demo traffic

Demo traffic is unauthenticated traffic initiated by the front door chat playground.

Demo traffic MUST include `X-Demo-Token`.

Demo traffic MUST be quota-limited by IP and demo token.

Demo traffic MUST NOT receive account privileges.

### 3.7 Quota

Quota is the maximum allowed token usage, request count, signup count, or concurrency count for a principal over a configured time window.

Quota enforcement state MUST be persisted outside the process.

### 3.8 Usage event

A usage event is an append-only record of a request's measured or estimated token usage, status, latency, account, key, model, and request ID.

Usage events MUST NOT be updated in the hot path.

### 3.9 Rating

A rating is a 1-4 user feedback score.

A rating may be per request, per session, or overall account experience.

### 3.10 Capacity-burst tier

A capacity-burst tier is a mechanically triggered operating posture that closes signups, tightens quota, or pauses public API traffic when capacity, cost, provider comfort, or operator load crosses configured thresholds.

### 3.11 Hot path

The hot path is the synchronous path required to accept or reject and forward a buyer request.

The hot path includes auth lookup, kill-switch check, quota check, concurrency reservation, request validation, coordinator forwarding, response relay, and append-only event writes.

---

## 4. Architecture

### 4.1 Service topology

The v1 deployment MUST contain:

- `phase4-coordinator` running the SPEC-002 router.
- `phase5-gateway` running the SPEC-006 public gateway.
- TLS termination for `api.malibu.tech` in front of the gateway.
- TLS termination for `coordinator.malibu.tech` in front of coordinator operator/provider paths.
- SQLite storage for gateway v1 state on Pearl VPS.
- Front-door Vercel demo calling the gateway.

The gateway MUST have its own systemd unit.

The gateway MUST have its own deployment artifact.

The gateway MUST bind its own local port.

The gateway MUST be restartable independently of the coordinator.

### 4.2 Public and private boundaries

`https://api.malibu.tech` MUST expose only:

- `GET /v1/models`
- `GET /v1/openrouter/models`
- `POST /v1/chat/completions`
- `POST /v1/messages` only when `features.anthropic_messages_enabled` is true
- `GET /v1/usage`
- `GET /v1/status`
- `GET /v1/rate-card`
- `GET /v1/rate-card.sig`
- `GET /v1/stats/overview`
- `GET /v1/network-stats` as an alias of `/v1/stats/overview`
- `POST /v1/feedback`
- `/auth/github/callback`
- `/auth/email/callback` if email magic link ships
- `/privacy`

`https://api.malibu.tech` MUST NOT expose:

- `/admin/*`
- `/poolz`
- `/v1/pool/check`
- `/healthz`
- `/ws/provider`
- `GET /v1/stats/leaderboard` and other SPEC-017 partner or exact-$ projections
- Coordinator debug paths.
- Provider identifiers.
- Provider hostnames.
- Provider endpoint URLs.
- Operator keys.
- Internal coordinator backend URLs.

`https://coordinator.malibu.tech` MAY remain in service for:

- M4/M1 legacy direct-tunnel buyer paths.
- Operator endpoints.
- Provider WebSocket endpoint.
- Coordinator health and pool operations.
- `GET /v1/pool/check` provider registration verification, owned by SPEC-002 v1.1.4 and used by SPEC-003 v0.7 installers.

### 4.3 Coordinator listener migration

As part of the SPEC-006 migration, the coordinator buyer listener currently bound on `0.0.0.0:8443` MUST be rebound to `127.0.0.1:8443`.

Public `/v1/*` traffic MUST flow through the gateway.

Direct public access to coordinator `/v1/*` MUST NOT be required for new buyers.

Legacy direct-tunnel buyers at `m4.malibu.tech` and `m1.malibu.tech` remain outside gateway interception.

### 4.4 Request flow: authenticated chat

Authenticated chat flow:

```text
Buyer
  -> TLS api.malibu.tech
  -> gateway auth middleware
  -> kill-switch check
  -> request validation
  -> quota check
  -> concurrency reservation
  -> coordinator backend selection
  -> coordinator POST /v1/chat/completions
  -> provider route through coordinator
  -> response relay through gateway
  -> append-only usage/audit events
```

The gateway MUST forward supported OpenAI chat completion fields without semantic rewriting except for configured gateway caps.

The gateway MUST NOT add buyer-visible provider identifiers to the response.

The gateway MUST remove or suppress coordinator route headers that disclose provider identity.

### 4.5 Request flow: demo chat

Demo chat flow:

```text
Browser front door
  -> demo session cookie
  -> X-Demo-Token header
  -> gateway demo classifier
  -> demo-only kill switch
  -> IP/demo-token quota check
  -> reduced request caps
  -> coordinator forwarding
  -> response relay
  -> append-only demo usage event
```

Demo traffic MUST be limited to chat playground use.

Demo traffic MUST NOT call `/v1/usage`.

Demo traffic MUST NOT create API keys.

Demo traffic MUST NOT bypass account signup issuance limits.

### 4.6 Stateless handlers

Gateway request handlers MUST be stateless.

The gateway MUST NOT keep authoritative quota, concurrency, billing, or
session state in-process.

The gateway MAY keep a best-effort process-local request-start token
bucket for abuse shedding before coordinator forwarding. That bucket is
scoped to one gateway instance; multi-replica deployments multiply the
effective aggregate request-start rate unless they add a shared
admission layer. The bucket
MUST be keyed by authenticated `account_id` or demo subject identity,
MUST NOT be used for billing or settlement, and MUST NOT be the only
guard for daily quota or in-flight concurrency. Daily quota and
concurrency remain storage-backed authoritative controls.

The gateway MUST NOT keep in-process quota state.

The gateway MUST NOT keep in-process account sessions as authoritative state.

The gateway MUST NOT require sticky load balancing.

The gateway MAY use short-lived local variables for one request.

The gateway MAY use process-local caches only for non-authoritative static config if cache invalidation is deterministic and documented.

### 4.7 Data layer abstraction

Gateway storage MUST be behind Go interfaces.

Required interface families:

- `AuthStore`
- `AccountStore`
- `KeyStore`
- `UsageStore`
- `QuotaStore`
- `FeedbackStore`
- `AuditStore`
- `ConfigStore` or reloadable config provider
- `CapacityStore`

SQLite MUST be the concrete v1 implementation.

Migration to Cloudflare D1, PostgreSQL, or Workers KV MUST require no changes outside the storage package and config wiring.

### 4.8 Append-only storage

Usage events MUST be append-only.

Feedback events MUST be append-only.

Audit events MUST be append-only.

Capacity signal events MUST be append-only.

Append-only audit events in v0.2 are not required to be tamper-evident; hash-chain or Merkle-tree integrity SHOULD be considered for v0.3 if the attack surface grows.

API key issuance records MUST be immutable once created.

Revocation MUST be represented by a new revocation event or by a non-hot-path status table mutation that is explicitly outside usage event recording.

No hot-path request MUST depend on updating a usage row after insert.

### 4.9 Sub-millisecond auth

Bearer-token validation MUST be achievable in less than 1 ms p95 against the storage layer under v1 expected load.

The key lookup MUST be a single indexed lookup by key hash or key HMAC.

The lookup result MUST contain enough account/key status information to decide:

- key exists or not.
- key is active or revoked.
- account is active or blocked.
- account quota class.
- account concurrency class.

If the v1 SQLite implementation cannot prove p95 under 1 ms locally, the implementation MUST add an index or adjust schema before launch.

### 4.10 Coordinator backend list

Gateway config MUST define coordinator backends as a list.

The v1 list contains one entry:

```yaml
coordinators:
  - name: pearl-local
    base_url: http://127.0.0.1:8443
    weight: 1
    enabled: true
```

The gateway MUST NOT hardcode `http://127.0.0.1:8443`.

The gateway MUST be structured so future regional coordinators can be added through config.

### 4.11 No long-lived gateway TCP state

Each buyer HTTP request MUST be request-scoped.

The gateway MUST NOT hold shared goroutines that own socket state across unrelated buyer requests.

SSE streams MAY remain open for the lifetime of the buyer request.

When an SSE client disconnects, the gateway MUST cancel the upstream coordinator request within 500 ms.

### 4.12 OpenAI compatibility

Any OpenAI Python or JavaScript SDK call against:

```text
https://api.malibu.tech/v1/chat/completions
```

with a valid bearer key and supported model MUST succeed for supported request shapes.

Known v1 divergences MUST be documented in Section 5 and front-door docs.

Known v1 divergences include:

- No tool execution.
- Tool fields may be syntactically accepted but are not executed.
- Strict schema-enforced structured outputs are not guaranteed.
- Image-bearing Chat Completions are limited to the exact native profile and
  qualified capacity in §5.4.5. Other media and endpoints reject explicitly.
  Text-only structured content arrays retain their existing normalization.
- Provider availability can yield 503 immediately.
- Model lineup is live-pool dependent.
- Usage accounting may be gateway-estimated when provider token fields are absent.

---

## 5. Public HTTP API

### 5.1 Common requirements

All public API responses MUST set:

```text
Content-Type: application/json
```

except streaming responses, which MUST set:

```text
Content-Type: text/event-stream; charset=utf-8
Cache-Control: no-cache, no-transform
X-Accel-Buffering: no
```

All authenticated API requests MUST accept:

```text
Authorization: Bearer mp_...
```

All applicable quota responses MUST include:

```text
X-RateLimit-Limit
X-RateLimit-Remaining
X-RateLimit-Reset
```

When the request is authenticated, rate-limit headers describe the account daily token quota unless a more specific quota blocked the request.

When the request is demo traffic, rate-limit headers describe the demo daily token quota.

When request-start or concurrency admission blocks the request, the gateway MUST return `429`, SHOULD include `Retry-After`, and SHOULD include the OpenAI-compatible request-count headers:

```text
X-RateLimit-Limit-Requests
X-RateLimit-Remaining-Requests
X-RateLimit-Reset-Requests
```

The gateway MUST include:

```text
X-Request-ID
```

on all responses.

The gateway MUST generate a UUID v4 `X-Request-ID` per buyer-incoming request and use it as the `request_id` field in `usage_events` and `audit_events`. **Identity after #196 / SPEC-006 v0.9.1:** `request_id` alone is a correlation/join value, not a unique row identity. The physical primary key of `usage_events` is the composite `(account_id, request_id)`, and the gateway-to-coordinator reconciliation key is the composite `(account_id, external_request_id)` (where `external_request_id` is the inbound `X-Request-ID` carried verbatim across the gateway/coordinator boundary). The same `X-Request-ID` MAY legitimately appear in rows belonging to distinct accounts; reconciliation and uniqueness checks MUST be account-scoped.

The gateway MUST forward `X-Request-ID: <uuid>` to the coordinator on every forwarded buyer request. SPEC-002 v1.1.4 requires the coordinator to honor that ID in `request_log.external_request_id`; SPEC-002 v1.5.0 adds the composite-key requirement below.

The gateway MUST also forward `X-MacProvider-Account: <subject.AccountID>` on every forwarded buyer request — bearer-authenticated and demo subjects alike, both on the sticky and non-sticky routing paths. The coordinator persists this value into `request_log.account_id`. The composite `(account_id, external_request_id)` is the reconciliation key joining gateway `usage_events` to coordinator `request_log`; the gateway therefore MUST NOT gate `X-MacProvider-Account` on the sticky-routing conditional (pre-v0.9.1 gateways did, leaving the non-sticky hot path account-blind). See SPEC-002 v1.5.0 §7.2 for the coordinator-side contract; the gateway-side composite-PK addendum is recorded in SPEC-007 §6.4 once issue #212 / PR #221 merges (the two PRs are merge-order independent — this pointer describes relative state, not a strict ordering).

The gateway MUST pair `X-MacProvider-Account` with the upstream `Authorization: Bearer <UpstreamCoordinatorBearer>` header on every forward. The coordinator's `selectProviderExcluding` treats `X-MacProvider-Account` as an internal-routing header and `400`s buyer-port requests carrying it without the gateway-service-token bearer. The bearer is therefore hoisted out of the sticky conditional alongside the account header; sticky-specific state (`X-MacProvider-Internal-Conv`) remains sticky-gated.

The gateway MAY accept an inbound `X-Request-ID` only if it is a UUID v4 in 8-4-4-4-12 lowercase or uppercase hex format; otherwise it MUST generate its own.

`X-RateLimit-Remaining` MUST reflect post-decision remaining quota after admission, rejection, or reservation.

`X-RateLimit-Reset` MUST be a Unix timestamp for OpenAI SDK compatibility.

### 5.2 Error envelope

For OpenAI-compatible endpoints, all non-streaming errors MUST use this shape:

```json
{
  "error": {
    "message": "Human-readable message",
    "type": "invalid_request_error",
    "code": "machine_readable_code"
  }
}
```

The experimental Anthropic Messages facade (`POST /v1/messages`) is the
documented exception: its non-streaming errors MUST use an Anthropic-shaped
envelope with the same gateway `code` and `retryable` extension fields:

```json
{
  "type": "error",
  "error": {
    "type": "invalid_request_error",
    "message": "Human-readable message",
    "code": "machine_readable_code",
    "retryable": false
  }
}
```

The `type` field MUST be one of:

- `invalid_request_error`
- `authentication_error`
- `permission_error`
- `rate_limit_exceeded`
- `api_error`
- `server_error`
- `service_unavailable`
- `upstream_error`

Streaming errors after headers are sent MUST be emitted as SSE data frames with an OpenAI-shaped error object, followed by `[DONE]`. The `/v1/messages` facade instead emits Anthropic SSE `event: error` frames with the Anthropic-shaped error object above, including `code` and `retryable`.

The gateway MUST install panic recovery middleware that converts unexpected panics into HTTP 500 responses in the endpoint's documented error envelope.

**Retryability (`retryable`).** Every coordinator- or gateway-ORIGINATED buyer error envelope (non-streaming JSON body and streaming SSE `error` frame alike, including the experimental Anthropic-shaped `/v1/messages` facade envelope) MUST carry a boolean `retryable` field alongside `code`. `retryable` is envelope metadata: for most codes it equals the code's fixed default classification below, but specific codes carry a documented per-response override — see "Overrides" below. A provider-originated error body forwarded verbatim is a documented exception to the MUST — see "Known carried items" (4).

**Retryable (`true`) — the same request may succeed later without changes, grouped by why:**

- Availability/timeout: `no_provider_available`, `provider_error`, `provider_timeout`, `provider_disconnected`, `provider_failed` (coordinator-generated); `coordinator_unavailable`, `upstream_provider_error` (§13.4's error-action table already directs buyers to retry this), `invalid_provider_usage`, `invalid_provider_response` (gateway-generated provider response-shape defects). `request_timeout` (v0.9.67, SPEC-006-R024) is permanent (`false`): the stream reached its ceiling while the provider was still producing, the identical request runs into the same limit, and an automatic retry re-bills the partial output.
- Temporal 429s that ship a machine-readable backoff signal — a `Retry-After` or `X-RateLimit-Reset*` header the buyer can act on: `provisional_quota_exceeded`, `rate_limited` (coordinator); `account_request_rate_exceeded`, `account_concurrency_exceeded`, `demo_concurrency_exceeded` (gateway). `quota_exhausted` and `allowance_exhausted` are permanent (`false`) on both services (v0.9.79): the daily quota refills only at the next UTC day, so an automatic retry cannot succeed; `X-RateLimit-Reset` names that instant. SPEC-040's `wallet_session_exhausted` and its `/v1/responses` form `budget_reached` are also permanent; see SPEC-040 for when each is sent.
- Operator-controlled capacity pauses — the pause condition itself resolves with time, not with a different request: `public_api_paused`, `demo_paused`, `capacity_signup_closed`.
- Preflight/idempotency infrastructure availability: `preflight_rejected`, `idempotency_unavailable`.
- Route-snapshot durable-store availability: `route_snapshot_failed` — a pre-dispatch store write failure; a retry can succeed once storage recovers.
- Conversation-cache purge authority availability: `fleet_cache_purge_unavailable` — the coordinator could not durably read or write account-scoped purge state; a retry can succeed once storage recovers.
- Provider response-shape glitches where a re-attempt (possibly against a different provider) may not repeat the same defect: `malformed_tool_call_final_json`, `provider_stream_downgraded`, `malformed_json_response`, `json_schema_validation_failed`.

**Permanent (`false`) — retrying the identical request cannot succeed:** validation errors (e.g. `invalid_request`, `invalid_json`, `invalid_tools`), `model_not_found`, `context_exceeds_capacity`, `unsupported_content_shape`, byte/schema-cap and stream-cap violations (e.g. `byte_cap_exceeded`, `request_body_too_large`, `stream_output_exceeded`, the `json_schema_*` cap/shape codes), Tier-2/config lookup failures (e.g. `autotune_feed_not_found`), auth/admin/oauth-signup client errors, and `tool_calls_dropped` (v0.9.99, SPEC-018 §3.1.1: the model ran the turn and it is billed; the identical request may drop its calls the same way, so a retry re-bills without helping; its non-streaming 502 also carries `X-Should-Retry: false`). Any code not explicitly classified — on either service — defaults to `retryable: false`.

**Buyer engine selection (v0.9.34).** `invalid_engine_selection` and `engine_unavailable` (§5.4.2) are permanent (`false`) on both services: the same request cannot be served by the named engine later without a different route.

**Abuse-limit exception (security).** `feedback_rate_limited`, `oauth_state_rate_limited`, `demo_session_rate_limited`, and `signup_rate_limited` (gateway) are 429s from the same `rate_limit_exceeded` family as the temporal 429s above, but are classified `false` rather than true: none ships a `Retry-After`/reset header, and none sits behind the gateway's 30-RPS per-account request clamp the way `/v1/chat/completions` does. Marking them `true` would tell a conforming SDK to auto-retry a 429 against an endpoint with no other throttle — a DoS-amplification risk, not a convenience. (`signup_rate_limited` is a per-IP daily account-creation cap; retrying the identical signup within the 24h window cannot succeed, so it is permanent from the buyer's perspective until the window rolls off — it was reclassified from `true` to `false` alongside its three siblings.) A future header-bearing fix on these paths should flip them to `true` alongside adding the header, not before.

**Header agreement.** A response that ships a positive `Retry-After` or `X-RateLimit-Reset*` header MUST be `retryable: true` — the two signals MUST NOT disagree, since a buyer honoring either one must reach the same conclusion. The converse does not hold in general: `retryable: true` does not by itself obligate a header — the gateway attaches `Retry-After` only to its `503`/`504` retryable responses and the fixed-window codes (`setGatewayRetryAfter` / `gatewayRetryAfterByCode`), so a retryable `502` availability code (e.g. `provider_error`, `upstream_provider_error`) legitimately carries no backoff hint. But the absence of a header on a `rate_limit_exceeded`-family 429 is a signal in the OTHER direction: without a backoff window and without an account-level throttle, that family is classified `false` (see the abuse-limit exception above). Codes with a backoff window materially longer than the generic fast-availability default carry that fixed value instead: `provisional_quota_exceeded` is 3600s; the capacity-pause codes (`public_api_paused`, `demo_paused`, `capacity_signup_closed`) are 30s (vs. 1s for a fast transient blip) — these three DO ship `Retry-After: 30`, so they are not headerless.

**Maintaining this list.** A newly introduced transient/availability code MUST be added to the retryable set on every service that emits it — the coordinator and gateway are separate Go modules with no shared package, so each maintains its own mirrored classification table (`spec018RetryableByCode` / `gatewayRetryableByCode`). Both modules carry a completeness test asserting every code literal an error writer can emit has been explicitly triaged, so an unclassified code fails CI instead of silently shipping a false default — see "Known carried items" (5) for that guard's limits. Buyers SHOULD honor `retryable` when deciding whether to re-issue a failed request.

**Overrides.** SPEC-019's structured-output terminal error carries a provider-reported `retryable` value (`end.Retryable`) that overrides `malformed_json_response` / `json_schema_validation_failed`'s default for that specific response; BOTH the coordinator's non-streaming writer (`writeProviderStructuredOutputError`) and its streaming SSE writer (`writeSSEErrorWithRetryable`, at the synthesized-terminal-error site) honor it, so the two transports agree on the buyer-visible value for the same terminal outcome.

Carried items (mixed carried / resolved): (1) `response_byte_cap_exceeded` has a locked cross-spec disagreement — SPEC-019's error-code table documents it as retryable, while this table and SPEC-018 document it as `false` (SPEC-019 §11 Open questions / audit hooks already tracks this as a v0.1.5 LOCKED drift); this note does not assert a value for it. (2) RESOLVED (runbook item 20): the coordinator's streaming SSE terminal-error writer now honors the `end.Retryable` override the non-streaming writer does — the synthesized-SSE-error site passes `end.Retryable` through `writeSSEErrorWithRetryable`, so both transports agree. (3) A legacy cross-version response body that predates this field entirely (and so omits `retryable`) falls back to the receiving service's own code-based classification rather than a value read from that body; current-to-current traffic is unaffected, since every current writer on both services stamps the field. (4) A provider-originated error body forwarded verbatim (e.g. the coordinator's null-usage provider-error passthrough, `internal/buyer/server.go:2429`; the gateway's receipt-eligible provider-error passthrough, `phase5-gateway/internal/router/chat_proxy.go`'s `passThroughReceiptEligibleProviderError`) is not rewritten to inject `retryable` — the provider, not the coordinator or gateway, authored that envelope, and mutating a verbatim pass-through body would itself be a fidelity bug. Such a body may omit `retryable` entirely; this is a documented exception to the MUST above, not a violation of it. (5) The completeness tests (`TestCoordinatorErrorCodeCompleteness`, `TestGatewayErrorCodeCompleteness`) guard only the current hand-curated code inventory in each test file — they do not parse source at test time and so cannot catch a brand-new write site with a brand-new code by construction; a genuine future-proof guard (AST-based or a compile-time registration requirement) is a separate, unimplemented follow-up.

### 5.3 `GET /v1/models`

Each model entry MAY include an `aliases` string array containing finite,
explicit aliases already accepted by coordinator model equivalence for that
entry's `id`. Discovery MUST NOT introduce a new routing equivalence or infer
aliases from substrings. The gateway MUST validate alias identifiers and omit
aliases that collide with another listed model ID or are claimed by distinct
model entries. Pool-model views MUST NOT inherit public-model aliases. Clients
may continue using the canonical `id`; alias discovery is additive.

`GET /v1/models` returns public model availability.

(v0.9.73) Each model entry MUST carry `max_output_tokens`, the largest output budget the gateway grants for that entry's `id` (v0.9.84: a larger `max_tokens` is clamped to it) (§5.4: the `limits.model_max_output_tokens` entry, else `limits.max_tokens_per_request`; for a demo caller, never above the demo cap). When the entry carries `capabilities`, the same value MUST also appear as `capabilities.max_output_tokens`.

Authentication:

- SHOULD allow unauthenticated reads for docs and demo discovery.
- MUST NOT reveal sensitive provider information when unauthenticated.
- MAY include rate-limit headers only when a bearer token or demo token is present.

Request body:

- None.

Response status:

- `200` when gateway can reach a coordinator or serve a fresh enough public status snapshot.
- `503` when all coordinator backends are down and no acceptable snapshot exists.

Response shape:

```json
{
  "object": "list",
  "tier1_disclosure": {
    "version": "v0.8",
    "plaintext_to_provider": true,
    "model_identity": "provider_reported",
    "hardware_attestation": "none",
    "tier2_milestone": "future",
    "model_verification_limit": "v0.4 settlement receipts verify the provider-reported request-start model hash against the route-time catalog snapshot. They do not detect a provider falsifying its own loaded-model hash measurement.",
    "verified_model_settlement": {
      "included_paid_entrypoints": ["POST /v1/chat/completions"],
      "excluded_paid_entrypoints": [
        "legacy direct provider tunnels and the coordinator buyer listener that bypass the gateway paid ledger, unless those paths are separately disabled or migrated behind the gateway paid ledger"
      ],
      "model_identity": "/v1/models distinguishes provider-reported model IDs from catalog-known hash status and settlement-enforced receipt matching. Settlement enforcement applies only to included paid entrypoints in enforce mode after a receipt matches the route-time catalog snapshot; excluded legacy/direct paths are described separately.",
      "model_identity_caveat": "Verified model settlement means the provider-reported request-start model hash matched the route-time catalog snapshot and settlement receipt. It does not provide hardware attestation, runtime binary attestation, private prompts, malicious-output prevention, or detection of a provider falsifying its own loaded-model hash measurement.",
      "settlement_integrity": {
        "schema_version": "buyer_settlement_integrity_disclosure_v1",
        "receipt_binding": "Settlement-integrity labels are receipt-bound for covered paid entrypoints while verified-model settlement is in enforce mode: a settlement-capable receipt must match the route-time catalog snapshot before buyer debit or provider settlement can finalize. In observe mode, this label is disclosure-only and does not change buyer debit or provider payout.",
        "compute_integrity": "Compute integrity is a sampled, overt distribution-drift gate with observe, warn-only, and enforce-mode logic; buyer-visible compute-integrity settlement effect remains unavailable until live policy activation, conformance reconciliation, and production verification explicitly make it available.",
        "claim_limit": "Do not describe settlement-integrity labels as proof of honest computation, hardware integrity, binary integrity, private inference, or malicious-provider resistance."
      },
      "observe_mode": "Observe mode may record receipt and model-hash diagnostics, but it cannot claim verified model integrity and it does not change buyer debit or provider payout.",
      "enforce_mode": "Enforce mode may settle only covered paid entrypoints listed in this disclosure whose settlement-capable receipt reaches verified finality; mixed pools are not described as fully verified.",
      "pending_reservation": "Pending means quota or balance can remain reserved while receipt verification is incomplete. Non-verified terminal outcomes release or refund that reservation.",
      "outcomes": {
        "pending": "pending: receipt verification is still incomplete and the reservation is not final usage.",
        "verified": "verified: a settlement-capable receipt matched the route-time catalog snapshot and can finalize buyer debit and provider settlement.",
        "quarantined": "quarantined: not charged because model-integrity or receipt verification failed; this is not labeled as buyer fault.",
        "zero_settled": "zero_settled: not charged because no billable verified work was produced; this is not labeled as buyer fault."
      },
      "partial_charge": "Buyer cancel, gateway timeout, provider error, or upstream disconnect can create a partial charge only when a settlement-capable receipt binds the delivered output prefix and partial usage.",
      "streaming_failover": "Streaming failover is transparent only before response bytes are committed. After the first buyer-visible SSE event, a provider disconnect terminates the stream with provider_disconnected and the buyer may retry as a new request. That retry is a separate billable request with its own reservation and settlement; cross-request overlapping output is not deduplicated. Settlement remains limited to delivered, receipt-verified output prefixes and must not double-charge overlapping output if a future resume or failover protocol spans multiple provider attempts; verified here means receipt-bound under the provider-reported-hash caveat above.",
      "buyer_receipt_status": "Buyer receipt and status surfaces expose pending, verified, quarantined, and zero_settled labels without raw prompts or raw outputs."
    },
    "compute_integrity": {
      "schema_version": "buyer_compute_integrity_disclosure_v1",
      "current_status": "unavailable",
      "current_mode": "unavailable",
      "status_source": "live_telemetry_unavailable",
      "live_telemetry_available": false,
      "settlement_effect": "not_evaluated",
      "labels": {
        "unavailable": "no live sanitized telemetry currently backs buyer-visible per-model compute-integrity status",
        "observing": "live telemetry is sampled/overt observation only and does not affect settlement",
        "warn_only": "live telemetry reports warn readiness without blocking paid admission",
        "enforcing": "policy-backed live telemetry may affect covered verified-model settlement and admission gates",
        "quarantined": "live telemetry/adjudication marked compute drift or a related adverse state",
        "blocked": "covered paid admission is blocked for the affected compute-integrity scope",
        "stale_expired": "previous live telemetry is stale or expired and needs fresh evidence"
      },
      "disclosure": "Compute integrity is sampled/overt distribution-drift readiness telemetry against approved references. It is unavailable here until live sanitized telemetry backs the per-model status. It is not proof of honest computation, hardware integrity, runtime binary integrity, private inference, or malicious-provider resistance."
    },
    "sticky_affinity": {
      "enabled": false,
      "ttl_seconds": 0,
      "description": "Sticky affinity is disabled; related requests are not preferentially routed to the same provider."
    }
  },
  "data": [
    {
      "id": "mlx-community/Qwen2.5-7B-Instruct-4bit",
      "object": "model",
      "created": 1710000000,
      "owned_by": "macprovider",
      "provider_count": 3,
      "total_slots": 5,
      "max_context_tokens": 8192,
      "compute_integrity": {
        "schema_version": "buyer_compute_integrity_status_v1",
        "status": "unavailable",
        "mode": "unavailable",
        "settlement_effect": "not_evaluated",
        "live_telemetry_available": false,
        "reason": "live_status_source_unavailable",
        "disclosure": "Compute integrity is an overt distribution-drift readiness signal against approved references. It is not cryptographic proof of honest computation, not hardware integrity, not runtime binary integrity, and not covert attestation. Per-model buyer status is unavailable until live sanitized telemetry is wired; this field is not derived from static specification text or package availability."
      },
      "degraded": false
    }
  ]
}
```

The gateway MUST aggregate providers by case-insensitive model identifier.

The gateway MUST preserve the canonical model ID spelling returned by the coordinator.

The `id` field returned by `/v1/models` reflects the model identifier as advertised by the serving provider binary. `/v1/models` may also expose catalog-known hash status and settlement-enforced receipt matching for covered enforce-mode traffic. Buyers SHOULD treat `id` as provider-reported and SHOULD NOT treat catalog or settlement fields as hardware attestation, runtime binary attestation, malicious-output prevention, private inference, or detection of a provider falsifying its own loaded-model hash measurement.

Each model entry MUST include `compute_integrity`. Until live sanitized compute-integrity telemetry backs the buyer models surface, implementations MUST return `status: "unavailable"`, `mode: "unavailable"`, `live_telemetry_available: false`, and `settlement_effect: "not_evaluated"`. Implementations MUST NOT derive observing, warn-only, enforcing, quarantined, blocked, stale, or expired buyer-visible status from static SPEC text, package availability, binary presence, or configured intent alone. When a future live source is wired, labels MUST preserve the distinction between sampled/overt observation, warn-only telemetry, enforcement that can affect covered verified-model settlement and admission gates, quarantined/blocked states, and stale/expired evidence.

Gateways MUST allowlist public model-entry fields and MUST replace upstream per-model `compute_integrity` with the gateway-approved unavailable object until a trusted live status source exists. A coordinator or cached snapshot MUST NOT be able to inject provider identifiers, raw prompt/output material, false live-telemetry flags, enforcement labels, or prohibited proof/attestation/private-inference claims into buyer-visible model entries.

The gateway MUST tolerate `/` and `\/` escaped model IDs.

The gateway MUST NOT return individual provider rows.

The gateway MUST NOT forward or synthesize:

- `provider_id`
- `assigned_id`
- hostname
- IP address
- endpoint URL
- geographic location
- RAM GB
- CPU details
- operator identity

#### 5.3.1 Tier 1 disclosure surface: `/v1/models` extension

The `/v1/models` response MUST include a top-level field:

`tier1_disclosure.version` is the Tier 1 trust-posture marker, not a complete
disclosure schema version. Additive disclosure sub-objects with independent
compatibility requirements MUST carry their own schema/version fields.

```json
"tier1_disclosure": {
  "version": "v0.8",
  "plaintext_to_provider": true,
  "model_identity": "provider_reported",
  "hardware_attestation": "none",
  "tier2_milestone": "future",
  "model_verification_limit": "v0.4 settlement receipts verify the provider-reported request-start model hash against the route-time catalog snapshot. They do not detect a provider falsifying its own loaded-model hash measurement.",
  "verified_model_settlement": {
    "included_paid_entrypoints": ["POST /v1/chat/completions"],
    "excluded_paid_entrypoints": [
      "legacy direct provider tunnels and the coordinator buyer listener that bypass the gateway paid ledger, unless those paths are separately disabled or migrated behind the gateway paid ledger"
    ],
    "model_identity": "/v1/models distinguishes provider-reported model IDs from catalog-known hash status and settlement-enforced receipt matching. Settlement enforcement applies only to included paid entrypoints in enforce mode after a receipt matches the route-time catalog snapshot; excluded legacy/direct paths are described separately.",
    "model_identity_caveat": "Verified model settlement means the provider-reported request-start model hash matched the route-time catalog snapshot and settlement receipt. It does not provide hardware attestation, runtime binary attestation, private prompts, malicious-output prevention, or detection of a provider falsifying its own loaded-model hash measurement.",
    "settlement_integrity": {
      "schema_version": "buyer_settlement_integrity_disclosure_v1",
      "receipt_binding": "Settlement-integrity labels are receipt-bound for covered paid entrypoints while verified-model settlement is in enforce mode: a settlement-capable receipt must match the route-time catalog snapshot before buyer debit or provider settlement can finalize. In observe mode, this label is disclosure-only and does not change buyer debit or provider payout.",
      "compute_integrity": "Compute integrity is a sampled, overt distribution-drift gate with observe, warn-only, and enforce-mode logic; buyer-visible compute-integrity settlement effect remains unavailable until live policy activation, conformance reconciliation, and production verification explicitly make it available.",
      "claim_limit": "Do not describe settlement-integrity labels as proof of honest computation, hardware integrity, binary integrity, private inference, or malicious-provider resistance."
    },
    "observe_mode": "Observe mode may record receipt and model-hash diagnostics, but it cannot claim verified model integrity and it does not change buyer debit or provider payout.",
    "enforce_mode": "Enforce mode may settle only covered paid entrypoints listed in this disclosure whose settlement-capable receipt reaches verified finality; mixed pools are not described as fully verified.",
    "pending_reservation": "Pending means quota or balance can remain reserved while receipt verification is incomplete. Non-verified terminal outcomes release or refund that reservation.",
    "outcomes": {
      "pending": "pending: receipt verification is still incomplete and the reservation is not final usage.",
      "verified": "verified: a settlement-capable receipt matched the route-time catalog snapshot and can finalize buyer debit and provider settlement.",
      "quarantined": "quarantined: not charged because model-integrity or receipt verification failed; this is not labeled as buyer fault.",
      "zero_settled": "zero_settled: not charged because no billable verified work was produced; this is not labeled as buyer fault."
    },
    "partial_charge": "Buyer cancel, gateway timeout, provider error, or upstream disconnect can create a partial charge only when a settlement-capable receipt binds the delivered output prefix and partial usage.",
    "streaming_failover": "Streaming failover is transparent only before response bytes are committed. After the first buyer-visible SSE event, a provider disconnect terminates the stream with provider_disconnected and the buyer may retry as a new request. That retry is a separate billable request with its own reservation and settlement; cross-request overlapping output is not deduplicated. Settlement remains limited to delivered, receipt-verified output prefixes and must not double-charge overlapping output if a future resume or failover protocol spans multiple provider attempts; verified here means receipt-bound under the provider-reported-hash caveat above.",
    "buyer_receipt_status": "Buyer receipt and status surfaces expose pending, verified, quarantined, and zero_settled labels without raw prompts or raw outputs."
  },
  "compute_integrity": {
    "schema_version": "buyer_compute_integrity_disclosure_v1",
    "current_status": "unavailable",
    "current_mode": "unavailable",
    "status_source": "live_telemetry_unavailable",
    "live_telemetry_available": false,
    "settlement_effect": "not_evaluated",
    "labels": {
      "unavailable": "no live sanitized telemetry currently backs buyer-visible per-model compute-integrity status",
      "observing": "live telemetry is sampled/overt observation only and does not affect settlement",
      "warn_only": "live telemetry reports warn readiness without blocking paid admission",
      "enforcing": "policy-backed live telemetry may affect covered verified-model settlement and admission gates",
      "quarantined": "live telemetry/adjudication marked compute drift or a related adverse state",
      "blocked": "covered paid admission is blocked for the affected compute-integrity scope",
      "stale_expired": "previous live telemetry is stale or expired and needs fresh evidence"
    },
    "disclosure": "Compute integrity is sampled/overt distribution-drift readiness telemetry against approved references. It is unavailable here until live sanitized telemetry backs the per-model status. It is not proof of honest computation, hardware integrity, runtime binary integrity, private inference, or malicious-provider resistance."
  },
  "sticky_affinity": {
    "enabled": false,
    "ttl_seconds": 0,
    "description": "Sticky affinity is disabled; related requests are not preferentially routed to the same provider."
  },
  "prefix_cache": {
    "enabled": true,
    "description": "Authenticated non-demo chat completions may let the serving Mac reuse an encrypted provider-local KV cache under an opaque HMAC conversation identifier. Reuse remains bounded by the conversation-cache TTL (12 hours by default); encrypted files are cleanup-bounded by the configured retention (12 hours by default) and cleanup does not extend reuse. Older provider versions may use up to 3 days for both. The identifier does not pin routing or reveal your account id to the provider. DELETE /v1/sticky durably revokes registered cache scopes; its response remains pending while a disconnected provider or coordinator restart delays provider acknowledgement. GET /v1/sticky reports whether acknowledgements remain pending without starting another revocation."
  }
}
```

Buyers consuming this field SHOULD display its content in human-readable form before sending sensitive prompts.

Gateway implementations MUST set this field automatically.

Operator override is forbidden; there MUST be no config opt-out.

The `compute_integrity` sub-object MUST be present in `tier1_disclosure`. Its label glossary MUST distinguish `unavailable`, `observing`, `warn_only`, `enforcing`, `quarantined`, `blocked`, and `stale_expired` states. Until a live sanitized telemetry source backs per-model buyer status, `current_status` and `current_mode` MUST be `unavailable`, `status_source` MUST be `live_telemetry_unavailable`, `live_telemetry_available` MUST be `false`, and `settlement_effect` MUST be `not_evaluated`. The disclosure MUST describe compute integrity as sampled/overt distribution-drift readiness telemetry and MUST NOT claim proof of honest computation, hardware integrity, runtime binary integrity, private inference, or malicious-provider resistance.

Gateway-owned disclosure and per-model status values are authoritative for this unavailable phase. The gateway MUST overwrite hostile, stale, or same-named upstream fields rather than forwarding them verbatim.

The `sticky_affinity` sub-object MUST be present. When `routing.sticky_enabled: false`, implementations MUST return `enabled: false`, `ttl_seconds: 0`, and a description that states no sticky routing is active. When `routing.sticky_enabled: true`, implementations MUST return `enabled: true`, `ttl_seconds` equal to the coordinator's effective SPEC-004 v0.2 `routing.sticky_ttl_s`, and this plain-language privacy tradeoff in substantively equivalent form: "Related requests with the same conversation tag are preferentially routed to one provider for up to this many seconds, so that provider can observe and correlate more of your traffic than under default routing."

The `prefix_cache` sub-object MUST be present. Implementations MUST return `enabled: true` and a description in substantively equivalent form to §1.6 property 12: authenticated non-demo chat forwards an opaque HMAC conversation identifier to the serving Mac for KV reuse; this does not pin routing; the provider cannot recover `account_id`; `DELETE /v1/sticky` does not clear that Mac-local cache.

**(v0.9.28 — SPEC-024 FR-CI10a item (i) closed for auto-prefix traffic.)** The
shipped `prefix_cache` disclosure states that the provider **receives** the
derived opaque identifier and **retains** it under the provider TTL that
`DELETE /v1/sticky` does not clear. **Residual (ii):** when sticky affinity is
later enabled, a sticky-path `conv:` key MAY still reach more than one provider
over a conversation's life (cross-provider linkability). That residual remains
tracked; it is not opened by auto-prefix keys, which travel
`X-MacProvider-Internal-Conv-Cache` and do not pin routing.

### 5.3.2 `GET /v1/openrouter/models`

`GET /v1/openrouter/models` is the OpenRouter ingest document. It is **additive**. Public `GET /v1/models` MUST remain the sanitized OpenAI list with `tier1_disclosure` / `compute_integrity`.

Authentication: unauthenticated. Subject to `kill_switch.all_public_api` like other public APIs. `/v1/status` stays carved out; this path is not.

Response status:

- `200` when the gateway can project from live pool state plus complete, positive coordinator rate-card rows for every paid row it will publish.
- `502` / `503` when coordinator pool or rate-card inputs are unavailable. The document MUST NOT invent `is_ready: true`.

Document shape (schema 2.4):

```json
{
  "data": [
    {
      "schema_version": "2.4",
      "id": "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2",
      "name": "GLM 5.3 Flash Uncensored (4-bit)",
      "created": 1794182400,
      "quantization": "int4",
      "hugging_face_id": "Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2",
      "input_modalities": [
        {
          "type": "text",
          "supported_inputs": {
            "max_context_length": { "value": 50000, "unit": "token" }
          },
          "pricing": [
            { "type": "prompt", "unit": "token", "cost_usd": "0.0000000135" }
          ],
          "capacity": [
            { "type": "prompt", "unit": "token", "per": "minute", "value": 600 }
          ]
        }
      ],
      "output_modalities": [
        {
          "type": "text",
          "max_length": { "value": 32768, "unit": "token" },
          "streaming": true,
          "supported_parameters": {
            "max_tokens": { "type": "integer", "min": 1, "max": 32768, "unit": "token" },
            "temperature": { "type": "range", "min": 0, "max": 2 },
            "top_p": { "type": "range", "min": 0, "max": 1 },
            "stop": { "type": "array", "max_items": 4 },
            "stream": { "type": "boolean" },
            "tools": { "type": "boolean" },
            "tool_choice": { "type": "enum", "values": ["auto"] },
            "response_format": {
              "type": "object",
              "properties": {
                "type": { "type": "enum", "values": ["text", "json_object", "json_schema"] },
                "json_schema": { "type": "unknown" }
              }
            },
            "structured_outputs": { "type": "boolean" }
          },
          "pricing": [
            { "type": "completion", "unit": "token", "cost_usd": "0.000000027" }
          ],
          "capacity": [
            { "type": "completion", "unit": "token", "per": "minute", "value": 600 }
          ]
        }
      ],
      "capacity": [
        { "type": "request", "unit": "request", "per": "minute", "value": 1 },
        { "type": "concurrency", "unit": "request", "value": 1 }
      ],
      "deployment_region": "global-volunteer-fleet",
      "compliance": { "zdr": false },
      "is_ready": true,
      "is_free": false,
      "openrouter": { "slug": "z-ai/glm-5.3-flash-uncensored" }
    }
  ]
}
```

Normative rules:

- (v0.9.88) The document always publishes the gateway's fixed listing set (`Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2` and `aug11/Inkling-2-Mini-oQ4e-mtp-uncensored`, paid, no free alias). It also publishes every other model with a servable context that the coordinator lists on `/v1/models` and that resolves, by the coordinator's model equivalence, to its own positive rate-card row. Each exact id keeps its own row, so no provider can displace another's; a letter-case variant of a fixed row is not listed. A model without one MUST NOT be listed, and MUST NOT be priced at the `default` row. A model nobody serves leaves the document.
- A listing that declares a free alias emits dual rows when that pool id has enough ready-slot capacity to split without double-counting: paid id equals the pool `ModelID`; free id is that string plus `-free` with `is_free: true` and `$0` cost. OpenRouter's catalog `:free` suffix is **their** display form, not the wire id.
- `supported_parameters` MUST declare `tools` and `tool_choice` only for a row whose modelID matches a SPEC-018 §3.1 tool-grammar family (v0.9.88; includes `qwen3` and `glm-5`). It MUST declare `response_format` and `structured_outputs` exactly when the coordinator's capability object for the row carries `response_format: true` (v0.9.85). The descriptor shapes are those in the example above; the `tool_choice.values` strings are `auto` plus `none` and/or `required` only when the eligible live capability projection in §5.6 supports them for that model. `named` MUST NOT be added to this string enum: named selection uses the function object defined by SPEC-018 §3.11. Rows outside the SPEC-018 family MUST omit `tools` and `tool_choice`.
- `is_ready` MUST be true only when that pool id currently has at least one free slot on a provider in `ready` state. It MUST be false for a model the coordinator does not list on `/v1/models` (v0.9.88).
- `supported_inputs.max_context_length` (v0.9.54) MUST be the largest `max_context_tokens` granted by a serving provider of that pool id: one in `ready` or `busy` state that the coordinator reports `serving_eligible` on `/poolz` (routing-eligible apart from free slots, SPEC-002 v1.6.17), so a provider that is full still counts. Unavailable and draining providers, providers failing any other routing gate, catalog maxima and RAM-tier defaults of providers not serving MUST NOT raise it. Against a coordinator without `serving_eligible` the gateway uses `routing_eligible`. With no serving provider the row keeps the 8192 placeholder and `is_ready: false`.
- Modality-owned `pricing[].cost_usd` MUST be decimal per-token strings from the live rate card (`credits_per_mtok × usd_per_million_credits / 1e12`). For the fixed set, missing paid catalog keys, non-positive paid rates, and non-positive/non-finite USD conversion inputs MUST fail the document projection instead of emitting a paid `$0` row. Free rows MUST be `"0"`.
- A row with ready slots MUST declare root capacity: conservative request/minute and concurrency limits from live ready slots, and text modalities MUST declare prompt/completion token-per-minute capacity using a conservative generated-token filing cap rather than the maximum output length. Until the gateway carries coordinator per-provider throughput estimates into this projection, that filing cap is 10 generated tokens/second per ready slot. If multiple rows route to the same backing pool, their advertised per-row capacity MUST be split so the rows do not imply independent full-pool capacity.
- `deployment_region` MUST be an honest volunteer-fleet descriptor. `datacenters` MUST be omitted unless the gateway has operator-verified country/region provenance for the live fleet. Neither field may invent a cloud datacenter region such as `us-east-1` or an unsupported country claim.
- `compliance.zdr` MUST be `false`. Prompts are plaintext on provider Macs.
- `openrouter.slug` MUST name the OpenRouter catalog slug for the row, not echo a Malibu pool id. A row outside the fixed set omits `openrouter` and `quantization`.
- The document MUST include one paid row for every listing in the set whose catalog key has a complete positive coordinator rate-card row; a missing or non-positive row fails the projection. Warm-provider count is not a listing gate. Rows with no current ready providers remain listed with `is_ready: false` and MUST omit `capacity` (v0.9.88): schema 2.4 rejects a zero value. The document MUST NOT invent `is_ready: true`.
- The document MUST NOT include legacy fields (`architecture`, `context_length`, root `cost_usd`, flat `supported_sampling_parameters`, `supported_features`, or `capacity_tpm`) and MUST NOT include `compute_integrity`, `tier1_disclosure`, provider ids, hostnames, or IPs.
- Gateway sanitizer for `/v1/models` MUST NOT run on this path.

### 5.4 `POST /v1/chat/completions`

For SSE Chat Completions, every content, reasoning and tool-call delta for a
choice MUST precede that choice's `finish_reason` chunk. A choice that emitted
tool calls MUST finish with `finish_reason: "tool_calls"`. The gateway MUST
hold terminal choices until upstream completion so late deltas can be emitted
before the finish chunk without buffering the complete answer. If a malformed
stream cannot be reordered safely within its bounds, the gateway MUST emit an
explicit stream error; it MUST NOT silently discard the delta or claim success.
Usage-only chunks may follow a finish chunk, before `[DONE]`.

For `/v1/responses`, output deltas MUST precede the corresponding
`response.output_item.done`; `response.completed` MUST follow all output items
and be the final successful event. Data received after the upstream terminal
marker MUST NOT generate additional successful output events.

`POST /v1/chat/completions` is the primary OpenAI-compatible inference endpoint.

Authentication:

- Bearer token required for normal API traffic.
- Demo traffic MAY omit bearer token only when it includes a valid `X-Demo-Token` from the front door and passes demo quota checks.

Required request fields:

- `model`
- `messages`

Supported request fields:

- `model`
- `messages`
- `max_tokens`
- `temperature`
- `top_p`
- `top_k` (native Chat Completions sampling extension below)
- `repetition_penalty` (native Chat Completions sampling extension below)
- `n`
- `stream`
- `stream_options`
- `stop`
- `presence_penalty`
- `frequency_penalty`
- `seed`
- `user`
- `response_format`
- `logprobs`
- `tools` (SPEC-018)
- `tool_choice` (selection-preserving behavior below)

For native MLX Chat Completions, `top_k` MUST be an integer in
`0...2147483647`; omission, null and zero disable its filter. K greater than
or equal to the loaded vocabulary size leaves all vocabulary entries eligible.
`repetition_penalty` MUST be a positive finite JSON number representable as a
positive finite Float; omission, null and one leave logits unchanged. Booleans,
strings, fractional K, negative K and nonpositive/nonfinite penalties MUST be
rejected with the ordinary invalid-request envelope, not silently ignored.
These fields do not expand Messages/Anthropic endpoint support.

The serial sampler MUST apply the sign-aware repetition factor to raw logits
for tokens in the last20 entries of the complete prepared prompt plus sampled
tokens: multiply negative logits by the factor and divide nonnegative logits
by it. History MUST be request-local and identical on cold and prefix-reused
requests, including locally chunked and recurrent-prefilled requests. Repeated
token occurrences MUST NOT compound the penalty within one sampling step.
If applying the factor to a finite logit overflows its output dtype, saturate
that result to the same-sign finite dtype bound; do not introduce infinity or
NaN into log-softmax. Existing nonfinite mask entries remain unchanged.
After log-softmax, apply top-p, then top-k, then temperature sampling, matching
the pinned native sampler. The20-token history is this provider's explicit
contract, not a claim that Qwen's model card prescribes that window.

A route unable to represent an active control MUST use its existing supported
serial fallback or reject explicitly; it MUST NOT drop that control to batch
or speculate. Exact-model client defaults are setup policy (SPEC-025), not
hidden generation defaults. Requests omitting these fields keep their current
behavior. This amendment extends the existing authenticated chat entrypoint
contract (SPEC-006-R001); it does not claim model tool-use qualification.

**SPEC-006-R021 — Selection-preserving dispatch and capability projection.**
The gateway and coordinator MUST preserve the selected mode after translating
its endpoint-specific representation. `required` and a named function MUST
NOT be rewritten to `auto`, nor retried on an incompatible provider or runtime.
Chat Completions uses the SPEC-018 §3.11 shapes; Responses function selection
is translated to that same named function object. Messages maps
`tool_choice.type:"auto"` to `auto`, `"none"` to `none`, `"any"` to
`required`, and `{"type":"tool","name":"NAME"}` to the named function.
The existing Messages feature flag is unchanged. Cleartext requests across
all three endpoints use the same routing and provider guarantees, including
when `stream:true`. Relay-blind/encrypted envelopes do not negotiate these
explicit modes; SPEC-018 §3.11 excludes them from the capability claim, and
the coordinator cannot infer hidden selections in legacy ciphertext.

SPEC-018-R006 owns the support matrix, strict tool-schema subset, complete
output validation, serial/parallel cardinality and full generated-output
holdback, including the explicit 1–16,384-token completion budget and finite
`2^53 - 1` numeric-magnitude domain for required/named modes. The coordinator
MUST enforce the same request bounds before dispatch and dispatch non-auto
requests only to a provider
whose capability matches the resolved model identity, runtime and mode.
A capability for another model, a family match, a legacy provider without a
claim, or an external runtime's OpenAI-compatible API MUST NOT establish
support. The provider MUST recheck against its actual loaded model/runtime
before inference. Unsupported requests fail explicitly before generation
with HTTP 400
`unsupported_tool_choice`. Malformed selection syntax or an unavailable named
function at the coordinator boundary is HTTP 400 `invalid_tool_choice`;
unsupported/malformed guaranteed parameter schemas are HTTP 400
`unsupported_tool_schema`. The provider-local boundary uses
`unsupported_tool_choice` for unavailable names and unsupported selection
syntax. Invalid generated output is a distinct
`tool_selection_validation_failed` failure, never a successful prose fallback or repaired call. Provider-local
native serving applies the same provider checks; external loopback adapters
reject non-auto selections until an enforcement implementation exists.

Buyer status and OpenRouter capability fields are discovery hints; routing
rechecks support for every request. They MUST NOT promise a successful model
generation, released-provider acceptance or live qualification. Missing claims
preserve legacy `auto` behavior, without adding any non-auto guarantee.

`n` is accepted for OpenAI SDK compatibility and MUST be 1 in v1. Values greater than 1 MUST be rejected with HTTP 400, `type: "invalid_request_error"`, and `code: "n_must_be_1"`.

`presence_penalty` and `frequency_penalty` are accepted for OpenAI SDK compatibility only when omitted or set to `0.0`. Valid non-zero values within the legacy `-2.0` to `2.0` range MUST be rejected for plaintext requests before provider dispatch with HTTP 400, `type: "invalid_request_error"`, `code: "unsupported_sampling_penalty"`, and `param` set to the rejected field name. Relay-blind encrypted envelopes cannot be inspected by the coordinator before dispatch; providers MUST reject the same non-zero plaintext after decryption but before generation or billing, and coordinators MUST surface that validation evidence as non-retryable HTTP 400 with `code: "unsupported_sampling_penalty"`. Malformed or out-of-range values remain `invalid_request`. This avoids charging buyers for a sampling control the native MLX provider runtime does not apply in all serving paths.

`stream_options` MUST be accepted and forwarded to the provider. When `stream_options.include_usage = true`, the final SSE chunk MUST include a `usage` field so OpenAI SDK streaming token accounting works. `stream_options.include_usage = false` MUST be tolerated and MAY be ignored if the provider always emits usage.

Completion `usage` MUST include OpenAI `prompt_tokens_details.cached_tokens` (observed provider prefix reuse, including auto-prefix ConversationCache hits) and the billing-aligned flat `cached_prompt_tokens` field per SPEC-024 §8. For a valid first-attempt sticky hit or authenticated auto-prefix ConversationCache hit, both fields carry the accepted reused-token count. A valid observed count MAY still differ from the flat field only when SPEC-024 billing eligibility rejects it (for example a retry or unmarked non-hit report, which surfaces zero rather than an untrusted discount).

Wholesale partner accounts MUST always receive a final stream `usage` chunk even when `stream_options.include_usage` is omitted. If the provider stream omitted usage, the gateway MUST inject a gateway-estimated usage chunk before `[DONE]`. Public accounts are unchanged.

Wholesale partner streams MUST also receive gateway-only SSE comment keepalives (`: keepalive`) on an idle interval. SPEC-001 FR-5 provider-binary keepalives are unchanged. (v0.9.68) Every other streaming buyer receives them too, starting one interval after the stream opens (SPEC-006-R026).

The free SKU wire id `mlx-community/Llama-3.2-3B-Instruct-4bit-free` MUST route to the same pool as `mlx-community/Llama-3.2-3B-Instruct-4bit`. Coordinator `NormalizeModelKey` MUST strip a trailing `-free` before other quantization suffixes. `request_log.model` MUST retain the original buyer string so SPEC-005 D1a can split $0 vs paid.

`user` is accepted as opaque diagnostics, stored in usage events, and MUST NOT be exposed in buyer-visible responses.

`logprobs` is accepted syntactically and forwarded to the provider as part of the request body. SPEC-001 v1.2.2 § 6.4 specifies unknown-field tolerance, so the provider MAY ignore unknown OpenAI-compatible fields including `logprobs`. Behavior is model-dependent; the gateway MUST NOT enforce `logprobs`-specific semantics.

Inbound tool-call identifiers that OpenAI-compatible clients actually send (short `call_*` IDs, namespaced IDs such as `ns.bash:0`, Anthropic `toolu_*` IDs, hyphenated UUIDs) do not match SPEC-018 AC-31. Before forwarding to the coordinator, the gateway MUST rewrite those non-empty IDs to a deterministic `call_[a-f0-9]{32}` form so assistant `tool_calls[].id` and matching `role:"tool".tool_call_id` stay paired. IDs that already match `^call_[A-Za-z0-9]{16,64}$` MUST be forwarded unchanged. Empty or missing IDs remain coordinator-rejected as `invalid_tool_call_id`. Coordinator and provider validation stay SPEC-018-strict on the rewritten body.

For `system` and `user` messages, `content` MAY be a non-empty JSON string
or a text-only structured content array such as
`[{"type":"text","text":"hello"}]`. The buyer boundary MUST normalize
text-only arrays into a single string before provider dispatch. Image-bearing
Chat Completions follow §5.4.5; every other non-text content shape MUST be
rejected explicitly before inference. Text-only validation MUST NOT be relaxed
for unsupported models, roles or endpoints.

Gateway request caps:

- `max_tokens` MUST be capped at `limits.max_tokens_per_request`, default 32768. The cap bounds generated output tokens only (prompt plus output stays bounded by the provider context window); reasoning models spend part of the budget before the visible answer, so 4096 truncated real work.
- (v0.9.73) A model with a `limits.model_max_output_tokens` entry MUST be capped at that value instead, on Chat Completions `max_tokens`, Responses `max_output_tokens` and `/v1/messages` `max_tokens` alike. Entry keys MUST match request model ids by the coordinator's model equivalence (`NormalizeModelKey`), so the catalog id, its OpenRouter slug and its served artifact id resolve to one entry; values MUST be 1..262144, and two keys naming one model MUST fail config validation. A model without an entry MUST keep `limits.max_tokens_per_request`. When `max_tokens` is omitted the resolved budget (reservation, forwarded `X-MacProvider-Internal-Max-Output-Tokens`, stream ceiling) MUST stay `limits.max_tokens_per_request`, or the model limit when lower. The quota reservation and the #760 stream ceiling MUST be derived from the accepted `max_tokens`, so a larger accepted value reserves and allows proportionally more, up to `timeouts.stream_ceiling_max_seconds`.
- Demo `max_tokens` SHOULD be further capped by `demo.max_tokens_per_request`, default 512.
- (v0.9.84) On a plaintext request, a `max_tokens` (Responses `max_output_tokens`) above the cap that applies to the request MUST be clamped to that cap, not refused. Relay-blind envelopes keep refusing a value above the cap. The clamped value is the accepted `max_tokens` for the reservation, the forwarded `X-MacProvider-Internal-Max-Output-Tokens`, the #760 stream ceiling and the usage bounds; the request body is forwarded unchanged. A negative value MUST receive `400` `max_tokens_exceeded`.
- (v0.9.96) For a model with a `limits.model_shared_concurrency` entry, accounts outside `exempt_account_ids` MUST together hold at most `max_in_flight` requests in flight, on every inference route (hosted swarm seats, demo and relay-blind requests included). Listed accounts are not counted. Keys match as for `limits.model_max_output_tokens`. A request over the limit waits up to 10 seconds, before any quota reservation, then MUST receive the §7.8 capacity `429` `no_provider_available` with `Retry-After`. A hosted swarm seat instead keeps waiting until its own request time limit, and MUST rejoin the back of the queue every 10 seconds. An account's waiting and running requests on the model together MUST NOT exceed its concurrency limit; a request above it MUST receive the account concurrency `429` at once. A limited model MUST NOT be a member of a coordinator `routing.model_classes` entry, because a class name is not limited. A request holds its place until its response, streamed or not, has ended.

The gateway MUST match model IDs ASCII case-insensitively when interpreting coordinator availability.

### 5.4.5 Native inline-image Chat Completions

**SPEC-006-R022.** The first native image profile is `qwen2vl-inline-v1`, using
`mlx-community/Qwen2-VL-2B-Instruct-4bit` at revision
`01af461cdb9574acc09084a0ef94e216e142b085` with the existing pinned MLX runtime
and `Qwen2VLProcessor`. Its local artifact identity includes weights, model
configuration, image processor, tokenizer and chat template. The loader MUST
verify those bytes before creating a VLM container and keep the processor,
weights and template in the same immutable request-handle generation through
replacement. A model label, parser support or text-only qualification MUST
NOT establish image qualification.

1. **Endpoints and content.** Provider-local and plaintext buyer
   `POST /v1/chat/completions` support streaming and non-streaming images.
   User messages may contain ordered `text` and `image_url` parts; image-only
   user input is valid. Text/image interleaving, message order and image order
   MUST reach the native vision processor without a text projection. System
   and assistant messages remain text-only. Audio, video, image tool results,
   remote URLs, Responses and Messages media, encrypted media, and combinations
   with tool calls or structured output are unsupported and MUST fail before
   generation. Existing text-only tool selection is unchanged.
2. **Immutable bounded media.** Only `data:image/png;base64,` and
   `data:image/jpeg;base64,` with strict canonical base64 are accepted. The raw
   JSON body remains at most 4 MiB.
   Every native request body MUST reject duplicate JSON members and nesting
   deeper than 128 before ordinary JSON decoding, including bodies whose
   duplicate members would conceal an image as text-only content.
   At most two images are accepted per request;
   compressed decoded bytes are at most 1 MiB per image and 2 MiB aggregate;
   each axis is at most 2048 pixels and aggregate decoded pixels at most
   4,194,304. Headers and dimensions MUST be validated before pixel allocation;
   malformed/truncated images, MIME/format mismatches and animation/multiple
   frames are rejected. PNG `iCCP`, `zTXt` and `iTXt` ancillary chunks are
   unsupported to prevent metadata decompression before pixel bounds apply;
   PNG IHDR dimensions MUST be checked before ImageIO metadata parsing.
   Native decode MUST remain within these bounds. Before processor input, axes
   smaller than 28 pixels are deterministically expanded to 28 within the
   existing pixel budget. No
   network fetch occurs. `detail` is absent, null or `auto`; other values are
   unsupported. Errors and logs MUST NOT include image bytes or request text.
3. **Routing and qualification.** SPEC-001 image capability is an implementation
   assertion bound to the current artifact and runtime, not qualification.
   The coordinator MUST additionally match an operator-reviewed qualification
   tuple for that exact profile, artifact, processor and runtime, and exact
   provider ID, binary version, hardware chip, RAM, context limit and concurrency. Qualification
   records identify acceptance evidence; they MUST NOT be invented from a name
   or provider count. Missing qualification/capability fails closed. Filtering
   applies to initial selection, pinned routes, queued/reconnected sessions,
   retry and immediately before dispatch. A text-only provider MUST never be
   selected for images. Model replacement or omitted/mismatched capability
   withdraws eligibility. No new trust tier, catalog admission or settlement
   authority is granted. Qualification is deployment state, with no calendar
   expiry. Hardware qualification and approved released-provider buyer
   acceptance remain separate post-merge gates. Buyer
   `vision_capacity_unavailable` is a retryable 503. Unsupported content/media
   (`unsupported_content_shape`, `unsupported_media`), malformed inline input
   and per-image encoded-byte overflow (`invalid_image_input`) are non-retryable
   400 errors. Image count, dimension and aggregate-limit failures
   (`image_input_too_large`) are non-retryable 413 errors.
4. **Execution and resources.** Native generation MUST pass the processor's
   complete `LMInput`, including visual tensors, to the model. Image requests
   MUST NOT enter text-only prefix/conversation/disk caches, continuous batching,
   paged KV, speculative decoding or MTP. Existing scheduling, cancellation,
   disconnect handling and request-handle ownership MUST bound work and release
   resources. This profile uses unquantized KV, a fixed 512-token prefill step
   and the standard rotating KV policy, independent of text-serving overrides.
   Actual processor-expanded prompt positions count as prompt tokens;
   cached prompt tokens are zero. Image base64 bytes are never text tokens.
5. **Accounting and receipts.** Gateway reservations and coordinator routing
   bounds use 1024 positions per image (the processor is capped at 512 visual
   positions per image, plus template delimiters) plus the existing text
   estimates over a media-free accounting projection. This projection MUST NOT
   replace the forwarded request, receipt input or idempotency body. Reported
   native usage is the processor-expanded input count plus generated tokens,
   under the existing SPEC-005 caps and SPEC-022 settlement rules. SPEC-015
   §4.3.1 binds the exact ordered content and immutable data URLs; neither
   decoding/re-encoding nor URL refetch may change what inference consumes.
   Existing receipt schema, route identity, billing rates and privacy contracts
   remain unchanged. Input images MUST NOT enter diagnostics or durable caches.
6. **Acceptance.** Paired fixtures with identical questions and different
   images MUST produce image-dependent answers through the real native
   processor, locally and through the gateway. Acceptance also covers image-only
   and interleaved multiple-image input, stream/non-stream, cancellation,
   disconnect, repetition, replacement, hostile image bounds, exact capability
   selection, receipt binding and unchanged text/tool behavior. CI mocks do not
   substitute for Studio or approved released-provider live acceptance.

### 5.4a `POST /v1/messages` experimental facade

`POST /v1/messages` is a default-off Anthropic Messages compatibility facade.
It MUST be mounted only when `features.anthropic_messages_enabled` is true. It
MUST NOT introduce a parallel provider proxy, quota ledger, reservation path,
settlement path, sticky-routing path, cancellation path, or request-id path.
The gateway MUST translate supported requests into the existing
`POST /v1/chat/completions` handler and translate the resulting OpenAI-shaped
response back to Anthropic Message JSON or Anthropic SSE events.

Authentication:

- Bearer token MUST be accepted.
- `X-Api-Key` MUST be accepted as an alias for bearer authentication when
  `Authorization` is absent.
- Browser demo tokens are not part of the `/v1/messages` facade.

Supported Anthropic request fields:

- `model`
- `system` as a string or text-only content blocks
- `messages[]` with user/assistant text blocks
- assistant `tool_use`
- user `tool_result`
- `tools[].input_schema`
- `max_tokens`
- `stream`
- `tool_choice`
- `stop_sequences`
- `temperature`
- `top_p`

Unsupported Anthropic-only features MUST be rejected before reservation or
provider dispatch with an Anthropic-shaped error envelope that still carries
the gateway extension fields `code` and `retryable`. This includes image,
document, or file content blocks; server tools; malformed or unsupported
`tool_result.content[]` blocks; `top_k`; and unknown content-block types.
**v0.9.63:** `Anthropic-Beta` headers, body beta fields and other unknown
top-level keys are accepted and ignored; `thinking` is supported (change log
v0.9.63).

For non-streaming responses, OpenAI chat choices MUST be converted to
Anthropic `message` envelopes with text and `tool_use` content blocks. For
streaming responses, OpenAI SSE chunks MUST be converted to Anthropic
`message_start`, `content_block_*`, `message_delta`, and `message_stop` events.
Tool-call argument deltas MUST be emitted as `input_json_delta` fragments.
When a request supplied `stop_sequences` and the upstream response reports
`finish_reason: "stop"` without a provider `stop_sequence`, the facade SHOULD
infer Anthropic `stop_reason: "stop_sequence"` only from a terminal suffix match
against returned visible text and SHOULD omit that matched suffix from emitted
text. If the upstream provider already stripped the sequence, the matched
sequence is not recoverable from the OpenAI-shaped response and the facade MUST
fall back to `stop_reason: "end_turn"` with `stop_sequence: null`.

The facade's settlement and retry semantics are exactly the underlying chat
completion semantics. Successful translated requests MUST reserve quota,
settle usage, honor sticky conversation headers, propagate cancellation, carry
gateway request IDs, and replay id-less duplicate requests through the same
mechanisms as `POST /v1/chat/completions`. `GET /v1/usage` and `/v1/models`
settlement disclosures MUST include `POST /v1/messages` only when the feature
flag is enabled.

The facade does not certify full Claude Code, Claude Agent SDK, or Anthropic SDK
product compatibility. Compatibility claims MUST be limited to the supported
wire subset above until a live end-to-end smoke explicitly proves a wider
client workflow. Translated `tool_use.id` / `tool_result.tool_use_id` values
are subject to the same SPEC-018 AC-31 rewrite as `POST /v1/chat/completions`
before coordinator validation.

The gateway MUST strip these inbound buyer request headers before forwarding to the coordinator:

- `X-MacProvider-Provider`
- `X-MacProvider-Session`
- any header starting with `X-MacProvider-` that is not on a documented allowlist

The documented buyer request allowlist is:

- `X-MacProvider-Conversation`, consumed only by the gateway for sticky conversation-key derivation.
- `X-MacProvider-Retry`, if SPEC-004 retry exposure is enabled by the operator.

Stripping MUST occur **before authentication** so a malicious buyer cannot influence provider selection or any pre-forwarding decision (auth, rate-limit, routing) by header injection. The gateway MUST emit an audit event at WARN level when a buyer-supplied `X-MacProvider-Internal-Conv` is observed and stripped; attempted injection is a high-signal security event. `X-MacProvider-Conversation` MUST NOT be forwarded to the coordinator as a buyer header; it is gateway input only.

The gateway MAY emit an audit event when an inbound request carried these headers.

The gateway MUST forward the request to the selected coordinator backend without adding buyer-visible provider preference headers. When `routing.sticky_enabled: true` and the request includes a valid `X-MacProvider-Conversation` value, the gateway MUST derive `routing_internal.conversation_key` per § 1.3 and transport it on the gateway-to-coordinator hop using `X-MacProvider-Internal-Conv: conv:<opaque-id>`. **(v0.9.28:)** Authenticated non-demo chat completions (including translated `/v1/messages` and `/v1/responses` bodies) MUST also forward a prefix-cache `X-MacProvider-Internal-Conv-Cache` when no sticky key was derived — the auto-prefix key is computed from messages through the first user turn (§ 5.4.1, SPEC-006-R012) and uses the same HMAC as § 1.3. Demo traffic MUST NOT receive a key.

`X-MacProvider-Internal-Conv` is an internal deployment header, not a buyer API header. The coordinator's externally reachable nginx vhost, proxy layer, or equivalent edge boundary MUST strip `X-MacProvider-Internal-Conv` and any other `X-MacProvider-Internal-*` header from every path that could be reached outside the gateway. The coordinator MUST treat `X-MacProvider-Internal-Conv` as valid only on authenticated or network-restricted gateway-originated traffic; it MUST NEVER accept this header from direct buyer traffic. A deployment where buyer-reachable requests can supply or preserve this header is non-compliant with SPEC-006 v0.8 and SPEC-004 v0.2.

The gateway MUST NOT expose coordinator route headers to the buyer.

The gateway MUST strip these upstream coordinator response headers before returning to the buyer:

- `X-MacProvider-Provider`
- `X-MacProvider-Route`
- `X-MacProvider-Session`
- `X-Provider-Id`, `X-Provider-Assigned-Id`, `X-Provider-Fingerprint`, `X-Route-Provider`, and any other response header starting with `X-Provider-`
- any response header starting with `X-MacProvider-` that is not on a documented response-pass-through allowlist

Buyers never receive provider identity. The gateway MUST NOT emit any of these under a different name, MUST delete them from every buyer response (including error, relay-blind, and id-less retry replay responses) immediately before the response head is written, and MUST NOT replay a stored provider identifier. The buyer-facing nginx vhost SHOULD also hide them (`proxy_hide_header`) as defense in depth. Provider identity remains available to operators in coordinator logs and `request_log`.

Exception: verification and encryption material that another SPEC requires the buyer to hold stays buyer-visible: the SPEC-015 receipt tuple's `provider_pubkey`, the `/v1/receipts` `provider_receipt_key_fingerprint`, and the SPEC-041/SPEC-049 reservation `kid`, `key_record` and `provider_binding`. The receipt key is the stable pseudonymous signing key that SPEC-015 verification requires; it is not a provider identifier. Nothing else identifies a provider or session to a buyer.

The documented response-pass-through allowlist is:

- `X-MacProvider-Receipt`, emitted by SPEC-015 v0.1.3 non-streaming
  receipt-capable providers and forwarded unchanged by the gateway.
- `X-MacProvider-Streaming-Mode`, the SPEC-018 AC-45 buyer-visible
  streaming-mode diagnostic set by the coordinator on streaming `200`
  responses. The gateway MUST forward it only when its value is one of
  the four canonical AC-45 values — `incremental`, `buffered_kill_switch`,
  `buffered_provider_downgrade`, or `buffered_tool_selection` — and MUST drop
  any other value rather than forward it verbatim (defense-in-depth: the value is coordinator-set,
  but the allowlist prevents a compromised or misconfigured upstream from
  smuggling arbitrary header content past the `X-MacProvider-*` strip). The
  header is observation-only (SPEC-018 §10d.4); buyers MUST NOT use it for
  negotiation.
- `X-MacProvider-Engine` (v0.9.34, §5.4.2), the coordinator-recorded
  runtime class of the serving provider. The gateway MUST forward it only
  when its value is byte-exactly `mlx_cache`, `llamacpp_loopback`,
  `lmstudio_loopback` (v0.9.37), `mlxlm_loopback` (v0.9.35),
  `ollama_loopback`, `omlx_loopback` (v0.9.38), `tensorfold_loopback`
  (v0.9.90), or `vllm_loopback` (v0.9.91), and MUST drop any other
  value.

When no provider can take the request, the status is the §7.8 capacity
status table: the `429` capacity shed when serving-capable providers exist
but are all full (after any allowed bounded pre-dispatch slot queue), and
`503 no_provider_available` when none is serving-capable.

The gateway MUST NOT queue buyer requests indefinitely waiting for
future capacity. Pinned provider or session requests MUST NOT enter the
bounded slot queue; a full pinned target sheds per the same table.

Non-streaming success response:

- MUST preserve OpenAI-compatible chat completion shape from the coordinator/provider.
- MUST include rate-limit headers.
- MUST include `X-Request-ID`.

Streaming success response:

- MUST preserve OpenAI-compatible SSE chunks from coordinator/provider.
- MUST frame each JSON chunk as `data: {json}\n\n` per OpenAI streaming behavior.
- MUST pass through `data: [DONE]`.
- MUST flush chunks promptly.
- MUST cancel upstream request within 500 ms after buyer disconnect.
- MUST append a usage event when usage can be measured or estimated.

#### 5.4.1 Sticky affinity buyer controls and internal transport

Sticky affinity is an operator-enabled extension and MUST default to disabled through `routing.sticky_enabled: false`.

Buyer opt-in source:

- Buyers MAY send `X-MacProvider-Conversation: <opaque-tag>` on `POST /v1/chat/completions`.
- The tag is buyer-chosen and opaque. It is not an account identifier, provider identifier, session ID, or security credential.
- The gateway MUST trim leading/trailing whitespace, reject empty tags, reject tags longer than 128 bytes, and reject tags containing characters outside `[A-Za-z0-9._:-]` with HTTP 400, `type: "invalid_request_error"`, and `code: "invalid_conversation_tag"`. **(v0.9.8:)** trimming is Go `strings.TrimSpace` **Unicode**-whitespace semantics (matching § 1.3 step 3 and shipped `chat_proxy.go`), not ASCII-only — a reimplementation that trims only ASCII whitespace diverges on Unicode-whitespace-wrapped tags.
- The gateway MUST silently ignore the tag when `routing.sticky_enabled: false` (200 OK, no error); it MUST NOT derive or forward a **sticky-affinity key** in the default config. Silent ignore (rather than rejection) lets portable buyer SDKs always include the header without breaking against operators running the default-off posture. **(v0.9.28:)** Even when `sticky_enabled: false` the gateway MUST still derive and forward an auto-prefix `X-MacProvider-Internal-Conv-Cache` for authenticated non-demo requests (see below), because this is a prefix-cache key, not a sticky-affinity key.
- The gateway MUST derive the internal `conv:` value with the HMAC-SHA256 algorithm in § 1.3. Gateway-managed deterministic request-shape hashing and gateway-managed sticky cookies are intentionally rejected for v0.8 because they are less explicit, harder to audit, and broaden the auth/session surface. **(v0.9.28 carve-out:)** Prefix-cache auto tags are the v0.9.28 exception to that rejection. Auto tags MUST use the reserved `auto.prefix.*` namespace only, MUST NOT mint cookies, and MUST use the same HMAC keyed on the authenticated `account_id`. Hashing is applied to the canonical auto-prefix input below, not to arbitrary request shape. The v0.8 rejection of gateway-managed sticky cookies and sticky identity remains unconditional.
- **(v0.9.28 auto-prefix algorithm — SPEC-006-R012, amended v0.9.31 / SPEC-006-R014:)** When no sticky key was derived for an authenticated non-demo chat completion request: (1) skip malformed `messages[]` objects that cannot be JSON-decoded to extract a role; (2) if no `role=="user"` message (case-insensitive) is found, do not derive a key; (3) collect the **scaffold** as every surviving message *before* the first user message, and take `tools` as the request `tools[]` JSON when it is a non-empty array (`null` and `[]` count as absent); (4) if the scaffold is non-empty **or** tools are present, `canonical_bytes = json.Marshal({"scaffold": scaffold, "tools": tools})` (omit `tools` when absent) — the first user message is **not** in this hash; (5) otherwise (user-only, no tools) `canonical_bytes = json.Marshal([]json.RawMessage(messages_through_first_user))` as in v0.9.28; (6) `prefix_hash = sha256(canonical_bytes)[:16]`; (7) `tag = "auto.prefix." + hex.EncodeToString(prefix_hash)`; (7a) **(v0.9.71; v0.9.81 adds `/v1/messages` `metadata.user_id` as the same key)** when the Chat or Responses body carries `prompt_cache_key` as a JSON string whose trimmed value is non-empty and at most 256 bytes, replace the tag with `"auto.prefix." + hex.EncodeToString(sha256(tag + "\nprompt_cache_key\n" + key)[:16])`; any other value leaves the tag unchanged and is not an error. On `/v1/messages` the key is `metadata.user_id` under the same rules (a JSON string, trimmed, non-empty, at most 256 bytes; `null`, non-string or oversized values leave the tag unchanged without an error), and the hash domain string stays `\nprompt_cache_key\n`; (7b) **(v0.9.97)** when the Chat or Responses body carries `user` as a JSON string whose trimmed value is non-empty and at most 256 bytes, replace the tag with `"auto.prefix." + hex.EncodeToString(sha256(tag + "\nend_user\n" + user)[:16])`, after step 7a; any other value leaves the tag unchanged and is not an error; (8) derive the `conv:` key with the § 1.3 HMAC using `account_id`, the credential `cache_scope` and `tag`; (9) forward it as `X-MacProvider-Internal-Conv-Cache` (not `X-MacProvider-Internal-Conv`). Same scaffold across unique user questions ⇒ same tag ⇒ ConversationCache LCP can skip-prefill the shared prefix. Same first-user prefix across tool turns still shares a key. Different `account_id` or different credential ⇒ different key. This key MUST NOT activate SPEC-004 sticky affinity; coordinator `applySticky` / `stickyStore` MUST read only `X-MacProvider-Internal-Conv`.

Gateway-to-coordinator transport:

- The gateway MUST send a sticky-affinity key to the coordinator only as `X-MacProvider-Internal-Conv: conv:<opaque-id>`.
- The gateway MUST send an auto-prefix cache key to the coordinator only as `X-MacProvider-Internal-Conv-Cache: conv:<opaque-id>`.
- The gateway MUST NOT forward raw `X-MacProvider-Conversation`.
- The gateway MUST NOT accept a buyer-supplied `X-MacProvider-Internal-Conv` or `X-MacProvider-Internal-Conv-Cache`; inbound buyer copies of those headers MUST be stripped before auth/routing and SHOULD generate an audit event.
- The coordinator boundary MUST strip `X-MacProvider-Internal-*` headers on buyer-reachable paths and MUST reject or ignore values outside the `conv:` namespace for sticky purposes, matching SPEC-004 v0.2.

Buyer-triggered deletion:

- `DELETE /v1/sticky` is authenticated with the same bearer-token account identity as normal API traffic.
- The operation is account-scoped and idempotent. It MUST purge all sticky entries attributable to the caller's `account_id` and MUST NOT affect other accounts.
- Success MUST return HTTP 200 and:

```json
{
  "purged": true,
  "entries": 0
}
```

`entries` is the number of account-scoped sticky entries deleted. A repeated request after prior deletion MUST still return `purged: true` and MAY return `entries: 0`.

#### 5.4.2 Buyer engine selection (v0.9.34, SPEC-006-R016)

A buyer MAY name the inference engine for a chat request with the request header `X-MacProvider-Engine-Select`. It applies to `POST /v1/chat/completions` and to the `/v1/responses` and `/v1/messages` facades that share its dispatch path. It is a control-plane header only, never a request-body field, so the data-plane body forwarded to the coordinator and provider carries no engine control metadata.

The vocabulary is closed. After trimming surrounding ASCII whitespace, the value MUST byte-exactly equal one selector below. Matching is case-sensitive.

| Selector | Runtime class (SPEC-046-R002 `runtime_source`) |
|---|---|
| `native` | `mlx_cache` |
| `llamacpp` | `llamacpp_loopback` |
| `lmstudio` (v0.9.37) | `lmstudio_loopback` |
| `mlxlm` (v0.9.35) | `mlxlm_loopback` |
| `ollama` | `ollama_loopback` |
| `omlx` (v0.9.38) | `omlx_loopback` |
| `tensorfold` (v0.9.90) | `tensorfold_loopback` |
| `vllm` (v0.9.91) | `vllm_loopback` |

Semantics are exact match only; there is no prefer mode. A request that names an engine is served by that runtime class or refused, and it MUST NOT be silently served by another engine.

1. **Absent or empty.** Today's behavior, unchanged: any engine the route allows (native only on a global route; SPEC-042-R004 on a pool route). Nothing is emitted upstream.
2. **Invalid.** An unknown value, a value in another case, or two distinct non-empty values MUST be rejected before quota reservation and dispatch with HTTP 400, `type: "invalid_request_error"`, `code: "invalid_engine_selection"`.
3. **Non-native without a pool.** `llamacpp`, `lmstudio`, `mlxlm`, `ollama`, `omlx`, `tensorfold`, or `vllm` on a request that selects no Trusted Pool (a global route, including demo and wallet-session traffic, which cannot select a pool) MUST be rejected before quota reservation with HTTP 503, `type: "service_unavailable"`, `code: "engine_unavailable"`. Global routes stay native-only (SPEC-042-R013).
4. **Pool route.** The coordinator applies the SPEC-042-R014 engine filter. A non-native class outside the pool's active runtime allowlist, a pinned provider of another class, or no provider for the requested model with the selected class fails with 503 `engine_unavailable`. `native` on a pool route excludes every external-runtime member session.
5. **Ordering.** The pool selection (SPEC-042-R002/R010) is resolved first, so an unknown or unauthorized pool still gets the generic `pool_unavailable`. A pool-route `engine_unavailable` therefore reaches only a caller already authorized for that pool; on a global route it reveals nothing about any pool.
6. **Relay-blind.** A relay-blind request (SPEC-041) carrying a non-empty engine selector MUST be rejected with the existing `relay_blind_downgrade_rejected`, the same way a pool selector is.

Both codes are `retryable: false` (§5.2).

Internal transport:

- The gateway MUST NOT forward the buyer header. For an authenticated account context it emits the mapped runtime class as `X-MacProvider-Internal-Engine`, next to `X-MacProvider-Account` under the gateway service-token bearer, and only when the buyer selected an engine.
- The coordinator honors `X-MacProvider-Internal-Engine` only on a gateway-authenticated request. A buyer-port request carrying any `X-MacProvider-Internal-*` header without the service-token bearer is rejected by the existing internal-routing rule. An internal value outside these runtime classes is 400 `invalid_engine_selection`.
- The coordinator re-applies rule 3 itself, so a request that reaches it with a non-native class and no pool fails closed even if the gateway did not reject it.

Disclosure:

- Every coordinator response that names its serving provider carries `X-MacProvider-Engine`, set to that provider's coordinator-recorded runtime class (SPEC-042-R004), whether or not the buyer selected an engine. The gateway forwards it only when the value is byte-exactly `mlx_cache`, `llamacpp_loopback`, `lmstudio_loopback`, `mlxlm_loopback`, `ollama_loopback`, `omlx_loopback`, `tensorfold_loopback`, or `vllm_loopback`, and drops any other value (§8.3).
- For a pool attempt served by an external runtime, the settlement route snapshot records the same class as `runtime_source`, together with the served artifact identity (SPEC-022-R012). The header and the snapshot name the same class.
- The header discloses the declared, coordinator-recorded runtime identity. It is not an attestation of the executing process (SPEC-042-R004 administrative trust).

Engines differ. Buyer docs MUST say that engines differ in throughput, time to first token, and quantization quality, and that the per-engine numbers come from the #1690 M0 benchmark harness (`docs/runbooks/runtime-agnostic-m0-benchmark-evidence-2026-09-24.md`). Pricing is unchanged by this version: a request is priced by its model row (SPEC-005), whatever the engine.

#### 5.4.3 Pool-attested models (v0.9.43, SPEC-006-R018, #1816)

A SPEC-042-R015 pool model is a model a Trusted Pool creator signed into one pool's policy. It is reachable only through the authenticated pool selection of SPEC-042-R002/R010, resolved before quota reservation exactly as for any pool route. Without an authorized selection of that pool, the gateway and coordinator treat a `pool/...` model id exactly as an unknown model: a global route, another pool's route, and an unauthorized pool all get the response they would get for a model that does not exist, so no pool's model set leaks.

1. **Default `/v1/models`.** The default response (§5.3), the tier-1 disclosure (§5.3.1), and `GET /v1/openrouter/models` (§5.3.2) MUST NOT contain a pool model.
2. **Pool view.** An authenticated `GET /v1/models` request carrying an authorized pool selection lists only that pool's current entries, excluding global catalog models, model classes, and entries from any other pool. Each pool model is a model object with `id` equal to its `pool_model_id`, `object: "model"`, and a closed `macprovider_pool_model` object with exactly: `pool_id`; `pool_model_id`; `disclosure_class` (`"pool_attested_unverified"`); `disclosure_text` (`"Pool-attested, not network-verified"` or a localization with the same meaning); `runtime_sources` (the entry's `allowed_runtime_sources`); `artifact_hash_algorithm`; `artifact_hash`; `max_context_tokens`; `price` (exactly `prompt_rate_per_mtok`, `prompt_cache_hit_rate_per_mtok`, `completion_rate_per_mtok`, and the `default` row's `global_multiplier_ppm`, the values a new reservation would use under SPEC-005-R015); `price_source` (`"pool_creator_signed"`); `manifest_version`; and `manifest_core_digest`. The object MUST NOT alias a SPEC-010 canonical id, carry a catalog-verified hash status, or imply global availability. An entry whose bindings are all ineligible is still listed, without `is_ready`-style availability claims.
3. **Chat requests.** A chat request on that pool's authorized route naming a `pool_model_id` is priced under SPEC-005-R015 and routed under SPEC-042-R004/R005. When no member is eligible the existing `pool_no_eligible_member` applies; there is no spill to a catalog model or to global. A request MAY instead name the part of the id before a final `--<build>` suffix (v0.9.92): one of that model's builds serves it, at the price they share (SPEC-042-R015).
4. **Response disclosure.** Every successful coordinator response served for a pool model carries `X-MacProvider-Model-Disclosure: pool_attested_unverified` and `X-MacProvider-Pool-Manifest-Core-Digest` set to the route snapshot's 64-lowercase-hex `manifest_core_digest`, next to the existing `X-MacProvider-Engine` (§5.4.2). The gateway forwards each only when it is byte-exactly that literal or 64 lowercase hex respectively, and drops any other value. The disclosure is committed at the first successful response write, only after actual provider dispatch, using that attempt's immutable route snapshot. A refused response, including a refusal after selection but before the first successful write, carries neither header. A response for any other model never carries either header. Once a successful streaming response is committed, a later stream failure does not retroactively change its headers.
5. **Copy.** Buyer docs MUST say that a pool model's identity and price are signed by the pool creator, that the artifact hash names the bytes the provider's CLI hashed and not proof that the serving process loaded them, and that the network does not verify the model (SPEC-042-R004 administrative trust).

Promotion requires tests for: the default lists and the OpenRouter document excluding pool models; the pool view listing only the selected pool's entries with the exact closed object; an unauthorized, other-pool, or global request for a `pool/...` id answering as an unknown model; both disclosure headers on a successfully served pool-model response with the exact route snapshot digest; their absence on refusals before response commitment and on other models, including stale-selection, failover, and wrong-engine paths; the gateway dropping malformed or refused-response values; and the price fields equalling the SPEC-005-R015 reservation inputs.

#### 5.4.3.1 Source-export authenticity foundation (v0.9.46, #1880)

Pool-model acceptance evidence requires proof from the service that observed
the fact. The envelope and registry contracts in
`schemas/source-authenticated-export-envelope-v1.schema.json` and
`schemas/source-evidence-key-registry-v1.schema.json` define the first
authenticity layer. The authoritative semantic and cryptographic validator is
`scripts/source_authenticated_evidence.py`; JSON Schema validation alone is
insufficient. This layer is private evidence transport, not a new buyer API.

The closed envelope has exactly `schema_version`, `signed`, and `signatures`.
Its version is `macprovider.source-authenticated-export-envelope.v1` and it
contains exactly one Ed25519 signature. The signed body version is
`macprovider.source-authenticated-export.v1`; its exact fields are
`schema_version`, `producer`, `role`, `instance_id`, `source_sha`, `export_id`,
`run_id`, `challenge_nonce`, `generated_at`, `request_scopes`, `snapshot`, and
`records`. Producer is `gateway` or `coordinator`; source identity is a
40-lowercase-hex reviewed commit, export identity is a UUID, the challenge is
32 random bytes encoded as canonical unpadded base64url, and generation time
is UTC with exactly millisecond precision. Request scopes are sorted unique
64-lowercase-hex opaque commitments. Envelope inputs are capped at 2 MiB,
records and request scopes at 1,000 each. Unknown envelope fields, duplicate
JSON keys, floats, unsafe integers, non-ASCII strings and oversized or deeply
nested inputs are rejected. This restricted canonical subset uses compact
sorted UTF-8 JSON and makes no claim of general Unicode/number JCS support.

Each signature object has exactly `algorithm` (`ed25519`), `key_id`,
`signed_sha256`, and `signature`. The digest is SHA-256 of the canonical signed
body. Ed25519 verifies the bytes
`macprovider.source-authenticated-export.v1\n` followed by that body; signing
the digest alone is invalid. The signature is canonical unpadded base64url
encoding exactly 64 bytes. The actual cryptographic domain, caller expectation
and registry permission MUST all be
`macprovider.source-authenticated-export.v1`; a challenge-response key or
caller-selected alias cannot authorize an export.

The reviewed registry is obtained from verifier source, never from the
captured envelope or an operator-provided registry override. Its closed
versioned structure binds each unique key ID to a 32-byte Ed25519 public key,
producer, deployment instance, permitted roles and actual signature domain,
UTC validity/revocation bounds, and explicit reviewed source SHA allowlist.
Duplicate key IDs are invalid. Missing or empty approved registry fails
closed. Key rotation may retain inactive historical public keys; only the
selected signer determines current eligibility, and an expired or revoked
selected signer fails verification. Export generation must fall within that
signer's validity interval. Private source keys are distinct from provider
receipt, payout, and static-feed keys and are never capture inputs.

The trusted caller supplies expected producer, role, deployment instance,
reviewed source commit, run, fresh challenge nonce and verification time. All
must match the signed body and selected registry entry; the body cannot
authorize its own source or key. Generation cannot be in the future or outside
the caller's bounded freshness interval (default 300 seconds). A protected
acceptance consumer must also establish reviewed release/deployment provenance
independently and enforce run/challenge use; the foundation performs no
stateful one-time challenge consumption.

`snapshot` and `records` are opaque canonical objects at this layer. Their
signature does not establish projection completeness, row absence, a refund,
dispatch/finality closure, or correspondence to private request intent. A
future producing-service contract MUST define closed role-specific projections,
authenticated bounded export access, complete authoritative snapshots, actual
accounting joins and privacy-preserving intent verification before acceptance
can consume them. Missing source facts cannot be replaced by an operator's
labels, empty captures or a protected signer's own signature. No producer
endpoint or acceptance integration is enabled by this foundation, and
SPEC-006-R018 remains pending. SPEC-017's blank unserved model rule is
unchanged; raw rejected model/selector/account input MUST NOT be persisted or
published through this envelope as a workaround.

#### 5.4.3.2 Coordinator no-dispatch source exports (v0.9.47, #1880)

The coordinator MAY provide `POST /admin/evidence/source-exports/coordinator-v1`
on its existing private administrative surface, authenticated only by its
operator-only credential. Buyer, provider, gateway-service, portal and creator
credentials MUST NOT authorize export. The surface is disabled by default,
bounded, non-cacheable, and does not broaden public gateway access. Invalid
or unavailable export requests return constant errors without reflecting raw
inputs. The closed request, snapshot and record contracts are
`schemas/coordinator-source-export-request-v1.schema.json`,
`schemas/coordinator-source-snapshot-v1.schema.json`, and
`schemas/coordinator-no-dispatch-record-v1.schema.json`.

The request supplies only a run ID, fresh challenge nonce, and bounded private
lookup scopes binding authenticated account, external request ID, exact
coordinator internal request ID and a stale-request time fence. These lookup
identities are ephemeral administrative input and MUST NOT appear in exported
records, responses, diagnostics or public evidence. Source SHA, instance,
signer identity, registry and its digest, signature domain and source freshness
policy are producer-owned reviewed build/release facts, never request or
reloadable-config selectors. Missing immutable source provenance, fixed
reviewed registry authorization or matching signing material fails closed.
The signer uses §5.4.3.1 unchanged with producer `coordinator` and role
`no_dispatch_refusal`; producer-specific facts belong in its closed snapshot.

This first producer supports only two no-dispatch chat terminals: unknown
unserved model (`model_not_found_no_dispatch`, status 404), and pool
unavailability before provider selection (`pool_unavailable_no_dispatch`,
status 503). Both persist a blank unserved model and the existing constant
failure message under SPEC-017 §5.2b.2. Historical blank `error_code` is not
terminal authority. Raw rejected model, prompt, message, selector, account or
request-identity material MUST NOT be copied into exported evidence. Export
identity uses distinct domain-separated HMAC commitments over unambiguous
length-prefixed private identity tuples; a caller's time fence is excluded
from the source-owned terminal identity.

A `closed_terminal` record requires the request-log row and immutable terminal
closure to be committed atomically, with exactly one matching source request,
no provider assignment and zero route, credit, output and receipt-verdict rows.
A durable database fence MUST prevent subsequent request-scoped settlement
inserts, updates or deletes. Merely observing zero current rows or an export
watermark is insufficient. Export rechecks the exact source row, closure,
active fence and zero settlement facts in one consistent source read
transaction. Ambiguous, stale, missing, unclosed, changed or unavailable scopes
fail the whole export; this version signs no partial or synthetic empty proof.
Optional evidence failure MUST NOT manufacture a closure or change buyer
accounting behavior.

Every record is strictly schema-validated and binds the matching constant
terminal kind/status, redaction facts, source-owned opaque identity, zero
settlement facts and closure timestamp. Unknown fields or inconsistent facts
fail validation. The first producer proves only those coordinator facts;
gateway intent, quota/refund, no-forward pre-quota refusals, provider attempts,
retry/failover, `/v1/models`, pool approval and acceptance finality remain
separate source obligations. No protected acceptance integration or conformance
promotion follows from a producer signature alone; SPEC-006-R018 stays pending
until the complete joined, released and signed journey passes.

#### 5.4.4 Buyer privacy mode (v0.9.51, SPEC-006-R019, #1355)

**SPEC-006-R019 — Buyer privacy mode.** A buyer MAY state the privacy boundary
a chat request requires with the request header `X-MacProvider-Privacy-Mode`.
It applies to `POST /v1/chat/completions` and to the `/v1/responses` and
`/v1/messages` facades that share its dispatch path. Like the engine and pool
selectors it is a control-plane header, never a body field. The mode maps
onto existing paths only; it adds no new privacy mechanism.

The vocabulary is closed. After trimming surrounding ASCII whitespace, the
value MUST byte-exactly equal one of the modes below. An unknown value, another
case, an empty value, or more than one value MUST be rejected before quota
reservation and dispatch with HTTP 400, `type: "invalid_request_error"`,
`code: "invalid_privacy_mode"`.

| Mode | Maps onto | Unsatisfied request |
|---|---|---|
| `pool` (default when absent, unless account has `privacy_required`) | Today's routing, unchanged. For accounts with `privacy_required` enabled, an absent header is treated as privacy-class required, and an explicit `pool` header is refused with 400 `privacy_mode_unsatisfied`. | Account has `privacy_required`: 400 `privacy_mode_unsatisfied`. Otherwise never. |
| `relay_blind_required` | The SPEC-049 privacy-class envelope layered on SPEC-041 in `required` mode. Once SPEC-049 privacy class is enabled, plain SPEC-041 envelopes without the privacy-class marker are refused (responses would otherwise be visible to relays). Every SPEC-041/SPEC-049 rule and failure still applies; no-provider outcomes stay fail closed. A SPEC-049 privacy-class envelope MAY carry an authorized Trusted Pool selection (SPEC-049-R032). | A plaintext body, a plain SPEC-041 envelope without the SPEC-049 privacy-class marker when privacy class is enabled, or a Trusted Pool selection on a request without the SPEC-049 privacy-class marker: 400 `privacy_mode_unsatisfied`. The request is never served as plaintext. |
| `owned_provider` | The authorized Trusted Pool selection of SPEC-042-R002/R010 (`X-MacProvider-Pool-Select`), routed only to that pool's members with no spill to the network. A SPEC-049 privacy-class envelope with that selection satisfies it too (SPEC-049-R032). For accounts with `privacy_required` enabled, plaintext `owned_provider` requests are refused with 400 `privacy_mode_unsatisfied`. | No pool selection (or plaintext body on a `privacy_required` account): 400 `privacy_mode_unsatisfied`. An unauthorized or unknown pool keeps the existing generic `pool_unavailable`. |

Both new codes are `retryable: false`. The mode is resolved before the
relay-blind gate, and the pool selection is still resolved before any pool
error, so `privacy_mode_unsatisfied` reveals nothing about any pool.
Pool-scoped relay-blind privacy is defined only for the SPEC-049 privacy
class (SPEC-049-R032, v0.9.56); a plain SPEC-041 envelope with a pool
selection still fails closed.

**Disclosure.** A response the gateway writes after the mode is resolved
carries `X-MacProvider-Privacy-Mode` set to the effective mode and
`X-MacProvider-Privacy-Mode-Disclosure` set to that mode's fixed string. The
effective mode is `relay_blind_required` for a relay-blind envelope,
including a pool-scoped privacy-class envelope, `owned_provider` for a
resolved Trusted Pool selection on a plaintext request, and `pool` otherwise,
whatever the buyer requested. The strings MUST be exactly:

| Effective mode | `X-MacProvider-Privacy-Mode-Disclosure` |
|---|---|
| `pool` | `content_visible_to_serving_provider_and_network_relays; no_confidentiality_claim` |
| `relay_blind_required` | `content_hidden_from_network_relays; serving_provider_runtime_reads_plaintext; metadata_visible_to_relays` |
| `owned_provider` | `served_only_by_selected_trusted_pool_members; content_visible_to_serving_member_and_network_relays` |
| `relay_blind_required`, pool-scoped privacy class (SPEC-049-R032) | `content_hidden_from_network_relays_and_pool_surfaces; served_only_by_selected_trusted_pool_members; serving_member_runtime_reads_plaintext; metadata_visible_to_relays` |

They never claim hardware isolation, attestation, end-to-end encryption that
excludes the provider, or that the buyer owns the serving Mac. The SPEC-049
`usage.macprovider.privacy` disclosure remains the authoritative statement for
privacy-class responses. Upstream values of either header are dropped. The
`invalid_privacy_mode` and `privacy_mode_unsatisfied` refusals carry neither
header, because no mode was served.

**Operator visibility.** For a plaintext route the gateway sends the effective
mode upstream as `X-MacProvider-Internal-Privacy-Mode` under the gateway
service-token bearer (existing internal-header rule). The coordinator accepts
only the three values, ignores any other, and records it as `privacy_mode` on
the SPEC-002-R007 `route_trace` line. It never changes coordinator routing.

**SPEC-006-R020 — Route trace forwarding.** The gateway MUST forward the
coordinator's `X-MacProvider-Route-Trace` header (SPEC-002-R007) to the buyer
only when its value byte-exactly matches the SPEC-002-R007 grammar, and drop
any other value. It applies to responses the gateway relays from the
coordinator; an error response the gateway writes itself (for example a
transformed provider error) may omit it. The header carries classes only
(phase, basis, evidence freshness, engine family, latency class); it never
names a provider, session, host or measured number. Browser CORS responses
allow the `X-MacProvider-Privacy-Mode` request header and expose
`X-MacProvider-Privacy-Mode`, `X-MacProvider-Privacy-Mode-Disclosure` and
`X-MacProvider-Route-Trace`. Buyer docs MUST describe it as an explanation of the
routing choice, not a performance guarantee.

### 5.5 `GET /v1/usage`

`GET /v1/usage` returns account usage and quota state.

Authentication:

- Bearer token required.

Request query parameters:

- `window` MAY be `today`, `7d`, or `30d`.
- Missing `window` defaults to `today`.

Response shape:

```json
{
  "account_id": "acct_public_...",
  "billing_class": "donation",
  "window": "today",
  "window_start": "2026-05-28T00:00:00Z",
  "quota": {
    "window_date": "2026-05-28",
    "daily_tokens_limit": 100000,
    "daily_tokens_used": 12000,
    "daily_tokens_reserved": 0,
    "daily_tokens_remaining": 88000,
    "resets_at": "2026-05-29T00:00:00Z",
    "concurrency_limit": 2,
    "request_rate_per_second": 2
  },
  "keys": [
    {
      "key_id": "key_...",
      "prefix": "mp_abcd12345",
      "created_at": "2026-05-28T00:00:00Z",
      "status": "active"
    }
  ],
  "models": [
    {
      "model": "mlx-community/Qwen2.5-7B-Instruct-4bit",
      "requests": 4,
      "failed_requests": 1,
      "prompt_tokens": 1000,
      "cached_prompt_tokens": 400,
      "completion_tokens": 600,
      "total_tokens": 1600
    }
  ],
  "recent_requests": [
    {
      "created_at": "2026-05-28T02:00:00Z",
      "model": "mlx-community/Qwen2.5-7B-Instruct-4bit",
      "stream": true,
      "prompt_tokens": 250,
      "cached_prompt_tokens": 100,
      "completion_tokens": 150,
      "result": "success",
      "failure_reason": "",
      "total_latency_ms": 1800
    }
  ],
  "rating": {
    "latest": 3,
    "updated_at": "2026-05-28T02:10:00Z"
  },
  "settlement_disclosure": {
    "included_paid_entrypoints": ["POST /v1/chat/completions"],
    "excluded_paid_entrypoints": [
      "legacy direct provider tunnels and the coordinator buyer listener that bypass the gateway paid ledger, unless those paths are separately disabled or migrated behind the gateway paid ledger"
    ],
    "model_identity": "/v1/models distinguishes provider-reported model IDs from catalog-known hash status and settlement-enforced receipt matching. Settlement enforcement applies only to included paid entrypoints in enforce mode after a receipt matches the route-time catalog snapshot; excluded legacy/direct paths are described separately.",
    "model_identity_caveat": "Verified model settlement means the provider-reported request-start model hash matched the route-time catalog snapshot and settlement receipt. It does not provide hardware attestation, runtime binary attestation, private prompts, malicious-output prevention, or detection of a provider falsifying its own loaded-model hash measurement.",
    "settlement_integrity": {
      "schema_version": "buyer_settlement_integrity_disclosure_v1",
      "receipt_binding": "Settlement-integrity labels are receipt-bound for covered paid entrypoints while verified-model settlement is in enforce mode: a settlement-capable receipt must match the route-time catalog snapshot before buyer debit or provider settlement can finalize. In observe mode, this label is disclosure-only and does not change buyer debit or provider payout.",
      "compute_integrity": "Compute integrity is a sampled, overt distribution-drift gate with observe, warn-only, and enforce-mode logic; buyer-visible compute-integrity settlement effect remains unavailable until live policy activation, conformance reconciliation, and production verification explicitly make it available.",
      "claim_limit": "Do not describe settlement-integrity labels as proof of honest computation, hardware integrity, binary integrity, private inference, or malicious-provider resistance."
    },
    "observe_mode": "Observe mode may record receipt and model-hash diagnostics, but it cannot claim verified model integrity and it does not change buyer debit or provider payout.",
    "enforce_mode": "Enforce mode may settle only covered paid entrypoints listed in this disclosure whose settlement-capable receipt reaches verified finality; mixed pools are not described as fully verified.",
    "pending_reservation": "Pending means quota or balance can remain reserved while receipt verification is incomplete. Non-verified terminal outcomes release or refund that reservation.",
    "outcomes": {
      "pending": "pending: receipt verification is still incomplete and the reservation is not final usage.",
      "verified": "verified: a settlement-capable receipt matched the route-time catalog snapshot and can finalize buyer debit and provider settlement.",
      "quarantined": "quarantined: not charged because model-integrity or receipt verification failed; this is not labeled as buyer fault.",
      "zero_settled": "zero_settled: not charged because no billable verified work was produced; this is not labeled as buyer fault."
    },
    "partial_charge": "Buyer cancel, gateway timeout, provider error, or upstream disconnect can create a partial charge only when a settlement-capable receipt binds the delivered output prefix and partial usage.",
    "streaming_failover": "Streaming failover is transparent only before response bytes are committed. After the first buyer-visible SSE event, a provider disconnect terminates the stream with provider_disconnected and the buyer may retry as a new request. That retry is a separate billable request with its own reservation and settlement; cross-request overlapping output is not deduplicated. Settlement remains limited to delivered, receipt-verified output prefixes and must not double-charge overlapping output if a future resume or failover protocol spans multiple provider attempts; verified here means receipt-bound under the provider-reported-hash caveat above.",
    "buyer_receipt_status": "Buyer receipt and status surfaces expose pending, verified, quarantined, and zero_settled labels without raw prompts or raw outputs."
  }
}
```

The response MUST NOT include the full API key.

The response MAY include a key prefix for identification.

Implemented fields (v0.9.83). `window` echoes the resolved window and
`window_start` its RFC 3339 start: the UTC day for `today`, else 7 or 30 days
back, clamped to the oldest demand row the gateway keeps (14 days).
`billing_class` is `donation` for public accounts (SPEC-005 D1) and
`wholesale_postpaid` for wholesale accounts (D1a) and `prepaid` for accounts
issued by SPEC-052-R005. `quota` carries
`daily_tokens_limit` (the limit chat admission enforces for this account),
`daily_tokens_used`, `daily_tokens_reserved`, `daily_tokens_remaining`,
`window_date`, `resets_at`, `concurrency_limit` and `request_rate_per_second`.
`keys` lists each key's `key_id`, `prefix` (its visible first characters, the
`key_prefix` key creation returns), `status`, `created_at` and, once revoked,
`revoked_at`. `models` has one entry per requested model in the window
(`model`, `requests`, `failed_requests` counting `failure` and `timeout` rows,
`prompt_tokens`, `cached_prompt_tokens`, `completion_tokens`, `total_tokens`),
from the caller's own demand rows. `recent_requests` lists the caller's newest
20 demand rows of the last 14 days, newest first, each with `created_at`,
`model`, `stream`, `prompt_tokens`, `cached_prompt_tokens`,
`completion_tokens`, `result` (`success`, `failure`, `cancellation`,
`timeout`), `failure_reason` and `total_latency_ms`. `failure_reason` is the
coarse §R028 demand vocabulary, empty on success; each value groups related
causes: `all_providers_busy` covers no Mac serving the model, every Mac busy
and any other unclassified 429 or 503; `tenant_concurrency_limited` covers the
concurrency and request-rate limits; `quota_exhausted` covers the daily token
quota and a spent stake allowance with overage off (SPEC-050-R007);
`unsupported_context` covers a prompt or requested output past the model's
limits; `unsupported_tools` covers tools and structured output;
`upstream_provider_failure` covers coordinator and serving-Mac failures. Neither list carries prompt or output text, a request id, a provider,
pool or routing label, or another account's rows. Relay-blind and
privacy-class requests write no demand row and are absent. `models` and
`recent_requests` are best-effort telemetry: a slow or failed read returns
them empty with the quota intact, and they need not sum to the quota. Reads
are capped per account at a burst of 30 refilling at 30 a minute (429
`usage_rate_limited`, retryable, with `Retry-After`). A wholesale account's
`daily_tokens_limit` is the sentinel 4611686018427387904 (2^62): no daily cap.

The endpoint MUST provide enough data for the console to show usage, remaining quota, key status, and rating widget state.

The response MUST include `settlement_disclosure` when SPEC-022 settlement
labels or reservations are exposed. That disclosure MUST explain pending
verification reservations, non-verified reservation release/refund behavior,
and the provider-reported-hash caveat without exposing raw prompts or raw
outputs.

### 5.5.1 `GET /v1/receipts/{request_id}`

`GET /v1/receipts/{request_id}` returns a metadata-only view of settlement
receipts for one buyer request (SPEC-022-R006 / SPEC-015 Q5 option (b)).

This surface is honest about persistence: the coordinator does not retain
raw signed v0.4 wire envelopes after ingest. The response is not a
re-download of the provider receipt and MUST NOT be described as signed
proof.

Authentication:

- Bearer API key for the owning `account_id`, or the operator key.
- Wallet-session bearers MAY retrieve for the session account.
- Demo tokens MUST return HTTP 403 `demo_receipt_forbidden`.
- Unauthenticated requests MUST return HTTP 401.

Authorization and lookup:

- The `{request_id}` path parameter is the buyer-visible request id
  (`X-Request-ID` / coordinator `external_request_id` or `request_id`).
- An authenticated caller whose account does not own the request MUST
  receive HTTP 403 `receipt_forbidden`.
- An unknown id MUST receive HTTP 404. Do not leak existence to
  unauthenticated callers (401 first).
- Pending and quarantined attempts MUST be visible to the owning buyer
  (`pending_quarantined_visible: true`). Empty `attempts` is a valid 200
  when the request is owned but no settlement-verdict row exists yet.

Retention:

- The metadata view is available for as long as a coordinator
  `request_log` ownership row exists for the request. Verdict fields are
  present only while the matching `settlement_receipt_verdicts` row
  exists. There is no separate receipt-blob TTL.

Rate limits and idempotency:

- The endpoint is subject to `kill_switch.all_public_api` like other
  public `/v1/*` routes.
- Responses MUST send `Cache-Control: no-store` (and `Vary` on
  `Authorization`, `X-Api-Key`, and `X-Demo-Token`) so intermediaries
  cannot reuse another account's metadata view.
- There is no extra receipt-specific quota in v0.9.19; authenticated
  retrieval follows the same abuse posture as `GET /v1/usage`.
- GET is read-only and idempotent: repeating the same authorized request
  returns the same metadata view or 404 if the ownership row is gone.

Response shape:

```json
{
  "schema_version": "macprovider.buyer-receipt-view.v1",
  "request_id": "11111111-1111-4111-8111-111111111111",
  "surface": "metadata",
  "pending_quarantined_visible": true,
  "attempts": [
    {
      "attempt_n": 0,
      "settlement_outcome": "pending",
      "receipt_result": "inconclusive",
      "closed": false,
      "prompt_hash": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
      "output_hash": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
    }
  ]
}
```

The response MUST NOT include raw prompts, raw outputs, bearer tokens,
private keys, or `X-MacProvider-Receipt` wire envelopes. Hash fields MAY
be present. `surface` MUST be `metadata`.

For gateway-metered routed backend charges recorded in `routed_billing_charges`
without a coordinator `request_log` row, `GET /v1/receipts/{request_id}` returns
HTTP 200 with `"surface": "metadata"`, `"receipt": "none"`, and one attempt entry
carrying `"settlement_outcome": "gateway_metered"` and `"settlement_source":
"gateway_metered"`, subject to the same owner authorization and 401/403/404 rules.

### 5.6 `GET /v1/status`

`GET /v1/status` returns buyer-safe network status.

Authentication:

- SHOULD be public.

Response shape:

```json
{
  "status": "up",
  "degraded": false,
  "coordinator": {
    "status": "up",
    "checked_at": "2026-05-28T00:00:00Z"
  },
  "pool": {
    "total_providers": 4,
    "ready": 3,
    "busy": 0,
    "degraded": 0,
    "draining": 0,
    "unavailable": 1
  },
  "models": [
    {
      "id": "mlx-community/Qwen2.5-7B-Instruct-4bit",
      "provider_count": 2,
      "ready_provider_count": 2,
      "total_slots": 3,
      "slots_free": 2,
      "max_context_tokens": 8192,
      "degraded": false,
      "available": true,
      "availability": "available"
    }
  ]
}
```

Allowed top-level `status` values:

- `up`
- `degraded`
- `idle`
- `down`

`down` is reserved for coordinator/control-plane unreachability: `/poolz` is unreachable, returns a non-2xx response, or cannot be decoded. A reachable coordinator with zero ready providers MUST NOT produce `down`.

A provider is **in service** as SPEC-002 v1.6.35 FR-B1 defines it: in state `ready` or `busy` and reported `in_service` on `/poolz` (routing-eligible, or blocked only by capacity: every slot in flight, or a thermal or queue-full hold). Against a coordinator without `in_service` the gateway uses `serving_eligible`, then `routing_eligible`. A summary-only `/poolz` reply uses `summary.in_service` (v0.9.80).

`idle` means the coordinator is reachable but no provider is in service. This is a normal sleep-tolerant capacity state and MUST be rendered by front doors as non-alarming "no providers awake right now" copy.

`degraded` means the coordinator is reachable and at least one provider is in service, but providers in service are below the configured threshold. Busy providers are never a reason for `idle` or `degraded`.

`pool` counts every routing-eligible or in-service provider once by state; `ready`, `busy`, `degraded`, `draining` and `unavailable` sum to `total_providers`. A summary-only `/poolz` reply carries only `ready` and `in_service`: `busy` is `in_service` minus `ready` and the rest of `total_providers` is `unavailable`. For per-model `degraded`, a model that has a provider in service also counts its unavailable, draining and degraded rows in its FR-B1 provider total; those rows list no model and add to no exposed count. A model's `slots_free` counts routable rows only, so a held provider's slots are not reported free. `pool.busy` counts state `busy`; `pool.degraded` counts only state `degraded`.

The network-wide degraded flag MUST be true only for the `degraded` status. It MUST be false for `up`, `idle`, and `down`.

Per-model `degraded` is defined normatively in SPEC-002 v1.1.4 § 4, FR-B1. The gateway MUST compute per-model degraded values from `/poolz` aggregation using SPEC-002's rules.

Per-model rows MUST include:

- `ready_provider_count`: ready providers currently serving that model.
- `available`: true only when at least one routing-eligible provider (`ready` or `busy`) has an immediately routable free slot.
- `availability`: one of `available`, `no_awake_provider`, or `no_free_slots`.

A model is listed only while at least one of its providers is routable or in service: against a coordinator that reports `routing_eligible`, a model with no provider in service has no row at all, and `availability: "no_awake_provider"` appears only for rows from a coordinator that omits `routing_eligible`, meaning the model has no provider in service. A model with `availability: "no_free_slots"` has at least one provider in service but no immediate free slot, including a model whose providers are all busy on every slot (v0.9.80); front doors MUST render it as busy, not as warming up or a fault. Front doors MUST use these fields rather than deriving availability from top-level status alone.

Per-model `tool_choice_modes` (v0.9.58, SPEC-006-R021) projects the union
of compatible modes from eligible providers currently serving that model.
Modes use the closed vocabulary `auto`, `none`, `required`, `named`;
`named` describes support for the function object rather than the string
`"named"` as a request value. The internal source is
`tool_selection_capabilities` entries with `model_id`, `runtime`, `modes`,
and `validation:"schema-holdback-v1"`. Only entries matching the serving
model and runtime may add non-auto modes. Unavailable/ineligible providers,
foreign model entries and missing/unknown validation methods MUST NOT raise
the advertised guarantees. A legacy provider contributes only legacy `auto`.
The gateway MUST expose only the per-model aggregate, never these internal
per-provider entries. The projection follows the existing `/poolz` cache
bounds and is not a reservation; support and free capacity may change before
a request is dispatched.

The endpoint MUST NOT expose:

- individual provider hostnames.
- individual provider IDs.
- provider RAM/CPU specs.
- operator identity.
- endpoint URLs.

Gateway-internal coordinator status bridge:

- The gateway MUST source pool status for `/v1/status` by consuming the coordinator's internal `/poolz` endpoint at `http://127.0.0.1:{coordinator_provider_port}/poolz`, typically `:8444`.
- `/poolz` requires the coordinator operator bearer key when `auth.operator_key` is configured.
- This is an internal contract; the gateway MUST NOT proxy raw `/poolz` content to buyers.
- The gateway MUST redact `provider_id`, `assigned_id`, `hostname`, endpoint URLs, per-provider RAM/CPU specs, and operator identity metadata.
- The gateway MAY aggregate counts for ready, degraded, draining, unavailable providers, per-model slot totals, degraded-state booleans, and per-model availability fields.
- Cache TTL for `/poolz` polling is 10 seconds.
- The status cache MAY serve stale data for up to 10 seconds during coordinator restart after coordinator returns.
- The gateway MUST flush cached `/poolz` data when `/poolz` is not reachable or returns an HTTP error.
- SPEC-002 v1.1.4 defines the `/poolz` summary fields consumed by the gateway for these aggregation rules.

### 5.7 `POST /v1/feedback`

`POST /v1/feedback` records authenticated feedback.

Authentication:

- Bearer token required for `request`, `session`, and `account` feedback.
- Demo token required in `X-Demo-Token` for `playground` feedback.
- The gateway SHOULD check bearer auth first, then demo token auth.
- A request with neither valid bearer token nor valid demo token MUST return 401.

Request shape:

```json
{
  "rating": 4,
  "comment": "optional free text",
  "request_id": "optional prior request id",
  "scope": "request"
}
```

Validation:

- `rating` MUST be an integer from 1 through 4.
- `comment` MUST be optional.
- `comment` MUST be length-limited by config, default 2000 bytes.
- `request_id` MUST be optional.
- `request_id` MUST be validated as a bounded safe identifier.
- `scope` MUST be optional and, when present, one of `request`, `session`, `account`, or `playground`.
- `scope` defaults to `request` when `request_id` is present.
- `scope` defaults to `account` when `request_id` is absent.
- `request`, `session`, and `account` feedback MUST require a valid `mp_*` bearer token.
- `playground` feedback MUST require a valid demo token per Section 6.8.

The `comment` field MUST be treated as untrusted input.

Storage writes preserve raw UTF-8 bytes.

Rendering surfaces, including dashboard, console, and admin views, MUST escape HTML entities at output time.

The gateway's JSON responses MUST NOT include pre-rendered HTML for feedback content.

Comments MAY contain newlines; clients rendering as text MUST preserve them.

Idempotency:

- If `request_id` is present, repeated submissions from the same account with the same `request_id` MUST be idempotent.
- Idempotency MUST NOT require updating a hot-path usage event row.

Response shape:

```json
{
  "ok": true,
  "feedback_id": "fb_...",
  "received_at": "2026-05-28T00:00:00Z"
}
```

Storage:

- Feedback MUST be append-only.
- Duplicate idempotent submissions MAY return the original `feedback_id`.
- Playground feedback events MUST store the demo token's IP hash and expire from queryable feedback summaries after 30 days.

### 5.8 OAuth callbacks

`GET /auth/github/callback` handles GitHub OAuth callback.

`GET /auth/email/callback` MAY exist only if email magic link ships in v1.

Callbacks MUST:

- validate `state`.
- generate `state` values with at least 128 bits from a CSPRNG.
- bind `state` to the user's browser session.
- reject callbacks whose `redirect_uri` does not exactly match an allowlisted value.
- exchange provider code server-side.
- create account on first successful identity.
- enforce per-IP signup issuance limit.
- issue one default active API key on signup.
- show the full key once.
- never log the full key.
- never re-display the full key.

The GitHub OAuth app MUST be configured with a strict callback URL allowlist containing only:

```text
https://api.malibu.tech/auth/github/callback
```

Local development MAY use `http://localhost:{port}/auth/github/callback` as a separate OAuth app with its own callback registration.

The callback allowlist MUST be defined in `gateway.yaml` under `auth.oauth.callback_allowlist` and validated at gateway startup.

An empty callback allowlist MUST cause startup failure.

### 5.9 Account UI

The console at `https://malibu.tech/console` is the account UI. The gateway MUST NOT serve an account page. Its API MUST support:

- current account identity.
- default active key shown only at creation.
- key list with prefixes and status.
- key regeneration.
- key revocation.
- usage summary.
- quota remaining.
- rating widget.
- capacity/signup closed banner.

### 5.10 `GET /privacy`

Unauthenticated HTML page. MUST state honestly:

- Ordinary default-mode prompts and completions are plaintext to the gateway and the serving Mac.
- The opt-in SPEC-049 privacy class applies to chat completions only and requires the encrypting reference client. The gateway and coordinator cannot read request or response content, but the provider runtime reads plaintext to infer. Routing requires an enrolled provider with a freshly verified posture reporting an approved signed hardened runtime; the claims and residual risks remain those of SPEC-049, including modified-runtime posture forgery under the default device-bound assurance. Request metadata remains visible to relays.
- There is no zero-data-retention (ZDR) guarantee. `compliance.zdr` on the OpenRouter document is `false`.
- MacProvider does not train foundation models on buyer prompts.
- Request metadata needed for routing, quota, settlement, and D1a wholesale statements is retained for 14 days by default, matching the shipped coordinator `storage.request_log_retention_days` value (SPEC-005 §2.1b). Before an account's rows leave, its successful requests are kept as per-day, per-model request and token totals that D1a statements read; they hold no request id, prompt, or output. If an operator changes that configuration, the public page MUST be updated in the same change.

MUST NOT claim private inference for default mode, provider-blind inference, confidential compute, a hardware enclave, end-to-end encryption that excludes the provider, hardware attestation of provider machines, or a US datacenter region. The limited SPEC-049 privacy-class claims MUST remain distinct from default-mode disclosures.


### 5.11 `/v1/creator/*` self-serve creator proxy (v0.9.48, SPEC-043 0.3.0, #1880)

`/v1/creator/*` is the gateway surface for SPEC-043 self-serve private Trusted Pools. SPEC-043-R001/R005-R008/R010 own the operations and their rules; this section owns only the gateway contract.

1. **Authentication.** Every request MUST carry a valid account API key (§6), validated exactly as for chat. A missing, invalid, or revoked key, or a blocked account, gets the §6 error. Wallet-session bearers and demo tokens are refused with `403 permission_error` before any upstream call.
2. **Principal.** The gateway MUST drop every client-supplied header whose name starts with `X-MacProvider-Creator-` and MUST build a new upstream request that carries only `Content-Type`, `Idempotency-Key`, `X-Request-ID`, the gateway service token (§15 `coordinator.service_token`), and the verified principal: `X-MacProvider-Creator-Account-ID` (the key's account id), `X-MacProvider-Creator-Credential-ID` (the key id), and `X-MacProvider-Creator-GitHub-User-ID` when the account has a linked GitHub identity. No other client header is forwarded.
3. **Mapping.** `/v1/creator/<rest>` maps to the coordinator's `/internal/creator/trust-pools/<rest>` with the same method and query string. Only `GET` and `POST` are proxied. The request body is capped at 64 KiB and the upstream response at 1 MiB. The coordinator's status and JSON body are returned unchanged with `Cache-Control: no-store`. An unreachable coordinator, an oversized response, or an upstream `401` (the coordinator refusing the gateway service token after the caller's key already passed) returns `502 api_error` / `creator_upstream_error`.
4. **Scope.** The surface never selects a pool for chat, never changes quota or billing state, and is not listed in `/v1/models`. Its operations are Agreement acceptance, pool creation and signed-event submission, root-registration nonces, member admission and revocation, buyer grants, restrictive lifecycle, self-serve promotion, pool reads and exports, the owned-provider list, and the earnings read.

### 5.12 `/v1/stake` MALIBU stake allowance (v0.9.51, SPEC-050, #1062)

`GET /v1/stake` and `POST /v1/stake/lock`, `/v1/stake/unlock`,
`/v1/stake/overage` let an account stake MALIBU from providers it owns and see
its daily allowance. SPEC-050-R011 owns the authentication, the forwarded
principal, and the response fields; SPEC-050-R012 owns the disclosure text. The
gateway holds no stake or allowance state.

---

## 6. Identity and auth

### 6.1 GitHub OAuth

GitHub OAuth is the primary identity method.

The gateway MUST use web-app OAuth credentials, not device-flow credentials.

The gateway MUST create an account on first successful callback.

The gateway MUST bind exactly one account to each GitHub identity.

The account identity key MUST be stable across username changes.

The account record SHOULD store a provider-specific immutable ID, not only username.

The gateway MUST request only the `read:user` GitHub OAuth scope.

The `user:email` scope MAY be requested if email magic link is deferred and verified email is needed from GitHub.

Scopes for repository, organization, gist, or write access MUST NOT be requested.

The OAuth app's registered scope list MUST match this minimum scope set.

The GitHub OAuth app MUST be configured with a strict callback URL allowlist containing only `https://api.malibu.tech/auth/github/callback` for production.

The gateway MUST reject callbacks whose `redirect_uri` does not exactly match an allowlisted value.

Local development MUST use a separate OAuth app when using `http://localhost:{port}/auth/github/callback`.

The allowlist MUST be configured at `auth.oauth.callback_allowlist`, and an empty list MUST fail gateway startup.

A sign-in MUST end at an address in `auth.oauth.return_to_allowlist`. A start without a `return_to` parameter MUST redirect to the console's sign-in, which shows the §12.6 disclosure; an address not in the list MUST be refused. The redirect carries a single-use handoff token, and the API key is created only when that token is exchanged.

### 6.2 Email magic link

Email magic link is secondary.

Email magic link MUST ship only if a practical free tier is available with low operator-onboarding cost.

Acceptable candidate providers include Resend, SendGrid, and Postmark.

If no practical free tier is available for v1, the spec-compliant behavior is:

- ship GitHub OAuth only.
- omit `/auth/email/callback`.
- document email magic link as deferred to v0.2.

### 6.3 Account uniqueness

The gateway MUST enforce one account per identity.

Multiple identities MAY be linked to one account in a later version.

v1 MAY keep GitHub and email accounts separate if identity linking is deferred.

### 6.4 API key shape

API keys MUST start with:

```text
mp_
```

The random portion of every API key MUST contain at least 256 bits of entropy drawn from a cryptographically secure pseudo-random number generator before base64url encoding.

The encoded form MUST preserve at least 256 bits of effective entropy and MUST NOT truncate the random portion.

The fixed `mp_` prefix is in addition to the random portion.

The full key MUST be shown once at issuance.

The full key MUST NOT be logged.

The full key MUST NOT be stored.

The full key MUST NOT be redisplayed.

### 6.5 Key hashing

The server MUST store only a SHA-256 hash or HMAC of the secret.

HMAC is preferred if an operator-managed secret is available.

The hash lookup column MUST be indexed.

The key prefix MAY be stored for UI identification.

### 6.6 Key lifecycle

On signup, the gateway MUST issue one active key by default.

The account MAY have multiple active keys.

Regeneration MUST create a new key.

Key regeneration MUST NOT affect usage history, quota state, or feedback history.

Revocation MUST make the old key unusable.

Revocation MUST take effect within 60 seconds across all gateway components.

Storage-layer revocation MUST be observed by validation immediately on the next request.

Any caches MUST invalidate within 60 seconds.

Multi-instance deployments after the D1 storage migration MUST honor the same bound across all instances.

Revocation MUST NOT reveal the full key.

Key issuance records MUST be immutable.

### 6.7 Auth failure semantics

Missing bearer token on an authenticated-only endpoint MUST return 401.

Invalid bearer token MUST return 401.

Revoked key MUST return 403.

Blocked account MUST return 403.

Disabled signup does not disable existing keys unless a kill switch says so.

### 6.8 Demo token semantics

`X-Demo-Token` identifies front-door demo sessions.

The demo token MUST NOT be treated as an account key.

Demo tokens MUST use HMAC-SHA256 signatures with an operator secret stored at `auth.demo.signing_secret` in `gateway.yaml`.

Static shared demo secrets are forbidden.

Token format:

```text
{base64url(payload)}.{base64url(hmac)}
```

Payload JSON MUST include:

```json
{"v":2,"sid":"<128-bit hex>","ip":"1.2.3.4","iat":1710000000,"exp":1710086400}
```

(`v: 1` tokens without `sid` remain accepted until expiry.) For IPv6 clients, the `ip` value MAY be the `/64` prefix instead of the full address.

The HMAC MUST be computed over the payload bytes using `auth.demo.signing_secret`.

The gateway MUST issue tokens from:

```text
POST /auth/demo-session
```

`POST /auth/demo-session` MUST also set a `HttpOnly`, `SameSite=Lax`, `Path=/` (and `Secure` on HTTPS public URLs) binding cookie `mp_demo_session` whose HMAC is domain-separated (`demo-cookie-v1:`) and binds the same `sid` and `exp`. Demo-capable endpoints (`/auth/demo-session`, `/v1/chat/completions`, `/v1/models`, `/v1/feedback`) MUST emit `Access-Control-Allow-Credentials: true` for allowlisted origins while `/v1/status` keeps `Access-Control-Allow-Credentials: false`.

`POST /auth/demo-session` MUST be rate-limited per IP, default 10 requests per IP per hour.

The token maximum TTL is 24 hours.

Validation MUST check signature and expiry, and MUST either:
1. Verify a supplied `mp_demo_session` cookie (failing closed with `401 invalid_demo_token` without IP fallback if invalid, expired, or mismatched), accepting across client IP/subnet changes when both token and cookie share the verified `sid`; or
2. When no `mp_demo_session` cookie is present, enforce a `/24` IPv4 or `/64` IPv6 subnet match between the token `ip` and request client IP.

The operator MAY rotate `auth.demo.signing_secret`; existing demo tokens and binding cookies invalidate immediately.

The gateway MUST combine demo token identity with the bound session/IP for quota enforcement.

---

## 7. Quotas and rate limits

### 7.1 Defaults

Default quotas:

- Account daily total tokens: 100,000.
- Demo daily total tokens per IP: 1,000.
- Per-account concurrent requests: 4.
- Per-account request-start rate: 30 requests per second per gateway instance.
- Per-IP signup issuance per day: 3 accounts.
- Authenticated max tokens per request: 32,768.
- Demo max tokens per request: 512 unless configured otherwise.

All defaults MUST be configurable in `gateway.yaml`.

### 7.2 Token accounting

The gateway MUST record prompt tokens, completion tokens, and total tokens when available.

If the provider response lacks usage, the gateway MUST estimate usage deterministically.

The estimation method MUST be documented in implementation notes.

Quota decisions MAY use preflight estimates before forwarding.

Final usage events MUST record whether token counts were provider-reported or gateway-estimated.

Coordinator-side slot queue wait is routing latency, not token usage or provider billable work. If a coordinator waits for an otherwise eligible provider's `slots_free` to recover before dispatch, the wait MAY be recorded for latency diagnostics, but it MUST NOT create buyer debit, provider payout, prompt tokens, completion tokens, or non-zero usage settlement by itself. Expired queued requests that return the §7.8 capacity shed (or its `503` form) remain failed requests under the refund policy below.

Quota enforcement MUST use a reservation ledger to prevent concurrent over-spend.

For each admitted request, the gateway:

1. Reads the account's current daily reservation total via a transactional `SELECT ... FOR UPDATE` or storage-layer equivalent atomic primitive.
2. If `current_reserved + max_tokens_for_request <= daily_quota`, inserts a reservation row keyed by `(account_id, request_id)` and commits.
3. If the request completes, settles the reservation to actual `prompt_tokens + completion_tokens` and writes an immutable usage event.
4. If the request fails, refunds or settles the reservation according to the streaming and upstream-error policy below.

For SQLite v1, the storage-layer equivalent of `SELECT ... FOR UPDATE` MUST be `BEGIN IMMEDIATE` transactions around the reservation check and insert.

Minor overshoot up to `max_tokens_per_request` is acceptable only in the event of system failure between reservation and settlement.

Failed reservations MUST expire and be reclaimed by a reaper job within 24 hours.

(v0.9.74) On startup, before it accepts connections, the gateway MUST expire every active quota reservation without a settlement hold, and every active concurrency reservation, created before the process started (compared to the whole second; a row from the start second is left to the reaper). The quota transition MUST be the reaper's: status `expired`, zero settled tokens. The gateway is the only writer of both tables, so such a row belongs to an exited process whose stream is gone. Rows with a settlement hold stay with the SPEC-022 reconciler. Rows bound to a wallet-session reservation stay with the wallet-session recovery. A failed sweep MUST NOT stop startup; the reaper still reclaims the rows.

For streaming requests (`stream: true`), the gateway MUST reserve `max_tokens` or the configured per-request cap, whichever is smaller, before forwarding.

For both streaming and non-streaming requests, the gateway MUST send that same
resolved completion budget to the coordinator in the gateway-authenticated
`X-MacProvider-Internal-Max-Output-Tokens` header. It MUST NOT synthesize
`max_tokens` in the JSON body: omitted/null remains omitted/null for prompt-hash
canonicalization. The coordinator and provider apply the out-of-band ceiling
before inference as specified by SPEC-001 v1.9.27 and SPEC-002 v1.6.4.

On SSE completion after a provider `[DONE]` chunk, settlement MUST adjust the reservation to actual usage as reported by the provider, subject to the symmetric streaming clamp policy below.

#### 7.2.1 Prompt-token estimates (v0.9.54)

The gateway and coordinator have no tokenizer. Three prompt-token estimates
exist, and they MUST NOT be conflated.

Both class-weighted estimates walk the decoded JSON text of the request body
(every string, object key and scalar literal; no quotes, separators or escape
sequences) and price each character in milli-tokens. A run of ASCII letters and
digits is priced as one unit: a letters-only run costs `ceil(n * 1000 /
letter_divisor)` for its first `long_run` letters plus `ceil(rest * 1000 /
long_divisor)`; a digits-only run costs the digit weight per digit; a run with
both letters and digits (identifiers, hex, base64) costs the mixed weight per
character. Every other character costs its class weight. The sum is rounded up
to whole tokens.

| Class | Upper weight | Central weight |
|---|---:|---:|
| Letters-only run divisor | 2.5 letters per token | 4.5 letters per token |
| Letters beyond the first 12 of a run (upper only) | 1.5 letters per token | n/a |
| Mixed letter-digit run, per character | 1.0 | 0.5 |
| Digit in a digits-only run | 1.2 | 0.9 |
| Space | 0.25 | 0.1 |
| `\n`, `\r`, `\t` | 1.0 | 0.5 |
| Other ASCII (punctuation, controls) | 1.0 | 0.5 |
| 2-byte UTF-8 character | 1.1 | 0.22 |
| 3-byte UTF-8 character | 2.2 | 0.45 |
| 4-byte UTF-8 character | 3.0 | 2.0 |

The weights were calibrated against the Qwen3.6 tokenizer (the OpenRouter
listing model) on 23 corpora: prose, Go, Swift and Python code, JSON, digits,
CSV, hex, base64, random letters, common and rare Chinese, Russian, emoji,
indented code, punctuation, and random Cyrillic, Greek, Arabic, Hangul,
hiragana, Latin-1 and letter-punctuation strings. The upper estimate, taken as
`max(ceil(bytes/4), upper)`, is at or above the tokenizer count on every
corpus: about 1.7-2x on prose, code and JSON, 1.0-1.5x on digits, hex, base64
and random strings, and about 4.5-5x on Chinese and Russian prose, whose holds
grow accordingly. The central estimate is at or below the tokenizer count on
every corpus, and 0.9-1.0x on prose, code, JSON, Chinese and Russian. The
gateway and the coordinator MUST use identical weights; a test fails when the
two copies of the estimator or its golden table differ.

1. **Prompt reservation** (gateway quota hold and usage validation cap;
   coordinator independent bound on a provider's reported `prompt_tokens`):
   `max(ceil(bytes/4), upper estimate) + 64`, the same formula at the gateway
   and the coordinator. A provider-reported count above it is charged at it,
   as before. The reservation is never smaller than the pre-v0.9.54
   `ceil(bytes/4) + 64`.
2. **Context-fit estimate** (coordinator routing and provider preflight): the
   central estimate, minimum 1, or `floor(bytes/4)` when the body is not valid
   JSON. It decides whether a provider's advertised context can hold the
   prompt. The provider's tokenized `context_length_exceeded` check remains
   authoritative.
3. **Billed fallback estimate**: `ceil(bytes/4)` when the provider reports no
   usage (gateway) or the coordinator's byte estimate, unchanged.

#### Streaming completion-token symmetric clamp (#255 downward, #278 upward)

The gateway runs two checks on every successful streaming settlement, sharing the SAME pure-absolute clamp window:

- Let `observed = ceil(bytes_emitted_so_far / 4)` (the existing § 7.2 disconnect-fallback heuristic).
- Let `reported = usage.completion_tokens` (provider's tokenizer count from the final usage chunk).
- Let `clampFloorTokens = 2`, `clampCeilingTokens = 20` (shared constants; no direction-specific tuning).

**Downward direction (#255, 2026-06-29): provider reported more than observed.**

- Let `overshoot_down = reported - observed`.
- Clamp DOWN to `observed` iff `clampFloorTokens < overshoot_down ≤ clampCeilingTokens`.
- In-window: usage event records `token_source = "gateway_estimated"`, preserves provider's reported `prompt_tokens`.

**Upward direction (#278, 2026-06-30): byte-estimator ran higher than reported.**

- Let `overshoot_up = observed - reported`.
- Clamp UP to `reported` (i.e. trust the provider's tokenizer) iff `clampFloorTokens < overshoot_up ≤ clampCeilingTokens`.
- In-window: usage event records `token_source = "provider_reported"`, preserves provider's reported `prompt_tokens` AND `completion_tokens`.

**Outside the window the gateway MUST NOT clamp:**

- `overshoot ≤ 2` (either direction): benign tokenizer noise (EOS / chat-template stop tokens that count as completion but never stream as delta content; or sub-byte rounding noise in the `ceil(N/4)` estimator). Existing settlement source applies — downward branch trusts the provider (`provider_reported`); upward branch trusts the byte estimate (`gateway_estimated`).
- `overshoot > 20` (either direction): too large to be tokenizer noise. Downward: density mismatch — byte-based estimate is unreliable on dense content (CJK, code, short-token text where 1 token < 4 bytes); clamping would risk under-billing the provider for legitimately generated content; trust provider (`provider_reported`). Upward: stream truncation or zero-report-fraud guard — the provider's usage chunk plausibly under-reports content actually generated; trust byte estimate (`gateway_estimated`).

When EITHER clamp fires, the gateway SHOULD emit a structured log line carrying `request_id`, `account_id`, `reported`, `observed`, `overshoot`, `window_floor`, `window_ceiling`, and `outcome` for audit visibility. The log MESSAGE field MUST distinguish direction (e.g. "clamped over-reported" vs "clamped under-reported").

The pure-absolute window is a deliberate trade and applies symmetrically. A percentage-scaled ceiling (50% × observed in earlier #255 drafts) was rejected because it still false-positive-clamped moderate-density legitimate reports (e.g. observed=225 byte-tokens with a legitimate 300-token actual count fell inside a percentage window and got clamped). The fixed 20-token ceiling caps the per-request adversarial exposure at 20 tokens regardless of completion size in EITHER direction, and trusts the more-reliable source for any overshoot large enough to plausibly reflect a real disagreement.

Skim surfaces NOT closed by the clamp (symmetric in both directions):

- `overshoot ≤ 2`: trusted as benign noise. Bounded; no structured-log emission. A provider can over- or under-report by up to 2 tokens per request without triggering the clamp.
- `overshoot > 20`: trusted as legitimate density / truncation. A provider can over- or under-report by any amount above 20 tokens (bounded only by `max_tokens`) without triggering the clamp.

Only the `3 ≤ overshoot ≤ 20` band (either direction) is both clamped and structured-log-visible for triage. Closing the residual skim surfaces requires a tokenizer-grounded observation (replacing the byte heuristic) — out of scope.

For streaming requests where the buyer disconnects mid-stream, the gateway settles the daily-quota reservation as follows:

1. The gateway sends a `cancel_request` to the coordinator, which forwards it to the provider, per the existing cancellation path.
2. The provider responds with `inference_response_end` carrying a `usage` field per SPEC-001 v1.2.3 § 6.6. The gateway MUST settle the reservation to `usage.prompt_tokens + usage.completion_tokens`, the exact tokens the provider actually consumed and emitted.
3. If the provider's `inference_response_end` omits the `usage` field, the gateway MUST fall back to `estimated_completion_tokens = ceil(bytes_emitted_so_far / 4)` plus the original prompt-token reservation. This fallback covers pre-v1.2.4 phase3-binaries, including v1.2.0 through v1.2.3, which do not guarantee usage on cancel. The 4-bytes-per-token constant remains the documented coarse approximation for English-leaning content.

Once all production-active providers run phase3-binary v1.2.4 or later, the estimation fallback path becomes unreachable in practice. A future SPEC-006 patch, v0.6 candidate, may remove the fallback when the operator confirms no pre-v1.2.4 binaries remain in the pool.

On 502 or 504 from the provider, Section 17's refund matrix applies.

On 503 where no provider was reached and the request was never forwarded, the reservation MUST be refunded in full.

The guiding rule is that quota is debited only for work the provider actually performed.

Disconnect fallback estimation is a coarse approximation for English-leaning content. The gateway MUST record in the usage event whether completion tokens were provider-reported or gateway-estimated.

### 7.3 Daily windows

The default daily quota window MUST be UTC calendar day unless configured otherwise.

`X-RateLimit-Reset` MUST identify the reset time as a Unix timestamp.

The docs MUST explain reset behavior.

Rate-limit headers MUST reflect post-decision quota state. For admitted requests this means after reservation; for rejected requests this means after the failed admission decision without subtracting rejected work.

Request-start token buckets are preflight abuse-shedding controls, not quota ledgers. A request rejected by the request-start bucket MUST NOT create a quota reservation, usage event, coordinator request, buyer debit, or provider payout. In v1 the bucket is process-local, so the limit applies per gateway instance rather than globally across all replicas.

### 7.4 Quota enforcement order

The gateway SHOULD enforce in this order:

1. all-public-api kill switch.
2. demo-only kill switch for demo traffic.
3. request body size limit.
4. auth or demo classification.
5. account/key status.
6. request-start rate bucket for chat completions.
7. signup closed state for signup paths.
8. per-request caps.
9. quota availability, after SPEC-050 allowance admission for API-key plaintext and relay-blind requests (SPEC-050-R007).
10. concurrency reservation.
11. coordinator availability.

### 7.5 Concurrency

The gateway MUST enforce per-account concurrency outside in-process memory.

The v1 implementation MAY use SQLite transactional reservations.

A reservation MUST expire or be released on request completion, timeout, or cancellation.

If the account has 4 active requests and the cap is 4, the fifth request MUST return 429 by default. Operators MAY tune the cap in `gateway.yaml`.

### 7.6 Request-start rate exceeded response

When the per-account request-start token bucket is exhausted before the first coordinator attempt, the gateway MUST return 429 before forwarding to the coordinator. If an already-admitted request exhausts the bucket while deciding whether to retry a transient coordinator response, the gateway MUST NOT make the extra retry attempt and MAY relay the current coordinator response.

The error code SHOULD be:

```text
account_request_rate_exceeded
```

The response MUST include `Retry-After`.

The gateway SHOULD emit a structured log line with at least `request_id`, `account_id`, `limit_rps`, and `retry_after_s`.

### 7.7 Quota exhausted response

When quota is exhausted, the gateway MUST return 429.

The error code SHOULD be:

```text
quota_exhausted
```

The error type MUST be `insufficient_quota` (v0.9.82), the type Codex reports
as a quota error. The response MUST include `X-RateLimit-Reset`. `retryable` is
`false` and no `Retry-After` is sent, since the refill can be a day away
(v0.9.79).

When an account's SPEC-050 allowance cannot cover a request and its overage
setting is off, the gateway returns `429 insufficient_quota` with code
`allowance_exhausted` and `X-RateLimit-Reset` at the next 00:00 UTC. When the
coordinator cannot answer and the account's last known overage setting is off,
it returns `503 api_error` with code `allowance_unavailable`. SPEC-050-R007 and
SPEC-050-R014 own both.

When an account has a SPEC-052 balance that cannot cover a request past its free
quota, the gateway returns `402 insufficient_quota` with code
`insufficient_balance` (`retryable` `false`).

### 7.8 Bounded slot queueing

The gateway MUST NOT queue requests indefinitely waiting for provider slots.

For non-pinned requests, the coordinator MAY hold a request in a bounded pre-dispatch slot queue when at least one otherwise eligible `ready` provider for the model reports `slots_free=0` or is under a capacity safety hold, or while that provider is draining waiters already admitted during a zero-slot observation. The queue MUST be FIFO per `provider_id` within each lane, MUST cap pending plaintext waiters per `provider_id` at 4 or the provider's advertised `slots_total`, whichever is larger, and MUST use a total deadline no longer than 10 seconds. The coordinator MUST NOT use this queue to park requests that are blocked only because the coordinator has already reserved the provider's positive `slots_free` capacity for other in-flight selections and there is no existing zero-slot queue for that provider; those same-moment overflow requests MUST shed immediately as the capacity shed below. Every reservation and blocking check (direct, queued head, pinned, relay-blind and private-provider selection) MUST read the provider's live `slots_free` (0 under a capacity safety hold) under the slot-queue lock, not the selection snapshot.

A coordinator-local reservation of advertised `slots_free` MUST be released once the selected provider has accepted the request (successful WebSocket relay start, or HTTP response headers from the provider). Accept consumes one seat from the coordinator count, and that consume and the reservation release MUST be observed together, so no selector counts one request twice. Failover and retry MUST release before selecting the next route. While forwarded chats the coordinator dispatched are in flight, or until a ready report after they finish, the coordinator owns occupancy: while chats are in flight a provider report MUST NOT lower the coordinator count, because the provider retires a chat only after sending its end frame. After the last one finishes, the coordinator MAY ignore one ready report lower than its count (built before the provider retired the finished chats) and MUST apply the next consecutive lower report, so a genuine capacity drop is never ignored for more than one report. Explicit refusal and thermal reports lower capacity at once.

A provider `error_queue_full` refusal means no inference ran. The coordinator MUST return the refused attempt's seat to its count and MUST hold routing to that provider until its next forwarded completion, or until a ready report with free seats when nothing is in flight. While other forwarded chats are open on that provider, the refused non-pinned request MAY wait in that provider's slot queue for at most one queue deadline before it is excluded like any other fault. Thermal holds still last until a ready report.

**Capacity shed.** If the model has at least one serving-capable provider but none can take the request, return `429` with `code: no_provider_available`, `type: rate_limit_exceeded`, `retryable: true` and `Retry-After: 1`. This covers four cases: no slot became available before the bounded queue deadline, the queue was at its cap, reservations already claim every free seat, or the provider refused with `error_queue_full` or relay backpressure and no alternate route exists. The capacity shed is a pre-dispatch outcome. A dispatched attempt behind it stays an unbilled `503` attempt row, and the response carries the no-prior-dispatch marker exactly as the `503` it replaces did. If the only candidate leaves `ready` state, or no serving-capable provider exists, return `503 no_provider_available`.

**Pinned lane.** Relay-blind and privacy-class chats wait only on their reserved session, in a second lane of the same per-provider queue (SPEC-049-R029). Its cap is half the plaintext cap, at least 1. Neither lane counts against the other's cap. While both lanes wait, queue grants alternate between them, so each gets at least every other grant.

Plaintext requests pinned by provider or session routing headers MUST NOT enter this queue. This does not cover relay-blind and privacy-class chats bound to a reservation, which use the pinned lane above. If the pinned target is full or reservation-blocked, return the capacity shed. If it is otherwise not routable, return 503.

Wholesale partner accounts (`auth.wholesale_account_ids`) MAY enter this queue because they are non-pinned traffic. A coordinator capacity shed reaches them as the same `429`. A coordinator `503 no_provider_available` MUST still be translated at the gateway to `429` with `retryable: true` and a `Retry-After` hint. OpenRouter scores HTTP 503 against uptime; 429 is capacity-shed.

**Capability header and version skew.** The coordinator MUST write the capacity shed as `429` only when the request carries `X-MacProvider-Capacity-Shed-429: 1`. The gateway MUST send it on every coordinator chat request. A request without it MUST receive the pre-v0.9.49 `503 no_provider_available` for the same outcome, with the same message, request-log status and no-prior-dispatch marker as before, because an older gateway settles an unknown `429` as a provider error. The header changes only the status shape of the caller's own request, so it is not gated on the service token.

**Capacity status table (canonical).** Every other status statement in this spec defers to this table. "Header" is `X-MacProvider-Capacity-Shed-429: 1` on the coordinator request; the gateway always sends it.

| Case | Coordinator, header | Coordinator, no header | Buyer via gateway |
|---|---|---|---|
| Public, non-streaming or streaming: serving-capable providers exist, all full (queue deadline, queue cap, reservations claim every seat, or `error_queue_full` / relay backpressure with no alternate) | `429 no_provider_available`, `rate_limit_exceeded`, `Retry-After: 1`, marker | `503 no_provider_available`, marker | `429`, `Retry-After`, refunded under the marker |
| Wholesale, same case | `429` as above | `503` as above | `429` (passed through, or the `503` rewritten), refunded under the marker |
| Pinned provider or session, target full or reservation-blocked | `429` as above | `503` with the pinned message | `429` (public and wholesale) |
| Pinned provider or session, target otherwise not routable | `503 no_provider_available` | `503 no_provider_available` | `503` public, `429` wholesale |
| No serving-capable provider for a known model | `503 no_provider_available` | `503 no_provider_available` | `503` public, `429` wholesale |

Attempt rows for dispatched attempts behind any of these terminals stay unbilled `503` rows. Streaming requests reach these terminals only before the first byte; after it, the stream ends per §5.4.

If the account concurrency cap is reached, return 429.

---

## 8. Provider transparency

### 8.1 Publicly visible provider data

Buyers MAY see:

- model identifiers.
- provider_count.
- total_slots.
- slots_free on `/v1/status`.
- max_context_tokens.
- aggregate degraded state.
- aggregate pool counts.

### 8.2 Hidden provider data

Buyers MUST NOT see:

- stable provider IDs.
- assigned session IDs.
- provider hostnames.
- provider IP addresses.
- geographic location.
- provider RAM.
- provider CPU.
- endpoint URLs.
- tunnel URLs.
- operator identity.
- individual provider contribution counters.
- provider earnings.
- provider payouts.

### 8.3 Header scrubbing

The gateway MUST strip inbound buyer-supplied coordinator routing headers before forwarding:

- `X-MacProvider-Provider`
- `X-MacProvider-Session`
- `X-MacProvider-Pref`
- any other `X-MacProvider-*` header not on a documented allowlist

Buyers MUST NOT be able to influence provider selection through these headers.

The current coordinator may emit route headers such as provider or route identifiers.

The gateway MUST remove any upstream header that discloses provider identity before returning the response to buyers.

The explicit outbound strip list is:

- `X-MacProvider-Provider`
- `X-MacProvider-Route`
- any other `X-MacProvider-*` response header not on a documented response-pass-through allowlist

The documented response-pass-through allowlist is:

- `X-MacProvider-Receipt`, emitted by SPEC-015 v0.1.3 non-streaming
  receipt-capable providers and forwarded unchanged by the gateway.
- `X-MacProvider-Streaming-Mode`, the SPEC-018 AC-45 buyer-visible
  streaming-mode diagnostic set by the coordinator on streaming `200`
  responses. The gateway MUST forward it only when its value is one of
  the four canonical AC-45 values — `incremental`, `buffered_kill_switch`,
  `buffered_provider_downgrade`, or `buffered_tool_selection` — and MUST drop
  any other value rather than forward it verbatim (defense-in-depth: the value is coordinator-set,
  but the allowlist prevents a compromised or misconfigured upstream from
  smuggling arbitrary header content past the `X-MacProvider-*` strip). The
  header is observation-only (SPEC-018 §10d.4); buyers MUST NOT use it for
  negotiation.
- `X-MacProvider-Engine` (v0.9.34, §5.4.2), the coordinator-recorded
  runtime class of the serving provider. The gateway MUST forward it only
  when its value is byte-exactly `mlx_cache`, `llamacpp_loopback`,
  `lmstudio_loopback` (v0.9.37), `mlxlm_loopback` (v0.9.35),
  `ollama_loopback`, `omlx_loopback` (v0.9.38), `tensorfold_loopback`
  (v0.9.90), or `vllm_loopback` (v0.9.91), and MUST drop any other
  value.

The inbound `X-MacProvider-Engine-Select` buyer header (§5.4.2) is read by
the gateway and never forwarded verbatim; the gateway emits the internal
`X-MacProvider-Internal-Engine` itself.

The gateway MAY expose a public request ID.

The gateway MAY expose a public model ID.

### 8.4 Aggregation

If multiple providers serve the same model, the buyer sees one model entry.

`provider_count` is the count of eligible providers for that model.

`total_slots` is the sum of total slots across eligible providers for that model.

`slots_free` is the sum of free slots across eligible providers for status responses.

`max_context_tokens` is the maximum advertised context across eligible providers for that model.

---

## 9. Kill switches

### 9.1 `kill_switch.demo_only`

When `kill_switch.demo_only` is true:

- unauthenticated demo chat MUST return 503.
- authenticated API traffic MUST continue.
- `/v1/status` MAY remain available.
- `/v1/models` MAY remain available.
- signup MAY remain available unless a capacity tier closes it.

The response message SHOULD say the demo is paused while API keys still work.

### 9.2 `kill_switch.all_public_api`

When `kill_switch.all_public_api` is true:

- all public API requests MUST return 503.
- chat completions MUST return 503.
- demo traffic MUST return 503.
- authenticated traffic MUST return 503.
- signup SHOULD show beta paused or closed.
- `/v1/status` MAY return a minimal status explaining beta paused, but MUST NOT leak internals.

The response message SHOULD be friendly and explicit:

```text
Mac Provider beta is paused while capacity catches up. Please retry later.
```

### 9.3 Runtime toggling

Kill switches MUST be togglable without restarting the gateway.

Acceptable mechanisms:

- reload `gateway.yaml` on signal or file watch.
- operator-only `/admin/kill-switch` endpoint.
- storage-backed runtime config row.

The implementation MUST document the chosen mechanism.

Kill-switch activation latency MUST be measurable.

Activation MUST take effect within 5 seconds across all in-flight and new requests.

Kill-switch state MUST persist across gateway restarts.

Admin endpoint mutations MUST write the new state to `gateway.yaml` and update in-memory state.

On gateway startup, kill-switch state MUST be read from `gateway.yaml`.

SIGHUP MUST trigger re-read of `gateway.yaml`.

---

## 10. Capacity-burst protection

### 10.1 Mechanical tiers

Capacity-burst tiers MUST be executed mechanically by monitoring jobs.

Capacity-burst tiers MUST NOT depend on discretionary operator judgment once signals are recorded.

Operator input may be a signal only where explicitly defined, such as operator self-reported reactive-ops time.

### 10.2 Tier 1: close signups

Tier 1 fires when any configured signal is true:

- Pearl VPS sustained CPU over 70% for 4 hours.
- Coordinator memory over 80%.
- Bandwidth over 70% of VPS quota.
- Any provider explicitly requests reduced load.
- Projected monthly cost reaches 80% of `capacity.monthly_budget_usd`.

Signal measurement MUST follow this table:

| Signal | Source | Sample cadence | Aggregation window | Threshold | Hysteresis |
|---|---|---:|---:|---|---|
| CPU | `/proc/stat` on Linux or `host_processor_info` on macOS | 10s | rolling 4h mean | 70% | 5% below for de-escalation |
| Memory | `/proc/meminfo` available_kb / total_kb | 10s | rolling 1h mean | 80% | 5% below |
| Bandwidth | nginx access logs `bytes_sent` aggregated | 60s | rolling 24h | 70% of VPS quota | 10% below |
| Provider feedback | `/admin/provider-feedback` POST events | event-driven | 7-day count | 1+ event | manual clear required |
| Cost | sum of VPS, email, and storage projected against `capacity.monthly_budget_usd` | hourly | current month | 80% / 100% | 10% below |
| Provider drops | coordinator `/poolz` `summary.total_providers` series | 60s | rolling 48h | 2+ drops | 48h since last drop |
| Operator load | `/admin/operator-load` POST events | event-driven | 7-day | >70% of any week | manual clear |

Every signal MUST emit an audit event on threshold crossing.

Tier 1 action:

- signup page returns closed status.
- OAuth callbacks MUST NOT issue new accounts unless they complete an already-started flow within a short grace window.
- existing users continue at current quotas.
- front door shows signup closed state.

### 10.3 Tier 2: quota tighten

Tier 2 fires when:

- Tier 1 has been active for 7 or more days.
- at least one Tier 1 signal is still firing.

Tier 2 action:

- all account daily quotas reduce by 50% through config or capacity policy.
- front door shows capacity tightening banner.
- existing users remain authenticated.
- usage endpoint reports the effective lowered quota.

### 10.4 Tier 3: hard pause

Tier 3 fires when any configured signal is true:

- monthly cost exceeds `capacity.monthly_budget_usd`.
- two or more providers drop within a 48-hour window.
- operator self-reports reactive-ops time over 70% of any week.

Tier 3 action:

- set `kill_switch.all_public_api` true.
- public API returns 503 with beta-paused message.
- pool gets to rest.
- signup is closed.

Tier 3 MUST NOT contain a deprecation clause.

Tier 3 MUST NOT require project shutdown.

### 10.5 Capacity expansion branch

At any tier, operator may choose to:

- raise budget cap.
- upgrade Pearl VPS.
- recruit more providers.

Choosing capacity expansion MAY reverse the active tier without requiring root-cause resolution.

The reversal MUST be recorded as an audit event.

If capacity expansion raises `capacity.monthly_budget_usd`, the budget-cap mutation MUST emit an audit event with old value, new value, and actor.

Automatic de-escalation: when all signals that triggered a tier stop firing for a configurable cooldown, default 1 hour, the monitoring job MUST de-escalate to the previous tier.

De-escalation from Tier 3 to Tier 2 requires the additional condition that the capacity-expansion off-ramp was not taken; otherwise the system may return directly to Tier 0.

Manual de-escalation by the operator is permitted via `/admin/capacity-tier` POST with operator key.

Every de-escalation MUST emit an audit event with signal state and elapsed time below threshold.

### 10.6 Capacity signal storage

Capacity signals MUST be recorded as append-only events.

Tier changes MUST be recorded as audit events.

The gateway MUST expose enough operator-only data to explain which signal triggered the tier.

SPEC-006 gateway capacity-burst tiers (Tier 0/1/2/3) are independent from SPEC-002 coordinator admission tiers (`pinned`, `provisional`, `rejected`). SPEC-006 capacity tiers control buyer-side admission, quotas, signup state, and kill switches at the gateway. SPEC-002 admission tiers control provider-side admission at the coordinator. A SPEC-006 Tier 3 hard pause MUST NOT mutate SPEC-002 admission state. SPEC-002 provider exhaustion MUST NOT trigger SPEC-006 tier escalation directly; SPEC-006 observes provider-availability signals through `/poolz` and escalates only under its own thresholds.

---

## 11. User feedback

### 11.1 Rating scale

Rating scale is:

- 1 = bad.
- 2 = average.
- 3 = good.
- 4 = excellent.

The gateway MUST reject ratings outside 1 through 4.

### 11.2 API endpoint capture

`POST /v1/feedback` is required for v1.

It is authenticated.

It captures optional per-session or per-request ratings.

It is idempotent when `request_id` is provided.

### 11.3 Dashboard widget capture

A persistent dashboard or account widget is required for v1.

The widget captures overall experience.

The widget MUST call `POST /v1/feedback` with `scope: "account"` explicitly, or MAY use a thin account-specific feedback endpoint if implementation documents it.

The storage result MUST still be an append-only feedback event.

### 11.4 Chat playground capture

The Vercel demo MAY prompt the user for a rating after N exchanges.

This is recommended but not normative for v1.

Anonymous playground ratings MUST be stored as anonymous or demo-principal feedback events.

### 11.5 Aggregation

Feedback aggregation MUST support:

- 7-day rolling distribution.
- 14-day window comparison.
- count by rating.
- share of ratings that are 1 or 2.
- optional comment sampling for operator review.

Operator-readable aggregation endpoint:

```text
/admin/feedback-summary
```

This endpoint MUST NOT be exposed publicly at `api.malibu.tech` without operator auth.

The endpoint MUST support `?window=7d` and `?window=14d`; missing `window` defaults to `7d`.

Response shape:

```json
{
  "window_start": "2026-05-21T00:00:00Z",
  "window_end": "2026-05-28T00:00:00Z",
  "rating_count": 42,
  "mean": 3.1,
  "distribution": {"1": 3, "2": 6, "3": 20, "4": 13},
  "by_scope": {
    "request": {"rating_count": 10, "mean": 3.0},
    "session": {"rating_count": 5, "mean": 2.8},
    "account": {"rating_count": 20, "mean": 3.2},
    "playground": {"rating_count": 7, "mean": 3.0}
  },
  "trend": {
    "7d_share_1_2": 0.21,
    "14d_share_1_2": 0.18,
    "delta_pct": 16.7
  },
  "comment_samples": [
    {"rating": 2, "comment": "optional text", "scope": "request", "timestamp": "2026-05-28T00:00:00Z"}
  ]
}
```

A single account submitting multiple ratings with the same `request_id` counts only the most recent event for aggregation.

Each distinct rating event has equal weight after idempotency.

`comment_samples` MUST contain the 20 most recent non-empty comments at most.

### 11.6 Iteration signal

The operator MUST review root cause when the 7-day share of ratings 1-2 exceeds 40% in any window containing at least 20 distinct rating events.

This trigger fires automatically via an `/admin/feedback-summary?window=7d` poll executed by the monitoring job at minimum hourly cadence.

There is no MUST-pivot trigger.

There is no MUST-deprecate trigger.

The rating data replaces the previous falsification deprecation mechanism.

---

## 12. Front door contract

### 12.1 Existing state

The existing Vercel demo under `beta/web/` currently calls direct provider tunnel URLs for M1 and M4.

SPEC-006 front-door work MUST repoint demo chat traffic to:

```text
https://api.malibu.tech/v1/chat/completions
```

### 12.2 Gateway endpoints consumed by front door

The front door MUST be able to consume:

- `GET /v1/models` for model list.
- `GET /v1/status` for status panel.
- `POST /auth/demo-session` to obtain HMAC-signed demo tokens.
- `POST /v1/chat/completions` with `X-Demo-Token` for demo chat.
- GitHub OAuth start URL for "Get API key".
- account API endpoints for usage and keys.
- `GET /v1/usage` for authenticated usage.
- `POST /v1/feedback` for rating widget.

For status-panel model rows, per-model `degraded` is defined normatively in SPEC-002 v1.1.4 § 4, FR-B1. The front door consumes the gateway's computed field and MUST NOT derive a competing definition.

The front door MUST render top-level `status: "idle"` as friendly no-awake-provider copy. It MUST NOT present `idle` as a hard outage, red infrastructure error, or coordinator-down condition. When model rows are present, the front door SHOULD display per-model `availability` detail so buyers can distinguish "no provider awake for this model" from "provider busy".

### 12.3 Demo token contract

The front door MUST create or obtain a demo session token.

The front door MUST send:

```text
X-Demo-Token: <token>
```

with demo chat requests.

The token MUST be tiny enough for browser headers.

The token MUST not be a bearer API key.

### 12.4 Account UI contract

The console MUST show:

- identity provider.
- key creation result once.
- active/revoked keys by prefix.
- regenerate key action.
- revoke key action.
- daily quota used.
- daily quota remaining.
- reset time.
- rating widget.
- capacity closed or paused state if active.

### 12.5 Docs section contract

The docs live at `https://malibu.tech/docs`. The gateway's `/docs` MUST redirect there.

Docs MUST include curl, Python, and JavaScript examples.

Docs MUST explain that this is a live Mac pool and occasional 503s are expected.

Docs MUST include the Tier 1 plaintext-to-provider disclosure from Section 1.6.

When `routing.sticky_enabled: true`, docs MUST include the sticky affinity disclosure from Section 1.6 before the first example that uses `X-MacProvider-Conversation`.

Docs MUST include the model identity caveat from Section 13.5.

Docs MUST avoid premium inference positioning.

Docs MUST not include donation links. Payment docs cover only the SPEC-052 balance.

### 12.6 Signup disclosure contract

The front-door signup flow MUST show a prominent Tier 1 disclosure before the user receives an API key.

The disclosure MUST include the Section 1.6 Tier 1 properties, including the
settlement-integrity boundary, in substantively equivalent language:

> MacProvider Tier 1 is cooperative inference. Buyer prompts and provider responses are processed as plaintext on provider hardware, so providers can technically observe prompts and outputs routed through their machine. Model identity is provider-reported. Verified model settlement, when enforce-active for covered paid traffic, means the provider-reported request-start model hash matched the route-time catalog snapshot and settlement receipt; it does not provide hardware attestation, runtime binary attestation, private prompts, malicious-output prevention, or detection of a provider falsifying its own loaded-model hash measurement.

The same pre-key disclosure MUST also state, in substantively equivalent
language:

> Settlement-integrity labels are receipt-bound for covered paid entrypoints while verified-model settlement is in enforce mode: a settlement-capable receipt must match the route-time catalog snapshot before buyer debit or provider settlement can finalize. In observe mode, this label is disclosure-only and does not change buyer debit or provider payout. Compute integrity is a sampled, overt distribution-drift gate with observe, warn-only, and enforce-mode logic; buyer-visible compute-integrity settlement effect remains unavailable until live policy activation, conformance reconciliation, and production verification explicitly make it available. Settlement-integrity labels are not proof of honest computation, hardware integrity, binary integrity, private inference, or malicious-provider resistance.

The signup flow MUST require this disclosure to be visible before key issuance.

When `routing.sticky_enabled: true`, the signup flow MUST also state, in substantively equivalent language: "If you use a conversation tag, related requests may be routed to the same provider for up to the configured sticky TTL, so that provider can observe and correlate more of your traffic than under default routing." Operators running the default `routing.sticky_enabled: false` posture MUST NOT be required to show sticky-specific language.

The signup flow MUST NOT describe Tier 1 as provider-private, attested, encrypted-to-provider, malicious-provider-resistant, or model-integrity-verified without the provider-reported-hash caveat in the same view.

---

## 13. Documentation contract

### 13.1 Required docs content

The docs MUST include:

- how to get a key.
- OAuth flow walkthrough.
- `GET /v1/models` curl example.
- `GET /v1/models` SDK-compatible example.
- `POST /v1/chat/completions` curl example.
- OpenAI Python SDK example.
- OpenAI JavaScript SDK example.
- streaming example.
- `GET /v1/usage` example.
- every HTTP error code and user action.
- quota explanation.
- reset behavior.
- live Mac pool caveat.
- Tier 1 plaintext-to-provider disclosure.
- conditional sticky affinity disclosure when `routing.sticky_enabled: true`.
- model identity caveat.
- `POST /v1/feedback` example.

### 13.2 OpenAI Python example

Docs MUST include an example equivalent to:

```python
from openai import OpenAI

client = OpenAI(
    api_key="mp_replace_me",
    base_url="https://api.malibu.tech/v1",
)

resp = client.chat.completions.create(
    model="mlx-community/Qwen2.5-7B-Instruct-4bit",
    messages=[{"role": "user", "content": "Say hello from a Mac"}],
)
print(resp.choices[0].message.content)
```

### 13.3 OpenAI JavaScript example

Docs MUST include an example equivalent to:

```javascript
import OpenAI from "openai";

const client = new OpenAI({
  apiKey: process.env.MACPROVIDER_API_KEY,
  baseURL: "https://api.malibu.tech/v1",
});

const resp = await client.chat.completions.create({
  model: "mlx-community/Qwen2.5-7B-Instruct-4bit",
  messages: [{ role: "user", content: "Say hello from a Mac" }],
});

console.log(resp.choices[0].message.content);
```

### 13.4 Error action table

Docs MUST map:

- 400 to request fix.
- 401 to missing or invalid key.
- 403 to revoked or blocked key.
- 404 to unknown model.
- 429 to quota or concurrency limit.
- 502 to upstream provider error (`upstream_provider_error`); retry, except `tool_calls_dropped` (v0.9.99): the turn was billed and is not retryable (`retryable:false`, `X-Should-Retry: false`); change the request (tools, prompt or `max_tokens`) instead.
- 429 `no_provider_available` to all providers full (§7.8); retry after `Retry-After`.
- 503 to no serving-capable provider/beta paused.
- 504 to provider timeout; retry later.

### 13.5 Tier 1 and model identity caveats

The docs MUST include a "Tier 1 disclosure" subsection explaining that buyer prompts and provider responses are processed as plaintext on provider hardware; providers can technically observe prompts and outputs routed through their machine; hardware attestation is not performed; model identity is provider-reported; verified settlement language is constrained by the provider-reported-hash caveat; settlement-integrity labels are receipt-bound for covered paid entrypoints while verified-model settlement is in enforce mode and disclosure-only in observe mode; compute integrity is sampled distribution-drift gate logic whose buyer-visible settlement effect remains unavailable until live policy activation, conformance reconciliation, and production verification explicitly make it available; and Tier 1 makes no private-inference, hardware-attestation, runtime-binary-attestation, provider-private-prompt, untrusted-provider, malicious-output-prevention, provider-falsified-model-measurement detection, honest-computation-proof, hardware-integrity-proof, or binary-integrity-proof claims.

When `routing.sticky_enabled: true`, the docs MUST include a "Sticky affinity" subsection explaining `X-MacProvider-Conversation`, `DELETE /v1/sticky`, the configured `sticky_ttl_s`, and the privacy tradeoff that related requests may be preferentially routed to the same provider during the TTL. When `routing.sticky_enabled: false`, this subsection is optional and, if present, MUST clearly state sticky affinity is disabled.

The docs MUST include a "Model identity caveat" subsection explaining that model `id` is provider-reported, catalog-known hash status is distinct from settlement enforcement, and neither detects a provider falsifying its own loaded-model hash measurement.

The docs MUST avoid wording that invites buyers to infer provider-private prompts from statements about avoiding AWS, GCP, Azure, or other hyperscalers.

Any README.md for an operator-distributed client SDK MUST include the same Tier 1 disclosure and model identity caveat before its first sensitive-prompt example. When `routing.sticky_enabled: true`, that README MUST also include the sticky affinity disclosure before its first `X-MacProvider-Conversation` example.

---

## 14. Storage layer

### 14.1 Interfaces

The gateway MUST define storage interfaces before concrete SQLite details leak into handlers.

Handlers MUST depend on interfaces, not SQLite-specific types.

### 14.2 SQLite v1

SQLite is the concrete v1 implementation.

SPEC-006 v1 is a single-gateway-instance deployment when using SQLite.

Multi-instance horizontal scaling requires migrating the `AuthStore`, `UsageStore`, and `FeedbackStore` interface implementations to a multi-writer-safe backend such as PostgreSQL, Cloudflare D1, or similar.

Handler code MUST require zero changes for this migration.

SQLite v1 MUST use WAL mode unless deployment evidence shows WAL is unsafe.

v1 does not require SQLite encryption at rest because storage runs on an operator-only VPS.

Migration to multi-tenant storage MUST require encryption at rest or an equivalent platform guarantee.

SQLite v1 MUST define indexes for:

- key hash lookup.
- identity provider + provider user ID.
- account daily usage by account and date.
- demo daily usage by IP/token and date.
- request ID lookup for idempotent feedback.
- usage event timestamp.
- audit event timestamp.

### 14.3 Required logical tables

Required logical storage:

- accounts.
- account_identities.
- api_keys.
- api_key_events.
- usage_events.
- quota_reservations or concurrency_reservations.
- feedback_events.
- signup_events.
- demo_usage_events.
- audit_events.
- capacity_signal_events.
- runtime_config or config_snapshot events if runtime toggles are storage-backed.

The `audit_events` table MUST record:

- every kill-switch toggle, including switch name, new state, and actor.
- every quota configuration change, including account_id when applicable, old value, new value, and actor.
- every key revocation and regeneration, including account_id, key_hash_prefix, and actor.
- every account block and unblock.
- every capacity tier transition, including signal state and audit-event chain.
- every budget cap mutation.

`usage_events` and `audit_events` MUST use the gateway `X-Request-ID` UUID v4 as the request correlation value for request-scoped entries. The physical row identity is the composite `(account_id, request_id)` (per #196); `request_id` alone is a logical join key, ambiguous on cross-account collisions. All request-scoped log surfaces that flow through the gateway MUST include the same `X-Request-ID`; uniqueness assertions and reconciliation joins MUST be account-scoped.

Events are append-only, immutable, and queryable through `/admin/audit-log` with operator-key authentication.

v0.2 records append-only audit events; v0.3 SHOULD add hash-chain tamper evidence if attack surface grows.

### 14.4 Hot path writes

Hot path writes MUST be append-only except for bounded reservation acquire/release mechanics.

If concurrency reservations use updates, they MUST be isolated to reservation state and MUST be safe on crash through expiry.

Quota reservations MUST use storage-backend-specific atomic semantics.

SQLite v1 MUST acquire token quota reservations with `BEGIN IMMEDIATE` before reading daily reservation totals and inserting the reservation row.

Usage event rows MUST NOT be updated after insertion.

Feedback event rows MUST NOT be updated after insertion.

Audit event rows MUST NOT be updated after insertion.

### 14.5 Global replication readiness

Schemas MUST avoid mutable counters as source of truth.

Aggregates SHOULD be derived from append-only events.

Configurable rollups MAY exist as caches but MUST be rebuildable.

API keys MUST be immutable once issued.

Timestamps MUST be monotonic enough for deterministic ordering.

---

## 15. Configuration

### 15.1 `gateway.yaml`

The gateway MUST load `gateway.yaml`.

All operator-tunable limits in SPEC-006 MUST be configurable without code changes.

### 15.2 Required configuration shape

The config MUST support fields equivalent to:

```yaml
listen:
  bind_address: 127.0.0.1
  port: 9443

public:
  base_url: https://api.malibu.tech

coordinators:
  - name: pearl-local
    base_url: http://127.0.0.1:8443
    weight: 1
    enabled: true

coordinator:
  # Buyer-facing coordinator URL for inference forwarding in single-host deploys.
  buyer_url: http://127.0.0.1:8443
  # Provider/operator listener for /poolz, /healthz, and /admin/* consumption.
  operator_url: http://127.0.0.1:8444
  # Operator key for /poolz authentication; value comes from env, not YAML.
  operator_key: env:COORDINATOR_OPERATOR_KEY
  # /poolz polling cadence.
  poolz_poll_interval_s: 10

storage:
  driver: sqlite
  db_path: gateway.db

auth:
  key_prefix: mp_
  key_hash: hmac_sha256
  github_oauth_enabled: true
  email_magic_link_enabled: false
  oauth:
    callback_allowlist:
      - https://api.malibu.tech/auth/github/callback
  demo:
    signing_secret: env:MACPROVIDER_DEMO_SIGNING_SECRET

quotas:
  account_daily_tokens: 100000
  demo_daily_tokens_per_ip: 1000
  demo_sessions_per_ip_per_hour: 10
  account_concurrency: 4
  account_request_rate_per_second: 30
  signup_accounts_per_ip_per_day: 3

limits:
  max_tokens_per_request: 32768
  demo_max_tokens_per_request: 512
  model_max_output_tokens: {}
  model_shared_concurrency: {}
  max_feedback_comment_bytes: 2000
  request_body_bytes: 1048576

kill_switch:
  demo_only: false
  all_public_api: false

capacity:
  monthly_budget_usd: 500
  ready_provider_degraded_threshold: 1
  projected_cost_tier1_percent: 80

timeouts:
  coordinator_request_seconds: 300
  streaming_cancel_ms: 500

settlement:
  reconcile_enabled: true
  reconcile_interval_s: 30
  reconcile_batch_limit: 100
  reconcile_request_timeout_s: 10
```

The gateway MUST authenticate `/poolz` requests with `coordinator.operator_key`.

If `coordinator.operator_url` or `coordinator.operator_key` is missing, gateway startup MUST fail with an explicit configuration error.

`coordinators[].base_url` remains the inference forwarding backend list. `coordinator.operator_url` is the operator/control-plane URL used for `/poolz` and MUST NOT be exposed to buyers.

### 15.3 Runtime reload

The implementation MUST document which config fields reload at runtime.

Kill-switch fields MUST reload without restart.

Quota defaults SHOULD reload without restart.

OAuth client secret changes MAY require restart if documented.

---

## 16. Instrumentation and metrics

### 16.1 Access metrics

The gateway MUST instrument:

- visit to key issuance conversion.
- key issuance to first `/v1/models`.
- key issuance to first successful completion.
- time to first successful completion.

### 16.2 Usage metrics

The gateway MUST instrument:

- daily active keys.
- requests per key.
- tokens per key.
- streaming vs non-streaming share.
- models requested.
- quota exhaustion count.

### 16.3 Reliability metrics

The gateway MUST instrument:

- 200/4xx/5xx by endpoint.
- 503 rate by model.
- 502/504 rate by provider internally.
- median and p95 time to first token, as the two SPEC-006-R028 quantities
  (first reasoning delta, first answer delta) per model.
- median and p95 total latency.

Provider-specific reliability metrics MUST remain operator-only.

### 16.4 Capacity metrics

The gateway MUST expose or record:

- connected provider count.
- ready provider count.
- total slots.
- provider utilization.
- request rejection due to no slots.
- capacity tier state.
- monthly projected cost.

Capacity metric collection MUST use the signal sources, cadences, aggregation windows, thresholds, hysteresis, and audit events defined in Section 10.2.

### 16.5 Abuse metrics

The gateway MUST record:

- signup attempts per IP.
- keys per IP.
- disabled keys.
- top token consumers.
- repeated high-output requests.
- error-heavy accounts.

### 16.6 Learning metrics

The operator workflow SHOULD capture:

- first prompt category by rough operator review.
- repeat prompt category.
- docs pages copied from.
- support questions.
- capability requests.

If these are manual at v1, the manual process MUST be documented.

### 16.7 Feedback metrics

The gateway MUST compute:

- rating counts by value.
- 7-day rating distribution.
- 14-day trend toward ratings 1-2.
- account-level latest overall rating.
- feedback count by endpoint source.

---

## 17. Failure modes

### 17.1 Status code map

The gateway MUST use:

- `400` for malformed JSON, invalid schema, invalid field value, or request over configured request cap.
- `401` for missing or invalid bearer token.
- `403` for valid token with revoked key, disabled key, blocked account, or forbidden action.
- `404` for unknown model.
- `405` for wrong method.
- `413` for request body too large.
- `429` for quota exhausted, signup issuance exceeded, or account concurrency exceeded.
- `502` for selected provider failed mid-request.
- `503` for known model with no serving-capable provider, demo paused, public API paused, or coordinator unavailable. A known model whose serving-capable providers are all full returns the §7.8 capacity shed (`429 no_provider_available`).
- `504` for provider timeout.

A coordinator-issued `500` with `code: "route_snapshot_failed"` (a SPEC-022 pre-dispatch durable route-snapshot write failure — no provider reached) is passed through to the buyer verbatim rather than re-mapped, and is settled per § 17.7 (no charge on a genuine first-attempt failure). See § 17.7 for the cross-attempt exception.

405 Method Not Allowed MUST use `type: "invalid_request_error"` and `code: "method_not_allowed"`.

413 Payload Too Large MUST use `type: "invalid_request_error"` and `code: "request_too_large"`. The gateway rejects an oversized body with this 413 only after a bounded drain of the unread body (at most 8 MiB in total), so a reverse proxy that streams a body within that bound receives the 413 instead of a connection reset.

### 17.1.1 Context overflow for agent compaction

A request rejected because its prompt exceeds the selected model's context
MUST return HTTP `400`, `type: "invalid_request_error"`,
`code: "context_length_exceeded"`, and `retryable: false` on the OpenAI
endpoints, including `/v1/responses`. Its message MUST contain
`maximum context length is N tokens`, where N is the authoritative rejected
capacity, not an estimate of prompt length. The coordinator MUST preserve the
numeric limit when translating a provider's context error. Arbitrary provider
error text MUST NOT be exposed to recover that limit. Byte-size request limits
remain HTTP `413 request_too_large`. If HTTP headers have already been sent,
the same context error MUST use the endpoint's terminal stream-error envelope
instead of a successful completion.

### 17.2 Model unknown

If a model is not in any provider's served, **declared** (`supported_models`), or recently seen model list, return 404. **(v0.9.12 clarification — runbook item 22:)** a provider's "seen" model list is the union of its served `model_id` and every model it declared in `supported_models` (SPEC-010 v1.5 R-3.3.4, authoritative; SPEC-002 v1.5.4 R-3.X.6). So a model some connected provider **declares supported but has not warmed** is *known* and falls through to § 17.3's `503 no_provider_available` (retryable), not 404 — matching the shipped `ModelKnown()` gate (#555). This changes no dispatch outcome, only the error code a declared-but-cold request receives (404 → 503).

Code:

```text
model_not_found
```

### 17.3 Model unavailable

If a model is known — served, **declared in `supported_models`**, or recently seen (§ 17.2 / SPEC-010 R-3.3.4) — but no serving-capable provider can take it, return 503. If a serving-capable provider exists but every one is full after any allowed bounded pre-dispatch slot queue, return the §7.8 capacity shed (`429`, `Retry-After: 1`) instead.

Code (both statuses):

```text
no_provider_available
```

### 17.4 Provider failure

If the selected provider fails mid-request, return 502 before response headers are sent.

Code:

```text
upstream_provider_error
```

HTTP 502 means the upstream coordinator returned an error from the selected provider. The gateway MUST forward an OpenAI-shaped error envelope with `type: "api_error"` and `code: "upstream_provider_error"`.

If the coordinator returns SPEC-002 v1.1.4 `provider_error`, the gateway MUST normalize it to SPEC-006 `upstream_provider_error`. This matches SPEC-002 v1.1.4 provider-failure close-code semantics while keeping buyer-facing gateway terminology stable.

If failure occurs after streaming headers are sent, emit an SSE error frame and `[DONE]`.

Quota settlement MUST follow Section 17.7.

### 17.5 Provider timeout

If provider exceeds timeout, return 504 before response headers are sent.

Code:

```text
provider_timeout
```

Quota settlement MUST follow Section 17.7.

### 17.5.1 Streaming request ceiling (v0.9.67)

A streaming request is bounded by a ceiling armed once at gateway first byte
of request and never re-armed: `clamp(stream_ceiling_floor_seconds +
max_tokens * stream_ceiling_per_token_ms, >= coordinator_request_seconds, <=
stream_ceiling_max_seconds)`, default maximum 3600 s. (v0.9.98) Both the
max_tokens term and the `coordinator_request_seconds` floor are first raised by
the prompt's prefill allowance, `ceil(estimated_prompt_tokens /
first_token_prefill_tokens_per_second)` seconds (SPEC-006-R026), the same
allowance the first-token phase grants; the maximum still binds, and a
`coordinator_request_seconds` above it still floors the result. The ceiling
counts from the first byte of the request and the first-token phase from the
commit of streaming headers, so admission time still counts against the
ceiling. A relay-blind envelope, whose prompt the gateway cannot see, uses its
validated `input_token_upper_bound` as the prompt estimate. A plain stream that
reaches it MUST end as specified in SPEC-006-R024 (`request_timeout`).
Structured-output streams keep the SPEC-019 AC-V2-9 300 s sub-ceiling and its
`provider_timeout` envelope. The first-token and decode-idle deadlines keep
`provider_timeout`: there the provider stalled. (v0.9.68) The first-token
deadline scales with the prompt as specified in SPEC-006-R026.

### 17.6 Streaming cancellation

When the buyer disconnects from an SSE stream, the gateway MUST cancel the upstream coordinator request within 500 ms.

The gateway MUST release concurrency reservation.

The gateway MUST append a cancellation usage or audit event and settle quota according to Section 17.7.

### 17.7 Quota refund and settlement matrix

The gateway MUST reserve quota before forwarding as defined in Section 7.2 and settle reservations using this matrix:

| Status | Completion tokens | Quota debited | Rationale |
|---|---:|---|---|
| 200 | as reported, subject to § 7.2 symmetric clamp | prompt + completion | Successful work performed; streaming `completion_tokens` symmetric-clamped within `2 < overshoot ≤ 20`: downward (#255) clamps to gateway observed (`token_source = "gateway_estimated"`); upward (#278) clamps to provider reported (`token_source = "provider_reported"`) |
| 503 | 0 | none | No provider was reached; request never forwarded |
| 500 `route_snapshot_failed` (pre-dispatch, marked no-prior-dispatch) | 0 | **none** | Coordinator failed to durably persist the SPEC-022 route snapshot before dispatching any provider; no provider was reached. Gateway refunds the reservation, writes a zero-token audit row, and passes the coordinator body through verbatim (item 18) — but **only** when the coordinator sets the POSITIVE `X-MacProvider-Settlement-No-Prior-Dispatch` marker AND the gateway saw no prior provider-billed retry. The coordinator stamps that marker centrally on **any** terminal response written while no provider has been **billably credited** in the request. "Credited" is ledger-exact, derived from two recorder signals rather than a request-log ordinal: `providerCredited` (set inside `recordRow` when a provider-bound billable row persists — `providerAssignedID != "" AND status != 503`; covers every attempt whose billing lands before the write, i.e. coordinator-internal failover attempts) and `dispatchedThisAttempt && terminalStatus != 503` (covers the current terminal attempt, whose own billing row is recorded AFTER its terminal write on the WS paths — a dispatched non-503 terminal WILL be billed, so it is left unmarked; a dispatched 503 terminal is not billed and stays marked). This supersedes the earlier `attemptN == 0` source, which over-counted non-billed 503 rows (over-charge) and incremented after the terminal WS write (under-charge). Requiring the positive marker (not the absence of a negative one) keeps a gateway-first deploy / coordinator rollback safe: an **unmarked** `route_snapshot_failed` settles on the prompt estimate per the 502 rows instead. Two cases are unmarked/settled so provider work credited in `observe` mode is not erased: (1) *coordinator-internal failover* — the marker is withheld on a `route_snapshot_failed` after an earlier credited provider (`providerCredited`); (2) *gateway retry* — the gateway retried an earlier **unmarked** response (a provider-dispatched `provider_*` 502, or a `no_provider` 503 from failover exhaustion after a billed attempt), setting `priorProviderDispatch`. A genuinely cold retried 502/503 is marked, so it does not poison a later refund. A settlement-finality header also disqualifies the refund. **Deploy the coordinator before the gateway; roll back in reverse.** **Carried limitation (documented):** on the coordinator's *write-before-bill* streaming / WS-tunneled terminal paths the marker is decided from the OUTWARD wire status, which can render a non-billable `503` (queue-full / relay-unavailable) as a `502 provider_error`. Such a response is left unmarked, so if the gateway retries it and later receives a `route_snapshot_failed`, it settles the estimate instead of refunding — the SAME behavior as pre-item-18 (where `route_snapshot_failed` was ALWAYS settled), i.e. this multi-attempt edge is pre-existing and NOT worsened by item 18. A fully ledger-exact marker on these paths requires carrying the canonical billing status (not the wire status) across every write-before-bill terminal site, or reordering terminal billing before the write; tracked as a follow-up. |
| Context cancelled (buyer disconnects mid-reservation) | n/a | none; reservation refunded before return | Gateway MUST exit silently without writing a 500 to the dead connection |
| Context cancelled (buyer disconnects at concurrency gate) | n/a | none; quota reservation refunded before return | Same as above |
| SPEC-001 null-usage error (`error_model_not_loaded`, `error_context_exceeded`, `error_queue_full`, `error_internal`) | 0 (NULL) | **none** | Provider was reached but performed no countable work; no buyer debit |
| 502 | 0 | prompt only | Provider was reached, processed prompt, then failed |
| 502 | >0 partial stream | prompt + actual completion | Provider performed partial work |
| 504 | 0 | prompt only | Provider was reached, processed prompt, then timed out |
| 504 | >0 partial stream | prompt + actual completion | Provider performed partial work |
| Client disconnect (v1.2.4+ provider) | provider-reported actual | prompt + actual completion, exact from `usage` field | Provider performed exactly this much work; report is normative per SPEC-001 v1.2.3 |
| Client disconnect (pre-v1.2.4 provider, usage absent) | byte-estimated | prompt + `ceil(bytes_emitted_so_far / 4)` completion, estimated with +/-5 tokens typical | Fallback when usage is not yet normatively guaranteed |

The gateway MUST debit only work the provider actually performed.

Under SPEC-022 enforce mode a verified request's completion debit is the coordinator finality's
completion, which SPEC-005 §6.1 clamps exactly as it clamps the provider credit, subject to the
SPEC-022 R-5.6 buyer-delivered bound.

SPEC-001 null-usage errors are distinguished from 502/504 with 0 completion (which DO debit prompt only) because the null-usage error states indicate the provider returned a structured "did not even start work" signal. SPEC-005 v0.3 § 6.9 mirrors this row with zero provider credit. H-005 reconciliation requires both sides to agree: buyer 0, provider 0.

The client-disconnect rows intentionally prefer provider-reported actuals and preserve deterministic estimation as a backward-compatibility fallback for pre-v1.2.4 providers.

#### 17.7.1 Buyer-visible terminal SSE error envelope contract (#232)

**Scope.** This clause applies to streaming fallback settlements whose `usage_events.outcome` is non-`"ok"` AND where the buyer connection remains writable at settle time (the harness-success stream surface — the buyer received an HTTP 2xx, the gateway is mid-stream, settlement happens before the response closes). The contract does NOT apply to client-disconnect rows in §17.7 where the buyer has already left the wire; those settle on the gateway side without a buyer-visible terminal frame by definition.

Streaming fallback settlements in scope MUST emit a buyer-visible OpenAI-style terminal SSE error envelope to the byte stream BEFORE the closing `data: [DONE]` frame (or before EOF for paths that cannot emit `[DONE]`):

```text
data: {"error": {"message": "...", "type": "...", "code": "<error-code>"}}
```

Constraints on the envelope:

1. The envelope MUST be a STANDALONE SSE data frame. No `choices` field. No `usage` field. Presence of either key — regardless of value shape (empty array, empty object, `null`, zero token counts) — disqualifies the frame as a terminal envelope. Additionally, top-level JSON keys and the immediate keys of the `error` object MUST be unique; duplicate `choices`, `usage`, `error`, or any immediate `error.code`/`error.type`/other `error.*` field MUST cause a spec-compliant parser to reject the frame. Duplicates deeper inside `error.*` values (e.g. inside `error.details` sub-objects, provider-metadata trees) are NOT normatively required to reject — they carry no smuggling risk against the corroboration trust gate. Trailing bytes after the object (anything other than JSON whitespace up to EOF) MUST cause rejection. (Tightened by #295: literal absence of `choices`/`usage` keys, byte-strict rejection of top-level/`error`-surface duplicates and trailing garbage — earlier "no usage field with non-zero token counts" wording allowed JSON smuggling shapes the buyer's SDK would still see as valid.)
2. `error.code` MUST be non-empty. The relationship between `error.code` and `usage_events.outcome` is normatively bound:
   - DEFAULT: `error.code` MUST equal the settled `usage_events.outcome` value. Examples of values where gateway writes both sides identically: `stream_truncated`, `stream_malformed`, `stream_output_exceeded`, `upstream_error`, `provider_timeout`.
   - PASS-THROUGH EXCLUSION: terminal envelopes the gateway FORWARDS verbatim without writing its own `usage_events` row (the SPEC-019 v0.2 pass-through allow-list, e.g. `response_byte_cap_exceeded`, `malformed_json_response`, `json_schema_validation_failed`, and the provider-emitted `provider_timeout` variant) have no settlement row to match — this mapping clause does not apply to them. Their shape/position rules still apply (per §17.7.1 clauses 1, 3, 4).
   - NAMED MAPPING EXCEPTIONS — each entry below is a named gateway divergence (gateway writes a `usage_events` row AND the buyer-visible `error.code` is different) that this clause permits explicitly:
     - `error.code = "provider_disconnected"` ↔ `usage_events.outcome = "stream_truncated"`. Reference: `writeProviderDisconnectedSSE` in `phase5-gateway/internal/router/chat_proxy.go`, which calls `writeSSEError(..., "server_error", "provider_disconnected")` for the SPEC-002 FR-B6 envelope while the gateway settles as `stream_truncated`.
     - (v0.9.54, #1570) `error.code = "upstream_provider_error"` ↔ `usage_events.outcome = "stream_malformed"` and `error.code = "provider_disconnected"` ↔ `usage_events.outcome = "stream_malformed"`. Reference: `coordinatorStreamTerminalError` in `phase5-gateway/internal/router/chat_proxy.go`. A coordinator post-commit terminal frame with code `provider_error` (normalized per §17 to `upstream_provider_error`) or `provider_disconnected` is emitted with that code, while the gateway settles the stream exactly as before, as `stream_malformed`.
     - (v0.9.67, SPEC-006-R024) `error.code = "request_timeout"` ↔ `usage_events.outcome = "provider_timeout"`. Reference: `settleIdleTimeout` in `phase5-gateway/internal/router/chat_proxy.go`. A plain stream cut by its stream ceiling tells the buyer the request ran out of time; it settles exactly as a gateway timeout always has (§17.7 504 rows: prompt plus the observed completion).
   - Any future divergence MUST be added to this list as a named mapping (with reference implementation citation) BEFORE the divergent code path ships. Unlisted divergences MUST be treated by the harness as uncorroborated overbill candidates.
3. The envelope MUST be the LAST data frame on the stream before `[DONE]` or EOF. Content frames MUST NOT follow the envelope. Additional data frames sent AFTER `[DONE]` are invisible to OpenAI-style clients; the harness MUST stop reading at the first `[DONE]` and MUST NOT count post-`[DONE]` content (envelope or otherwise) as part of buyer-side corroboration evidence. (#232 R3 SEC HIGH.)
4. Reference implementations: `writeSSEError`, `writeStructuredOutputTimeoutSSE`, `writeProviderDisconnectedSSE` in `phase5-gateway/internal/router/chat_proxy.go`.

This contract is what the harness reconciler relies on to corroborate the gateway's `usage_events.outcome` label when suppressing fallback pairs from the I1 overbill check (`GatewayOverbillVsHarnessTokens` / `GatewayOverbillVsCoordinatorTokens` / `AbsGatewayCoordinatorMismatchTokens`). Without this clause the gateway's outcome label is a trust gate: a buggy or attacker-controlled gateway could label a real overbill as `stream_truncated` to hide it from I1 (#229 R6 security HIGH → #232).

A fallback row whose buyer never saw the standalone terminal envelope MUST be flagged by the harness as an uncorroborated overbill. Future money-path code paths that intentionally settle as a fallback outcome without emitting the envelope (e.g. a future code path that closes the stream silently) MUST update this SPEC clause with a named exception and version bump — a silent broad escape clause is not permitted.

SPEC-019 structured-output terminal frames inherit this same standalone / last-data-frame / no-content-after rule when settling streaming fallback outcomes (see SPEC-019 for the structured-output specific code list).

### 17.8 Kill-switch failure mode

Kill-switch responses MUST be 503.

The error type MUST be:

```text
service_unavailable
```

The code MUST distinguish:

- `demo_paused`
- `beta_paused`

### 17.9 Wholesale partner shed

For every account, a coordinator §7.8 capacity shed (`429 no_provider_available`) MUST pass through as `429` with `retryable: true` and the gateway `Retry-After`. The gateway MUST settle it exactly like a coordinator `503 no_provider_available`: refund with a zero-token audit row when the no-prior-dispatch marker proves no provider ran, settle conservatively otherwise, and retry it under `retry_503.retry_no_provider_available`.

A coordinator `503 tool_grammar_provider_unavailable` (v0.9.64) is the same pre-dispatch shape: the gateway MUST refund it only when the no-prior-dispatch marker is present and no earlier gateway attempt of the request dispatched a provider, and MUST otherwise settle it through the finality-aware path as `upstream_provider_error`. It is passed through unchanged when refunded and is not retried.

For accounts in `auth.wholesale_account_ids` only:

- Coordinator `503 no_provider_available` MUST be rewritten at the gateway to `429` with `code: no_provider_available`, `retryable: true`, and `Retry-After`.
- Other coordinator 5xx codes are unchanged.
- HTTP 402 MUST NOT be returned on this chat path.
- The gateway MUST set `X-MacProvider-Internal-Wholesale: 1` on the service-token hop and MUST strip any client-supplied copy.

---

## 18. Acceptance criteria

### AC-1: service boundary

Verification:

1. Inspect repo tree after implementation.
2. Confirm gateway code lives under `phase5-gateway/`.
3. Confirm coordinator code remains under `phase4-coordinator/`.
4. Confirm gateway has its own build artifact.
5. Confirm gateway has its own systemd unit or deployment template.

Pass condition:

- Gateway is separate from coordinator and can be restarted independently.

### AC-2: coordinator local binding

Verification:

1. Start coordinator with SPEC-006 deployment config.
2. Run `ss -ltnp` or equivalent on Pearl VPS.
3. Confirm coordinator buyer port listens on `127.0.0.1:8443`.
4. Confirm public `/v1/*` traffic reaches gateway, not coordinator.

Pass condition:

- Coordinator buyer port is not publicly bound.

### AC-3: public endpoint allowlist

Verification:

1. Call every allowed endpoint at `api.malibu.tech`.
2. Call `/admin/foo`, `/poolz`, `/healthz`, and `/ws/provider`.
3. Inspect responses.

Pass condition:

- Allowed endpoints behave per spec.
- Disallowed endpoints do not expose coordinator internals.

### AC-4: GitHub OAuth signup

Verification:

1. Start signup from front door.
2. Complete GitHub OAuth.
3. Confirm account is created.
4. Confirm one active API key is issued.
5. Confirm full key is displayed once.
6. Refresh the console.

Pass condition:

- Full key is not redisplayed after issuance.

### AC-5: key hash storage

Verification:

1. Issue an API key.
2. Inspect SQLite database.
3. Search for full key string.
4. Confirm only hash/HMAC and prefix are stored.

Pass condition:

- Full key is absent from storage and logs.

### AC-6: OpenAI SDK compatibility

Verification:

1. Use OpenAI Python SDK with `base_url=https://api.malibu.tech/v1`.
2. Call `chat.completions.create` with a valid model.
3. Use OpenAI JavaScript SDK with the same base URL.
4. Call the same endpoint.

Pass condition:

- Both SDKs receive successful OpenAI-shaped responses.

### AC-7: streaming

Verification:

1. Send `stream: true`.
2. Confirm `Content-Type: text/event-stream`.
3. Confirm chunks arrive incrementally.
4. Confirm `[DONE]` is received.
5. Disconnect client mid-stream.
6. Confirm upstream coordinator request is canceled within 500 ms.

Pass condition:

- Streaming works and cancellation is timely.

### AC-8: quota enforcement

Verification:

1. Configure daily token quota to a small value.
2. Exhaust quota with authenticated requests.
3. Send one more request.
4. Inspect rate-limit headers.

Pass condition:

- Request returns 429 with `X-RateLimit-Reset`.

### AC-9: demo quota

Verification:

1. Send demo requests with valid `X-Demo-Token`.
2. Exhaust demo quota for one IP.
3. Send another demo request.
4. Send authenticated request from same IP.

Pass condition:

- Demo request returns 429.
- Authenticated request is evaluated against account quota, not demo quota.

### AC-10: concurrency cap

Verification:

1. Configure per-account concurrency cap to 2.
2. Start two long streaming requests.
3. Start a third request with same account key.

Pass condition:

- Third request returns 429.
- Concurrency slots release after the first two complete or cancel.

### AC-11: provider transparency

Verification:

1. Call `/v1/models`.
2. Call `/v1/status`.
3. Call chat completion.
4. Inspect headers and body.

Pass condition:

- No provider ID, hostname, IP, route ID, endpoint URL, RAM, CPU, or operator identity appears.

### AC-12: model aggregation

Verification:

1. Register three providers for one model.
2. Call `/v1/models`.

Pass condition:

- One model row appears with `provider_count: 3`.

### AC-13: status shape

Verification:

1. Register ready, draining, and unavailable providers.
2. Call `/v1/status`.

Pass condition:

- Response reports aggregate counts and model slot counts without provider identity.
- Coordinator reachable with zero ready providers returns `status: "idle"` and `degraded: false`.
- Coordinator unreachable returns `status: "down"`.

### AC-14: demo-only kill switch

Verification:

1. Set `kill_switch.demo_only=true`.
2. Send demo chat request.
3. Send authenticated chat request.

Pass condition:

- Demo returns 503.
- Authenticated request continues if capacity exists.

### AC-15: all-public-api kill switch

Verification:

1. Set `kill_switch.all_public_api=true`.
2. Send demo request.
3. Send authenticated chat request.
4. Send usage request.

Pass condition:

- Public API traffic returns 503 beta-paused response.

### AC-16: capacity Tier 1

Verification:

1. Inject capacity signal for projected monthly cost at 80% of configured budget.
2. Run monitoring job.
3. Attempt new signup.
4. Use existing key.

Pass condition:

- Signup closes.
- Existing key continues at current quota.

### AC-17: capacity Tier 2

Verification:

1. Keep Tier 1 active for simulated 7 days.
2. Keep one Tier 1 signal firing.
3. Run monitoring job.
4. Call `/v1/usage`.

Pass condition:

- Effective daily quota is reduced by 50%.
- Front door status can show capacity tightening.

### AC-18: capacity Tier 3

Verification:

1. Inject monthly cost above budget or two provider drops within 48 hours.
2. Run monitoring job.
3. Send authenticated chat request.

Pass condition:

- `kill_switch.all_public_api` is set true.
- Chat returns 503 beta-paused response.

### AC-19: feedback endpoint

Verification:

1. POST rating 4 with a request ID.
2. Repeat same POST.
3. POST invalid rating 5.
4. Inspect feedback storage.

Pass condition:

- Valid request stores one idempotent feedback event.
- Invalid rating returns 400.

### AC-20: dashboard rating widget

Verification:

1. Load the console.
2. Submit overall rating.
3. Refresh the console.
4. Call feedback summary as operator.

Pass condition:

- Rating appears as latest account rating and contributes to aggregation.

### AC-21: error envelopes

Verification:

1. Trigger each status: 400, 401, 403, 404, 429, 502, 503, 504.
2. Inspect body.

Pass condition:

- Every non-streaming error uses OpenAI-shaped error envelope.

### AC-22: append-only usage

Verification:

1. Send successful and failed requests.
2. Inspect storage operations or database rows.
3. Confirm usage events are inserted, not updated.

Pass condition:

- Usage event history is append-only.

### AC-23: sub-ms auth lookup

Verification:

1. Seed enough keys to approximate v1 expected load.
2. Run auth lookup benchmark against SQLite.
3. Capture p95.

Pass condition:

- p95 key validation is under 1 ms or launch is blocked until schema/indexes are fixed.

### AC-24: front-door migration

Verification:

1. Inspect deployed front-door network calls.
2. Confirm chat calls `api.malibu.tech/v1/chat/completions`.
3. Confirm no direct browser or Vercel call goes to `m1.malibu.tech` or `m4.malibu.tech` for the main demo.

Pass condition:

- Front door uses gateway for demo chat.

### AC-25: docs completeness

Verification:

1. Open front-door docs.
2. Check for all required docs items in Section 13.

Pass condition:

- Docs cover key issuance, models, chat, streaming, usage, errors, quota, caveats, and feedback.

### AC-26: OAuth callback URL allowlist

Precondition:

- Gateway config contains only `https://api.malibu.tech/auth/github/callback` in `auth.oauth.callback_allowlist`.

Branches:

- Branch A, matching callback:
  - Action: `GET /auth/github/callback?code=<valid-code>&state=<valid-state>&redirect_uri=https://api.malibu.tech/auth/github/callback`
  - Expected: HTTP 302 redirect response whose `Location` is the sign-in's return address with a `handoff` or `error` parameter; body MAY be empty and MUST NOT contain an OpenAI error envelope.
  - Verification: `curl -i -o /dev/null -w "%{http_code} %{redirect_url}\n" "https://api.malibu.tech/auth/github/callback?code=<valid-code>&state=<valid-state>&redirect_uri=https://api.malibu.tech/auth/github/callback" | grep -Eq '^302 .*/console/auth/callback.html'`
- Branch B, mismatched callback:
  - Action: `GET /auth/github/callback?code=<valid-code>&state=<valid-state>&redirect_uri=https://evil.example/callback`
  - Expected: HTTP 400 with JSON `{"error":{"type":"invalid_request_error","code":"oauth_callback_not_allowed"}}`; no account or key is issued.
  - Verification: `curl -si "https://api.malibu.tech/auth/github/callback?code=<valid-code>&state=<valid-state>&redirect_uri=https://evil.example/callback" | grep -q "HTTP/.* 400" && curl -s "https://api.malibu.tech/auth/github/callback?code=<valid-code>&state=<valid-state>&redirect_uri=https://evil.example/callback" | jq -e '.error.type == "invalid_request_error" and .error.code == "oauth_callback_not_allowed"'`

Go verification: `go test ./phase5-gateway/... -run TestOAuthCallbackAllowlist`

### AC-27: token revocation latency

Precondition:

- One active `mp_*` API key exists and succeeds on `/v1/models`.

Action:

1. Revoke the key.
2. Poll `GET /v1/models` every 5 seconds starting at T+0 with the same key.

Expected outcome:

- The first revoked-key response MUST arrive by T+60s. A first 403 at T+65s fails this AC.
- Revoked-key response is HTTP 403 with JSON `{"error":{"type":"permission_error","code":"api_key_revoked"}}`.

Verification command:

```text
curl -i -H "Authorization: Bearer <revoked-key>" https://api.malibu.tech/v1/models
go test ./phase5-gateway/... -run TestKeyRevocationLatency
```

### AC-28: kill-switch persistence

Precondition:

- Gateway is running with `kill_switch.all_public_api=false`.

Action:

1. Toggle `kill_switch.all_public_api=true` through the operator path.
2. Restart the gateway.
3. Send an authenticated chat request.

Expected outcome:

- The restarted gateway reads the persisted kill-switch state.
- Chat returns HTTP 503 with OpenAI error envelope `type: "server_error"` and `code: "public_api_paused"`.

Verification command:

```text
curl -i -H "Authorization: Bearer <key>" https://api.malibu.tech/v1/chat/completions
go test ./phase5-gateway/... -run TestKillSwitchPersistsAcrossRestart
```

### AC-29: OAuth state CSRF defense

Precondition:

- A signup session has a stored OAuth `state` value generated by the gateway.

Branches:

- Branch A, forged or unbound state:
  - Action: `GET /auth/github/callback?code=<valid-code>&state=<forged-state>&redirect_uri=https://api.malibu.tech/auth/github/callback`
  - Expected: HTTP 400 with JSON `{"error":{"type":"invalid_request_error","code":"oauth_state_invalid"}}`; no account is created.
  - Verification: `curl -si "https://api.malibu.tech/auth/github/callback?code=<valid-code>&state=<forged-state>&redirect_uri=https://api.malibu.tech/auth/github/callback" | grep -q "HTTP/.* 400" && curl -s "https://api.malibu.tech/auth/github/callback?code=<valid-code>&state=<forged-state>&redirect_uri=https://api.malibu.tech/auth/github/callback" | jq -e '.error.type == "invalid_request_error" and .error.code == "oauth_state_invalid"'`
- Branch B, valid session-bound state:
  - Action: `GET /auth/github/callback?code=<valid-code>&state=<stored-state>&redirect_uri=https://api.malibu.tech/auth/github/callback`
  - Expected: HTTP 302 redirect response whose `Location` is the sign-in's return address with a `handoff` or `error` parameter; body MAY be empty and MUST NOT contain `oauth_state_invalid`.
  - Verification: `curl -i -o /dev/null -w "%{http_code} %{redirect_url}\n" "https://api.malibu.tech/auth/github/callback?code=<valid-code>&state=<stored-state>&redirect_uri=https://api.malibu.tech/auth/github/callback" | grep -Eq '^302 .*/console/auth/callback.html'`

Go verification: `go test ./phase5-gateway/... -run TestOAuthStateCSRF`

### AC-30: OAuth scope minimization

Precondition:

- GitHub OAuth callback simulation can include granted scope metadata.

Branches:

- Branch A, allowed `read:user` scope:
  - Action: simulate a callback with granted scope exactly `read:user`.
  - Expected: HTTP 302 redirect response whose `Location` is the sign-in's return address with a `handoff` or `error` parameter; body MAY be empty and MUST NOT contain an OpenAI error envelope.
  - Verification: `curl -i -o /dev/null -w "%{http_code} %{redirect_url}\n" "https://api.malibu.tech/auth/github/callback?code=<valid-code>&state=<valid-state>&redirect_uri=https://api.malibu.tech/auth/github/callback" | grep -Eq '^302 .*/console/auth/callback.html'`
- Branch B, elevated repository, organization, gist, or write scope:
  - Action: simulate a callback whose granted scope includes an elevated scope.
  - Expected: HTTP 403 with JSON `{"error":{"type":"permission_error","code":"oauth_scope_forbidden"}}` and an audit event with `event_type: "oauth_scope_rejected"`.
  - Verification: `curl -si "https://api.malibu.tech/auth/github/callback?code=<elevated-scope-code>&state=<valid-state>&redirect_uri=https://api.malibu.tech/auth/github/callback" | grep -q "HTTP/.* 403" && curl -s "https://api.malibu.tech/auth/github/callback?code=<elevated-scope-code>&state=<valid-state>&redirect_uri=https://api.malibu.tech/auth/github/callback" | jq -e '.error.type == "permission_error" and .error.code == "oauth_scope_forbidden"'`

Go verification: `go test ./phase5-gateway/... -run TestOAuthScopeMinimization`

### AC-31: key rotation preserves history

Precondition:

- An account has usage events, quota state, and feedback history.

Action:

1. Regenerate the account's API key.
2. Query `/v1/usage` and feedback summary.
3. Use the old key and the new key.

Expected outcome:

- Usage, quota, and feedback history remain associated with the account.
- Old key returns HTTP 403 with JSON `{"error":{"type":"permission_error","code":"api_key_revoked"}}`.
- New key returns HTTP 200 from `/v1/usage` with `account_id`, `quota`, `keys`, `models`, and `rating` fields.

Verification command:

```text
curl -i -H "Authorization: Bearer <old-key>" https://api.malibu.tech/v1/usage
curl -i -H "Authorization: Bearer <new-key>" https://api.malibu.tech/v1/usage
go test ./phase5-gateway/... -run TestKeyRotationPreservesHistory
```

### AC-32: capacity tier de-escalation

Precondition:

- Tier 1 or Tier 2 is active because a deterministic capacity signal crossed threshold.

Action:

1. Move all triggering signals below hysteresis thresholds.
2. Advance fake time past the configured cooldown.
3. Run the monitoring job.

Expected outcome:

- Operator job response is HTTP 200 with JSON containing `previous_tier`, `new_tier`, and `signals_below_threshold: true`.
- An audit event records `event_type: "capacity_tier_deescalated"`, signal state, and elapsed time.

Verification command:

```text
curl -i -H "Authorization: Bearer <operator-key>" -X POST http://127.0.0.1:9443/admin/capacity-tier/evaluate
go test ./phase5-gateway/... -run TestCapacityTierDeescalation
```

### AC-33: feedback summary aggregation shape

Precondition:

- Feedback events exist across `request`, `session`, `account`, and `playground` scopes, including duplicate `request_id` ratings.

Action:

1. Call `/admin/feedback-summary?window=7d`.
2. Call `/admin/feedback-summary?window=14d`.

Expected outcome:

- Authorized responses return HTTP 200 and match the Section 11.5 schema.
- Duplicate request ratings count only the most recent event.
- Comment samples contain at most 20 recent non-empty comments.
- Missing or invalid operator auth returns HTTP 401 with JSON `{"error":{"type":"authentication_error","code":"invalid_operator_token"}}`.

Verification command:

```text
curl -i -H "Authorization: Bearer <operator-key>" "http://127.0.0.1:9443/admin/feedback-summary?window=7d"
go test ./phase5-gateway/... -run TestFeedbackSummaryAggregation
```

### AC-34: provider-pinning header strip

Precondition:

- Coordinator has at least two providers and honors `X-MacProvider-Provider` or `X-MacProvider-Session` if received directly.

Branches:

- Branch A, successful upstream:
  - Action: send a gateway chat request containing `X-MacProvider-Provider`, `X-MacProvider-Session`, and `X-MacProvider-Pref`, then capture the forwarded coordinator request.
  - Expected: forwarded request contains none of those headers; buyer response is HTTP 200 with OpenAI chat completion JSON or SSE body, and response headers contain no `X-MacProvider-Provider`, `X-MacProvider-Route`, or undocumented `X-MacProvider-*`.
  - Verification: `curl -si -H "Authorization: Bearer <key>" -H "X-MacProvider-Provider: pinned" -H "X-MacProvider-Session: pinned" -H "X-MacProvider-Pref: fast" https://api.malibu.tech/v1/chat/completions | tee /tmp/ac34-success.txt && grep -q "HTTP/.* 200" /tmp/ac34-success.txt && ! grep -Eiq '^X-MacProvider-(Provider|Route|Session|Pref):' /tmp/ac34-success.txt`
- Branch B, upstream failure:
  - Action: repeat the same request while the mock upstream returns provider failure.
  - Expected: HTTP 502 with OpenAI error envelope `{"error":{"type":"api_error","code":"upstream_provider_error"}}`; response body and headers contain no provider or route identifiers.
  - Verification: `curl -si -H "Authorization: Bearer <key>" -H "X-MacProvider-Provider: pinned" -H "X-MacProvider-Session: pinned" -H "X-MacProvider-Pref: fast" https://api.malibu.tech/v1/chat/completions | tee /tmp/ac34-error.txt && grep -q "HTTP/.* 502" /tmp/ac34-error.txt && ! grep -Eiq 'X-MacProvider-|provider_id|route_id' /tmp/ac34-error.txt && sed -n '/^{/,$p' /tmp/ac34-error.txt | jq -e '.error.type == "api_error" and .error.code == "upstream_provider_error"'`

Go verification: `go test ./phase5-gateway/... -run TestProviderPinningHeadersStripped`

### AC-35: demo token forgery rejected

Precondition:

- Gateway has `auth.demo.signing_secret` configured.

Action:

1. Obtain a valid token from `POST /auth/demo-session`.
2. Mutate the payload or signature.
3. Replay the valid token from a different IP or after expiry.

Expected outcome:

- Valid token returns HTTP 200 on allowed demo request or HTTP 201 from `POST /auth/demo-session` with JSON containing `demo_token` and `expires_at`.
- Forged, cross-IP, and expired tokens return HTTP 401 with JSON `{"error":{"type":"authentication_error","code":"invalid_demo_token"}}`.

Verification command:

```text
curl -i -X POST https://api.malibu.tech/auth/demo-session
go test ./phase5-gateway/... -run TestDemoTokenValidation
```

### AC-36: quota refund on 504 with zero completion tokens

Precondition:

- Account quota is small and coordinator can simulate provider timeout after prompt processing with zero completion tokens.

Action:

1. Send a request that reserves quota and receives 504 with zero completion tokens.
2. Query `/v1/usage`.

Expected outcome:

- Timeout response is HTTP 504 with OpenAI error envelope `type: "api_error"` and `code: "provider_timeout"`.
- `/v1/usage` returns HTTP 200 and shows prompt tokens debited, completion tokens unchanged, and reservation released.

Verification command:

```text
curl -i -H "Authorization: Bearer <key>" https://api.malibu.tech/v1/usage
go test ./phase5-gateway/... -run TestQuotaSettlement504ZeroCompletion
```

### AC-37: streaming quota reservation and settlement

Precondition:

- Gateway is running with the default 100,000-token daily quota.
- One v1.2.4+ provider and one pre-v1.2.4 provider are available in the pool, or both provider behaviors can be simulated deterministically.

Action:

1. Start a streaming request with `stream=true` and `max_tokens=200`.
2. Verify quota reservation before first upstream byte.
3. Complete the stream with provider-reported actual usage.

Branches:

- Branch A, v1.2.4+ provider actuals:
  - Action: route the same streaming call to the v1.2.4+ provider; buyer disconnects after receiving about 30 completion tokens, about 120 bytes.
  - Expected: buyer stream starts with HTTP 200 and `Content-Type: text/event-stream; charset=utf-8`; gateway sends `cancel_request`; provider `inference_response_end` has `status:"cancelled"` and `usage={prompt_tokens:N, completion_tokens:30, total_tokens:N+30}`; `/v1/usage` returns HTTP 200 with daily quota decremented by exactly `N+30`.
  - Verification: `curl -i -N -X POST -H "Authorization: Bearer <key>" -H "Content-Type: application/json" -d '{"model":"<model>","stream":true,"max_tokens":200,"messages":[{"role":"user","content":"count slowly"}]}' https://api.malibu.tech/v1/chat/completions & sleep 2 && kill %1; curl -s -H "Authorization: Bearer <key>" https://api.malibu.tech/v1/usage | jq -e '.daily_used == <expected_exact>'`
- Branch B, pre-v1.2.4 provider fallback estimation:
  - Action: route the same streaming call to the pre-v1.2.4 provider; buyer disconnects after about 120 bytes of SSE chunk content.
  - Expected: buyer stream starts with HTTP 200 and `Content-Type: text/event-stream; charset=utf-8`; gateway sends `cancel_request`; provider `inference_response_end` has `status:"cancelled"` and omits `usage`; gateway estimates `ceil(120/4) = 30` completion tokens; `/v1/usage` returns HTTP 200 with daily quota decremented by `N+30`, with +/-5 token tolerance acknowledged for real text.
  - Verification: `curl -i -N -X POST -H "Authorization: Bearer <key>" -H "Content-Type: application/json" -d '{"model":"<model>","stream":true,"max_tokens":200,"messages":[{"role":"user","content":"count slowly"}]}' https://api.malibu.tech/v1/chat/completions & sleep 2 && kill %1; curl -s -H "Authorization: Bearer <key>" https://api.malibu.tech/v1/usage | jq -e '.daily_used >= <expected_estimated_minus_5> and .daily_used <= <expected_estimated_plus_5>'`

Expected outcome:

- Concurrent requests cannot oversubscribe the daily quota during the stream.
- Successful stream returns HTTP 200 with `Content-Type: text/event-stream; charset=utf-8`, emits `data: {json}\n\n` chunks followed by `data: [DONE]`, and settles to provider-reported usage subject to the § 7.2 symmetric clamp (#255 downward + #278 upward). The symmetric clamp shares the same `2 < overshoot ≤ 20` pure-absolute window in both directions but settles in opposite directions: downward gaps (reported > observed, in window) clamp DOWN to observed with `token_source = "gateway_estimated"`; upward gaps (observed > reported, in window) clamp UP to reported with `token_source = "provider_reported"`.
- Branch A releases concurrency and records usage source as `provider_reported` in two cases: (i) NO clamp fires (overshoot ≤ 2 in either direction, or > 20 downward), or (ii) the #278 upward clamp fires in-window (gateway estimate was inflated; provider tokenizer wins).
- Branch B releases concurrency and records usage source as `gateway_estimated` in two cases: (i) the #255 downward clamp fires in-window (provider over-reported; gateway estimate wins), or (ii) upward case with `overshoot > 20` (likely stream truncation / zero-report fraud; gateway estimate wins).
- `/v1/usage` returns HTTP 200 with reservation released and daily token fields reflecting settlement.

Verification command:

```text
go test ./phase5-gateway/... -run TestStreamingQuotaReservationSettlement
```

### AC-NULL-USAGE-REFUND: null-usage errors refund full reservation

Precondition:

- Account quota is small and coordinator can simulate both a SPEC-001 null-usage error and a non-null 502/504 zero-completion failure.

Action:

1. Send a request that reserves quota and receives HTTP 502 backed by SPEC-001 `error_model_not_loaded` with NULL usage.
2. Query `/v1/usage`.
3. Send a separate 502 zero-completion fixture that is not a SPEC-001 null-usage error.
4. Query `/v1/usage` again.

Expected outcome:

- The SPEC-001 null-usage error releases the full reservation and debits 0 prompt and 0 completion tokens.
- The non-null 502 zero-completion fixture debits prompt only per § 17.7.

Verification command:

```text
go test ./phase5-gateway/... -run TestNullUsageErrorRefundsReservation
```

---

## 19. Audit categories

SPEC-006 inherits SPEC-002 audit discipline and adds gateway-specific categories.

Required audit categories:

- A: identity correctness.
- B: API key secrecy.
- C: quota arithmetic.
- D: concurrency reservation lifecycle.
- E: rate-limit header accuracy.
- F: kill-switch activation latency.
- G: OAuth flow correctness.
- H: demo-token abuse resistance.
- I: provider transparency and header scrubbing.
- J: OpenAI compatibility.
- K: streaming cancellation.
- L: append-only storage invariants.
- M: sub-ms auth lookup evidence.
- N: capacity-tier mechanical execution.
- O: feedback idempotency and aggregation.
- P: front-door contract correctness.
- Q: docs completeness.
- R: no payment/donation leakage.
- S: coordinator charter preservation.
- T: integration tests for real user-shaped web/API paths.
- U: SPEC-003 v0.7 shell-script integration category inheritance: shell-script paths that touch real OS resources such as tty, file descriptors, ports, filesystem layout, or JSON over loopback need integration tests that actually exercise them, not code review alone. This applies to gateway operational scripts for deployment, backup, and kill-switch toggling via shell.
- V: sticky affinity account isolation, lifecycle, and disclosure parity when `routing.sticky_enabled: true`.
- Y: expectation drift between roadmap and current enforcement.

Category Y means SPEC-006 documents future Tier 2 capabilities, including hardware attestation, encrypted provider execution, and model catalog enforcement, as roadmap targets. Audit cycles MUST verify that spec text, front-door copy, API docs, error messages, and external positioning material do NOT promise these capabilities as currently shipping.

The discipline is:

- Tier 1 properties are normative.
- Tier 2 properties are roadmap: out of scope, but discussable as future.
- Anything that conflates the two is a MAJOR finding.

Reference: 2026-05-29 independent security audit H-001. The language "Your prompts never touch AWS, GCP, or Azure" is technically true but invites buyers to infer providers cannot see prompts. Both Tier 1 and Tier 2 statements must hold simultaneously; either-or framing is the drift class to catch.

Audits MUST explicitly check configured and unconfigured branches for production gates.

This inherits the SPEC-002 v1.1.4 anti-pattern lesson: an always-non-nil gate can look tested while the configured branch is broken.

When `routing.sticky_enabled: true`, audits MUST verify sticky disclosure parity everywhere the § 1.6 disclosure appears: the signup flow, single-page docs, `/v1/models tier1_disclosure.sticky_affinity`, and any operator-distributed SDK README. Audits MUST also verify the default branch: with `routing.sticky_enabled: false`, no **sticky-affinity** key is derived or forwarded on `X-MacProvider-Internal-Conv`, no sticky-specific buyer-visible routing posture is implied, and v0.7 buyer-visible *routing* behavior is preserved. Auto-prefix `X-MacProvider-Internal-Conv-Cache` keys and `tier1_disclosure.prefix_cache` are the v0.9.28 exception and MUST be present on that default branch.

---

## 20. Operator questions

Most decisions are locked.

The following implementation details remain genuinely open:

1. Which email provider, if any, has the lowest practical free-tier operator cost for v1 magic links?
2. (Answered in v0.9.95: the console is the account UI.)
3. Should token estimation use a lightweight tokenizer package in Go or a deterministic byte/word heuristic until provider usage is reliable?
4. Should runtime kill-switch toggling use config file reload, SQLite runtime config, or an operator admin endpoint first?
5. What exact public copy should the beta-paused and signup-closed states use?

These questions do not block the normative architecture.

They MUST NOT reopen the locked decisions in Section 2.

---

## 22. Production launch gate checklist

Adapted from the 2026-05-29 independent security audit's "Production Gate Recommendations" section.

The operator MUST execute all 9 items before SPEC-006 v0.8 is deployed to production with public buyer access at `api.malibu.tech`. PG-9 is conditional and applies before, not after, flipping `routing.sticky_enabled: true` in production.

1. Provider tokens MUST be mandatory in production. [SPEC-002 v1.1.5 § 7.X PG-1]
2. Provider WebSocket endpoints MUST be shielded by proxy-level rate limits and connection caps. [SPEC-002 v1.1.5 § 7.X PG-2]
3. The public gateway MUST expose only buyer API endpoints; it MUST NOT expose coordinator internals. [SPEC-002 v1.1.4 § 7 nginx routing block]
4. Advertised provider concurrency MUST equal enforced runtime concurrency. [SPEC-001 v1.2.4]
5. Model identity MUST be either cryptographically verified or clearly labeled as provider-reported. [§ 5.3 above]
6. Buyer disconnect, provider disconnect, timeout, and cancellation MUST produce exactly one accounting outcome. [§ 7.2 + § 17 in v0.5; SPEC-001 v1.2.3 § 6.6 cancel-usage]
7. Tier 1 documentation MUST clearly state that provider-side prompts are plaintext to the provider runtime. [§ 1.6 above]
8. Default mode MUST NOT claim privacy, attestation, or hardware trust until the corresponding enforcement is live. The opt-in SPEC-049 privacy class is governed by its separate claims and limitations. [§ 1.6 above]
9. Sticky affinity disclosure parity MUST be complete before `routing.sticky_enabled` is set to `true` in production: the v0.8 § 1.6 and § 5.3.1 sticky disclosure language MUST appear in (a) the signup flow, (b) the single-page docs, (c) `/v1/models tier1_disclosure.sticky_affinity`, and (d) any SDK README the operator distributes. Operators who keep `routing.sticky_enabled: false` do NOT need to surface sticky-specific language. [§ 1.6 + § 5.3.1 above]

This checklist is the operator-side counterpart to SPEC-006 v0.8's spec-side disclosure language. Together they implement the audit's recommendation: keep Tier 1 narrow, explicit, and operationally hardened, while treating provider-private prompts, attestation, model integrity, sticky privacy disclosure, and marketplace-grade settlement as separate launch gates.


## SPEC-006-R023 — Trusted routing ownership identity

Every buyer inference hop (Chat Completions, translated Responses/Messages,
and relay-blind reservation/consume/dispatch) MUST derive account identity
from authenticated credentials and the gateway database. All GitHub identities
linked to that account MUST be read, without choosing only the first link.
The gateway MUST overwrite the internal routing identity header defined in
SPEC-002-R008; buyer-supplied copies MUST never cross the proxy boundary.
Successful no-link and lookup failure are distinct (`none` and `unavailable`).
Unavailable or malformed authoritative identity MUST never become a no-link
success. Wallet sessions use the persisted owning account; demo subjects have
no OAuth link. The coordinator rechecks its provider ownership before every
dispatch, including retries and resumed encrypted reservations.

These checks apply identically to streaming and non-streaming requests and
preserve supported tool-call and tool-result envelopes. Connected-app fixtures
prove only the covered API behavior; they do not establish installed-client
compatibility, additional model qualification, or private transport for
Responses/Messages.


## SPEC-006-R024 — Streaming request ceiling and explicit cut

The gateway MUST bound every streaming chat completion with the §17.5.1
ceiling. `timeouts.stream_ceiling_max_seconds` defaults to 3600 s; SPEC-002-R009
keeps the coordinator walls at or above it. When the ceiling cuts a stream
that is not structured output, the gateway MUST cancel the coordinator
request, MUST drop a partial SSE line the cut tore, MUST close an SSE event
whose blank-line separator had not arrived, and MUST write a standalone
terminal envelope as the last event, followed by
`data: [DONE]`:

```text
data: {"error":{"message":"Request reached the streaming time limit of <N> s and the response is incomplete; lower max_tokens or shorten the request","type":"api_error","code":"request_timeout","retryable":false}}
```

On `/v1/messages` the same code reaches the buyer as an Anthropic SSE
`event: error` (`type: api_error`, `code: request_timeout`,
`retryable: false`). Settlement MUST follow §17.7 for a gateway timeout with
partial output: `usage_events.outcome = "provider_timeout"`, prompt plus the
gateway-observed completion, under the §17.7.1 named mapping. No new money
outcome is introduced. The gateway MUST send the coordinator the absolute
ceiling as `X-MacProvider-Internal-Stream-Deadline-Unix-Ms` on authenticated
plain streams only, so the coordinator request log can label the cut
(SPEC-002-R009). The gateway MUST refuse a configuration whose
`quotas.reservation_max_age_hours` does not exceed the longest request bound
(the larger of the stream ceiling and the effective non-streaming wall) by at
least 60 s, so no quota reservation expires before its request settles.


## SPEC-006-R025 — Responses reasoning round trip

`POST /v1/responses` is a stateless facade over Chat Completions
(`store:false`). It MUST carry the model's reasoning in both directions.

Output. When the provider returns `message.reasoning_content` (streaming:
`delta.reasoning_content`, SPEC-018 §3.12), the response MUST contain one
`reasoning` output item per contiguous run of reasoning, placed before the
message, `function_call` and `custom_tool_call` items that follow it:

```json
{"id":"rs_<response suffix>","type":"reasoning","summary":[],
 "content":[{"type":"reasoning_text","text":"<reasoning>"}]}
```

`summary` is always present (Codex CLI requires it to parse the item); no
summary is generated. No `encrypted_content` is emitted. Streaming emits
`response.output_item.added`, `response.content_part.added`,
`response.reasoning_text.delta` per chunk, then `response.reasoning_text.done`,
`response.content_part.done` and `response.output_item.done`, and closes the
item before the first message or call item opens. Reasoning that arrives
after a message or call item opened is not returned (it would follow the
output it did not lead to). A stream that ends or fails during reasoning
closes the item before its terminal event (`response.completed`,
`response.incomplete` or `response.failed`). A stream whose upstream closes with
neither `[DONE]` nor a `finish_reason` MUST end in `response.failed` with
`error.code` `invalid_provider_response` and MUST NOT emit
`response.completed` (v0.9.79). Inline `<think>` text in
`content` remains stripped from the message and is not converted.
`usage.output_tokens_details.reasoning_tokens` MUST equal the provider's
`completion_tokens_details.reasoning_tokens` when it lies in
`[0, completion_tokens]`, else 0. Input, output and total token counts, the
usage row and settlement MUST be identical to the same response without
reasoning: reasoning tokens are already part of `completion_tokens`.

Input (`/v1/responses`). A `reasoning` input item MUST NOT be a 400. Its text is the
`reasoning_text`/`text` parts of `content`, or, when those are empty, the
`summary_text` parts of `summary`; other part types and `encrypted_content`
are ignored (`encrypted_content` is never decoded). Consecutive reasoning
items join with a newline. The text MUST be set as `reasoning_content` on the
next chat message built from the input when that message is an assistant
message (from `message`, `function_call` or `custom_tool_call`); if a user,
system or tool message comes first, it is dropped. It is never attached to a
non-assistant message. Coordinator validation and provider dispatch MUST
forward assistant `reasoning_content` unchanged, and the provider passes it to
the loaded template (SPEC-018 §3.12).

Input (`/v1/messages`). The text of an assistant message's `thinking` blocks
(joined with a newline) MUST be set as `reasoning_content` on the chat
assistant message built from that Anthropic message. `signature` is not
checked (this gateway emits an empty one, and Anthropic SDK clients echo
whatever they received); `redacted_thinking` `data` is opaque and dropped.

Input (`/v1/chat/completions`). Assistant `reasoning_content` MUST reach the
provider unchanged.

Security (all three surfaces). The reasoning text is the buyer's own conversation history. A
client can author any `reasoning` text, exactly as it can already author any
assistant message or `reasoning_content` on Chat Completions; it gains no
capability. It is plain text inside the existing request-body cap (§17.1) and
is counted by the prompt-token estimate like any other body string, so no
separate bound applies. The provider sees it as plaintext like the rest of the
prompt (Tier 1, §1.6).

Codex CLI 0.163 (`wire_api = "responses"`, custom provider) records items from
`response.output_item.done`, requires `summary`, and sends a reasoning item
back with its `reasoning_text` content and `encrypted_content: null`, so this
shape round-trips without an encrypted carrier.


## SPEC-006-R026 — Long-prefill streaming: keepalives and prompt-sized first token

Agent harnesses send first turns of 80k+ tokens; a provider that prefills at
a few hundred tokens per second needs minutes before its first token.

Keepalives. Every authenticated streaming response on `/v1/chat/completions`,
`/v1/responses` and `/v1/messages` MUST receive `: keepalive` SSE comment
lines every 15 s from the moment the gateway commits streaming headers until
the stream's `[DONE]` or end. Wholesale accounts also receive one at once
(their existing contract); for every other buyer the first comes after one
interval, so a stream that finishes sooner is byte-identical to before. The
Responses and Messages translators write the comment between whole
translated events, never inside one. SSE comment lines are ignored by
conforming parsers (WHATWG SSE; the OpenAI and Anthropic SDK decoders skip
lines starting with `:`). Keepalives are not content: they never re-arm the
first-token or decode-idle deadlines.

Decode progress (v0.9.72). Every streaming request to the coordinator MUST
carry `X-MacProvider-Decode-Progress: 1`. The coordinator then writes a
`: macprovider-decode-progress` comment line while the provider generates
output it holds back (SPEC-001-R015). The gateway MUST consume that line and
never forward it, so the buyer's bytes are unchanged. It is decode progress,
not content: it re-bases an armed decode-idle deadline as a content frame does,
but it never arms decode-idle, never disarms the first-token phase and never
counts toward billing estimates or TTFT. Bound: the provider and the
coordinator each send it at most once per second, and the stream ceiling still
applies from the first byte of the request.

Shared-prefill decode-idle (v0.9.72). A row on a shared provider can wait while
another row prefills the whole served context. The decode-idle deadline MUST
therefore be the larger of `streaming_idle_ms` and `ceil(served_context_tokens /
first_token_prefill_tokens_per_second)` seconds, the second term capped by
`timeouts.decode_idle_shared_prefill_max_ms` (default 60000). When the served
context is unknown the cap applies. Setting the cap to 0, or
`first_token_prefill_tokens_per_second` to 0, leaves `streaming_idle_ms`; the
cap does not change first-token scaling. With the defaults the allowance is
60 s for any served context of 6,000 tokens or more.

First-token deadline. The first-token phase (armed when streaming headers
commit) MUST be `first_token + ceil(estimated_prompt_tokens /
first_token_prefill_tokens_per_second)` seconds, never above
`stream_ceiling_max_seconds` (a `first_token` above the ceiling is clamped to
it), where `first_token` is the existing
`FirstTokenTimeout` and the estimate is the gateway's prompt estimate (body
bytes / 4 plus image allowances). `first_token_prefill_tokens_per_second`
defaults to 100 (DeepSeek-V4 prefills about 280 tok/s on a Studio, so this
covers a 2.8x slower provider); 0 disables scaling. Bound: the stream ceiling
still applies from the first byte of the request (since v0.9.98 it includes
the same prefill allowance, §17.5.1), and a buyer can extend its
own first-token wait only by sending a longer prompt, which the request-body
cap (§17.1) and its prompt billing already bound. Example: `first_token`
300 s and a 131k-token prompt give 1611 s.

## SPEC-006-R027 — Rollout buyer hold

A runtime rollout restores the pre-cutover databases when it fails. Rows a
real buyer wrote after the cutover must never be inside that window, so the
updater needs to keep real buyers out while it can still restore, and to drain
in-flight work under steady traffic.

The gateway MUST keep a buyer hold in process memory only. It MUST be off when
the process starts, unless the process environment sets
`MACPROVIDER_GATEWAY_START_BUYER_HOLD=1`. The Pearl updater sets that variable
in a runtime systemd drop-in for the gateway unit while a database restore is
still possible, so every gateway start in that window (a systemd restart
included) starts held. It removes the drop-in at the commit point, at rollback
before the previous binaries start, and in its reconcile.

`POST /admin/buyer-hold` MUST require the operator key, exactly like
`/admin/kill-switch`. Body: `{"active": true|false, "admit_api_key_sha256":
"<64 hex>"}`. The admitted hash is valid only with `"active": true` and is
cleared when the hold is turned off. Any other body is `400`
`invalid_buyer_hold`. `GET /admin/buyer-hold` with the operator key MUST report
`{"ok": true, "buyer_hold": {"active": bool, "canary_admitted": bool}}` and
change nothing; the updater uses it to prove the operator key before it stops
anything.

While the hold is on, every request except `/admin/*`, `/v1/status`, `/healthz`
and `/metrics` MUST be answered `503` with `Retry-After: 30` and the endpoint's
error envelope with `type: "server_error"`, `code: "public_api_paused"`,
`retryable: true`, unless its `Authorization: Bearer` token hashes (sha256) to
the admitted value. The check runs when a request arrives, so requests already
in flight, streams included, MUST run to completion.

`/healthz` MUST report the state as the boolean `buyer_hold`.

Bound: the hold has no timer. While the drop-in exists, a gateway restart
starts held again, so a rollout that dies leaves buyers held until one of
these happens:

- the updater's reconcile (the apply unit's `ExecStopPost`, or the
  `release_buyer_hold` step of `scripts/ops/pearl-runtime.sh`) finishes or
  rolls back the transaction and releases the hold;
- a gateway restart after the drop-in is gone;
- a reboot, which clears the runtime drop-in.

When the candidate keeps the live database schema, the updater releases the
hold as soon as the candidate starts and journals that the live databases are
kept. A later rollback then keeps row-level data the candidate wrote (ledger,
billing, reservation, request log). The previous binary reads it, because the
schema is unchanged.

## SPEC-006-R028 — Gateway serving telemetry quantities

The gateway's demand row (`demand_events`) records how a request was served,
as the gateway saw it. These are telemetry quantities. They are measured at a
different place, from a different start, over different deltas than the
coordinator's routing quantities, so they carry their own names.

Definitions. All times are the gateway's own clock.

- **Gateway request start** is the instant the gateway's chat handler starts
  for the request, the SPEC-019 v0.2 wall-clock zero point. Request-side
  surface conversion runs after it; response-side conversion runs after delta
  receipt and is excluded.
- An **upstream delta** is one `data:` frame of the coordinator's Chat
  Completions stream, read by the gateway before any surface conversion. Its
  receipt instant is when the gateway reads it. The gateway writes each frame
  to the buyer before it reads the next, so receipt instants include buyer
  write backpressure.
- The gateway keeps per-request `<think>` state for each choice's `content`,
  exactly as the Responses and Messages adapters do: text between `<think>`
  and `</think>` is reasoning, text outside it is answer. Some model families
  cannot split their thinking out of `content` (§5.3 `capabilities.reasoning`).
- A **reasoning delta** has `choices[].delta.reasoning_content` with
  non-whitespace text, or non-whitespace `content` text inside
  `<think>`…`</think>`. An empty think block (`<think>\n\n</think>`, as a
  model with thinking off emits) is not a reasoning delta.
- An **answer delta** has non-whitespace `choices[].delta.content` text
  outside `<think>`…`</think>`, a `refusal` or `text` with non-whitespace
  text, or a `choices[].delta.tool_calls[]` entry or `function_call` with a
  non-empty function name or arguments. A `tool_calls[]` entry that carries
  only an index is not. Text before a `</think>` with no opener is outside a
  think block and counts as answer, as in the adapters. One frame can be both
  a reasoning and an answer delta. Role-only frames, usage-only frames, SSE
  comments (decode-progress and keepalive included), terminal error envelopes
  and relay-blind opaque frames are neither.
- **Estimated answer tokens** are the bytes of the answer text (`content`
  outside `<think>`, `refusal`, `text`, each tool call's name once per
  choice and tool-call index, and tool-call arguments re-encoded as compact
  JSON with every number in its shortest spelling, or at their raw length when
  they are not one JSON value), divided by 4 and rounded up: the
  SPEC-002-R005 output estimate rule applied to answer text only.
  Whitespace-only visible text adds its bytes only once an answer delta has
  been seen. The estimate is bounded: choice indexes from 16 on share one
  think state, and past 64 distinct tool calls, or 1 MiB of held arguments,
  further tool-call bytes count at their raw length without being held. A
  stream past these bounds is estimated less exactly, never rejected.

The gateway MUST record, for a request whose coordinator response carries
`X-MacProvider-Streaming-Mode: incremental`:

- `gateway_first_reasoning_ms`: gateway request start to the receipt of the
  first reasoning delta. Absent when no reasoning delta arrived.
- `gateway_first_answer_ms`: gateway request start to the receipt of the
  first answer delta. Absent when no answer delta arrived.
- `gateway_output_rate`: estimated answer tokens minus 1, divided by the
  window from the receipt of the first answer delta to the receipt of the
  last answer delta, in tokens per second (stored in millitokens), clamped at
  2000 tokens per second, the coordinator's decode-rate ceiling. Absent when
  the estimate is below 8 or the window is under 50 ms.

`gateway_output_rate` is an estimate on the same basis for every model
family. No provider-reported token count enters it: completion token counts
differ between families (a Harmony model reports its final channel only,
SPEC-018 AC-60). It is the answer rate the gateway observed, buyer write
backpressure included. The provider-reported completion and reasoning token
counts stay on the same row as labels only.

Under any other streaming mode (`buffered_kill_switch`,
`buffered_provider_downgrade`, `buffered_tool_selection`, SPEC-018 AC-45), or
without the header, all three are absent: the first delta follows the whole
generation. A non-streamed request records none of the three for the same
reason. Relay-blind and privacy-class requests write no demand row. Absent means stored as SQL `NULL`, never `0`,
so an aggregate cannot mistake a missing sample for a fast one.

The three quantities are the same on Chat Completions, Responses and Messages,
because all three read the same upstream stream. A Messages request without
`thinking` still records `gateway_first_reasoning_ms` when the provider
reasoned, even though the buyer does not see that reasoning.

Labels. A row carries labels. A label describes a sample. It MUST NOT enter
any of the three quantities above, and it MUST NOT enter any routing input.

- `streaming_mode` is the validated `X-MacProvider-Streaming-Mode` value, or
  empty when absent or outside the SPEC-018 AC-45 vocabulary.
- `serving_engine` is the `engine` member of the coordinator's
  `X-MacProvider-Route-Trace`, taken only after the value passes the exact
  SPEC-002-R007 grammar check of SPEC-006-R020: `general_mlx`,
  `continuous_batching`, `native_mtp` or `unknown`. A missing or invalid trace
  stores `unknown`. It names the engine family of the first-selected
  provider. It does not describe a coordinator failover target, whether this
  request actually ran batched or with MTP, the active row count, or a shard
  group. It differs from the existing `engine_class` column, which records the
  runtime class the buyer selected with `X-MacProvider-Engine-Select`
  (SPEC-006-R016) and is empty when the buyer selected none.
- Provider-reported timing (the provider usage fields
  `macprovider_queue_ms`, `macprovider_first_token_ms`,
  `macprovider_first_answer_ms` and `macprovider_decode_ms`), when present in
  valid provider usage (streamed or not), is stored as a label only when each value is an
  integer from 0 to 3600000; any other value stores absent. A later usage
  frame without a field keeps the last value reported for it.
- `served_path` and `served_rows` come only from the coordinator's internal
  `X-MacProvider-Internal-Served-Path` (SPEC-002-R007), read from the response
  headers and, once the body has been read to its end, from the response
  trailers; a valid trailer value replaces a header value. A value that does
  not match the SPEC-002-R007 grammar byte for byte is ignored. `served_path`
  stores `serial`, `continuous_batching`, `native_mtp`, `shard_group` or
  `unknown`, and `served_rows` stores 1..256, or absent when `served_path` is
  `unknown`. With no valid value both are absent (SQL `NULL`). They describe
  the provider attempt that served the request, after any failover, where
  `serving_engine` describes the first selection. The value is the provider's
  own report, checked by the coordinator only for consistency with the
  provider's own profile; it is self-reported and unverified. Relay-blind and
  privacy-class requests write no demand row, and the gateway ignores the
  value on a relay-blind response, so they never carry it.
- Both columns are added idempotently to fresh and existing tables (a
  duplicate-column error on a concurrent add is tolerated), with no schema
  version change. A CHECK cannot be changed on an already migrated table, so
  the `served_path` vocabulary is enforced by the gateway at insert, not by
  the column: the column only bounds the length (`served_path IS NULL OR
  length(served_path) <= 32`), and the store maps a path outside the
  vocabulary to `unknown`. `served_rows` has the bound `served_rows IS NULL
  OR served_rows BETWEEN 1 AND 256`; the store stores a count outside it, or
  any count with `unknown`, as absent.
- The served-path value MUST NOT reach a buyer: it is in the
  `X-MacProvider-*` namespace the gateway removes from every buyer response,
  the gateway forwards no coordinator trailer, and a buyer-supplied
  `X-MacProvider-Internal-Served-Path` request header is stripped at ingress
  with every other `X-MacProvider-Internal-*` header. The row count says how
  many requests shared a provider, so it is never added to usage, the route
  trace, a receipt, the gateway's request log line or any buyer-facing
  endpoint.
- Known gaps. Both are absent until providers on a CLI that sends
  `served_path` are serving, on the HTTP-forwarding path, and when the
  coordinator wrote no value. A streamed request reads the trailer only when
  the gateway reads the stream to its end: on every surface (Chat
  Completions, Responses, Messages) it drains to the end after its terminal
  event only when the coordinator declared settlement-finality trailers and
  the attempt has a route snapshot, which it does for a gateway that
  negotiated them under its service bearer and an account context. Without that declaration, or when the drain stops at
  its 5 s or line-size bound, an incrementally streamed request stores
  absent. A profile change between dispatch and completion can turn a genuine
  report into `unknown`.

The stored `serving_engine` and `streaming_mode` vocabularies equal the
validators' vocabularies. The store maps any other value to `unknown` or
empty, so a value added to a validator alone never loses the row.

Aggregates. p50 and p95 of `gateway_first_reasoning_ms`,
`gateway_first_answer_ms` and `gateway_output_rate` MUST be available per
requested model and `serving_engine`, over successful rows in a time window.
Each is the nearest-rank value over the non-absent values: with `n` samples
in ascending order, the value at rank `(p × n + 99) / 100` in integer
arithmetic, with the sample count. p50 is null below 5 samples and p95 below
20. The `unknown_model_id` and `invalid_model_id` buckets are excluded,
because they pool different models. They are read with
`GET /admin/demand-latency?window=24h|7d|14d` (default `24h`), which requires
the operator key exactly like `/admin/feedback-summary` and reads through the
gateway's read-only database handle. The response names no provider id and no
buyer hash. No buyer-facing endpoint serves them.

The same read returns `served_path_cells`: the same three quantities per
requested model, `served_path` and `served_rows_band` (`1`, `2-4`, `5-8`,
`9-16`, `17+`, or `unknown` when `served_path` is `unknown`), with the same
percentile rule, small-sample nulls and window, over successful rows that
carry a `served_path`. The existing `cells` array keeps its key (`model`,
`serving_engine`) and its members, so a reader of it is unaffected. A band,
not the exact row count, is returned so a cell holds enough samples for a
percentile. `served_path_cells` are not qualification or campaign goal-metric
evidence; SPEC-048 R015 is.

Legacy fields. The demand-row `time_to_first_token_ms` and
`output_tps_millitokens` keep their pre-R028 values and are legacy: the first
ends at the first output delta (reasoning included) or falls back to the sum of
coordinator phase headers, and the second divides the provider-reported
completion count by the coordinator's first-byte-to-done header. New reports
MUST use the R028 quantities.

Non-normative note. These are not the SPEC-002-R005 quantities. Routing TTFT
starts at provider dispatch start, ends at the first delivered content or tool
call, and ignores reasoning. The routing decode rate uses the same output
estimate rule but the coordinator's own delivery clock and output. The R028
quantities live only in the gateway's demand rows and its operator read.
Nothing in the gateway sends them to the coordinator, so they never reach the
routing performance store.

## SPEC-006-R029 — Hosted swarm caps and per-seat latency

`POST /v1/swarm/completions` and `POST /v1/swarm/batch/completions` run a
buyer's agents as seats. Each seat is one Chat Completions request on the
buyer's account, metered and billed like any other.

**Caps.** Both endpoints accept two optional integers, `max_total_tokens` and
`max_total_usd_micro`. The second is in millionths of a US dollar. `0` or
absence means no cap; a negative value is `400` `invalid_swarm_spec`, and a
value that is not an integer is `400` `invalid_request_body`. When both are
set, both apply.

A cap covers one call: one swarm completion, or one whole batch. Calls that
reuse a `swarm_id` each have their own cap. `GET /v1/swarms/available` lists the
caps the gateway enforces in `caps`. A client that relies on a cap MUST check it
there first, because a gateway from before v0.9.93 ignores `max_total_usd_micro`.

While a cap is set:

1. Seats run one at a time, across every task of a batch, so seats cannot pass
   the cap together.
2. Once any seat of the call ends without complete usage (a failed, cancelled,
   duplicate or unpriced seat included), no further seat starts.
3. A seat held back by a cap does not run and has no entry in `seats`. The
   response reports `budget_reached: true`, and `status` is `budget_exceeded`
   unless every seat that ran failed. `budget_reached` is also `true` when a cap
   is used up, or usage is incomplete, after the last seat. A call in which no
   seat ran reports complete totals of 0.
4. A council whose judges did not all run because of a cap is `FAIL`, whatever
   the others answered.

**Dollar cap.** The gateway prices each seat from the coordinator's
`/v1/rate-card`. It reads the card for the call's first seat and again after every
dispatched seat. Only seats the cap refused in between share one read, and a read
is never shared between calls or taken from the public feed cache. The
seat's row is the one for its model id, then for its normalized model key. The
`default` row MUST NOT be used. The price is unknown when there is no row, or
when a rate, `global_multiplier_ppm` or `usd_per_million_credits` is missing or
not positive. A seat with an unknown price MUST NOT be dispatched. It is
reported as failed with `http_status` `400` when the rate card has no usable
price for the model, and `503` when the rate card could not be read. Pool models
(§5.4.3) have no rate-card row, so they are not supported with a dollar cap.

The cost of a number of tokens is the list-price gross (SPEC-005 §11.7, with no
prompt-cache discount) rounded up to a whole credit, then converted to
micro-dollars and rounded up again, so it is never below the list-price gross at
the rates the gateway read. Money is computed in integers and exact fractions,
never floating point.

A seat's upper bound is the cost of its §7.2.1 prompt reservation at the prompt
rate, plus its output limit at the higher of the prompt and completion rates.
With a dollar cap, a seat without `max_tokens` is limited to 8,192 output tokens,
or to what is left of `max_total_tokens` when that is less.
The seat MUST NOT start when the upper bound is more than what is left of the
cap. After the seat, its cost at that same price is subtracted from the cap.

With a dollar cap set, a seat that ended with complete usage reports
`usd_micro`, and `usage` reports `complete_total_usd_micro` when every seat that
ran has a `usd_micro`. Otherwise each field is absent. They are estimates for
the cap. The billed amount is the wholesale statement (SPEC-005 §11.7), or for a
prepaid buyer the balance charge (SPEC-052-R004).

The cap holds at the prices the gateway read. Under enforce settlement it covers
one provider attempt per seat, while a balance charge adds up every payable
attempt. It counts a credit at the rate card's `usd_per_million_credits`.

**Per-seat latency.** Each seat in `GET /v1/swarms/{swarm_id}/usage` reports
`latency_ms`: the sum, over the seat's requests, of the gateway's wall time from
receiving the request to finishing it. Requests that overlapped are each counted
in full. It is `null` when any of the seat's requests has no recorded latency
(requests from before v0.9.93), or when the read was cut at its row limit. The
read returns only the authenticated account's rows; another account's swarm with
the same `swarm_id` MUST NOT affect it, and a `swarm_id` the account has not used
is `404` `swarm_not_found`.

## SPEC-006-R030 — Router Backend: router-only chat completions, dual-tier spillover, isolated routed billing, and privacy-preserving passthrough

When `router_backend.enabled: true`, the gateway exposes configured routed
catalog models for `POST /v1/chat/completions` and merges them into
`GET /v1/models`. Models configured with `allow_spillover: true` route to
Apple Silicon first when capacity is available and spill over to the routed
backend only on local capacity saturation with zero prior provider dispatch;
TEE pinning and routed `/v1/messages` / `/v1/responses` remain deferred to
later phases.

1. **Discovery (`GET /v1/models`) and status (`GET /v1/status`, `/healthz`).**
   Enabled router-only model entries are appended additively to `GET /v1/models`
   only for eligible callers (hidden from Demo, `WalletSession`, and wholesale
   callers) with `id`, `owned_by`, `max_output_tokens`, `context_length`,
   `max_context_tokens`, `capabilities` (including `vision: false`), and
   `routed: true` if absent from coordinator `/v1/models`. Each model's
   `max_output_tokens` defaults to `router_backend.models[].max_output_tokens`
   unless explicitly overridden by `limits.model_max_output_tokens`.
   `tier1_disclosure` adds `routed_backend` disclosure metadata
   (`plaintext_to_router: true`, `hardware_attestation: "none"`,
   `receipts: "none"`). `GET /v1/status` and `/healthz` remain coordinator-only
   in Phase A.
2. **Account eligibility & Phase A request gates (fail closed).** On
   `POST /v1/chat/completions` for a configured router-only model, the gateway
   MUST enforce fail-closed gates before any outbound router call:
   - Demo callers -> HTTP 403 `routed_model_demo_forbidden` (unauthenticated callers return HTTP 401)
   - `WalletSession` (`mps_`) callers -> HTTP 403 `routed_model_wallet_session_forbidden`
   - `/v1/messages`, `/v1/responses`, `/v1/swarm/*`, or hosted swarm seats -> HTTP 400 `routed_model_endpoint_unsupported`
   - `relay_blind` / SPEC-049 privacy-class callers -> HTTP 400 `privacy_mode_unsatisfied`
   - Trusted pool / engine selectors and free `donation` / `wholesale_postpaid` accounts -> HTTP 403 `routed_model_billing_unsupported`
   - Non-positive `max_tokens` or `max_completion_tokens` (`< 1`) -> HTTP 400 `max_tokens_exceeded`
   - Non-text multimodal `content` parts (such as `image_url`) -> HTTP 400 `unsupported_media`
   Only authenticated prepaid (`SPEC-052`) and active stake-allowance (`SPEC-050`)
   accounts MAY dispatch to a router-only model (governed by coordinator credit
   holds and gateway per-account concurrency limits `account_concurrency_exceeded`,
   not free-tier daily token quotas). Coordinator-first precedence refreshes `/poolz`
   on cold/expired cache and fails closed (`503 coordinator_unavailable`) if
   coordinator status is unreachable.
3. **Isolated billing lifecycle & write-ahead journal.**
   - Before making the outbound router HTTP call, the gateway calls coordinator
     `POST /internal/routed-billing/admit` with `{request_id, account_id, model,
     funding, day, max_prompt_tokens_bound, max_output_tokens_bound}`. Duplicate
     `request_id` admissions return HTTP 409 `duplicate_request_id` without
     dispatching upstream; 404 or 5xx fails closed (`503 routed_billing_unavailable`).
   - After `admit` returns `{hold_id, bound_credits}`, the gateway writes a
     durable `EffectRoutedDispatch` journal record (`hold_id`, `bound_credits`,
     `model`, `funding`) before initiating the upstream HTTP request (`0` retries;
     `DisallowRedirects`; HTTPS non-loopback `base_url`).
   - Pre-response upstream transport/timeout/status errors and explicit upstream error payloads with zero relayed choice content settle at `0` credits; valid responses lacking usable `usage` or post-dispatch/mid-response client disconnects without usage settle at `bound_credits`; client disconnects do not trip the circuit breaker. Transient inline close failures retry up to 3 times before persisting a durable `EffectRoutedClose` journal record for measured recovery. Startup journal recovery bypasses grace for `EffectRoutedDispatch` before listening, while periodic recovery skips live in-flight holds and respects `max(grace, router_backend.timeout_s + 30s)`.
4. **Strict request/response allowlists and prefix-cache isolation.**
   - `validateChatRequestFieldNames` accepts `max_completion_tokens` (clamped
     identically to `max_tokens`) and `stream_options`.
   - Outbound `routerBody` is rebuilt from a strict allowlist (mapping `max_tokens`
     to `max_completion_tokens` clamped to model limit, setting `store: false`,
     omitting `user`, emitting `stream_options: {"include_usage": true}` when
     streaming, and setting `prompt_cache_key` to a rotating per-credential HMAC
     domain tag). Only `Authorization`, `Content-Type`, and `Accept` headers are
     sent upstream.
   - Upstream JSON responses, SSE chunks, and error envelopes are rebuilt from
     strict field allowlists with zero upstream headers copied. Any upstream
     `usage.prompt_tokens_details.cached_tokens` or `cached_prompt_tokens` MUST
     be overwritten to `0` on the buyer response and SSE usage chunk.
5. **Concurrency and breaker isolation.** Outbound router calls pass through a
   dedicated global semaphore, per-model semaphore, and per-upstream circuit
   breaker keyed by resolved endpoint `base_url` (`router_backend.models[].base_url`
   and optional `router_backend.models[].api_key` `env:` override, defaulting to
   `router_backend.base_url` and `router_backend.api_key`), isolated from coordinator
   pools and from failures on unrelated upstream endpoints.
6. **Apple Silicon-first → routed spillover (`allow_spillover: true`).**
   When a model is served by Apple Silicon providers (`coordinatorServesModel == true`)
   and is configured with `router_backend.models[].allow_spillover: true`, requests
   MUST dispatch to the Apple Silicon coordinator path first. Only when:
   - Gateway model-shared concurrency (`acquireModelSlot`) saturates with `errModelAtCapacity` (not `account_concurrency_exceeded`), OR
   - The coordinator returns HTTP `503` or `429` AND BOTH `!priorProviderDispatch` (no earlier retry attempt dispatched to a provider) AND `X-MacProvider-Settlement-No-Prior-Dispatch == "1"` hold,
   and the caller is eligible (authenticated non-wholesale API key on `/v1/chat/completions`, default `pool` privacy mode, no Trusted Pool/engine selector, no swarm affinity), the gateway MAY attempt `tryRoutedSpilloverChat`. If routed admission or availability declines, spillover MUST fail back cleanly without mutating the HTTP response so the caller receives the original saturation response; once routed admission succeeds, the gateway MUST refund any local quota reservation and release any held local model slot before journaling `EffectRoutedDispatch` and dispatching upstream.
7. **Private demand telemetry & stats.** Completed and failed routed requests
   record gateway `demand_events` with `served_path = "routed"` for the caller's
   `/v1/usage` breakdown, without storing raw prompts, outputs, or upstream host
   metadata.
