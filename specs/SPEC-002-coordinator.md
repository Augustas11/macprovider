# SPEC-002 — Phase 4 Coordinator: Mac Provider Request Router

**Version:** 1.6.47 (2026-12-05, established provider tokens get a pre-login overflow pool)

**Change log v1.6.47 (2026-12-05):** R-7.9.6a. When the shared pre-login pool
(`ws.max_unauthenticated_conn`) is full, an upgrade carrying an established
provider token may take one of 8 credential overflow slots. Established means
the token has the issued shape (64 lowercase hex), is active, has been used,
and is at least 24 hours old, checked by one read-only lookup; tokens anyone
can mint through tokenless provisional bootstrap do not qualify. Each provider
ID holds at most one slot and gets at most one overflow admission per 30 s,
and an overflow socket must finish its whole handshake within 3 s. Idle tokenless sockets can
no longer lock out established providers. Per-IP limits are unchanged.

**Change log v1.6.46 (2026-12-05):** A WebSocket dispatch raises an output
ceiling of 0 or 1 to 2. Older provider CLIs do not accept 0 or 1 in that field.

**Change log v1.6.45 (2026-12-01, Related: #2548):** `pool.max_concurrency_ceiling`
defaults to 32, the provider CLI's own row ceiling, instead of 8. The clamp
on a heartbeat's `max_concurrency`, its derived slot counts and a
`state_update` raise is unchanged; only the bound moves, so a Mac whose
SPEC-038 CB self-check verifies more than 8 exact, faster rows is routed at
its verified count. A claim above 32 is still clamped and counted. The
checked-in Pearl template pins 32; the value takes effect on a coordinator
restart.

**Change log v1.6.44 (2026-11-29, Related: #2530):** Three coordinator
capacity and admission fixes.
(1) SPEC-002-R011 sanction identity and catalog admission (the hello gate,
the admission ceiling and every other `HighestClaimedTier` lookup) resolve a
model alias. After the exact row key and `model_id` lookups miss, a name
that `billing.ModelsEquivalent` makes the same model as rows' keys or
`model_id`s, with the same quantization suffix (`-4bit`, `-8bit`,
`-mxfp4-q8`) as each row's `model_id` or none, names those rows when they
share one `model_id` (tier rows of one model), and admission takes the
highest tier of them. Routing and
billing already accepted these spellings, so a provider advertising the bare
`sage-s2.1-flash-oq4e-mtp` got `autotune_model_uncatalogued` from a hello
gate that its buyers' requests passed. An alias that matches rows of two
different `model_id`s, or another quantization of a row's weights, names no row. An alias maps to the
row's identity, so a per-model sanction cannot be dodged by advertising it.
(2) A clean `ready` report with free seats clears a thermal hold while chats
are forwarded (v1.6.2), at the report's count capped at `slots_total` minus
the forwarded chats, and a provider left `busy` with free seats by a
cleared hold returns to `ready`.
(3) A `state_update` whose `slots_total` is above the live `max_concurrency`
(a CB self-check grant raising 1 row to 4) applies at once, bounded by
`pool.max_concurrency_ceiling`, the bound a heartbeat's own
`max_concurrency` gets, and raises the live `max_concurrency` with it so
`slots_total` never exceeds the relay's admission cap. Seats a raise adds
while the coordinator owns occupancy open at once, within `slots_total`
minus the forwarded chats and never above the `slots_free` the same report
gives. A `state_update` never lowers `max_concurrency`;
the next heartbeat sets it.

**Change log v1.6.43 (2026-11-24, Related: #2467):** The v1.6.34 gate for a
family whose reasoning the provider must split off the answer now also
covers Inkling 2 (`inkling2` grammar, SPEC-018 v0.3.20): every Inkling 2
request, plain chat included, reaches only a native provider that declares
the family for its exact loaded model, with the same 503, settlement and
encrypted-reservation behaviour as MiniMax M3. Other families are unchanged.

**Change log v1.6.42 (2026-11-16, Related: #2338):** `SPEC-002-R011`
keys every per-model sanction on the resolved catalog row, not on the
spelling. A signed catalog row is reachable as its row key and as its
`model_id`; both names map to one sanction identity, the row's normalized
`model_id`, and an id that names no catalog row keeps its canonical model
id. SPEC-036 FR-25 suspension and verification keys, not-loaded strikes and
identity pins use it, so a provider cannot leave a sanction behind by
declaring a model under the row's other name. A warm set of two or more
entries in which two entries (the primary included) name one row, or a
session whose `supported_models` names one row twice while it carries such
a warm set, takes the existing bad-`warm_models` path. A warm set of one is
never affected. The route snapshot flag follows SPEC-022 v0.4.15. No trust
tier or attestation label changes.

**Change log v1.6.41 (2026-11-16, Related: #2338):** `SPEC-002-R011`
gains a decode rule: a model id is accepted only in a spelling whose
canonical form (trimmed, Unicode NFC, lower case) is its ASCII lower case;
every other spelling is rejected through the field's existing invalid-frame
path, so one canonical key names a model everywhere. A further member counts
toward a multi-model session only with `slots_total >= 1`. The route
snapshot flag follows SPEC-022 v0.4.14 (the served entry's own passing
verification). The legacy drain is seeded from the session's open
dispatches made without a served model only, and relay-blind and
privacy-class dispatches of a multi-model session are booked on the
primary. The `model_not_loaded` rule states its trade-off: two genuine
eviction races within 120 s count as a breaker fault. No trust tier or
attestation label changes.

**Change log v1.6.40 (2026-11-16, Related: #2338):** `SPEC-002-R011`
defines a multi-model session: at least two entries `warm` and
`hash_verified`; any other warm set is a legacy session. A malformed
`warm_models` on `hello` or `auth_request` is dropped with one structured
warning and the session proceeds as legacy instead of closing. The
heartbeat warning is rate-limited to one per session per minute; the third
consecutive rejected `warm_models` drops the kept entry set. A served model
that left the set never resolves to the legacy session, and requests open
on a legacy model demoted to a further entry stay that entry's.
`model_not_loaded` strikes are kept per session and model for 120 s across
state changes, drops, re-adds and promotions. No trust tier or attestation
label changes.

**Change log v1.6.39 (2026-11-16, Related: #2338):** `SPEC-002-R011` says
what the code now does after the freeze audit: a warm set of exactly one
member is a legacy session (no entry list, no `served_model_id`, legacy
`model_not_loaded` handling); a malformed `warm_models` on a heartbeat is
logged once and only the warm-set update is dropped, the rest of the
heartbeat applies; the primary entry is checked for equality with the top
level only; each further entry carries its own identity pin and its own
SPEC-036 suspension; a refused further entry is held until a `ready` or
`busy` heartbeat reports free seats for it; a second `model_not_loaded`
from one entry within 120 s is a breaker fault; `models_available` lists
only in-service entries whose hash did not fail; `credits_by_model` leaves
rows without a model out of the split. No trust tier or attestation label
changes.

**Change log v1.6.38 (2026-11-16, Related: #2338):** `SPEC-002-R011` *Pool
and operator views* adds the operator explorer (SPEC-007 v0.5.3):
`models_available` lists every entry's model and each provider row carries
`warm_models` (each entry's model, primary flag, state and seats), behind
the explorer's operator bearer. The provider earnings read (SPEC-005 v0.6.26)
adds `credits_by_model`, the payable credit total split by each row's
model. Read-only; no routing, settlement or payout change. No trust tier or attestation label changes.

**Change log v1.6.37 (2026-11-15, Related: #2338):** `SPEC-002-R011` says
what the code does: the strict `warm_models` decoding rules and bounds (64
entries, 4096 seats, 10 000 000 context tokens, 1 000 000 tokens/s, 100 000 B
parameters, unknown entry fields ignored, the primary checked field by field
against the top level, a session without `supported_models` limited to a warm
set of one); what a further entry keeps and what is cleared on it (the
SPEC-047 admission binding, identity pin and native-MTP canary stay with the
session's primary); per-entry seats, the slot-queue key, sticky and pins per
model, and primary-only relay-blind, privacy-class, pool-model and BYOM
routing; `model_not_loaded` failover; `/poolz` entry rows and session-level
summary slots; and the gateway counting a session once. No trust tier or
attestation label changes.

**Change log v1.6.36 (2026-11-15, Related: #2338):** Adds `SPEC-002-R011`. A
provider process may keep a set of warm models (SPEC-001-R016). The
coordinator keeps one session per provider and, under it, one pool entry per
warm model: hash state, catalog and CB / native-MTP admission, slots, state,
throughput and measured performance are per (provider, model), and routing
selects an entry and dispatches with `served_model_id`. A provider that sends
no `warm_models` is a warm set of one and is handled exactly as before. Route
snapshots, receipts and settlement use the dispatched entry's model. The
breaker counter stays per provider session. Trust tier and attestation labels
are per provider session and unchanged.

**Change log v1.6.35 (2026-11-14, PR #2374, Related: #2371):** A provider
that is busy serving is not degraded. FR-B1 defines **in service**
(`pool.Provider.InService`: routable, or blocked only by capacity: every slot
in flight, or a thermal or queue-full hold; a provider with no slots is never
in service), the one definition SPEC-006 §5.6 and SPEC-017 §5.2c count.
FR-B1 per-model `degraded` counts providers in service and drops the "all
`slots_free` equal 0" rule. FR-O2 `/poolz` rows gain `in_service` (that
predicate under the same public gates as `routing_eligible`) and the summary
gains `in_service`; `serving_eligible` keeps its v1.6.17 meaning because the
gateway's served-context grant and decode-idle timeout read it. FR-O1
`/healthz` on both ports adds `pool_busy` (state `busy` and in service); a busy
provider that is not in service counts in `pool_degraded`, with the pool
`degraded` state. `GET /v1/pool/check` reports `busy` as `busy`, no longer
as `degraded`.

**Change log v1.6.34 (2026-11-14, Related: #2189):** The v1.6.24
`tool_grammar_provider_unavailable` gate was scoped to tool requests and tool
history. For a family whose reasoning the provider must split off the answer
(MiniMax M3, SPEC-018 §3.12), every request, plain chat included, reaches
only a native provider that declares the family for its exact loaded model,
on selection, sticky and provider pins, queued reconnects, and relay-blind
and privacy-class reservations alike. On plaintext routes, with none it fails
503 `tool_grammar_provider_unavailable`, retryable, with the same settlement
as the tool-request case (SPEC-006 §17.9). A request without tools gets the
message "No provider serving this model supports its output format yet";
tool requests keep the tool-grammar message. Encrypted reservations keep
their closed inventories and fail before any quota hold: a relay-blind
reservation skips the provider and gets the retryable SPEC-041-R007
`relay_blind_provider_unsupported`, and a privacy-class reservation gets the
SPEC-049-R013 pre-consume `privacy_class_unavailable`, which names no
per-provider cause. External runtimes and other families are unchanged.

**Change log v1.6.33 (2026-11-13, Related: #2341):** `SPEC-002-R007` adds the
served-path label. A provider's `status: "complete"` `inference_response_end`
may carry `served_path` (SPEC-001 §6.6): a closed serving path (`serial`,
`continuous_batching`, `native_mtp`, `shard_group`) and the mean active rows
over the request's decode steps, 1..256. The coordinator decodes it strictly,
checks it for consistency with the provider's own R006 profile and
shard-group advertisement as recorded at dispatch (it is self-reported and
unverified), and writes `X-MacProvider-Internal-Served-Path` to the gateway
only, by the same header-or-trailer rule as
`X-MacProvider-Timing-Provider-Decode-Ms`. Unlike the route trace it
describes the provider that served after a failover. It is a label:
`SPEC-002-R005` lists everything it never enters. The SPEC-015 v0.4 receipt
tuple and buyer-visible usage are unchanged.

**Change log v1.6.32 (2026-11-13, Related: #2319):** The provider heartbeat
example lists the SPEC-001 v1.9.55 observability fields
`decode_tps_since_last`, `native_mtp_proposed_tokens_since_last` and
`native_mtp_accepted_tokens_since_last`. The coordinator does not read them
and accepts a heartbeat that carries them or omits them; no coordinator
behavior changes.

**Change log v1.6.31 (2026-11-13, Related: #2321):** Defines **routed
throughput** in `SPEC-002-R005`: the measured decode average, blended with the
heartbeat `throughput_tps_estimate` as the existing capped prior, when the
provider's decode signal is fresh, and the estimate otherwise. The objective
sort still runs on the estimate; afterwards only decode-fresh candidates are
reordered by routed throughput, among the positions they already hold and
within equal non-throughput objective keys, so every unmeasured candidate
keeps its position and with zero or one decode-fresh candidate the order is
unchanged; pairwise comparisons (epsilon cohorts, sticky, tiebreak) of a fresh
and an unmeasured candidate use estimates. Pinned requests record no
observation; an attempt whose buyer writes and flushes blocked at least 5% of
its decode window yields no decode sample, and every other sample is unchanged;
samples more than 5 s in the future are not recent. SPEC-004 FR-SR-16 epsilon
cohorts compare routed values only between two decode-fresh candidates. The
`routing.min_provider_throughput_tps` floor (buyer selection, the slot-queue
re-check and `/poolz.routing_eligible`, which feeds `serving_eligible`)
compares routed throughput. The store is keyed by the served model ID of the
dispatched provider snapshot (case-folded) instead of the buyer's requested
model string, so one record serves exact, alias, class and differently cased
requests and can be read without a request; one store is shared by buyer
routing, `/poolz` and the explorer. The store stays in memory: after a restart
every provider is ordered by its estimate until it is decode-fresh again.
`/poolz` rows, the `/poolz` per-version segments, the operator explorer
provider rows and the SPEC-004 routing-decision `candidate_set` show the
measured values next to the estimate. No admission, trust tier, pricing,
settlement or buyer-visible grammar changes.

**Change log v1.6.30 (2026-11-07, Related: #2247):** `SPEC-002-R004` reload.
An exact revocation of a connected buyer-serving session marks that session
update-only in place. The WebSocket stays open, the session is not
buyer-routable, and no other session is closed. A reload that would reject a
connected session for any other reason is refused and the running policy
stays. `latest_binary_version` is published on the same successful SIGHUP, so
`/healthz` `recommended_binary_version` matches the file the reload applied.
`required_binary_version` stays startup-only. The CLI train applies
compatibility, recommendation and revocation edits with SIGHUP plus `/healthz`;
`privacy_class.release_code_identities` still restarts. The applied-config
proof is the last `coordinator_config_applied` event whose source is `boot`
or `sighup`. A rejected reload logs no such event. Readiness for an
update-only session omits `buyer_serving`, and the open socket receives
`compatibility_policy_v1` (accepted set, recommended set, live
`latest_binary_version`, and `compatibility_set_revoked` when the revocation
is exact) with no new credential.

**Change log v1.6.29 (2026-10-25, Related: #2111):** Registers `SPEC-002-R010`. An encrypted
`inference_response_end` for a request whose retired entry had expired (5 min)
was treated as an AEAD failure and closed the whole provider session, failing
every other request in flight on it. A response frame for a request the
coordinator is not serving is now authenticated, its P2C sequence slot
consumed, and the frame discarded with a structured log and a counter; the
WebSocket stays open (FR-P18.1 rule 1). Only a frame that claims the current
key epoch and fails authentication remains an AEAD failure (SPEC-008 §6.7.1).
Retired requests are remembered for `routing.request_timeout_s` plus one
minute (floor 5 min), at most 8192 per provider session.

**Change log v1.6.28 (2026-10-24, Related: #2107):** Registers
`SPEC-002-R009`. `routing.request_timeout_s` and `provider_http.timeout_s`
default to 3600 s (were 900 s), the twin walls of the gateway's new 3600 s
streaming ceiling (SPEC-006 v0.9.67). The C2/C2b relations are unchanged, so
Pearl's gateway non-streaming wall and header timeout move to 3660 s with
them. A stream the gateway cut at its ceiling reaches the coordinator as a
buyer cancel; its `request_log` row now carries `error_code` `request_timeout`
when the gateway's declared deadline has passed. Status, terminal state,
tokens and settlement are those of the buyer cancel; billing reads the code
like an empty one. Pearl preserves its live config, so the walls are raised
there by `scripts/ops/pearl-runtime.sh` `PEARL_RUNTIME_TASK=stream-ceiling`.

**Change log v1.6.27 (2026-10-24, Related: #2107):** FR-B1 lists a model
while at least one of its providers passes every routing gate except free
slots (`pool.Provider.ListingEligible`: RoutingEligible without the
free-slot term). A model whose providers are all saturated stays on
`/v1/models`; every admission, trust, Tier-2, BYOM, pool, compute-integrity
and conformance exclusion still applies, and the Pillar A hash state counts
the same providers the entry lists. Selection and routing are unchanged: a
request for a saturated model still gets the ordinary queue, 429 or 503.

**Change log v1.6.26 (2026-10-23, Related: #2107):** Mirrors SPEC-018 v0.3.3
§3.11. `providerSupportsToolSelection`, the predicate behind selection, pinned
provider or session routes, route snapshots and queued revalidation, accepts a
`required`/named request whose declared schemas include one outside the strict
subset only from a capability entry declaring
`schema_profiles:["ordinary-parameters-v1"]`. Providers without it keep
serving `auto` and strict-subset guarantees; no provider is refused admission.

**Change log v1.6.25 (2026-10-22, Related: #2107):** Mirrors SPEC-018 v0.3.1
§3.11: `required`/named admit an ordinary OpenAI parameters object (root
`type:"object"`, at most 16 KiB, container depth at most 32, finite safe
numbers). A strict-subset schema keeps full output validation; any other is
checked for an arguments object holding every root `required` property.

**Change log v1.6.24 (2026-10-22, Related: #2107):** The coordinator mirrors
the SPEC-018 v0.3.0 tool-grammar families: a `tools` request to a catalog
model without a tool grammar fails 400 `tools_unsupported_for_model` before
dispatch on native-only routes, and the multi-turn tool-history gate admits
every family with a grammar. Guaranteed tool selection follows the provider's
declared `ToolSelectionCapabilities` (no pinned model ID). `/v1/models`
entries carry `capabilities` and `supported_parameters` (SPEC-006 v0.9.63).
A post-commit provider failure SSE frame carries `error.reason`, the bounded
snake_case end status or `provider_disconnected`. `reasoning_content` deltas
count as provider work for the stream commit threshold. A tool request or
tool history reaches only native providers that parse the model's family
grammar (provider CLI 1.8.262 or later for GLM, Gemma 4, Llama 3.1/3.2 and
Nemotron; earlier CLIs for the Qwen, Llama 3.3 and gpt-oss families it already
parsed), on selection, sticky pins and queued reconnects alike; with none it
fails 503 `tool_grammar_provider_unavailable` (retryable). The same predicate
drives `/v1/models` capabilities.

**Change log v1.6.23 (2026-10-19, Related: #2054):** SPEC-002-R008 bounds the
coordinator stake identity read on the dispatch path. A positive stake identity
is immutable (SPEC-050-R002), so it is cached for the process lifetime; only
accounts with no stake are re-read, each read under a 250 ms deadline. The read
is installed only when the stake ledger initialised. A failed or timed-out read
falls back to the other ownership sources and is counted; it never refuses
buyers. Every ownership refusal is counted and logged. The gateway identity
lookup runs on its read-only connection pool. Path A requires the
`X-MacProvider-Origin: coordinator` marker on every HTTP-direct dispatch,
including warm-up and canary probes, and treats a provider `local_preempted`
answer as a retryable, non-faulting provider failure.

**Change log v1.6.21 (2026-10-15, issue #1355):** SPEC-002-R005 now learns
from non-streamed traffic. Every attempt's times run from provider dispatch
start, so a provider that holds its response headers cannot shorten TTFT or
the service time. A new signal, service throughput (the generated output over
dispatch start to done of a non-streamed attempt), is what the `throughput`
phase (non-streamed requests) ranks on. Rates that run to done (prefill and
service throughput) come only from non-streamed attempts, whose done is the
receipt of the whole response, so the response mode never decides which
provider looks faster. An attempt
without a coordinator first-token time (non-streamed, buffered, or a whole
JSON response converted to SSE) is end-to-end and never yields a TTFT or
decode sample. An attempt recorded before its body is written enters the
store only once the whole body reached the buyer. The
output count for every rate is the coordinator's estimate of the generated
content and tool calls it delivered (bytes / 4), replacing the
delivered-SSE-bytes estimate; the prefill gate moves from 4 to 32 times that
output so it keeps excluding decode-dominated attempts. An attempt without a
normally completed settlement output that delivered content or a tool call
yields no observation. Freshness is per signal, and each SPEC-002-R006 phase
ranks only on its own fresh signal: `throughput` on service throughput,
`interactive` on TTFT, `long_input` on prefill or TTFT. A record without TTFT
is never fresh for `interactive`, and its latency class is `unknown` unless
fresh prefill gives one for `long_input`.
SPEC-002-R007 adds `prefill_samples`, `decode_samples` and `service_samples`
to the route_trace line. No eligibility, admission, pricing, settlement or
buyer-visible grammar changes.

**Change log v1.6.20 (2026-10-15, Related: #2016):**
The user-content contract admits the bounded SPEC-006-R022 native inline-image
exception. Image dispatch requires exact current SPEC-001-R008 capability and
an operator-reviewed qualification bound to the provider, released binary,
artifact/runtime and serving configuration. Missing qualification retains
explicit rejection; no global text-only validation relaxation is authorized.

**Change log v1.6.19 (2026-10-15, issue #1793):** R-7.10.2 now bounds the
settlement receipt audit database (`coordinator-audit.db`) to its active
period. Rows of whole UTC days older than `storage.audit_log_hot_days`
(default 7) move to closed period archives: gzip JSON lines with a SHA-256,
byte size and row counts in a sidecar manifest, re-read and verified before
any row is deleted, and each row deleted only while it still equals its
archived copy. The archives, not the hot file, hold the audit history for
`storage.audit_log_retention_days` (90-day floor unchanged); an archive whose
newest day is past that window is removed. AC-K.14 is restated accordingly.
The money-database `audit_log` keeps the existing pruner. No event type or
payload rule in this spec changes.

**Change log v1.6.18 (2026-10-15, public-repo cleanup):** Editorial, no normative change: generic wording for the third-party marketplace seller integration; removes a historical host address.

**Change log v1.6.17 (2026-10-14, issue #1570):** FR-P7, FR-R5 and the token
estimation heuristic (§5) use the SPEC-006 v0.9.54 §7.2.1 context-fit (central)
estimate instead of `bytes/4`. `bytes/4` over-counted Cyrillic, CJK and indented
code and excluded providers that could serve the prompt. The provider's
tokenized check stays authoritative. Billing fallback estimates are unchanged.
`/poolz` rows gain `serving_eligible`: `routing_eligible` apart from the
free-slot term, so the gateway can advertise the context of a provider that is
serving but full (SPEC-006 §5.3.2). Buyer routing still uses
`routing_eligible`.

**Change log v1.6.16 (2026-10-13, issue #1355):** Adds SPEC-002-R005
(measured-performance store built only from coordinator-observed timings of
served requests), SPEC-002-R006 (phase-aware ranking of the eligible
plaintext candidates by request shape, with load and fairness terms, a bounded
exploration share for unmeasured providers, and fallback to the SPEC-004
objective order when evidence is missing or stale) and SPEC-002-R007 (route
trace: an operator log line and counter with the selection reason, and a
buyer-visible `X-MacProvider-Route-Trace` header carrying only non-identifying
classes). Filters, pinned routes, relay-blind and privacy-class selection,
admission, pricing and settlement are unchanged. The SPEC-001-R006 engine
profile is a recorded self-report, never a measurement.

**Change log v1.6.15 (2026-10-13, issue #1793):** R-7.10.1 and AC-K.17 keep
one `audit_log` index, `idx_audit_log_ts_utc`, which the retention prune
reads. No query reads `idx_audit_log_provider_id` or
`idx_audit_log_event_type`, so startup drops them once (SPEC-022 R-15.10).
The table, its columns, and `ts_utc` stay unchanged.

**Change log v1.6.14 (2026-10-11, issue #1911):** the bounded slot queue
(SPEC-006 §7.8) is FIFO per provider within each of two lanes. Plaintext
requests keep their lane, cap, deadline and capacity shed. Relay-blind and
privacy-class chats pinned to one session wait in a separate lane capped at
half the plaintext cap (SPEC-049-R029). Queue grants alternate between the
lanes while both wait. Reservation selection for those classes prefers
providers with an unclaimed free seat, counting the buyer's own undispatched reservations,
and starts each tier at a random provider. Plaintext candidate selection and
sort order are unchanged. No wire-protocol change.

**Change log v1.6.13 (2026-10-10, issue #1880, admission #1914):** SPEC-002-R004
adds `compatibility_set_revoked` to the configured `hello_ack` and accepted
`auth_response` for an exactly revoked set, and states that the recommendation
may be older than a revoked release. Together they are the operator's rollback
lever (SPEC-020-R007). Omitted for every other session, so older providers see
no wire change.

**Change log v1.6.12 (2026-10-10, issue #1914):** Adds SPEC-002-R004:
provider release admission by target repository with exact revocations
(revoked releases connect update-only), the recommendation driving updates,
deprecated allowlist/bridge fields, SIGHUP policy reload, and actionable
provider rejection. Release identity remains provider-reported metadata;
signed installer/update verification remains authenticity authority.

**Change log v1.6.11 (2026-10-09, issue #1906):** A known model with
serving-capable supply whose providers are all full now sheds as `429
no_provider_available` with `Retry-After: 1` (SPEC-006 v0.9.49 §7.8), not
`503`, when the request carries `X-MacProvider-Capacity-Shed-429: 1` (the
gateway always sends it). Without the header the coordinator keeps the
pre-1.6.11 `503 no_provider_available` for the same outcome, so a
coordinator deployed before the gateway cannot hand an older gateway a
`429` it would settle as a provider error. `503 no_provider_available` stays for a known model with no
serving-capable provider. FR-P14.1 `error_queue_full` keeps the re-route,
returns the refused seat to the coordinator count, holds that provider only
until its next forwarded completion, and sheds the final buyer response as
the capacity `429`. Its attempt row stays an unbilled `503`. FR-B4, the
validation table and the error table follow.

**Change log v1.6.10 (2026-10-08, issue #1690):** Aligns with SPEC-001
v1.9.32: GGUF without a signed sibling tokenizer binding may use bounded
upstream completion usage for advisory startup TPS. An expected tokenizer
binding still requires independent pinned recount; unavailability cannot
trigger fallback. This restores pool-only GGUF capacity reporting, without
changing the routing floor, pool authorization, billing or receipt authority.
**Depends on:** SPEC-001 v1.4 (Phase 3 binary wire protocol, locked; v1.4 adds installer custom-model selection + `models browse` + fit guard on top of the v1.3 absorbed in §7.8/§7.9); SPEC-003 FR-C9.4 composed contract — base AuthState enum (`bearer_validated`, `self_minted`, `bearerless_duplicate`) introduced in v0.8.3; `mint_failed` reserved value added in v0.8.4.

**Change log v1.6.5 (2026-10-02, issue #1793):** The primary money database
and dedicated route-snapshot journal each have one coordinator-owned bounded
checkpoint worker. They use separate checkpoint handles; their writer handles
disable automatic checkpointing. Checkpointing is PASSIVE while buyer traffic
is active and TRUNCATE is idle-only. Other isolated coordinator SQLite stores
retain their existing ownership policy and are outside this requirement.

**Change log v1.6.6 (2026-10-02, issue #1793):** Route-snapshot
materialization and receipt-audit delivery run continuously in bounded work
units rather than depending on an idle traffic window. Every periodic pass has
an outer batch ceiling; exact backlog statistics expose freshness, and their
age/stale state remains visible after a timed-out sample. Indexed pending and
retention scans are required so maintenance work does not degrade into a table
scan as evidence volume grows.

**Change log v1.6.7 (2026-10-03, issue #1793):** A provider credit and its
compact immutable settlement-attempt-output journal row commit in the same
money-database transaction. The attempt-output projection is materialized
asynchronously with bounded indexed work and on demand before receipt
adjudication. Projection pressure no longer converts a durably journaled event
into missing settlement evidence.

**Change log v1.6.9 (2026-10-07, issue #1690):** Aligns coordinator routing
semantics with SPEC-001 v1.9.31: for loopback providers, the signed CLI's
`throughput_tps_estimate` count is the minimum of upstream completion usage and
trusted pinned-tokenizer recount, with either missing, tool-bearing, identity
changed, or over-budget count failing closed to 0. Routing behavior is
unchanged; this only tightens which provider-reported loopback estimates are
eligible to be non-zero.

**Change log v1.6.8 (2026-10-06, issue #1690):** Defines
`throughput_tps_estimate`, which the `routing.min_provider_throughput_tps`
floor, FR-R2 `fast` ordering and the default-mode tie-break all compare, as one
cross-runtime quantity: completion tokens of a short fixed startup generation
over the total elapsed request time (prefill, first token and decode), measured
by the signed CLI the same way for native and loopback runtimes (SPEC-001 FR-17,
FR-20; loopback count authority tightened by v1.6.9), and 0 when unmeasured.
Routing behavior is unchanged.

**Change log v1.6.4 (2026-09-30, authenticated dispatch output limit):**
The coordinator accepts `X-MacProvider-Internal-Max-Output-Tokens` only under
the existing authenticated gateway context, validates it as a non-negative
integer, and preserves it across every provider transport. WS cleartext and
Tier-2 dispatch use SPEC-001 `max_output_tokens`; HTTP forwarding uses
`X-MacProvider-Max-Output-Tokens`. The buyer request body is never rewritten.

**Change log v1.6.3 (2026-09-25, issue #1737):** FR-O1 lists the `/healthz`
`recommended_binary_version` and `required_binary_version` fields. The first is
now the release a GitHub-blocked Mac installs or updates to, so its contract
(unauthenticated, ungated, equal to `latest_binary_version`) is owned by
SPEC-003-R004. No wire or behavior change.

**Change log v1.6.2 (2026-09-22, issue #1679):** A `busy` label with
`slots_free > 0` is stale occupancy and remains routable after all other
eligibility gates. Coordinator-restored seats are held against late WS
`busy`/zero reports until the Mac reports `ready` with free seats; a timer
cannot establish freshness. Explicit thermal throttling and WS queue-full
close capacity immediately and remain closed across restores until a clean
ready/free report. Degraded, draining, and unavailable remain ineligible.

**Change log v1.6.1 (2026-09-10, SPEC-041 composition):** The coordinator is authoritative for durable relay-blind key/revocation and `reserved -> consumed_predispatch -> dispatched -> terminal` state. It accepts reservation/consume only from authenticated gateway context, atomically burns single-use material before quota/dispatch, arms one exact live-session WS dispatch, rejects HTTP/failover/plaintext conversion, persists bounded relay facts in `request_log`, and never retries unknown postdispatch work. This is a default-off interface reservation; SPEC-041 remains draft and pending.

**Change log v1.6.0 (2026-09-03, warm-up capability gate becomes fail-open observe-only):**
- Reverses the **FR-P8a** admission posture after the #1346 candidate E2E
  surfaced a fresh-provider onboarding deadlock (issue #1354). The warm-up
  capability gate was a *blocking* admission gate: a newly connected provider
  was registered `degraded` and withheld from buyer routing until a
  token-producing probe passed. Combined with the released provider CLI, which
  waits on coordinator buyer-serving readiness (`/v1/pool/check`) **before** it
  installs its inference relay and starts reading the WebSocket, the probe frame
  was never read — the provider could never leave `degraded`, readiness never
  confirmed, and the CLI reconnect-looped forever. The deadlock only reproduced
  with `pool.warmup_gate_enabled: true` (production runs it `false`), but the
  binary default ships it on, so any coordinator stood up from `config.Default()`
  bricked fresh providers.
- **New posture (fail-open, observe-only):** when `pool.warmup_gate_enabled` is
  true the coordinator now admits a valid-`hello` provider as `ready` and
  immediately buyer-routable, then runs the warm-up probe as a **non-blocking
  background observation**. The probe records a fitness verdict (pass / fail /
  timeout) for connection-event history and telemetry, but a warm-up outcome
  **MUST NOT** by itself withhold, degrade, or mark `unavailable` a provider,
  and heartbeat/`state_update` `ready` reports are **no longer** clamped to
  `degraded` while a probe is in flight. Onboarding is therefore never blocked
  by the fitness probe. A provider that genuinely cannot serve is still removed
  by the in-flight circuit breaker (FR-P11a) on real buyer traffic, which is the
  authoritative fitness signal; the admission probe is now advisory only.
- **Scope guard:** this reversal applies ONLY to the warm-up *fitness* verdict.
  Trust and identity admission gates are unchanged and continue to gate routing
  per their own requirements — catalog/autotune hello admission, model-hash
  verification and `require_hash_verified`, attestation, encrypted-leg, and the
  model-version floor still exclude a provider from routing independently of the
  warm-up probe. The wake-from-sleep `warm_up` fallback (FR-P8, `warmup_fallback_s`)
  is likewise unchanged.
- **Default is now safe.** Because the gate can no longer block onboarding,
  `config.Default().Pool.WarmupGateEnabled` remains `true` without the footgun;
  a coordinator stood up from defaults no longer bricks fresh providers. No
  SPEC-001 / phase3-binary wire change (WS-tunneled probing still reuses
  `inference_request` / `inference_response_chunk` / `inference_response_end`).

**Change log v1.5.8 (2026-08-13, rewards-trusted routing quota custody proof):**
- Tightens rewards-trusted routing custody continuity: matching bearer auth and
  durable rewards trust are not sufficient by themselves. The live session MUST
  also prove custody of a pre-existing durable admission identity key before the
  coordinator assigns routing tier `trusted`. Absence of revoked token history,
  first-time durable identity enrollment, generic migration exemption, or a
  newly self-minted bearer remains `provisional` until a later session proves
  the already-enrolled durable key.

**Change log v1.5.7 (2026-08-13, rewards-trusted routing quota):**
- Adds the routing/admission tier `trusted`, sourced from durable rewards
  trust state (`provider_emission_state.trust_tier='trusted'`) only for
  bearer-authenticated provider IDs that also pass credential-custody
  continuity checks. `trusted` providers bypass the low provisional Sybil quota
  by default (`admission.trusted_quota_per_hour: 0` means unlimited) while
  remaining distinct from operator-pinned providers. Rewards demotion back to
  `provisional` MUST revoke the trusted routing quota for live sessions, either
  from rewards-runner callbacks or the sweep-wide bounded active-session trust
  reconciliation sweep. Tokenless or mismatched-auth sessions remain
  `provisional` even if they claim a trusted provider ID. A stored
  durable-identity row, first-time enrollment, generic migration exemption, or
  newly self-minted bearer is not sufficient by itself to inherit old rewards
  trust. Trusted providers that trip canary
  degradation MUST keep that recovery hold across reconnects, including
  fail-closed provisional reconnects and later trusted promotion, until a
  canary recovery pass clears it.
- When `malibu_emission.writer_dsn` is configured, the coordinator MAY use
  that rewards DB as a read-only trusted-routing lookup source even if
  `malibu_emission.enabled` is false. Lookup errors fail closed to
  `provisional`.

**Change log v1.5.6 (2026-07-29, B1 — per-request provider TTFT/decode persistence):**
- `request_log` gains nullable `ttft_ms` and `decode_ms` columns. New
  coordinator writes populate them from the existing provider phase-timing
  anchors: `ttft_ms` is provider dispatch completion to provider first byte,
  and `decode_ms` is provider first byte to provider completion. Rows where
  either endpoint was not observed keep NULL, including legacy rows and
  pre-dispatch failures. The columns are observability-only and require no
  indexes.

**Change log v1.5.5 (2026-07-28, issue #784 — C2 streaming-ceiling retarget):**
- Retargets the deploy-time C2 timer relation after gateway #760 decomposed
  streaming deadlines. `routing.request_timeout_s` and `provider_http.timeout_s`
  now MUST cover the gateway's `timeouts.stream_ceiling_max_seconds`; otherwise
  the coordinator/provider HTTP wall truncates healthy long streams before the
  gateway streaming ceiling can fire. C2 also requires the effective gateway
  `timeouts.non_stream_request_seconds` wall to be strictly greater than
  coordinator `routing.request_timeout_s`, so coordinator relay-timeout
  attribution wins before gateway buyer cancellation on slow non-streaming
  work. C2b now checks gateway header transport timeout against
  max(`timeouts.coordinator_admission_seconds`, effective
  `timeouts.non_stream_request_seconds`). No wire-protocol change.

**Change log v1.5.4 (2026-07-15, runbook item 22 — cross-spec 404/known-model reconciliation):**
- R-3.X.6 strengthened from `MAY` to `MUST`: the coordinator MUST union declared `Provider.SupportedModels` into `seenModels`, reconciling with SPEC-010 v1.5 R-3.3.4 (authoritative — the more specific rule, matching shipped behavior; #555). No dispatch-outcome change; the only buyer-visible effect is SPEC-010 R-3.3.4's error-code substitution for a declared-but-cold model on default routing (404 `model_not_found` → 503 `no_provider_available`). §7.2 "404 vs 503 split" + the HTTP-status 404 row now name declared `supported_models` alongside served/seen as "known". Paired with SPEC-006 §17.2. Docs-only; no coordinator behavior change.

**Change log v1.5.3 (2026-07-06, issue #374 — bounded coordinator slot queue):**
- **Bounded zero-slot queue.** Non-pinned requests MAY enter a
  coordinator-side pre-dispatch queue when at least one otherwise
  eligible `ready` provider for the requested model reports
  `slots_free == 0`. Queue admission is still quota-filtered before
  waiting. The queue is FIFO per `provider_id`, caps pending waiters at
  4 per provider, and uses a total deadline no longer than 750 ms.
  Pinned provider/session requests do not enter this queue and retain
  immediate 503 behavior when the pinned target has no free slot.
- **Queue wait observability.** `request_log` gains
  `queue_wait_ms REAL NOT NULL DEFAULT 0`, populated per active
  provider attempt. The value measures coordinator slot-queue dwell
  before preflight/provider dispatch; it does not include provider
  execution time or preflight latency.
- **Provider-queue boundary.** The coordinator remains responsible only
  for bounded pre-dispatch slot smoothing. Provider-side tokenization,
  execution queueing, and model-specific inference work remain provider
  responsibilities.

**Change log v1.5.2 (2026-06-29, issue #168 — monotonic `attempt_n` column on `request_log`):**
- **New column.** `request_log` gains `attempt_n INTEGER NULL` (zero-based
  monotonic attempt ordinal). NULL on legacy rows written before
  v1.5.2; non-NULL on all v1.5.2+ writes. Existing reconciliation
  contracts (SPEC-005 v0.3+, SPEC-007 v0.3+) continue to work in the
  rollout window because the read-side prefers the persisted
  `attempt_n` when non-NULL and falls back to the v0.3.1 id-ASC
  derivation when NULL.
- **Write-time population semantics.** At `request_log` INSERT,
  `attempt_n` MUST be assigned monotonically as `COUNT(*) FROM
  request_log WHERE account_id IS ? AND request_id = ?` over the
  rows already in the same `(account_id, request_id)` group under
  SQLite `IS` semantics, computed in the same writer transaction.
  Because the request-log store caps the pool at one writer
  connection (`SetMaxOpenConns(1)` per the v1.4.2 R-2 + #21 / ARCH-3
  discipline), this read-then-insert is race-free. The first row in
  any group receives `attempt_n=0`; the n-th row receives
  `attempt_n=n-1`. This is the same arithmetic the prior v0.3.1
  read-time derivation produced; v1.5.2 just persists it at write
  time so the value is stable across audit, reconciliation, and
  replay.
- **Read-side discipline.** SPEC-005 v0.3.3+ MUST consume
  `request_log.attempt_n` directly when non-NULL. When NULL (legacy
  pre-v1.5.2 row OR rollback window), the read-side falls back to
  the v0.3.1 id-ASC derivation within the same
  `(account_id, request_id)` group. The fallback is exactly the
  arithmetic the writer would have produced, so a backfilled row and
  a derivation-time row are byte-identical.
- **Backfill subcommand.** A new operator subcommand
  `coordinator backfill-attempt-n` walks legacy rows in id-ASC order
  within each `(account_id, request_id)` group and assigns
  `attempt_n` monotonically (the same arithmetic the v0.3.1 fallback
  produces, executed once as a one-shot DDL-class operation rather
  than per-read). Idempotent: rows that already have non-NULL
  `attempt_n` are skipped. Read-only `--check --format=text|json`
  reports a count of NULL vs populated rows so operators can verify
  completion before they consider the migration done.
- **Migration state machine.** Three observable states, parallel to
  the v1.5.1 per-key state machine but PER-COLUMN (no index, since
  `attempt_n` is a per-row ordinal, not a join key):
  - `legacy` — column absent. Read-side MUST fall back to id-ASC
    derivation; SPEC-005 v0.3.3 fallback rules apply (row 3+ credited
    normally via the byte-identical id-ASC arithmetic; only
    `attempt_n=1` with `retried=0` quarantined as the legitimate-
    retry-without-marker class).
  - `populating` — column present, some rows have NULL `attempt_n`
    (either pre-v1.5.2 rows awaiting backfill OR a rollback window
    where the v1.5.2 binary briefly ran then reverted). Read-side
    prefers persisted `attempt_n` on non-NULL rows, falls back to
    id-ASC derivation on NULL rows. Both paths produce byte-
    identical ordinals because the writer derivation matches the
    fallback derivation.
  - `populated` — column present, zero NULL rows. Steady-state.
  Tooling MAY check state via `backfill-attempt-n --check --format
  json` which returns `{"migration_state": "legacy|populating|
  populated", "null_count": N, "total_count": M}`.
- **No race with the v1.5.0 AttemptN derivation.** The v1.5.0
  AttemptN scoping in `hotpath.go` / `recovery.go` /
  `endpoints.go` (defense-in-depth COUNT-based derivation
  scoped by `(account_id, request_id) IS`) remains correct on
  legacy rows. v1.5.2 writes populate `attempt_n` BEFORE the
  derivation point so the derivation simply prefers the
  persisted column when non-NULL — same arithmetic either
  way.
- **Quarantine rule change (cross-spec, see SPEC-005 v0.3.3).**
  With persisted monotonic `attempt_n`, the v0.3.1 "row 3+ MUST
  be quarantined until SPEC-002 gains monotonic attempt_n" rule
  is satisfied in BOTH paths — the persisted monotonic `attempt_n`
  path AND the byte-identical id-ASC fallback path. Row 3+ in either
  path receives a stable `attempt_n=2, 3, ...` ordinal and is credited
  normally (subject to the existing `retried` flag and identity-
  snapshot rules). Quarantining is reserved for one genuine ambiguity
  class: `attempt_n=1` with `retried=0` (legitimate retry without an
  explicit `retried` marker — see SPEC-005 §OQ-5, issue #169).
- **Deploy ordering.** Coordinator v1.5.2 MUST be deployed before
  any out-of-process tooling that reads `attempt_n` directly. The
  ALTER TABLE runs at daemon startup; the operator runs
  `coordinator backfill-attempt-n` once per deployment. During the
  `populating` window (column present, some NULL rows), the read-side
  discipline above keeps every consumer correct.
- **Backfill live-safety.** `coordinator backfill-attempt-n` SHOULD
  run during a maintenance window (the same window as
  `migrate-indexes` is the natural choice). It MAY run live against
  a running daemon — the request-log writer-connection cap from
  issue #21 / ARCH-3 serializes the backfill UPDATE against new
  hot-path INSERTs, preserving correctness — but operators MUST
  accept that the backfill UPDATE will hold the writer lock for the
  duration of its scan, potentially exceeding the 6s INSERT timeout
  on the hot path and triggering buyer-visible 503s. The
  recommended sequence is: take the deploy briefly offline, run
  `backfill-attempt-n`, then restore traffic.
  **Preflight wall-clock measurement.** `coordinator
  backfill-attempt-n --dry-run` executes the same UPDATE inside a
  transaction and ROLLBACKs without persisting; it reports the
  rows-that-would-be-updated count plus the wall-clock elapsed
  time on the operator's actual production corpus. Operators MUST
  use this dry-run to measure against the 6s hot-path INSERT budget
  BEFORE deciding whether to run a live backfill — the dry-run
  itself holds the writer lock for the same duration as a live run
  would, but is observability-only (no row mutation). The CLI emits
  a WARNING if dry-run elapsed exceeds 4 seconds (75% of the 6s
  budget). A dry-run that warns means the operator SHOULD use a
  maintenance window; a clean dry-run authorizes a live backfill.

**Change log v1.5.1 (2026-06-29, issue #197 — R-2 normative clarifications + sanitizer hardening):**
- **`external_request_id` UUID-tolerance clause.** Formalizes the
  pre-existing implementation contract for the inbound `X-Request-ID`
  header: `request_log.external_request_id` is **opaque sanitized
  text**, not a UUIDv4-shape-required field. Gateway-routed traffic
  carries a UUIDv4 per SPEC-006 R-G3 (the gateway middleware mints a
  UUIDv4 if the inbound `X-Request-ID` is absent or non-UUIDv4-like).
  Direct coordinator buyer-port traffic (no gateway in front) MAY
  carry an arbitrary printable, sanitized string up to 128 bytes.
  Coordinator implementations MUST NOT reject non-UUID-shaped
  inbound IDs but MUST apply the sanitization documented in this
  section: trim whitespace; cap at 128 bytes; reject invalid UTF-8;
  reject control bytes **at byte granularity** (`< 0x20`, `0x7f`,
  and the C1 range `0x80-0x9f`). Rune-based iteration is NOT
  sufficient — raw bytes in `0x80-0x9f` decode to `utf8.RuneError`
  (U+FFFD) and would otherwise pass a rune-only check, bypassing
  the load-bearing C1/CSI rejection that the
  `c1-control-chars-terminal-sanitizer-bypass` hardening was added
  for. On failure the value is treated as if the header was absent
  and the malformed payload MUST NOT be echoed to structured logs
  (re-introduces the log-injection class the sanitizer exists to
  defeat). Cross-service reconciliation MUST NOT assume UUIDv4
  shape when joining gateway `usage_events` to coordinator
  `request_log` by `external_request_id`; parity is byte-exact on
  the sanitized string. The same sanitization applies to
  `X-MacProvider-Account` → `request_log.account_id` (SPEC-002
  v1.5.0); both headers share `sanitizeOpaqueHeader`.
- **Registry invariant.** The composite-key registry
  (`migrationKeyDefs` in code, table in this SPEC) MUST be non-empty.
  Entries are append-only: future SPEC versions add reconciliation keys
  by appending entries and MUST NOT rename existing `key` strings. The
  JSON `keys` array order is **normative** — consumers MAY rely on the
  i-th entry being stable across coordinator versions; new entries
  append at the end. If a `key` ever must be replaced
  (irreconcilable shape change — including cosmetic rename or
  same-columns-different-name), the path is **deprecate-and-add**:
  the OLD `key` entry continues to enumerate with its real
  `legacy | unindexed | indexed` state — the state-enum vocabulary
  is NOT extended, no new `deprecated` state value is introduced —
  while the SPEC change-log explicitly marks the old `key` as
  deprecated and names the new `key` as its replacement. If the
  rename is cosmetic (same columns + same index), both entries
  report the same state derived from the same underlying schema;
  if the shape changed, the old `key` reports `unindexed` (its
  index dropped) or `legacy` (its column dropped) while the new
  `key` reports the new shape's state. The deprecated `key` is
  dropped in a later SPEC version after at least one minor-version
  deprecation window. Tooling MUST match by `key` and MUST
  tolerate additional entries beyond what it knows about
  (forward-compat).
- **Per-key migration-state machine.** Each composite reconciliation
  key on `request_log` has its OWN three-state migration:
  - state `legacy` — required column(s) absent in
    `PRAGMA table_info(request_log)`. Exact composite-key
    reconciliation is unavailable; downstream tooling MAY fall
    back to the prior-version key (e.g.
    `account_external_request_id` legacy → `external_request_id`
    alone, documented ambiguity).
  - state `unindexed` — column(s) present but the partial-NULL
    composite index is absent in `sqlite_master`. Exact
    reconciliation is **available** but unindexed, with the
    operator-visible performance penalty of a full `request_log`
    scan per join. This is NOT legacy.
  - state `indexed` — column(s) AND partial-NULL composite index
    present. Steady-state.
  The aggregate `migration_state` across all keys is `legacy` if
  ANY key is legacy; `indexed` only if EVERY key is indexed;
  `unindexed` otherwise. Reconciliation tooling MUST decide join
  strategy per-key, not whole-schema, because v1.4.2 R-2 and
  v1.5.0 added separate composite keys at different times
  (`idx_request_log_external_request_id` and
  `idx_request_log_account_external_request_id` respectively) and
  may be at different states on the same deployment.
- **Canonical state vocabulary.** The strings `"legacy"`,
  `"unindexed"`, `"indexed"` are normative. Reconciliation
  harnesses, dashboards, and operator tooling MUST emit these
  literal strings (no synonyms, no casing variation) so that
  cross-team tooling is interoperable.
- **Machine-readable surface.** The coordinator MUST expose this
  state via `coordinator migrate-indexes --check --format json`
  (a read-only sibling of the existing build path). JSON shape:
  ```json
  {
    "migration_state": "legacy|unindexed|indexed",
    "keys": [
      {
        "key": "<key-name>",
        "column_names": ["<col>", ...],
        "columns_present": true|false,
        "index_name": "<idx>",
        "index_present": true|false,
        "state": "legacy|unindexed|indexed"
      }
    ]
  }
  ```
  Implementation: `requestlog.Store.MigrationState(ctx)`. The
  `--check` form does NOT mutate the schema; it is the canonical
  state probe for external tooling.
- **State `(unindexed)` operational binding.** Scope is by
  **data-surface contract, not process placement**. In scope:
  any reconciliation surface that performs **closing-the-books
  joins** between coordinator `request_log` and gateway
  `usage_events` / `audit_events` by composite reconciliation
  key — out-of-process harnesses AND any future coordinator-
  hosted endpoint that exposes the same join. Out of scope:
  coordinator's own in-process AttemptN paths (`hotpath.go`,
  `recovery.go`, `endpoints.go` `/admin/ledger/reconcile`)
  which derive ordinals via single-table SQLite `IS`
  clustering on `(account_id, request_id)` and are correct
  (just unindexed-slow) under state `unindexed`. In-scope
  tooling MUST fail closed when it observes state `unindexed`
  for a composite key it depends on. Operator response: run
  `coordinator migrate-indexes` once, then resume. Tooling MAY
  support an explicit override (`--allow-unindexed-scan`,
  bounded by row-count or wall-clock budget) for fixture, dev,
  or one-shot recovery use; the override MUST NOT be the
  default. Falling back silently to fuzzy match under state
  `unindexed` is a SPEC violation — it conflates with state
  `legacy` and hides an operator-action gap.
- **Expected operator workflow.** Normal sequence is (A) daemon
  startup applies ALTER TABLE migrations (legacy → unindexed),
  then (B) operator runs `coordinator migrate-indexes`
  (unindexed → indexed). The `migrate-indexes` subcommand also
  calls `requestlog.OpenStore` and so applies any pending ALTER
  TABLE migrations itself before building indexes; running it
  against a legacy DB takes the schema directly to indexed in
  one invocation.
- **Sanitizer hardening (code change).** v1.5.1 ships byte-level
  C1 rejection + invalid-UTF-8 rejection in
  `sanitizeExternalRequestID` and `sanitizeAccountID` via a
  shared `sanitizeOpaqueHeader` helper. Pre-v1.5.1 the rune-based
  loop accepted raw C1 bytes via `utf8.RuneError` decoding;
  v1.5.1 closes that bypass and pins it with regression tests
  for `0x80`, `0x9b`, `0x9f`, and invalid UTF-8 leads.
- **Cross-SPEC alignment.** SPEC-005 reconciliation tooling that
  enforces schema-check (failing closed on missing indexes) MUST
  read the per-key state vocabulary defined here. SPEC-007 v0.3
  explorer surface gates by resolved row fields (not schema
  state) and is independent of this state machine. SPEC-006
  R-G3 (gateway UUIDv4 minting) is unchanged — gateway-routed
  traffic remains UUIDv4-shaped; the v1.5.1 opaque-text tolerance
  is scoped to the direct coordinator buyer-port input.

**Change log v1.5.0 (2026-06-29, issue #211 — coordinator-side counterpart to #196 composite-PK):**
- `request_log` gains an `account_id TEXT NULL` column. The
  reconciliation key joining gateway `usage_events` to coordinator
  `request_log` is now the composite `(account_id, external_request_id)`,
  not `external_request_id` alone. After #196 a buyer-supplied
  `X-Request-ID` MAY legitimately appear in `usage_events` rows
  belonging to distinct accounts; under the v1.4.2-shipped key
  (`external_request_id` only) the coordinator could not attribute a
  `request_log` row to the correct gateway account.
- **Gateway forward contract.** Gateway MUST send
  `X-MacProvider-Account: <subject.AccountID>` on every forwarded
  buyer request (including the non-sticky routing path; the prior
  conditional emit on the sticky path only is insufficient for
  reconciliation). The coordinator MUST persist this header value
  into `request_log.account_id` for every row written for that
  request. Absent header MUST be tolerated (legacy gateway, demo
  traffic, direct legacy buyer calls); the column carries NULL in
  that case and reconciliation degrades to the prior
  `external_request_id`-only key with the documented ambiguity.
  Because `selectProviderExcluding` already treats
  `X-MacProvider-Account` as an internal-routing header (see
  `hasInternalRoutingHeader` / `internalBearerAuthorized`),
  v1.5.0 also requires the gateway to send the upstream
  `Authorization: Bearer <UpstreamCoordinatorBearer>` together
  with the account header on every forward; pre-v1.5.0 the
  bearer was only set on the sticky path. The coordinator's
  acceptance logic is unchanged — only the gateway's emission
  envelope. See SPEC-006 v0.9.1 for the gateway-side rule.
- **Money-path scope (hot path + recovery + admin reconcile).**
  Coordinator queries that attribute multiple `request_log` rows
  to a single logical request — `internal/billing/hotpath.go`
  AttemptN derivation, `internal/billing/recovery.go` startup /
  nightly reconciliation, and `internal/billing/endpoints.go`
  `/admin/ledger/reconcile` `buyerEquivalentCredits` — MUST scope
  by `(account_id, request_id)` using SQLite `IS` semantics
  (`account_id IS ?` / `prior.account_id IS rl.account_id`).
  Note: `request_log.request_id` is coordinator-internal
  (server-minted UUID v4 per buyer call), so two accounts do not
  naturally collide on it; the buyer-supplied collision class
  motivating #211 lives on `external_request_id` and is fully
  addressed by the composite `(account_id, external_request_id)`
  reconciliation key. The internal-`request_id` account scoping
  here is therefore defense-in-depth so that any UUID v4
  collision, retry-loop bug, or future schema change that ever
  causes the same internal `request_id` to appear in rows from
  different accounts cannot inflate the count and silently
  trigger the `ambiguous_attempt_n` zero-credit path under the
  SPEC-005 v0.3.1 multi-attempt attribution contract. Legacy
  NULL-`account_id` rows cluster with NULL-`account_id` rows
  only (NULL = NULL true under `IS`), preserving the pre-v1.5.0
  intra-NULL grouping without bleeding non-NULL rows into the
  legacy bucket. All three sites MUST use identical NULL
  semantics so the same row gets the same `attempt_n`
  derivation regardless of which path scans it.
- **Index.** A new partial-NULL composite index
  `idx_request_log_account_external_request_id ON request_log(account_id, external_request_id) WHERE account_id IS NOT NULL AND external_request_id IS NOT NULL`
  supports reconciliation scans. Built by the operator-runbook
  subcommand `coordinator migrate-indexes` (same pattern as the
  v1.4.2 `idx_request_log_external_request_id` index), NOT from
  daemon startup.
- **Deploy ordering.** Coordinator MUST be deployed before gateway
  begins sending the unconditional header so that even pre-gateway
  rollout coordinator writes accept and persist the new column.
  Coordinator without the column behaves as if `account_id` were
  always NULL. Downstream auditors MAY use
  `PRAGMA table_info(request_log)` only to detect "column absent —
  pre-v1.5.0 schema; fall back wholesale to the v1.4.2 R-2
  reconciliation key". Once the column exists, all audit /
  reconciliation gating MUST be per-row `account_id IS NOT NULL`
  (see §11 "Deploy ordering" canonical sequence). Column presence
  alone is NOT sufficient because a v1.5.0 coordinator can be
  serving pre-v0.9.1 gateway traffic OR rolled back to a v1.4.x
  binary that doesn't populate the column — both cases produce
  rows with NULL `account_id` despite the column being present.
- **Cross-spec.** SPEC-006 §6 gains a forward-header requirement
  for `X-MacProvider-Account`. SPEC-007 §6.4 records the
  gateway-side composite-PK addendum once issue #212 / PR #221
  merges; the coordinator-side parallel is documented in this
  v1.5.0 entry. The two PRs are merge-order independent — the
  cross-pointers describe relative state, not a strict ordering.
- **Explorer deferral.** Coordinator-side explorer queries
  (`phase4-coordinator/internal/explorer/store.go`
  `SessionDetail` / `RecentSessions`) still join `request_log`
  by `request_id` alone and do not return `account_id` in
  session output. This is intentionally deferred from v1.5.0 —
  the reconciliation contract (the focus of issue #211) is
  the key change-log item; explorer surface enrichment lands
  in a separate SPEC-007 follow-up. Operators querying
  `request_log` for cross-account audit MUST use direct SQL
  with the composite key for the v1.5.0 window.
- **Triage:** the in-flight "SPEC-002 v1.4.2 R-2" references in
  `phase4-coordinator/internal/requestlog/store.go` and tests reflect
  external_request_id work that never received a formal change-log
  entry; that gap is the subject of issue #197 and is intentionally
  NOT closed here. v1.5.0 builds on top of the v1.4.2 R-2 work as
  shipped (column + index already present) and does not relitigate
  it.

**Change log v1.4.1 (2026-06-26, additive — issue #82 item 1):**
- FR-O2 `/poolz` provider row gains the optional `auth_state` string
  field (`omitempty`). Enum: `bearer_validated`, `self_minted`,
  `bearerless_duplicate` (SPEC-003 v0.8.3 FR-C9.4), plus the
  `mint_failed` value reserved by SPEC-003 v0.8.4. Absent / empty
  preserves pre-v0.8.3 behavior (routable). The field is
  documentational on the coordinator side (`pool.Provider.AuthState`
  has been emitted via the embedded `pool.Provider` struct since
  SPEC-003 v0.8.3) and is now normatively part of the SPEC-002
  `/poolz` contract surface. **Observability scope:** today only
  `bearer_validated`, `self_minted`, `bearerless_duplicate`, and the
  empty pre-v0.8.3 value actually appear on registered `/poolz` rows.
  `mint_failed` is a reserved enum value — the coordinator returns it
  internally from `resolveProvisionalToken` on transient DB-write
  failure but immediately closes the WebSocket with `CloseInvalidToken`
  before the session is registered (`phase4-coordinator/internal/ws/server.go`
  `handleHello` / `handleAuthRequest` close paths), so it does NOT
  currently surface as a `/poolz` row. Issue #82 item 2 may publish
  an observable non-routable `mint_failed` row in the future — when
  it does, the aggregation rule below MUST be re-evaluated.
- Adds normative aggregation rule for downstream `/poolz` consumers
  (SPEC-006 gateway `/v1/status`): provider rows with
  `auth_state == "bearerless_duplicate"` MUST be excluded from ALL
  buyer-facing capacity counters derived from the detailed pool
  array, including top-level `Pool.TotalProviders`, top-level
  `Pool.Ready`, per-model `ProviderCount`, per-model
  `ReadyProviderCount`, slot totals, model availability, and
  per-model `supported_models` unions. This mirrors
  `pool.Provider.RoutingEligible()` on the coordinator side — a
  bearerless duplicate is admitted to `/poolz` for operator
  visibility but is non-routable; counting it would over-promise
  capacity the coordinator will refuse to route. Other `auth_state`
  values (empty, `bearer_validated`, `self_minted`, and currently
  `mint_failed` — which never appears on registered rows today) are
  aggregated normally; the eventual `mint_failed`-becomes-observable
  decision is intentionally deferred to issue #82 item 2 and is NOT
  in scope for v1.4.1.
- **Buyer-vs-operator counter separation (Q1 resolution).** On
  buyer-facing surfaces derived from `/poolz` (the SPEC-006 gateway
  `/v1/status`), `total_providers` is a routable-eligible count, not
  a raw session count — it excludes `bearerless_duplicate` rows by
  the aggregation rule above. The operator-facing `/poolz` body
  itself still surfaces ALL admitted sessions in its `pool` array
  (including bearerless duplicates) and in its top-level `summary`;
  operator visibility is preserved precisely because operators must
  be able to see WHY a session is non-routable. Consumers that need
  raw operator-visible session counts MUST read the `/poolz`
  `summary` block (which is coordinator-emitted and includes
  bearerless rows in `total_providers`); consumers that surface
  buyer-facing counts MUST apply the aggregation rule.
- **Summary-fallback prohibition (covers the all-bearerless edge
  case).** Auth-state-aware consumers that derive buyer-facing
  counts from `/poolz` MUST NOT use the coordinator-supplied
  `summary` block as a fallback to repopulate counts that have been
  excluded by the aggregation rule when the detailed `pool` array
  was present. The coordinator's `summary.total_providers` is
  `len(providers)` on the coordinator side (includes bearerless);
  using it as a fallback after filtering would reintroduce excluded
  capacity. The gateway IMPL gates its summary fallback on
  `len(poolz.Pool) == 0` (no detailed rows at all), not on
  `out.Pool.TotalProviders == 0` after filtering.
- Wire-additive change. Pre-v1.4.1 consumers that ignore unknown
  fields continue to work unchanged; the only behaviour change is
  the gateway aggregation exclusion. No SPEC-001 wire change.
- **Cross-spec follow-up (deferred).** SPEC-006 (buyer-facing gateway)
  currently describes `/v1/status` without the `auth_state`
  exclusion. A SPEC-006 amendment carrying a pointer to this rule is
  the right place to surface the invariant for implementers reading
  the gateway spec alone; that amendment is out of scope for
  v1.4.1 and lands as part of issue #82 closure.

**Change log v1.4.0 (2026-06-26):**
- **v1.4.0 (2026-06-26, issue #92):** FR-P11a streaming-failover paragraph
  now defines "committed" with the post-#92 predicate inline. Adds the
  buyer-visible TTFT note and the gateway `coordinator_header_timeout_seconds`
  constraint (header timeout MUST be >= request budget, deploy-checked at
  `phase4-coordinator/dist/check-deploy-config.sh` C2b). No wire-protocol
  change; SPEC-001 unaffected.

**Change log v1.4:**
- **v1.4 (2026-06-22, SPEC-015 v0.1.3 absorption):** Adds two
  parser/consumer-optional fields to each `/poolz` provider row:
  `receipt_pubkey` and `receipt_pubkey_prev`. `receipt_pubkey` is a
  nullable standard padded base64 ed25519 public key string; null means
  the provider did not publish a SPEC-001 v1.6 receipt pubkey.
  `receipt_pubkey_prev` is null outside key-rotation grace windows or
  an object carrying `pubkey`, `rotated_at`, and `expires_at` during
  the SPEC-015 v0.1.3 reconnect-based rotation grace window. This is a
  `/poolz` JSON shape absorption only; durable receipt-key storage is
  deferred to future specs.

**Triage note 2026-06-26 (no version bump, no normative change):**
- §12 OQ-6 (`X-MacProvider-Tier` to buyers) marked RESOLVED inline. Pointer: `docs/OPEN_QUESTIONS.md` 2026-06-26 triage row for SPEC-002.

**Change log v1.3.5:**
- **v1.3.5 (2026-06-06, SPEC-010 v1.5 + SPEC-011 v0.5 + SPEC-001 v1.3 absorption):** Adds coordinator-side surface for three now-LOCKED companion specs. SPEC-010 v1.5 adds the `Provider` data-model extension (`SupportedModels[]`, `PublishesSupportedModels`); opt-in `/v1/status.supported_models` echo per R-3.3.3 / AC-21. SPEC-011 v0.5 adds heartbeat parsing for optional `model_hash` + `loading: bool` per R-3.3.0 / R-3.3.1; REPLACES the locked `ApplyHeartbeat` hash-clearing semantics with a two-path (legacy clear / SPEC-011 re-verify) contract at `phase4-coordinator/internal/pool/provider.go:411-432`; adds NEW §7.10 audit-log infrastructure + normative `operator_model_swap` event schema. ALSO adds a new normative §7.8 v2 `auth_request` provider handshake section — the v2 contract has been in code since SPEC-002 v1.2.x but was never normatively documented in SPEC-002; v1.3.5 closes that gap on the coordinator side (matching SPEC-001 v1.3 §6.7 binary-side closure). ALSO adds a new normative §7.9 auth-attempt lifecycle section (10-minute timeout per `s.now().Add(10 * time.Minute)` at server.go:355; per-attempt state release on success/reject/expiry/disconnect); takes over as the source of truth from SPEC-010 v1.5 R-3.1.10 clauses 1 and 5 per SPEC-010 §6.2 transition note. L-1 baseline preserved literally: a v1.3 binary in the unset/unset cell continues to be accepted and processed exactly as a pre-SPEC-010/SPEC-011 binary per SPEC-001 v1.3 §6.7.3 cell 1 and SPEC-010 §4.1 back-compat analysis. NO new buyer HTTP surface; NO routing-behavior change; NO Tier-2 (SPEC-008) expansion; NO change to existing FR-P* numbering or AC numbering.

**Change log v1.3.4:**
- Adds the SPEC-005 v0.3 X-2 request_log bundle to FR-B9: `error_code TEXT NULL` for SPEC-001 null-usage errors, `ts_utc` and `(request_id, id)` indexes for reconciliation and attempt fallback, and explicit multi-row-per-request_id semantics for provider retry attempts. Adds deterministic ACs for multi-row request logging and exact error_code population. No SPEC-001 wire change.

**Change log v1.3.3:**
- Adds **audit category J — operational-threshold realism** (§ 11): J.1 requires every timeout/threshold/window to be validated against the slowest realistic provider/workload (the v1.1.6 35s heartbeat-miss kill is the reference: it passed the audit "as coded" but was below one normal MLX completion); J.2 requires cross-component timer relations to be checked for ORDERING (the coordinator vs gateway 300s=300s C2 race). Pairs with a new deploy-time assertion `phase4-coordinator/dist/check-deploy-config.sh` (placeholder-key, threshold-sanity, and C2 timer-ordering checks; wired as step 0 of `deploy-pearl-vps.sh`). No code or wire change.

**Change log v1.3.2:**
- Closes a HIGH finding from the independent Claude audit of the Phase 7 P1 set. The v1.3.1 hold rule only forbade a held provider from self-reporting `ready`, but a breaker/recovery-held provider could still escape by self-reporting `draining` (which cleared the hold via state cleanup) and then `ready`. FR-P11a now forbids a held provider's self-reported state from taking ANY value other than re-affirming `degraded`; only a fresh session (reconnect) or the coordinator recovery path clears a hold. Added a pool-layer regression test (`TestProviderCannotEscapeBreakerHoldViaDrainingLaundering`) that fails against the pre-fix code. The provider-path and coordinator-path state guards are now intentionally distinct (the coordinator may still drain a held provider).
- Hardens **FR-P12 / PG-1** with a production launch gate: because v1.3.1 binds tokens to a `provider_id` subject and rejects empty-subject tokens, every token issued before v1.3.1 is invalid and MUST be re-issued (with `--provider-id`) before `require_provider_tokens` is flipped to `true` — otherwise pinned providers are silently rejected with `4005` (the 2026-05-28 audit-category-I outage class). No code change for this item; SPEC-001 v1.2.4 unaffected.

**Change log v1.3.1:**
- Tightens **FR-P8a** after audit: WS-tunneled providers are probed with the SPEC-001 `inference_request` path, while HTTP-forwarding providers are probed through their configured `/v1/chat/completions` HTTP endpoint and MUST NOT receive WS `inference_request` probes. A warm-up pass now requires both observed non-empty output and `usage.completion_tokens > 0`.
- Tightens **FR-P11a** after audit: provider-reported heartbeat/state `ready` cannot clear coordinator-owned breaker/recovery holds, buyer-initiated streaming cancellations are excluded from breaker accounting, and only a successful breaker recovery records the re-trip anchor. Generic `ready` transitions such as warm-up admission do not make the next breaker trip immediately fatal.
- Closes follow-up security/architecture audit gaps: provider-supplied `hello.endpoint_url` no longer enables HTTP-forwarding for pinned providers, provider HTTP calls MUST NOT follow redirects, HTTP 3xx redirects and literal HTTP 530 are terminal provider failures that close the active provider WebSocket and require reconnect, generic `ready` transitions MUST NOT clear sub-threshold breaker fault counters, provider bearer tokens are bound to `provider_id`, and provider-originated control frames are accepted only from the active `assigned_id` session.

**Change log v1.3.0:**
- Adds **FR-P8a**: an admission-time warm-up capability gate. When enabled (`pool.warmup_gate_enabled`, default true), a newly connected provider is registered as `degraded` and is not buyer-routable until the coordinator runs a tiny inference probe and observes a successful token-producing completion within `pool.warmup_gate_timeout_s` (default 90s, `pool.warmup_gate_max_tokens` default 2). WS-tunneled providers are probed over WebSocket; HTTP-forwarding providers are probed through their configured HTTP endpoint. The gate is an actual inference, not self-reported throughput. Failure/timeout retries on degraded backoff up to `pool.degraded_max_retries`; after exhaustion the provider becomes `unavailable` with reason `warmup_failed`. Existing wake-from-sleep `warm_up` fallback is now config-driven by `pool.warmup_fallback_s` (default 60s). No SPEC-001 / phase3-binary wire change: WS-tunneled probing reuses `inference_request`, `inference_response_chunk`, and `inference_response_end`.

**Change log v1.2.0:**
- Adds **FR-P11a**: a provider **circuit-breaker** for in-flight inference faults. Until now only HTTP 502/504 (HTTP-forwarding path) degraded a provider; in WS-tunneled mode a dead-WS-mid-inference, a relay timeout, or a zero-token completion only failed the individual request (fast-fail/failover per F-4) while the faulting provider stayed `ready` and kept receiving buyer traffic (observed live: an undersized provider that fast-failed every non-trivial request). v1.2.0 makes a provider that accumulates `pool.breaker_failure_threshold` (default 2) qualifying in-flight faults within a rolling `pool.breaker_window_s` (default 120) window transition to `degraded` and run the existing FR-P11 recovery-preflight cycle before returning to `ready`. Buyer-initiated cancellation / client hangup (buyer context cancelled) is EXPLICITLY EXCLUDED and never counts against a provider. Also wires the previously-inert `pool.degraded_backoff_s` and `pool.degraded_max_retries` keys (defined since v1.1, never read) into that recovery cycle, and adds `pool.breaker_*` plus the v1.1.7 `pool.heartbeat_miss_threshold_s` to the config schema block (both were previously only described in prose). Per independent review: FR-P11a **supersedes** FR-P20's former "3 consecutive timeouts → degraded" clause (single source of truth); zero-token only counts when `finish_reason` is abnormal (a clean empty `stop` is valid); buyer-cancels are excluded in both streaming and non-streaming paths; and a provider that re-trips the breaker within the window after breaker recovery is marked `unavailable` to bound flapping. No wire-protocol change; SPEC-001 v1.2.4 unaffected; provider binaries need no update. (The proactive half of provider fitness is FR-P8a's admission warm-up capability gate.)

**Change log v1.1.7:**
- Hotfix to F-4 liveness detection. The v1.1.6 missed-heartbeat monitor closed a provider WebSocket after `heartbeat_interval_s + routing.failover_timeout_s` (35s with production defaults) measured from the last *heartbeat*. A provider doing single-threaded MLX inference cannot emit heartbeats while its one slot is busy, so any generation longer than ~35s was killed mid-request (observed live on Pearl: a Llama-3.2-3B provider at ~0.6 tps fast-failed every non-trivial completion). Fix: (1) the liveness monitor now measures staleness from the last inbound frame of ANY type — in-flight `inference_response_chunk` frames count as activity and keep a busy provider alive; (2) the threshold is a new dedicated key `pool.heartbeat_miss_threshold_s` (default 90s), decoupled from `routing.failover_timeout_s`. In-flight observed close/write failures are unchanged (still bounded by `routing.failover_timeout_s`). No wire-protocol change; provider binaries need no update.

**Change log v1.1.6:**
- Adds F-4: in-flight buyer requests routed over provider WebSocket MUST finish, fail over once to another ready same-model provider, or return `provider_disconnected` when the provider WebSocket dies mid-inference. Observed close/write failures are bounded by `routing.failover_timeout_s` plus small scheduler overhead; silent missed-heartbeat failures are bounded by `heartbeat_interval_s + routing.failover_timeout_s`. Streaming requests may fail over only before response bytes are committed; after commit they terminate the SSE stream with `provider_disconnected`. Explicit provider/session pins do not fail over. Adds `routing.failover_enabled` and `routing.failover_timeout_s` config keys. Adds explicit failure-mode rows for graceful WS close, abnormal WS death, and dead-WS-mid-inference.

**Change log v1.1.5:**
- Adds normative production gates (§ 7.7 PG-1 through PG-5) for the transition from Tier 1 cooperative-trust deployment to public-buyer launch (H-002 from the 2026-05-29 independent security audit). nginx routing block expanded with pre-WS-upgrade rate-limit and connection-cap directives. Audit category I.2 added for the "default-permissive flag in production deployment" anti-pattern. No code change required. Current Tier 1 deployment configuration remains valid; the patch documents the gate, not the migration timing.

**Change log v1.1.4:**
- Closes F-602-1 through F-602-6 from `specs/SPEC-CROSS-006-audit.md`: X-Request-ID correlation, public coordinator-owned `GET /v1/pool/check`, nginx route split, per-model `degraded`, `/poolz` gateway summary fields, SPEC-001 v1.2.4 dependency, and SPEC-006 gateway buyer-port rebind notes.

**Change log v1.1.3:**
- § 7.1 / FR-P12: added `auth.require_provider_tokens` provider-authentication mode. Default `false` preserves the v1.1.2 cooperative pinned-provider trust pool; `true` requires pinned providers to present a valid bearer token and rejects missing or invalid tokens with WS close 4005 `invalid_token`.
- § 6 / § 7.1 close-code semantics: coordinator-initiated provider WebSocket closes MUST be logged at WARN level with close code and reason so production rejections are observable in coordinator logs.
- § 11 audit category I: added the "always-non-nil gate" anti-pattern from Decision log Entry 19 so future audits check both configured and unconfigured branches for production gates.

**Change log v1.1.2:**
- § 7.1 FR-P2: validation wording changed from "validates all fields" to "validates all REQUIRED fields"; absent `endpoint_url` normalized to null before § 3 mode resolution (CRITICAL-2.1 fix).
- § 5 routing pseudocode: replaced undefined `all_filtered_by_quota` with explicit `quota_blocked_candidates` list for 429 vs 503 disambiguation (MAJOR-2.1 fix).
- `**Depends on:**` line corrected to SPEC-001 v1.2.1 (MINOR-2.1 fix).

**Change log v1.1 (absorbs SPEC-003 v0.1 Part B — dynamic admission + WS-tunneled relay):**
- § 3 Request forwarding model: added two-path mode resolution. HTTP-forwarding (legacy, for providers with `endpoint_url` via hello or config) and WS-tunneled (new default, for providers without `endpoint_url`). Mode determined at registration time.
- § 4 FR-P14 through FR-P21: new FRs for WS-tunneled inference relay, admission tiers, provisional rate limits.
- § 5 Routing algorithm: added admission-tier weight multiplier (pinned 1.0, provisional 0.3 configurable). Applied to `effective_throughput`.
- § 5 model_id matching: amended from exact string equality to case-insensitive comparison (D9 fix).
- § 7.1 Close codes: added 4007 `provisional_pool_full`, 4008 `provisional_rate_limited`, 4009 `banned`. Close code 4002 `unknown_provider_id` retired for v1.1+ coordinators.
- § 7.1 F-2 amendment: relaxed from "every provider_id must be in config.providers[]" to three-tier admission (pinned / provisional / rejected).
- § 7.5 (new): Admission state and operator endpoints — `GET /admin/provisional`, `POST /admin/promote/{provider_id}`, `POST /admin/reject/{provider_id}`.
- § 10 D7-D10: four new findings from Phase 4 deploy.
- § 11 AC-11 through AC-14: admission tier acceptance criteria.
- § 12 OQ-6 through OQ-10: redistributed open questions.
- No change to buyer-facing HTTP API (§ 7.2). POST /v1/chat/completions, GET /v1/models, GET /healthz are unchanged in observable behavior.

**Change log v1.1.1:**
- § 3 mode resolution: provisional providers with self-reported endpoint_url are forced to WS-tunneled mode (Q1 operator decision — anti-abuse).
- § 5 routing pseudocode: case-insensitive model_id comparison via `model_id_equal()` helper (M2 fix); provisional request quota integrated into routing paths (M1 fix).
- § 7.1 wire schemas: hello and hello_ack JSON examples updated to match SPEC-001 v1.2.1 § 6.5 (C1 fix); provider_id example corrected to stable operator-issued ID.
- § 7.1: special-case nak handling for § 6.6 routing-mode fallback (M5 fix).
- FR-P14: restored status-to-buyer-HTTP mapping table from SPEC-003 v0.1 FR-A8 (C2 fix).
- § 6.6 request_id lifecycle: unknown/duplicate/cleanup rules added (C3 fix, cross-ref to SPEC-001 v1.2.1 § 6.6).
- OQ-6, OQ-8, OQ-9: restored full rationale paragraphs (M6 fix).
- OQ-10: scoped to coordinator-side buffer only, distinct from SPEC-001 OQ-5 (M3 fix).
- AC-15: coordinator marks provider http_forwarding_only after § 6.6 nak (M5 fix).

**Change log since v1.0.3:**
- § 5 Tie-breaking: added "Operator-visible behavior" note on order-sticky routing under equal metrics (Finding F-1).
- § 7.4 Operator endpoints: explicit port placement — `/admin/*` and `/poolz` live on `provider_port` (default 8444), not `buyer_port` (Finding F-3).
- § 10 added D6 (Phase 4 local acceptance findings F-1, F-2, F-3).
- No FR changes; no normative-behavior changes. v1.0.4 is documentation-only — the implementation already exhibits these behaviors and the corresponding SPEC-002 prose now matches operator-visible reality.

---

## 0. Operator-paste invocation block

```
Implement SPEC-002. As you work, maintain a running
phase4-coordinator/implementation-notes.html that captures anything
I should know about how the implementation diverges from or interprets
the spec:

- Design decisions: choices made where the spec was ambiguous
- Deviations: places where you intentionally departed from the spec, and why
- Tradeoffs: alternatives considered and why you picked what you did
- Open questions: anything you'd want me to confirm or revise
```

---

## 1. Mission

The Phase 4 coordinator is a Go service that runs on a VPS and turns a
pool of Phase 3 Mac Provider binaries into a single OpenAI-compatible
inference endpoint for buyers. It accepts inbound WebSocket connections
from provider binaries (speaking the SPEC-001 section 6.5 protocol), maintains a
live registry of available providers with their advertised capacity and
health state, exposes an HTTPS API that accepts standard OpenAI chat
completion requests from buyers, and routes each request to the
best-matching provider in the pool based on model, capacity, and buyer
preference. It is the single point of contact for third-party marketplace seller
integration (SPEC-003, out of scope) and the future public buyer API
(SPEC-006, out of scope). The coordinator does not perform inference
itself — it is a stateful reverse proxy with provider-aware routing
intelligence.

---

## 2. Scope

### In Tier 1 launch scope (build now)

- Go binary targeting Linux amd64 (VPS deployment)
- WebSocket server on `/ws/provider` accepting inbound connections from
  Phase 3 binaries
- Full implementation of the coordinator side of SPEC-001 section 6.5 wire
  protocol (hello/hello_ack, heartbeat, state_update, drain_status,
  preflight/preflight_ack, drain, warm_up, nak)
- Provider pool registry with live capacity tracking
- Provider state machine (ready, busy, degraded, draining, unavailable)
- Provider auth: offline token issuance via CLI, bearer token validation
  on WebSocket hello, token revocation, hashed storage in SQLite
- Buyer HTTP API: `/v1/models`, `/v1/chat/completions` (streaming and
  non-streaming), wire-compatible with SPEC-001 section 6.2
- Routing algorithm: model match, capacity check, buyer preference
  headers (`X-MacProvider-Pref`, `X-MacProvider-Provider`)
- Preflight check against chosen provider before forwarding
  context-heavy requests
- SSE streaming pass-through from provider to buyer
- Clean error responses (503 no provider, 502 provider failure, 504
  provider timeout)
- Request logging to SQLite: timestamp, model, tokens, provider,
  latency, status
- Operator endpoints: `/healthz`, `/poolz` (auth-gated), `/admin/blacklist`
- Graceful SIGTERM drain of in-flight buyer requests
- SQLite persistence for provider auth, request log, pool state
- Structured JSON logging to stdout
- Coordinator CLI: `coordinator-cli issue-token --provider-id ...`,
  `coordinator-cli revoke-token`, `coordinator-cli list-tokens`
- Operator-opt-in coordinator-side capability advertisement per
  SPEC-010 v1.5 §3.3 / §3.6: extend `Provider` data model with
  `SupportedModels[]` and `PublishesSupportedModels`; extend
  `/v1/status` to opt-in echo `supported_models` when the provider
  set `publishes_supported_models: true` on the v2 `auth_request`
  initial-stage frame.
- Operator-opt-in coordinator-side warm-swap handling per SPEC-011
  v0.5 §3.3 / §3.5 / §3.6: extend heartbeat parser to accept
  optional `model_hash` (raw lowercase hex) + `loading: bool`;
  REPLACE the `ApplyHeartbeat` hash-clearing semantics with the
  two-path (legacy clear / SPEC-011 re-verify) contract; emit
  `operator_model_swap` audit-log event when a swap completes.

### In Tier 2 roadmap scope (designed-in but not implemented)

- `AttestationVerifier`: validate hardware attestation blob from
  provider hello (Tier 2 providers send `attestation` field)
- `BuyerEncryptionRelay`: forward buyer-encrypted payloads to Tier 2
  providers without coordinator decryption
- `TrustChainAuditor`: log attestation chain
  (buyer -> coordinator -> provider) for compliance
- Buyer-side API authentication and per-buyer rate limiting
- Multi-coordinator HA with leader election

Each of these is a named interface in the Go codebase with a Tier 1
no-op implementation. The request and routing pipelines have explicit
insertion points for each. See Section 3 for hook-point locations.

### Out of scope

- Smart router with sticky single-tenant caching (SPEC-004)
- Public direct buyer API with auth/billing (SPEC-006)
- Contributor reward distribution (SPEC-005)
- Third-party marketplace seller integration code (SPEC-003; the coordinator's buyer
  HTTP API is wire-compatible with what SPEC-003 will need)
- Buyer-side privacy stack (Tier 2)
- TLS termination (deployment concern; Caddy or nginx in front)
- Batching rows of different models in one provider forward (a provider may keep several warm models since v1.6.36, `SPEC-002-R011`; each forward runs one model)
- Automatic scaling or auto-restart of provider binaries

---

## 3. Architecture overview

```
                          BUYERS (HTTPS)
                              |
                     TLS termination (Caddy)
                              |
    +----------------------------------------------------------+
    |                  COORDINATOR (Go)                         |
    |                                                          |
    |   BUYER SIDE                    PROVIDER SIDE            |
    |   ----------                    -------------            |
    |   Buyer HTTP Server (:8443)     Provider WS Server(:8444)|
    |         |                              |                 |
    |   Request Validator             Auth Validator (bearer)  |
    |   (SPEC-001 s6.2)                     |                  |
    |         |                       Hello Handler            |
    |         |                              |                  |
    |         |                       [AttestationVerifier]     |
    |         |                        TIER 2 HOOK              |
    |         |                              |                  |
    |         +------> Pool Registry <-------+                 |
    |         |        (provider_id -> state, model, capacity) |
    |         |              ^                                  |
    |   [BuyerEncryption     |  Heartbeat Processor            |
    |    Relay] TIER 2       |  State Machine                  |
    |         |              |  Wake Detector (gap >120s)      |
    |         v              |                                  |
    |   Router (model match, capacity, buyer pref)             |
    |         |                                                |
    |   Preflight Checker (WS preflight/preflight_ack)         |
    |         |                                                |
    |   Request Forwarder (HTTP to provider endpoint)          |
    |         |                                                |
    |   [TrustChainAuditor] TIER 2 HOOK                        |
    |         |                                                |
    |   Response Relay        Request Logger (SQLite)           |
    |   (SSE passthrough)                                      |
    |                                                          |
    |   Operator: /healthz  /poolz  /admin/blacklist           |
    |   Storage:  SQLite (WAL) — primary + snapshot journal   |
    +----------------------------------------------------------+
              ^                    ^
              |                    |
         WebSocket            WebSocket
         (outbound)           (outbound)
              |                    |
           Mac #1              Mac #2
         (M1 8GB)            (M4 16GB)
```

### Request forwarding model (v1.1 — two paths)

The coordinator supports two inference forwarding paths, selected
per-provider at registration time:

**Path A — HTTP-forwarding (legacy).** The coordinator sends the buyer's
request as a standard HTTP POST to the provider's reachable endpoint
(Cloudflare tunnel URL or direct IP). The WebSocket carries control
plane only (registration, heartbeats, state, preflight, commands).
This is the v1.0.x behavior, preserved for pinned providers with
operator-managed tunnels. Every HTTP-direct dispatch to a provider (buyer
requests with or without settlement metadata, FR-P8a warm-up probes and
canary probes) MUST carry `X-MacProvider-Origin: coordinator`, so the provider
never classifies coordinator traffic as local work (SPEC-001-R011). A
provider answer of HTTP 503 `local_preempted` is a retryable provider failure:
the attempt advances as a 502 under the retry budget and neither degrades the
provider nor counts as a breaker fault.

**Path B — WS-tunneled (v1.1 default for new providers).** The
coordinator sends the buyer's request as an `inference_request` message
over the provider's existing WebSocket (SPEC-001 v1.2 § 6.6). The
provider returns response chunks over the same WebSocket. No inbound
network required — provider needs only outbound WSS to the
coordinator. Works behind any NAT, firewall, or hotspot.

When an authenticated gateway supplies
`X-MacProvider-Internal-Max-Output-Tokens`, both paths MUST carry that exact
non-negative ceiling to the selected provider using the SPEC-001 transport
field/header, except that the WebSocket path MUST send 2 when the ceiling is
0 or 1. The provider still applies a lower `max_tokens` in the buyer body.
The coordinator MUST reject a malformed value before dispatch,
MUST NOT copy an unauthenticated buyer value, and MUST NOT insert or rewrite
`max_tokens` in the buyer body because that would change the receipt prompt
hash.

#### Mode resolution (normative)

The coordinator determines the forwarding mode at provider registration
time (on `hello`) using the following resolution:

```
if provider_id in config.providers[]:
    tier = pinned
    if config.providers[provider_id].endpoint_url is present:
        inference_path = HTTP_FORWARDING(config.providers[provider_id].endpoint_url)
    else:
        # Provider-supplied endpoint_url is ignored for pinned providers.
        # Only operator-configured endpoints may enable HTTP-forwarding.
        inference_path = WS_TUNNELED
else:
    if hello bearer auth is validated
       and hello provider_id matches the authenticated provider_id
       and provider_id has live proof of a pre-existing durable admission identity key
       and durable rewards trust_tier(provider_id) == "trusted":
        tier = trusted  (subject to trusted request quota, FR-P16)
    else:
        tier = provisional  (subject to admission rate limits, FR-P16)
    if hello.endpoint_url is present and non-empty:
        # Q1 OPERATOR DECISION (v1.1.1): Non-pinned providers operate
        # EXCLUSIVELY in WS-tunneled mode, including rewards-trusted
        # providers. Self-reported endpoint_url from non-pinned provider_ids
        # is IGNORED to prevent abuse (a Sybil attacker could register N
        # provisional providers each pointing endpoint_url at a target server
        # to amplify traffic via the coordinator). The coordinator logs at
        # warn level:
        # "non-pinned provider <id> sent endpoint_url <url>; ignored,
        # forcing WS-tunneled mode."
        inference_path = WS_TUNNELED
    else:
        inference_path = WS_TUNNELED
```

**`endpoint_url` in hello (SPEC-001 v1.2 § 6.5).** The `hello`
message gains an OPTIONAL `endpoint_url` field. Existing v1.1.x
binaries do not send it; the coordinator treats absence as null and
falls back to the static `config.providers[]` map. For pinned providers,
`endpoint_url` from `hello` is never trusted as an HTTP-forwarding
destination; only operator-configured `config.providers[].endpoint_url`
can select HTTP-forwarding. Net: zero binary changes required for
existing providers.

**Endpoint discovery (v1.1 resolution, supersedes v1.0.x).** The
static `config.providers[]` map remains the mechanism for pinned-tier
admission and endpoint_url fallback. It is no longer the sole admission
mechanism — see § 7.5 for provisional admission.

### Provider data model (v1.3.5 SPEC-010 extension)

SPEC-002 v1.3.4 does not normatively enumerate the `Provider` Go
struct. The struct exists in code at
`phase4-coordinator/internal/pool/provider.go:50-88`, while existing
fields such as provider identity, `model_id`, capacity, state, and
heartbeat-derived metrics are specified operationally through FR-P1
through FR-P21. v1.3.5 adds normative documentation only for the
coordinator-side fields and retention state extended by SPEC-010 v1.5,
SPEC-011 v0.5, and SPEC-008 v0.3.

R-3.X.1 `SupportedModels []string` MUST be populated from the v2
`auth_request` initial-stage `supported_models[]` field per
SPEC-010 v1.5 §3.3 R-3.3.1. When `supported_models[]` is absent on
the wire, the coordinator MUST synthesize `[model_id]` per SPEC-010
v1.5 R-3.1.5. For the L-1 unset/unset baseline defined by SPEC-001
v1.3 §6.7.3 cell 1, a v1.3 binary's single-entry
`supported_models: [model_id]` frame and a pre-SPEC-010 binary's absent
catalog field both result in `SupportedModels = [model_id]` and no
buyer-visible change per SPEC-010 v1.5 §4.1.

R-3.X.2 `PublishesSupportedModels bool` MUST be populated from the v2
`auth_request` initial-stage `publishes_supported_models` field per
SPEC-010 v1.5 §3.3 R-3.3.2. The default is `false` when the wire field
is absent or explicitly `false`. This bool is the sole coordinator data
model gate for `/v1/status.supported_models` per §7.4 and SPEC-010
v1.5 R-3.3.3 / AC-21; the L-1 baseline omits that response field.

R-3.X.3 `HashStatus` MUST use the five-state SPEC-008 v0.3 §5.5
enumeration: `hash_verified`, `hash_mismatch`, `hash_invalid`,
`uncatalogued`, and `catalog_unavailable`. The enum already exists in
the coordinator; v1.3.5 documents it here because §7.1's
ApplyHeartbeat REPLACEMENT now makes `HashStatus` assignment a
heartbeat-state contract. No sixth state is introduced by SPEC-011
v0.5 §3.5 R-3.5.2.

R-3.X.4 `LastLoadingState bool` MUST be retained per active provider
session to implement the SPEC-011 v0.5 §3.3 R-3.3.5 and §3.6
exactly-once `operator_model_swap` emission gate. The value is updated
from the current heartbeat's `loading` field when present; absence of
`loading` is equivalent to `false` per SPEC-011 v0.5 R-3.3.4. The
sticky gate resets after the first post-loading swap-completion
heartbeat so later steady-state heartbeats do not re-emit the audit
event.

R-3.X.5 `AuthAttemptRetention map[string]AuthAttemptState` MUST be
keyed by the coordinator-generated `auth_attempt_id` from
`phase4-coordinator/internal/ws/server.go:354` and MUST retain only the
per-attempt state required by SPEC-010 v1.5 R-3.1.10 and §7.9. A
retention entry includes the initial-stage SPEC-010 values when present,
challenge details, `provider_id`, start/expiry timestamps, and the
generated auth-attempt ID. The L-1 baseline rule from SPEC-010 v1.5
R-3.1.10 clause 1 remains binding: if neither SPEC-010 field is present
on an initial-stage frame, no SPEC-010 retention entry is created.

R-3.X.6 The coordinator MUST populate the internal `seenModels` index
from the union of `Provider.ModelID` and every entry in
`Provider.SupportedModels` per SPEC-010 v1.5 R-3.3.4 and R-3.4.1
(SPEC-010 R-3.3.4 is authoritative on this question — the more specific
rule, matching shipped behavior; #555). This MUST NOT change dispatch
outcomes: a request still requires an otherwise eligible currently loaded
provider, and §5 routing/dispatch results remain unchanged. The only
buyer-visible effect is the SPEC-010 R-3.3.4 error-code substitution for a
declared-but-cold model on default (unpinned) routing — `404
model_not_found` → `503 no_provider_available` (retryable) — an error-code
change, not a routing change. (v1.5.4: strengthened from `MAY` to `MUST`
to reconcile with SPEC-010 R-3.3.4; runbook item 22.)

### Tier 2 hook points summary

| Hook point | Location | Tier 1 behavior | Tier 2 behavior |
|---|---|---|---|
| `AttestationVerifier` | After hello parse, before pool registration | Skip (accept any Tier 1 provider) | Validate hardware attestation blob |
| `BuyerEncryptionRelay` | After router selects provider, before forwarding | Passthrough (plaintext request) | Forward encrypted payload without decryption |
| `TrustChainAuditor` | After response received from provider | No-op | Log full attestation chain for buyer verification |

Each hook point is a Go interface with a Tier 1 no-op struct
implementation. Tier 2 adds alternative implementations without
modifying the request pipeline.

---

## 4. Functional requirements

### Provider-side (matching SPEC-001 section 6.5)

**FR-P1. Accept WebSocket from provider.**
The coordinator listens on a configurable port (default: 8444) at path
`/ws/provider` for inbound WebSocket connections from Phase 3 binaries.

**Provider auth in v1: optional.** SPEC-001 v1.1.1 does not require
binaries to send credentials on WebSocket upgrade, and v1's trust model
comes from the operator's static `provider_id → endpoint_url` map (only
known providers can map to a forwarding URL anyway). The coordinator
therefore accepts the WebSocket upgrade with or without an
`Authorization` header in v1. After upgrade, it awaits the `hello`
message; trust is enforced by `provider_id` lookup in FR-P12.

When `auth.require_provider_tokens=true`, pinned providers must present
a valid `Authorization: Bearer <token>` header; missing, malformed,
invalid, or revoked tokens close the WebSocket with 4005
`invalid_token` (FR-P12). When the flag is false, bearer tokens are not
required for pinned providers.

Authenticated buyer-API and operator endpoints (sections 7.2, 7.4) still
require their own auth headers; this exemption is provider-side WebSocket
only.

**FR-P2. Validate hello message; respond hello_ack.**
On receiving a `hello` message (SPEC-001 section 6.5), the coordinator:
1. Validates that all REQUIRED fields are present and correctly typed:
   `type`, `version`, `tier`, `provider_id`, `hostname`, `model_id`,
   `model_params_b`, `ram_gb`, `max_context_tokens`, `max_concurrency`,
   `throughput_tps_estimate`, `binary_version`.
   OPTIONAL fields (`attestation`, `endpoint_url`) are validated when
   present. Absent `endpoint_url` MUST be normalized to null before
   passing to § 3 mode resolution; this preserves backward compatibility
   with v1.1.x binaries that do not include the field.
2. Checks `version` is 1 (the only supported protocol version).
3. Checks `tier` is 1 (FR-P13 rejects Tier 2 in v1).
4. Checks `provider_id` is not already registered in the active pool
   (duplicate ID = stale connection; close the older one).
5. Registers the provider in the pool with state `ready`.
6. Responds with `hello_ack`:
   ```json
   {
     "type": "hello_ack",
     "coordinator_version": 1,
     "assigned_id": "<pool-scoped-id>",
     "heartbeat_interval_s": 30
   }
   ```
   The `assigned_id` is a coordinator-assigned identifier (UUID) for
   this provider's pool session. It may differ from `provider_id` (which
   is the binary's self-assigned ID). The `heartbeat_interval_s` is
   configurable (default: 30 seconds).

After `hello_ack`, every provider-originated control/data frame is
authorized against the WebSocket session's `assigned_id`. If a stale
replaced socket later sends `heartbeat`, `state_update`,
`preflight_ack`, `inference_response_chunk`, or
`inference_response_end`, the coordinator MUST ignore it unless the
session `assigned_id` still matches the active pool entry for that
`provider_id`.

If any validation fails, the coordinator closes the WebSocket using a
standard application close code with a human-readable reason. SPEC-001
§ 6.5 defines `nak` as provider-to-coordinator only; the coordinator
does not send a wire-level `nak` to the provider. See "Provider
rejection via WebSocket close codes" later in this section for the full
close-code table.

For an invalid hello, the coordinator closes with code `4001` and
reason `"invalid_hello: <field>"` (e.g. `"invalid_hello: missing
model_id"`).

**FR-P3. Maintain provider pool entry with last-heard timestamp.**
Each provider pool entry tracks: `provider_id`, `assigned_id`,
`ws_conn`, `state`, `model_id`, `model_params_b`, `ram_gb`,
`max_context_tokens`, `max_concurrency`, `slots_free`, `slots_total`,
`throughput_tps_estimate`, `endpoint_url` (looked up from coordinator
static config keyed by `provider_id`; not from hello),
`last_heartbeat_at`, `connected_at`, `binary_version`. Updated on every
heartbeat and state_update from the active `assigned_id` session.
Removed on WebSocket disconnect (after grace period) or operator
blacklisting.

**FR-P4. Process heartbeat messages, update capacity state.**
On receiving a `heartbeat`, update `last_heartbeat_at`, dynamic fields
(`slots_free`, `slots_total`, throughput metrics), and static fields
(`model_id`, `model_params_b`, `ram_gb`, `max_context_tokens`,
`max_concurrency` — repeated per SPEC-001 so coordinator can
re-establish state after restart without new handshake). If `status`
differs from pool state, treat as implicit state_update.

**FR-P5. Process state_update: react to state transitions.**
On receiving a `state_update`, the coordinator validates `state` is one
of `ready`, `busy`, `degraded`, `draining`, `unavailable`, updates the
pool entry, and adjusts routing eligibility:

| State | Routing eligible | Behavior |
|---|---|---|
| `ready` | With free seats | Normal operation |
| `busy` | With free seats and no safety hold | Zero seats means full; a positive free-seat count means the label is stale |
| `degraded` | No | Warm-up or partial failure; in-flight continues |
| `draining` | No | Provider shutting down; will close WS |
| `unavailable` | No | Fatal error; MAY close WS after 60s timeout |

Logs state transition with `reason` and `since` fields at info level.

**FR-P6. Process drain_status: stop routing to draining providers.**
On receiving a `drain_status` message (SPEC-001 section 6.5), the coordinator:
1. Logs the drain progress (`phase`, `inflight_requests`,
   `estimated_drain_seconds`).
2. If `phase` is `"complete"`, expects the provider to close the
   WebSocket imminently. The coordinator removes the provider from
   the pool after the WebSocket closes.
3. Does NOT forcefully close the WebSocket during drain — the
   provider controls when to close.

**FR-P7. Send preflight queries before routing context-heavy requests.**
Before forwarding, the coordinator sends a `preflight` message with the
estimated token count (the SPEC-006 §7.2.1 context-fit estimate, v1.6.17). Preflight is REQUIRED for
`estimated_tokens > 4096`; skipped for smaller requests (latency).
Coordinator waits up to 5s for `preflight_ack`. Timeout: skip provider
for this request, try next candidate. Timeout does NOT mark provider
unhealthy. Rejection: log reason, remove from candidates, re-route. No
candidates remaining: return 503 to buyer.

**FR-P8. Send warm_up after detected wake event.**
The coordinator detects wake events by monitoring heartbeat gaps. If
`last_heartbeat_at` gap > 120s and a new heartbeat arrives, the
coordinator sends `{"type": "warm_up"}`, marks the provider `degraded`
(overriding the heartbeat's `ready` — Phase 2 D2 found -12% throughput
on first post-wake request), and waits for a `state_update` to `ready`
before routing. If no `state_update` arrives within
`pool.warmup_fallback_s` (default 60s), log a warning and allow routing
anyway.

**FR-P8a. Admission warm-up capability probe (fail-open, observe-only).**
*(v1.6.0 reverses the blocking posture this requirement carried from v1.3.0
through v1.5.x; see the v1.6.0 change log and issue #1354.)*

If `pool.warmup_gate_enabled` is true (default), a newly connected provider
that passes all trust/identity admission gates is registered `ready` and is
immediately buyer-routable after `hello_ack`. The coordinator then runs a
capability probe as a **non-blocking background observation**. The probe MUST
NOT delay admission, and its outcome MUST NOT by itself withhold, degrade, or
mark `unavailable` the provider. Probe transport follows the provider's
forwarding mode:

- WS-tunneled providers: send a minimal SPEC-001 `inference_request`
  over the provider WebSocket.
- HTTP-forwarding providers: send the same minimal OpenAI-compatible
  request as `POST {endpoint_url}/v1/chat/completions`. The coordinator
  MUST NOT send `inference_request` over the WebSocket to an
  HTTP-forwarding provider.

Probe payload:

- model: the `hello.model_id`.
- prompt: a small deterministic self-test prompt.
- `max_tokens`: `pool.warmup_gate_max_tokens` (default 2).
- non-streaming mode.

The probe records a **fitness verdict** — `pass` when it observes non-empty
assistant output and positive token usage (`usage.completion_tokens > 0`)
within `pool.warmup_gate_timeout_s` (default 90s) with a terminal
`inference_response_end` `status: "complete"` (WS) or an OpenAI-compatible
HTTP 200 (HTTP-forwarding); otherwise `fail`/`timeout`. A negative verdict is
recorded to connection-event history and telemetry (`reason = "warmup_failed"`,
`KindWarmupFailed`) for observability and reward/fitness signals; a positive
verdict is logged. Because the probe is observe-only:

- The provider stays `ready` and buyer-routable regardless of the verdict.
- Heartbeat and `state_update` `ready` reports are **not** clamped to
  `degraded` while a probe is in flight.
- A negative verdict is recorded but never transitions the provider to
  `degraded` or `unavailable`; retries, if any, are for observation quality
  and never gate routing.

Providers that fail real buyer traffic with *abnormal* in-flight faults (WS
disconnect mid-inference, relay timeout, or a qualified abnormal
zero-token completion) are removed by the in-flight circuit breaker
(FR-P11a). The breaker is the network's primary runtime fitness signal, but it
is deliberately **not** a universal one: by FR-P11a a clean empty completion
(`finish_reason: "stop"` with zero tokens) is a valid response and does not
count as a fault. A provider that only ever returns well-formed empty
completions therefore passes trust admission, fails the observe-only warm-up
probe, and can remain routable. This is an accepted consequence of the
fail-open posture chosen for #1354 (never block onboarding on a fitness
signal); a future bounded quality path — e.g. counting repeated clean-empty
real completions only for providers whose warm-up verdict was negative — may
close it without re-introducing an admission block. The admission probe itself
is advisory and never blocks onboarding.

**Scope guard.** This fail-open posture applies ONLY to the warm-up *fitness*
verdict. Trust and identity admission gates are unaffected and continue to
withhold routing independently: catalog/autotune `hello` admission (FR-P8),
model-hash verification and `require_hash_verified`, attestation and
encrypted-leg requirements, and the model-version floor still exclude a
provider that fails them, irrespective of the warm-up probe. The
wake-from-sleep `warm_up` fallback (`pool.warmup_fallback_s`) is likewise
unchanged.

If `pool.warmup_gate_enabled` is false, no probe is sent: a valid `hello`
(subject to the trust/identity gates above) registers the provider as `ready`.

**FR-P9. Send drain command on shutdown / blacklisting.**
The coordinator sends `{"type": "drain"}` when: (1) coordinator SIGTERM
(to all providers), or (2) operator blacklist (to specific provider).
After sending, marks provider `draining` and stops routing. Does NOT
close the WebSocket — waits for provider to send `drain_status` and
close when ready.

**FR-P10. Detect provider disconnect; remove from active pool.**
On WebSocket close, the coordinator marks the provider `unavailable` and
starts a grace period (configurable, default: 30s). If the provider
reconnects (same `provider_id`) within the grace period, the new
connection replaces the old entry seamlessly. If the grace period
expires, the provider is removed from the pool. In-flight buyer
requests to the disconnected provider fail with HTTP 502 (FR-B7). Clean
close after `drain_status: complete` is logged at info; all other
closes at warn.

**FR-P11. Distinguish provider failure modes.**
Informed by Phase 2 D1 (502 vs 530):

| Failure | Detection | Action | Recovery |
|---|---|---|---|
| WS disconnect (530-equivalent) | WS close, no prior drain | `unavailable`, grace period | Reconnects with new hello |
| dead-WS-graceful | Provider-initiated close frame while no drain is active | Active relays receive `provider_disconnected`; provider marked `unavailable` | Reconnects with new hello |
| dead-WS-abnormal | Read/write failure, or no inbound frame of any type for `pool.heartbeat_miss_threshold_s` (default 90s; in-flight response chunks count as activity) | Coordinator closes the session; active relays receive `provider_disconnected` | Reconnects with new hello |
| dead-WS-mid-inference | WS dies after `inference_request` was routed and before `inference_response_end` | Cancel the in-flight relay and either fail over once or return HTTP 502 `provider_disconnected` per F-4 | Buyer receives one response or one clean OpenAI-envelope error; no gateway-timeout hang. Counts toward the FR-P11a circuit-breaker. |
| relay-timeout-mid-inference | `routing.request_timeout_s` elapses with no `inference_response_end` (and no buyer cancel) | Cancel the relay; fail the request | Counts toward the FR-P11a circuit-breaker |
| zero-token-completion (qualified) | `inference_response_end` with `usage.completion_tokens == 0` AND `finish_reason` not in {`stop`,`length`} (abnormal). A clean empty `stop` does NOT count. | Return the result/error for this request | Counts toward the FR-P11a circuit-breaker |
| HTTP 502 (MLX down) | Provider returns 502 on routed buyer request | `degraded`, 30s backoff | Recovery preflight after 30s |
| HTTP 504 (timeout) | No response in time | `degraded`, 30s backoff | Same as 502 |
| **HTTP 530 (Cloudflare tunnel daemon disconnected)** | Provider endpoint returns literal HTTP 530 on routed buyer request | `unavailable` immediately; log `state_update.reason = "http_530_observed"`; close the active provider WebSocket | Removed from pool until WebSocket reconnects with fresh hello; provider-originated `ready` heartbeat/state updates MUST NOT restore this session |
| **HTTP 3xx redirect from provider endpoint** | Provider endpoint returns any 3xx response on a routed buyer request | Do not follow the redirect; mark `unavailable`; close the active provider WebSocket | Removed from pool until WebSocket reconnects with fresh hello after operator endpoint correction |

On degraded — whether from 502/504 or from the FR-P11a circuit-breaker —
after `pool.degraded_backoff_s` (default 30s) backoff, send a **recovery
preflight**. If accepted, mark `ready`. If rejected/timeout, extend the
backoff and retry up to `pool.degraded_max_retries` (default 3); after
that, mark `unavailable`. (`pool.degraded_backoff_s` and
`pool.degraded_max_retries` were defined since v1.1 but only wired into
this recovery cycle in v1.2.0; before that the backoff/retry counts were
hardcoded.)

**Literal HTTP 530 is normative in v1.** Phase 2 observed the M4
provider's Cloudflare tunnel emit HTTP 530 to a routed buyer request
while the WebSocket control plane briefly remained connected (mac
sleeping, cloudflared partially alive). The coordinator must treat this
as a stronger signal than 502: 502 is "mlx down, tunnel up, retry soon";
530 is "tunnel daemon itself disconnected, this provider is not
reachable until tunnel reconnects." The coordinator closes the active
provider WebSocket after marking the provider unavailable so stale
heartbeats or state updates cannot restore the old session; only a fresh
hello can re-admit the provider.

**Recovery preflight shape (SPEC-001-legal health probe):**
```json
{
  "type": "preflight",
  "request_id": "recovery-probe-<uuid>",
  "estimated_tokens": 128
}
```

This is a strict subset of SPEC-001 § 6.5's `preflight` schema — no extra
fields, no protocol extension. The `request_id` prefix `recovery-probe-`
is a coordinator-side convention that lets the coordinator (and any
operator inspecting logs) distinguish health probes from real buyer
requests by string match. The binary cannot and need not distinguish
them — recovery probes are processed identically to buyer preflights.

**Important:** the recovery preflight is NOT followed by an HTTP request.
The provider responds with `preflight_ack` indicating whether it would
accept a 128-token request; the coordinator interprets `accepted: true`
as "provider is healthy" and immediately marks `ready`. No buyer was
involved; the probe is purely diagnostic.

The provider's binary MUST NOT special-case recovery probes — it should
respond exactly as it would for any preflight (capacity check, no side
effects). The `recovery-probe-` prefix is observable only in the
provider's own logs; the binary still treats it as a normal preflight
under SPEC-001 § 6.5.

**FR-P11a. Provider circuit-breaker for in-flight inference faults.**
FR-P11's degrade/recover cycle originally fired only on HTTP 502/504 from
the HTTP-forwarding path. In WS-tunneled mode a provider can repeatedly
**fail in-flight requests** without ever returning a 502/504, so it stays
`ready` and keeps receiving buyer traffic. The coordinator MUST trip a
circuit-breaker so a persistently-faulting provider is removed from buyer
routing. **FR-P11a is the single source of truth for fault-driven
degradation in WS-tunneled mode** and supersedes FR-P20's former
"3 consecutive timeouts → degraded" clause.

- **Qualifying faults (count toward the breaker):**
  - *dead-WS-mid-inference* (F-4): provider WS dies after `inference_request`
    was routed and before `inference_response_end`.
  - *relay-timeout-mid-inference*: `routing.request_timeout_s` elapses with
    no `inference_response_end`, attributed to the provider per the
    attribution rule below.
  - *zero-token-completion (qualified)*: relay reaches `inference_response_end`
    with `usage.completion_tokens == 0` **AND** a `finish_reason` that is NOT
    a clean terminal value (`stop` or `length`). A clean empty completion
    (`finish_reason: "stop"`, zero tokens) is a VALID response and MUST NOT
    count.
- **Fault attribution (who is charged):** each qualifying fault is charged to
  exactly the provider whose relay produced it. F-4 may fail a request over
  once (A → B); that creates a *new* relay to B, so B's outcome is charged to
  B independently. A single dead-WS on A charges A exactly once — never
  twice, never B.
- **Excluded (MUST NOT count):** preflight rejection/timeout (FR-P7),
  graceful drain, and genuine buyer cancellation / client hangup.
  **Cancel-vs-timeout race rule (C2):** because multiple components enforce
  related timeout budgets, a buyer-side context cancellation can race relay
  timeout attribution. The coordinator MUST use the observed relay error to
  disambiguate: a provider-side `relay-timeout-mid-inference` counts, while a
  buyer-context cancellation is excluded in both streaming and non-streaming
  paths, even if no chunks have been received yet. After gateway #760, the
  streaming path is no longer bounded by `timeouts.coordinator_request_seconds`;
  operators MUST set coordinator `routing.request_timeout_s` and
  `provider_http.timeout_s` greater than or equal to gateway
  `timeouts.stream_ceiling_max_seconds`, so healthy long streams are bounded by
  the gateway streaming ceiling rather than truncated one hop earlier. For
  non-streaming work, the effective gateway `timeouts.non_stream_request_seconds`
  MUST be strictly greater than coordinator `routing.request_timeout_s`, so the
  coordinator relay timeout, not gateway buyer cancellation, determines FR-P11a
  breaker attribution for a slow provider. Gateway header transport timeout MUST
  cover both
  `timeouts.coordinator_admission_seconds` and the effective
  `timeouts.non_stream_request_seconds` wall, so a slow first valid streaming
  event or a slow non-streaming completion is bounded by its own gateway budget,
  not by an unrelated transport default.
- **Trip condition:** when a provider accumulates
  `pool.breaker_failure_threshold` (default 2) qualifying faults within a
  rolling `pool.breaker_window_s` (default 120s), the coordinator marks it
  `degraded` (routing-ineligible per FR-P5), logs
  `state_update.reason = "breaker_tripped"` with fault type and count, and
  runs the FR-P11 recovery cycle. The counter is per provider session, for a
  multi-model provider too (`SPEC-002-R011`): its models share one process
  and one GPU, so a wedge in one can stall all of them. Simultaneous faults across a multi-slot provider
  from one wedge event each count, intentionally tripping immediately. The
  breaker applies to all tiers (pinned, trusted, and provisional). Transition to
  `draining`/`unavailable` (any cause) clears the counter; a successful
  recovery to `ready` resets it to zero.
- **No flapping on a single blip:** the threshold + window are REQUIRED so a
  single transient fault does not degrade an otherwise-healthy provider — it
  fails only its own request (F-4) and leaves the provider `ready`.
- **Recovery preflight is liveness/capacity only.** The FR-P11 recovery
  preflight proves WS liveness + capacity, NOT token production — a provider
  degraded for zero-token/timeout faults may pass it and return to `ready`
  while still broken. To bound the resulting flap: the coordinator MUST
  record the timestamp of each successful breaker recovery to `ready`; a
  breaker trip whose triggering fault occurs within `pool.breaker_window_s` of
  that breaker-recovery timestamp is a **re-trip** and MUST mark the provider
  `unavailable` (removed until it reconnects with a fresh hello) instead of
  degrade-and-retry again. Generic `ready` transitions, including warm-up
  admission success and HTTP 502/504 recovery, MUST NOT create a breaker
  re-trip anchor. Provider-originated state changes (heartbeat status or
  `state_update`) MUST NOT clear or escape a coordinator-owned hold by ANY
  value: while a hold for the active session is live, a provider's
  self-reported state may only re-affirm `degraded`. In particular a held
  provider MUST NOT be able to launder back to routable by self-reporting
  `draining` (which would otherwise clear the hold) and then `ready`. Only a
  fresh session (reconnect, which starts a new admission warm-up) or the
  coordinator recovery path may clear a hold and return a held provider to
  `ready`.
- **No new wire messages:** routing exclusion, recovery preflight, and the
  observable fields it relies on (`usage.completion_tokens`, `finish_reason`,
  `inference_response_chunk` count) all already exist in SPEC-001 v1.2.4. The
  provider binary needs no change.

This is the runtime (reactive) half of provider fitness, and — subject to the
FR-P11a fault qualification above — the primary one. The proactive half is
FR-P8a's admission-time warm-up capability probe, which since v1.6.0 is
fail-open and observe-only: it records a fitness verdict but never withholds
`ready`, so it advises rather than gates.

**FR-P12. Identify provider; configurable bearer-token check.**

The coordinator supports two provider authentication modes, selected by
config field `auth.require_provider_tokens` (default: `false`).

When `auth.require_provider_tokens` is `false`:
- Pinned providers (those whose `provider_id` matches an entry in
  `config.providers[]`, see § 7.1 F-2) are admitted on `provider_id`
  match alone. The bearer token field in the WebSocket handshake is
  ignored.
- Provisional providers follow the provisional admission path in
  FR-P16 and § 7.5.

When `auth.require_provider_tokens` is `true`:
- Pinned providers MUST present a bearer token in the WebSocket
  handshake matching an operator-issued token registered for the same
  `provider_id` in the coordinator token store. A valid token issued for
  any other `provider_id`, or any missing/malformed/revoked token, MUST
  result in WS close 4005 `invalid_token`.
- Provisional providers continue to be admitted without a token. If a
  provisional provider presents a malformed or invalid bearer header,
  the coordinator MAY reject it before hello parsing because the tier is
  not known until after hello.

Tokens (when used) are 32-byte random (64 hex chars), stored as SHA-256
hashes (no plaintext). See Section 7.3.

The default `false` reflects the v1.1.2 tier-1 cooperative trust pool
(per § 2): pinned providers are trusted by `provider_id` alone, and the
token store exists for opt-in hardening. Operators who add a token store
SHOULD flip `require_provider_tokens` to `true` and re-issue tokens to
all pinned providers as one deployment step.

**Token re-issuance after `provider_id` binding (v1.3.1) — production
gate.** As of v1.3.1 tokens carry a `provider_id` subject and validation
MUST reject any token whose stored `provider_id` is empty. The schema
migration backfills every pre-binding token with an empty `provider_id`,
so **every token issued before v1.3.1 is now invalid and MUST be re-issued
(with `--provider-id`) before `require_provider_tokens` is set to `true`.**
Skipping this re-issuance reproduces the 2026-05-28 silent-`4005`
`invalid_token` outage (audit category I): pinned providers are rejected
at the WS handshake with no buyer-visible cause. Treat token re-issuance
as a hard pre-flip launch gate (§ 7.7).

**Implementation invariant:** every code path that depends on the token
validator being configured MUST also handle the case where it is not.
Failure to do so caused the 2026-05-28 production outage cited in audit
category I (see § 11).

**v1 security note.** With optional auth, anyone who learns a valid
`provider_id` and the coordinator's WebSocket URL could attempt to
connect. The coordinator's static config map is the gating mechanism —
only IDs listed in config can be admitted. For production trust beyond
v1, SPEC-001 will be amended to require token-based auth (path B
mandatory). Deploy v1 coordinator behind Cloudflare or similar so the
provider endpoint is not publicly enumerable.

**FR-P13. Reject Tier 2 providers via WebSocket close.**
If a provider's `hello` message contains `tier: 2` (or any value other
than 1), the coordinator closes the WebSocket with application close
code `4003` and reason `"tier_unsupported: coordinator v1 supports tier 1 only"`.

This is a clean rejection — the provider should not retry until
upgraded. The coordinator logs the rejection at info level.

**FR-P14. WS-tunneled inference relay.**
When routing a buyer request to a WS-tunneled provider (mode
resolution: § 3), the coordinator sends an `inference_request` message
(SPEC-001 v1.2 § 6.6) over the provider's WebSocket. For streaming:
each `inference_response_chunk` is translated into one SSE `data:`
line and flushed to the buyer immediately. For non-streaming: chunks
are accumulated until `inference_response_end`, then assembled into a
single HTTP response. The coordinator MUST NOT buffer streaming
chunks — each is relayed as it arrives to preserve time-to-first-token
fidelity.

**FR-P14.1. Status-to-buyer-HTTP mapping for WS-tunneled responses.**
When a WS-tunneled provider sends `inference_response_end`, the
coordinator maps the `status` field to buyer-facing behavior:

| `inference_response_end.status` | Coordinator buyer-facing behavior |
|---|---|
| `"complete"` | Relay final response to buyer with HTTP 200 |
| `"cancelled"` | Close buyer connection cleanly (buyer already disconnected) |
| `"error_model_not_loaded"` | Return HTTP 503 to buyer; do NOT try next provider |
| `"error_context_exceeded"` | Return HTTP 413 to buyer |
| `"error_queue_full"` | Try next provider in candidates list (or wait in this provider's slot queue for its next completion, SPEC-006 §7.8); if none can take it, return the HTTP 429 capacity shed. The attempt row is an unbilled 503 |
| `"error_internal"` | Return HTTP 502 to buyer; do NOT try next provider |
| (no message received within `request_timeout_s`) | Return HTTP 504 to buyer |

**Provider-internal error messages MUST NOT appear in the buyer-facing
response body.** The coordinator uses generic error descriptions from
the standard OpenAI error envelope (§ 7.2). The `error` field in
`inference_response_end` is logged at the coordinator but not forwarded.

**`error_queue_full` is the only status that triggers re-routing.**
On receiving `error_queue_full`, the coordinator treats this provider
as temporarily full and continues iterating through the § 5 candidate
list. The refusal returns the refused seat to the coordinator count and
holds routing to this provider only until its next forwarded completion
(SPEC-006 §7.8). All other error statuses result in an immediate error response
to the buyer per FR-B7 (no silent retry in v1).

**FR-P15. Admission tier assignment.**
The coordinator recognizes four admission tiers:

| Tier | Source | Admission | Routing weight |
|---|---|---|---|
| Pinned | `config.providers[]` | Operator pre-approved | 1.0 |
| Trusted | durable rewards trust state (`provider_emission_state.trust_tier='trusted'`) plus matching bearer-authenticated provider identity plus live proof of a pre-existing durable admission identity key | Automatic after earned rewards trust; revoked on rewards demotion, bounded reconciliation sweep, or custody-transfer failure | 1.0 |
| Provisional | Unknown `provider_id` | Auto on hello, rate-limited | 0.3 (configurable) |
| Rejected | `rejected_providers` table | Never. WS close 4009. | N/A |

**FR-P16. Provisional admission rate limits.**
- Per-hour admission rate: max 10 new provisional providers per hour
  (sliding window). 11th → WS close 4008. Rationale: 10/hr allows
  ~240/day; at 40 KB per-connection state, 240 = ~9.6 MB on the
  3.8 GB Pearl VPS. Config:
  `admission.provisional_admission_rate_per_hour`.
- Total provisional pool size: max 100 simultaneous. 101st → WS close
  4007. Rationale: 100 × 40 KB = 4 MB. Config:
  `admission.provisional_pool_max`.
- Per-provisional-provider request quota: max 100 buyer requests per
  hour. Over quota → skip provider in routing (invisible to buyer).
  Rationale: 100 req/hr at ~2.5 s each = ~4 min active inference,
  ~7% utilization. Config:
  `admission.provisional_quota_per_hour`.
- Per-trusted-provider request quota: default unlimited
  (`admission.trusted_quota_per_hour: 0`) for providers that earned
  rewards trust via real receipts plus an independent criterion. A
  positive operator value MAY cap trusted providers with the same
  sliding-hour semantics. Rewards trust demotion MUST move live
  non-pinned sessions back to the provisional routing tier so this
  elevated quota is revoked. The coordinator MUST run bounded
  active-session reconciliation against the durable rewards trust store
  whenever DB-backed trusted admission lookup is enabled, under a
  sweep-wide deadline so a stalled trust store cannot make revocation
  latency scale with live provider count. DB-backed demotions still revoke
  live trusted quota if the rewards runner callback is unavailable; lookup
  errors fail closed to the provisional tier after the bounded failure
  window or immediately for sessions left unresolved by the sweep deadline.
  Trusted quota MUST fail closed to provisional unless the live session proves
  custody of the pre-existing durable admission identity key. Absence of revoked
  token history is not proof of custody. Reissuing a bearer through
  referral/self-service after revocation, first-time durable identity
  enrollment, generic migration exemption, or newly self-minted bearer is not
  sufficient by itself to inherit old rewards trust.
  Pinned providers remain unlimited and are not demoted by rewards trust
  changes.
- `malibu_emission.writer_dsn`, when present and successfully opened, is the
  durable rewards trust lookup source for trusted routing. This read-only
  trusted-routing bridge is intentionally independent of
  `malibu_emission.enabled`: operators may pause emissions while preserving
  already-earned routing trust. If the DB is absent, unreachable, or returns
  an error for a lookup, the affected non-pinned provider is treated as
  `provisional` until a successful trusted lookup occurs again.

**FR-P17. Provisional admission persistence.**
Provisional admissions are persisted to SQLite:

```sql
CREATE TABLE provisional_providers (
    provider_id TEXT PRIMARY KEY,
    first_seen_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
    last_seen_at TEXT NOT NULL,
    hostname TEXT,
    model_id TEXT,
    binary_version TEXT,
    total_requests_served INTEGER NOT NULL DEFAULT 0,
    total_tokens_served INTEGER NOT NULL DEFAULT 0,
    promoted_at TEXT DEFAULT NULL,
    notes TEXT DEFAULT NULL
);

CREATE TABLE rejected_providers (
    provider_id TEXT PRIMARY KEY,
    rejected_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
    reason TEXT,
    rejected_by TEXT NOT NULL DEFAULT 'operator'
);
```

On restart, providers with `last_seen_at` older than 30 days are not
pre-loaded (configurable: `admission.provisional_retention_days`).
`rejected_providers` is always loaded — bans are permanent until
operator removes the row.

**FR-P18. WS-tunneled cancellation propagation.**
When a buyer disconnects mid-stream for a WS-tunneled request, the
coordinator detects the broken connection within 1 second, sends
`cancel_request` (SPEC-001 v1.2 § 6.6) to the provider, and frees the
request slot on `inference_response_end` or after 10 seconds (whichever
first). The coordinator MUST NOT close the WebSocket or mark the
provider unhealthy due to a slow cancellation.

**FR-P18.1. Request ID lifecycle (coordinator-side).**
The coordinator maintains an active request_id map per provider WS
connection. The following rules are normative:

1. **Unknown request_id.** If the coordinator receives an
   `inference_response_chunk`, `inference_response_validation` or
   `inference_response_end` with a `request_id` it did not issue (or that
   has already been cleaned up), the coordinator MUST log at warn level
   and discard the frame. MUST NOT propagate to any buyer. MUST NOT close
   the WebSocket. Encrypted frames follow `SPEC-002-R010`.

2. **Duplicate active request_id.** The coordinator MUST NEVER reuse
   a `request_id` while the prior request with that ID is still
   in-flight. The UUID format of `request_id` makes accidental
   collision negligible.

3. **Cleanup.** The coordinator removes a `request_id` from its active
   map after receiving `inference_response_end` OR after
   `routing.request_timeout_s` expires (default 3600 s).

See also SPEC-001 v1.2.4 § 6.6 "Request ID lifecycle and error
handling" for the provider-side rules.

**FR-P19. WS-tunneled backpressure — coordinator write buffer.**
Bounded write buffer of 64 messages per provider WebSocket. If full,
return HTTP 503 to buyer. Do NOT block the buyer goroutine. Do NOT
mark provider degraded. Config: `ws.write_buffer_size`.

Rationale: 64 messages at ~100 KB avg = ~6.4 MB, within coordinator
memory budget. Buffer absorbs brief TCP congestion.

**FR-P20. WS-tunneled response timeout.**
Per outstanding `inference_request`, coordinator starts a timer of
`routing.request_timeout_s` (default 3600 s). On timeout: send
`cancel_request`, return HTTP 504 to buyer, free slot. The timeout counts
as a `relay-timeout-mid-inference` fault toward the **FR-P11a** circuit-breaker,
which (as of v1.2.0) is the single source of truth for timeout-driven
degradation and **supersedes** the former "3 consecutive timeouts → degraded"
rule.

**FR-P21. Tier visibility in /poolz.**
The `/poolz` response (FR-O2) gains `tier` (`"pinned"`, `"trusted"`, or
`"provisional"`) and `inference_path` (`"http_forwarding"` or
`"ws_tunneled"`) fields per provider entry.

### Provider rejection via WebSocket close codes

Because SPEC-001 § 6.5 does not define a coordinator-to-provider `nak`
direction, all coordinator-initiated rejections use standard WebSocket
application close codes (RFC 6455, range 4000–4999). The provider's
binary already handles WebSocket close per SPEC-001 FR-13.

| Close code | Name | Sent when | Reason text format |
|---|---|---|---|
| `4001` | `invalid_hello` | Required field missing or malformed | `"invalid_hello: <field>"` |
| `4002` | `unknown_provider_id` | `provider_id` not in coordinator config map | `"unknown_provider_id: <id>"` |
| `4003` | `tier_unsupported` | `tier != 1` | `"tier_unsupported: tier <n> not supported"` |
| `4004` | `version_unsupported` | `version != 1` | `"version_unsupported: protocol version <n>"` |
| `4005` | `invalid_token` | Token validation is required and bearer token is absent, malformed, invalid, revoked, or valid for a different `provider_id` | `"invalid_token"` |
| `4429` | `pool_full` | Coordinator at configured max provider count | `"pool_full"` |
| `4007` | `provisional_pool_full` | Provisional provider connects when provisional pool at capacity | `"provisional_pool_full: max <N> provisional providers reached"` |
| `4008` | `provisional_rate_limited` | Provisional admission rate exceeded | `"provisional_rate_limited: max <N> admissions per hour"` |
| `4009` | `banned` | Provider's `provider_id` in `rejected_providers` table | `"banned: provider <id> has been rejected by operator"` |

**v1.1 amendment — close code 4002 retired.** In v1.0.x, close code
4002 `unknown_provider_id` rejected any `provider_id` not in
`config.providers[]`. In v1.1, unknown `provider_id` values are
admitted as provisional (subject to rate limits) or rejected with 4009
if banned. Close code 4002 is no longer sent by v1.1+ coordinators.

**F-2 amendment (v1.1, from SPEC-003 v0.1 § 6.4).** The original F-2
("every provider_id must be in config.providers[]") is relaxed:
`config.providers[]` remains the mechanism for pinned tier admission.
Unknown `provider_id` values are accepted as provisional (subject to
rate limits in FR-P16) or rejected with 4009 if in the
`rejected_providers` table.

**F-4 — Dead provider WebSocket during in-flight inference MUST
fast-fail or fail over.** If a provider WebSocket transitions to dead
while a buyer request is in flight, the coordinator MUST detect the
condition within `routing.failover_timeout_s` for observed close/write
failures, or within `pool.heartbeat_miss_threshold_s` for silent
(half-open) sockets that stop producing inbound frames. The liveness
monitor MUST measure staleness from the last inbound frame of ANY type
(heartbeat OR in-flight inference response), not heartbeats alone: a
provider actively streaming a long single-slot generation is alive even
though it cannot emit heartbeats while its slot is busy, and MUST NOT be
closed for "missed" heartbeats. `pool.heartbeat_miss_threshold_s`
(default 90s) MUST be generous relative to `pool.heartbeat_interval_s`
and is independent of `routing.failover_timeout_s` (which governs
replacement selection, not liveness). It MUST then either reroute the request
once to a different ready provider running the same model when
`routing.failover_enabled` is true and such a provider has free slots,
or return HTTP 502 with error code `provider_disconnected` and the
request id in logs. For streaming responses, failover is allowed only
before HTTP status/body bytes are committed; after a chunk has been
emitted, dead-WS failure MUST mark the provider unavailable and
terminate the SSE stream with an error event whose code is
`provider_disconnected`. **(v1.4.0, issue #92):** "committed" is
defined as "the coordinator has observed a complete, well-formed
first OpenAI-compatible SSE event from the provider — a `data:` line
with a JSON object carrying either `choices[].delta` with at least
one of `content`, `role`, `refusal`, `reasoning`, `tool_calls`,
`function_call` (value-typed: strings non-empty, arrays/objects
non-empty), `choices[].message` (same allowlist), `choices[].finish_reason`
(non-empty string), OR a top-level `usage` object with non-negative
integer `completion_tokens` AND one of `prompt_tokens` / `total_tokens`,
all within `maxRequestLogUsageTokens`". Anything weaker — a 200 status
line without body, a single byte, an SSE comment-only event, a
`data: [DONE]` terminator-only event, metadata-only JSON, or an
arbitrary-key delta/message — is NOT committed; the coordinator MUST
return `wsForwardProviderDisconnected` and failover (subject to the
same `failover_enabled` + pin rules). The buyer-visible consequence
  is that streaming HTTP response headers wait for the first commit-worthy
  event and non-streaming headers wait for the buffered response to complete.
  Buyer clients MUST tolerate the configured phase budget: streaming pre-header
  work is bounded by the gateway admission/streaming-ceiling composition, and
  non-streaming work is bounded by the effective `non_stream_request_seconds`
  wall. That non-streaming wall MUST be strictly greater than coordinator
  `routing.request_timeout_s`, and gateway `coordinator_header_timeout_seconds` MUST cover
  max(`coordinator_admission_seconds`, effective `non_stream_request_seconds`).
  Explicit `X-MacProvider-Provider` and
`X-MacProvider-Session` pins MUST NOT fail over because the buyer
requested that provider/session. The buyer MUST receive one coherent
response or one clean OpenAI-compatible error envelope; the buyer MUST
NOT observe a hung connection waiting on the gateway timeout.

Codes are mnemonic (4000-range maps to "rejected") and the reason text
provides operator-visible detail. Provider binaries log the close code
and reason per SPEC-001 standard logging; no special parsing required.

**WS-close logging requirement (v1.1.3).** The coordinator MUST emit a
WARN-level log entry for every provider WebSocket close it initiates,
including the numeric close code (for example `4005`) and a short
human-readable reason string (for example `"invalid_token"`,
`"drain_complete"`, or `"heartbeat_timeout"`). This requirement exists
because silent close paths conceal production-breaking misconfiguration.
A coordinator-initiated close is, by definition, a decision the
coordinator made; it MUST be observable in the coordinator's own logs
without correlating against external proxy logs.

When known at close time, close logs SHOULD also include the provider's
`provider_id` and remote address. The v1.1.3 hotfix implementation logs
`close_code` and `reason`; passing provider and remote context into the
shared close helper is a follow-up hardening item, not required for
v1.1.3 spec conformance.

### Buyer-side

**FR-B1. /v1/models endpoint returns aggregated model list.**
`GET /v1/models` returns a JSON response listing all unique models
available across the provider pool. Each model appears once, regardless
of how many providers serve it. The response shape matches the OpenAI
models endpoint:

```json
{
  "object": "list",
  "data": [
    {
      "id": "mlx-community/Qwen2.5-7B-Instruct-4bit",
      "object": "model",
      "created": 1716768000,
      "owned_by": "macprovider",
      "provider_count": 2,
      "max_context_tokens": 50000,
      "total_slots": 4,
      "degraded": false
    },
    {
      "id": "mlx-community/Llama-3.2-3B-Instruct-4bit",
      "object": "model",
      "created": 1716768000,
      "owned_by": "macprovider",
      "provider_count": 1,
      "max_context_tokens": 20000,
      "total_slots": 1,
      "degraded": true
    }
  ]
}
```

The `provider_count`, `max_context_tokens` (maximum across providers
for that model), `total_slots` (sum across providers), and `degraded`
fields are non-standard extensions. Standard OpenAI clients will ignore
them.

A model is listed while at least one of its providers passes every
routing gate except free-slot capacity (v1.6.27): a provider with every
slot in flight, or in state `busy`, still lists its model, so clients that
build a model picker from this endpoint do not lose a model under load.
Admission, trust, Tier-2, BYOM, pool and conformance exclusions are not
capacity and still remove a provider. A request for a saturated model is
answered by routing (slot queue, 429 or 503), not by `/v1/models`.

A model is `degraded: true` if any of:

- all providers for this model are state `unavailable` or `draining`.
- fewer than 50% of registered providers for this model are in service.

A provider is **in service** (v1.6.35, `pool.Provider.InService`) when it is
routing-eligible, or when it passes every routing gate except capacity:
every slot is in flight, or a capacity hold (thermal pressure or an
`error_queue_full` refusal) blocks new routes while it keeps streaming. A
provider with no slots is not in service. `/poolz` reports it per row as
`in_service`. A model whose providers are all in service with no free slot
is not degraded: free capacity is not degradation.

Otherwise the model is `degraded: false`. SPEC-006 v0.3 gateway status
aggregation MUST use these same rules.

`created` is the coordinator's start time as a Unix timestamp.

If the pool is empty (no providers connected), the response is:
```json
{
  "object": "list",
  "data": []
}
```

This returns HTTP 200 with an empty list — not 503. The buyer should
check the list before sending requests.

**FR-B2. /v1/chat/completions (non-streaming).**
`POST /v1/chat/completions` with `stream: false` (or `stream` omitted)
accepts a standard OpenAI chat completion request per SPEC-001
section 6.2. The coordinator:
1. Validates the request schema (same validation as SPEC-001 section 6.2,
   steps 1-6).
2. Runs the routing algorithm (Section 5) to select a provider.
3. Optionally sends a preflight check to the selected provider (FR-P7).
4. Forwards the request as an HTTP POST to the provider's endpoint.
5. Receives the provider's JSON response.
6. Returns it to the buyer unmodified (the provider's response is
   already SPEC-001 section 6.2 compliant).

The coordinator adds two response headers:
- `X-MacProvider-Provider`: the stable `provider_id` of the provider
  that served the request (operator-meaningful identity).
- `X-MacProvider-Route`: the session `assigned_id` of the WebSocket
  session that served the request (for log correlation).

Full header list in § 7.2.

**FR-B3. /v1/chat/completions (streaming).**
`POST /v1/chat/completions` with `stream: true` returns an SSE stream.
The coordinator:
1. Validates and routes as in FR-B2.
2. Forwards the request to the provider with `stream: true`.
3. Receives the provider's SSE stream.
4. Relays each SSE event to the buyer in real-time (chunk-by-chunk
   passthrough).
5. Adds both `X-MacProvider-Provider` (stable provider_id) and
   `X-MacProvider-Route` (session assigned_id) response headers, same
   as FR-B2. See § 7.2 for full header list.

The coordinator does NOT buffer the entire stream — it relays each
`data: {...}` line as it arrives from the provider. This preserves
time-to-first-token fidelity.

**FR-B4. Route request to best provider.**
The coordinator selects a provider using the routing algorithm defined
in Section 5. If serving-capable providers exist but every one is full,
the coordinator returns the SPEC-006 §7.8 capacity shed: HTTP 429,
`code: no_provider_available`, `type: rate_limit_exceeded`,
`retryable: true`, `Retry-After: 1`, provided the request carries
`X-MacProvider-Capacity-Shed-429: 1`; otherwise it returns the HTTP 503
below (SPEC-006 §7.8 capacity status table). If no serving-capable
provider exists, the coordinator returns HTTP 503:
```json
{
  "error": {
    "message": "No provider available for model mlx-community/Qwen2.5-7B-Instruct-4bit",
    "type": "service_unavailable",
    "code": "no_provider_available"
  }
}
```

**FR-B5. Preflight check before forwarding context-heavy requests.**
See FR-P7. Invisible to the buyer (adds latency only). If preflight
fails and no fallback exists, buyer receives 503 with rejection reason.

**FR-B6. Forward SSE stream from provider to buyer transparently.**
The coordinator relays SSE events without modification:
- Sets `Content-Type: text/event-stream; charset=utf-8`.
- Sets `X-Accel-Buffering: no` and `Cache-Control: no-cache`.
- Flushes each SSE event immediately.
- Passes through `data: [DONE]` and closes.

If the provider disconnects mid-stream, the coordinator emits:
```
data: {"error":{"message":"Provider disconnected during streaming","type":"server_error","code":"provider_disconnected"}}

data: [DONE]

```
Then closes the buyer's response and logs the failure.

**FR-B7. Clean error on provider failure mid-request — no retry in v1.**
If the selected provider fails at any point (connection error, 502, 504,
mid-stream disconnect), the coordinator does NOT retry with a different
provider. The buyer receives:

- **Streaming requests** (response headers already sent): error SSE event
  emitted (see FR-B6), then `data: [DONE]` and stream close.
- **Non-streaming requests** (no response bytes sent yet): HTTP 502 with
  body
  ```json
  {"error":{"message":"Selected provider failed; buyer should retry","type":"upstream_error","code":"provider_failed"}}
  ```

The buyer (or coordinator-aware client) decides whether to retry. This
preserves idempotency, attribution, and clean debugging in v1.

Visible retry policies (e.g. coordinator-managed retry with explicit
`X-MacProvider-Retry` header) are deferred to SPEC-004 (smart router)
or SPEC-006 (public API), where buyer expectations differ.

**FR-B8. Return HTTP 503 with descriptive body if no provider available.**
See FR-B4 for the response shape. Additional 503 scenarios:
- All providers for the requested model are `busy`, `degraded`,
  `draining`, or `unavailable`.
- All providers rejected the preflight check.
- The requested model is not served by any provider.

**FR-B9. Log every buyer request.**
Every buyer request is logged to the `request_log` table in SQLite:

| Column | Type | Description |
|---|---|---|
| `id` | INTEGER PK | Auto-increment |
| `ts_utc` | TEXT | ISO 8601 timestamp |
| `request_id` | TEXT | Coordinator-internal request/billing id (NOT the inbound `X-Request-ID`). On the non-pinned retry path multiple `request_log` rows for one logical buyer request share this value; pinned-client retries get distinct values. |
| `external_request_id` | TEXT NULL | Inbound `X-Request-ID` header value. Shared across all `request_log` rows for one logical request and across the gateway's `usage_events.request_id` for the same logical request, enabling end-to-end billing reconciliation. NULL when the inbound request carried no `X-Request-ID`. (v1.4.2 R-2; formally documented here.) |
| `account_id` | TEXT NULL | (v1.5.0) Gateway account id propagated via `X-MacProvider-Account` on the gateway → coordinator forward. NULL on legacy rows and on direct legacy buyer calls without the header. The composite `(account_id, external_request_id)` is the reconciliation key joining to gateway `usage_events`; `external_request_id` alone is a logical join key only. |
| `model` | TEXT | Requested model. **Sanitized at the buyer-handler boundary (v1.5.1):** valid-UTF-8 only; C0 / DEL / C1 codepoints stripped via `sanitizeRequestLogText`. The same sanitizer applies to `error`, `pref_header`, `provider_header` below. |
| `provider_assigned_id` | TEXT | Pool ID of serving provider (null if 503) |
| `prompt_tokens` | INTEGER | From provider response usage (null if failed) |
| `completion_tokens` | INTEGER | From provider response usage (null if failed) |
| `total_tokens` | INTEGER | prompt + completion |
| `latency_ms` | REAL | Total wall time including routing |
| `routing_ms` | REAL | Time spent in routing + preflight |
| `queue_wait_ms` | REAL | Coordinator-side bounded slot queue wait for this attempt; 0 when no slot queue wait occurred |
| `ttft_ms` | REAL NULL | (v1.5.6) Provider dispatch completion to provider first byte for this attempt. NULL when no provider first byte was observed or the request did not reach provider execution. |
| `decode_ms` | REAL NULL | (v1.5.6) Provider first byte to provider completion for this attempt. NULL when the first byte or provider completion endpoint was not observed. |
| `status` | INTEGER | HTTP status returned to buyer |
| `stream` | INTEGER | 1 if streaming, 0 if not |
| `buyer_ip` | TEXT | Buyer's IP (for rate limiting in future) |
| `error` | TEXT | Error message if failed (null if success) |
| `error_code` | TEXT | SPEC-001 v1.2.4 status enum on failed responses (`error_model_not_loaded`, `error_context_exceeded`, `error_queue_full`, `error_internal`); NULL on success or non-SPEC-001 error paths |
| `pref_header` | TEXT | Value of X-MacProvider-Pref if present |
| `provider_header` | TEXT | Value of X-MacProvider-Provider if present |
| `retried` | INTEGER | Always 0 in v1 (no coordinator-managed retry). Column reserved for SPEC-004 / SPEC-006 retry policies. |
| `attempt_n` | INTEGER NULL | (v1.5.2) Zero-based monotonic attempt ordinal within the same `(account_id, request_id)` group under SQLite `IS` semantics. Populated at INSERT time by the writer via `COUNT(*) FROM request_log WHERE account_id IS ? AND request_id = ?` in the same transaction. NULL only on legacy rows written before v1.5.2 (or written during a v1.5.2 → v1.5.1 rollback window); SPEC-005 v0.3.3 read-side falls back to id-ASC derivation for NULL rows during the migration window. Backfilled by the operator subcommand `coordinator backfill-attempt-n`. |

Token counts are extracted from the provider's response `usage` field.
For streaming responses, they come from the usage chunk (SPEC-001 FR-7).
`ttft_ms` and `decode_ms` are written from coordinator-observed phase
timing only; they are not provider-reported fields and are not billing
formula inputs.

Each provider attempt for a given `request_id` MUST produce its own `request_log` row. The only uniqueness constraint is on (`id`). `request_id` MAY recur across rows when SPEC-004 retry logic produces multiple attempts within a single account. Note that `request_log.request_id` is coordinator-internal (server-minted UUID v4 per buyer request — see `requestIDForBuyerRequest()`); it is NOT the inbound `X-Request-ID` (which is persisted as `external_request_id`). The cross-account collision class motivating #211 lives on `external_request_id`, not on internal `request_id`. The `retried` column counts additional explicit-retry attempts beyond the first per SPEC-004 v0.3.1.

**Attempt ordinal (v1.5.2).** The canonical attempt ordinal within a single `(account_id, request_id)` group is `request_log.attempt_n` — a zero-based monotonic integer populated at INSERT time by the writer (`COUNT(*) FROM request_log WHERE account_id IS ? AND request_id = ?` in the same transaction; the single-writer pool cap from #21 / ARCH-3 makes this race-free). For legacy NULL-`attempt_n` rows (written pre-v1.5.2 or during a rollback window), the read-side falls back to id-ASC derivation within the same `(account_id, request_id)` group under SQLite `IS` clustering — the same arithmetic the writer would have produced, so backfilled and derivation-time ordinals are byte-identical. Account scoping is defense-in-depth so that if a UUID v4 collision or future schema change ever causes the same internal `request_id` to appear in rows from different accounts, each account's attempt sequence is computed within its own scope. This contract is load-bearing for SPEC-005 v0.3.3 multi-attempt attribution.

`request_id` MUST be indexed. Any service in the request path that fails to propagate `X-Request-ID` degrades cross-layer debuggability; new buyer/request log surfaces MUST include X-Request-ID propagation.

```sql
CREATE INDEX idx_request_log_ts_utc ON request_log(ts_utc);
CREATE INDEX idx_request_log_request_id_id ON request_log(request_id, id);
-- v1.4.2 R-2 (external_request_id) + v1.5.0 (account-scoped reconciliation):
CREATE INDEX idx_request_log_external_request_id ON request_log(external_request_id)
    WHERE external_request_id IS NOT NULL;
CREATE INDEX idx_request_log_account_external_request_id ON request_log(account_id, external_request_id)
    WHERE account_id IS NOT NULL AND external_request_id IS NOT NULL;
```

The `idx_request_log_ts_utc` index supports SPEC-005 v0.3 reconciliation scans (24h startup, 7d nightly, ad-hoc admin ranges) at 10K-provider scale. The composite `(request_id, id)` index supports the SPEC-005 § 8.2 attempt-ordinal fallback and SPEC-004 multi-attempt log queries. The partial-NULL `external_request_id` and `(account_id, external_request_id)` indexes support closing-the-books reconciliation joins to gateway `usage_events` and `audit_events` (whether run as out-of-process harnesses or via a future coordinator-hosted reconciliation endpoint).

Migration: existing deployments MUST apply `ALTER TABLE request_log ADD COLUMN error_code TEXT NULL`, `ALTER TABLE request_log ADD COLUMN external_request_id TEXT NULL` (v1.4.2 R-2), `ALTER TABLE request_log ADD COLUMN account_id TEXT NULL` (v1.5.0), `ALTER TABLE request_log ADD COLUMN attempt_n INTEGER NULL` (v1.5.2), `ALTER TABLE request_log ADD COLUMN queue_wait_ms REAL NOT NULL DEFAULT 0` (v1.5.3), `ALTER TABLE request_log ADD COLUMN ttft_ms REAL NULL` (v1.5.6), and `ALTER TABLE request_log ADD COLUMN decode_ms REAL NULL` (v1.5.6), and create the four indexes above. The two partial-NULL reconciliation indexes are built via `coordinator migrate-indexes`, NOT from daemon startup. The `attempt_n`, `ttft_ms`, and `decode_ms` columns require no index (they are per-row attributes, not join keys); the operator backfill subcommand `coordinator backfill-attempt-n` populates legacy NULL `attempt_n` rows once per deployment. Legacy `ttft_ms` / `decode_ms` rows remain NULL.

**Per-key migration-state machine (v1.5.1).** Because ALTER TABLE migrations run at daemon startup but the partial-NULL composite indexes are built only by the operator subcommand `coordinator migrate-indexes`, each composite reconciliation key on `request_log` has its OWN three-state migration:

| State | Column(s) | Index | Meaning |
|---|---|---|---|
| `legacy` | absent | n/a | pre-migration; exact composite-key reconciliation unavailable |
| `unindexed` | present | absent | rollout incomplete; exact reconciliation **available** but unindexed |
| `indexed` | present | present | steady-state |

The state machine is PER-KEY because v1.4.2 R-2 (`external_request_id`) and v1.5.0 (`account_external_request_id`) added their composite indexes at different points in time; the same deployment may be at different states on each. The aggregate `migration_state` across all keys is `legacy` if ANY key is legacy; `indexed` only if EVERY key is indexed; `unindexed` otherwise. **`unindexed` is NOT legacy** — exact composite-key reconciliation is available but unindexed (full-scan), and reconciliation tooling MUST distinguish it. Reconciliation tooling MUST introspect BOTH `PRAGMA table_info(request_log)` (column presence) AND `sqlite_master` (index presence) per key. The canonical state vocabulary is `"legacy" | "unindexed" | "indexed"` — tooling MUST emit these literal strings.

**Machine-readable state surface (v1.5.1).** The coordinator exposes per-key migration state via `coordinator migrate-indexes --check --format json` (a read-only sibling of the existing build path), backed by `requestlog.Store.MigrationState`. JSON shape:

```json
{
  "migration_state": "unindexed",
  "keys": [
    { "key": "external_request_id", "column_names": ["external_request_id"], "columns_present": true, "index_name": "idx_request_log_external_request_id", "index_present": false, "state": "unindexed" },
    { "key": "account_external_request_id", "column_names": ["account_id", "external_request_id"], "columns_present": true, "index_name": "idx_request_log_account_external_request_id", "index_present": false, "state": "unindexed" }
  ]
}
```

**State `unindexed` operational binding (v1.5.1).** **Scope is defined by data-surface contract, not process placement:**

- **In scope (MUST fail closed on state `unindexed`/`legacy`):** any reconciliation surface that performs **closing-the-books joins** between coordinator `request_log` and gateway `usage_events` / `audit_events` by the composite reconciliation key — the SPEC-005 v0.3+ closing-the-books contract. This includes both out-of-process harnesses (e.g. nightly reconciler, issue #226 harness) AND any future coordinator-hosted endpoint that exposes the same join (e.g. a hypothetical `/admin/explorer/reconcile` returning cross-table joined rows for external auditors).
- **Out of scope (MUST NOT fail closed during the `unindexed` rollout window):** coordinator's own in-process AttemptN derivation paths — `internal/billing/hotpath.go`, `internal/billing/recovery.go`, `internal/billing/endpoints.go` `/admin/ledger/reconcile`. These derive attempt ordinals via SQLite `IS` clustering on `(account_id, request_id)` over a single table (`request_log`); they do NOT join gateway tables. They are correct (just unindexed-slow) under state `unindexed`, and the daemon-startup `legacy → unindexed` rollout window is by design a transient state the daemon serves traffic in.

In-scope tooling MUST fail closed when it observes state `unindexed` (or `legacy`) for a composite key it depends on, until the operator runs `coordinator migrate-indexes`. Tooling MAY support an explicit `--allow-unindexed-scan` override (bounded by row-count or wall-clock budget) for fixture, dev, or one-shot recovery use; the override MUST NOT be the default. Silently falling back to fuzzy match under state `unindexed` is a SPEC violation — it conflates with state `legacy` and hides an operator-action gap.

**Expected operator workflow.** Daemon startup applies ALTER TABLE migrations (`legacy → unindexed`), then operator runs `coordinator migrate-indexes` (`unindexed → indexed`). The `migrate-indexes` subcommand also calls `requestlog.OpenStore` and so applies any pending ALTER TABLE migrations itself before building indexes; running it against a `legacy` DB takes the schema directly to `indexed` in one invocation.

**Deploy ordering (v1.5.0).** Coordinator MUST be deployed first; it accepts and persists `X-MacProvider-Account` whether or not the gateway sends it. Gateway then deploys with the unconditional header. Auditor tooling MUST detect the boundary at row granularity (not schema granularity): rows with NULL `account_id` are either (a) pre-v1.5.0-coordinator rows, (b) v1.5.0-coordinator rows from a pre-v0.9.1 gateway, or (c) v1.5.0-coordinator rows written during a v1.4.x rollback window where the column existed but the writer didn't populate it. In all three cases the join MUST fall back to the prior `external_request_id`-only key and accept the documented ambiguity. Tooling MUST NOT use `PRAGMA table_info(request_log)` column-presence as a switch — that would misclassify rollback-window rows as scoped-ready. Use `account_id IS NOT NULL` as the per-row gate instead.

**Money-path: AttemptN read-side discipline (v1.5.2; supersedes v1.5.0 derivation rule).** `internal/billing/hotpath.go`, `internal/billing/recovery.go`, and `internal/billing/endpoints.go` admin-reconcile MUST read `request_log.attempt_n` (SPEC-002 v1.5.2 monotonic ordinal, populated at INSERT time) when non-NULL. For legacy NULL-`attempt_n` rows (pre-v1.5.2 OR rollback window), the read-side falls back to the v1.5.0 COUNT-based derivation over `request_log` rows sharing the same `(account_id, request_id)` group — same arithmetic the writer would have persisted, so backfilled and derivation-time ordinals are byte-identical. **Note on identity:** `request_log.request_id` is the coordinator-internal billing id (server-minted UUID v4 per buyer request — see `requestIDForBuyerRequest()`), NOT the inbound `X-Request-ID` (which is persisted as `external_request_id`). The buyer-supplied collision class motivating #211 lives on `external_request_id` and is fully addressed by the composite `(account_id, external_request_id)` reconciliation key; it does NOT naturally manifest as collisions on internal `request_id`. Account-scoping the AttemptN derivation (whether persisted at INSERT time under v1.5.2 OR computed at read time under the v1.5.0 fallback) by `(account_id, request_id)` using SQLite `IS` semantics is defense-in-depth — it ensures that if a UUID v4 collision, a misconfigured retry path, or any future schema-level change ever causes the same internal `request_id` to appear in `request_log` rows belonging to different accounts, each account's first attempt is correctly counted within its own scope. All three sites MUST use identical `IS` semantics so the same row gets the same `AttemptN` regardless of which path scans it. The pre-v1.5.0 same-account multi-attempt grouping (legacy NULL-`account_id` rows cluster among themselves) is preserved exactly. **Quarantine class (v0.3.3): only `attempt_n=1` with `retried=0` is quarantined — see SPEC-005 v0.3.3 §15.2; the v0.3.1 "row 3+ MUST quarantine" rule is satisfied in both the persisted and fallback paths.**

### Routing logic

**FR-R1. Default selection: model match, utilization-favoring.**
The default routing algorithm selects a provider whose `model_id`
matches the request's `model` field exactly. If multiple providers
serve the same model, the coordinator prefers the one with the lowest
positive `slots_free` (utilization-favoring). This concentrates load on
fewer providers, leaving others fully idle for sleep/power savings.

Full algorithm in Section 5.

**FR-R2. Capacity preference via buyer header.**
The buyer can hint routing preference via the `X-MacProvider-Pref`
request header:

| Value | Meaning | Selection effect |
|---|---|---|
| `fast` | Maximize throughput | Prefer highest `throughput_tps_estimate`, then the SPEC-002-R005 routed-throughput reorder |
| `accurate` | Maximize model quality | Prefer highest `model_params_b` |
| (absent) | Default | Utilization-favoring (FR-R1) |

Unknown values are silently ignored (treated as absent).

**`throughput_tps_estimate` semantics (v1.6.8).** Every comparison of this
field (the `routing.min_provider_throughput_tps` exclusion floor, `fast`
ordering above, and the default-mode tie-break) treats it as one cross-runtime
quantity: the completion tokens of a short fixed startup generation (SPEC-001
FR-17: at most 8 tokens, one fixed prompt, temperature 0) divided by the total
elapsed time of that request, prefill, first token and decode included. The
signed CLI measures it once at `serve` startup with the same formula for a
native MLX runtime and for every loopback runtime (SPEC-001 FR-20; a loopback
count is the minimum of the upstream's own count and the trusted
pinned-tokenizer recount when a tokenizer binding is expected, with either
missing or over-budget count failing closed. GGUF without a signed sibling
binding uses bounded upstream count alone for this advisory estimate; an
expected but unavailable tokenizer never triggers fallback).
It is 0 when unmeasured (probe failed, did not run, or an autotune candidate),
which sits below any positive floor. It is a provider-reported startup value,
not a sustained decode benchmark, and not a billed or attested quantity.

**Routed throughput (v1.6.31).** The floor compares routed throughput
(SPEC-002-R005). The objective sorts (`fast`, the `accurate` and default-mode
tie-breaks, SPEC-004 `balanced`) still compare this estimate; SPEC-002-R005
then reorders only decode-fresh candidates among their own positions by
routed throughput. Routed throughput equals the estimate for a provider
without fresh measured decode, so a coordinator with no evidence compares
exactly the quantity above.

**FR-R3. Provider pinning via buyer header.**
The buyer can pin to a specific provider via
`X-MacProvider-Provider: <provider_id>`. **The header value is the
stable `provider_id`** (the identifier the provider sends in `hello`,
matched by the coordinator's static config map). This is the
operator-meaningful identity that survives reconnects.

If a buyer needs to pin a specific WebSocket session for short-lived
debugging (e.g. "this exact instance, this run"), they may send
`X-MacProvider-Session: <assigned_id>` instead. The coordinator
resolves session ID to the current pool entry; if the session has ended,
returns 503 with `code: "session_ended"`.

If `X-MacProvider-Provider` is sent and the named provider is in the
pool in `ready` or `busy` state with `slots_free > 0` and no capacity
safety hold, the coordinator routes to
it directly (bypassing the selection algorithm). If the pinned provider
is unavailable, the coordinator returns 503 (does NOT fall back — the
buyer explicitly requested this one).

If both headers are sent, `X-MacProvider-Session` takes precedence (more
specific). `/poolz` shows both `provider_id` and `assigned_id` for each
entry.

**FR-R4. Pool filtering: serving providers with free slots.**
Before running the selection algorithm, the coordinator filters the pool
to only include providers where:
- `state` is `ready` or `busy`, with no explicit thermal or queue-full hold
- `slots_free > 0`
- `model_id` matches the request's `model` field

**FR-R5. Context length check.**
The coordinator estimates the request's token count (the SPEC-006 §7.2.1
context-fit estimate, v1.6.17) and excludes providers whose `max_context_tokens` is less
than the estimated count. For requests where `estimated_tokens > 4096`,
the authoritative check is the preflight (FR-P7) — but the coordinator
pre-filters to avoid sending preflights to providers that will
obviously reject.

**FR-R6. Tier scope check.**
In v1, all providers are Tier 1 and all buyers are Tier 1. This check
is a no-op but exists as a hook point: in Tier 2, the coordinator would
match buyer trust requirements to provider attestation levels.

### Operations

**FR-O1. /healthz endpoint.**
`GET /healthz` returns coordinator self-health:

```json
{
  "status": "ok",
  "uptime_s": 3600,
  "pool_size": 3,
  "pool_ready": 2,
  "pool_busy": 0,
  "pool_degraded": 1,
  "pool_draining": 0,
  "pool_unavailable": 0,
  "requests_total": 1420,
  "requests_active": 2,
  "version": "0.1.0"
}
```

`pool_busy` counts providers in state `busy` that are in service (FR-B1);
`pool_degraded` counts providers in state `degraded` and busy providers that
are not in service, such as a compute-integrity suspension (v1.6.35).

Returns HTTP 200 if the coordinator is running. Returns HTTP 503 if
the coordinator is draining (SIGTERM received).

No authentication required — intended for VPS-side monitoring
(systemd, uptime checks).

The response also carries `recommended_binary_version` (the configured
`latest_binary_version`) and, when a floor is configured,
`required_binary_version`. `recommended_binary_version` is not only a
monitoring value: it is the release a provider Mac without GitHub installs or
updates to. Its contract is owned by SPEC-003-R004 (`release-mirror`): it
MUST stay unauthenticated, ungated, and equal to `latest_binary_version`.

**FR-O2. /poolz endpoint (operator-only, auth-gated).**
`GET /poolz` returns the full pool state, including per-provider
details. Requires an operator API key in the `Authorization` header
(`Bearer <operator-key>`). The operator key is configured in the
coordinator's config file (not the same as provider tokens).

Response:
```json
{
  "pool": [
    {
      "assigned_id": "abc-123",
      "provider_id": "uuid-of-mac",
      "hostname": "Johns-MacBook-Pro.local",
      "model_id": "mlx-community/Qwen2.5-7B-Instruct-4bit",
      "model_params_b": 7.0,
      "ram_gb": 16,
      "state": "ready",
      "slots_free": 1,
      "slots_total": 2,
      "max_context_tokens": 50000,
      "throughput_tps_estimate": 19.8,
      "last_heartbeat_at": "2026-05-27T14:30:00Z",
      "connected_at": "2026-05-27T12:00:00Z",
      "binary_version": "0.1.0",
      "endpoint_url": "https://m4.malibu.tech",
      "auth_state": "bearer_validated",
      "routing_eligible": true,
      "serving_eligible": true,
      "in_service": true,
      "receipt_pubkey": "<base64-32-byte-ed25519>" | null,
      "receipt_pubkey_prev": null | {
        "pubkey": "<base64-32-byte-ed25519>",
        "rotated_at": "2026-06-22T12:00:00Z",
        "expires_at": "2026-06-29T12:00:00Z"
      }
    }
  ],
  "summary": {
    "total_providers": 2,
    "ready": 2,
    "in_service": 2,
    "draining": 0,
    "unavailable": 0,
    "total_slots": 4,
    "free_slots": 3,
    "models": ["mlx-community/Qwen2.5-7B-Instruct-4bit"],
    "by_model": {
      "mlx-community/Qwen2.5-7B-Instruct-4bit": {
        "providers": 2,
        "ready": 2,
        "slots_free_total": 3,
        "slots_total": 4
      }
    }
  }
}
```

**Measured throughput fields (v1.6.31).** Each `pool` row also carries
`measured_decode_tps` (the SPEC-002-R005 decode average for the row's
provider and served model, `null` without a decode sample in the last 15
minutes), `measured_decode_samples` (integer, 0 without a record),
`measured_decode_age_s` (seconds since the last decode sample, `null`
without one), `routed_throughput_tps` (the routed throughput the floor compares and the
decode-fresh reorder uses) and `routed_throughput_source` (`measured` when the decode
signal is fresh, else `reported`). `routing_eligible` applies the floor to
`routed_throughput_tps`. Each `summary.by_binary_version` segment gains
`measured_decode_tps_samples` (rows with a fresh decode signal) and
`measured_decode_tps_avg` (their mean decode average, `null` when none) next
to `reported_tps_estimate_samples` and `reported_tps_estimate_avg`. The
operator-token explorer provider rows carry the same five row fields next to
`throughput_tps_estimate`. These are
per-provider aggregates of the coordinator's own measurements; no request,
buyer or prompt data appears.

The `summary` block is the raw coordinator/operator summary; per the SPEC-002 v1.4.1 aggregation rule below, the SPEC-006 gateway derives buyer-facing `/v1/status` counters from the detailed `pool` array (applying the `auth_state == "bearerless_duplicate"` exclusion) when those rows are present, and MAY fall back to `summary` only when the coordinator omitted the detailed `pool` array entirely. The detailed `pool` array is operator-only and MUST NOT be exposed to buyers by the gateway.

SPEC-002 v1.4.1 documents the optional `auth_state` field shown above
(SPEC-003 FR-C9.4 absorption — base enum from v0.8.3, `mint_failed`
reserved by v0.8.4, emitted by the coordinator via embedded
`pool.Provider.AuthState`). Enum values are `bearer_validated`
(connect carried a matching Bearer header), `self_minted` (FR-C9.1
fresh provisional mint, cleartext returned in the ack frame),
`bearerless_duplicate` (tokenless connect for a provider_id that
already has an unrevoked token row — admitted for operator visibility
but non-routable per FR-C9.4), and the reserved `mint_failed` value
(FR-C9.1 mint attempted but the DB write failed with a non-constraint
error; today the connect is closed with `CloseInvalidToken` before
session registration so this value does NOT currently surface on
registered `/poolz` rows — issue #82 item 2 may change that). The
field is `omitempty`; absent / empty preserves pre-v0.8.3 behavior
(routable, billable).

**Aggregation rule for buyer-facing consumers (normative).**
Downstream `/poolz` consumers that derive buyer-facing capacity
(SPEC-006 gateway `/v1/status`) MUST exclude rows with `auth_state ==
"bearerless_duplicate"` from EVERY counter they expose:
- top-level `Pool.TotalProviders` and top-level `Pool.Ready`,
- per-model `ProviderCount`, per-model `ReadyProviderCount`,
- per-model slot totals (`TotalSlots`, `SlotsFree`),
- per-model availability flags,
- per-model `supported_models` unions.
Counting bearerless rows on the buyer surface would over-promise
capacity the coordinator will refuse to route.

Operator-facing `/poolz` output is not subject to this rule: the raw
`pool` array still surfaces ALL admitted sessions (including
bearerless duplicates), and the coordinator-emitted `summary` block
still counts them in `total_providers` — operator visibility into
WHY a session is non-routable depends on it. Buyer-facing aggregators
applying the rule above MUST NOT fall back to the coordinator
`summary` block to repopulate counters that have been excluded; the
summary includes bearerless rows in `total_providers` (it is
`len(providers)` on the coordinator side), so using it as a fallback
after filtering would silently reintroduce the excluded capacity.
The gateway implementation lives at
`phase5-gateway/internal/router/server.go` `aggregateStatus`; its
summary fallback gates on `len(poolz.Pool) == 0`, not on
`out.Pool.TotalProviders == 0` after filtering.

SPEC-006 (buyer-facing gateway) currently describes `/v1/status`
without this exclusion — a SPEC-006 amendment carrying the pointer
to this rule is deferred to issue #82 closure.

SPEC-015 v0.1.3 adds the two receipt fields shown above as the SPEC-002
v1.4 absorption. `receipt_pubkey` is `null` when the provider did not
publish SPEC-001 v1.6 `auth_request.provider_receipt_public_key`;
otherwise it is the provider's current standard padded base64 32-byte
ed25519 receipt public key. `receipt_pubkey_prev` is `null` outside the
SPEC-015 rotation grace window; during that window it carries the prior
pubkey plus coordinator UTC timestamps `rotated_at` and `expires_at`.
Both fields are additive to the provider row and consumers MUST tolerate
their absence when reading pre-v1.4 coordinator responses.

Returns HTTP 401 if the operator key is missing or invalid.

**FR-O3. SIGTERM gracefully drains in-flight buyer requests.**
On SIGTERM: stop accepting new connections, send `drain` to all
providers (FR-P9), wait for in-flight requests (up to 30s configurable
timeout), force-close remaining with 503, close all WebSockets, perform only
bounded final SQLite maintenance, exit 0. On SIGINT, same with 5s timeout.

**FR-O4. Provider auth token CLI.**
The coordinator ships with a `coordinator-cli` tool:

- `issue-token --provider-id <provider_id> --provider-name "Name"` —
  generates 32-byte random token (64 hex chars), stores SHA-256 hash
  and authorized `provider_id` in SQLite, prints plaintext once (not
  recoverable).
- `revoke-token --token-prefix <prefix>` — sets `revoked_at` on
  matching token. Provider disconnected on next reconnection attempt.
- `list-tokens` — shows ID, prefix, provider ID, name, created,
  revoked status.

Token storage schema: see Section 7.3.

**FR-O5. Persist durable state to SQLite.**
SQLite (WAL mode) persists, across coordinator restarts, in the primary
coordinator database and the dedicated append-only route-snapshot journal:
- `provider_tokens` (auth tokens; restored on restart)
- `request_log` (billing/attribution; append-only ledger)
- route-time verification snapshots (journaled before dispatch and
  materialized into the primary money database)
- compact settlement attempt-output events committed atomically with provider
  credits and materialized into the settlement evidence projection
- `pool_snapshots` (periodic debug history, every 5 min — **debugging
  only, not restored on restart**)

**Live pool routing state is in-memory only.** On coordinator restart,
the pool table is empty. Providers reconnect automatically (SPEC-001
FR-13 exponential backoff) and re-establish state via fresh hello +
heartbeats. This means a coordinator restart causes ~30s of buyer-facing
503s while providers reconnect, which is acceptable for v1 single-
instance deployment. The `pool_snapshots` table exists only to help an
operator debug "what did the pool look like 5 min before crash."

SQLite files governed by this requirement are `coordinator.db` (configurable
via `--db-path`) and its dedicated route-snapshot journal. Each of these two
physical WAL files MUST have exactly one coordinator-owned checkpoint worker
on a connection separate from its writer pool. Their writer handles MUST
disable SQLite automatic checkpointing. A checkpoint worker MUST make bounded
PASSIVE progress while traffic is active, MAY truncate only after the
configured idle condition, and MUST leave a failed or timed-out WAL for a later
retry. Daily backup covers both files. Isolated audit and provider-event stores
are outside this money-path WAL ownership requirement.

The route-snapshot materializer MUST cap each invocation by both rows per batch
and batches per invocation. Receipt-audit delivery MUST be paced in small
batches with configured capacity above the admitted receipt-event arrival rate;
it MUST NOT require buyer idleness to run. Backlog depth and oldest age MUST be
exact when the stats sample succeeds. A failed or timed-out stats sample MUST
retain the last successful values and mark them stale with their sample age.
Pending-order and drained-retention scans MUST use dedicated indexes whose
query plans are regression-tested.

The compact journal MUST persist hashes, range and terminal metadata, canonical
usage, and materialization state only; it MUST NOT persist raw provider output
content. The attempt-output materializer MUST use the journal's indexed pending keyset,
cap every invocation by rows and deadline, and remain continuously scheduled
independently of buyer idleness. A receipt or missing-receipt adjudication MUST
first attempt to materialize its matching journal row. A present durable row
that is temporarily blocked from projection MUST be deferred, never classified
as absent evidence. Immutable projection conflicts MUST remain retained and
observable for operator resolution. Materialized non-poison rows MUST be
removed only by an indexed, deadline- and row-bounded retention pass after the
configured audit retention window; pending and poison rows MUST never be
selected by that pass.

(Scope item in § 2 "SQLite persistence for provider auth, request log,
pool state" should be read as: auth + log persisted across restarts;
pool snapshots stored for debugging only.)

---

## 5. Routing algorithm

The routing algorithm runs for every buyer request to
`/v1/chat/completions`. It selects the best provider from the pool.

### Pseudocode

```
function route(request, pool, headers) -> provider | error:
    model = request.model
    estimated_tokens = estimate_tokens(request.messages)

    # v1.1.1 helper: case-insensitive model match (D9 fix)
    function model_id_equal(a: string, b: string) -> bool:
        return casefold(a) == casefold(b)
    # Canonical casing preserved in /poolz and /v1/models for display.

    # Step 1: Provider pinning (X-MacProvider-Session takes precedence)
    if headers["X-MacProvider-Session"] is set:
        provider = pool.get_by_assigned_id(headers["X-MacProvider-Session"])
        if provider is nil:
            return error(503, "code=session_ended")
    elif headers["X-MacProvider-Provider"] is set:
        provider = pool.get_by_provider_id(headers["X-MacProvider-Provider"])
        if provider is nil:
            return error(503, "Pinned provider not in pool")
    if provider is set:
        if provider.state not in ("ready", "busy") or provider.slots_free <= 0 or provider.capacity_safety_hold:
            return error(503, "Pinned provider not available")
        if not model_id_equal(provider.model_id, model):
            return error(404, "Pinned provider serves different model")
        # v1.5.7: check any metered routing quota even for pinned-by-header requests
        if not check_metered_request_quota(provider):
            return error(429, "Pinned metered provider is over request quota")
        return provider

    # Step 2: Filter candidates
    candidates = []
    queue_candidates = []
    for p in pool:
        if not model_id_equal(p.model_id, model):
            continue
        if p.state not in ("ready", "busy"):
            continue
        if p.slots_free <= 0 or p.capacity_safety_hold:
            if p.slots_total > 0 and p.max_context_tokens >= estimated_tokens:
                queue_candidates.append(p)
            continue
        if p.max_context_tokens < estimated_tokens:
            continue
        candidates.append(p)

    # Step 2.3: Provisional request quota check (v1.1.1)
    function check_provisional_quota(provider) -> bool:
        if provider.tier == "pinned":
            return true  # pinned providers have no request quota
        quota = COUNT(requests where provider_id == provider.id
                      AND ts > now() - 1 hour)
        if provider.tier == "trusted":
            if admission.trusted_quota_per_hour == 0:
                return true
            return quota < admission.trusted_quota_per_hour
        return quota < admission.provisional_quota_per_hour  # default 100

    pre_quota_candidates = candidates
    quota_blocked_candidates = [c for c in pre_quota_candidates
                                if not check_provisional_quota(c)]
    candidates = [c for c in pre_quota_candidates
                  if check_provisional_quota(c)]
    queue_candidates = [c for c in queue_candidates
                        if check_provisional_quota(c)]

    if len(candidates) == 0 and len(queue_candidates) > 0:
        provider = wait_in_bounded_slot_queue(queue_candidates,
                                             max_pending_per_provider=4,
                                             deadline_ms=750)
        if provider is not nil:
            return provider

    if len(candidates) == 0:
        if len(quota_blocked_candidates) > 0 and len(pre_quota_candidates) == len(quota_blocked_candidates):
            # All otherwise-eligible candidates are quota-blocked
            return error(429, code="provisional_quota_exceeded",
                         headers={"Retry-After": "3600"})
        else:
            # No eligible candidates for other reasons
            return error(503, "No provider available for model " + model)

    # Step 2.5: Apply admission-tier weight (v1.1)
    for candidate in candidates:
        candidate.effective_throughput = candidate.throughput_tps_estimate * tier_weight(candidate.tier)
    # where tier_weight(pinned/trusted) = 1.0,
    # tier_weight(provisional) = 0.3 (configurable)

    # Step 3: Apply buyer preference
    pref = headers.get("X-MacProvider-Pref", "")

    if pref == "fast":
        # Sort by throughput descending, break ties by slots_free ascending
        sort(candidates, key=(-effective_throughput, slots_free))
    elif pref == "accurate":
        # Sort by model_params_b descending, break ties by slots_free ascending
        sort(candidates, key=(-model_params_b, slots_free))
    else:
        # Default: utilization-favoring
        # Prefer lowest positive slots_free (concentrate load)
        # Break ties by throughput descending
        sort(candidates, key=(slots_free, -effective_throughput))

    # Step 3.5 (v1.6.31): SPEC-002-R005 routed-throughput reorder of the
    # decode-fresh candidates among their own positions, within equal
    # non-throughput keys; no-op with zero or one decode-fresh candidate

    # Step 4: Select and preflight
    for provider in candidates:
        if estimated_tokens > 4096:
            ack = send_preflight(provider, request_id, estimated_tokens)
            if ack is nil:
                # Timeout — skip this provider for this request
                continue
            if not ack.accepted:
                # Provider rejected — skip
                continue
        return provider

    # All candidates failed preflight
    return error(503, "All providers rejected the request")
```

### Selection order detail

1. **Provider pinning** takes absolute precedence. If the buyer
   requests a specific provider, no other provider is considered. This
   enables A/B testing and debugging.

2. Model match is **case-insensitive** string comparison on `model_id` (v1.1 amendment, per D9). The canonical form (as sent by the provider in hello) is preserved in storage and returned in `GET /v1/models`. No fuzzy
   matching, no aliases in v1. The model ID is the HuggingFace
   identifier (e.g., `mlx-community/Qwen2.5-7B-Instruct-4bit`).

3. **State + capacity filter** removes any provider that cannot serve
   the request right now. `ready` or `busy` providers with `slots_free > 0`,
   no explicit capacity safety hold, and sufficient `max_context_tokens` are
   immediate candidates. For non-pinned requests, a serving provider with `slots_free == 0`,
   `slots_total > 0`, and sufficient `max_context_tokens` MAY enter the
   bounded coordinator-side slot queue described below.

4. **Buyer preference** changes the sort order but not the filter.
   All three sort strategies produce a total order — no random
   selection, fully deterministic for a given pool snapshot.

5. **Preflight** is the final gate. It only runs for estimated-large
   requests. The provider's own token counting is authoritative. If
   the first candidate rejects the preflight, the algorithm tries the
   next candidate in sorted order.

### Tie-breaking

- **Default mode (utilization-favoring):** If two providers have the
  same `slots_free`, the one with higher `throughput_tps_estimate`
  (the cross-runtime startup quantity defined under FR-R2) wins. If
  still tied, the one that connected earlier (`connected_at`)
  wins (stable sort).

- **Fast mode:** If two providers have the same
  `throughput_tps_estimate`, the one with fewer `slots_free` wins
  (pack load). If still tied, `connected_at`.

- **Accurate mode:** If two providers have the same `model_params_b`,
  the one with fewer `slots_free` wins. If still tied, `connected_at`.

**Operator-visible behavior under equal metrics (v1.0.4 clarification,
Finding F-1).** Because all tiebreaks ultimately fall back to
`connected_at` and the sort is stable, when two providers advertise
identical primary metrics in steady state, **all traffic deterministically
routes to whichever provider connected first**. This is by design — slot
counts are decremented only on heartbeat tick, not on dispatch, so
sub-heartbeat-interval bursts do not cause metric drift between
equivalent providers. Operators running pools of N≥2 identical providers
should expect skewed utilization until at least one provider's metrics
diverge (different `model_id`, different `throughput_tps_estimate` from
real traffic, or one being marked `degraded`/`draining`). Operators who
want active load distribution across equivalent providers should set
different `model_id` aliases or use `/admin/blacklist` to drain providers
in rotation. A future SPEC-004 (smart router) may introduce a randomized
tiebreak with tolerance ε on metric equality; v1.0.4 explicitly does NOT
randomize, to preserve reproducibility of routing decisions in audit
logs.

### Token estimation heuristic

The coordinator does NOT have access to the model's tokenizer (it does
not load models). Since v1.6.17 it uses the SPEC-006 §7.2.1 context-fit
(central) estimate: a character-class-weighted count over the decoded JSON
text of the request body, calibrated to stay at or below the tokenizer count on
realistic text. The earlier `total_bytes / 4` heuristic over-counted Cyrillic,
CJK and indented code and excluded providers that could serve the prompt. The
provider's preflight check uses the real tokenizer and is authoritative. The coordinator's estimate is
only used for:
1. Pre-filtering providers by `max_context_tokens` (avoid obvious
   mismatches).
2. Deciding whether to send a preflight (skip for < 4096 estimated).

---

## 6. Non-functional requirements

**NFR-1. Coordinator overhead.**
The coordinator adds less than 50ms of latency to routed requests,
measured as the time between receiving the buyer's HTTP request and
sending the first byte to the provider's HTTP endpoint (excluding
preflight). This covers request validation, routing, and connection
setup. Preflight adds its own latency (up to 5s timeout, typically
<100ms on a healthy provider).

**NFR-2. Availability.**
Single-instance deployment in v1. No HA, no failover. If the
coordinator process crashes, providers reconnect automatically when it
restarts (SPEC-001 FR-13 exponential backoff). Buyer requests fail with
connection errors during downtime. HA is deferred to SPEC-002.next.

**NFR-3. Storage.**
SQLite in WAL mode. The coordinator uses a primary database and a dedicated
append-only route-snapshot journal. Each of these two physical WALs has one
bounded checkpoint owner; their writer handles do not auto-checkpoint. Daily
backup includes both files. Isolated coordinator SQLite stores retain their
own existing lifecycle. No replication in v1. Retention and the Postgres
cutover required for the 1B-tokens/day target are tracked by issue #1793.

**NFR-4. Logging.**
JSON Lines to stdout, captured by systemd journal. Each log line
includes: ISO 8601 timestamp, level, message, and structured fields
(request_id, provider_id, model, latency_ms, etc.). Log level
configurable via `--log-level` (default: `info`).

The coordinator never logs buyer prompt content or response content
at `info` level. `debug` level may log request metadata (model,
token counts, headers) but not message bodies.

**NFR-5. Security.**
- TLS termination handled by Caddy or nginx in front of the
  coordinator (out of scope for the coordinator binary).
- Provider WebSocket auth via bearer token (FR-P12).
- Operator endpoints (/poolz, /admin/*) auth via operator API key.
- No buyer auth in v1 (single-tenant, marketplace-seller-only).
- SQLite provider tokens stored as SHA-256 hashes.
- No secrets in environment variables at runtime (tokens loaded from
  SQLite; operator key from config file).

**NFR-6. Concurrency.**
The coordinator handles at least 100 concurrent buyer requests across
at least 4 connected providers without degradation. Go's goroutine
model handles this naturally — each buyer request is a goroutine, each
provider WebSocket is a goroutine.

**NFR-7. Memory.**
Less than 200MB RSS at idle (no providers, no active requests). Less
than 1GB RSS at peak (100 concurrent requests, 10 providers connected).
The coordinator does not buffer full inference responses in memory —
streaming responses are relayed chunk-by-chunk.

**NFR-8. Startup time.**
From `coordinator start` to listening on both HTTP and WebSocket ports:
under 2 seconds. No model loading, no heavy initialization. SQLite
open + table creation + listener bind.

---

## 7. Interface contracts

### 7.1. Provider WebSocket (server side of SPEC-001 section 6.5)

The coordinator is the WebSocket server. Providers (Phase 3 binaries)
connect as clients. The protocol is defined by SPEC-001 section 6.5 and is
LOCKED. This section replicates the message schemas and defines the
coordinator's behavior for each.

#### Connection lifecycle

```
Provider                         Coordinator
   |                                  |
   |--- WebSocket upgrade + Bearer -->|
   |                                  | FR-P12: validate token
   |<-------- 101 Switching ---------|
   |                                  |
   |--- hello ----------------------->|
   |                                  | FR-P2: validate, register in pool
   |<-------- hello_ack -------------|
   |                                  |
   |--- heartbeat (every 30s) ------>|
   |                                  | FR-P4: update pool state
   |                                  |
   |--- state_update (on change) --->|
   |                                  | FR-P5: update state, adjust routing
   |                                  |
   |                                  | FR-P7: preflight (before routing)
   |<-------- preflight -------------|
   |--- preflight_ack -------------->|
   |                                  |
   |                                  | FR-P8: after wake detection
   |<-------- warm_up ---------------|
   |--- state_update (degraded) ---->|
   |  ... warm-up inference ...      |
   |--- state_update (ready) ------->|
   |                                  |
   |                                  | FR-P9: shutdown or blacklist
   |<-------- drain -----------------|
   |--- drain_status (starting) ---->|
   |--- drain_status (in_progress) ->|
   |--- drain_status (complete) ---->|
   |--- WebSocket close ------------>|
   |                                  | FR-P10: remove from pool
```

#### Provider authentication mode (v1.1.3)

The coordinator supports two provider authentication modes, selected by
the config field `auth.require_provider_tokens` (default: `false`).

When `auth.require_provider_tokens` is `false`:
- Pinned providers (those whose `provider_id` matches an entry in
  `config.providers[]`, see § 7.1 F-2) are admitted on `provider_id`
  match alone. The bearer token field in the WebSocket handshake is
  ignored.
- Provisional providers follow the provisional admission path as normal.

When `auth.require_provider_tokens` is `true`:
- Pinned providers MUST present a bearer token in the WebSocket
  handshake matching the operator-issued token registered for that
  `provider_id` in the coordinator's token store. Mismatch or absence
  MUST result in WS close 4005 `invalid_token`.
- Provisional providers continue to be admitted without a token; the
  token requirement applies only to the pinned tier. A malformed or
  invalid bearer header MAY still be rejected before hello parsing
  because the coordinator cannot know the provider tier until after
  hello.

The default `false` reflects v1.1.2's tier-1 cooperative trust pool
(per § 2): pinned providers are trusted by `provider_id` alone, and the
token store exists for future expansion. Operators who add a token store
SHOULD flip `require_provider_tokens` to `true` and re-issue tokens to
all pinned providers as a single deployment step.

**Implementation invariant:** every code path that depends on the token
validator being configured MUST also handle the case where it is not.
Failure to do so caused the 2026-05-28 production outage cited in audit
category I (see § 11).

#### Message schemas (replicated from SPEC-001 section 6.5)

All messages are JSON objects with a `type` field.

**hello (P->C)** — sent by provider on WebSocket open:
```json
{
  "type": "hello",
  "version": 1,
  "tier": 1,
  "provider_id": "m4-anon",
  "hostname": "Johns-MacBook-Pro.local",
  "model_id": "mlx-community/Qwen2.5-7B-Instruct-4bit",
  "model_params_b": 7.0,
  "ram_gb": 16,
  "max_context_tokens": 50000,
  "max_concurrency": 2,
  "throughput_tps_estimate": 19.8,
  "binary_version": "1.2.0",
  "attestation": null,
  "endpoint_url": null
}
```

These schemas mirror SPEC-001 v1.2.4 § 6.5; SPEC-001 is the authoritative source.

Coordinator behavior:
- Validates all REQUIRED fields present and correctly typed; validates OPTIONAL fields (`attestation`, `endpoint_url`) when present. Absent `endpoint_url` normalized to null (FR-P2).
- Rejects `tier != 1` by closing the WebSocket with application close code 4003 `tier_unsupported` (FR-P13).
- Rejects duplicate `provider_id` by closing the older connection.
- Registers provider in pool with state `ready`.
- Responds with `hello_ack`.

**hello_ack (C->P)** — coordinator response to valid hello:
```json
{
  "type": "hello_ack",
  "coordinator_version": 1,
  "assigned_id": "provider-pool-id",
  "heartbeat_interval_s": 30,
  "tier": "pinned",
  "recommended_binary_version": "1.2.0"
}
```

Coordinator behavior:
- `assigned_id` is a UUID generated by the coordinator for this pool
  session. Used in routing logs and the `X-MacProvider-Route` header.
- `heartbeat_interval_s` is configurable (default: 30). The provider
  must send heartbeats at this interval. The coordinator uses
  `1.5 * heartbeat_interval_s` as the staleness threshold — if no
  heartbeat arrives within 45s, the provider is considered potentially
  stale (logged at warn but not removed; removal requires WebSocket
  close or explicit timeout).

**heartbeat (P->C)** — sent by provider every heartbeat_interval_s:
```json
{
  "type": "heartbeat",
  "status": "ready",
  "model_id": "mlx-community/Qwen2.5-7B-Instruct-4bit",
  "model_params_b": 7.0,
  "ram_gb": 16,
  "max_context_tokens": 50000,
  "max_concurrency": 2,
  "slots_free": 1,
  "slots_total": 2,
  "throughput_tps_estimate": 19.8,
  "requests_served_since_last": 12,
  "avg_latency_ms_since_last": 450.0,
  "throughput_tps_since_last": 18.5,
  "decode_tps_since_last": 24.7,
  "native_mtp_proposed_tokens_since_last": 0,
  "native_mtp_accepted_tokens_since_last": 0
}
```

Coordinator behavior:
- Updates pool entry with all fields (FR-P4).
- Reads named fields only and ignores keys it does not know. The last three
  fields above are provider observability defined in SPEC-001 §6.5.1; the
  coordinator does not read them, and a heartbeat without them is valid.
- Updates `last_heartbeat_at`.
- If `status` differs from pool state, treats as implicit state_update.
- If `last_heartbeat_at` gap > 120s (wake detection), triggers FR-P8.
- Logs heartbeat at debug level.

**state_update (P->C)** — sent on provider state change:
```json
{
  "type": "state_update",
  "state": "degraded",
  "reason": "post-wake warm-up in progress",
  "since": "2026-05-27T14:30:00Z",
  "metrics_snapshot": {
    "slots_free": 2,
    "slots_total": 2,
    "requests_served_since_last": 0,
    "avg_latency_ms_since_last": null,
    "throughput_tps_since_last": null
  }
}
```

Coordinator behavior:
- Validates `state` is one of the 5 allowed values (FR-P5).
- Updates pool entry state and metrics.
- Adjusts routing eligibility immediately.
- Logs state transition at info level with `reason`.

**drain_status (P->C)** — sent during provider drain:
```json
{
  "type": "drain_status",
  "phase": "in_progress",
  "inflight_requests": 2,
  "estimated_drain_seconds": 15
}
```

Coordinator behavior:
- Logs drain progress (FR-P6).
- `phase: "starting"` — coordinator confirms provider is draining.
- `phase: "in_progress"` — informational; coordinator already stopped
  routing to this provider.
- `phase: "complete"` — coordinator expects WebSocket close imminently.

**preflight (C->P)** — coordinator asks provider before routing:
```json
{
  "type": "preflight",
  "request_id": "buyer-req-uuid",
  "estimated_tokens": 8500
}
```

When coordinator sends this:
- Before forwarding a buyer request to the provider, if
  `estimated_tokens > 4096` (FR-P7).
- The `request_id` is the coordinator's UUID for the buyer request,
  used to correlate the response.
- Coordinator waits up to 5 seconds for `preflight_ack`.

**preflight_ack (P->C)** — provider's response to preflight:
```json
{
  "type": "preflight_ack",
  "request_id": "buyer-req-uuid",
  "accepted": true,
  "estimated_wait_ms": 0
}
```

Rejection example:
```json
{
  "type": "preflight_ack",
  "request_id": "buyer-req-uuid",
  "accepted": false,
  "reason": "context_exceeds_capacity",
  "max_context_tokens": 50000
}
```

Coordinator behavior:
- If `accepted: true`: proceed to forward the buyer request.
- If `accepted: false`: log rejection reason, try next candidate
  provider (Section 5).
- If timeout (no response in 5s): skip this provider for this request,
  try next candidate. Do NOT mark provider as unhealthy.

Valid rejection reasons (from SPEC-001):
- `context_exceeds_capacity`
- `queue_full`
- `draining`
- `model_not_loaded`
- `unhealthy`
- `tier_mismatch`

**drain (C->P)** — coordinator tells provider to stop:
```json
{
  "type": "drain"
}
```

When coordinator sends this:
- On coordinator SIGTERM (to all providers) (FR-P9).
- On operator blacklist command (to specific provider).
- Coordinator marks provider as `draining` in pool immediately.
- Coordinator does NOT close the WebSocket — waits for provider.

**warm_up (C->P)** — coordinator triggers warm-up:
```json
{
  "type": "warm_up"
}
```

When coordinator sends this:
- After detecting a wake event (heartbeat gap > 120s then resumption)
  (FR-P8).
- Coordinator marks provider as `degraded` in pool.
- Coordinator waits for `state_update` with `state: "ready"` before
  routing to this provider, or falls back after `pool.warmup_fallback_s`.

**nak (P->C only)** — per SPEC-001 § 6.5, `nak` is provider-to-coordinator
only. Protocol error from provider:
```json
{
  "type": "nak",
  "in_reply_to": "preflight",
  "error": {
    "code": "unknown_message_type",
    "message": "Unrecognized message type: 'foo'"
  }
}
```

Coordinator behavior when receiving nak from provider:
- Log the nak at warn level.
- Do NOT disconnect the provider. A nak is informational — the
  provider does not understand a specific message but is otherwise
  healthy.

**Special case: nak `unknown_message_type` in response to § 6.6
message dispatch (v1.1.1, M5 fix).** When the coordinator dispatches
an `inference_request` (or other SPEC-001 v1.2 § 6.6 message) and the
provider replies with `nak code=unknown_message_type`, this indicates
a routing-mode resolution bug: the coordinator believed the provider
supported WS-tunneled mode when it does not. The coordinator MUST:
1. Mark the provider's effective routing mode as
   `http_forwarding_only` for the remainder of this WS session (until
   the provider reconnects with a fresh hello).
2. MUST NOT retry the failed request via § 6.6.
3. SHOULD return HTTP 503 to the buyer for this request.
4. Log at warn level: "routing-mode resolution bug: provider <id>
   does not support § 6.6; marking http_forwarding_only."

See SPEC-001 v1.2.4 backward-compat statement for the design rationale.

**Coordinator does NOT send `nak` to providers.** Coordinator-initiated
rejection (invalid hello, unknown provider_id, tier mismatch, version
mismatch, invalid token, pool full) uses WebSocket application close
codes 4001–4005, 4429 with descriptive reason strings. See FR-P13's
"Provider rejection via WebSocket close codes" table.

This preserves SPEC-001 § 6.5's locked one-directional `nak` semantics
exactly. Provider binaries do not need any new parser logic; standard
WebSocket close handling per SPEC-001 FR-13 is sufficient.

#### Heartbeat field extension (v1.3.5, SPEC-011)

The existing heartbeat schema above remains the L-1 baseline shape.
When the binary has not enabled SPEC-011 warm swap, heartbeats omit
`model_hash` and `loading`, and the coordinator processes the frame
through the legacy behavior below. When the binary has enabled
`--enable-warm-swap`, the heartbeat MAY carry the following optional
fields per SPEC-011 v0.5 §3.3 R-3.3.0 / R-3.3.1 and SPEC-001 v1.3
§6.10:

| Field | JSON name | Type | Requiredness | Coordinator handling |
|---|---|---|---|---|
| Model hash | `model_hash` | string, raw 64-char lowercase hex | optional; present only on SPEC-011 warm-swap path | Validated and used as the new `Provider.ModelHash` when present; triggers SPEC-008 v0.3 §5.3-§5.6 re-verification on model change |
| Loading flag | `loading` | bool | optional; absence is equivalent to `false` | Marks the provider routing-ineligible while `true` via the existing non-ready exclusion path and feeds `LastLoadingState` for exactly-once audit emission |

R-7.1.1 The coordinator MUST accept heartbeat frames that omit
`model_hash` and `loading` and MUST process them exactly as SPEC-002
v1.3.4 did. This preserves the L-1 byte-identical default for
pre-SPEC-011 binaries and for v1.3 binaries in SPEC-001 v1.3 §6.7.3
cell 1, per SPEC-011 v0.5 R-3.3.0 / AC-18.

R-7.1.2 When `loading: true` is present, the coordinator MUST treat the
provider as routing-ineligible until the next heartbeat with
`loading: false` or an absent `loading` field, reusing the existing
non-ready filtering path and adding no new coordinator-side provider
state, per SPEC-011 v0.5 R-3.3.3 / R-3.3.4.

#### ApplyHeartbeat hash-clearing REPLACEMENT (v1.3.5, per SPEC-011 v0.5 §6.2)

**THIS SUB-SECTION NORMATIVELY REPLACES THE HASH-CLEARING PART OF THE
LOCKED v1.3.4 `ApplyHeartbeat` BEHAVIOR AT
`phase4-coordinator/internal/pool/provider.go:411-432`.** The
replacement is a two-path dispatch keyed ONLY by whether the current
heartbeat carries the `model_hash` field. It applies per-heartbeat; the
coordinator MUST NOT infer a sticky SPEC-011 path from a prior heartbeat.

**LEGACY PATH — heartbeat lacks `model_hash` field.**

R-7.1.3 If the current heartbeat lacks `model_hash` and
`heartbeat.model_id != Provider.ModelID`, the coordinator MUST keep the
locked v1.3.4 behavior at
`phase4-coordinator/internal/pool/provider.go:420-432`: update
`Provider.ModelID`, CLEAR `Provider.ModelHash`, and SET
`Provider.HashStatus = HashStatusUncatalogued`. No
`operator_model_swap` event is emitted. This is the L-1 path for
pre-SPEC-011 binaries and for any SPEC-011 binary heartbeat that omits
`model_hash`, per SPEC-011 v0.5 R-3.3.2 / R-3.3.5 and SPEC-001 v1.3
AC-18.0.

**SPEC-011 PATH — heartbeat carries `model_hash` field.**

R-7.1.4 If the current heartbeat carries `model_hash` and
`heartbeat.model_id != Provider.ModelID`, the coordinator MUST update
`Provider.ModelID` and MUST UPDATE `Provider.ModelHash` to the new
heartbeat value, not clear it, per SPEC-011 v0.5 R-3.3.5 and
SPEC-011 v0.5 AC-10.

R-7.1.5 After updating `Provider.ModelHash` on the SPEC-011 PATH, the
coordinator MUST run SPEC-008 v0.3 §5.3-§5.6 Pillar A re-verification
against the new hash and MUST populate `Provider.HashStatus` from the
SPEC-008 v0.3 §5.5 five-state enumeration, per SPEC-011 v0.5 §3.5
R-3.5.2 / R-3.5.3.

R-7.1.6 The coordinator MUST emit an `operator_model_swap` audit event
IF AND ONLY IF the prior heartbeat on the current provider session had
`loading: true` and the current SPEC-011 PATH heartbeat is the
post-swap heartbeat. The `LastLoadingState` sticky gate MUST reset
after the emission so the event is emitted exactly once per completed
swap, per SPEC-011 v0.5 R-3.3.5 / R-3.6.3 / AC-20. The "current
session" qualifier is normative: per §7.10 R-7.10.10 (the conditional
emission rule of SPEC-011 v0.5 R-3.6.6), if the WS dropped during the
loading window and the provider reconnected AFTER swap completion, no
`loading: true` heartbeat exists on the new session and therefore NO
`operator_model_swap` event fires. Reconnect DURING load (post-
reconnect heartbeat has `loading: true` with the OLD `model_id`) DOES
re-establish the sticky on the new session and a subsequent swap
completion DOES emit normally. The full emission contract — payload
schema, F-1.5 invariants, conditional emission, and emission
exactly-once — lives in §7.10.

R-7.1.7 The SPEC-011 PATH MUST NOT change buyer HTTP endpoints,
SPEC-002 §5 routing order, or Tier-2 behavior beyond invoking the
existing SPEC-008 v0.3 §5.3-§5.6 Pillar A pipeline. The SPEC-010
catalog opt-in and the SPEC-011 heartbeat opt-in remain orthogonal for
all four SPEC-001 v1.3 §6.7.3 matrix cells per SPEC-001 v1.3 R-6.7.7.

### 7.2. Buyer HTTP API

Wire-compatible with SPEC-001 section 6.2. The harness (`beta/harness.py`)
is the first buyer and generates SPEC-001-shaped requests.

Coordinator MUST honor any inbound `X-Request-ID` header on buyer-facing `/v1/*` requests and persist it as `request_log.external_request_id` (v1.4.2 R-2). If absent, coordinator's internal `request_log.request_id` is generated locally as a UUID v4 and `external_request_id` is NULL. The `request_log` schema includes a partial-NULL `external_request_id` index for cross-service reconciliation.

**Buyer-controlled text sanitization (v1.5.1).** Every column in `request_log` whose value originates from buyer-controlled input — `external_request_id` (from `X-Request-ID`), `account_id` (from `X-MacProvider-Account`), `model` (from JSON body), `error` (provider/upstream error message), `pref_header` (from `X-MacProvider-Pref`), `provider_header` (from `X-MacProvider-Provider`) — MUST pass through a sanitizer at the buyer-handler boundary:
- **Opaque headers** (`external_request_id`, `account_id`): `sanitizeOpaqueHeader` — reject the whole value on UTF-8 invalid OR control bytes (C0 `<0x20`, DEL `0x7f`, C1 `0x80-0x9f`) at byte granularity, cap at 128 bytes.
- **Text fields** (`model`, `error`, `pref_header`, `provider_header`): `sanitizeRequestLogText` — reject UTF-8 invalid; strip C0/DEL/C1 codepoints; cap at 256 runes.
- **WS provider hello required strings** (`provider_id`, `hostname`, `model_id`, `binary_version` — provider-controlled, not buyer-controlled, but they reach the same structured-log surface): `requireString` rejects control characters at parse time so a malicious provider cannot inject CSI sequences via the hello.

Reason: terminal-control-character (CSI / OSC) sequences in structured logs and SQLite text columns are a load-bearing log-injection class — the `c1-control-chars-terminal-sanitizer-bypass` audit established this for opaque headers and v1.5.1 extends the contract to every buyer-controlled persisted text column.

**UUID-tolerance (v1.5.1).** `external_request_id` is **opaque sanitized text**, not UUIDv4-shape-required. Gateway-routed traffic carries a UUIDv4 per SPEC-006 R-G3 (the gateway middleware mints a UUIDv4 if the inbound `X-Request-ID` is absent or non-UUIDv4-like). Direct coordinator buyer-port traffic MAY carry any non-control 1-128-byte ASCII/UTF-8 string. Coordinator implementations MUST NOT reject non-UUID-shaped inbound IDs but MUST apply `sanitizeExternalRequestID` (trim whitespace; cap at 128 bytes; reject invalid UTF-8; reject control bytes `< 0x20`, `0x7f`, and the C1 range `0x80-0x9f` **at byte granularity** — rune iteration is insufficient because raw C1 bytes decode to `utf8.RuneError` and would otherwise slip through, defeating the load-bearing C1/CSI rejection; on failure treat as absent and DO NOT echo the malformed payload to logs). Cross-service reconciliation MUST NOT assume UUIDv4 shape; the value is opaque text and parity is byte-exact on the sanitized string.

When forwarding work to a provider over the SPEC-001 § 6.6 `inference_request` message, coordinator MUST preserve the request ID it recorded for the buyer request. Providers MAY echo `X-Request-ID` back in usage reporting; this is OPTIONAL under SPEC-001 v1.2.4 and is filed as a SPEC-001 v1.2.3 candidate.

**Gateway → coordinator forward contract (v1.5.0).** Gateway-originated traffic from SPEC-006 v0.3+ MUST send two correlation headers on every forwarded buyer request:

- `X-Request-ID: <uuid>` — the buyer-visible request id (honored from the inbound buyer `X-Request-ID` when present, else minted by gateway middleware). Persisted into `request_log.external_request_id`.
- `X-MacProvider-Account: <account_id>` — the gateway's authenticated subject account id, sourced from the gateway's bearer- or demo-auth subject. Persisted into `request_log.account_id`. MUST be sent unconditionally — earlier gateway code only emitted this header inside the sticky-routing conditional, leaving the non-sticky hot path account-blind. Empty / absent header is tolerated for backwards compatibility but degrades the reconciliation key to `external_request_id` alone for that row.

The composite `(account_id, external_request_id)` is the reconciliation key joining coordinator `request_log` to gateway `usage_events` (and to gateway `audit_events`). `external_request_id` alone is a logical join key only — after #196 the same buyer-supplied `X-Request-ID` MAY appear in `usage_events` rows belonging to distinct accounts, so any reconciliation query that ignores `account_id` is ambiguous on cross-account collisions. Direct legacy buyer traffic without these headers remains supported and writes rows with NULL `account_id` and NULL `external_request_id`; such rows fall back to the prior `request_id`-only key.

#### GET /v1/models

**Request:** No body. No required headers.

**Response (200):** See FR-B1 for full schema.

#### POST /v1/chat/completions

**Request schema:** Wire-identical to SPEC-001 § 6.2. Detailed below
inline so this spec is self-contained for build session use; if SPEC-001
§ 6.2 ever updates, this section MUST be updated to match.

**Required fields:**

| Field | Type | Constraints |
|---|---|---|
| `model` | string | Must match a `model_id` known to the pool. 404 `model_not_found` if absent from pool history; 503 `no_provider_available` if known but no provider eligible. |
| `messages` | array | Non-empty. Per-message validation below. |

**Optional fields:**

| Field | Type | Default | Constraints |
|---|---|---|---|
| `max_tokens` | int | Remaining provider context capacity | Must be > 0. Coordinator may pass through; the provider's pre-flight enforces context cap. |
| `temperature` | float | 1.0 | 0.0 to 2.0 |
| `top_p` | float | 1.0 | 0.0 to 1.0 |
| `n` | int | 1 | MUST be 1. Values > 1 rejected 400 (single-tenant routing). |
| `stream` | bool | false | If true, response is SSE; see FR-B6. |
| `stream_options` | object | null | `{include_usage: bool}`. Per FR-B1/SPEC-001 FR-7, `include_usage=false` is silently ignored; coordinator always relays the provider's usage chunk. |
| `stop` | string or array | null | Max 4 stop sequences. |
| `presence_penalty` | float | 0.0 | MUST be omitted or `0.0`. Valid non-zero values within the legacy `-2.0` to `2.0` range are rejected with HTTP 400 `unsupported_sampling_penalty` and `param: "presence_penalty"` until the native MLX runtime applies the penalty in every serving path; malformed or out-of-range values remain `invalid_request`. Plaintext requests are rejected before provider dispatch. Relay-blind encrypted envelopes are rejected by provider validation before generation or billing and surfaced by the coordinator as non-retryable HTTP 400. |
| `frequency_penalty` | float | 0.0 | MUST be omitted or `0.0`. Valid non-zero values within the legacy `-2.0` to `2.0` range are rejected with HTTP 400 `unsupported_sampling_penalty` and `param: "frequency_penalty"` until the native MLX runtime applies the penalty in every serving path; malformed or out-of-range values remain `invalid_request`. Plaintext requests are rejected before provider dispatch. Relay-blind encrypted envelopes are rejected by provider validation before generation or billing and surfaced by the coordinator as non-retryable HTTP 400. |
| `seed` | int | null | Passed through to provider. |
| `user` | string | null | Logged at DEBUG only. |
| `response_format` | object | `{type:"text"}` | `type` ∈ {`"text"`, `"json_object"`}. Other values rejected 400. `content_filter` is Tier 2-reserved; v1 rejects 400. |
| `tools` | array | null | Parsed syntactically; if any tool entry lacks `function.name` or has invalid `function.parameters` JSON Schema → 400 `invalid_tools`. |
| `tool_choice` | string or object | null | Parsed, forwarded to provider. v1 coordinator does not execute tools — it relays. |

**Per-message validation:**

| `role` | Required content shape |
|---|---|
| `system` | `content` must be a non-empty string |
| `user` | `content` must be a non-empty string or a text array, except the bounded ordered native image profile in SPEC-006-R022; image-only input is valid only on that qualified path |
| `assistant` | `content` may be a string OR `content: null` with `tool_calls` array. If both `content` and `tool_calls` are null/absent → 400. |
| `tool` | `tool_call_id` (string, required) and `content` (string, required) |

Roles other than the four above → 400 `invalid_request`.

**Tool-call shape (when present in assistant history):**
```json
{
  "id": "call_<id>",
  "type": "function",
  "function": {
    "name": "<string>",
    "arguments": "<string-encoded-JSON>"
  }
}
```
`arguments` must parse as valid JSON (string-encoded). Malformed → 400
`invalid_tools`.

**Unknown top-level fields:** ignored silently (forward-compat), logged
at DEBUG.

Validation order:
| Step | Check | Failure response |
|---|---|---|
| 1 | JSON parse | 400 `invalid_json` |
| 2 | Required fields present | 400 `invalid_request` |
| 3 | Field types and ranges | 400 `invalid_request` |
| 4 | Per-message role and content validation | 400 `invalid_request` |
| 5 | Tool/tool_call shape validation | 400 `invalid_tools` |
| 6 | Model exists in pool | 404 `model_not_found` |
| 7 | Provider available (routing) | 503 `no_provider_available` (no serving-capable provider) or 429 `no_provider_available` capacity shed (all full) |
| 8 | Preflight (if applicable) | 503 `preflight_rejected` |

Note: steps 7-8 replace SPEC-001's steps 7-9 (Stage 1/2 pre-flight
and provider queue admission). The coordinator does not tokenize. It
MAY perform the bounded pre-dispatch slot queue described in this spec;
provider-side tokenization and execution queueing remain provider
responsibilities.

**Non-streaming response (200):** Forwarded from provider. Same shape
as SPEC-001 section 6.2 non-streaming response. The coordinator adds:
- `X-MacProvider-Route: <assigned_id>` response header.
- `X-MacProvider-Provider: <provider_id>` response header (stable
  identifier; complements the session-scoped `assigned_id` route header).

(No retry header in v1 per FR-B7 — coordinator does not retry across
providers.)

**Streaming response (200):** SSE stream forwarded from provider. Same
shape as SPEC-001 section 6.3. The coordinator adds the same response
headers.

**Custom request headers (buyer → coordinator):**

| Header | Type | Description |
|---|---|---|
| `X-MacProvider-Pref` | string | Same-model preference; `fast` or `accurate` (FR-R2) |
| `X-MacProvider-Provider` | string | **Stable `provider_id`** for pinning across reconnects (FR-R3) |
| `X-MacProvider-Session` | string | Session-scoped `assigned_id` for pinning a specific WebSocket session (FR-R3). Takes precedence over `X-MacProvider-Provider` when both are sent (more specific). |

**Custom response headers (coordinator → buyer):**

| Header | Type | Description |
|---|---|---|
| `X-MacProvider-Provider` | string | Stable `provider_id` of the provider that served the request (operator-meaningful identity) |
| `X-MacProvider-Route` | string | Session `assigned_id` of the WebSocket session that served the request (correlation with coordinator logs) |

(`X-MacProvider-Provider` appears as both a request and response header.
On request it selects; on response it reports. The two semantics share
the same value space — the stable `provider_id`.)

**Reserved response headers (namespace reserved, not enforced in v1):**

| Header | Description |
|---|---|
| `X-RateLimit-Limit` | Future: requests per window |
| `X-RateLimit-Remaining` | Future: remaining in window |
| `X-RateLimit-Reset` | Future: window reset time |

**Error responses:**

| Status | Condition | Error code |
|---|---|---|
| 400 | Missing/invalid fields, malformed tools, n>1 | `invalid_request` or `invalid_tools` |
| 401 | Invalid buyer auth (future, not enforced in v1) | `invalid_auth` |
| 404 | No connected provider serves or declares (`supported_models`) this `model_id`, and it has not been seen this process lifetime — model unknown to the pool (R-3.X.6 / SPEC-010 R-3.3.4; see "404 vs 503 split" below) | `model_not_found` |
| 429 | Rate limit exceeded (future, not enforced in v1) | `rate_limit_exceeded` |
| 502 | Selected provider returned an error or disconnected mid-request | `provider_error` |
| 429 | Model is known and has serving-capable providers, but every one is full (SPEC-006 §7.8 capacity shed; `Retry-After: 1`) | `no_provider_available` |
| 503 | Model is known to the pool but no serving-capable provider is currently available (all matching providers degraded/draining/unavailable, or all failed preflight) | `no_provider_available` |
| 504 | Provider did not respond within timeout | `provider_timeout` |

**404 vs 503 split (clarified):**
- **404 `model_not_found`** — the requested `model_id` is not in the
  union of served `model_id` **and declared `supported_models`** fields
  across all currently-connected providers (R-3.X.6 / SPEC-010 R-3.3.4),
  AND has not been seen in any provider's hello/heartbeat history during
  this coordinator process lifetime. A model a connected provider
  *declares* in `supported_models` but has not warmed is NOT 404 — it is
  known, so it takes the 503 below.
- **503 `no_provider_available`** — the `model_id` is recognized
  (some provider serves, has recently served, **or declares it in
  `supported_models`**), but no currently-eligible provider can take the
  request right now. Retry-friendly.

This split matters because buyers should treat 404 as a misconfiguration
("pick a different model") and 503 as transient backoff ("retry soon").

All error responses use the OpenAI error envelope:
```json
{"error":{"message":"...","type":"...","param":null,"code":"..."}}
```

### 7.3. Auth

#### Token issuance flow (offline, CLI)

Operator runs `coordinator-cli issue-token --provider-id <provider_id>
--provider-name <display name>`. CLI generates 32 random bytes
(hex-encoded, 64 chars), stores SHA-256 hash plus the authorized
`provider_id` in `provider_tokens`, prints plaintext once (not
recoverable). Operator delivers token to provider via secure channel.

#### Token validation (bearer in WebSocket auth header)

When `auth.require_provider_tokens=true`, a pinned provider connects
with `Authorization: Bearer <token>`. Coordinator computes SHA-256,
looks up in `provider_tokens`, checks `revoked_at IS NULL`, checks the
token row's `provider_id` equals `hello.provider_id`, and updates
`last_used_at`. Valid: hello processing proceeds. Missing, malformed,
invalid, revoked, or valid-for-a-different-provider: WS close 4005
`invalid_token`.

#### Token rotation / revocation

Revocation via `coordinator-cli revoke-token --token-prefix <prefix>`.

**Revocation semantics in v1: future-connection only.** Marking a token
as revoked sets `revoked_at` and prevents any FUTURE WebSocket upgrade
that presents this token from succeeding. **Existing live WebSocket
sessions are NOT automatically disconnected** — they continue serving
buyer traffic until they disconnect for any other reason.

This is intentional in v1: revocation handles the "token leaked" case
on a delay, but the operator's immediate disconnect tool is
`POST /admin/blacklist` (see § 7.4), which closes the live WebSocket
synchronously. The two operations are deliberately separate:
- Revoke → "don't let this token reconnect."
- Blacklist → "kick this provider off now."

Combined: to fully terminate a leaked-token provider, the operator runs
revoke + blacklist. The CLI command `coordinator-cli revoke-and-kick
--token-prefix <prefix>` performs both in one call by kicking the
`provider_id` stored on the revoked token row; any explicit
`--provider-id` override MUST match the token row.

Rotation: issue new, deliver to provider, revoke old. No atomic rotation
in v1.

#### Token storage

```sql
CREATE TABLE provider_tokens (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    token_hash TEXT NOT NULL UNIQUE,
    token_prefix TEXT NOT NULL,
    provider_id TEXT NOT NULL,
    provider_name TEXT NOT NULL,
    created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%SZ', 'now')),
    revoked_at TEXT DEFAULT NULL,
    last_used_at TEXT DEFAULT NULL
);
CREATE INDEX idx_token_hash ON provider_tokens(token_hash);
```

No plaintext tokens stored. The `token_prefix` (first 6 hex chars) is
stored for display and revocation convenience only.

### 7.4. Operator endpoints

**Port placement (v1.1.4 clarification, cross-spec F-602-2).** Operator
endpoints `/poolz` and `/admin/*` are mounted on `listen.provider_port`
(default **8444**), the same listener that serves provider WebSocket
upgrades at `/ws/provider`. `/healthz` MAY be exposed on the coordinator
health surface. `GET /v1/pool/check` is a public operator/health
surface for installer verification and is intentionally mounted behind
`coordinator.malibu.tech`, not behind SPEC-006 gateway. Runbook
entries that previously implied "use the buyer URL" should distinguish
the public coordinator health surface from authenticated provider-port
admin actions.

#### GET /healthz

No authentication. Returns coordinator health (FR-O1).

**200 OK:**
```json
{
  "status": "ok",
  "uptime_s": 3600,
  "pool_size": 3,
  "pool_ready": 2,
  "pool_busy": 0,
  "pool_degraded": 1,
  "pool_draining": 0,
  "pool_unavailable": 0,
  "requests_total": 1420,
  "requests_active": 2,
  "version": "0.1.0"
}
```

**503 Service Unavailable** (coordinator draining):
```json
{
  "status": "draining",
  "uptime_s": 3600,
  "pool_size": 0,
  "pool_ready": 0,
  "pool_busy": 0,
  "pool_degraded": 0,
  "pool_draining": 3,
  "pool_unavailable": 0,
  "requests_total": 1420,
  "requests_active": 2,
  "version": "0.1.0"
}
```

#### GET /poolz

Requires `Authorization: Bearer <operator-key>`. Returns full pool
state (FR-O2). See FR-O2 for response schema, including the optional
SPEC-015 v0.1.3 `receipt_pubkey` and `receipt_pubkey_prev` provider
row fields.

**401 Unauthorized** if operator key missing or invalid.

#### GET /v1/pool/check

**Path:** `/v1/pool/check?provider_id=<provider_id>`

**Auth:** none. This is a publicly accessible operator/health surface,
not a buyer API surface.

**Response (200 OK):**

```json
{
  "provider_id": "<id>",
  "tier": "pinned",
  "state": "ready"
}
```

`tier` MUST be `"pinned"`, `"trusted"`, or `"provisional"`. `state`
MUST be one of `"ready"`, `"busy"`, `"degraded"`, `"draining"`,
`"unavailable"`, or `"unknown"`. `busy` is a provider serving with no free
slot; it is reported as `busy`, never as `degraded` (v1.6.35).

Unknown providers return the same 200 shape with `"state": "unknown"`.

**Response (400 Bad Request):**

```json
{"error":{"code":"invalid_request","message":"provider_id is required"}}
```

**Response (429 Too Many Requests):**

```json
{"error":{"code":"rate_limited","message":"Pool check rate limit exceeded"}}
```

**Rate-limit source-IP derivation (issue #125).** The per-source rate-
limit bucket key is derived as follows: if `r.RemoteAddr` falls inside
one of the operator-configured `proxy.trusted_proxies` CIDR ranges
(default `["127.0.0.0/8", "::1/128"]` covers the production nginx-on-
localhost topology), the coordinator parses the `X-Forwarded-For`
header rightmost-untrusted-hop first, falling back to `X-Real-IP`,
then to `r.RemoteAddr`. For peers outside the trusted-proxy CIDR set
the `X-Forwarded-For` / `X-Real-IP` headers are IGNORED — direct
internet callers cannot spoof their bucket key. Operators MUST keep
`proxy.trusted_proxies` narrow; expanding it to non-actual-proxy CIDRs
admits spoofing.

Purpose: SPEC-003 v0.6 `install.sh` self-test calls this endpoint after
first WebSocket connect to confirm that a freshly installed provider has
registered with the coordinator. It is also a generic provider-registered
health check.

This endpoint stays publicly accessible at `coordinator.malibu.tech`.
nginx routes `/v1/pool/check` to the coordinator directly, not to the
SPEC-006 gateway. SPEC-006 v0.3 gateway MUST NOT intercept this path.

#### POST /admin/blacklist

Requires `Authorization: Bearer <operator-key>`.

**Request:**
```json
{
  "provider_id": "m4-anon",
  "reason": "Provider operator requested removal"
}
```

The request key is the stable `provider_id`. For session-scoped
debugging, `assigned_id` may be sent INSTEAD — the coordinator accepts
either field name and resolves to the same pool entry. If both are sent,
`provider_id` takes precedence. If neither resolves to a current pool
entry, returns 404.

**Response (200):**
```json
{
  "status": "draining",
  "provider_id": "m4-anon",
  "assigned_id": "abc-123",
  "drain_sent": true
}
```

Both IDs are returned so the caller can correlate against either `/poolz`
column. `status: "draining"` reflects the immediate pool state after the
drain command is sent (matches AC-10 Phase 1); the entry transitions to
removed after the WebSocket closes (AC-10 Phase 2).

**404 Not Found** body:
```json
{"error": {"code": "provider_not_found", "message": "provider <id> not in pool"}}
```

The coordinator:
1. Sends `drain` to the provider.
2. Marks the provider as `draining` in the pool — stops routing
   immediately.
3. Closes the WebSocket within 60 seconds OR after `drain_status:
   complete`, whichever comes first.
4. Removes the provider from the pool on WebSocket close (per FR-P6
   normal disconnect path; not a special-case "immediate removal").
5. Logs the blacklist action at warn level.

`/poolz` continues to show the provider in `draining` state for the up-
to-60s window between drain command and WebSocket close. After close,
the entry is gone. AC-10 asserts this two-phase observable behavior
(not "removed immediately" — that would conflict with FR-P6's normal
disconnect-then-remove flow).

#### /v1/status SPEC-010 echo (v1.3.5)

R-7.4.1 For each provider entry returned by `/v1/status`, the
coordinator MUST INCLUDE the `supported_models` field IF the provider's
`PublishesSupportedModels` is `true` per §3 Provider data model and
SPEC-010 v1.5 R-3.3.3. When `PublishesSupportedModels` is `false` or
absent, the `supported_models` field MUST be OMITTED entirely, not
emitted as `null` or `[]`. This preserves byte-identical `/v1/status`
output for pre-SPEC-010 binaries and for SPEC-010 binaries that opt out
per SPEC-010 v1.5 AC-21 and SPEC-001 v1.3 AC-18.0.

### 7.5. Admission state and operator endpoints (v1.1)

All endpoints in this section are mounted on `listen.provider_port`
(default 8444) per Finding F-3. All require
`Authorization: Bearer <operator-key>`.

#### GET /admin/provisional

Returns all current and historical provisional providers.

**Response (200):**
```json
{
  "provisional": [
    {
      "provider_id": "stranger-mac-001",
      "hostname": "Strangers-MacBook.local",
      "model_id": "mlx-community/Qwen2.5-7B-Instruct-4bit",
      "binary_version": "1.2.0",
      "first_seen_at": "2026-06-01T10:00:00Z",
      "last_seen_at": "2026-06-01T12:30:00Z",
      "total_requests_served": 42,
      "total_tokens_served": 8400,
      "currently_connected": true,
      "promoted_at": null
    }
  ],
  "summary": {
    "total_provisional": 3,
    "currently_connected": 2,
    "promoted": 1
  }
}
```

#### POST /admin/promote/{provider_id}

Promotes a provisional provider to pinned tier (runtime only — operator
must also add to `coordinator.yaml` for persistence across restarts).

**Response (200):**
```json
{
  "provider_id": "stranger-mac-001",
  "previous_tier": "provisional",
  "new_tier": "pinned",
  "note": "Runtime promotion only. Add to coordinator.yaml for persistence across restarts."
}
```

**Response (404):** `{"error": {"code": "provider_not_found", "message": "..."}}`
**Response (409):** `{"error": {"code": "already_pinned", "message": "..."}}`

#### POST /admin/reject/{provider_id}

Rejects a provider (any tier). Adds to `rejected_providers` and
disconnects.

**Request body (optional):**
```json
{"reason": "Suspected bad actor"}
```

**Response (200):**
```json
{
  "provider_id": "stranger-mac-001",
  "status": "rejected",
  "drain_sent": true,
  "note": "Future connections rejected with close code 4009."
}
```

**Tier state transitions:**
- Provisional → Pinned: `POST /admin/promote/{id}`. Updates routing
  weight to 1.0 immediately.
- Provisional → Rejected: `POST /admin/reject/{id}`. Sends drain,
  adds to `rejected_providers`, closes WS with 4009.
- Rejected → Provisional: Operator removes row from
  `rejected_providers` (SQL). Provider can reconnect.

### 7.6. SPEC-006 gateway deployment routing

When deployed alongside SPEC-006 v0.3 gateway, coordinator's buyer port
(8443) MUST be rebound from `0.0.0.0` to `127.0.0.1`. Public TLS
termination happens at nginx and the gateway. The provider port (8444)
MAY remain externally reachable if `coordinator.malibu.tech` serves
`/admin/*`, `/poolz`, `/healthz`, and `/ws/provider` directly with the
required auth controls.

The public route split is:

```nginx
# Rate limit and connection cap for /ws/provider (PG-2).
# Values are recommended defaults; operators MAY tune them, but the
# controls MUST run at the proxy before the coordinator performs the
# WebSocket upgrade.
limit_req_zone $binary_remote_addr zone=ws_provider_rate:10m rate=10r/m;
limit_conn_zone $binary_remote_addr zone=ws_provider_conn:10m;

# api.malibu.tech -> gateway (buyer surface)
location /v1/chat/completions { proxy_pass http://127.0.0.1:9443; }
location /v1/models { proxy_pass http://127.0.0.1:9443; }
location /v1/usage { proxy_pass http://127.0.0.1:9443; }
location /v1/feedback { proxy_pass http://127.0.0.1:9443; }
location /v1/status { proxy_pass http://127.0.0.1:9443; }

# coordinator.malibu.tech -> coordinator (operator + legacy buyer surface)
location /v1/pool/check { proxy_pass http://127.0.0.1:8443; }
location /healthz { proxy_pass http://127.0.0.1:8443; }
location /poolz { proxy_pass http://127.0.0.1:8444; }
location /admin/ { proxy_pass http://127.0.0.1:8444; }

# Provider WS - production invariants per § 7.7 PG-1 and PG-2.
location /ws/provider {
    limit_req zone=ws_provider_rate burst=5 nodelay;
    limit_conn ws_provider_conn 5;
    proxy_pass http://127.0.0.1:8444;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection "Upgrade";
    proxy_read_timeout 86400;
}
```

### 7.7. Production invariants (public-launch gate)

The following invariants MUST be true before the coordinator is exposed
to public buyer traffic through any SPEC-006-style buyer-API gateway.
They are documented here as normative gates, not as v1.1.5 mandatory
defaults. Operators may continue to run the Tier 1 cooperative-trust
configuration for non-public deployments.

**PG-1: Provider authentication MUST be required.** Before any
public-buyer-facing service forwards requests to this coordinator,
`auth.require_provider_tokens` MUST be set to `true` in
`coordinator.yaml`. All pinned providers MUST have valid bearer tokens
issued and registered in the token store. Provisional providers MAY
continue without tokens per the provisional admission tier, but pinned
providers serving public traffic MUST be token-authenticated.
Those bearer tokens MUST be issued (or re-issued) **after** the v1.3.1
`provider_id`-binding migration — any token created before v1.3.1 has an
empty `provider_id` subject and will fail validation, so flipping the flag
without re-issuance silently rejects every pinned provider with `4005`
`invalid_token` (FR-P12; the 2026-05-28 audit-category-I outage class).
Verify each pinned token authenticates a live WS handshake before exposing
public buyer traffic.

**PG-2: Pre-WS-upgrade rate limits MUST be enforced at the proxy
layer.** The nginx or equivalent reverse proxy in front of the
coordinator MUST enforce:
- Per-IP connection rate limit on `/ws/provider` before upgrade
  (recommended: 10/min).
- Per-IP concurrent connection cap on `/ws/provider` before upgrade
  (recommended: 5).
- Both controls MUST apply before the WebSocket upgrade handshake
  reaches the coordinator process.

**PG-3: Provisional admission MUST be rate-limited.** The coordinator's
existing `admission.provisional_admission_rate_per_hour` control (per
§ 7.1 F-2) provides this gate. The production value MUST be
conservative (recommended: 10/hour).

**PG-4: Unknown provider_id rejection MUST be aggressive in pinned-only
production mode.** When a hello includes an unknown `provider_id` and
`pinned_only=true`, the coordinator MUST close immediately and MUST NOT
fall through to provisional admission. For v1.1+ coordinators this uses
WS close 4009 `banned`; close 4002 `unknown_provider_id` remains retired
per § 7.1.

**PG-5: Provisional-admission spike alerting MUST be operator-facing.**
The coordinator MUST emit an operator-readable WARN log line, and MAY
also emit a webhook alert, when provisional admissions exceed 50% of
`admission.provisional_admission_rate_per_hour` in any rolling
10-minute window. The WARN event name MUST be
`provisional_admission_pressure`, with fields for the rolling-window
count, configured hourly limit, and threshold. This is the canary signal
for Sybil pressure.

Each invariant has an associated acceptance criterion in § 11.

### 7.8. v2 `auth_request` provider handshake (NEW in v1.3.5)

Locked SPEC-002 v1.3.4 §7.1 documents the legacy `hello` handshake.
The v2 `auth_request` two-stage handshake has been in coordinator code
since SPEC-002 v1.2.x: the frame validator at
`phase4-coordinator/internal/ws/messages.go:302-329` gates on
`type == "auth_request"`, `version == 2`, and
`stage ∈ {"initial", "proof"}`. This section closes the coordinator-side
normative documentation gap, matching the SPEC-001 v1.3 §6.7
binary-side closure. The legacy `hello` parser remains the reconnect
path for SPEC-011 WS-drop cases per SPEC-001 v1.3 R-6.7.9 / R-6.11.4.

#### 7.8.1. Initial-stage frame (P->C)

R-7.8.1 The coordinator MUST accept a v2 initial-stage frame with the
SPEC-010 v1.5 §3.1.A field set and MUST process it through
`parseAuthInitial` at
`phase4-coordinator/internal/ws/messages.go:333-388`, per SPEC-010
v1.5 R-3.1.1 through R-3.1.10 and SPEC-001 v1.3 R-6.7.1.

| Field | JSON name | Type | Parser requiredness | Binding source |
|---|---|---|---|---|
| Message type | `type` | string, exactly `"auth_request"` | REQUIRED by frame validator | SPEC-010 v1.5 §3.1.A / R-3.1.1 |
| Protocol version | `version` | int, exactly `2` | REQUIRED by frame validator | SPEC-010 v1.5 §3.1.A |
| Stage | `stage` | string, exactly `"initial"` | REQUIRED by frame validator | SPEC-010 v1.5 §3.1.A |
| Provider ID | `provider_id` | string ULID | REQUIRED by `parseAuthInitial` | SPEC-010 v1.5 §3.1.A |
| Hostname | `hostname` | string | REQUIRED by `parseAuthInitial` | SPEC-010 v1.5 §3.1.A |
| Loaded model | `model_id` | string | REQUIRED by `parseAuthInitial` | SPEC-010 v1.5 §3.1.A |
| Model hash | `model_hash` | string sha256-hex | optional | SPEC-008 v0.3 §5.3-§5.6 |
| Model params (B) | `model_params_b` | float | REQUIRED by `parseAuthInitial` | SPEC-010 v1.5 §3.1.A |
| RAM (GB) | `ram_gb` | int | REQUIRED by `parseAuthInitial` | SPEC-010 v1.5 §3.1.A |
| Max context tokens | `max_context_tokens` | int | REQUIRED by `parseAuthInitial` | SPEC-010 v1.5 §3.1.A |
| Max concurrency | `max_concurrency` | int | REQUIRED by `parseAuthInitial` | SPEC-010 v1.5 §3.1.A |
| Throughput TPS estimate | `throughput_tps_estimate` | float | REQUIRED by `parseAuthInitial` | SPEC-010 v1.5 §3.1.A |
| Model load time | `model_load_time_ms` | int64 | optional | SPEC-010 v1.5 §3.1.A |
| Binary version | `binary_version` | string | REQUIRED by `parseAuthInitial` | SPEC-010 v1.5 §3.1.A |
| Endpoint URL | `endpoint_url` | string pointer (nullable) | optional | SPEC-010 v1.5 §3.1.A |
| Provider ECDH public key | `provider_ecdh_public_key` | string base64 | REQUIRED by `parseAuthInitial` | SPEC-008 v0.3 |
| Tier-2 capabilities | `tier2_capabilities` | object `{encrypted_leg: bool, attestation: bool, aead_suites: []string}` | REQUIRED by `parseAuthInitial` | SPEC-008 v0.3 |
| Supported models | `supported_models` | array of strings | optional SPEC-010 field; v1.3 binary emits single-entry default | SPEC-010 v1.5 R-3.1.1 through R-3.1.9 / R-3.6.2 |
| Publishes supported models | `publishes_supported_models` | bool | optional SPEC-010 field | SPEC-010 v1.5 R-3.1.6 / R-3.6.4 |

R-7.8.2 The 11 parser-required data fields in SPEC-010 v1.5 §3.1.A
MUST be treated as required even if a Go struct tag is `omitempty`:
`provider_id`, `hostname`, `model_id`, `model_params_b`, `ram_gb`,
`max_context_tokens`, `max_concurrency`, `throughput_tps_estimate`,
`binary_version`, `provider_ecdh_public_key`, and
`tier2_capabilities`. This is the current coordinator parser contract
per SPEC-010 v1.5 R-3.1.1 through R-3.1.10 / AC-16 and SPEC-001 v1.3
R-6.7.1 / AC-18.10.

R-7.8.3 The optional SPEC-010 fields on the initial-stage frame MUST
populate `Provider.SupportedModels` and `Provider.PublishesSupportedModels`
per §3 Provider data model and SPEC-010 v1.5 R-3.3.1 / R-3.3.2. The
L-1 baseline accepts a v1.3 binary's `supported_models: [model_id]`
single-entry frame and treats it as functionally indistinguishable from
a pre-SPEC-010 binary per SPEC-010 v1.5 §4.1 and SPEC-001 v1.3
AC-18.0.

R-7.8.4 The coordinator MUST apply SPEC-010 field validation in the
order mandated by SPEC-010 v1.5 R-3.1.9: JSON type, per-entry byte
length, array length, normalized duplicate check, then `model_id`
containment. Rejection reason strings MUST trace to SPEC-010 v1.5
AC-17 / AC-22 / AC-23.

#### 7.8.2. Proof-stage frame (P->C)

R-7.8.5 The coordinator MUST accept a v2 proof-stage frame with the
SPEC-010 v1.5 §3.1.C field set and MUST process it through
`parseAuthProof` at `phase4-coordinator/internal/ws/messages.go:391-401`,
per SPEC-010 v1.5 R-3.1.10 and SPEC-001 v1.3 R-6.7.4.

| Field | JSON name | Type | Parser requiredness | Binding source |
|---|---|---|---|---|
| Message type | `type` | string, exactly `"auth_request"` | REQUIRED by frame validator | SPEC-010 v1.5 §3.1.C |
| Protocol version | `version` | int, exactly `2` | REQUIRED by frame validator | SPEC-010 v1.5 §3.1.C |
| Stage | `stage` | string, exactly `"proof"` | REQUIRED by frame validator | SPEC-010 v1.5 §3.1.C |
| Auth attempt ID | `auth_attempt_id` | string | REQUIRED by `parseAuthProof` | SPEC-010 v1.5 R-3.1.10 |
| Provider ID | `provider_id` | string | REQUIRED by `parseAuthProof`; must match initial-stage value | SPEC-010 v1.5 R-3.1.10 |
| Attestation token | `attestation_token` | JSON raw | conditional per Tier-2 negotiation | SPEC-008 v0.3 |
| Supported models | `supported_models` | array of strings | optional SPEC-010 proof-stage field | SPEC-010 v1.5 R-3.1.10 |
| Publishes supported models | `publishes_supported_models` | bool | optional SPEC-010 proof-stage field | SPEC-010 v1.5 R-3.1.10 |

R-7.8.6 The proof-stage `auth_attempt_id` MUST match the
coordinator-generated value emitted in the prior `auth_challenge`, and
`provider_id` MUST match the initial-stage provider ID, per SPEC-010
v1.5 R-3.1.10 and SPEC-001 v1.3 R-6.7.5. Current code enforces the
provider-ID match at `phase4-coordinator/internal/ws/server.go:398`.

R-7.8.7 Proof-stage SPEC-010 fields MUST follow SPEC-010 v1.5
R-3.1.10: absent `supported_models[]` or absent
`publishes_supported_models` is accepted and performs no comparison;
present values MUST match the retained initial-stage values after NFC
normalization and ASCII case-fold per SPEC-010 v1.5 R-3.1.7. Mismatch
MUST be rejected with `auth_response.error.code = "bad_request"` and
reason text containing `"supported_models mismatch between auth_request
stages"` (the exact substring mandated by SPEC-010 v1.5 R-3.1.10
clause 4 and SPEC-010 AC-18(c); this is the locked test oracle).

R-7.8.8 `attestation_token` handling remains bound to SPEC-008 v0.3
§5.3-§5.7 and SPEC-001 v1.3 R-6.7.4. v1.3.5 documents the field
location in the v2 proof-stage frame but adds no encrypted-leg,
attestation, TEE, or Tier-2 expansion beyond current SPEC-008 behavior.

#### 7.8.3. Auth-attempt ID source-of-truth

R-7.8.9 The coordinator MUST generate `auth_attempt_id` only after
successful initial-stage parse, at
`phase4-coordinator/internal/ws/server.go:354`
(`authAttemptID := "auth-" + s.newUUID()`), per SPEC-010 v1.5
R-3.1.10 and SPEC-001 v1.3 R-6.7.5. The coordinator MUST attach this
ID to the outgoing `auth_challenge` frame and MUST expect the proof
stage to echo it verbatim. Implementations MUST NOT trust a
client-supplied `auth_attempt_id` on the initial stage; `parseAuthInitial`
does not read it per SPEC-010 v1.5 §3.1.A.

### 7.9. Auth-attempt lifecycle (NEW in v1.3.5)

SPEC-010 v1.5 §6.2 states that until SPEC-002 v1.3.5 lands,
SPEC-010 R-3.1.10 clauses 1 and 5 are the source of truth for the
auth-attempt retention lifecycle as it interacts with SPEC-010. This
new §7.9 now takes over as the coordinator-side state-management source
of truth. SPEC-010 v1.5 R-3.1.10 clauses 1 and 5 remain the wire-side
binding contract for the SPEC-010 fields.

#### 7.9.1. Lifecycle events

R-7.9.1 On initial-stage parse success, the coordinator MUST generate
`authAttemptID` at `phase4-coordinator/internal/ws/server.go:354` and
compute `challengeExpiresAt := s.now().Add(10 * time.Minute)` at
`phase4-coordinator/internal/ws/server.go:355`, per SPEC-010 v1.5
R-3.1.10 and SPEC-001 v1.3 R-6.7.5.

R-7.9.2 The outgoing `auth_challenge` MUST carry the generated
`auth_attempt_id` and an explicit expiry timestamp derived from
`challengeExpiresAt`, per SPEC-010 v1.5 R-3.1.10.

R-7.9.3 The coordinator MUST retain per-attempt state keyed by the
generated `auth_attempt_id` in `AuthAttemptRetention` per §3 data model
and SPEC-010 v1.5 R-3.1.10. State includes any retained SPEC-010 values,
challenge details, generated ID, `provider_id`, start timestamp, and
expiry timestamp.

R-7.9.4 Per-attempt state MUST be released on any terminal path:
successful proof-stage completion and provider registration,
proof-stage rejection for any reason, expiry timeout, WebSocket
disconnect-before-proof, proof read/parse error, or challenge write
failure. This is the coordinator-side lifecycle takeover from
SPEC-010 v1.5 R-3.1.10 clause 5.

#### 7.9.2. Timeout bound

R-7.9.5 The auth-attempt timeout is 10 minutes, matching
`challengeExpiresAt := s.now().Add(10 * time.Minute)` at
`phase4-coordinator/internal/ws/server.go:355`, per SPEC-010 v1.5
R-3.1.10 and SPEC-001 v1.3 R-6.7.5.

R-7.9.6 Implementations MUST bound aggregate retention map size as a
defensive safeguard per SPEC-010 v1.5 R-3.1.10. Recommended bound:
1024 in-flight auth attempts per coordinator instance; when exceeded,
reject new initial-stage attempts with `auth_response.error.code =
"too_many_auth_attempts"` and a 503-class WebSocket close code drawn
from the existing close-code registry. The current unauthenticated
connection cap (`ws.max_unauthenticated_conn`, default 64 at
`phase4-coordinator/internal/config/config.go:269`) remains an
additional operational bound.

R-7.9.6a When the unauthenticated connection cap is full, the coordinator
MUST NOT refuse a provider upgrade that carries an established provider
token solely because idle unauthenticated sockets hold every slot. It keeps
a separate credential overflow pool of 8 slots for this case. Admission
runs in this order:

1. The `Authorization: Bearer` token MUST have the issued shape (64
   lowercase hex characters, `auth.IsProviderTokenShape`, no I/O);
   otherwise the upgrade is refused with
   `too_many_unauthenticated_connections` as before, with no token-store
   work.
2. An overflow slot MUST be free; otherwise the same refusal.
3. While holding the slot, one read-only query by token hash
   (`auth.Store.EstablishedProviderToken`, no write transaction) MUST find
   an active token that has been used (`last_used_at` set) and was created
   at least 24 hours earlier. Tokens minted through tokenless provisional
   bootstrap (SPEC-003 FR-C9) are new or unused, so freshly minted
   tokens cannot fill the pool; tokens aged past 24 hours remain bounded
   by item 4. A token that fails this
   check releases the slot and gets the same refusal, so unknown and
   provisional tokens never take the SQLite write lock on this path.
4. A provider ID MUST hold at most one overflow slot and get at most one
   overflow admission per 30 s; otherwise the upgrade is closed with
   `too_many_unauthenticated_connections`. A re-dial loop by one provider
   ID therefore holds a slot for at most 3 s of every 30 s.
5. The token then goes through the normal validation
   (`ValidateAndMarkTokenUsed`). If it fails, or resolves to a different
   provider ID, the upgrade is closed with `invalid_token`, and the
   failed attempt does not start that provider's 30 s re-dial wait.
6. A valid token proceeds to the handshake holding the overflow slot until
   the session is accepted. The whole handshake (hello, and for v2 the
   auth_request and proof) MUST finish within 3 s of overflow admission;
   later handshake reads never extend this deadline to
   `ws.handshake_timeout_s`.

The 24-hour rule does not stop a client that prepares many aged
provider IDs in advance: keeping all 8 slots held continuously needs about 80
such IDs (8 slots, each ID holding one for at most 3 s of every 30 s).

The per-IP cap (`ws.max_unauthenticated_conn_per_ip`) applies before
either pool.

#### 7.9.3. Release implementation

R-7.9.7 Retention release MUST be implemented with an
auth-attempt-scoped `defer releaseRetention(authAttemptID)` installed
immediately after retention entry creation and before `auth_challenge`
emission, per SPEC-010 v1.5 R-3.1.10 clause 5. The release call MUST
live at the auth-attempt scope between initial-stage parse acceptance
and final session registration, not only in session-level
`handleDisconnect`, so pre-proof failures release state synchronously.

R-7.9.8 The L-1 baseline presence gate from SPEC-010 v1.5 R-3.1.10
clause 1 remains binding: if an initial-stage frame has neither
`supported_models` nor `publishes_supported_models` present, the
coordinator MUST NOT create SPEC-010 retention state, MUST NOT install
the SPEC-010 retention defer, and MUST NOT increment retention metrics.

### 7.10. Audit-log infrastructure (NEW in v1.3.5)

SPEC-002 v1.3.4 does not currently define a normative audit-log
infrastructure section. SPEC-005 v0.3 documents the `request_log` table
for per-request accounting and billing; this section adds a separate
operator-action audit log for coordinator-observed operator-side
actions. v1.3.5 defines one event type: `operator_model_swap`.

#### 7.10.1. Audit-log table requirement

R-7.10.1 The coordinator MUST persist audit-log entries to a durable
store for SPEC-011 operator-side events per SPEC-011 v0.5 §3.6
R-3.6.1 / R-3.6.2. Implementations SHOULD use SQLite, matching
`request_log` storage, with this schema:

```sql
CREATE TABLE audit_log (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    ts_utc TEXT NOT NULL,
    event_type TEXT NOT NULL,
    provider_id TEXT,
    payload_json TEXT NOT NULL
);
CREATE INDEX idx_audit_log_ts_utc ON audit_log(ts_utc);
```

Since v1.6.15 the table has no `provider_id` or `event_type` index: no query
reads them, and startup drops them where an earlier release created them
(SPEC-022 R-15.10). An ad hoc forensic query by those columns scans the
table.

R-7.10.2 `ts_utc` MUST be RFC3339 in UTC. `payload_json` MUST be a
well-formed JSON object whose schema depends on `event_type`. The
retention policy follows §7.7 / §13 `storage.audit_log_retention_days`
with default 90 days (minimum 90), per SPEC-011 v0.5 §3.6 R-3.6.1 /
R-3.6.2 and SPEC-002 v1.3.5 AC-K.14.

R-7.10.2a (v1.6.19) The settlement receipt audit database
(`coordinator-audit.db`, SPEC-022 R-11.1.1) keeps only its active period
hot and satisfies the retention window from closed period archives:

1. A daily rotation moves the rows of whole UTC days older than
   `storage.audit_log_hot_days` (default 7, at least 1, at most
   `audit_log_retention_days`) out of the hot file. It writes them to an
   archive in `storage.audit_log_archive_dir` (default `audit-archive` next
   to the audit database): gzip-compressed JSON lines holding every column
   of every row, with a sidecar manifest of the file's SHA-256, byte size,
   and row counts. The archive format and its verification are the ones
   settled-evidence retention uses (SPEC-022 R-15.3, R-15.4).
2. No row is deleted until the archive was re-read and verified: SHA-256
   and byte size equal the manifest, every line parses, and the row counts
   match. Deletion re-reads the verified file, requires each block of rows
   to match its digest from the verified pass, and deletes a row only while
   the live row equals its archived copy column for column. A row that
   changed stays hot and is archived again as it now is. A run that stops
   early resumes the same archive.
3. The rotation refuses to write an archive while the archive filesystem is
   below the settled-evidence retention free-space floor
   (`billing.retention.archive_min_free_bytes` /
   `archive_min_free_percent`), and re-checks it as the archive grows.
4. Each archive is recorded in `audit_log_archives` in the audit database
   (file, SHA-256, size, row count, first and last UTC day, status). An
   archive whose last day is older than `audit_log_retention_days` is
   removed together with its manifest.
5. Rows leave this database only through a verified archive; the generic
   pruner does not run on it. A row past `audit_log_retention_days` that a
   rotation has not archived yet is archived by the next run (oldest first)
   and its archive removed with the expired ones. The rotation shares the
   settled-evidence retention run budget and pacing; its settings apply at
   coordinator start. The money-database `audit_log` (operator swap,
   receipt rotation, and billing admin events) keeps the existing pruner and
   is not rotated.

`coordinator-cli audit-log-archive verify --archive <file>` re-verifies an
archive from the file alone.

#### 7.10.2. `operator_model_swap` event type (NORMATIVE)

R-7.10.3 Per SPEC-011 v0.5 §3.6 R-3.6.1 through R-3.6.6, the
coordinator MUST emit `operator_model_swap` when a SPEC-011 warm swap
completes under the §7.1 ApplyHeartbeat REPLACEMENT emission gate
(R-7.1.6), subject to the conditional-emission rule in R-7.10.10 below.
The payload schema is byte-for-byte SPEC-011 v0.5 §3.6 (LOCKED) — field
names, types, and units are NORMATIVE and MUST NOT be renamed or
restructured:

```json
{
  "event": "operator_model_swap",
  "ts": "2026-06-06T14:23:09.123Z",
  "provider_assigned_id": "p_01HK4Z3VYE...",
  "from_model_id": "mlx-community/Qwen2.5-7B-Instruct-4bit",
  "to_model_id": "mlx-community/Llama-3.1-8B-Instruct-4bit",
  "from_model_hash": "a3f1b2c8d4e5f6090807060504030201f0e1d2c3b4a5968778695a4b3c2d1e0f",
  "to_model_hash": "9e8d7c6b5a4f3e2d1c0b9a8f7e6d5c4b3a2f1e0d9c8b7a6f5e4d3c2b1a0f9e8d",
  "loading_window_ms": 18243,
  "hash_verification_result": "hash_verified",
  "drain_inflight_count_estimate": 2
}
```

R-7.10.4 Payload field requiredness, per SPEC-011 v0.5 R-3.6.1 /
R-3.6.2:
- **REQUIRED (8 fields):** `event`, `ts`, `provider_assigned_id`,
  `from_model_id`, `to_model_id`, `to_model_hash`,
  `loading_window_ms`, `hash_verification_result`.
- **OPTIONAL (2 fields):** `from_model_hash` (MAY be empty string
  or null if the prior `model_hash` was not recorded);
  `drain_inflight_count_estimate` (MAY be omitted;
  observability-only).

Coordinator MUST populate the REQUIRED fields and MAY omit the
OPTIONAL fields. No other top-level keys are part of the v1.3.5
contract; future event types or future payload extensions are out of
scope per §7.10.3.

R-7.10.5 The `provider_assigned_id` field MUST be the per-session
coordinator-issued `AssignedID` (see `Provider.AssignedID` in the
data model), NOT the operator-issued `provider_id`. This matches the
SPEC-011 v0.5 §3.6 example payload semantics and SPEC-002's existing
distinction between operator-issued `provider_id` and per-session
`assigned_id`.

R-7.10.6 `loading_window_ms` MUST be computed as the wall-clock
duration (integer milliseconds) from the FIRST observed heartbeat
with `loading: true` to the FIRST observed heartbeat with
`loading: false` carrying the new `model_id`, using the coordinator
clock (NOT provider-reported timestamps), per SPEC-011 v0.5 R-3.6.3.
Implementations MUST record the loading-start timestamp on the
`Provider` struct when the LEGACY-or-SPEC-011-PATH heartbeat first
flips `LastLoadingState` from `false` to `true`, and compute the
duration at swap-completion emission time.

R-7.10.7 `hash_verification_result` MUST be exactly one of SPEC-008
v0.3 §5.5's five states — `"hash_verified"`, `"hash_mismatch"`,
`"hash_invalid"`, `"uncatalogued"`, `"catalog_unavailable"` — per
SPEC-011 v0.5 R-3.6.4. No sixth state is permitted. The value MUST
be derived from the SPEC-008 Pillar A re-verification run in §7.1
R-7.1.5.

R-7.10.8 The `operator_model_swap` event MUST be emitted EXACTLY ONCE
per completed swap, enforced by the §7.1 R-7.1.6 `LastLoadingState`
sticky reset, per SPEC-011 v0.5 R-3.3.5 / R-3.6.3 / AC-20. Emission
MUST be best-effort: audit-log write failure MUST NOT block heartbeat
processing or trigger a provider drop. Failures MUST be logged at
WARN level with the full payload available in process logs for
forensic recovery.

R-7.10.9 **F-1.5 payload invariants (per SPEC-011 v0.5 R-3.6.5).**
The `operator_model_swap` payload MUST NOT include `conv:` prefixed
strings, raw `account_id` values, sticky session identifiers, buyer
prompt text, or any input that could feed sticky derivation. This is
the L-6 F-1.5 survivability invariant inherited from SPEC-006 v0.8.1
and MUST be enforced by static review (grep for the prohibited
substrings against payload-building code) plus a runtime regression
test that asserts the payload of a real swap event contains none of
the prohibited tokens.

R-7.10.10 **Conditional emission (per SPEC-011 v0.5 R-3.6.6 + §3.8
C.2.2 outline decision).** The `operator_model_swap` event fires
ONLY when the coordinator observed the `loading: true → loading: false`
transition on a CONNECTED WS session. If the WS dropped during the
loading window (per SPEC-011 v0.5 §3.8) and the provider reconnected
AFTER the swap completed, the first heartbeat on the new session
arrives with the new `model_id` and `loading: false` but WITHOUT a
preceding `loading: true` on the current session — in that case NO
`operator_model_swap` event fires. This is the documented
observation-only audit invariant; operators who require complete
swap audit history MUST keep WS sessions alive during swaps
(typical load: 20-30 seconds; WS sessions are persistent and rarely
drop on that scale per SPEC-011 v0.5 §3.6 prose). Reconnect during
load (first post-reconnect heartbeat has `loading: true` with the
OLD `model_id`) DOES re-establish the `LastLoadingState` sticky on
the new session, so a subsequent `loading: false` heartbeat with the
new `model_id` WILL emit the event normally per SPEC-011 v0.5
§3.6 R-3.6.6 rationale block.

#### 7.10.3. Future event types

R-7.10.11 The audit-log infrastructure MAY support additional event
types in future revisions, but v1.3.5 ships exactly one normative event
type, `operator_model_swap`, per SPEC-011 v0.5 §3.6 R-3.6.1 through
R-3.6.6. No SPEC-005 billing or request-log semantics are changed by
this section.

---

## 8. Dependencies and references

### 8.1. Direct dependencies

| Dependency | License (SPDX) | Version pin | Purpose |
|---|---|---|---|
| Go | BSD-3-Clause | 1.22+ | Language runtime |
| [github.com/gobwas/ws](https://github.com/gobwas/ws) | MIT | v1.4.0 | WebSocket server (zero-alloc upgrade) |
| [github.com/go-chi/chi/v5](https://github.com/go-chi/chi) | MIT | v5.1.0 | HTTP routing (lightweight, stdlib-compatible) |
| [modernc.org/sqlite](https://gitlab.com/cznic/sqlite) | BSD-3-Clause | v1.33.0 | Pure-Go SQLite (no cgo, no C compiler needed) |
| [github.com/rs/zerolog](https://github.com/rs/zerolog) | MIT | v1.33.0 | Structured JSON logging |
| [github.com/google/uuid](https://github.com/google/uuid) | BSD-3-Clause | v1.6.0 | UUID generation for request IDs and assigned IDs |
| [gopkg.in/yaml.v3](https://github.com/go-yaml/yaml) | MIT | v3.0.1 | YAML config file parsing |

**Runtime requirements:** Go 1.22+, Linux amd64 (deployment target).
Cross-compilation from macOS: `GOOS=linux GOARCH=amd64 go build`.

**Deployment:** a shared single VPS (the v1 target). The coordinator runs
on a different port than the services already on that host.
Managed by systemd. TLS termination by Caddy reverse proxy.

**These are the required v1.0.1 pins.** The build session may bump only
with an explicit entry in `phase4-coordinator/implementation-notes.html`
documenting the new version, commit SHA, and a brief rationale (e.g.,
"security patch", "API I depend on shipped"). A bump without an entry is
a deviation that should be flagged on review.

### 8.2. Reference hygiene — strict clean-room for d-inference

This section is adapted from SPEC-001 § 7.2 with coordinator-specific
additions (Go-specific permitted dependencies and SQLite-related
references). The substantive policy is identical to SPEC-001 § 7.2.
Same policy applies
to the coordinator.

PROHIBITED references for this spec and the Phase 4 coordinator build:
- The d-inference GitHub repository
  (https://github.com/Layr-Labs/d-inference)
- Any d-inference source files, including the README and config files
- Any third-party analyses that quote or reproduce d-inference source
- Reverse-engineered analyses of any compiled Darkbloom binary

Reason: the DARKBLOOM LICENSE AGREEMENT (Eigen Labs, Inc., copyright
2026; SPDX NOASSERTION; canonical URL
https://github.com/Layr-Labs/d-inference/blob/master/LICENSE as
inspected 2026-05-27) explicitly prohibits in Section 3 the use of the
Software to "provide, operate, or enable any hosted service, platform,
marketplace, or product that offers AI inference coordination, private
inference services, or decentralized compute marketplace capabilities
that compete with Darkbloom." Mac Provider fits this description.

PERMITTED references:
- Darkbloom / Eigen Labs published academic papers (cite by URL/DOI)
- Darkbloom blog posts, conference talks, marketing pages (public)
- Third-party reviews that do NOT reproduce d-inference source
- SPEC-001 (this repo) — the Phase 3 binary spec
- Phase 1 results, Phase 2 decision criteria, harness.py
- OpenAI API reference
- WebSocket protocol RFC 6455
- Go standard library documentation
- Library documentation for dependencies listed in 8.1

Patent analysis: same as SPEC-001. Darkbloom holds patents around their
privacy/attestation model. Tier 1 of the coordinator does not implement
that model; Tier 2 hooks are designed-in but unimplemented. Patent risk
analysis for Tier 2 is deferred to its eventual SPEC.

If during implementation you are uncertain how Darkbloom solved a
problem, STOP and add an open question to
`implementation-notes.html`. Do not resolve it by reading their source.

### 8.3. Public spec sources

- SPEC-001 v1.1.1 (this repo) — Phase 3 binary protocol contract
- [OpenAI API reference](https://platform.openai.com/docs/api-reference/chat)
  — chat completions request/response schema
- [WebSocket protocol RFC 6455](https://tools.ietf.org/html/rfc6455)
  — wire protocol
- [HuggingFace model card schema](https://huggingface.co/docs/hub/model-cards)
  — model ID conventions

### 8.4. Internal sources

- `specs/SPEC-001-phase3-binary.md` — wire protocol contract
- `beta/DECISION_CRITERIA.md` — Phase 2 decision log
- `beta/harness.py` — first buyer implementation
- `beta/PHASE2_UPGRADED_PLAN.md` — routing mode evolution
- `docs/legacy/phase1/PHASE1_REPORT.md` — Phase 1 evidence

---

## 9. SPEC-001 protocol compatibility

Coverage matrix listing every message in SPEC-001 section 6.5 and the
corresponding SPEC-002 coverage.

| SPEC-001 section 6.5 message | Direction | SPEC-002 coverage | Notes |
|---|---|---|---|
| `hello` | P->C | FR-P1, FR-P2, FR-P12, FR-P13 | Validate fields, check auth, check tier, register in pool |
| `hello_ack` | C->P | FR-P2 | Coordinator generates assigned_id, sets heartbeat interval |
| `heartbeat` | P->C | FR-P4, FR-P8 | Update pool state; detect wake events from heartbeat gaps |
| `state_update` | P->C | FR-P5 | Update state, adjust routing eligibility |
| `drain_status` | P->C | FR-P6 | Log progress, expect WebSocket close on "complete" |
| `preflight` | C->P | FR-P7, FR-B5, FR-R5 | Sent before routing large requests; 5s timeout |
| `preflight_ack` | P->C | FR-P7, FR-R5 | Accept or reject; rejection reasons per SPEC-001 |
| `drain` | C->P | FR-P9, FR-O3 | Sent on coordinator shutdown or operator blacklist |
| `warm_up` | C->P | FR-P8 | Sent after wake detection (heartbeat gap > 120s) |
| `nak` | P->C | § 7.1 (receive from provider) | Informational; coordinator logs at warn, does not disconnect provider |
| (WS close, not nak) | C→provider close | FR-P2, FR-P13 | Coordinator rejects invalid provider connections via WebSocket close codes 4001–4005 / 4429 (see FR-P13 table). SPEC-001 § 6.5 does not define a C→P `nak` direction; coordinator never sends one. |

**Verification:** Every message type in SPEC-001 section 6.5 maps to at least
one FR in SPEC-002. No gaps.

---

## 10. Phase 1 + Phase 2 findings that SPEC-002 must encode

### D1 — 502 vs 530 routing distinction

**Observation:** M4 sleep transition produced HTTP 502 (Cloudflare
tunnel up, mlx_lm.server down, persisted ~14 min) then HTTP 530 (full
tunnel disconnect). Tunnel API `conns_active_at` lagged actual
buyer-visible failure.

**SPEC-002 encoding:**
- **FR-P11** (failure mode distinction): Coordinator distinguishes
  WebSocket disconnect (530-equivalent) from HTTP 502 on routed
  requests. Different recovery strategies for each.
- **FR-P10** (disconnect detection): Grace period allows transient
  reconnection without pool removal.
- **Explicit rejection of `cfd_tunnel` polling.** The Phase 2 decision
  log suggested the coordinator could poll Cloudflare's tunnel API
  (`conns_active_at` field) to predict imminent provider drops. SPEC-002
  v1 deliberately does NOT do this. Rationale: (a) Cloudflare's API is
  rate-limited and would require credential management; (b) our own
  WebSocket health + per-request HTTP signals are sufficient for v1
  routing decisions; (c) `conns_active_at` lags actual buyer-visible
  failure by minutes anyway. Accepted failure mode: the coordinator may
  route to a provider in the brief window between `cloudflared` losing
  edge connection and the WebSocket close being detected (≤ heartbeat
  interval, ~15s). That window manifests as HTTP 502/530 on the routed
  request and is handled by FR-P11.
- **Literal HTTP 530** (Cloudflare-edge "tunnel daemon disconnected" code,
  observed directly on a routed buyer request) is treated as a distinct
  normative signal per FR-P11: mark `unavailable` immediately, log
  `state_update.reason = "http_530_observed"`, and close the active
  provider WebSocket. Removed from pool until the WebSocket reconnects
  with fresh hello. This was previously open question OQ-1; resolved as
  normative in v1.0.2.

### D2 — Post-wake throughput dip

**Observation:** M4 post-wake first request was -12% throughput vs
baseline.

**SPEC-002 encoding:**
- **FR-P8** (warm_up dispatch): Coordinator detects wake events via
  heartbeat gap > 120s and sends `warm_up` command. Provider runs
  synthetic inference before accepting real traffic.
- Coordinator marks provider as `degraded` during warm-up even if the
  provider reports `ready` — Phase 2 data shows the first real request
  is still slower.

### D4 — Capacity-vs-quality routing tradeoff

**Observation:** Llama 3B on M1 8GB (22-25 tok/s) outperformed Qwen 7B
on M4 16GB (17-20 tok/s). Even TTFT favored M1.

**SPEC-002 encoding (scoped to "same model" tradeoff in v1):**
- **FR-R2** (buyer preference header): Among providers serving the
  SAME `model_id`, `X-MacProvider-Pref: fast` selects highest
  `throughput_tps_estimate`; `X-MacProvider-Pref: accurate` selects
  highest `model_params_b` (mostly relevant when one provider runs a
  quantization variant of the same family).
- **FR-R1** (default routing): Uses `throughput_tps_estimate` as a
  tie-breaker among same-model candidates, not `model_params_b`. The
  coordinator does NOT assume bigger hardware = faster.

**Explicitly deferred to SPEC-004 (smart router):** the broader D4
tradeoff — auto-routing between *different model families* (Llama 3B vs
Qwen 7B vs Qwen 14B) by latency/quality preference — requires a
model-class abstraction (aliases like `mlx-fast`, `mlx-balanced`,
`mlx-accurate`) that is properly a SPEC-004 concern. In v1, buyers
choose by exact `model_id` via `/v1/models` discovery, then optionally
refine within that model_id via `X-MacProvider-Pref`.

This means AC-9 in § 11 tests `X-MacProvider-Pref` behavior with two
providers serving the same `model_id` (a deliberately constrained test)
and explicitly does NOT validate cross-model routing.

### D5 — Timeline compression

**Classification:** Process-only. No coordinator behavior. Timeline
compressed from 14 days to 3 days. Phase 3 build started 11 days
sooner. No FR mapping.

### D6 — Phase 4 local acceptance findings (2026-05-28, v1.0.4)

**Source:** AC-2/AC-3/AC-6 closed locally via the Go mock-provider
toolkit at `phase4-coordinator/tools/mockprovider/`. All three findings
are operator-visible properties of the as-built coordinator, not bugs
and not FR changes — they are documented here so SPEC-002 prose matches
deployment reality.

**F-1 — Order-sticky routing under equal metrics.** The default sort
(`SlotsFree ASC, Throughput DESC, connected_at ASC`) is stable and slot
counts are decremented only on heartbeat tick. With two identical
providers in steady state, every primary key is equal and the
`connected_at` tertiary tiebreak fires every time, so all traffic routes
to whichever provider connected first until metrics diverge. See § 5
"Operator-visible behavior under equal metrics" for the normative
clarification. A future SPEC-004 may introduce a randomized tiebreak
with tolerance ε; v1 deliberately does not, to keep audit logs
reproducible.

**F-2 — Dynamic provider registration is not supported.** A `hello`
whose `provider_id` is not in `config.providers[]` is rejected with WS
close code **4002 `unknown_provider_id`** (already normative in § 7.1 +
FR-P13). The v1.0.4 clarification: this means every provider that may
ever connect to a given coordinator instance MUST be enumerated in the
operator's static config map before its first connection attempt;
adding a new provider requires editing the config and restarting (or
SIGHUP, when implemented). v1 does NOT support on-the-fly registration,
auto-discovery, or provider self-enrollment. This is by design —
operator approval of each `provider_id` is the v1 trust-pool admission
mechanism (per § 2 Tier 1 launch scope). SPEC-005/006 may relax this.

**F-3 — Operator endpoints live on the provider WS port.** All
operator-facing endpoints (`/healthz`, `/poolz`, `/admin/*`) are mounted
on `listen.provider_port` (default 8444), not `listen.buyer_port`
(default 8443). See § 7.4 "Port placement" for the normative
clarification.

**Why these surfaced in Phase 4 but not in spec audits.** All three
were latent in the audited spec text — F-1 was implicit in "stable sort
by connected_at" but not called out as an operator-visible behavior;
F-2 was implicit in close code 4002 but the operational implication for
deployment runbooks was not stated; F-3 was implicit in the architecture
diagram (§ 3) listing operator endpoints inside the same coordinator
box as the WebSocket server, but no section spelled out "same port as
provider WS." The Phase 4 local-acceptance harness made the operator
implications visible by forcing explicit decisions during test-script
authoring. Lesson for future specs: when an audit produces "this is
implicit in section X" answers to operator-runbook questions, prefer
to make the operator-visible behavior explicit in the user-facing
section (§ 5, § 7.4) even when it is a derived consequence of normative
text elsewhere.

### D7 — Static config-map relaxed to provisional tier (v1.1, from SPEC-003 v0.1)

**Source:** SPEC-002 v1.0.4 Finding F-2 + Decision log Entry 18.

**Finding:** F-2's "every provider_id must be in config.providers[]"
blocks supply-side growth beyond operator-vetted partners.

**SPEC-002 v1.1 encoding:**
- FR-P15 (admission tiers): pinned / trusted / provisional / rejected.
- FR-P16 (rate limits): Prevents abuse of relaxed admission.
- § 7.1 (F-2 amendment): Formal relaxation.
- § 7.5 (operator endpoints): promote, reject.

### D8 — Coordinator drain MUST NOT terminate WS-tunneled inference

**Source:** Decision log Entry 15. phase3-binary v1.1.2 called exit()
on coordinator drain. Fixed in v1.1.3.

**SPEC-002 v1.1 encoding:**
- FR-P14 (WS relay): WS-tunneled providers complete in-flight
  inference before closing. Coordinator drain → provider finishes
  responses → WS close → reconnect.
- This is now load-bearing: WS-tunneled providers have no fallback
  path during coordinator drain (unlike pinned providers who serve
  via tunnel).

### D9 — model_id case-insensitive comparison

**Source:** Decision log Entry 18. M1 cron 404 storm from
case-sensitive model_id comparison.

**SPEC-002 v1.1 encoding:**
- § 5 routing algorithm: model match amended from exact string
  equality to case-insensitive comparison. Canonical form preserved
  in storage and GET /v1/models.

### D10 — Coordinator overhead for WS-tunneled path

**Source:** Decision log Entry 14. HTTP-forwarding adds <100 ms. WS-
tunneled adds estimated 10-50 ms on top (JSON serialization,
demultiplexing, SSE reassembly).

**SPEC-002 v1.1 encoding:**
- FR-P14 (WS relay): Validation method in AC-11 measures TTFT for
  WS-tunneled vs HTTP-forwarding. Delta SHOULD be <100 ms.

### D11 — Cross-service request correlation

**Source:** `specs/SPEC-CROSS-006-audit.md`, D-CROSS-3.

**SPEC-002 v1.1.4 encoding (superseded by v1.4.2 R-2 + v1.5.0 below):**
Coordinator honors inbound `X-Request-ID` on buyer `/v1/*` requests,
records it in `request_log`, forwards it as the provider
`inference_request.request_id`, MAY generate a UUID v4 for legacy direct
traffic, and treats propagation gaps as audit findings.

**SPEC-002 v1.4.2 R-2 + v1.5.0 encoding (current):**
Coordinator persists the inbound `X-Request-ID` into
`request_log.external_request_id` (v1.4.2 R-2) and the gateway-
forwarded `X-MacProvider-Account` into `request_log.account_id`
(v1.5.0). Coordinator-internal `request_log.request_id` is
generated locally as a UUID v4 and is the value forwarded to the
provider as `inference_request.request_id`. The composite
`(account_id, external_request_id)` is the cross-service
reconciliation key joining coordinator `request_log` to gateway
`usage_events`; `external_request_id` alone is a logical join
key only and is ambiguous on cross-account collisions after #196.
Direct legacy traffic without either header writes rows with
NULL on both columns and falls back to coordinator-internal
correlation; propagation gaps on either header remain audit
findings.

---

## 11. Acceptance criteria

### Audit category I — production-config gates

**I.1 "Always-non-nil gate" anti-pattern.** Check for code paths gated
by a non-nil pointer or a boolean that is set to the gate-open value
unconditionally in every test setup. A test where the gate is in its
closed state must exist; if the closed-state behavior cannot be
exercised in unit tests, an integration test with the gate configured
closed MUST exist. The 2026-05-28 coordinator hotfix (Decision log Entry
19) is the reference example: `WithTokenValidator(tokenStore)` was
called unconditionally, `s.tokenValidator != nil` was therefore always
true, and no test exercised the "no token validator configured" path.
The production deployment with `auth.require_provider_tokens=false`
then caused unconditional pinned-provider rejection that no audit had
caught. Generalize: every conditional in production code needs at least
one test case for each branch, including the "this branch only fires
when the operator chooses the rare config" branch.

**I.2 "Default-permissive flag in production deployment" anti-pattern.**
Some configuration flags are correctly default-permissive for developer
convenience or backward-compatibility but MUST be set to the restrictive
value for any public production deployment. The flag's default is the
development or cooperative-trust setting; production deployment of
services exposing public interfaces MUST flip these flags as part of
the deployment runbook.

Reference example: `auth.require_provider_tokens` defaults `false` for
the Tier 1 cooperative pool but is a production invariant `true` per
§ 7.7 PG-1.

Auditors of future specs MUST identify default-permissive flags that
need production-invariant counterparts. If a flag's default differs
from its production-correct value, the spec MUST document the
production invariant explicitly using the § 7.7 pattern introduced in
v1.1.5.

### Audit category J — operational-threshold realism

**J.1 Thresholds and timeouts MUST be validated against the slowest
realistic provider/workload, not merely "works as coded."** Confirming a
timeout/threshold fires correctly is necessary but not sufficient; the audit
MUST also ask whether the value is operationally viable for the real fleet.
Reference example: the v1.1.6 missed-heartbeat monitor closed a provider
WebSocket after `heartbeat_interval_s + failover_timeout_s` (35s). The audit
verified the close fired as coded, but 35s was below a single normal
completion on a single-slot MLX provider (a ~0.6 tps box hit it on ~20
tokens), so every non-trivial inference was killed mid-request in production —
a HIGH-severity functional regression the audit passed. (Fixed in v1.1.7 by
activity-based liveness under `pool.heartbeat_miss_threshold_s`.) Generalize:
for every timeout, threshold, retry count, and window, the auditor MUST state
the slowest realistic provider/workload it is measured against and confirm
adequate margin.

**J.2 Cross-component timer relations MUST be checked for ORDERING, not just
presence.** When two components each enforce a timeout on the same operation,
verify the intended ordering, not merely that both are "set." Reference
example: coordinator `routing.request_timeout_s` and gateway
`timeouts.coordinator_request_seconds` were both 300s; equal timers let a
gateway-initiated cancel race the coordinator relay-timeout, so a slow
non-streaming provider could escape FR-P11a breaker attribution (the original
C2 finding). After gateway #760, streaming has a derived ceiling instead of one
flat wall; the deploy-time assertion (`dist/check-deploy-config.sh`) now checks
the streaming relation directly: coordinator `routing.request_timeout_s` and
`provider_http.timeout_s` MUST cover gateway `timeouts.stream_ceiling_max_seconds`,
gateway effective `timeouts.non_stream_request_seconds` MUST be strictly greater
than coordinator `routing.request_timeout_s`, and gateway
`coordinator_header_timeout_seconds` MUST cover
max(`coordinator_admission_seconds`, effective `non_stream_request_seconds`).

**AC-1 through AC-10 must ALL pass for the coordinator to be considered
build-complete. No partial passes. No operator waivers without an
explicit waiver entry in `implementation-notes.html`.**

**AC-1. Provider lifecycle (mock).**
A mock Phase 3 binary connects via WebSocket, exchanges hello/hello_ack,
sends 5 heartbeats at the configured interval, receives a drain command
on coordinator shutdown, sends drain_status, and closes cleanly.

Run by: `phase4-coordinator/scripts/test-provider-lifecycle.sh` (The named script is not in the tree.)

**AC-2. Cooperative batch through coordinator.**
The buyer harness (`beta/harness.py`) with `tunnel_url` pointing at the
coordinator's HTTP endpoint runs a full cooperative batch against a pool
of 2 mock providers. Both mock providers respond with valid
SPEC-001-shaped responses. Result: 100% HTTP 200 from the coordinator.

Run by:
```
cd beta && python harness.py --config config-coord-test.yaml \
  --batch cooperative --verbose
```

The named script is not in the tree.

The build session creates `config-coord-test.yaml` pointing
`tunnel_url` at the coordinator.

**AC-3. Adversarial workloads (mock pool).**
Adversarial workloads (`concurrent_burst_8way`, `retry_storm`,
`malformed_tool_call`) against a pool of 2 mock providers do not crash
the coordinator. `concurrent_burst_8way` traffic is distributed across
both providers. The coordinator remains healthy (passes `/healthz` with
200) within 10 seconds of workload completion. Zero HTTP 500 responses
from the coordinator.

Run by:
```
cd beta && python harness.py --config config-coord-test.yaml \
  --batch adversarial --verbose
```

The named script is not in the tree.

**AC-4. Provider disconnect mid-buyer-request.**
During an in-flight streaming buyer request, the serving provider's
WebSocket disconnects. The coordinator returns a clean error SSE event
to the buyer and closes the stream (not a hang, not a silent retry).
The coordinator remains healthy.

Run by: `phase4-coordinator/scripts/test-provider-disconnect.sh` (The named script is not in the tree.)

**AC-5. Auth flow.**
1. Issue a token via `coordinator-cli issue-token --provider-id <provider_id>`.
2. Connect a mock provider with the issued token — succeeds.
3. Revoke the token via `coordinator-cli revoke-token`.
4. Disconnect and reconnect the mock provider with the revoked token —
   rejected with WS close 4005 `invalid_token`.
5. Issue a token for a different `provider_id`; connect with that token
   while sending the original provider's `hello.provider_id` — rejected
   with WS close 4005 `invalid_token`.

Run by: `phase4-coordinator/scripts/test-auth-flow.sh` (The named script is not in the tree.)

**AC-6. Graceful SIGTERM drain.**
With 3 in-flight buyer requests (streaming), sending SIGTERM to the
coordinator causes it to:
1. Stop accepting new requests.
2. Send drain to all providers.
3. Complete all 3 in-flight requests (or timeout after 30s).
4. Exit with code 0.

No response truncation. No hang.

Run by: `phase4-coordinator/scripts/test-sigterm-drain.sh` — script the
build session must produce as part of AC delivery. Fires 3 streaming
requests, captures PID, sends SIGTERM, asserts all 3 complete and
process exits 0 within 35s.
(The named script is not in the tree.)

**AC-7. 502 degraded recovery.**
1. Mock provider is serving traffic normally.
2. Configure mock provider to return HTTP 502 on the next request.
3. Coordinator marks provider as `degraded`.
4. After 30s backoff, coordinator sends preflight — mock provider
   accepts.
5. Coordinator marks provider as `ready`, resumes routing.

Run by: `phase4-coordinator/scripts/test-degraded-recovery.sh` (The named script is not in the tree.)

**AC-8. 530 reconnection.**
1. Mock provider is serving traffic normally.
2. Mock provider closes WebSocket unexpectedly (no drain).
3. Coordinator marks provider as `unavailable`.
4. Within grace period, mock provider reconnects with new hello.
5. Coordinator registers provider as `ready`, resumes routing.
6. After grace period (second test): coordinator removes provider
   from pool.

Run by: `phase4-coordinator/scripts/test-reconnection.sh` (The named script is not in the tree.)

**AC-8b. Warm-up dispatch on wake.**
1. Mock provider connects, runs normally for 2 minutes (heartbeats every 30s).
2. Mock provider stops sending heartbeats for 130 seconds (>120s gap,
   simulates Mac sleep).
3. Mock provider resumes heartbeats.
4. Assert: coordinator sends `{"type": "warm_up"}` to the provider
   within 5s of the resumption heartbeat.
5. Assert: coordinator marks provider as `degraded` until either (a) the
   mock provider sends `state_update: ready`, or (b) 60s elapse with
   continuous heartbeats — whichever first.
6. Assert: while provider is `degraded`, buyer requests for that
   provider's model are NOT routed to it (FR-R4 filters to `state=ready`
   only). If no other ready provider serves the same model, buyer
   receives 503 `no_provider_available` until this provider exits
   degraded state.

Run by: `phase4-coordinator/scripts/test-warmup-dispatch.sh` (The named script is not in the tree.)

**AC-9. Capacity preference routing.**
Pool has 2 mock providers:
- Provider A: Llama 3B, throughput 25 tok/s, model_params_b 3.0
- Provider B: Qwen 7B, throughput 18 tok/s, model_params_b 7.0

Both serve the same model ID for testing purposes.

1. Request with `X-MacProvider-Pref: fast` routes to Provider A.
2. Request with `X-MacProvider-Pref: accurate` routes to Provider B.
3. Request with no preference routes per utilization (FR-R1).

Run by: `phase4-coordinator/scripts/test-routing-preference.sh` (The named script is not in the tree.)

**AC-10. Operator endpoints.**
1. `GET /healthz` returns 200 with pool size.
2. `GET /poolz` without auth returns 401.
3. `GET /poolz` with valid operator key returns 200 with provider list
   showing both `provider_id` (stable) and `assigned_id` (session) per
   entry.
4. `POST /admin/blacklist` with a valid `provider_id` returns 200 with
   `{status: "draining", provider_id, assigned_id, drain_sent: true}`.
5. **Two-phase observable behavior** (per § 7.4):
   - **Phase 1 (immediate):** within 1s of the blacklist POST, the
     provider's `state` in `/poolz` transitions to `draining`. The
     provider is no longer routed to (FR-R4 filters out non-`ready`).
   - **Phase 2 (deferred):** within 60s — or sooner if the mock provider
     sends `drain_status: complete` — the provider's WebSocket closes
     and the entry disappears from `/poolz` entirely.
6. POSTing `/admin/blacklist` with an unknown `provider_id` returns 404.

Run by: `phase4-coordinator/scripts/test-operator-endpoints.sh` (The named script is not in the tree.)

**AC-FR-B9-MULTI. request_log permits one row per provider attempt.**
A deterministic fixture sends one logical request through two SPEC-004 retry attempts (single account). The assertion is two `request_log` rows sharing the same `(account_id, request_id)` group, with distinct auto-increment `id` values, provider attribution per attempt, and row order within that group defined by `id ASC` under SQLite `IS` clustering (so legacy NULL-`account_id` fixtures cluster identically). No uniqueness constraint may reject the repeated `request_id` within an account.

Run by: `go test ./phase4-coordinator/... -run TestRequestLogMultiAttemptRows`

**AC-FR-B9-ERROR-CODE. request_log preserves SPEC-001 null-usage error codes.**
A deterministic null-usage error fixture returns SPEC-001 `inference_response_end.status="error_model_not_loaded"` with no usage object. The assertion is one `request_log` row whose `error_code` is exactly `error_model_not_loaded`, while success and non-SPEC-001 error paths keep `error_code` NULL.

Run by: `go test ./phase4-coordinator/... -run TestRequestLogErrorCodePopulation`

**AC-FR-B9-TIMING. request_log persists provider TTFT/decode observability.**
A deterministic provider relay fixture delays its first response byte after
provider dispatch completion and completes normally. The assertion is one
`request_log` row with non-NULL `ttft_ms` and non-NULL `decode_ms`, where
`ttft_ms` reflects the provider dispatch-completion to first-byte interval.
A legacy-schema migration fixture asserts pre-migration rows scan NULL for
both columns.

Run by: `go test ./phase4-coordinator/internal/requestlog ./phase4-coordinator/internal/buyer -run 'TestRequestLogMigratesExistingTable|TestM2_1C_RowSequence_HTTPSuccessFirstAttempt|TestB1_RequestLogNoProviderRetryRowDoesNotInheritProviderTiming|TestB1_RequestLogPreDispatchProviderRowDoesNotInheritPriorTiming'`

**AC-11. Provisional admission.**
Connect a mock provider with `provider_id` NOT in `config.providers[]`
and NOT in `rejected_providers`. Coordinator responds with `hello_ack`
containing `tier: "provisional"`. `GET /poolz` shows the provider with
`tier: "provisional"`. Buyer requests are routed to it (with reduced
weight).

Run by: `phase4-coordinator/scripts/test-provisional.sh` (The named script is not in the tree.)

**AC-12. Provisional rate limit.**
Configure `admission.provisional_admission_rate_per_hour: 10`. Connect 11
provisional providers within 60 seconds. First 10 get `hello_ack`.
11th gets WS close code 4008.

Run by: `phase4-coordinator/scripts/test-rate-limit.sh` (The named script is not in the tree.)

**AC-13. admin/promote.**
Connect a provisional provider. `POST /admin/promote/{provider_id}`.
Provider's tier changes to pinned in `/poolz`. Routing weight upgrades
to 1.0 immediately.

Run by: `phase4-coordinator/scripts/test-promote.sh` (The named script is not in the tree.)

**AC-13a. Rewards-trusted quota elevation.**
Given a provider with durable rewards trust
`provider_emission_state.trust_tier='trusted'`, a matching bearer
token, and live proof of a pre-existing durable admission identity key,
provider admission returns
`tier: "trusted"`, `/poolz` shows `tier: "trusted"`, and buyer routing
does not apply the `admission.provisional_quota_per_hour` cap. With the
same provider ID but no matching bearer-authenticated identity, or with
no live proof of the pre-existing durable admission identity key, admission
remains `tier: "provisional"` even if no revoked-token history exists. When
rewards demotes the provider to
`trust_tier='provisional'`, the live non-pinned pool entry changes back
to `tier: "provisional"` through the live callback or bounded trust
reconciliation sweep, and the provisional request quota applies.
When `malibu_emission.writer_dsn` is configured but
`malibu_emission.enabled` is false, admission and reconciliation still use
the rewards DB for read-only trusted-routing lookup and fail closed to
`provisional` on lookup errors. A trusted provider that trips canary
degradation remains degraded and unroutable across reconnects, including a
temporary fail-closed provisional reconnect and later trusted promotion, until
canary recovery clears the sanction.

Run by: `cd phase4-coordinator && go test ./internal/ws -run 'TestAdmissionManagerTrustedTierBypassesProvisionalQuotaByDefault|TestAdmissionManagerTrustedTierHonorsConfiguredQuota|TestRoutingAdmissionTierRequiresAuthenticatedRewardsTrust|TestRoutingAdmissionTierRejectsTrustedQuotaWithoutDurableIdentityProofEvenWithoutRevocation|TestRoutingAdmissionTierRejectsTrustedQuotaAfterLegacyTokenRevocation|TestRoutingAdmissionTierRequiresVerifiedDurableIdentityAfterRevocation|TestIdentityProofMarksOnlyExistingDurableKeyAsQuotaCustody|TestV2DeferredAdmissionAllowsVerifiedTrustedQuotaWhenProvisionalPoolFull|TestRewardsTrustReconciliationDemotesLiveTrustedProvider|TestRewardsTrustReconciliationDemotesTrustedProviderWithoutDurableIdentityProof|TestRewardsTrustReconciliationDemotesTrustedProviderWithRevokedLegacyTokenHistory|TestRewardsTrustReconciliationKeepsVerifiedDurableIdentityAfterRevokedHistory|TestRewardsTrustReconciliationDoesNotPromoteNonBearerSession|TestRewardsTrustReconciliationDemotesProviderAfterRepeatedLookupFailuresWithMixedSuccess|TestRewardsTrustReconciliationSweepDeadlineDemotesUnresolvedTrustedProviders|TestHandleDisconnectClearsRewardsTrustLookupFailure' && go test ./internal/pool -run 'TestRecordCanaryResultHoldsTrustedDegradedAcrossReconnect'`

**AC-14. admin/reject.**
Connect a provisional provider. `POST /admin/reject/{provider_id}`.
Provider receives drain. WS closes. `provider_id` in
`rejected_providers`. Subsequent hello → WS close 4009.

Run by: `phase4-coordinator/scripts/test-reject.sh` (The named script is not in the tree.)

**AC-15. Routing-mode fallback on nak.**
Coordinator dispatches `inference_request` to a mock provider that
responds `nak code=unknown_message_type`. Coordinator marks provider
routing mode `http_forwarding_only`, returns HTTP 503 to buyer.
Subsequent requests to that provider's model are NOT dispatched via
§ 6.6 for the remainder of the WS session.

Run by: `phase4-coordinator/scripts/test-nak-fallback.sh` (The named script is not in the tree.)

**AC-X1 (PG-1). Public-launch provider token gate.**
Deploy the coordinator with `auth.require_provider_tokens=true`.
A pinned provider WebSocket connection without a valid bearer token MUST
receive WS close 4005 `invalid_token` within 2s of upgrade.

Run by:
```
wscat -c wss://coordinator.malibu.tech/ws/provider \
  --execute 'hello-with-pinned-provider-id.json'
```

Expected result: close code 4005 before `hello_ack`. Repeat with
`-H 'Authorization: Bearer <valid-token>'` and the same pinned
`provider_id`; expected result is `hello_ack`.

**AC-X2 (PG-2). Pre-WS-upgrade proxy controls.**
With the § 7.6 proxy limits configured, more than 10 WebSocket upgrade
attempts per minute from one source IP MUST receive HTTP 429 from the
proxy before the request reaches the coordinator process.

Run by:
```
for i in $(seq 1 16); do
  curl -sk -o /dev/null -w '%{http_code}\n' \
    -H 'Connection: Upgrade' -H 'Upgrade: websocket' \
    https://coordinator.malibu.tech/ws/provider
done
```

Expected result: at least one `429` after the configured burst is
exhausted, and coordinator logs contain no matching provider-upgrade
attempt for the rate-limited requests.

**AC-X3 (PG-3). Provisional admission rate limit.**
With `admission.provisional_admission_rate_per_hour=10`, the 11th new
provisional provider admission in one hour MUST be rejected with WS
close 4008 `provisional_rate_limited`.

Run by: `phase4-coordinator/scripts/test-rate-limit.sh` (The named script is not in the tree.)

Expected result: first 10 unknown provider IDs get `hello_ack`; the
11th gets close code 4008.

**AC-X4 (PG-4). Pinned-only unknown-provider rejection.**
With `admission.pinned_only=true`, a hello with an unknown `provider_id`
MUST receive WS close 4009 `banned` within 2s. Provisional admission
MUST NOT fire, and no provisional record may be created.

Run by:
```
phase4-coordinator/scripts/test-provisional.sh \
  --pinned-only --expect-close-code 4009 --expect-no-record
```

The named script is not in the tree.

Expected result: close code 4009 and no new row in the provisional
provider listing.

**AC-X5 (PG-5). Provisional-admission pressure alert.**
When provisional admissions exceed 50% of
`admission.provisional_admission_rate_per_hour` in any rolling
10-minute window, the coordinator MUST emit a WARN log line with event
name `provisional_admission_pressure`.

Run by:
```
phase4-coordinator/scripts/test-rate-limit.sh --count 6 --limit 10
journalctl -u macprovider-coordinator --since -10m \
  | grep 'provisional_admission_pressure'
```

The named script is not in the tree.

Expected result: a WARN-level log line containing
`provisional_admission_pressure`, `rolling_10m_count`, `limit_per_hour`,
and `threshold_count`.

### Audit category K — SPEC-010 / SPEC-011 coordinator absorption

**AC-K.0 L-1 baseline coordinator handling.**
A v1.3 binary invoked with neither `--supported-models` nor
`--enable-warm-swap` registers with the v1.3.5 coordinator and is
processed byte-identical to a pre-SPEC-010/SPEC-011 binary: v2
`auth_request` initial-stage frame with single-entry
`supported_models: [model_id]` is accepted; `Provider` struct has
`SupportedModels = [model_id]` and `PublishesSupportedModels = false`;
`/v1/status` for this provider OMITS the `supported_models` field;
heartbeat without `model_hash` / `loading` triggers the LEGACY PATH of
ApplyHeartbeat (clear hash on `ModelID` change). Traces to SPEC-010
v1.5 AC-2 + AC-21, SPEC-011 v0.5 AC-18, and SPEC-001 v1.3 AC-18.0.

**AC-K.1 SPEC-010 catalog opt-in echo.**
A v1.3 binary registered with `supported_models: [A, B, C]` and
`publishes_supported_models: true` MUST cause `/v1/status` for this
provider to include `"supported_models": ["A", "B", "C"]`. Traces to
SPEC-010 v1.5 AC-1 + AC-21 and SPEC-001 v1.3 AC-18.1.

**AC-K.2 SPEC-010 catalog opt-in suppressed echo.**
A v1.3 binary registered with `supported_models: [A, B, C]` but
without `publishes_supported_models: true` MUST cause `/v1/status` for
this provider to OMIT the `supported_models` field. Traces to SPEC-010
v1.5 R-3.3.3 / AC-21.

**AC-K.3 v2 `auth_request` proof-stage retention.**
A v1.3 binary's proof-stage frame that omits `supported_models[]` MUST
be accepted (no comparison performed). A proof-stage frame that
includes `supported_models[]` MUST be compared byte-identical to the
initial-stage value after NFC normalization + ASCII case-fold per
SPEC-010 v1.5 R-3.1.7. Mismatch MUST be rejected with
`auth_response.error.code = "bad_request"` and reason text containing
the exact substring `"supported_models mismatch between auth_request
stages"` (the locked SPEC-010 v1.5 R-3.1.10 clause 4 + AC-18(c) test
oracle). Traces to SPEC-010 v1.5 R-3.1.10 / AC-18(c).

**AC-K.4 Auth-attempt expiry.**
A binary that completes the initial-stage handshake but disconnects
before sending the proof-stage frame MUST cause the coordinator to
release the auth-attempt retention state within 10 minutes, matching
`phase4-coordinator/internal/ws/server.go:355` `challengeExpiresAt`.
Traces to SPEC-010 v1.5 R-3.1.10 clauses 1 and 5 / AC-18 and
SPEC-002 v1.3.5 §7.9.

**AC-K.5 Auth-attempt release on disconnect-before-proof.**
A binary that completes initial-stage and then drops the WebSocket
before sending proof-stage MUST cause IMMEDIATE release of the
auth-attempt retention, not wait for the 10-minute timeout. Traces to
SPEC-010 v1.5 R-3.1.10 clause 5 / AC-18(f) and SPEC-002 v1.3.5 §7.9.

**AC-K.6 ApplyHeartbeat LEGACY PATH.**
A v1.3 binary without `--enable-warm-swap` (emits heartbeat without
`model_hash` field) that changes `ModelID` between heartbeats MUST
cause the coordinator to clear `Provider.ModelHash` and set
`Provider.HashStatus = HashStatusUncatalogued` per the locked v1.3.4
behavior at `phase4-coordinator/internal/pool/provider.go:420-432`.
Traces to SPEC-011 v0.5 §6.2 D2.1 fix (LEGACY PATH) and SPEC-011 v0.5
AC-19.

**AC-K.7 ApplyHeartbeat SPEC-011 PATH.**
A v1.3 binary with `--enable-warm-swap` (emits heartbeat with
`model_hash` field) that changes `ModelID` between heartbeats MUST
cause the coordinator to: (a) UPDATE `Provider.ModelHash` to the new
value (not clear); (b) run SPEC-008 v0.3 §5.3-§5.6 Pillar A
re-verification; (c) populate `Provider.HashStatus` from the
verification result; (d) emit `operator_model_swap` audit-log event per
§7.10 IF the prior heartbeat had `loading: true`. Traces to SPEC-011
v0.5 §6.2 D2.1 fix (SPEC-011 PATH) and SPEC-011 v0.5 AC-10 + AC-13 +
AC-20.

**AC-K.8 ApplyHeartbeat path selection by field presence.**
A SPEC-011 binary that omits `model_hash` from a single heartbeat
(e.g. transient bug) MUST be handled by the LEGACY PATH for that
heartbeat. There is no sticky path; path selection is per-heartbeat
based on field presence. Traces to SPEC-002 v1.3.5 R-7.1.3 /
R-7.1.4 and SPEC-011 v0.5 AC-18 + AC-19.

**AC-K.9 `operator_model_swap` exactly-once emission.**
A completed warm swap MUST cause EXACTLY ONE `operator_model_swap`
audit-log row, not one per heartbeat after swap completion. Traces to
SPEC-002 v1.3.5 R-7.1.6 / R-7.10.8 (`LastLoadingState` sticky) and
SPEC-011 v0.5 AC-20.

**AC-K.10 `operator_model_swap` payload schema (REQUIRED/OPTIONAL keys).**
Every emitted `operator_model_swap` row MUST have a `payload_json`
field that parses as a JSON object containing:
- The 8 REQUIRED keys per §7.10 R-7.10.4 / SPEC-011 v0.5 R-3.6.1:
  `event` (value `"operator_model_swap"`), `ts` (RFC3339 UTC),
  `provider_assigned_id` (per-session assigned ID, not operator-
  issued provider_id per R-7.10.5), `from_model_id`, `to_model_id`,
  `to_model_hash` (raw 64-char lowercase hex), `loading_window_ms`
  (int, coordinator-clock per R-7.10.6), and `hash_verification_result`
  (exactly one of the 5 SPEC-008 §5.5 enum values per R-7.10.7).
- The 2 OPTIONAL keys per §7.10 R-7.10.4 / SPEC-011 v0.5 R-3.6.2:
  `from_model_hash` (MAY be empty/null), `drain_inflight_count_estimate`
  (MAY be omitted).
- NO other top-level keys (key drift = AC fail). v1.3.5 ships
  exactly one event type per §7.10.3.
Traces to SPEC-011 v0.5 §3.6 R-3.6.1 / R-3.6.2 and AC-20.

**AC-K.11 `operator_model_swap` payload F-1.5 invariants.**
The emitted `payload_json` MUST NOT contain any `conv:` prefixed
string, raw `account_id` value, sticky session identifier, buyer
prompt text, or any input that could feed sticky derivation. Test
oracle: a static grep against payload-building code AND a runtime
regression test that captures a real swap event payload and asserts
the absence of each prohibited substring. Traces to SPEC-002 v1.3.5
R-7.10.9 and SPEC-011 v0.5 R-3.6.5.

**AC-K.12 `operator_model_swap` conditional emission (WS-drop).**
A v1.3 binary that begins a swap (heartbeat with `loading: true`),
loses its WebSocket mid-load, completes the swap locally, and
reconnects with `loading: false` carrying the new `model_id` MUST
NOT cause an `operator_model_swap` event to be emitted (no
`loading: true` is observed on the new session). A binary that
reconnects DURING the load (first post-reconnect heartbeat has
`loading: true` with the OLD `model_id`) and then completes the
swap on the new session MUST cause exactly one
`operator_model_swap` event on swap completion (the new session
re-establishes the `LastLoadingState` sticky). Traces to SPEC-002
v1.3.5 R-7.10.10 / R-7.1.6 and SPEC-011 v0.5 R-3.6.6.

**AC-K.13 Audit-log write failure tolerance.**
A simulated SQLite write failure during `operator_model_swap` emission
MUST NOT block heartbeat processing OR cause a provider drop; the
failure MUST be logged at WARN level with the full payload. Traces to
SPEC-002 v1.3.5 R-7.10.8 and SPEC-011 v0.5 AC-20.

**AC-K.14 Audit-log retention.**
Rows older than `storage.audit_log_retention_days` (default 90) MUST be
pruned by the existing coordinator pruner, extended from the §7.7
pruner pattern. In the settlement receipt audit database, rows leave the
hot file only into a verified closed period archive (R-7.10.2a), and an
archive is removed once its last day is older than the retention window. Traces to SPEC-002 v1.3.5
§7.10.1 and SPEC-011 v0.5 AC-20.

**AC-K.15 SPEC-010 validation-order pass-through.**
The coordinator's v2 `auth_request` initial-stage parser MUST apply
SPEC-010 field validation in the order mandated by SPEC-010 v1.5
R-3.1.9 (JSON type → per-entry byte length → array length → normalized
duplicate check → `model_id` containment). Each ordered validation
failure MUST surface the corresponding locked SPEC-010 reason-text
substring on first-failure (each substring quoted verbatim on its own
line so test-oracle grep can match without spanning line wraps):
- AC-17 per-entry byte length: `"supported_models entry exceeds 256 bytes"`
- AC-22 array length: `"supported_models exceeds 64 entries"`
- AC-23 normalized duplicate: `"supported_models contains duplicate entries"`
- R-3.6.3 / R-3.1.9 `model_id` containment: pre-flight oracle per §6.2 of SPEC-010 v1.5
Traces to SPEC-002 v1.3.5 R-7.8.4 and SPEC-010 v1.5 R-3.1.9 / AC-17 /
AC-22 / AC-23.

**AC-K.16 Auth-attempt retention-bound rejection.**
When the in-flight auth-attempt count reaches the §7.9.2 R-7.9.6
defensive bound (recommended 1024), a new initial-stage frame MUST be
rejected with `auth_response.error.code = "too_many_auth_attempts"`
and a 503-class WebSocket close drawn from the existing close-code
registry. The rejection MUST occur BEFORE creating a new retention
entry (no off-by-one growth past the bound). Traces to SPEC-002 v1.3.5
R-7.9.6 and SPEC-010 v1.5 R-3.1.10 (defensive-bound rationale).

**AC-K.17 Audit-log table schema + `ts_utc` format.**
Coordinator startup migrations MUST create the `audit_log` table with
exactly the §7.10.1 R-7.10.1 column list (`id`, `ts_utc`, `event_type`,
`provider_id`, `payload_json`) and the index `idx_audit_log_ts_utc`. Since
v1.6.15, startup drops `idx_audit_log_provider_id` and
`idx_audit_log_event_type` where they exist. Every persisted `ts_utc` value MUST be a
valid RFC3339 string in UTC (with `Z` suffix or `+00:00`); non-UTC or
non-RFC3339 values MUST NOT be written. Traces to SPEC-002 v1.3.5
R-7.10.1 / R-7.10.2.

---

## 12. Open questions for operator

**Defaults already chosen (no longer open):**

- **Provider endpoint discovery:** static `provider_id → endpoint_url`
  config map in coordinator. No SPEC-001 amendment. (See § 3, FR-P3,
  FR-P12.)
- **Provider auth on WebSocket upgrade:** optional in v1; trust comes
  from static config admission. (See FR-P1, FR-P12.)
- **TLS in front of coordinator:** Caddy with Let's Encrypt automatic
  HTTPS. (See NFR-Security in § 6.)
- **Provider token format (when used in path B):** opaque 32-byte
  random, hex-encoded. (See § 7.3.)
- **SQLite backup:** daily file copy via cron + rsync to operator. (See
  § 7.3 storage + NFR-Reliability.)
- **Buyer auth in v1:** none; trust delegated to the marketplace seller
  integration (SPEC-003). Buyer API keys are SPEC-006 scope.

No open questions remain from v1.0.x. v1.0.2 resolved all prior open items into
normative requirements (see FR-P11 for the HTTP 530 handling that was
previously OQ-1).

**OQ-6. How to surface tier=provisional to buyers.** _RESOLVED 2026-06-26 (`docs/OPEN_QUESTIONS.md` triage): closed — the "do NOT surface" current position has held for a year with no buyer signal demanding tier visibility. Router weight already handles QoS. Revisit only if a buyer use case for routing control surfaces in writing._
Current design: the tier is invisible to buyers. A buyer cannot
distinguish a response from a pinned provider vs a provisional
provider. Should the coordinator add an `X-MacProvider-Tier` response
header?

**Current position:** Do NOT surface tier to buyers in v1. Buyers
should not need to care — the coordinator's routing weight handles
quality-of-service differentiation. If a buyer wants to avoid
provisional providers, they can pin to a specific provider via
`X-MacProvider-Provider`. Adding a tier header creates an implicit
SLA promise that is premature for v1.

**OQ-7. Version enforcement for provisional providers.**
Should the coordinator refuse to route to providers running versions
older than `recommended_binary_version`? Current position: no
enforcement in v1 — the nudge is informational. Enforcement risks
rejecting all provisional providers simultaneously on version bump.

**OQ-8. Automatic persistence of promotions.**
`POST /admin/promote` (§ 7.5) is runtime-only — the operator must
also edit `coordinator.yaml`. Should the coordinator automatically
append to `coordinator.yaml`?

**Current position:** No auto-edit of config files in v1. Config
files are operator-owned and may be version-controlled. The
coordinator should not mutate them. The operator adds promoted
providers to `coordinator.yaml` manually (same workflow as today's
pinned provider onboarding, but only for the subset the operator
chooses to promote). A future version may add a `coordinator-cli
promote --persist` flag that appends to the config file.

**OQ-9. Provisional provider identity verification.**
A provisional provider self-reports its `provider_id`. Nothing prevents
a malicious actor from impersonating another provider's ID. In the
pinned tier, the operator controls ID assignment. In the provisional
tier, the provider generates its own ID (UUID from `install.sh`).

**Current position:** For v1, self-reported UUIDs are sufficient
because: (a) UUIDs are 128-bit random — collision probability is
negligible, (b) the coordinator tracks `provider_id` → WS connection,
so a duplicate ID would close the older connection (same as FR-P2
step 4), (c) provisional providers have reduced routing weight and
request quotas, limiting the impact of impersonation. Stronger
identity verification (e.g., device attestation) is a Tier 2 concern.

**OQ-10. Coordinator-side WS write buffer sizing.**
FR-P19 specifies 64 messages as the coordinator-side write buffer per
provider. This is a starting estimate. In practice, the buffer should
rarely fill because the coordinator only sends `inference_request` (at
most N concurrent, where N = `max_concurrency`, typically 1) and
`cancel_request` (at most one per outstanding request). The 64-message
buffer is ~60× the expected steady-state depth.

**Scope:** This OQ concerns the **coordinator-side** buffer only
(per-provider outbound message queue in the Go coordinator). The
provider-side write buffer sizing is SPEC-001 v1.2.4 OQ-5.

**Current position:** 64 is a conservative default. Tune based on
production telemetry. Add a `/poolz` field showing per-provider
write buffer depth for operator visibility.

---

## 13. Implementation hand-off

### Step sequence for the build session

**Step 1. Init Go module.**
Initialize `phase4-coordinator/` as a Go module. Add dependencies per
Section 8.1 version pins. Verify the module compiles an empty main.
Deliverable: `go build ./...` succeeds.

**Step 2. WebSocket /ws/provider endpoint + hello/hello_ack.**
Implement the WebSocket server that accepts provider connections.
Parse `hello`, validate fields, generate `assigned_id`, respond with
`hello_ack`. Reject invalid hello by closing the WebSocket with FR-P13 close codes (4001 for invalid_hello, 4002 for unknown_provider_id, 4003 for tier_unsupported, 4004 for version_unsupported). Deliverable: mock provider
connects, exchanges hello/hello_ack.

**Step 3. Pool registry + heartbeat handling.**
Implement the pool data structure (concurrent-safe map). Process
`heartbeat` messages, update pool entries. Implement staleness
detection (warn on 1.5x heartbeat interval). Deliverable: pool shows
connected providers with live capacity data.

**Step 4. State machine for provider states.**
Implement state transitions from `state_update` messages. Implement
routing eligibility rules (`ready` or `busy` with `slots_free > 0`
and no explicit capacity safety hold).
Implement wake detection (heartbeat gap > 120s -> warm_up). Implement
disconnect detection + grace period. Deliverable: provider state
transitions logged and reflected in pool.

**Step 5. /v1/models aggregation.**
Implement the buyer HTTP server. `GET /v1/models` returns aggregated
model list from pool. Deliverable: `curl /v1/models` returns JSON
with models from connected mock providers.

**Step 6. /v1/chat/completions non-streaming routing.**
Implement request validation (SPEC-001 section 6.2 subset), routing
algorithm (Section 5), request forwarding to provider HTTP endpoint,
response relay. Deliverable: non-streaming request routed to provider,
response returned to buyer.

**Step 7. SSE streaming pass-through.**
Add `stream: true` support. Implement SSE relay with immediate
flushing. Handle provider disconnect mid-stream (error event +
[DONE]). Deliverable: streaming response relayed chunk-by-chunk.

**Step 8. Preflight + capacity routing.**
Implement preflight send/receive over WebSocket. Integrate with routing
algorithm (skip for < 4096 estimated tokens, required above). Implement
buyer preference headers. Deliverable: preflight rejects correctly,
preference headers route as expected.

**Step 9. Auth (token issuance CLI + validation).**
Implement `coordinator-cli` subcommands: `issue-token`, `revoke-token`,
`list-tokens`. `issue-token` requires `--provider-id` and records the
authorized provider subject. Implement bearer token validation on
WebSocket upgrade and require the token subject to match
`hello.provider_id`. Deliverable: token issued, used to connect,
revoked, connection rejected, and mismatched provider-token pairing
rejected.

**Step 10. Operator endpoints (/healthz, /poolz, /admin/blacklist).**
Implement all three operator endpoints. Implement operator key auth for
/poolz and /admin/*. Deliverable: endpoints return correct JSON.

**Step 11. Acceptance testing.**
Run AC-1 through AC-10. Fix issues. Write test scripts in
`phase4-coordinator/scripts/`. Create `config-coord-test.yaml` for
the harness. Deliver a coordinator that passes all acceptance criteria.

### File structure (expected)

```
phase4-coordinator/
+-- go.mod
+-- go.sum
+-- cmd/
|   +-- coordinator/
|   |   +-- main.go                  # Entry point, flag parsing, startup
|   +-- coordinator-cli/
|       +-- main.go                  # Token management CLI
+-- internal/
|   +-- config/
|   |   +-- config.go                # YAML config + flag overrides
|   +-- pool/
|   |   +-- pool.go                  # Pool registry (concurrent-safe map)
|   |   +-- provider.go              # Provider entry struct
|   |   +-- state.go                 # State machine (ready/busy/degraded/...)
|   +-- ws/
|   |   +-- server.go                # WebSocket server, upgrade handler
|   |   +-- handler.go               # Message dispatch (hello, heartbeat, etc.)
|   |   +-- messages.go              # Message type definitions (JSON structs)
|   |   +-- wake.go                  # Wake detection + warm_up dispatch
|   +-- router/
|   |   +-- router.go                # Routing algorithm (Section 5)
|   |   +-- preflight.go             # Preflight send/receive
|   |   +-- estimator.go             # Token estimation heuristic
|   +-- buyer/
|   |   +-- server.go                # Buyer HTTP server
|   |   +-- models.go                # GET /v1/models handler
|   |   +-- completions.go           # POST /v1/chat/completions handler
|   |   +-- validator.go             # Request validation (SPEC-001 s6.2)
|   |   +-- relay.go                 # Response relay (JSON + SSE)
|   +-- auth/
|   |   +-- tokens.go                # Token issuance, validation, revocation
|   +-- operator/
|   |   +-- healthz.go               # GET /healthz
|   |   +-- poolz.go                 # GET /poolz
|   |   +-- blacklist.go             # POST /admin/blacklist
|   +-- store/
|   |   +-- sqlite.go                # SQLite setup, migrations, request_log
|   +-- logging/
|       +-- logger.go                # zerolog setup
+-- scripts/
|   +-- test-provider-lifecycle.sh   # AC-1
|   +-- test-provider-disconnect.sh  # AC-4
|   +-- test-auth-flow.sh            # AC-5
|   +-- test-degraded-recovery.sh    # AC-7
|   +-- test-reconnection.sh         # AC-8
|   +-- test-routing-preference.sh   # AC-9
|   +-- test-operator-endpoints.sh   # AC-10
+-- implementation-notes.html        # Populated by build session
+-- coordinator.yaml.example         # Example config file
```

v1.3.5 implementation hand-off extension:

New files:
- `phase4-coordinator/internal/pool/provider_swap.go` — implements the
  §7.1 ApplyHeartbeat SPEC-011 PATH branch (new file to keep the
  REPLACEMENT semantics isolated for review and testing); existing
  `phase4-coordinator/internal/pool/provider.go:411-432`
  `ApplyHeartbeat` gains branch-on-field-presence dispatch.
- `phase4-coordinator/internal/ws/auth_attempt_retention.go` —
  implements the §7.9 auth-attempt lifecycle: retention map, release
  machinery, expiry handling, and test-only accessors for bounded-state
  assertions.
- `phase4-coordinator/internal/audit/log.go` — implements the §7.10
  audit-log infrastructure: SQLite table creation, write API, retention
  pruner, and WARN-on-write-failure behavior.
- `phase4-coordinator/internal/audit/events.go` — defines normative
  audit event types and payload schemas; v1.3.5 ships with exactly one
  event, `operator_model_swap`.

Existing files modified:
- `phase4-coordinator/internal/ws/server.go` — auth flow extended to
  install `defer releaseRetention(authAttemptID)` at the auth-attempt
  scope per §7.9.3; v2 `auth_request` flow remains unchanged in
  structure.
- `phase4-coordinator/internal/ws/messages.go` — `parseAuthInitial`
  extended to parse the two SPEC-010 optional fields into the
  `AuthRequest` struct; `parseAuthProof` extended to parse the same two
  fields conditionally per SPEC-010 v1.5 R-3.1.10.
- `phase4-coordinator/internal/pool/provider.go` — `Provider` struct
  gains `SupportedModels []string`, `PublishesSupportedModels bool`,
  and `LastLoadingState bool`; `ApplyHeartbeat` gains the
  branch-on-field-presence dispatch with the SPEC-011 PATH delegated to
  `provider_swap.go`.
- `phase4-coordinator/internal/api/status.go` (or wherever
  `/v1/status` is served) — extended to conditionally include
  `supported_models` per §7.4.
- `phase4-coordinator/internal/config/config.go` — add
  `storage.audit_log_retention_days` config key with default 90,
  mirroring `request_log_retention_days`.
- `phase4-coordinator/dist/coordinator.yaml` (or
  `phase4-coordinator/dist/coordinator.yaml.template`) — add a
  commented line for `storage.audit_log_retention_days: 90` matching
  the new config key.

### Configuration file schema (coordinator.yaml)

```yaml
listen:
  buyer_port: 8443           # HTTP port for buyer API
  provider_port: 8444        # WebSocket port for provider connections
  bind_address: "127.0.0.1"  # Listen address; TLS terminated by Caddy in front

pool:
  heartbeat_interval_s: 30
  disconnect_grace_period_s: 30
  heartbeat_miss_threshold_s: 90   # (v1.1.7) Close WS after no inbound frame of ANY type for this long;
                                    # in-flight response chunks count as activity (F-4 liveness)
  wake_gap_threshold_s: 120
  warmup_fallback_s: 60          # Wake warm_up fallback before allowing routing if provider sends no ready state_update
  warmup_gate_enabled: true      # (v1.6.0 FR-P8a) Run an observe-only token-producing probe on new connections;
                                    # fail-open — never blocks onboarding or routing (was blocking v1.3.0–v1.5.x)
  warmup_gate_timeout_s: 90      # Max seconds for each warm-up gate inference attempt
  warmup_gate_max_tokens: 2      # Max tokens requested by the warm-up gate self-test
  degraded_backoff_s: 30      # Initial recovery backoff after 502/504 OR a breaker trip (FR-P11a)
  degraded_max_retries: 3     # After N consecutive failed recovery preflights, mark unavailable
  degraded_probe_after_502: true   # Send recovery preflight after 502/504 backoff (default true)
                                    # Set to false to skip auto-recovery probing for debug
  breaker_failure_threshold: 2     # (v1.2.0 FR-P11a) Qualifying in-flight faults within the window that trip the breaker
  breaker_window_s: 120            # (v1.2.0 FR-P11a) Rolling window for the fault count; also the re-trip→unavailable guard

routing:
  preflight_threshold_tokens: 4096   # Skip preflight for prompts under this size
  preflight_timeout_s: 5
  request_timeout_s: 3600            # Must cover gateway stream_ceiling_max_seconds (C2)
  failover_enabled: true
  failover_timeout_s: 5

provider_http:
  timeout_s: 3600                    # Must cover gateway stream_ceiling_max_seconds (C2)

auth:
  operator_key: "<required>"   # Bearer token for /poolz and /admin/blacklist
  require_provider_tokens: false # Set true before exposing provider WS publicly

storage:
  db_path: "coordinator.db"
  snapshot_interval_s: 300
  audit_log_retention_days: 90  # v1.3.5 operator audit-log retention

logging:
  level: "info"
  format: "json"

# Provider endpoint map (required; coordinator refuses to start if empty)
providers:
  - provider_id: "m4-anon"
    endpoint_url: "https://m4.malibu.tech"
    display_name: "M4 partner (Qwen 7B)"    # optional; used in /poolz
  - provider_id: "m1-anon"
    endpoint_url: "https://m1.malibu.tech"
    display_name: "M1 partner (Llama 3B)"
```

**Startup validation rules** (coordinator exits with error on any failure):
- `providers` must be non-empty (no providers = no routing possible).
- Each `provider_id` must be unique across the list (duplicates rejected).
- Each `endpoint_url` must be a syntactically valid `https://` URL (the
  v1 coordinator only forwards over TLS).
- Each `provider_id` must match the regex `[a-zA-Z0-9_.-]{1,64}`
  (filesystem-and-URL-safe identifier).
- `auth.operator_key` must be set and non-empty (operator endpoints
  require auth).

An example `coordinator.yaml.example` is included in the repo. The
example MUST be kept in sync with this schema as part of the build
session deliverable.

(Note: `routing.retry_on_502` from earlier drafts was renamed to
`pool.degraded_probe_after_502` to reflect what it actually controls —
the degraded recovery probe behavior, not buyer-visible retry. The
buyer never sees coordinator-managed retry in v1 per FR-B7.)

---

## Appendix A — References used during spec writing

| Source | What was taken |
|---|---|
| `specs/SPEC-001-phase3-binary.md` v1.1.1 | Full wire protocol (section 6.5), request schema (section 6.2), health states (FR-15), capacity fields (FR-17), handshake fields, preflight reasons, drain lifecycle |
| `docs/legacy/phase1/HANDOFF.md` | Project context: pooled Mac network architecture, VPS details, marketplace seller integration, Darkbloom differentiation, coordinator design intent |
| `beta/PHASE2_UPGRADED_PLAN.md` | Routing mode evolution table (mirror -> specialization -> stress), pre-committed decision criteria concept |
| `beta/DECISION_CRITERIA.md` | Decision log D1 (502/530 routing), D2 (post-wake dip), D4 (capacity-vs-quality routing), D5 (timeline compression), pre-launch baselines |
| `beta/harness.py` | First buyer behavior: SSE parsing, workload runner, SQLite logging, the HTTP contract the coordinator must serve |
| `docs/legacy/phase1/PHASE1_REPORT.md` | Phase 1 evidence: VPS SSH tunnel validation (Step 6.7), tunnel latency data (Step 7), Metal OOM at ~26K tokens, SSE quirks, concurrent serving |
| `phase3-binary/implementation-notes.html` | Scaffold format for implementation-notes.html |
| OpenAI API reference | Chat completions request/response schema, SSE streaming format, error envelope, models endpoint |
| WebSocket protocol RFC 6455 | Upgrade handshake, close codes, frame format |

**Clean-room note:** No d-inference source files were read during spec
writing. The coordinator design is informed by the project's own Phase 1
and Phase 2 findings, SPEC-001's wire protocol, and standard
WebSocket/HTTP patterns. This is documented here for transparency per
the strict clean-room policy inherited from SPEC-001 section 7.2.


## SPEC-002-R004 — Provider release admission policy

`coordinator.compatibility_set` MUST support `target_id` and `revoked_ids`.
`target_id` is the exact signed-manifest recommendation identity, in
`owner/repo:vMAJOR.MINOR.PATCH@commit` form; its repository is the admitted
repository. A provider whose `compatibility_set_id` is well-formed and from
that repository MUST be admitted to a session and MAY serve buyers, whatever
its version: there is no allowlist, no allowlist cap, no version floor and no
eviction. Malformed identities (including noncanonical leading-zero version
components such as `v1.8.0224` and components that overflow int64) and
identities from another repository MUST be rejected with a stable code. As a
consistency check, a hello or auth request whose `binary_version` is not
exactly the version its `compatibility_set_id` encodes MUST be rejected with
`provider_binary_version_mismatch`.

Every admitted session MUST receive the recommended compatibility set
(`target_id`) and the recommended binary version (`latest_binary_version`) so
the provider's updater moves it forward.

Under a configured policy, the acknowledgement MUST carry
`compatibility_set_revoked: true` exactly when the session's
`accepted_compatibility_set_id` is in `revoked_ids`, judged against the same
policy snapshot that supplies `recommended_compatibility_set_id`. The
recommended binary version on that acknowledgement is the live
`latest_binary_version`, which a successful SIGHUP publishes together with
that policy. `compatibility_set_revoked` MUST be
omitted otherwise, including for a release that is update-only only because it
is below `required_binary_version`. The recommendation is not required to be
monotonic: `target_id` and `latest_binary_version` MAY name a release older
than a revoked one. Recommending the previous good release and revoking the bad
release V in one edit is the rollback lever: providers on V then move down to
the recommendation (SPEC-020-R007). `target_id` itself MUST never be revoked.

The only buyer-routing block is `revoked_ids`: canonical, exact identities from
the target repository, never the target itself. A revoked release MUST still be
admitted, as an update-only session that is never buyer-routable and still
receives the recommendation, so it can update itself. `revoked_ids` is a plain
exact list; there is no version floor. Under a configured policy,
`required_binary_version` is not an admission floor either: an admitted
release below it connects update-only with the recommendation instead of
being closed `version_unsupported` (the close remains for an unconfigured
policy and for fresh credential bootstrap). The repository carries a one-time seed
of every published release below v1.8.207 that ships a compatibility set
(`phase4-coordinator/dist/compatibility-revoked-ids.txt`, generated by
`scripts/legacy-compatibility-revocations.py`), which the release train
applies to the live policy once. Revocation matches the
identity the provider reports; it fences a release from routing and is not a
cryptographic ban, because a modified binary can report another identity.
These reported fields do not authenticate a binary or grant a trust tier;
provider authentication, attestation, catalog admission and signed update
verification remain separate.

The former `accepted_ids` allowlist and `first_hop_bridge_ids` (#610 update
bridge) MUST still parse so existing configurations load; they MUST be ignored
for admission and reported as deprecated at startup and reload. An entirely
unconfigured policy retains existing local/lab behavior.

`/healthz` MUST expose the applied policy for release tooling: mode
`repository`, `target_id` and `revoked_ids`, plus
`compatibility_policy_revoked_signal: true` on a runtime that sends
`compatibility_set_revoked`. Rollback tooling MUST require that field, and a
live policy equal to the applied configuration, both before it recommends an
older release and revokes the current one and before it reports the rollback
complete, because on a runtime without it the revoked build would be fenced
but never moved down. It remains public and reports
policy metadata, never credentials or proof of binary authenticity. Release
tooling MUST NOT request a per-release Pearl admission edit. It MUST prove
admission against the running coordinator's policy: the `/healthz` policy MUST
equal the applied configuration, and any difference (or an unreadable
`/healthz`) MUST block every Pearl-mutating step. A runtime that reports no
policy mode predates this requirement; tooling MAY accept a candidate only when
that runtime already lists the exact identity, and otherwise MUST direct the
operator to the coordinator runtime release; it MUST NOT offer a recommendation
change on such a runtime. Revocation MUST be judged only against the running
coordinator's policy. While a reload is due, a difference between the live
policy and the on-disk configuration MAY be treated as pending only when it is
exactly the train's own edit (target moved to the candidate, seed revocations
added, every live revocation kept); any other difference fails closed. The
applied configuration is the last `coordinator_config_applied` event of the
running process whose source is `boot` or `sighup`. A successful SIGHUP that
applied the whole file logs `sighup`. A SIGHUP reload MUST be rejected when a
field it does not apply differs from the boot configuration (for example
`auth.*`, `onboarding.*`, `listen.*` or `storage.db_path`), so a `sighup` event
never covers an edit that only a restart applies. A rejected reload logs
nothing, so the previous proof stands. Signed candidate verification and
canary proof remain required.

A validated SIGHUP reload MUST publish one immutable compatibility policy
snapshot after fallible reload preparation succeeds; `revoked_ids` and
`target_id` are reloadable. The same successful reload MUST publish
`latest_binary_version`, and `/healthz` `recommended_binary_version` MUST then
report it. `required_binary_version` remains startup-only.
`privacy_class.release_code_identities` remains startup-only, and the CLI
train restarts for that edit. A compatibility, recommendation, or revocation
edit MUST send SIGHUP and then check `/healthz`. A rejected reload MUST leave
the prior policy and the prior `latest_binary_version` intact. Before
publication, a reload MUST refuse a policy that would reject an authenticated
connected session for any reason other than an exact revocation, so a mistyped
repository never disconnects the fleet. A newly revoked buyer-serving session
MUST become unroutable at once and stay connected as an update-only session;
it MUST NOT close, and no other session is closed. Readiness for that session
MUST omit `buyer_serving`: a bare false is how an already-shipped provider
treats an unrecognized not-serving verdict as a reconnect. The same
publication MUST send `compatibility_policy_v1` on that open socket, carrying
the accepted set, the recommended set, the live `latest_binary_version`, and
`compatibility_set_revoked` when the revocation is exact, and it MUST NOT
include a new credential. A provider NAK of that frame MUST NOT take the
session off WebSocket routing and MUST NOT close it. This guard MUST be
serialized with admission and policy publication, and an in-flight admission
MUST recheck the current policy before becoming routable. After durable
credential mutation, an admission invalidated by an exact revocation MUST be
marked update-only, deliver its credential-bearing acknowledgement, and stay
connected. An admission invalidated for any other reason MUST remain held out
of routing, deliver its credential-bearing acknowledgement, and then close. A
reload MUST NOT strand a minted credential.

A rejected v2 initial auth request MUST receive an `auth_response` rejection
with a stable reason code and an actionable message before the close. The
provider MUST preserve that rejection when waiting for `auth_challenge`,
rather than replacing it with a protocol-shape error.

## SPEC-002-R005 — Measured-performance store

The coordinator MUST keep an in-memory performance record per
(`provider_id`, served model) built only from requests it served and
measured itself. The served model is the `model_id` of the provider snapshot
the attempt was dispatched to, taken at dispatch time and case-folded
(SPEC-002 model equality), so an exact request, an alias, a SPEC-004 class
request and a differently cased request served by the same session feed one
record. An observation is recorded once per provider attempt, when
the attempt completed with a 2xx status and no recorded error, error code or
fault, names its provider, has coordinator timing for that same attempt, and
has a normally completed settlement output that delivered content or a tool
call. Missing or unavailable output is not empty output: such an attempt has no
output estimate and yields no observation. Relay-blind and privacy-class
attempts MUST NOT be recorded. Pinned requests (an `X-MacProvider-Provider`
or `X-MacProvider-Session` header) MUST NOT be recorded: the buyer chose the
provider, so the attempt is not a routing outcome and a buyer must not be able
to aim samples at one provider. The gateway strips these headers from buyer
requests, so ordinary gateway traffic is unaffected; only direct pinned
traffic, such as the integrity probe, stops recording.

The first-token time is when the first delivered event carrying generated
content or a tool call reaches the buyer side of the coordinator; an opening
role-only event does not count. Only incrementally relayed streams carry a
first-token time. An attempt with a first-token time is **timed**; any other
attempt (a non-streamed response, or a stream the coordinator buffers or
renders from a whole JSON response, including a whole JSON completion it
converts to SSE) is **end-to-end**: its first byte follows
the whole generation, so it MUST NOT yield a TTFT or decode sample. Every
quantity is the coordinator's own and every time starts at provider dispatch
start, so a provider that holds its response headers until it is done cannot
shorten it; no provider usage count enters a rate:

- the output estimate is the byte length of the generated content and tool
  calls the coordinator delivered, from its own settlement output, divided by
  4 and rounded up. Tool-call arguments count at their length re-encoded as
  compact JSON with every number in its shortest spelling, so whitespace,
  escape spellings or numeric padding that leave the call unchanged cannot
  inflate it. Reasoning that was not delivered as content is
  not counted;
- the service time is provider dispatch start to done;
- `ttft_ms` (timed only), provider dispatch start to first token, clamped to
  1..600000;
- a prefill rate (non-streamed attempts only, for the same reason as service
  throughput below), the coordinator's token estimate of the request body
  divided by the service time, only on prefill-dominated attempts: the estimate is at
  least 64 tokens and at least 32 times the output estimate (prefill runs
  roughly 20 to 50 times faster per token than decode, so below that the
  service time is mostly decode), and the provider reported no cached prompt
  prefix (a cache hit is not a prefill measurement); clamped to at most 50000
  tokens/s. Using the service time, not TTFT, means an early content token
  cannot inflate it;
- a decode rate (timed only), the output estimate minus 1 divided by the
  first-token-to-done time, when the output estimate is at least 8 and the
  time is positive, clamped to at most 2000 tokens/s. Every buyer write or
  flush of the attempt that takes at least 1 ms and starts after the first
  token and before done is summed as buyer-blocked time. When that sum is at
  least 5% of the raw first-token-to-done time, the buyer limited the stream
  and the attempt yields no decode sample; otherwise the raw time is used
  unchanged. Buyer-blocked time never adjusts any time or sample. The timing
  only measures the existing write and flush calls; it changes neither the
  bytes written nor their order;
- a service throughput (non-streamed attempts only), the output estimate
  divided by the service time, when the output estimate is at least 8, the
  coordinator's estimate of the whole request (cached or not) is at most 16
  times the output estimate (so prompt ingestion does not pass for
  generation), and the time is positive; clamped to at most 2000 tokens/s. A
  streamed attempt is done only after its buyer writes, a non-streamed one
  when the whole response was received, so streamed attempts never feed a
  rate that runs to done and the response mode never decides which provider
  looks faster.

Provider usage may only withhold a sample: a reported cached prefix withholds
the prefill sample. An end-to-end attempt that yields no sample creates no
record. A non-streamed attempt that is recorded before its body is written
(a gateway without negotiated settlement trailers) is observed only after the
whole body was written and flushed to the buyer; a failed write or flush drops
it.

Each metric is an exponentially weighted moving average with weight 0.2 for
the new sample, with its own sample count and the time of its own last
observation. A signal is **fresh** when it has at least 3 samples and its last
observation is at most 15 minutes old and at most 5 seconds in the future (a
later timestamp is clock skew and is not recent); a record is fresh for a phase when the
signal that phase is judged on (SPEC-002-R006) is fresh, and is otherwise
**unmeasured** for it. Samples of one signal never refresh another, so a
missing or stale TTFT is never read as zero or as fast.
A provider can still shape its own TTFT, for example by emitting an early
content token; that moves time from TTFT into decode, which the interactive
score weighs equally, it cannot change the prefill rate, and the bounds in SPEC-002-R006 limit what any score can win.

The served-path label of SPEC-002-R007 is self-reported and unverified. It
labels a gateway telemetry sample only and MUST NOT enter this measured
store, routing (a score, a phase, an ordering or eligibility decision),
`/poolz`, the explorer, `request_log`, billing, settlement, rewards,
sanctions, canaries or admission.

The only self-reported input is the heartbeat `throughput_tps_estimate`, used
as a decode prior (not a service-throughput prior) worth 2 samples and capped at 1.25 times the measured decode
average, so a self-report never outranks measurements, and as the routed
throughput fallback below. The SPEC-001-R006
engine profile MUST NOT be read as a measurement. The store holds at most
65536 records and at most 64 per provider; a provider at its budget replaces
its own least recently observed record, so it never displaces another
provider's, and a full store evicts records with no fresh signal first, then
the least recently observed. It is not persisted: after a coordinator restart every
provider is unmeasured until traffic rebuilds it, and its routed throughput is
its estimate. The store never changes admission, trust tier, pricing or
settlement; its only effect on eligibility is the optional
`routing.min_provider_throughput_tps` floor below.

**Routed throughput (v1.6.31).** For a candidate, routed throughput is:

- when the record for its provider and served model has a fresh decode signal
  (at least 3 decode samples, the latest at most 15 minutes old): the decode
  average blended with `throughput_tps_estimate` as the prior above
  (`(2 × min(estimate, 1.25 × decode) + n × decode) / (2 + n)` for `n`
  decode samples; the decode average alone when the estimate is 0 or not
  finite). Source `measured`; the candidate is **decode-fresh**;
- otherwise: `throughput_tps_estimate`. Source `reported`.

**Objective order.** The SPEC-002 FR-R2 and SPEC-004 FR-SR-8 objective sort
runs on `throughput_tps_estimate` exactly as before. Then, inside each block of
consecutive candidates whose non-throughput objective keys are equal (default
mode: equal `slots_free`; `accurate`: equal `model_params_b`; `fast` and
`balanced`: the whole list, because for `fast` throughput is the first key
and for `balanced` it is a weighted term of the one score), the
decode-fresh candidates are reordered among the positions they already hold:
by routed throughput times the admission-tier weight (ties: fewer
`slots_free` first), and for `balanced` by the FR-SR-8 score with its
throughput term normalized over the decode-fresh candidates' routed
throughput and its other terms over all candidates. Every other candidate
keeps its exact position, and with fewer than two decode-fresh candidates in
a block nothing moves, so with zero or one decode-fresh candidate the order is
the estimate order. Routed throughput reorders only decode-fresh candidates
among the positions the estimate order gives them, within equal
non-throughput objective keys. The pairwise comparison (epsilon cohorts,
sticky, tiebreak) of a fresh and an unmeasured candidate uses estimates, while
the order is positional: fresh candidates exchange positions among
themselves, so a fresh candidate can end up ahead of an unmeasured one whose
estimate is higher than its own. Example: estimate order F1 U F2 (F1 and F2
decode-fresh, U unmeasured) with F2 routed faster than F1 becomes F2 U F1;
F2 now precedes U although U's estimate is higher than F2's. The SPEC-004 FR-SR-16 epsilon cohorts likewise
compare routed values (or, for `balanced`, the measured scores above) only
when both candidates are decode-fresh, and estimates otherwise. One selection
computes routed throughput once per candidate, at one coordinator time, and
its sort, sticky judgement, epsilon cohorts and SPEC-004 routing-decision log
read those values.

**Floor.** The `routing.min_provider_throughput_tps` floor compares routed
throughput without the tier weight, evaluated when the check runs, on the
live store (not on the snapshot of the selection's sort): at buyer
selection, at the slot-queue re-check when a queued provider is polled, and
for `/poolz.routing_eligible`. The provider server reads the same shared
measurement store as buyer routing. `routing_eligible` feeds
`/poolz.serving_eligible`, which the gateway uses for the context the
OpenRouter document advertises, so the floor reaches that document as it did
before through the estimate. A provider the floor excludes on its measured
decode receives no traffic, so its decode signal goes stale after 15 minutes
and it is judged on its estimate again; sample counts are never reset, so its
first new decode sample makes the record fresh again with the existing
average (unless the store evicted the record in the meantime). The floor stays
off at its default of 0.

**Exploration.** SPEC-002-R006 exploration applies to candidates unmeasured
for the request's phase, outside sticky hits, among candidates that passed the
floor; throughput-phase traffic yields no decode sample. Routed throughput
adds no exploration of its own.

**Where the objective order decides.** The objective order (with the
reorder above) is the final order, or part of it, in these cases: a sticky
judgement and sticky hit; a `fallback` decision with fewer than two
candidates fresh for the phase, for every phase, including `throughput`
requests (fresh means fresh service throughput) and `long_input` requests
(fresh prefill or TTFT); the order of the unmeasured candidates after the
fresh ones in a `measured` decision; the order of the unmeasured candidates
placed first in an `explore` decision; the SPEC-004 random tiebreak cohort;
the slot-queue order; and the floor.

Note (non-normative): known limits. The decode rate is the coordinator's
estimate of delivered output over its own first-token-to-done time, and no
provider usage count enters it. A provider that delivers its whole output in
one late burst gets a short decode window, so decode alone can be inflated
(up to the 2000 tokens/s clamp) at the cost of TTFT. The
positional rule limits what that can change to the order among already-fresh
candidates with equal other objective keys and to the floor; unmeasured
candidates keep their positions. With two or more fresh candidates in the `interactive`
phase, the SPEC-002-R006 score, which weighs TTFT equally with decode, still
decides. The estimate can never raise routed throughput above 1.25 times the
measured decode once decode is fresh.

## SPEC-002-R006 — Phase-aware selection

After the existing filters and the SPEC-004 objective sort have produced the
eligible candidate list for a plaintext route (global, Trusted Pool, pool
model, external runtime, continuous-batching and native-MTP sessions alike),
the coordinator MUST reorder that list by the request's phase. It MUST NOT add
or remove candidates. Pinned routes (`X-MacProvider-Session`,
`X-MacProvider-Provider`), the busy-provider slot queue, and relay-blind and
privacy-class selection (SPEC-041, SPEC-049) keep their own ordering.

**Phase.** `max_out` is the request body's validated `max_tokens`, else 512. The input
estimate is the coordinator's existing token estimate of the request body.

- `long_input`: input estimate at least 2048 and at least 4 times `max_out`;
- `interactive`: otherwise, when `stream` is true;
- `throughput`: otherwise.

**Score.** Only candidates fresh for the phase (SPEC-002-R005) are scored.
A candidate is fresh for `interactive` when its TTFT is fresh, for
`throughput` when its service throughput is fresh, and for `long_input` when
its prefill or its TTFT is fresh. With values normalized by the best value among those
candidates (so each term is in 0..1), and `free_share` the provider's free
slots over its total slots:

- `interactive`: 0.5 × (lowest TTFT / TTFT) + 0.5 × (decode / highest decode),
  times (0.5 + 0.5 × `free_share`);
- `long_input`: 0.8 × (prefill / highest prefill) + 0.2 × (decode / highest
  decode), times (0.5 + 0.5 × `free_share`);
- `throughput`: (free slots × service throughput) / highest (free slots ×
  service throughput).

A secondary term (decode for `interactive` and `long_input`, prefill for
`long_input`) whose signal has no sample from the last 15 minutes contributes
0, never a favourable value.

**Order.** With two or more fresh candidates, the fresh candidates whose score
is at least 0.85 of the best score form the band; one band member chosen by a
per-request draw goes first, then the other fresh candidates by score, then
the unmeasured candidates in objective order. Basis `measured`.

**Exploration.** When at least one candidate is unmeasured and at least one is
fresh, a per-request draw below 0.10 puts the unmeasured candidates first, in
objective order, followed by the fresh ones by score. Basis `explore`. So a
new or idle provider keeps receiving traffic until it is measured.

The objective order this step starts from, and the order it keeps for
unmeasured candidates, is the estimate order with the SPEC-002-R005 routed
throughput reorder of decode-fresh candidates, and records are looked up by
each candidate's provider and served model.

**Fallback.** With fewer than two fresh candidates (and no exploration draw),
the objective order is kept and the existing sticky and random tiebreak steps
run unchanged. Basis `fallback`. A coordinator with no evidence therefore
selects exactly as before this requirement.

Both draws are derived from the request ID and the daily key, as for the
SPEC-004 tiebreak, so a decision is reproducible within the day. SPEC-004
sticky affinity is judged against the objective order before this step: a
sticky hit keeps its provider first and the phase reorder is skipped (basis
`fallback`). When the basis is `measured` or `explore`, the random tiebreak
step is skipped, because the band draw already spreads load. The score's influence is bounded: it only orders eligible
candidates, the load term halves a full provider's score, the band shares
traffic among near-equal providers, and exploration reserves 10% of decisions
for unmeasured providers whenever any exist.

## SPEC-002-R007 — Route trace

For every successful plaintext selection, the coordinator MUST write one
operator log line `event=route_trace` with `request_id`, `provider_id`,
`model`, `phase`, `basis` (`measured`, `explore`, `fallback` or `pinned`),
`scope` (`ranked`, `sticky`, `pinned` or `slot_queue`), `candidates`, `fresh`, the
chosen provider's `samples` (TTFT samples), `prefill_samples`,
`decode_samples`, `service_samples`, `evidence_age_s` (age of the newest
sample of any signal) (or `-1`), `score` (or `-1` when
not scored), `engine`, `latency` and `privacy_mode` (the gateway's
SPEC-006-R019 effective mode, or `unset`), and increment
`coordinator_route_selections_total{phase,basis}`. A pinned selection counts
one candidate; a slot-queue selection counts the busy candidates it waited on
and reports basis `fallback`, because the queue keeps its own order.

The response MUST carry `X-MacProvider-Route-Trace` with exactly this grammar
and member order, and no provider identity:

`v=1; phase=<interactive|long_input|throughput>; basis=<measured|explore|fallback|pinned>; evidence=<fresh|none>; engine=<general_mlx|continuous_batching|native_mtp|unknown>; latency=<low|medium|high|unknown>`

`evidence` is `fresh` when the chosen provider's record is fresh for the
request's phase. `engine` is the chosen provider's SPEC-001-R006
`engine_family`, or `unknown` without a valid profile. `latency` is the
expected time to first token for the chosen provider: the coordinator's input
estimate over the prefill average for `long_input` when prefill is fresh, else
the TTFT average when TTFT is fresh; `low` below 0.5 s, `medium` below 2 s,
`high` otherwise, and `unknown` without either, including a record that holds
only service-throughput evidence. The header describes the
first selection of the request; a failover does not rewrite it. It rides every
response the coordinator writes after that selection, including its error
responses. Relay-blind
and privacy-class responses MUST NOT carry it. The gateway forwards it under
SPEC-006-R020.

**Served-path label.** The route trace names the first selection. The served
path names the provider attempt that completed the request, and how that
provider says it ran it. A **plaintext route** here is one that is not
relay-blind and not privacy-class; Tier-2 sessions are included.

*Provider report.* A provider's `inference_response_end` with `status:
"complete"` MAY carry `served_path` (SPEC-001 §6.6), an object with exactly two
members: `path`, one of `serial`, `continuous_batching`, `native_mtp` or
`shard_group`, and `rows`, an integer 1..256. It is a top-level frame member,
never part of `usage`, never part of any receipt or of the SPEC-015 v0.4
receipt tuple. On a Tier-2 session it travels inside the sealed end payload
like every other member.

*Validation.* The coordinator reads `served_path` only from the terminal
frame of a plaintext-route attempt that ends `complete`; it ignores it on
any other status and on a buyer cancel. The object is decoded strictly: a
member outside the two, a missing member, a wrong JSON type, a `path` outside
the enum, a `rows` outside 1..256, a duplicate member, a member name that
differs from `path` or `rows` in any byte (case included), or an encoding
longer than 128 bytes makes the report **invalid**. A malformed `served_path`
value never fails the request; a frame that is not valid JSON is rejected as
before. The report is then checked for consistency with the provider's
own SPEC-001-R006 profile and shard-group advertisement as recorded at
dispatch (the pool snapshot that attempt was dispatched to). Those are
self-reports too, so the check catches contradictions, not lies: the label is
self-reported and unverified.

- `shard_group` is valid only for a SPEC-051 shard group head
  (`shard_group_head_v1`) whose SPEC-051-R019 group attestation on this
  frame verified and was stored, and a shard group head may report only
  `shard_group`;
- otherwise the provider must have a valid SPEC-001-R006 engine profile;
  without one the report is invalid;
- `native_mtp` requires `engine_family` `native_mtp` with
  `native_mtp_active` true;
- `continuous_batching` requires `engine_family` `continuous_batching` or
  `native_mtp`;
- `serial` requires `rows` 1, and is valid for every engine family;
- `continuous_batching` and `native_mtp` require `rows` at most
  `cb_granted_slots`, or at most 1 when it is 0 or 1.

An invalid or inconsistent report yields the value `unknown` and increments
`macprovider_served_path_rejected_total{reason}` (`decode`, `shard_group`,
`profile`, `engine`, `rows`) on the coordinator's `/metrics/streaming`
exposition; the counter carries no provider identity or row count, and no log
line carries the value.

*Response value.* The coordinator writes `X-MacProvider-Internal-Served-Path`
with exactly this grammar and member order:

`v=1; path=<serial|continuous_batching|native_mtp|shard_group|unknown>; rows=<1..256|unknown>`

`rows` is `unknown` exactly when `path` is `unknown`, and is written in
decimal without leading zeros. The value is written only once the
coordinator accepts the attempt as its successful response: after its own
post-end checks (the Tier-2 output guard, tool-selection validation, the
tool-call final-close check and settlement stream validation) and after the
pool-cancel boundary. An error response, and an attempt the coordinator
rejects, cancels or re-dispatches, carry no value, so after a failover the
value is that of the provider that served. It is a response header or an
HTTP trailer by the same rule as
`X-MacProvider-Timing-Provider-Decode-Ms`: a header while the response is not
yet committed, a trailer once it is. It is written only when the request
carries the gateway's internal service bearer, as for negotiated settlement
trailers, so a client that calls the coordinator directly never receives it,
and only when the provider reported `served_path`. A provider that did not
report one, the HTTP-forwarding path, error and cancel terminals, and
relay-blind and privacy-class responses carry no value. It never enters the
route trace, `request_log`, the response body, usage or a receipt. The row
count tells how many requests shared the provider, so the value is internal
to the coordinator-gateway hop: the gateway strips it before the buyer
(SPEC-006-R028) and stores it only in its operator-only demand rows.

*Compatibility.* A coordinator that predates this label decodes
`inference_response_end` without rejecting unknown members, plaintext and
Tier-2 alike, so it ignores `served_path`. A provider that predates it sends
none and gets no value. A gateway that predates it removes every
`X-MacProvider-*` response header and never forwards coordinator trailers, so
the value reaches no buyer through it.

*Known gaps.* Values are absent until providers on a CLI that sends
`served_path` are serving. A streamed response's trailer reaches the gateway
only when the gateway reads the stream to its end, which it does when the
coordinator declared settlement-finality trailers and the attempt has a
route snapshot (SPEC-006-R028). A profile
change between dispatch and completion can turn a genuine report into
`unknown`.


## SPEC-002-R008 — Buyer ownership exclusion

Buyer inference MUST NOT dispatch to any provider the buyer owns. Before
selection and again immediately before each dispatch, the coordinator MUST
resolve all established owner links from trusted persisted identity: gateway
OAuth account identities, coordinator stake/allowance identity records and provider
ownership, plus operator-configured provider owner accounts and creator-owned
provider ceilings. Buyer-provided account, provider, or owner hints MUST NOT
establish identity. Wallet-session credentials resolve to their persisted buyer
account; wallet possession alone MUST NOT imply a GitHub identity or ownership
of an unrelated payout address.

The gateway supplies its database-derived GitHub identities in the internal
`X-MacProvider-Internal-Routing-GitHub-IDs` header: `none` means a successful
lookup with no link, comma-separated positive decimal IDs mean established
links, and `unavailable` means the lookup failed. The coordinator honors this
only in authenticated gateway account context. A required lookup failure,
malformed assertion, or unavailable production ownership resolver MUST deny
inference. Successful absence of links preserves ordinary, demo and legacy
routing. A legacy gateway without the header still receives the coordinator's
persisted account ownership checks. The gateway MUST read the identities from
its read-only connection pool, never from the single settlement writer
connection; WAL makes every committed link visible to that reader.

The coordinator stake identity (SPEC-050-R002) is read from the rewards
database only when the stake ledger initialised; without a ledger it
contributes no identity. A positive stake identity never changes, so the
coordinator MAY cache it for the process lifetime and MUST re-read only
accounts with no stake. Each uncached read MUST be bounded by a 250 ms
deadline. A failed or timed-out stake read MUST NOT refuse buyers: the
coordinator resolves ownership from the remaining sources (the gateway
identities, allowance-grant identities, provider ownership and trust-pool
owners), counts the fallback and logs it. Staking requires the account's
GitHub identity, which the gateway normally asserts, and a stake reaches the
allowance grants once it matures, so the fallback loses only an immature
stake's link while the rewards database is unreachable; SPEC-050-R010 still
excludes any such self-dealt allowance attempt from rewards. Every ownership
refusal MUST be counted by cause (lookup unavailable or owned provider) and
logged with fixed fields only.

All owned Macs MUST be removed before normal ranking, sticky affinity, pool
routing, explicit provider/session pins, capacity queues, retries, fallbacks,
and relay-blind/privacy-class reservation. A pin MUST NOT override exclusion.
Revalidation after a wait and before dispatch MUST reject newly owned or
unverifiable candidates. Plaintext exclusion uses `503 no_provider_available`;
encrypted routes use their existing unavailable-capacity errors. On a
relay-blind route an ownership lookup that cannot answer is the transient
`relay_blind_required_unavailable`, never `relay_blind_provider_unsupported`;
a refusal of a consumed authorization carries the no-prior-dispatch marker,
and a privacy-class refusal is recorded under SPEC-049-R030. Exclusion
MUST happen before provider dispatch, receipt creation or provider credit; a
never-dispatched attempt MUST remain unbilled. Reward exclusion in SPEC-050
is additional protection and MUST NOT substitute for this routing gate.


## SPEC-002-R009 — Streaming twin walls and the ceiling-cut label

`routing.request_timeout_s` and `provider_http.timeout_s` MUST be at least the
gateway's `timeouts.stream_ceiling_max_seconds` (FR-P11a C2), and the gateway's
effective `non_stream_request_seconds` MUST stay strictly above
`routing.request_timeout_s`; both coordinator walls default to 3600 s. The
deploy gate (`dist/check-deploy-config.sh`) and the Pearl
`PEARL_RUNTIME_TASK=stream-ceiling` step enforce these relations; the step
only raises values, restarts the coordinator before the gateway, and on any
failure restores all three files and restarts the gateway before the
coordinator, so the gateway ceiling never exceeds the coordinator walls.

When an authenticated gateway account sends
`X-MacProvider-Internal-Stream-Deadline-Unix-Ms` on a streaming request and
the attempt ends as a buyer cancel at or after that deadline (1 s skew
tolerated), the `request_log` row MUST carry `error_code` `request_timeout`.
The label MUST NOT change the row's status, error text, terminal state, token
fields, fault flag or settlement: the prompt estimate and terminal state are
computed before it is applied, and billing treats the code like an empty one.
A cancel before the deadline, a request without the header, and an
unauthenticated request are unlabelled.


## SPEC-002-R010 — Late and unknown provider response frames

A provider response frame (`inference_response_chunk`,
`inference_response_validation`, `inference_response_end`) whose
`request_id` is not active on the provider session MUST be discarded without
closing the WebSocket, failing another request, or changing the provider's
pool state, with one exception: an encrypted frame that claims the session's
current key epoch and does not verify (below) is an AEAD failure. This covers
a request retired moments ago, one whose retired entry has expired, and one the
coordinator never issued. On a Tier-2 session a plaintext frame for an inactive
request is discarded the same way; a plaintext frame for an active request
remains an encryption violation. Each discard MUST increment the
inactive-frame counter and is logged at warn with `event`
`relay_inactive_frame_dropped`, the frame type, the request_id and a `reason`
(`retired_request`, `unknown_request` or `stale_key_epoch`). Logging is
rate-limited to one event per provider session per second; each event carries
`suppressed_since_last`. A request_id with control characters or longer than
128 bytes is logged as `invalid`. An encrypted frame is routed by its AAD
`request_id`, so its cleartext envelope `request_id` never causes it to be
skipped unauthenticated. A late
`cancelled` or `complete` terminal of a buyer-cancelled request still reaches
the cancel-terminal waiter (FR-P18) while the retired entry exists.

Tier-2 P2C sequence numbers are one counter per key epoch, shared by every
request on the session, so an encrypted inactive frame MUST NOT be dropped
unread when it belongs to the current epoch: the coordinator authenticates it
under the current key with the AAD it carries (the retired entry's `stream`
flag when one exists), consumes its sequence slot, and then discards it. A
frame whose `kid` is not the session's current key id, or that reaches a
session without a Tier-2 key, is discarded without touching sequence state
(even when its AAD does not decode, unless its cleartext `request_id` names an
active request), because its sequence number belongs to an epoch the session no
longer holds.
A frame that carries the current `kid` and fails authentication, replays a
consumed sequence number, or falls outside the receive window is an AEAD
failure under SPEC-008 §6.7.1, as it is for an active request: an authentic
late frame always opens under the current key.

The coordinator MUST remember a retired request for at least
`routing.request_timeout_s` plus one minute (never less than five minutes), the
longest a provider can legitimately keep working on a request after it was
retired. The retired set MUST be bounded per provider session (8192 entries; the oldest
entry without an armed cancel terminal is evicted first); an evicted request's late frames take the unknown-request
path above and are still discarded without closing the session.

## SPEC-002-R011 — Multi-model providers

A provider that sends `warm_models` (SPEC-001-R016) keeps one session, one
`provider_id`, one admission tier and one SPEC-008 trust tier, and under that
session one pool entry per warm model. A provider that sends no `warm_models`
is a warm set of one built from its top-level fields; every rule below then
reduces to today's per-provider behaviour, byte for byte. A session is
*multi-model* only while at least two of its reported entries are `warm`
and `hash_verified` (the primary by the session's own verdict), each further
one with `slots_total >= 1`. Any other `warm_models` (one entry, or further
entries that are `loading`, `evicting`, not verified or without a slot) is a
legacy session: the coordinator keeps no
entry list for it, dispatches without `served_model_id`, records route
snapshots with `served_model_dispatch` 0, holds a refused seat for the
whole session and handles `model_not_loaded` as for a provider without
`warm_models`. A reported further entry's identity pin is kept while it
stays reported, so an entry that becomes warm and verified joins with it.
A session moves between legacy and multi-model on any accepted heartbeat:
a dispatch for a model that is no longer an entry never resolves to the
legacy session, and when a legacy session's model becomes a further entry
under another primary, the dispatches open on it stay that entry's (its
seats and refusal hold) until each has ended. The coordinator counts exactly
those dispatches: the session's open dispatches made without a served model
(a legacy session's dispatches) seed the drain record when the model is
demoted or another model is promoted, and only such a dispatch's ending
draws it down. Dispatches made with a served model, and dispatches of a
multi-model session made without one (relay-blind and privacy-class, which
read the primary), never seed it: the latter are booked on the primary's
model when they are consumed and end there.

- *Decoding.* `warm_models` is decoded strictly on the legacy `hello`, the v2
  `auth_request` and every `heartbeat`; the whole array is accepted or
  rejected:
  - it is an array of 1 to 64 objects; each entry has a string `model_id` of
    at most 256 bytes in canonical spelling (below), unique in the array
    after case folding (trimmed, Unicode NFC, then lower case), a `state` of `loading`, `warm` or `evicting`, booleans
    `primary` and `pinned`, and an integer `slots_total` in 0..4096;
    `slots_free`, when present, appears only on a `warm` entry and is in
    0..`slots_total`;
  - `max_context_tokens` is an integer in 0..10 000 000,
    `throughput_tps_estimate` a finite number in 0..1 000 000 and
    `model_params_b` a finite number in 0..100 000; the hash fields follow
    the top-level identity rules; `cb_self_check`,
    `tool_selection_capabilities` and `vision_runtime_capabilities` decode
    as their top-level counterparts; an invalid `engine_profile`, or one
    whose context or memory class disagrees with the entry and session, is
    dropped and does not reject the array;
  - unknown fields inside an entry are ignored;
  - exactly one entry is `primary`, and it is the first. The primary entry
    is checked only for equality with the top-level fields, which carry
    their own bounds; it MUST equal the
    top-level fields for `model_id`, `max_context_tokens`,
    `throughput_tps_estimate`, `model_hash`, `model_hash_algorithm`,
    `weights_manifest_sha256`, `weights_manifest_algorithm`,
    `model_params_b`, `cb_self_check` and `engine_profile` (absent and null
    are equal), MUST NOT be `evicting`, MUST be `loading` exactly when a
    reported top-level `loading` is true, and on a heartbeat MUST equal the
    top-level `slots_total` and, when `warm`, `slots_free`;
  - every `model_id` is in the session's `supported_models` (case-folded)
    and the array is at most that long. A session that declared no
    `supported_models`, the legacy `hello` included, supports only its
    top-level model, so it can carry only a warm set of one.

  *Canonical model id.* A model id names one routing key (warm entries,
  slot queue, sticky and perf keys): the trimmed, Unicode NFC, lower-case
  form. The coordinator accepts a model id
  on the `hello`, the v2 `auth_request` (top-level `model_id` and every
  `supported_models` entry, on both stages), every heartbeat `model_id` and
  every `warm_models` entry only when it is non-empty, has no surrounding
  whitespace and no control character, and its canonical form equals its
  ASCII lower case. Any other spelling (a trailing space, a no-break space,
  a Kelvin sign, a dotted capital I, a non-ASCII upper-case letter, an NFD
  sequence) is rejected through that field's existing invalid-frame path: a
  top-level id or `supported_models` entry rejects the frame, a
  `warm_models` entry rejects the array as below. ASCII case variants stay
  legal and fold to one key; catalog ids, which every legacy provider sends,
  are ASCII. The id is not rewritten: the route snapshot and the dispatch
  keep the provider's accepted spelling, whose ASCII lower case is the key.

  *Sanction identity.* Every per-model sanction and its lookups (SPEC-036
  FR-25 suspension and the passing set behind `served_model_dispatch`,
  verification keys, due times, scorer pools and in-flight request matching,
  not-loaded strikes, identity pins) key on the resolved catalog row, not on
  the spelling. A signed catalog row is reachable under two names, its row
  key and its `model_id`; both map to one identity, the row's normalized
  `model_id`. (v1.6.44) When neither name matches, a model alias of rows
  sharing one `model_id` (`billing.ModelsEquivalent` to their row key or
  `model_id`, with no different quantization suffix) also maps to that
  `model_id`. A name that is some row's `model_id` is its own identity; a
  name that is only a row key maps to its row's `model_id`. The active
  catalog release decides, then each retained compatible release in a fixed
  order. An id that names no catalog row (BYOM, uncatalogued) keeps its
  canonical model id. A provider that declares a model under the row's
  other name, as a further entry or as its top-level model, therefore keeps
  that model's suspension, verification state and due time, strikes and
  identity pin. A warm set of two or more entries in which two entries name
  one row (a further entry naming the primary's row included), or a session
  whose `supported_models` names one row twice while it reports such a warm
  set, is a bad `warm_models` below. A warm set of one, and every session
  without one, is never rejected by this rule, so a legacy provider sending
  either name of its row is accepted as before.

  A bad `warm_models` on a `hello` or `auth_request` is dropped with one
  structured warning (`handshake_warm_models_dropped`); the handshake
  proceeds and the session is legacy. On a heartbeat a bad `warm_models`
  drops only the warm-set update, with a `heartbeat_warm_models_rejected`
  warning logged at most once per session per minute (the next one counts
  the ones suppressed): the rest of the heartbeat (state, slots, top-level
  fields) applies, and the session keeps its previous entry set, unless the
  heartbeat changed the top-level model, which drops the set. The third
  consecutive heartbeat with a bad `warm_models` drops the kept set as
  stale; a heartbeat with a valid or no `warm_models` restarts the count.
- *Registration and heartbeat.* The handshake and every accepted heartbeat
  replace the session's entry set with the reported `warm_models` (an entry
  missing from a heartbeat is gone; in-flight requests on it finish). A
  further entry's seats are clamped by the operator concurrency ceiling like
  the top-level ones. Each further entry's hash is verified for its own model
  against the catalog hash expected for that model (SPEC-008 §5.3-§5.6,
  SPEC-010 §3.7) and gets its own artifact-identity verdict; the primary
  entry takes the session's own verdict. A failing entry is excluded on its
  own; the other entries keep serving.
- *Per-entry view.* Routing reads each entry as a copy of the session that
  takes the entry's own model, slots, context, throughput, parameter count,
  identity and verdict, artifact binding, `cb_self_check`, `engine_profile`,
  `tool_selection_capabilities` and `vision_runtime_capabilities`; the
  session-level gates (connection, trust and admission tier, breaker, pause,
  `draining` / `degraded` / `unavailable`, thermal hold) apply unchanged.
  State that belongs to the primary's tuple alone is cleared on a further
  entry: the SPEC-047 session-to-candidate model admission binding and its
  generation, the SPEC-031-R033 native-MTP canary state,
  the pool-model candidate row identity and the shard-group fields. A
  further entry therefore fails closed wherever one of them is required.
  Each further entry keeps its own SPEC-010-R007 identity pin, set by its
  first verified identity and carried across heartbeats while it stays a
  further entry, and its own SPEC-036 FR-25 suspension and verification.
  The primary entry is the session itself.
- *Slots and state.* Slot accounting is per entry: a dispatch to a further
  entry takes and returns that entry's seat only and never the primary's or
  the session's; the primary's seats are the session's. Entry slots are not
  additive across entries: a dispatch the provider refuses for lack of shared
  memory returns the seat it took and holds that entry at zero routable
  seats until a heartbeat with status `ready` or `busy` reports free seats
  for it (the free count is then at most the count before the refusal); a
  heartbeat without free seats for the entry keeps the hold. The refusal is
  the existing retryable over-capacity outcome, never a breaker fault. Only an
  entry in state `warm` is routing-eligible. Session-level state (`draining`,
  `degraded`, `unavailable`, disconnect, the breaker) applies to every entry.
- *Routing.* A candidate is a (provider, model) entry. Selection, the
  SPEC-002-R005 measured-performance store (already keyed by provider and
  served model), the throughput floor and the SPEC-004 objective all read the
  entry. The coordinator MUST NOT assume an entry's solo throughput while its
  sibling entries are busy: it uses the entry's reported contended
  `throughput_tps_estimate` and its measured decode. Every dispatch to an
  entry carries `served_model_id` naming it, on `preflight` and
  `inference_request` or as `X-MacProvider-Served-Model`. Sticky routing
  records and matches the (provider, served model) entry, so a sticky entry
  for one model is not a hit for another model of the same provider. A
  provider pin keeps one entry per provider: the one serving the requested
  model, else the primary, which then fails the model check. The slot queue
  keys a further entry as `<provider_id>#<case-folded model>` and the primary
  entry by the bare provider id, so plaintext, relay-blind and privacy-class
  reservations on the primary's seats share one queue and a waiter for one
  member is never granted another member's seat. Relay-blind,
  privacy-class, pool-model and external-runtime (BYOM) routing read the
  session as before, that is the primary only.
- *`model_not_loaded`.* When a dispatch to an entry is answered
  `model_not_loaded` before any byte reached the buyer (a `preflight_ack`
  reason, an `inference_response_end` status `error_model_not_loaded`, or an
  HTTP 503 with that error code), that entry is unavailable until the
  session's next heartbeat replaces the entry set; the session and its other
  entries are untouched. The request fails over to another candidate like a
  queue-full refusal, outside the buyer retry budget, and the attempt is
  logged with `error_model_not_loaded` and null usage: it is never settled
  and is not a breaker fault. A strike counts once per heartbeat generation
  of the entry. Strikes are kept per session and sanction identity, aged
  only by the 120 s window: a state change, a drop and re-add of the entry
  or a promotion keeps them. When a model reaches its second strike within
  120 s (the default breaker threshold and window), the answer is a breaker fault
  (`repeated_warm_entry_model_not_loaded`) for the session and the request
  takes the ordinary path, retry budget included. This is a stated
  trade-off: two genuine eviction races on one model within 120 s (a member
  evicted between the heartbeat that showed it warm and the dispatch) also
  count as a breaker fault, because the coordinator cannot tell them from a
  member advertised warm that is never loaded. A provider without
  `warm_models`, or with a warm set of one, keeps today's handling of the
  same answer.
- *Pool and operator views.* `/poolz` has one row per entry for a provider
  that sent `warm_models`; such a row adds `served_model`, `primary` and
  `warm_state` (the entry's `state`), and a provider without `warm_models`
  is one row without them. The `/poolz` summary counts provider sessions:
  `total_slots` and `free_slots` are the session's own (primary) slots,
  because entry slots are not additive, and `models` lists every entry's
  model. `/v1/models` lists each entry's model. The gateway counts the rows
  of one session once for pool-level and serving counts (in service when any
  row is, with the best state of its rows) and keeps per-model counts per
  row. The operator explorer (SPEC-007) lists in `models_available` the
  model of every entry that is in service and whose hash status is not
  `mismatch` or `invalid`, keeps its provider counts and slot totals per session,
  and adds to each provider row `warm_models`: one object per entry, primary
  first, with `model_id`, `primary`, `state`, `slots_total` and `slots_free`
  (the entry view's seats), and an empty list for a provider without
  `warm_models`.
- *Settlement.* The route snapshot's `model_id`, `spec008_hash_status`,
  `provider_reported_model_hash` and `expected_catalog_model_hash` (SPEC-022)
  come from the dispatched entry, the snapshot records that the attempt was
  dispatched to an entry of a multi-model session whose own SPEC-036 key is
  `passing` and whose `model_id` spelling is its sanction identity
  (`served_model_dispatch`, SPEC-022 R-16.2a; 0 otherwise, also while
  compute-integrity scoring is off), and the request settles against
  that model. The provider earnings read (SPEC-005 §11.4)
  reports `credits_by_model`, the payable credit total split by each row's
  model, so a provider sees what each of its models earned; the split sums
  to `total_credits` less any credit rows without a model, which are left
  out of the split.
- *Trust.* No trust tier, admission tier or attestation label is minted,
  upgraded or downgraded by the number of warm models.
