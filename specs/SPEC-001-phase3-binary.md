# SPEC-001 — Phase 3 Binary: Mac Provider Inference CLI

**Version:** 1.9.69 (2026-12-10, a paused provider releases its model memory and stops idle prewarm)

**Change log v1.9.69 (2026-12-10, Related: #2772):** FR-16: idle prewarm
also skips while the operator pause fence is set (`operator_paused`) and under
`warning` or `critical` host memory pressure (`memory_pressure`); an operator
pause cancels a running prewarm (`idle_prewarm_cancelled_by_operator_pause`).
These reasons and that event are logged locally and not forwarded on the
coordinator wire.
§SPEC-001-R011 item 4: once paused and idle, the native MLX primary releases
its weights through the creative-hold unload path; `/v1/status` then reports
`model_released_for_operator_pause=true` and keeps `model_loaded=true`
(local clients that predate the flag still see a usable model), and the
first admitted local request reloads the same verified model before it runs.
A reloaded model idle for 300 s is released again. Resume reloads before the
pause fence is cleared and is refused (`model_reload_failed`) while the
reload fails. `provider verify` keeps the pause exception for a released
paused serve. `/v1/status` gains `model_released_for_operator_pause`; no
coordinator wire field, trust tier or attestation label changes.

**Change log v1.9.68 (2026-12-06, Related: #2675):** FR-27 and §6.5: a new
`inference_response_end` status, `tool_calls_dropped` (`retryable:false`),
for an auto tool_choice turn with no prose whose every tool call was dropped
(SPEC-018 §3.1.1). Unlike the other error statuses its frame carries the
turn's `usage`, because the turn is billed like a completed reply, and,
under settlement metadata, the turn's v0.4 `receipt` with
`terminal_state_ts_unix_ms`, `receipt_pending_deadline_seconds` and
`late_receipt_settlement` as a `complete` frame carries them (corrected in
place by the second audit fix). No trust tier or attestation label changes.

**Change log v1.9.67 (2026-12-05):** §SPEC-001-R012: the provider-to-coordinator
limit counts a whole message, however it is fragmented, and a `hello` or
`auth_request` is at most 256 KiB. No wire field, trust tier or attestation
label changes.

**Change log v1.9.66 (2026-12-04, Related: #2646):** §SPEC-001-R011: a network
request admitted native no longer preempts local work that runs on continuous
batching. The local request waits in the scheduler while the buyer runs native
MTP, then continues by itself. It also waits while a network request is short
of memory or KV blocks, and it never goes ahead of a queued network request.
Local work outside the scheduler is still preempted. No trust tier or attestation label changes.

**Change log v1.9.65 (2026-11-17, Related: #2420):** §SPEC-001-R011: a local
request that carries no `X-Request-ID` runs under the provider-generated
request id, so continuous batching serves it. A network request without one
is unchanged, and an invalid `X-Request-ID` is still refused. No trust tier
or attestation label changes.

**Change log v1.9.64 (2026-11-16, Related: #2338):** §6.16 R019: a further
member's native-MTP admission is resolved, when it loads, against the catalog
release the process started on; a later release that newly admits a member is
not picked up for that member until the process restarts (current limit). The SPEC-048-R013
admission pickup follows the boot model and is abandoned, with nothing cut,
once another member has been promoted to primary. R017: any non-empty
operator `MLX_MAX_MB_PER_BUFFER`, an integer or not, is the operator's and
never conflicts, in the loader and in the autotune plan alike. No trust tier
or attestation label changes.

**Change log v1.9.63 (2026-11-16, Related: #2338):** §6.16 R017: a model
family with no explicit command-buffer requirement runs under whatever
`MLX_MAX_MB_PER_BUFFER` the process's Metal device was created with and
never conflicts; a conflict exists only when the family explicitly requires
a value and the process's effective value differs (an operator-set value
still never conflicts). The loader's decision, `warm_set` `check` and the
*Fit plan* apply the same rule. A conflict is reported under its own code,
`command_buffer_budget_conflict`, in the `warm_model_load` event, the
control-socket reply and `models warm`, no longer as `unsupported_model`. No
trust tier or attestation label changes.

**Change log v1.9.62 (2026-11-16, Related: #2338):** §6.16 R017: a
`warm_set` `check` that plans an eviction also makes the decision `load`
makes once the planned members are unloaded, and answers
`fits_after_eviction` only when that decision fits without a further
eviction, else `insufficient_memory` with that decision's figures. The
control socket's `entries` name as primary the member the provider status
names (the wire's source), listed first, so status agrees with the heartbeat
at a promotion. No trust tier or attestation label changes.

**Change log v1.9.61 (2026-11-16, Related: #2338):** §6.16 says what the
code does. R016: a promotion switches the wire in one step, the provider
status naming the new primary's member, so every handshake and heartbeat
lists each member once with one primary that is the top-level model; model
ids are compared after one fold, Unicode NFC then lowercase, in config
validation, the warm-set table, the wire and routing. R017: the control
socket gains a `warm_set` `check` action that runs the loader's own load
decision without loading, with its reply's `check` object; the *Fit plan* is
an estimate from local files and is labelled as one (`estimate` true in its
JSON, `source` `estimate` in `models warm check`), no longer described as the
runtime's decision; `models warm check` asks the running provider through
`check` first. New R017 *Current limits*: with several models loaded, an
admission caller that names no member reads the last-loaded model's KV bytes
per token. R019: a further member's continuous-batching self-check holds that
member only (its entry advertises no free slot and the check waits for that
member's earlier requests); the primary's own check is unchanged. No trust
tier or attestation label changes.

**Change log v1.9.60 (2026-11-16, Related: #2338):** §6.16 says what the
code does. R017 *Configuration* adds `warm_model_limits` (per further model
`context_tokens` of at least 1 and `slots` from 1 to 32, config file only)
and says how a further model without its own context inherits
`max_context_override`, which `provider context set` and `rollback` now
check against that model's limit too. The control-socket `warm_set` `load`
takes optional `context_tokens` and `slots` and answers `invalid_request`
with detail `invalid_limits` outside those bounds. New *Fit plan* paragraph:
the arithmetic `models warm check` and `autotune --recommend --warm-set` run,
its inputs, its cross-check against the runtime load decision and its three
decisions; it never lowers the main model, evicts, loads or downloads, and
runs only for a model the operator names. New *Operator commands* paragraph:
`models warm check` (text, or `models_warm_check.v1` JSON) and `--save`,
`--context` and `--slots` on `models warm load|unload`, with the restart
notice and the exit codes. R018 *Current limits*: a demoted main model keeps
a measured throughput instead of reporting 0. No trust tier or attestation
label changes.

**Change log v1.9.59 (2026-11-15, Related: #2338):** §6.16 says what the
code does. R016: the top-level fields that describe the primary are written
from the primary's `warm_models` entry, field by field (listed), so they
always agree, including the contended `throughput_tps_estimate`;
`warm_models` is sent by every process that loads its model itself, also for
one model, and never by an external loopback runtime or a shard group; a
member outside the session's declared models is left out, and a primary
outside them sends no `warm_models`. Per-member entries also carry
`tool_selection_capabilities` and `vision_runtime_capabilities`. R017: the
model liveness tracker does not track warm-set loads. The SPEC-012 R-4.4.10
`add` the §6.16 introduction names is marked as not built. R018: the contended
estimate formula as built, with its current limits after a promotion. R019:
member self-checks run one at a time across the process; the SPEC-047
admission binding and the native-MTP canary stay per session. No trust tier or
attestation label changes.

**Change log v1.9.58 (2026-11-15, Related: #2338):** §6.16 matches what is
built. R016: a switch to a warm member promotes it (SPEC-011 R-3.10.3) and the
primary-only fields follow it, except the KV disk tier, which stays with the
runtime the process started; `served_model_id` travels in the outer
`inference_request` routing frame, also for a SPEC-008-wrapped or SPEC-041
relay-blind request; each further member loads from its own signed catalog
binding. R017: a further member's `slots_free` is its `slots_total` minus the
requests holding it. New *Control socket* paragraph defines the `warm_set`
request and response frames. No trust tier or attestation label changes.

**Change log v1.9.57 (2026-11-15, Related: #2338):** Lifts the
one-model-per-process limit (SPEC-010 L-3). New §6.16 adds `SPEC-001-R016`
(warm set, primary model, `warm_models` on the handshake and heartbeat,
`served_model_id` routing, wire compatibility), `SPEC-001-R017` (one memory
budget, row admission against it, load, LRU eviction of idle unpinned models,
pinning, `warm_models` configuration), `SPEC-001-R018` (no cross-model
batching, one GPU submission order, token parity, fairness, contended
capacity) and `SPEC-001-R019` (signed CB / native-MTP admission and the
batched-isolation self-check per member; receipts bind the serving member).
A provider without `warm_models` (every earlier binary) is served exactly as
before; a provider built to this section always reports it. No trust tier or
attestation label is minted, upgraded or downgraded. Rationale: a lab
prototype on a 256 GB M3 Ultra (2026-11-13) held a large MoE model and an 8B
model in one process, both decoding at once: both models' tokens matched solo
in all 18 runs, and the two models kept 0.69 and 0.50 of their solo decode
rates, no worse than the same two models in two separate processes (which share
no memory budget and cannot give the second process the device attestation
tier). Separate GPU streams per runtime gave no gain over one shared stream.

**Change log v1.9.56 (2026-11-13, Related: #2341):** A completed
`inference_response_end` (§6.6) carries `served_path`, the serving path that
ran the request (`serial`, `continuous_batching`, `native_mtp` or
`shard_group`) and the mean number of active scheduler rows over its decode
steps. It is a top-level frame member, not part of `usage`, the receipt or the
SPEC-015 v0.4 tuple, and it is not sent on relay-blind or privacy-class
dispatch, on an external loopback runtime, for a replayed result, or on the
direct HTTP endpoint. It is self-reported and unverified; the coordinator
checks it for consistency and uses it only as a gateway telemetry label
(SPEC-002-R007).

**Change log v1.9.55 (2026-11-13, Related: #2319):** The capacity heartbeat
(§6.5.1) gains `decode_tps_since_last`,
`native_mtp_proposed_tokens_since_last` and
`native_mtp_accepted_tokens_since_last`. Each is aggregated once per completed
buyer request from its request timeline and native-MTP row counters; nothing
is added to the decode loops. `throughput_tps_since_last` and the
`spec_decode_*` fields are unchanged. The relay usage object now carries the
four request-timeline timing fields with the meaning the direct HTTP usage
object gives them; billing fields and `completion_tokens` are unchanged, and
the relay still carries no `macprovider_generation_ms`.

**Change log v1.9.54 (2026-11-13):** The provider's direct HTTP
`/v1/chat/completions` usage object (§6.3) documents its vendor timing fields.
Four new fields, `macprovider_queue_ms`, `macprovider_first_token_ms`,
`macprovider_first_answer_ms` and `macprovider_decode_ms`, come from one
per-request monotonic timeline and mean the same on every serving path.
`macprovider_generation_ms` is unchanged; its per-path meaning is now written
down. Billing fields, `completion_tokens` and the relay usage are unchanged.

**Change log v1.9.53 (2026-11-10, Related: #2269):** The local Messages
translation maps `thinking: disabled` to `reasoning_effort` `none` (was `low`),
as the gateway does (SPEC-006 v0.9.75). Under SPEC-018 v0.3.16 an explicit
`low` turns thinking on for a template with a thinking switch; `none` keeps it
off, and renders `low` where a model cannot disable reasoning.

**Change log v1.9.52 (2026-11-07, Related: #2246):**
The five-second heartbeat bound in SPEC-001-R001 covers only the WebSocket
send. Building the heartbeat, which reads runtime, conversation-cache and
scheduler state, happens before the bound starts, so a long-context CB commit
that holds that state for seconds no longer makes the provider cancel its own
session. A build that never finishes is still caught by the 15-second
heartbeat watchdog. The `preflight_ack` is answered from a lock-protected
copy of the provider's status, model-loaded state and context capacity, read
in the WebSocket receive task, so it never waits on the status actor, the
runtime, or earlier inbound frames. Its fields and rejection reasons are
unchanged.

**Change log v1.9.51 (2026-11-06, Related: #2198):**
The native-MTP mode (`native_mtp_mode`, `MACPROVIDER_NATIVE_MTP_MODE`,
`--native-mtp`) defaults to `auto` instead of `off`, so a CLI cut needs no
per-provider mode change. `auto` still selects native MTP only for a tuple a
signed SPEC-048-R014 admission entry admits; everything else decodes
ordinarily. An explicit `off` at any layer disables it.

**Change log v1.9.50 (2026-10-31, Related: #2192):**
Adds `SPEC-001-R015`. The provider holds a tool call until it is complete, to
emit canonical arguments, drop a duplicate call and check byte caps on the
whole call (SPEC-018), and holds structured-output content until it validates
(SPEC-019). Nothing reached the gateway during the hold, so under concurrent
prefill a tool-only turn went 9-51 s without a frame and the gateway's
decode-idle timer cut it. The provider now sends a byte-free
`inference_response_progress` frame (§6.6) at most once per second while
tokens are generated into held output; the coordinator turns it into a
decode-progress comment for an opted-in gateway (SPEC-006-R026). Held output
and every buyer-visible byte, receipt, chunk sequence and settlement are
unchanged.

Amends `SPEC-001-R013`: a continuous-batching row cut or cancelled after it
joined decode keeps its prompt snapshot as the conversation entry instead of
dropping the entry, so the gateway's retry of the cut turn hits the cache. A
row cancelled during prefill still commits nothing.

**Change log v1.9.49 (2026-10-26, Related: #2164):**
Adds SPEC-001-R014 for loopback-only SDXL-Turbo image generation and amends
R009/R011 to admit explicitly marked local-app creative work. A bounded
creative hold fences customer admission only when memory requires unloading
the language model, restores it after cancellation/failure or the 120-second
warm interval, and never attributes images to customer work or earnings.
Runtime fixtures and app tests do not establish real-weights lab acceptance
or released-provider acceptance; both remain pending.

**Change log v1.9.48 (2026-10-26, Related: #2160):**
Amends `SPEC-001-R009` to add the loopback `POST /v1/messages` adapter for
Anthropic clients. It reuses Chat Completions admission and inference, including
SPEC-001-R011 local-work classification, accounting and customer preemption.
Local status advertises `local_anthropic_messages_v1`; capability discovery
names the supported Messages endpoint. Translation tests alone do not establish
Claude Code or released-provider acceptance.

**Change log v1.9.47 (2026-10-25):**
Clarifies FR-13 / `SPEC-001-R001`: heartbeat staleness requests an in-process
reconnect before any fatal recovery action. A coordinator outage, including a
runtime restart, must preserve the provider process and loaded model while
reconnecting with backoff. The fatal recovery watchdog observes failure of
local session teardown to progress after reconnect is requested, not time
without a successful coordinator heartbeat. Authentication protocol safeguards
and signal-owned shutdown remain unchanged.

**Change log v1.9.46 (2026-10-25, Related: #2111):**
Adds `SPEC-001-R013`. The provider checked a cancel only between decode
tokens, so a request with a very long prompt that was cancelled before its
first token kept prefilling to the end and held its serving slot. A cancel now
stops a
request during prefill within one prefill chunk, on the serial and
continuous-batching paths, and a cancelled request commits no
conversation-cache entry or prompt snapshot. The cancel terminal and its
settlement are unchanged (FR-26, SPEC-015 §N.7). No wire field, trust-tier,
settlement or hardware-acceptance claim is added.

**Change log v1.9.45 (2026-10-25, Related: #614):**
Adds `SPEC-001-R012`. A provider's WebSocket client fails the whole session on
one message over its limit, and Foundation's default limit is 1 MiB, so a
prompt of about 784 KB (sealed and base64-encoded into an `inference_request`
of about 1.07 MB) dropped the provider's coordinator session and the buyer got
503. The provider now accepts coordinator-to-provider messages up to 64 MiB and
advertises its limit in `auth_request.tier2_capabilities.ws_max_message_bytes`.
The coordinator never writes a text frame larger than the session's limit (the
legacy 1 MiB when not advertised): it refuses that request with 413
`request_too_large`, sends nothing, spends no AEAD sequence number and keeps
the session. Provider-to-coordinator frames are bounded at 4 MiB, the floor of
the coordinator's `ws.max_frame_bytes`. The §6.6 16 MB `inference_request`
bound and the OQ-4 position are replaced. No trust-tier, settlement or
hardware-acceptance claim is added.

**Change log v1.9.44 (2026-10-23, Related: #2107):**
SPEC-001-R007 adds one optional member to a `tool_selection_capabilities`
entry: `schema_profiles` (array of strings). The provider declares
`["ordinary-parameters-v1"]` when its guaranteed modes accept ordinary OpenAI
parameters objects (SPEC-018 v0.3.3 §3.11). Old receivers ignore the member;
an absent member means the strict schema subset only.

**Change log v1.9.43 (2026-10-22, Related: #2084):**
Registers one more SPEC-051 shard-group message, owned by SPEC-051-R029: the
member message `shard_member_health`, which a session advertising
`shard_member_v1` sends once its `shard_member_hello` is accepted, on its
heartbeat cadence and on a change of its health or links. The coordinator
consumes it for group availability (SPEC-051-R015) and sends no answer. A
session that advertises neither shard capability is unaffected.

**Change log v1.9.42 (2026-10-22, Related: #2084):**
Registers the SPEC-051 shard-group extensions to this wire protocol. Their
grammar and semantics are owned by SPEC-051-R029, the convention SPEC-036 uses
for its scoring messages. Two `auth_request.tier2_capabilities` booleans,
`shard_group_head_v1` and `shard_member_v1`; head messages
`shard_group_register` and `shard_group_heartbeat`; the member message
`shard_member_hello`; coordinator messages `shard_group_register_result`,
`shard_group_status` and `shard_member_hello_result`; and, on a head session
only, the `group_attestation` member of `inference_response_end`
(SPEC-051-R019) and the terminal status `error_shard_group_failed`
(SPEC-051-R021, SPEC-051-R022). A session that advertises neither capability
is unaffected. No trust-tier, settlement or hardware-acceptance claim is added.

**Change log v1.9.41 (2026-10-22, Related: #2107):**
The provider implements SPEC-018 v0.3.1: a Qwen-grammar output made only of
untagged `{"name","arguments"}` call bodies (optionally in one `<tools>`
wrapper) is parsed as tool calls and held from the stream until the final
parse; gpt-oss Harmony `analysis` bodies are returned as `reasoning_content`
with `reasoning_tokens`; a request stop string matches only the visible final
body; a `length` finish inside the analysis channel returns
`finish_reason:"length"` instead of 502; `required`/named admit an ordinary
OpenAI parameters object (required-keys output check when outside the strict
subset); every guaranteed-call profile resolves through the configured catalog
id alias.

**Change log v1.9.40 (2026-10-22, Related: #2107):**
The provider implements SPEC-018 v0.3.0 on every serving path (serial,
streaming, continuous batching, native MTP rows): the tool-call grammar comes
from the loaded chat template (mlx-swift-lm `ToolCallFormat`), with a
catalog-family fallback; tool history reaches the chat template as structured
messages; a prompt that leaves `<think>` open splits the output into
`reasoning_content` (streamed as `delta.reasoning_content`) and content, with
`usage.completion_tokens_details.reasoning_tokens`; `reasoning_effort` reaches
the template (default `low` with tools). Chat responses carry prose written
before a tool call as `content`. Speculative (draft-model) decoding is not
used for a reasoning-split request. A chat template `raise_exception` during
prompt rendering is a 400 `invalid_request`.

**Change log v1.9.39 (2026-10-19, Related: #2054):**
Amends `SPEC-001-R011` and the coordinator HTTP-forwarding wire contract.
Local work is now opt-in: only a loopback request with exactly one
`X-MacProvider-Origin: local-app` and no coordinator marker or settlement
metadata is local; unmarked clients, observe-mode dispatches and coordinator
probes are network. The coordinator sends `X-MacProvider-Origin: coordinator`
on every HTTP-direct dispatch (buyer requests, canary probes and warmup
gates). Local requests are checked for preemption between serial prefill
chunks, are never native-MTP eligible, are admitted one at a time on a
multi-slot unpaused provider, and are preempted by a warm-swap drain and when
the SPEC-038 self-check hold begins (`local_drain_timeout` reports an idle
drain timeout). Network direct-HTTP requests keep handle acquisition before
admission. Local request log lines carry a `local:`-prefixed `request_id`. A
coordinator that receives `local_preempted` treats it as a retryable provider
failure. No trust-tier,
settlement or hardware-acceptance claim is added.

**Change log v1.9.38 (2026-10-18, Related: #2054):**
Adds `SPEC-001-R011` and amends `SPEC-001-R009`. A request on the loopback
listener without coordinator settlement metadata is local use. Local use is
not billable and is never counted in heartbeat, buyer-facing or persisted
request statistics; `/v1/status` reports it under `local_usage`. Local
requests yield to network buyers: a reserved buyer slot when more than one
slot is served, queueing behind buyers, and preemption within a bounded
window with HTTP 503 `local_preempted`. No trust-tier, settlement or
hardware-acceptance claim is added.

**Change log v1.9.37 (2026-10-16, Related: #2018):**
Adds SPEC-001-R009/R010 for the provider-local stateless Responses subset and
bounded exact tokenizer/template utilities. These reuse the loaded runtime and
capacity ownership. Local OS clients are trusted without bearer authentication;
nonlocal browser-origin requests are rejected. SPEC-045 buyer-proxy authentication and
public gateway authentication remain separate. Hardware and released-provider
acceptance remain pending; contract fixtures do not establish live acceptance.

**Change log v1.9.36 (2026-10-15, Related: #2016):**
Adds `SPEC-001-R008`: exact loaded native-image implementation identity on
hello/auth/heartbeat, consumed only with SPEC-006-R022 qualification. Native
media must reach the VLM processor or fail explicitly before generation.
No trust-tier or settlement authority is added.

**Change log v1.9.35 (2026-10-15, Related: #2014):**
Adds `SPEC-001-R007` (§6.5): optional loaded-model/runtime-bound
`tool_selection_capabilities` on hello, v2 auth initial and heartbeat frames,
and the `tool_selection_validation_failed` terminal status. SPEC-018-R006
owns mode support and validation semantics; SPEC-006-R021 owns buyer routing
and projection. These are capability assertions, not a trust-tier or released
hardware acceptance claim. AC-18.11 retains the historical v1.3/v1.2.4
comparison and permits this explicit additive extension on current frames.

**Change log v1.9.34 (2026-10-14, public-repo cleanup):** Editorial, no normative change: generic wording for the third-party marketplace seller integration.

**Change log v1.9.33 (2026-10-13, engine profile heartbeat object, #1355):**
Adds `SPEC-001-R006` (§6.15.2.1): the optional closed `engine_profile`
heartbeat object (`engine-profile-v1`: engine family, continuous-batching
granted slots, native MTP active, chip class, RAM class, max stable context).
It is a self-report and a routing prior only; the coordinator measures
performance from served traffic (SPEC-002-R005) and drops a malformed profile
without rejecting the heartbeat. Old coordinators ignore the key.

**Change log v1.9.32 (2026-10-08, pool-only GGUF startup count):**
Scopes v1.9.31's independent startup recount to runtimes with an expected
trusted tokenizer binding. MLX snapshots and GGUF runtimes configured with a
signed sibling snapshot digest still require that recount, failing closed if
it cannot load or changes. A GGUF runtime without a signed sibling binding
uses its bounded upstream completion count for this advisory startup estimate
only. Pool-only identity intentionally excludes catalog identity; absence of a
catalog sibling must not make that valid serving class permanently unroutable.
Identity checks, tool rejection, the token budget and deadline remain required.
This grants no usage, receipt, cancellation, attestation or settlement authority.

**Change log v1.9.31 (2026-10-07, trusted loopback startup count):**
Tightens the v1.9.29 loopback FR-20 startup probe count authority. A loopback
startup throughput estimate no longer uses content-delta count as an authority
or cap. It counts the minimum of the upstream's own completion count
(`usage.completion_tokens`, or llama.cpp `timings.predicted_n`) and the trusted
pinned-tokenizer recount of the returned assistant content. Both counts must be
positive and independently `<= max_tokens`. Tool-bearing results, unavailable
trusted tokenizer, or pinned-tokenizer identity change fail closed to a 0
estimate without sending buyer usage, billing, request-log, or receipt evidence.

**Change log v1.9.30 (2026-10-06, cancel_request delivered-output boundary):**
`cancel_request` (§ 6.6) gains the optional integer `delivered_output_bytes`
(#1690 BUG-2). The coordinator sends it on a `buyer_disconnected` cancel for a
streaming attempt whose delivered output it tracks: the SPEC-015 §N.5
canonical delivered byte count the buyer had received when the coordinator
retired the request. Chunks the provider streamed after that point are dropped
by the coordinator and never reach the buyer, so a provider that receives the
field binds its `buyer_cancel` receipt to the prefix of the content it sent
whose canonical byte length equals it (SPEC-015 §N.7). The prefix must end at
the end of a content frame the provider sent, with no tool call opened;
otherwise the provider issues no receipt. Without the field the provider
binds everything it sent, as before. Older providers ignore the field;
the frame stays tolerant of unknown fields. Relay-blind and other cancels
omit it.

**Change log v1.9.29 (2026-10-06, loopback startup throughput probe):** A
loopback serving runtime (SPEC-046, SPEC-010-R007/R009) now runs the FR-20
startup probe through its upstream chat-completions leg instead of reporting
0 (#1690). A 0 estimate sits below the coordinator's
`min_provider_throughput_tps` routing floor, so no loopback provider could
route. The probe uses the native prompt and token budget, one streamed
generation under a 60 s bound that also covers the identity checks before and
after it. Its rate is the native probe's quantity, computed by the same
formula: completion tokens over the total elapsed time of the request, prefill
and any upstream model load included. The v1.9.29 count authority was tightened
by v1.9.31. It is never usage, billing or a receipt.
Success sets `throughput_source: startup_probe`; failure reports 0 with
`none`, logs one `event=loopback_startup_throughput_probe` line with a reason
code, and does not stop `serve`. The wire field is unchanged.

**Change log v1.9.28 (2026-10-05, relay-blind settlement receipt wire):**
Adds `SPEC-001-R005` (#1851) with three closed wire additions for the SPEC-022
R-14 relay-blind settlement lane. The provider advertises
`tier2_capabilities.relay_blind_settlement_receipt_v1: true` in its
initial-stage `auth_request`. A relay-blind `inference_request` may carry a
`relay_blind_settlement` metadata object. It is distinct from the SPEC-015 v0.4
`settlement` object, which a relay-blind dispatch still must not carry. The
terminal `inference_response_end` carries one
`relay_blind_settlement_receipt` (SPEC-015 §N.13). Plaintext frames, the v0.4
`settlement` and `receipt` fields, and older binaries are unchanged. Under
SPEC-022 `enforce`, a session without the capability never receives
relay-blind work. A claimed attempt that ends before a pinned runtime handle
exists, or whose handle has no model hash, does not resolve the snapshot model,
or has no validated usage, withholds the receipt; the coordinator treats that
as missing evidence (SPEC-022 R-14.6). Duplicate-member detection on
`relay_blind_settlement` is the coordinator's obligation, because the provider
JSON parser cannot observe duplicate members.

**Change log v1.9.27 (2026-09-30, authenticated dispatch output limit):**
Adds optional coordinator dispatch metadata `max_output_tokens` to cleartext and
Tier-2 `inference_request` payloads, plus the equivalent
`X-MacProvider-Max-Output-Tokens` header on coordinator HTTP forwarding. The
provider applies the smaller of this non-negative limit and any buyer-authored
`max_tokens`; omission uses the dispatch limit. The original request body and
prompt source remain byte-for-byte/hash unchanged for SPEC-015 receipts.

**Change log v1.9.26 (2026-09-27, native-MTP local control surface):**
Registers the default-off provider-local configuration and status boundary
consumed by SPEC-048. The mode is locally selected only; it adds no coordinator
heartbeat or state-update field and grants no production eligibility by itself.

**Change log v1.9.25 (2026-09-27, operator resume fresh-session recovery):**
Adds `SPEC-001-R004`. A provider paused by the local operator is represented to
the coordinator as unavailable. Because provider-originated ready updates are
intentionally unable to recover an unavailable session, resume closes the
accepted WebSocket after publishing `operator_resumed`; the ordinary reconnect
loop performs a fresh authenticated registration and buyer-serving readiness is
confirmed on that new session. This preserves the coordinator's anti-laundering
rule for faulted/breaker-held sessions while removing the restart requirement
reported in #1755.

**Change log v1.9.24 (2026-09-24, continuous-batching queue pressure on the WS
relay):** FR-27 maps the two SPEC-038 pre-admission queue-pressure outcomes
(`continuous_batching_stream_backpressure`,
`continuous_batching_queue_wait_timeout`) to `error_queue_full`, the existing
re-routable capacity status. They previously fell through to `error_internal`,
which SPEC-002 FR-P14.1 answers with a non-rerouted 502 although no inference
ran. Post-token delivery backpressure stays `error_internal`.

**Change log v1.9.23 (2026-09-23, operator context workflow):** Adds FR-20b,
`malibu-cli provider context explain|set|rollback` (#1689 part 3): explain
the effective context and its source, limits, slots, KV-memory estimate, and
advertised value; set it with bounds and memory preflight, a config backup, and
an optional restart plus FR-20a verification; roll back to the newest backup.
Adds the `recommendation_apply` value to the FR-17 `max_context_source` enum,
backed by the `max_context_override_provenance` key that `autotune --recommend
--apply` writes into `config.yaml` itself, so a generated
`max_context_override` is told from an operator-owned one. The record is bound
to the `max_context_override` value and model it was generated for, not to the
rest of the config; configs without a matching record load unchanged as
`operator_config`, and because it lives in the config file every backup,
rollback, and adoption restore carries it with the value. Older CLIs ignore the
unknown key. A warm `models switch` recomputes a generated context for
the switch target and keeps an operator-owned one, warning when it is under
half of what the target supports. The recomputed context is lowered, not
the operator's slot count, when that many full-context KV caches would not
fit memory (SPEC-023-R018 item 9); `serve` applies the same bound at start to a
generated value when the slot count it runs (after `--max-batch` or the
environment) does not fit, and a switch back serves that lowered value.
When even the 4,000-token floor does not fit those slots, both serve at the
floor with the slot count that fits there instead (a switch back restores the
started count), so no over-envelope pair is served; `status --advanced` warns.
`set` and `explain` count the slots serve runs (`max_concurrency_override`,
else 1). `set --apply` and `rollback` restart only the installed launchd
provider job and refuse when `--config`/`--port` name another provider;
`rollback --no-restart` restores without restarting. The installed job is
found by where its plist is (`gui/<uid>` LaunchAgent or `system`
LaunchDaemon, the loaded one when both exist), never inferred from
`credential_store`, and restarted in that domain; `explain` prints it. `explain`, `status
--advanced`, and the switch notice warn when the served context is above the
model's declared maximum, and `status --advanced` reports a context × slots
KV estimate that does not fit or a generated value serve lowered. The
resource check lists other serve processes neutrally, excluding the serve
listening on the provider port. `provider verify` names an operator pause
(`paused_by_operator`) as the network reason, and for a loaded paused serve or
one whose model was released for the pause (#2772), both reporting
`status: unavailable`, as the local reason too, exiting `3`
(not serving) rather than `2`. `provider verify` gains an internal expected-context gate
used after a restart; after a rollback to a config without an override it
requires the default serve resolves (`ram_tier_default` or `draft_clamp`).
SPEC-023 v0.15.2 stops emitting the 4,000-token floor
as a production context when the model or memory bound is unknown.

**Change log v1.9.22 (2026-09-23, post-change provider verify):** Adds
FR-20a, the read-only `malibu-cli provider verify` command (#1689 part 2). It
polls, with a bounded `--timeout` (default 180 s) and backoff, the local
`/v1/models` and `/v1/status`, the coordinator view `/v1/status` reports
(`coordinator.connected`, `network_state`, `buyer_serving_hold`), and the
public routability feed `GET /v1/stats/routability` on the configured
coordinator the running provider reports, until they agree on model, context,
and slots. It reports each layer, names the stale or disagreeing surface, prints
one proof line, and exits with a distinct code per failing layer; at the
deadline the code is the last completed evaluation's, never a local failure
produced by the deadline itself. `--json`
emits `provider_verify.v1`. Adds the additive `coordinator_origin_v1`
local-status capability and its top-level `/v1/status` field
`coordinator_origin`, the running serve's coordinator as `scheme://host[:port]`,
so the feed is the running provider's, not the invoking shell's. No wire or
config field changes.

**Change log v1.9.21 (2026-09-23, catalog-material readiness hold):** Names
the closed `buyer_serving_hold` set the CLI holds its accepted session through
on an authoritative `buyer_serving=false`: `model_admission_pending`
(SPEC-047-R003(iv)) and the new `catalog_material_missing` (SPEC-022-R002
R-2.7, #1689). The CLI advertises the additive
`tier2_capabilities.catalog_material_hold_v1: true` in `auth_request`; the
coordinator names `catalog_material_missing` only to a session that advertised
it and keeps the pre-R-2.7 readiness verdict for any other session, so older
CLIs never see a hold they would treat as a reconnect. `status --advanced`
labels both holds. The `/v1/status` `buyer_serving_hold` field (gated by
`buyer_serving_hold_v1`) carries the value only while `network_state` is
`not_buyer_serving`.

**Change log v1.9.20 (2026-09-23, local capacity provenance):** Adds the
additive `capacity_provenance_v1` local-status capability (#1689). Under it,
`GET /v1/status` `capacity` also carries `max_context_source`,
`throughput_source`, `throughput_probe_max_tokens`, and
`throughput_probe_model` so an operator can see where the context cap came from
and which short startup probe produced `throughput_tps_estimate`. Existing
`capacity` keys, `throughput_tps_estimate` wire semantics, and every
coordinator-bound field are unchanged. `status --advanced` shows readiness per
layer, labels the startup probe as not a sustained benchmark, and prints the
configured coordinator URL; the default `status` view is unchanged.

**Change log v1.9.19 (2026-09-22, WS relay capacity authority alignment):**
Aligns WS-tunneled relay admission with the provider's advertised current
capacity instead of the former fixed-one relay cap. The relay admits up to the
current `ProviderStatus.capacity.maxConcurrency` / `slots_total` seat count
(default 1; e.g. 8 after an 8-seat advertisement or warm-swap capacity update)
and rejects only overflow with `error_queue_full`; there is still no WS queue or
`Retry-After`.

**Change log v1.9.18 (2026-09-12, Build 1 branch authority alignment):**
Aligns the current Malibu/CLI catalog-economics consumer contract with
SPEC-044 v0.2.10, including reserved `offer_rejected` quarantine and the
rebased preparation recovery authority.

**Change log v1.9.17 (2026-09-12, Build 1 catalog compatibility authority
correction):** Reconciles the shipped v1 three-value catalog-economics
advertisement, freezes category-aware manifest declarations separately from
the flat local-status trio, and scopes fail-closed unknown-value handling to
the three exact generation-selection namespaces under SPEC-044 v0.2.8.

**Change log v1.9.16 (2026-09-12, Build 1 lock-graph authority
correction):** Makes the catalog-economics lock graph exhaustive, serializes
all cancel-visible failed-dispatch state under `failure.lock` then
`cancel.lock`, and gives pre-attachment failure-state acquisition one bounded
fail-closed `dispatch_state_busy` result under SPEC-044 v0.2.7.

**Change log v1.9.15 (2026-09-12, Build 1 pre-work lifecycle authority
correction):** Freezes silent static-card behavior for every unsupported,
partial, mixed, stale, unknown, or disagreeing catalog-economics advertisement;
reserves the unavailable warning and retry only for failure after a valid
exclusive complete pair; and makes exit-3 stale, unavailable, and conflict
results constructive through a bounded non-live `failed_dispatch` record and
terminal event under SPEC-044 v0.2.6.

**Change log v1.9.14 (2026-09-12, Build 1 provider-copy authority
correction):** Freezes the exact admission-only `local_only` English source
meaning and requires distinct truthful English source meanings for local-default
and coordinator-backed `not_offered`. A local default cannot assert offer
history.

**Change log v1.9.13 (2026-09-12, Build 1 catalog preparation oracle
correction):** Corrects the closed admission-state inventory cardinality to 12.
Readiness and usability remain independently evidenced candidate properties;
the `local_only` admission label does not establish either property.

**Change log v1.9.12 (2026-09-12, Build 1 catalog preparation authority
correction):** Defines `settlement_capable` provider copy as conditional
eligibility for qualifying settled requests, never current income; adds the
bounded `busy` cancellation acknowledgement after a two-second monotonic lock
deadline; and keeps the protected cleanup commit interval continuously locked.

**Change log v1.9.11 (2026-09-12, Build 1 catalog preparation authority
closure):** Makes the catalog-economics compatibility matrix complete: a read
is permitted only after one exclusive complete capability/token pair, and both
generations' partial pairs, a dual-generation advertisement, and disagreement
between the manifest and local status fall back without a catalog-economics
call. It also bounds production-adapter stdout, stderr, JSONL partial lines,
and delivery backpressure while keeping attached action workers independent
from catalog refresh cancellation.

**Change log v1.9.10 (2026-09-11, Build 1 catalog preparation authority
correction):** Assigns the catalog-economics invocation contract stable
requirement ID `SPEC-001-R003`, makes v1/v2 advertisement mutually exclusive
so the unchanged read command has one deterministic response schema, and
requires production-boundary old/new CLI/Malibu compatibility evidence.

**Change log v1.9.9 (2026-09-11, Build 1 catalog preparation authority):**
Reserves the capability-gated `models catalog-economics` transaction grammar
owned with SPEC-044 v0.2.0. The exact public forms are
`malibu-cli models catalog-economics --json`,
`malibu-cli models catalog-economics --run <transaction-id> --json`, and
`malibu-cli models catalog-economics --cancel <transaction-id> --json`.
The attached run process alone emits `model_catalog_transaction_event.v1`
JSON lines; cancellation emits one bounded
`model_catalog_transaction_cancel_ack.v1` object. This amendment adds no
transaction-status command/schema, control-socket frame, daemon, or background
worker and does not claim implementation or conformance.

**Change log v1.9.8 (2026-09-10, SPEC-041 composition):** Reserves optional `body_encoding: relay-blind-request-v1` on `inference_request`. Its body is an opaque SPEC-041 envelope; the provider MUST cross-check marker/namespace and MUST NOT parse it as plaintext chat before authenticated decryption. Under SPEC-008 the marker and authenticated dispatch context are inside protected payloads. Relay-blind mode is WS-only to the exact assigned session with no HTTP fallback or failover. This amendment does not enable the draft feature or alter legacy frames.
**Revision note (historical, superseded by v1.7):** v1.3.1 added the `provider_token` (yaml, top-level) /
`MACPROVIDER_PROVIDER_TOKEN` (env) / `--provider-token` (CLI) config key
and mandates the binary attach `Authorization: Bearer <token>` on the
coordinator WS connect when the token is non-empty. Closes
[XSEC-1](../audits/2026-06-10/REPO_AUDIT.md) — "Provider identity
unauthenticated end-to-end" — for pinned providers. No change to the
v2 ECDH handshake itself; the Bearer header is an HTTP-level credential
checked at the WS upgrade (SPEC-002 v1.3.5 § auth) before the v2
handshake starts. Backwards-compatible: a v1.3.1 binary with no
`provider_token` configured sends no Authorization header, matching v1.3
behavior, so a coordinator running with `auth.require_provider_tokens=false`
continues to accept tokenless legacy fleets. Flag flip on the
coordinator is the compatibility cutoff for old binaries.

**Change log v1.9.7 (2026-09-08, last-confirmed buyer-serving):** `GET /v1/status`
`network_state` is coordinator-authoritative via `/v1/pool/check` readiness.
An indeterminate result (timeout, 404 assigned-session miss, 429 retry
exhaustion, or other `nil` verdict) MUST keep the last confirmed
`buyer_serving=true` for that process lifetime rather than rewriting the
provider to `buyer_serving_unknown`. An authoritative `buyer_serving=false`
MUST still publish `not_buyer_serving`. First join with no confirmed true
remains `buyer_serving_unknown`. Local `malibu-cli status` MUST wait at least
as long as Malibu's `/v1/status` client (5s) so a 2s pool/check does not look
like a local HTTP failure. Coordinator `GET /v1/pool/check` MUST look up the
registered provider by `provider_id` (and `assigned_id` when supplied) without
copying the full pool on each request.

**Change log v1.9.6 (2026-09-05, RFC-001 F5 — #1386):** Documents the
`last_supervisor_event` provider-wire extension (§6.15.2): a SEPARATE supervisor
telemetry object (`macprovider.supervisor-event.v1`; SPEC-025 §5.4) on the
heartbeat and `state_update`, distinct from `last_autoupdate_event` and never
merged into it. Observability-only; the coordinator treats it best-effort — an
invalid/oversized/stale value is discarded while the frame is still accepted (it
does not reject the frame). Behavior lands via the cited follow-up code.

**Change log v1.9.5 (2026-09-05, RFC-001 F1/F2 — #1203/#1382/#1383):** Two
watchdog-architecture surfaces. (1) **FR-12** now gates the exit code: a
`consumer_user` serve process exits 0 only under a validated local stop intent
(uninstall/operator-disable/local stop or maintenance; a coordinator drain is
registration-only and never exits); an unsolicited SIGTERM/SIGINT drains
then exits **nonzero** so a launchd `KeepAlive{SuccessfulExit:false}` service
restarts it — the property that lets the companion watchdog's exit-restart be
removed with no clean-exit gap (SPEC-020 R-4.14). (2) Adds the
`model_liveness_token_v1` local-status capability gating a `model_liveness`
object (monotonic model-thread progress token + monotonic age; SPEC-025 §5.2), an
advisory observability signal with no buyer-serving authority. Behavior lands via
the cited code follow-ups.

**Change log v1.9.3 (2026-08-28, BYOM model command taxonomy):** The live
model-management commands are registered as the compatibility oracle for BYOM
follow-on work. `models list` and `models browse` retain the
`model_catalog_json_v1` capability and exact JSON schema strings
`models_list.v1`, `models_browse.v1`, and `model_catalog_error.v1`; the
checked-in Malibu manifest tokens remain `models list.v1` and
`models browse.v1`. New BYOM commands are reserved to SPEC-046/SPEC-047 and
MUST NOT reuse the legacy browse/list schemas or make browse rows actionable.

**Change log v1.9.2 (2026-07-19, fragment referral capability):** A
fragment-aware CLI advertises `referral_fragment_links_v1` in addition to the
status/action capabilities. Malibu suppresses all referral UI without it, so an
already-shipped path/query client cannot falsely negotiate the incompatible
fragment grammar. The first such CLI release is 1.8.49; this does not couple the
independently versioned Malibu app to the CLI marketing version.

**Change log v1.9.1 (2026-07-19, fragment-only referral links):** Public
invite and X-share credentials use the exact
`join_base_url#/<invite_code>[?c=<challenge>]` grammar so website, CDN, and
referrer request URLs never contain referral material. The CLI rejects the
legacy path/query form and validates the fragment before projecting it.

**Change log v1.9.0 (2026-07-16, SPEC-034 integration):**
- The v1 `hello` and v2 initial/proof `auth_request` bootstrap shapes gain an
  OPTIONAL `referral_code` string. It is emitted only from a supported CLI-owned
  onboarding attempt and is covered by the v2 signed transcript. SPEC-003
  FR-C9.7 owns coordinator emission/admission behavior; SPEC-034 owns code policy.
- Local status may advertise `referral_bootstrap_v1` when the installed CLI
  accepts the protected referral-journal handoff, and independently advertise
  `referral_status_v1` for the sanitized owner-only control-socket status
  projection. `referral_advocacy_v1` independently advertises the complete typed
  challenge/verify/cancel/reopen action set. Neither capability exposes the
  provider bearer or raw referral code, and Malibu never calls coordinator
  referral APIs directly.

**Change log v1.8.4 (2026-07-15, runbook item 23 — `auth_state` ack field):**
- §6.5.1 adds the OPTIONAL `auth_state` string on the v1 `hello_ack` and v2 accepted `auth_response` frames — the coordinator's admission verdict (`bearer_validated` / `self_minted` / `bearerless_duplicate`). SPEC-001 owns the field shape/domain; emission is SPEC-003 FR-C9.2a and autoupdate interpretation is SPEC-020 v0.1.7. Additive `omitempty`; pre-v1.8.4 binaries ignore the key.

**Change log v1.8.3 (2026-07-14, issue #585 — admission identity):**
- The v2 initial frame carries CLI-owned current/pending admission keys and an explicit
  recovery marker. Challenge/response frames carry the selected key, authoritative
  generation, active key, and verified-key role.
- Old-key-signed generation-CAS rotation, seven-day previous-key rollback, response-loss
  convergence, and dual-control operator recovery are normative in SPEC-026 §4.3.
- Every durable admission identity rejects v1 bearer-only downgrade, irrespective of
  provider-ID prefix. `/v1/status` reports local custody, coordinator generation/key role,
  pending/previous grace, transition error, and the exact redacted recovery action.

**Change log v1.8.2 (2026-07-14, issue #585 — local status and recovery slice):**
- `/v1/status` now publishes a versioned, capability-gated local contract. Each
  response identifies the observation, its bounded validity, the stable running
  service instance, and the last CLI-authored lifecycle transition. Malibu remains a
  reader/renderer; `macprovider-cli` is the sole lifecycle authority.
- Provider credential diagnostics now distinguish missing, locked, access-denied,
  corrupt, conflict, unavailable, and ready custody without emitting token bytes or a
  token-derived identifier. `credentials status` exposes the same redacted v1
  contract out of process when the HTTP service cannot start.
- `credentials repair` is a narrow CLI-owned transaction. It may import a missing
  item or replace a corrupt item only from an owner-only regular config file
  whose identity remains unchanged during inspection. Conflict and Keychain
  access-state failures refuse mutation. Malibu may invoke this command through the
  validated installed CLI but never writes the Keychain item itself.
- Admission proof signing is CLI-owned. The dormant Malibu identity-signature bridge,
  its control-socket frames, and its unsigned timeout fallback are removed; a
  credentialed provider produces the proof from its durable CLI Keychain admission
  identity or fails coordinator admission.

**Triage note 2026-06-26 (no version bump, no normative change):**
- §10 OQ-1 (streaming usage chunk client compat) and OQ-2 (tier announcement format) are marked RESOLVED inline. Pointer: `docs/OPEN_QUESTIONS.md` 2026-06-26 triage row for SPEC-001.

**Change log v1.8.1 (2026-07-14, issue #585 — Option 2 credential-custody slice):**
- The launchd-managed `macprovider-cli` becomes the authority for the provider bearer.
  It stores the bearer in the macOS login Keychain under service
  `live.malibu.provider.provider-token.v1`, account `<provider_id>`, using the
  legacy login-Keychain default ACL/designated requirement and non-interactive reads.
  It deliberately does not claim a Data-Protection-Keychain accessibility class.
- Existing layered YAML/environment input remains a compatibility source. On startup,
  an existing CLI-Keychain value wins; otherwise the CLI imports the compatibility
  value and verifies a readback before use. A matching private YAML value remains only
  as migration rollback state until that restarted provider proves coordinator
  admission; the CLI then removes it with an exact compare-and-remove transaction.
- Adds `credentials import --config` and `credentials verify --config`. Malibu uses two
  separate installed-CLI invocations against one immutable 0600 snapshot to stage
  custody, but Malibu never removes the live YAML credential. `/v1/status` gains a
  redacted `credential` lifecycle object; no token bytes or token-derived identifier
  are exposed.
- The release carrying this behavior is `binary_version` **1.8.34** (Malibu build 34).
- Release signing pins the stable CLI identifier `live.malibu.provider.cli` so the
  default Keychain ACL is based on a stable designated-requirement identity across
  signed updates. Real signed vN→vN+1, reboot, login, and locked-Keychain validation is
  still a rollout gate under issue #585.

**Change log v1.8 (2026-07-13, issue #540 — in-band AEAD rekey):**
- The release carrying this capability is `binary_version` **1.8.32** (Malibu
  build 32), so 1.8.31 installations can discover it through the normal
  coordinator-advertised update path.
- The v2 initial-stage `tier2_capabilities` object adds
  `in_band_aead_rekey_v1: true`, confirmed by the coordinator in the accepted
  encrypted-leg session.
- §6.15 adds inbound `aead_rekey_request` / `aead_rekey_commit` and outbound
  `aead_rekey_response` / `aead_rekey_committed`. SPEC-008 v0.5 owns their
  cryptographic and lifecycle semantics. The binary keeps one WebSocket and one
  assigned identity; no application inference frame is retransmitted.

**Change log v1.7 (2026-07-12, binary-1.8.31 drift reconciliation — spec-only, reconciled to shipped code; code is source of truth):**
The spec header had drifted to 1.6 (2026-06-22) while the shipped `binary_version`
advanced to **1.8.31**. v1.7 reconciles the three drift areas the runbook named,
plus the additive wire surface that accumulated in between. No code change.
- **FR-11 (rewritten).** The "bounded FIFO queue, depth = 2× concurrency, HTTP
  `429` + `Retry-After`, `rate_limit_exceeded`" contract was **never implemented**
  and is retired. Shipped: a **blocking `AsyncSemaphore(max(1, max_concurrency))`**
  serializes the HTTP inference path (excess requests await a permit, never
  rejected); the WS-tunneled path instead hard-rejects overflow beyond the
  advertised current relay capacity with `error_queue_full` (FR-25/FR-27). The
  §status-code `429` row is struck.
- **FR-16 (rewritten).** No wake-event detection exists (no IOKit power / wall-clock
  jump). The coordinator `warm_up` command is a **no-op** (`degraded`→`ready`, no
  inference). The real warm-up is an **idle-triggered `IdlePrewarmer`** with six
  `idle_prewarm.*` config keys (FR-19), gated on idle-threshold **and** enabled /
  zero-in-flight / thermal / power / model-loaded, battery-gated off by default,
  emitting a single `idle_prewarm_event` frame type whose `event` field carries the
  raw lifecycle string (`idle_prewarm_fired`/`_completed`/`_failed`/
  `_cancelled_by_real_request`/`_skipped`) (§6.15.4).
- **Control socket (§6.9.2, R-6.9.3a).** The shipped `ControlSocketFrame` enum has
  **17** frame types; §6.9 previously documented 5. The 12 additions are enumerated
  with owner cross-refs — receipt-key rotation (SPEC-015), App-track
  metrics/pause/resume/shutdown (SPEC-025 §5.2), and the identity-signature
  challenge/response pair (SPEC-026 §4.3). SPEC-001 owns the transport; the owner spec
  owns each frame's semantics. The socket activates when warm-swap **or** receipt
  rotation is enabled (not warm-swap only), and the peer is authenticated by
  effective UID only (not app identity).
- **§6.15 (new) — additive coordinator-wire surface.** Enumerates the fields/frames
  that later specs own but that transit the binary: `auth_request` tier2
  (SPEC-008) / `credential_bootstrap` (SPEC-003 FR-C9) / catalog-admission
  (SPEC-010/022) fields; heartbeat `hardware_summary` (untrusted SPEC-017 display
  fallback, sub-schema carried here) / all six spec-decode fields (SPEC-028) /
  `last_autoupdate_event` on heartbeat **and** `state_update` (SPEC-020); inbound
  `se_liveness_challenge` (SPEC-008) and the `losslessness_probe_v1.*` family
  (SPEC-030); outbound `se_liveness_response` (SPEC-008) and the SPEC-001-owned
  `idle_prewarm_event`. (Numbered §6.15 to avoid the existing §6.12.)
- **FR-19.** Adds the six `idle_prewarm.*` config keys / `--idle-prewarm*` flags.

**Change log v1.6:**
- **v1.6 (2026-06-22, SPEC-015 v0.1.3 absorption):** Adds one
  parser-optional field to the v2 `auth_request` initial-stage frame:
  `provider_receipt_public_key`. The field carries the provider's
  standard padded base64-encoded 32-byte ed25519 receipt public key for
  SPEC-015 v0.1.3 non-streaming inference receipts. This is additive
  only: the field is NOT required by parsers, absent values preserve
  pre-v1.6 behavior, and the v2 proof-stage frame is unchanged.

**Change log v1.5:**
- **v1.5 (2026-06-21, pair_ot / claim_url wire additions):** Adds
  backwards-compatible coordinator-to-binary wire surfaces needed by the
  SPEC-014 v0.2 GitHub-account binding flow. First, `hello_ack` may carry
  optional `pair_ot` and `claim_url` fields alongside the
  `assigned_provider_token` placement established by SPEC-003 FR-C9.3.
  Second, a proof-stage-accepted v2 `auth_response` may carry the same two
  optional fields, while challenge and rejection-shaped auth frames remain
  ineligible for usable pairing material. Third, the server-push channel
  gains `ownership_event` and `ownership_status` server-push frames, with
  `needs_claim` carried by `ownership_status`. This amendment
  exists because the SPEC-014 v0.2 round-1 A.1 audit found that those
  WebSocket field shapes belong in SPEC-001, the protocol owner, rather
  than in the downstream GitHub-auth consumer spec. L-1 baseline preservation is explicit: a v1.4
  binary or coordinator that omits these fields is byte-identical to current
  behavior, and v1.5 readers MUST treat absent fields as "no pairing signal."
  SPEC-001 v1.5 defines wire shape only. The emission policy for when the
  coordinator chooses to include the new fields is owned by the separate
  SPEC-003 v0.10 FR-C10 amendment.

**Change log v1.4:**
- **v1.4 (2026-06-12, custom model selection):** Closes architect MAJOR-1 from the parallel codex audit on the installer-custom-model PR series (PRs #67/#70/#72): the previously implicit "user picks any MLX model that fits" surface is now normative.
  **(a) `--force` semantics on `models switch`** are extended beyond the v1.3 SPEC-011 cooldown-only contract: `--force` now ALSO bypasses the v1.4 RAM fit guard (`.wontFit` hard-block, `.tight` warning suppression, `.unknown`-on-HF-shape fail-closed override). It still does NOT bypass `SupportedModels.validate` (catalog membership) or the server-side concurrency rejection (an in-flight load still returns `loadingInProgress` per SPEC-011 v0.5 R-3.1.x). The v1.3 prose "suppresses ONLY the CLI-side cooldown soft guard" is superseded by the v1.4 §6.13 contract below.
  **(b) `models browse` subcommand** is added alongside `list / switch / status`. Browse queries the HuggingFace API at `https://huggingface.co/api/models?author=mlx-community&sort=downloads&direction=-1&limit=N[&search=Q]` and annotates each result with the local-Mac `ModelFit` verdict. Filters: `--family <substr>`, `--limit N` (1 <= N <= 200), `--fits-only`, `--max-gb N` (N > 0). Output is tab-separated to stdout; the count summary is to stderr. `HF_TOKEN` env var, if set, is sent as a Bearer header for gated content; the underlying URLSession refuses cross-origin redirects so the token cannot leak.
  **(c) Pre-flight fit guard on `models switch`** is added as a new normative requirement (§6.13). The guard runs after `SupportedModels.validate` succeeds and before any control-socket round-trip. Verdict tiers and headroom constants are shared between the installer (SPEC-003 v0.9 FR-D2.1) and the binary (`MacProviderCore/ModelFit`) so a model accepted at install time is judged the same way at switch time.
  **(d) Forward-looking note on `MacProviderModelCatalog`:** v1.4 places `ModelFit` and `HFClient` in the existing `MacProviderCore` library next to `SupportedModels`. A future revision SHOULD extract these into a `MacProviderModelCatalog` target once the next consumer (download-at-switch with byte-accurate sizing, multi-model `supported_models` mutation, gated-repo flow) lands. The catalog boundary is named here but not yet enforced; the v1.4 module placement remains acceptable for the current consumer set per codex architect MAJOR-2.
  No L-1 wire / on-disk impact: the fit guard is a local CLI policy that runs before the existing socket round-trip, and `browse` is read-only against HuggingFace's public API. No protocol, schema, or `supported_models` advertisement change.

**Change log v1.3.1:**
- **v1.3.1 (2026-06-11, M1-1 / XSEC-1):** Adds top-level
  `provider_token` config key, triple-exposed per house convention
  (yaml `provider_token`, env `MACPROVIDER_PROVIDER_TOKEN`, CLI
  `--provider-token`). Note: this is **flat**, not nested under
  `auth:`, matching the rest of the binary's flat
  `~/.config/macprovider/config.yaml` schema (the `auth.<flag>`
  spelling refers to the COORDINATOR-side `coordinator.yaml` and is
  not the binary's config layout). When set, the binary attaches
  `Authorization: Bearer <token>` to the coordinator WS connect
  (`CoordinatorClient.swift` `openWebSocket`). When unset, no
  Authorization header is sent. Token is redacted from logs (URL
  redaction already in place; headers were never logged; the default
  `webSocketFactory` now uses a dedicated `URLSession` with a
  `NoRedirectURLSessionDelegate` that refuses HTTP redirects so the
  Bearer header cannot leak to an attacker-controlled redirect
  target — M1-1 follow-up after the 2026-06-11 codex security audit).
  The operator is expected to chmod 0600 the config file containing
  this value. Pinned-tier migration uses `coordinator-cli issue-token`
  to mint per-provider tokens, write them into each provider's
  `macprovider.yaml` as `provider_token: <token>`, then flip
  `auth.require_provider_tokens=true` in the COORDINATOR config.
  v1.2.x and earlier binaries cannot send tokens; the flag flip
  is the compatibility cutoff. Stranger / curl|bash onboarding token
  flow is pending Open Question 2 (operator-issued vs self-serve
  provisional). SPEC-002's normative surface is unchanged — the
  validator already exists at `internal/ws/server.go:236-262`; the
  binary now sends Bearer (was: nothing).

**Change log v1.3:**
- **v1.3 (2026-06-06, SPEC-010 v1.5 + SPEC-011 v0.5 absorption):** Adds binary-side surface for two now-LOCKED companion specs. SPEC-010 v1.5 adds `--supported-models` / `--publish-supported-models` flags, gains the two optional v2 `auth_request` initial-stage fields, gains local pre-flight validation per R-3.6.3. SPEC-011 v0.5 adds `--enable-warm-swap` opt-in gate, `--swap-drain-timeout-seconds`, `--ctl-socket-path`, `--switch-state-path` flags on `serve`; adds the `models` subcommand with `list / switch / status` actions; mandates a `ModelRuntime` refactor from immutable `let container` to actor-isolated mutable `current_container` with an atomic-swap state machine; adds an opt-in heartbeat extension carrying `model_hash` (raw lowercase hex) and `loading: bool`; adds a newline-delimited JSON control socket protocol on a macOS-native `$TMPDIR`-based path. ALSO adds a new normative §6.7 v2 `auth_request` handshake section — the v2 contract has been in code since v1.2.x but was never normatively documented in SPEC-001; v1.3 closes that gap. L-1 baseline preserved: with neither flag set, a v1.3 binary introduces no NEW SPEC-010/SPEC-011 fields, sockets, or runtime state beyond the SPEC-010 R-3.6.2 single-entry `supported_models: [model_id]` default (which SPEC-010 v1.5 §4.1 establishes as observably indistinguishable from a pre-SPEC-010 binary on routing, `/v1/status`, and `/v1/models`).

**Change log v1.2.4:**
- **v1.2.4 (2026-05-29, audit response, concurrency reality alignment):** Aligns the RAM-tier max_concurrency documentation to the Swift runtime's enforced semaphore-of-1 reality (H-003 from the 2026-05-29 independent security audit). Spec previously documented per-tier defaults >1; runtime always overrode to 1. No code change required. Future parallel generation deferred to a SPEC-001 v1.3 candidate pending runtime validation.

**Change log v1.2.3:**
- § 6.1 `/v1/models`: producers MUST emit model `id` values with unescaped forward slashes (`/`) by suppressing the legal-but-cosmetic `\/` JSON escape. Consumers MUST continue to tolerate both encodings for backward compatibility.
- § 6.6 `inference_response_end`: when sent in response to `cancel_request`, providers MUST include actual token usage so downstream gateways, accounting systems, and billing infrastructure can settle cancellation usage exactly instead of estimating.

**Change log v1.2.2:**
- § 6.5 coordinator `drain` message: post-drain reconnect is now explicitly normative. After `drain_status: complete` and WS close, the provider MUST re-enter the startup reconnect loop; first reconnect attempt MUST occur within 15 seconds; three consecutive reconnect failures MUST log WARN with attempt count and last error; the process MUST NOT exit.
- § 6.2 `/v1/chat/completions`: model identifier comparison is ASCII case-insensitive. This matches legacy `mlx_lm.server` behavior and prevents buyer-visible 404 storms from harmless casing differences.
- § 6.1 `/v1/models`: the `id` field may contain `/` or the RFC 8259 `\/` escape; consumers MUST tolerate both. Producers SHOULD prefer unescaped `/` for readability.

**Change log v1.2:**
- § 6.5 hello message: added OPTIONAL `endpoint_url` field (string or null). Absence or null means "route inference through this WebSocket" (WS-tunneled mode). Non-empty string means "I am reachable at this HTTPS URL" (HTTP-forwarding mode). Existing v1.1.x binaries do not send this field; the coordinator falls back to its static `config.providers[]` map.
- § 6.5 hello_ack message: added OPTIONAL `tier` field ("pinned" or "provisional") and OPTIONAL `recommended_binary_version` field (string). Both informational.
- Added § 6.6 "Inference message types" — four new WS message types (`inference_request`, `inference_response_chunk`, `inference_response_end`, `cancel_request`) for WS-tunneled mode. These are NORMATIVELY SCOPED to providers operating in WS-tunneled mode only.
- Added FR-21 through FR-32 covering WS-tunneled inference handling.
- Added AC-11 through AC-15 covering WS-tunneled inference acceptance.
- Added OQ-4 (WS frame size limits) and OQ-5 (per-provider WS write buffer high-water mark).

**Change log v1.2.1:**
- § 6.6: restored request_id demux error handling from SPEC-003 v0.1 FR-A4 (C3 fix): unknown request_id → warn + discard; duplicate active request_id → nak `duplicate_request_id`; completed request_id cleanup rules.
- OQ-3: closed as resolved by SPEC-003 v0.3 FR-C1/FR-C2 (M7 fix).
- OQ-4, OQ-5: restored full rationale paragraphs from SPEC-003 v0.1 (M6 fix).
- § 6.5: clarified endpoint_url absence text to reference SPEC-002 v1.1.1 § 3 for final mode resolution (m2 fix).

> **Backward compatibility.** Phase 3 binaries implementing SPEC-001
> v1.1.4 (or earlier v1.1.x patches v1.1.2, v1.1.3) remain FULLY
> COMPLIANT with the MANDATORY portion of SPEC-001 v1.2 without any
> code change, recompile, or reinstall. The new § 6.6 (Inference
> message types) is NORMATIVELY SCOPED to providers operating in
> WS-tunneled mode, signalled by the absence of `endpoint_url` in
> their `hello` message AND the absence of a corresponding
> `endpoint_url` in the coordinator's `config.providers[]` entry for
> their `provider_id`. Operator-configured pinned providers (e.g.,
> M4 and M1 as of 2026-05-28, both running v1.1.x binaries with
> coordinator-side static endpoint_url entries) operate in HTTP-
> forwarding mode and MUST NEVER receive § 6.6 messages from the
> coordinator. Coordinators (SPEC-002 v1.1) MUST verify routing mode
> via § 3 mode resolution before dispatching any § 6.6 message.
> v1.1.x binaries that receive an unexpected § 6.6 message SHOULD
> respond with `nak code=unknown_message_type` per § 6.5 nak
> semantics; coordinators that observe such a nak MUST mark the
> routing-mode resolution buggy and not retry, treating the provider
> as HTTP-forwarding-only for that session.

**Change log since v1.1.3:**
- § 6.5 coordinator `drain` message: after `drain_status: complete` and WS close, the provider's internal state machine MUST reset to `ready` (assuming the local HTTP server is healthy, which is the only path that reaches `drainFromCoordinator`). The coordinator has no implicit `draining → ready` transition; if the provider's status field carries over from the previous session into the first heartbeat of the next session, the provider stays excluded from routing indefinitely.
- Implementation fix in phase3-binary v1.1.4: `drainFromCoordinator()` calls `providerStatus.setState(.ready)` after the WS close. Bug surfaced same day as v1.1.3 ship when the first FORCE_RESTART of the coordinator left M4 stuck at `state=draining` post-reconnect.

**Change log v1.1.3:**
- § 6.5 coordinator `drain` message: now explicitly normative — drain stops coordinator registration only and MUST NOT terminate the provider's local buyer HTTP server. The provider continues serving direct-to-tunnel buyer traffic across coordinator restarts.
- Implementation fix in phase3-binary v1.1.3: `drainAndExit()` (full process shutdown, used by local SIGTERM) is split from `drainFromCoordinator()` (drop WS, keep HTTP server, reconnect after grace).

**Change log v1.1.2:**
- § 6.5 hello message: `provider_id` field now explicitly normative — it is the operator-issued stable identifier from SPEC-002's static `config.providers[]` map. Example value updated; misleading "uuid-of-this-instance" placeholder removed.
- § 6.5 added normative paragraph immediately after the hello example explaining the relationship to SPEC-002 Finding F-2 and what happens on mismatch (WS close 4002 `unknown_provider_id`).

---

## 0. Operator-paste invocation block

```
Implement SPEC-001. As you work, maintain a running
phase3-binary/implementation-notes.html that captures anything I should
know about how the implementation diverges from or interprets the spec:

- Design decisions: choices made where the spec was ambiguous
- Deviations: places where you intentionally departed from the spec, and why
- Tradeoffs: alternatives considered and why you picked what you did
- Open questions: anything you'd want me to confirm or revise
```

---

## 1. Mission

The Phase 3 binary (`macprovider-cli`) is a Swift command-line tool that
runs on Apple Silicon Macs and replaces `mlx_lm.server` as the inference
layer for Mac Provider contributors. It wraps `mlx-swift-lm` to serve
OpenAI-compatible HTTP inference, strips the SSE quirks and stop-token
leakage observed in Phase 1 and Phase 2, enforces per-hardware context
limits to prevent Metal OOM crashes, and speaks a coordinator WebSocket
protocol so a future Phase 4 VPS coordinator can route buyer requests to
a pool of contributor Macs. The binary ships as a signed macOS CLI that
a contributor runs in a single terminal alongside a Cloudflare tunnel or
behind the Phase 4 coordinator.

---

## 2. Scope

### In Tier 1 launch scope (build now)

- Swift CLI binary targeting macOS 14+ on Apple Silicon (M1 through M4)
- Config loader: YAML config file, CLI flag overrides, env var fallbacks
- Model loading via `mlx-swift-lm`: one primary model, plus further warm models in one memory budget (v1.9.57, §6.16)
- HTTP server on configurable local port (default 8080)
- `/v1/models` endpoint (OpenAI-compatible)
- `/v1/chat/completions` endpoint (streaming and non-streaming, OpenAI-compatible)
- `/v1/health` local diagnostics endpoint
- SSE streaming with clean OpenAI format (no keepalive comments)
- Stop-token defensive stripping derived from model's `tokenizer_config.json`
- Streaming usage chunk synthesis (mlx_lm.server omits this)
- Two-stage context length pre-flight (envelope size + token count)
- Per-RAM-tier capacity computation at startup (8 GB, 16 GB, 32 GB+ tiers)
- Concurrent-request serialization via a blocking semaphore with configurable max concurrency (FR-11; the ≤ v1.6 "bounded reject-queue + 429" was never shipped)
- Mid-stream client disconnect detection and slot release within 5 seconds (FR-10 — aspirational; not fully wired in the shipped binary, see FR-10)
- Graceful SIGTERM handling: drain in-flight requests before exit
- Outbound coordinator WebSocket client (connects to configurable URL)
- Coordinator handshake with tier, model, capacity, and throughput metadata
- Capacity heartbeat at configurable interval
- Health state reporting over WebSocket (ready, busy, degraded, draining, unavailable)
- Idle-triggered prewarm inference to mitigate the post-idle throughput dip (FR-16; the ≤ v1.6 "post-wake warm-up" / wake detection was never shipped — `warm_up` is a no-op)
- Startup self-test: load model, run one inference, verify output
- Structured logging to stdout (JSON lines format)
- macOS code signing (Developer ID, not notarized for v1)
- `THIRD_PARTY_NOTICES.md` shipping with the binary
- Operator-opt-in capability advertisement per SPEC-010 v1.5 §3.6
  (`--supported-models`, `--publish-supported-models`). Default
  OFF; when on, the v2 `auth_request` initial-stage frame carries
  `supported_models[]` and `publishes_supported_models: true`.
- Operator-opt-in warm model swap per SPEC-011 v0.5 §3.1-§3.9
  (`--enable-warm-swap`). Default OFF; when on, enables the
  `models switch <id>` operator workflow, the in-process runtime
  state machine, the control socket, and the extended heartbeat
  fields. Closes arm64golf canary operator pains #1 (multi-minute
  restart loop to change served model) and #2 (red-dashboard / WS
  reconnect on swap).

### In Tier 2 roadmap scope (original Phase-3 design intent)

- `TrustGate` middleware: request-level trust evaluation (attestation-based auth)
- `InputDecryptor` middleware: buyer-side encrypted prompt decryption
- `ResponseSeal` middleware: output signing or encryption for buyer verification
- `AttestationProvider` coordinator component: attestation token on handshake
- Coordinator tier capability upgrade (`tier: 1` to `tier: 2`)

Each of these was originally a named Swift protocol with a Tier 1 no-op
(passthrough) implementation and explicit insertion points in the request handler
chain (see Section 3 for the hook-point diagram).

> **Reconciled v1.7 — no longer "not implemented".** The shipped binary
> (`binary_version` 1.8.31) has since implemented substantial Tier-2 machinery
> owned by **SPEC-008**: the fresh-connect `auth_request` advertises
> `tier2_capabilities` (encrypted-leg / attestation / AEAD suites), the
> proof-stage handshake generates an **attestation token**, and the binary
> answers `se_liveness_challenge` (§6.15). This is **not** hardware-identity
> proof — SPEC-008's default `self_signed` tier does **not** prove
> Secure-Enclave residence or hardware identity; the earlier "hardware
> attestation proof" wording overstated it. Legacy `hello.tier = 1` remains
> accurate for the v1 path; the modern v2 trust pipeline is SPEC-008's and is
> live, not roadmap. SPEC-001 carries only the transport (§6.15); SPEC-008 owns
> the trust semantics.

### Out of scope

- Batching rows of different models in one forward pass (v1.9.57: several models may be warm in one process, §6.16, but each forward runs one model)
- Billing, payment, or reward distribution logic
- Coordinator implementation (Phase 4 separate SPEC)
- Smart router logic (Phase 4/5)
- Buyer authentication or authorization (Tier 2)
- Web UI, dashboard, or contributor portal
- Contributor onboarding flow beyond "run this binary"
- Third-party marketplace seller plugin integration (coordinator's responsibility)
- Automatic model downloading (contributor pre-downloads via `huggingface-cli`)
- **Coordinator-side** validation/policy of provider authentication and
  attestation (owned by SPEC-002 / SPEC-008 / SPEC-026). **Reconciled v1.7:** the
  binary-side of these — bearer-token transport, the v2 challenge/proof
  handshake (in WS-tunneled / credential-bootstrap mode; R-6.7.8), and SE/MDA
  **attestation-token generation** — *is* in scope and
  shipped (`CoordinatorClient.swift`, FR-13/FR-14/§6.7/§6.15); only the
  coordinator's acceptance decision is out of scope here.

---

## 3. Architecture overview

```
┌─────────────────────────────────────────────────────────────────────┐
│                          macprovider-cli                            │
│                                                                     │
│  ┌───────────┐    ┌───────────┐    ┌──────────────────────────┐    │
│  │ CLI Entry  │──→│ Config    │──→│ Model Loader              │    │
│  │ (ArgumentP │    │ Loader    │    │ (mlx-swift-lm wrapper)    │    │
│  │  arser)    │    │ (YAML +   │    │                          │    │
│  │            │    │  CLI +env)│    │ Reads tokenizer_config   │    │
│  └───────────┘    └───────────┘    │ for stop-token list      │    │
│                                     └────────────┬─────────────┘    │
│                                                   │                  │
│  ┌────────────────────────────────────────────────┼────────────┐    │
│  │                 HTTP Server (Swift NIO)         │            │    │
│  │                 Bound to 127.0.0.1:{port}       │            │    │
│  │                                                 │            │    │
│  │  Incoming request                               │            │    │
│  │       │                                         │            │    │
│  │       ▼                                         │            │    │
│  │  ┌─────────────────┐                            │            │    │
│  │  │ Request Router   │   /v1/models → static JSON│            │    │
│  │  │                  │   /v1/health → health JSON │            │    │
│  │  │   404 for unknown paths                      │            │    │
│  │  │   405 for wrong methods                      │            │    │
│  │  └────────┬────────┘                            │            │    │
│  │           │ /v1/chat/completions                  │            │    │
│  │           ▼                                      │            │    │
│  │  ┌─────────────────┐                            │            │    │
│  │  │ Request          │  JSON parse, schema check,  │            │    │
│  │  │ Validator        │  tool validation, model     │            │    │
│  │  │                  │  match. Reject → 400/404    │            │    │
│  │  └────────┬────────┘                            │            │    │
│  │           ▼                                      │            │    │
│  │  ┌─────────────────┐                            │            │    │
│  │  │ Pre-flight       │  Stage 1: envelope size     │            │    │
│  │  │ Stage 1          │  check (raw bytes).         │            │    │
│  │  │                  │  Reject → HTTP 413          │            │    │
│  │  └────────┬────────┘                            │            │    │
│  │           ▼                                      │            │    │
│  │  ┌─────────────────┐  ← TIER 2 HOOK POINT      │            │    │
│  │  │ [TrustGate]      │  Tier 1: passthrough       │            │    │
│  │  │                  │  Tier 2: attestation check  │            │    │
│  │  └────────┬────────┘                            │            │    │
│  │           ▼                                      │            │    │
│  │  ┌─────────────────┐  ← TIER 2 HOOK POINT      │            │    │
│  │  │ [InputDecryptor] │  Tier 1: SKIP (no-op)      │            │    │
│  │  │                  │  Tier 2: decrypt prompt     │            │    │
│  │  └────────┬────────┘                            │            │    │
│  │           ▼                                      │            │    │
│  │  ┌─────────────────┐                            │            │    │
│  │  │ Pre-flight       │  Stage 2: tokenize prompt,  │            │    │
│  │  │ Stage 2          │  check token count against  │            │    │
│  │  │                  │  RAM cap. Reject → 413     │            │    │
│  │  └────────┬────────┘                            │            │    │
│  │           ▼                                      │            │    │
│  │  ┌─────────────────┐                            │            │    │
│  │  │ Semaphore Gate   │  Blocking semaphore, no    │            │    │
│  │  │                  │  queue; beyond limit → wait │            │    │
│  │  └────────┬────────┘                            │            │    │
│  │           ▼                                      ▼            │    │
│  │  ┌────────────────────────────────────────────────┐          │    │
│  │  │ Inference Engine                                │          │    │
│  │  │ (mlx-swift-lm generate / stream)               │          │    │
│  │  │ Tracks prompt_tokens + completion_tokens        │          │    │
│  │  └────────────────────────────┬───────────────────┘          │    │
│  │                                │                              │    │
│  │                                ▼                              │    │
│  │  ┌─────────────────┐  ← TIER 2 HOOK POINT                   │    │
│  │  │ [ResponseSeal]   │  Tier 1: passthrough                    │    │
│  │  │                  │  Tier 2: sign/encrypt output            │    │
│  │  └────────┬────────┘                                         │    │
│  │           ▼                                                   │    │
│  │  ┌──────────────────────────────────────────────────┐        │    │
│  │  │ Response Formatter                                │        │    │
│  │  │  Stop-token stripping, SSE framing,               │        │    │
│  │  │  usage chunk synthesis, JSON envelope              │        │    │
│  │  └──────────────────────────────────────────────────┘        │    │
│  └──────────────────────────────────────────────────────────────┘    │
│                                                                     │
│  ┌──────────────────────────────────────────────────────────────┐    │
│  │ Coordinator Client (outbound WebSocket)                      │    │
│  │                                                              │    │
│  │  ┌───────────────┐  ┌──────────────┐  ┌─────────────────┐  │    │
│  │  │ Handshake +    │  │ Capacity     │  │ Health State    │  │    │
│  │  │ Tier Announce  │  │ Heartbeat    │  │ Reporter        │  │    │
│  │  └───────────────┘  └──────────────┘  └─────────────────┘  │    │
│  │                                                              │    │
│  │  ┌─────────────────────────┐  ← TIER 2 HOOK POINT          │    │
│  │  │ [AttestationProvider]    │  Tier 1: omitted from handshake│    │
│  │  │                         │  Tier 2: sends attestation blob │    │
│  │  └─────────────────────────┘                                │    │
│  │                                                              │    │
│  │  ┌──────────────────────────────────────────────────┐       │    │
│  │  │ Inbound: preflight, drain, warm_up               │       │    │
│  │  │ Outbound: hello, heartbeat, state_update,         │       │    │
│  │  │           drain_status, preflight_ack, nak        │       │    │
│  │  └──────────────────────────────────────────────────┘       │    │
│  └──────────────────────────────────────────────────────────────┘    │
│                                                                     │
│  ┌──────────────┐    ┌──────────────────┐                          │
│  │ Logger        │    │ Metrics Counters  │                          │
│  │ (SwiftLog,    │    │ (in-process,      │                          │
│  │  JSON lines)  │    │  exposed on       │                          │
│  │               │    │  /v1/health)      │                          │
│  └──────────────┘    └──────────────────┘                          │
└─────────────────────────────────────────────────────────────────────┘
```

### Tier 2 request chain ordering (hard architecture constraint)

The request chain is Tier-aware. The critical ordering difference:

**Tier 1 path:** Validate → Stage 1 pre-flight → [TrustGate: pass] →
Stage 2 pre-flight (tokenize) → Semaphore gate (FR-11, blocking; no queue) →
Inference → [ResponseSeal: pass] → Format

**Tier 2 path:** Validate → Stage 1 pre-flight (envelope bytes) →
[TrustGate: attest] → [InputDecryptor: decrypt] →
Stage 2 pre-flight (tokenize plaintext) → Semaphore gate (FR-11, blocking) →
Inference → [ResponseSeal: sign/encrypt] → Format

(The "Queue" stage of the ≤ v1.6 chain is the FR-11 blocking semaphore, not a
depth-bounded reject-queue; reconciled v1.7. The `[TrustGate]` /
`[InputDecryptor]` / `[ResponseSeal]` middleware brackets are the *original
Phase-3 Tier-2 design* — Tier-1 passthrough no-ops that never shipped as the
tier-2 mechanism; see the Tier-2 reconciliation note in the scope section.)

`InputDecryptor` MUST run before Stage 2 pre-flight in Tier 2, because
encrypted prompts cannot be tokenized. Stage 1 (envelope byte-size
check) runs before decryption in both tiers as a fast-reject for
obviously oversized payloads.

### Tier 2 hook points summary

> **Reconciled v1.7 — original design, not the shipped Tier-2 mechanism.** This
> hook-point table describes the *original Phase-3 design* for how Tier-2 would
> be added: request-chain middleware protocols with Tier-1 passthrough no-ops.
> That middleware design **never shipped** — none of these four Swift protocols
> exist in the binary. The Tier-2 that actually shipped (`binary_version`
> 1.8.31) is a **coordinator-wire pipeline owned by SPEC-008** (v2 `auth_request`
> `tier2_capabilities`, proof-stage `attestation_token`, `se_liveness`, encrypted
> leg; §6.15), which is orthogonal to the request-chain middleware below. The
> "hardware attestation blob" phrasing also overstates assurance: SPEC-008's
> default `self_signed` tier proves key custody and session binding, **not**
> hardware provenance. The table is retained as design context only.

| Hook point (original design) | Location | Tier 1 behavior | Envisioned Tier 2 behavior |
|---|---|---|---|
| `TrustGate` | After Stage 1 pre-flight | Passthrough (all requests accepted) | Validate buyer attestation token |
| `InputDecryptor` | Before Stage 2 pre-flight | Skip entirely | Decrypt buyer-encrypted prompt |
| `ResponseSeal` | After inference, before formatter | Passthrough (plaintext output) | Sign or encrypt output |
| `AttestationProvider` | Coordinator handshake | Omitted from handshake payload | (envisioned) attestation token on handshake |

Each hook point *was* to be a Swift protocol with a Tier-1 passthrough conformance
(e.g. `PassthroughTrustGate`). In the shipped binary these protocols were never
created; SPEC-008's wire pipeline supersedes them.

---

## 4. Functional requirements

### Core HTTP endpoints

**FR-1. Model listing endpoint.**
`GET /v1/models` returns a JSON response containing the currently-loaded
model identifier. Response shape matches the OpenAI models endpoint
(see Section 6). The model list always contains exactly one entry — the
model loaded at startup. If no model is loaded (startup failure), the
endpoint returns HTTP 503.

**FR-2. Chat completions — non-streaming.**
`POST /v1/chat/completions` with `stream: false` (or `stream` omitted)
accepts an OpenAI-format chat completion request and returns a single
JSON response with the full completion. The response includes
`usage.prompt_tokens` and `usage.completion_tokens` with accurate counts.
Full request schema and validation rules are in Section 6.2.

**FR-3. Chat completions — streaming.**
`POST /v1/chat/completions` with `stream: true` returns an SSE stream
of chat completion chunks. Each chunk is a valid OpenAI-format delta.
The stream terminates with `data: [DONE]`.

**FR-4. SSE stream format compliance.**
Every SSE line in a streaming response uses the `data: ` prefix (with
exactly one space). No blank `data:` lines between chunks. Each
`data: {...}` payload is valid JSON. The final line is `data: [DONE]`.
Content-Type header is `text/event-stream; charset=utf-8`. The response
uses HTTP/1.1 chunked transfer encoding (which is the normal transport
for SSE when Content-Length is unknown). The binary produces valid SSE
event framing; transport encoding is handled by Swift NIO.

**FR-5. No SSE keepalive comments.**
The binary never emits SSE comment lines (lines starting with `:`).
Phase 1 found `mlx_lm.server` emits `: keepalive N/M` lines that break
strict SSE parsers. The binary controls SSE output directly and does
not proxy `mlx_lm.server` — it generates SSE from its own inference.

### Response quality

**FR-6. Stop-token defensive stripping.**
At model load time, the binary reads the model's `tokenizer_config.json`
and extracts all special tokens (`eos_token`, `bos_token`, entries in
`added_tokens_decoder` where `special: true`). These tokens are compiled
into a stripping filter applied to every generated token before it is
sent to the client. Phase 1 observed `<|eot_id|>` leaking on Llama and
`<|end|>` on Phi. Phase 2 day-0 data showed 0% leakage — likely
upstream `mlx-lm` fixed it — but the binary implements defensive
stripping regardless because:
- Upstream fixes can regress.
- The binary may run older `mlx-lm` model checkpoints.
- The cost of stripping is negligible; the cost of leaking is visible to buyers.

**FR-7. Streaming usage chunk synthesis.**
When streaming, the binary emits a final chunk before `[DONE]` that
contains a `usage` field with `prompt_tokens` and `completion_tokens`.
The binary counts tokens during generation — it does not rely on the
upstream model server to report usage. Phase 2 confirmed that
`mlx_lm.server` omits usage from SSE streams entirely; the Phase 3
binary fixes this.

Format of the usage chunk:
```json
{"id":"chatcmpl-...","object":"chat.completion.chunk","created":1234567890,
 "model":"...","choices":[],"usage":{"prompt_tokens":150,"completion_tokens":42,"total_tokens":192}}
```
Note: `choices` is an empty array in the usage-only chunk. This matches
the OpenAI convention adopted by most proxy-compatible clients.

### Safety and capacity

**FR-8. Two-stage context length pre-flight.**
Pre-flight is split into two stages to support Tier 2 encrypted prompts
without rewriting the chain:

**Stage 1 — Envelope size check (both Tier 1 and Tier 2).**
Before any decryption, check the raw HTTP request body size in bytes.
If the body exceeds a configurable maximum (default: 10 MB), reject
with HTTP 413 immediately. This is a fast-reject for obviously oversized
payloads and does not require tokenization.

**Stage 2 — Token-count pre-flight (after decrypt in Tier 2; immediately in Tier 1).**
Tokenize the full plaintext prompt (system + messages) using the loaded
model's tokenizer and compute the expected token count. If the count
exceeds the safe context capacity for the current hardware tier (FR-9),
reject with HTTP 413 and a JSON error body:
```json
{"error":{"message":"Prompt length (28400 tokens) exceeds this provider's safe capacity (20000 tokens).","type":"context_length_exceeded","param":"messages","code":"context_length_exceeded"}}
```

This prevents the Metal GPU OOM crash observed in Phase 1 at ~26K tokens
on M1 8GB. The binary never forwards a prompt to the inference engine
if it might exceed capacity.

**FR-9. Per-RAM-tier capacity advertisement.**
At startup, the binary reads `hw.memsize` (via `sysctl`), determines the
hardware tier, and computes a safe maximum context length and advertised
concurrency limit. Starting context estimates are refined by runtime
measurement; default concurrency is locked to the runtime-safe value:

| RAM tier | Max context (tokens) | Max concurrency | Rationale |
|---|---|---|---|
| 8 GB | 20,000 | 1 | Phase 1: OOM at ~26K on M1 8GB; 20K with headroom |
| 16 GB | 50,000 | 1 | Context capacity scales with RAM; generation remains serialized |
| 32 GB | 120,000 | 1 | Conservative context capacity for large models; generation remains serialized |
| 64 GB+ | 200,000 | 1 | Upper context bound; generation remains serialized |

Until provider runtime parallel generation is proven safe under MLX
(catalog reasoning, memory pressure analysis, stability validation),
advertised `max_concurrency` MUST be 1 for all RAM tiers. The provider
runtime enforces the advertised concurrency via a process-local semaphore
sized to `max(1, max_concurrency)` around MLX generation calls (FR-11) — 1 at
the normative default; an operator override sizes it higher. Operators MAY set `max_concurrency_override` in
`~/.config/macprovider/config.yaml` (or via
`MACPROVIDER_MAX_CONCURRENCY_OVERRIDE` env) for experimental use, but
the default and recommended value is 1.

This is a deliberate safety floor, not an architectural ceiling. A
future SPEC-001 revision MAY raise the default when parallel generation
has been validated under concurrent buyer load without quality, latency,
or memory regressions. Until then, consumers (coordinator routing,
buyer-API gateways, capacity reporting) MUST treat advertised values >1
as opt-in operator overrides, not normative defaults.

The context values are defaults. `max_context_override` can override the
context limit. If the binary detects available memory at startup is
significantly less than expected for the tier (e.g., heavy background
apps), it logs a warning and reduces the advertised context capacity
proportionally.

**FR-10. Mid-stream disconnect cleanup (reconciled v1.7 — aspirational, not
shipped).** The intended behavior is: when a client disconnects during a
streaming response, the binary detects the broken connection (via NIO channel
close event), cancels the in-flight inference task, and releases the request
slot within 5 seconds. **Shipped reality diverges:** streaming inference runs in
a **detached** task (`HTTPServer.swift`) and calls the runtime `stream` with no
channel-derived cancellation predicate (`ModelRuntime` `shouldCancel` defaults to
`false`); a failed response write is not propagated back into generation. So a
mid-stream client disconnect does **not** cancel the in-flight generation or
guarantee the 5-second slot release. Phase 2 testing found `mlx_lm.server`
handles this via `BrokenPipeError`; the binary does **not** yet match that.
Wiring channel-close → `Task.cancel` (shared with the FR-11 waiter-cancellation
gap) is a carried follow-up, not a shipped v1.7 guarantee.

**FR-11. Concurrent request handling — semaphore serialization (reconciled v1.7).**
The binary bounds concurrent inference to advertised `max_concurrency`
(FR-9). The normative default is 1; values >1 are operator overrides for
experimental use.

**Shipped behavior (v1.7 reconciliation — code is source of truth).** The
mechanism is a **blocking semaphore**, not a bounded reject-queue. The HTTP
inference path serializes through `inferenceGate = AsyncSemaphore(value:
max(1, max_concurrency))` (`ModelRuntime.swift`), acquired via
`inferenceGate.withPermit { … }` around the generation call. A request that
arrives while all permits are held **awaits** a free permit (it blocks in the
async runtime); it is **not** placed in a depth-bounded FIFO and is **not**
rejected. There is therefore **no HTTP `429`, no `Retry-After` header, and no
`rate_limit_exceeded` response on the HTTP inference path** — the earlier
"bounded FIFO queue, depth = 2× concurrency, 429 + Retry-After, silent removal
of pre-engine-cancelled queued requests" contract (SPEC-001 ≤ v1.6) was **never
implemented** and is retired.

The semaphore's waiter list is **unbounded** (`AsyncSemaphore.swift` appends
every excess acquirer); admission is not depth-capped. Waiters are drained
**FIFO** — a normal permit release resumes the first waiter (`removeFirst()`) —
and a waiter is *also* removed if its own Swift task is cancelled. On the HTTP
inference path this cancellation is **not** wired to client disconnect: requests
run in detached tasks (`HTTPServer.swift`) and the non-streaming path passes
`shouldCancel: { false }`, so a client that disconnects while awaiting a permit
does **not** release its waiter or its later compute. FR-11's earlier assurance
that awaiting clients are freed by structured-concurrency cancellation on
disconnect is therefore **not** shipped; a flood of (including disconnected)
requests can retain parsed request state and later consume compute. Hardening
this (channel-close → `Task.cancel`, waiter cap) is a carried follow-up, not a
v1.7 spec claim.

**WS-tunneled path (FR-21–FR-32) capacity handling.** The coordinator-tunneled
relay bounds in-flight requests differently: `InferenceRelay` hard-**rejects**
at capacity — `guard active.count < maxActiveRequests` else it emits
`status: "error_queue_full"` (FR-27), with **no** queue and **no** `Retry-After`.
Admission is derived from the provider's live status snapshot:
`InferenceRelay.currentAdmissionLimit()` reads
`ProviderStatus.snapshot().capacity.maxConcurrency` and falls back to the startup
limit only if the snapshot is non-positive. So the tunneled path admits up to the
currently advertised seat count, including capacity changes applied by
warm-swap, and immediately rejects the next concurrent request with
`error_queue_full`, whereas the local HTTP path blocks on the semaphore.

**FR-12. Graceful SIGTERM drain.**
On receiving SIGTERM, the binary:
1. Stops accepting new HTTP connections.
2. Sends a `drain_status` message to the coordinator (if connected).
3. Waits for all in-flight requests to complete, up to a configurable
   timeout (default: 30 seconds).
4. Force-cancels any remaining requests after the timeout.
5. Closes the coordinator WebSocket.
6. Exits with code 0 **only when the SIGTERM/SIGINT accompanies a validated
   local stop intent** — an uninstall, a launchd/operator-disable, or a local
   `stop`/maintenance stop transaction. An unsolicited SIGTERM/SIGINT carrying no
   such stop intent (e.g. a stray `kill -TERM` or a macOS memory-pressure/jetsam
   SIGTERM) MUST perform the same drain (steps 1–5) and then exit **nonzero**, so a
   launchd `KeepAlive{SuccessfulExit:false}` provider service restarts it rather
   than leaving the node down. This is the property that lets the companion
   watchdog's exit-restart be removed with no clean-exit gap (SPEC-020 R-4.14).

**A coordinator `drain` message is NOT a stop intent and MUST NOT cause process
exit.** Per FR-13/§6.5, a coordinator→provider `drain` drops coordinator
registration only and keeps the local buyer HTTP server serving; it never
reaches step 6. Only a local termination signal enters this SIGTERM path.

**Validated stop intent.** The stop intent MUST be recorded by a bounded on-disk
marker (or equivalent in-process control state) that only an authorized local
stop transaction — uninstall, operator-disable, or local `stop`/maintenance —
may write. It MUST be bound to the current PID and boot session and be
short-lived (cleared on consumption / expiry). Evaluation is **fail-closed**: if
no marker is present, or it is expired, or its PID/boot binding does not match,
the signal is treated as unsolicited and the process exits nonzero. This
prevents any SIGTERM from being silently reclassified as an intentional stop,
which would defeat the `SuccessfulExit:false` restart property.

On SIGINT (Ctrl-C), same behavior with a shorter default timeout
(5 seconds), including the same validated-stop-intent gating on the exit code.
Double SIGINT forces immediate exit.

### Coordinator protocol

**FR-13. Outbound coordinator WebSocket.**
The binary maintains a persistent outbound WebSocket connection to a
coordinator URL. The URL is configurable via CLI flag (`--coordinator`),
env var (`MACPROVIDER_COORDINATOR_URL`), or config file. If no
coordinator URL is configured, the binary runs in standalone mode
(local HTTP server only, no WebSocket). If the WebSocket connection
drops, the binary reconnects with exponential backoff (1s, 2s, 4s, ...
capped at 60s). The coordinator is a Phase 4 dependency; the binary
ships with the client protocol fully implemented, tested against a mock.

**SPEC-001-R001 — Preserve serving intent and the loaded runtime during
coordinator recovery.** A coordinator restart, transport failure or heartbeat
timeout MUST NOT by itself terminate the provider or unload its model. The
local HTTP server and loaded runtime remain alive while the coordinator
session is replaced using the existing authenticated handshake and capped
exponential backoff. Failed coordinator connection attempts and backoff are
remote unavailability, not evidence of a locally wedged provider.

The heartbeat send remains bounded at five seconds. The bound covers the
WebSocket send only; building the heartbeat payload MUST NOT count against it,
because a busy runtime is not a failed transport. At 15 seconds without
heartbeat activity, or on a heartbeat send failure, the provider MUST request
reconnect by cancelling that session's WebSocket. A separate local recovery
deadline of 60 seconds starts when reconnect is requested. The hard-fail
watchdog MAY terminate the process nonzero only if that session's receive and
cleanup work still cannot complete within that deadline. Merely entering
cleanup MUST NOT disarm this deadline before local teardown completes. A
completed teardown disarms it before coordinator reconnect/backoff, even if
the coordinator remains offline indefinitely. Stale heartbeat or recovery
tasks from a prior session MUST NOT cancel a newer socket or reset its watchdog state. Local
termination signals retain exclusive ownership of process exit once shutdown
starts; recovery MUST NOT override or re-arm across that shutdown. The
existing fatal safeguard for three consecutive malformed authentication
protocol failures remains distinct from transient transport errors.

**Reconciled v1.7:** provider authentication is **not** wholly out of scope. The
binary-side credential transport and proof generation are shipped and in scope —
it attaches `Authorization: Bearer <provider_token>` on the coordinator WS
connect (when the token is non-empty; see the header §, and
`CoordinatorClient.swift`). The handshake it then runs is **mode-selected**
(R-6.7.8): a **WS-tunneled or credential-bootstrap** connection runs the v2
`auth_request` challenge/proof with attestation/identity proof (§6.7, §6.15),
while a **legacy HTTP-forwarding** connection uses the §6.5 `hello`. Only the
**coordinator-side** validation and issuance *policy* is deferred to SPEC-002
(and SPEC-008 / SPEC-026 for attestation/identity).

**FR-14. Tier capability announcement (reconciled v1.7).**
On the legacy `hello` message the shipped binary sends `tier: 1` with
`attestation: null` (`CoordinatorClient.swift`) — that frame never advanced to
`tier: 2`. The Tier-2 upgrade did **not** happen via the originally-envisioned
`AttestationProvider` hook / `hello.tier = 2` "attestation blob" path (that
middleware design never shipped). Instead, the shipped Tier-2 rides the **v2
`auth_request` handshake** owned by **SPEC-008**: `tier2_capabilities`
advertisement in the initial stage, a proof-stage `attestation_token`, and
`se_liveness` challenge/response (§6.15). The legacy `hello.tier`/`attestation`
fields are inert with respect to that pipeline.

**FR-15. Health state reporting.**
The binary reports its health state to the coordinator via the WebSocket.
States, informed by Phase 2 decision log entry D1 (502 vs 530 routing):

| State | Meaning |
|---|---|
| `ready` | Accepting requests, model loaded |
| `busy` | All request slots occupied |
| `degraded` | Transient `warm_up`-command acknowledgement only — emitted immediately before `ready` (see FR-16); **not** a post-wake warm-up state (no wake detection ships) and **not** entered by the idle prewarmer |
| `draining` | SIGTERM received, finishing in-flight |
| `unavailable` | Model load failed or fatal error |

State transitions are sent as `state_update` WebSocket messages
whenever the state changes (see Section 6.5). A WebSocket close
without a prior `draining` message indicates an unclean disconnect
(the 530-equivalent from D1).

**FR-16. Warm-up — idle prewarmer (reconciled v1.7).**
Phase 2 decision log entry D2 found a -12% throughput dip on the first
request after a period of inactivity. The **shipped** mitigation differs
from the ≤ v1.6 spec text in two ways; code is source of truth.

**No wake-event detection (v1.7).** The binary does **not** detect wake
events. There is no IOKit power-notification / `didWake` handler and no
wall-clock-jump detector anywhere in the CLI; the earlier "detects wake
events … before transitioning from `degraded` to `ready`" contract was
never implemented and is retired.

**The `warm_up` coordinator command is a no-op (v1.7).** On receiving a
`warm_up` WebSocket command the binary emits `state_update: degraded`
("coordinator warm_up requested") immediately followed by
`state_update: ready` ("warm_up complete") and runs **no** synthetic
inference between them (`CoordinatorClient.swift`). It is a stateless
two-message acknowledgement, not a warm-up trigger.

**Shipped warm-up is idle-triggered (`IdlePrewarmer`).** The real warm-up
is an idle prewarmer (`IdlePrewarmer.swift`), enabled by default. On a tick
loop (`idle_prewarm.tick_seconds`, default 5s, range 1…60) it measures elapsed
time since the last inference. The idle threshold
(`idle_prewarm.idle_threshold_seconds`, default 30s, range 5…3600) is a
**necessary but not sufficient** trigger: a run fires only when *all* of the
following also hold (`IdlePrewarmer.swift`) — prewarm is enabled, there are
zero in-flight requests, the operator pause fence is not set, host memory
pressure is `normal` (not `warning` or `critical`), thermal state is acceptable
(thermal-gated), the power source is permitted, and a model with a known hash
is loaded (#2772: the pause and memory-pressure checks repeat immediately
before the run; their skip reasons `operator_paused` and `memory_pressure`, and
`idle_prewarm_cancelled_by_operator_pause` when a pause cancels a run, are
logged locally only and never forwarded to the coordinator); a second
busy/idle re-check immediately before the run guards against a request arriving
during setup. When they hold it runs a synthetic `ModelRuntime`
`runInternalWarmup` — a short fixed prompt (`idle_prewarm.prompt`, default
`"warm"`, 1…64 bytes) generating up to `idle_prewarm.max_tokens` tokens
(default 1, range 1…8), result discarded. It is **battery-gated off by
default** (`idle_prewarm.run_on_battery`, default false; power source read via
`IOKit.ps`) — on explicit `.battery` it skips unless enabled. Note the gate
**fails open** when IOKit cannot classify the source: an `.unknown` reading is
*not* `.battery`, so a synthetic run can proceed under power-detection failure
(carried LOW residual).

Lifecycle is reported on the coordinator wire as a **single frame type**,
`type: "idle_prewarm_event"`, whose `event` field carries the transition —
`idle_prewarm_fired`, `idle_prewarm_completed`, `idle_prewarm_failed`,
`idle_prewarm_cancelled_by_real_request` (pre-empted by a real request), or
`idle_prewarm_skipped` (the raw `IdlePrewarmer` strings, forwarded unchanged); a
`reason` is attached only on the skipped event. There
is **no** distinct `idle_prewarm_skipped` frame type, and a single run emits
*multiple* lifecycle events (e.g. `idle_prewarm_fired` then
`idle_prewarm_completed`), not one frame per run (§6.15.4). The prewarmer does **not** change the provider health state
(`ready`/`degraded`); it warms the model cache in place. See FR-19 for the six
`idle_prewarm.*` config keys / `--idle-prewarm*` flags.

**FR-17. Capacity advertisement includes model and throughput.**
Phase 2 decision log entry D4 found that smaller-model-on-slower-hardware
(Llama 3B on M1 8GB: 22-25 tok/s) outperformed bigger-model-on-faster-hardware
(Qwen 7B on M4 16GB: 17-20 tok/s). The capacity heartbeat message
must include:

- `model_id`: the loaded model's HuggingFace identifier
- `model_params_b`: approximate parameter count in billions
- `max_context_tokens`: computed from FR-9
- `max_concurrency`: computed from FR-9 (1 by default; higher only by operator override)
- `slots_free`: real-time availability (matches heartbeat schema in § 6.5)
- `slots_total`: total inference slots configured for this provider
- `throughput_tps_estimate`: measured tok/s from the startup self-test
- `ram_gb`: total system RAM

The coordinator MAY use these fields to route by actual measured
performance rather than assumed hardware capability. The binary's
responsibility ends at sending accurate values.

`throughput_tps_estimate` is a startup-probe value, not a sustained benchmark:
`serve` generates at most 8 tokens once after model load and divides the tokens
produced by elapsed time including prefill (0 when the probe fails or does not
run). A loopback runtime (v1.9.29) measures the same quantity through its
upstream (FR-20) with the same formula and, when a trusted tokenizer binding is
expected, a pinned recount of the assistant content. GGUF without a signed
sibling binding uses bounded upstream usage for this advisory estimate only.
SPEC-002 v1.6.10 routes on this quantity. A warm swap carries the value forward without re-probing. Its wire
semantics are unchanged by v1.9.20.

**Local capacity provenance (v1.9.20, capability `capacity_provenance_v1`).**
When the local status contract advertises `capacity_provenance_v1`, the
`GET /v1/status` `capacity` object additionally carries these local-diagnostic
fields. They are additive, are not sent to the coordinator, and carry no
routing or buyer-serving authority. A reader without the capability MUST ignore
them.

- `max_context_source`: closed enum naming where the effective
  `max_context_tokens` was resolved: `operator_config` (config
  `max_context_override`), `environment` (`MACPROVIDER_MAX_CONTEXT_OVERRIDE`),
  `cli_flag` (`--max-context`), `ram_tier_default` (FR-9 tier default, no
  override), `draft_clamp` (the draft-model preflight lowered the implicit
  default), `recommendation_adoption` (a warm swap applied an adopted
  recommendation's context, or, v1.9.23, the context a warm switch recomputed
  for its target from a generated `max_context_override`, FR-20b), or `recommendation_apply` (v1.9.23: config
  `max_context_override` that the config's own
  `max_context_override_provenance` record marks as written by a
  recommendation apply: source `recommendation_apply`, a non-empty `model`, and
  exactly this value, FR-20b). Precedence is CLI flag over environment over
  config over tier default; the draft clamp applies after that.
- `throughput_source`: `startup_probe` when the serve-time startup probe
  produced `throughput_tps_estimate`, else `none`.
- `throughput_probe_max_tokens`: the probe's token budget, or `null` with
  `none`.
- `throughput_probe_model`: the model the probe ran on, or `null` with `none`.
  After a warm swap this still names the probed model, so a mismatch with
  `model` shows the estimate describes a previous model.

### WS-tunneled inference (v1.2)

**Normative scope.** FR-21 through FR-32 apply ONLY to providers
operating in WS-tunneled mode. Providers in HTTP-forwarding mode
are not affected by these requirements.

**FR-21. Inference request handling.**
On receiving `inference_request` (§ 6.6), the provider:
1. Parses the embedded `body` field through the existing request
   validation pipeline (§ 6.2).
2. Runs inference through the existing pipeline (validation,
   pre-flight, FR-11 semaphore gate, inference engine, response formatter) but
   captures output internally instead of writing to an HTTP response.
3. For streaming requests: emits each SSE chunk as an
   `inference_response_chunk` WS message.
4. For non-streaming requests: emits the complete response as a single
   `inference_response_chunk` followed by `inference_response_end`.
5. On completion or error, sends `inference_response_end` with the
   appropriate status.

**FR-22. Streaming response emission.**
For `stream: true` inference requests, the provider emits one
`inference_response_chunk` per SSE event. Each chunk's `data` field
contains the SSE event line (including `data: ` prefix and `\n\n`
terminator). The `seq` field increments from 0. The final chunk
contains `data: [DONE]\n\n`, followed by `inference_response_end`.

**FR-23. Non-streaming response emission.**
For `stream: false` inference requests, the provider emits a single
`inference_response_chunk` with `seq: 0` containing the complete JSON
response body, followed by `inference_response_end`.

**FR-24. Request ID correlation.**
Every `inference_response_chunk` and `inference_response_end` MUST
carry the `request_id` from the originating `inference_request`. The
provider MUST NOT reuse or reassign `request_id` values.

**FR-25. Multiplexing — advertised relay capacity (reconciled v1.9.19).**
On the WS-tunneled path the relay capacity MUST equal the provider's advertised
current inference capacity for the running process:
`InferenceRelay.currentAdmissionLimit()` reads the live
`ProviderStatus.snapshot().capacity.maxConcurrency` before admitting a request.
The startup `maxActiveRequests` argument is a fallback, not the continuing
authority after status capacity changes. The relay admits up to the live
capacity (default 1; for example, 8 advertised seats admit 8 concurrent WS
requests; a warm-swap capacity update can expand or contract that limit) and
hard-rejects only overflow with `inference_response_end status:
"error_queue_full"` (FR-27). There is no WS queue and no `Retry-After`. Each
admitted request is tracked by its
`request_id`; the `slots_free` heartbeat field reflects WS-tunneled requests as
well as local HTTP requests.

**FR-26. Cancellation handling.**
On receiving `cancel_request` (§ 6.6), the provider aborts the
in-flight inference for the specified `request_id` within 5 seconds
and sends `inference_response_end` with `status: "cancelled"`.
For an unknown or already-completed `request_id` the acknowledgement is
**path-dependent in the shipped relay** (reconciled v1.7, `InferenceRelay.swift`):
on the plaintext relay path it replies idempotently with
`status: "cancelled"` and `chunks_sent: 0`; on the Tier-2 (encrypted) path an
unknown ID is **silently dropped with no ack**. The ≤ v1.6 "always acknowledge
unknown IDs" contract does not hold uniformly — see the detailed §6.6
`cancel_request` note.

**SPEC-001-R013 — A cancel stops prefill within one chunk.** "Aborts the
in-flight inference" in FR-26 includes prompt prefill. A provider MUST stop a
request that is cancelled while it waits for its prompt's conversation key or
prefills its prompt (a `cancel_request` for it, a local client disconnect or
preemption, or a drain) before the next prefill chunk starts, on the serial and
continuous-batching paths and for every model family whose prompt prefills in
chunks. A prompt that a model prefills in one forward (an image prompt on a
single-pass vision path) stops when that forward returns:

- *Serial.* While the request prefills, a cancel cancels the task that runs
  it, and every chunked prefill loop the provider or the model runs (the
  model's own chunk plan, the SPEC-024 FR-CI2a prompt snapshot, the FR-CI2
  recurrent checkpoints, the SPEC-001-R011 local prefill, the speculative
  iterator's prefill) checks for cancellation before each chunk and before
  copying a snapshot or checkpoint. A request waiting for a conversation key
  that another request holds stops waiting and takes no lease. The chunk plan,
  and so the computed cache, is unchanged for a request that is not cancelled.
- *After prefill.* Once the prompt is in the cache, a cancel is handled by the
  decode loop exactly as before this requirement: decode stops at its next
  token, and the terminal and any delivered-prefix receipt are unchanged.
- *Continuous batching.* A cancelled prompt row is retired at the next
  scheduler iteration; one iteration prefills at most the configured prefill
  tokens per row.
- *Bound.* The stop takes at most the chunk being evaluated when the cancel
  arrives. For a request cancelled mid-chunk this extends the FR-26 5-second
  target by at most that one chunk's evaluation time.
- *Cleanup.* The request's serving slot is released when it ends, after the
  GPU work it already queued (at most one prefill chunk) has finished. A request
  cancelled during prefill MUST NOT commit a conversation-cache entry, a prompt
  snapshot or a recurrent checkpoint; its lease is aborted. A serial request
  cancelled at any point before its entry is inserted publishes nothing; the
  commit checks the request's cancel with no suspension before insertion.
- *Cancelled during decode (v1.9.50).* A continuous-batching row that
  finished prefill and joined decode, then is cut or cancelled (a
  `cancel_request`, a local client disconnect, or the structured idle stop),
  keeps the prompt snapshot it took when prefill finished: that turn's
  conversation entry becomes the snapshot (prompt tokens only), so a retry of
  the same turn resumes from it. The decode tail is never stored. The
  snapshot is the deep copy taken at the end of prefill, never state that was
  being written. It is kept only when it is a prompt snapshot shorter than and
  a prefix of this turn's prompt, the lease is not fenced by a purge or an
  invalid fleet grant, and the request did not end in a drain. Any other
  failure aborts the lease as before. A turn that already committed or
  aborted its own entry never puts the snapshot back.
- *Drain.* A drain that coincides with a cancel ends the request as a drain.
- *Terminal and settlement.* A request cancelled during prefill ends with the
  terminal a cancel before the first token already produced:
  `inference_response_end` with `status: "cancelled"`, no generated output and
  no receipt. Settlement follows SPEC-015 §N.7 and SPEC-022 R-5.6 / R-14.6 for
  a `buyer_cancel` with an empty delivered prefix; nothing is billed and no
  provider credit is earned.

**FR-27. Error mapping.**
Inference errors map to `status` values in `inference_response_end`:

| Error condition | `status` value |
|---|---|
| Successful completion | `"complete"` |
| Client cancelled | `"cancelled"` |
| Model not loaded | `"error_model_not_loaded"` |
| Context length exceeded | `"error_context_exceeded"` |
| WS capacity overflow (active requests already equal advertised relay capacity; no queue exists — FR-25) | `"error_queue_full"` |
| Continuous-batching scheduler queue pressure before admission: `continuous_batching_stream_backpressure` or `continuous_batching_queue_wait_timeout` (SPEC-038 API-visible lifecycle overlay; no inference ran, nothing reached the buyer) | `"error_queue_full"` |
| Tool-selection output validation failure (SPEC-018-R006) | `"tool_selection_validation_failed"` (`retryable:false`) |
| Auto tool_choice turn with no prose whose every tool call was dropped (SPEC-018 §3.1.1, v1.9.68) | `"tool_calls_dropped"` (`retryable:false`; carries `usage`) |
| Internal inference error | `"error_internal"` |

Post-token continuous-batching delivery backpressure
(`continuous_batching_stream_delivery_backpressure`) is **not** queue pressure: the
row was decoding and tokens may already have reached the buyer, so re-routing
would re-run work that partly happened. It stays `"error_internal"`.

**FR-28. Provider-side write buffer backpressure.**
Per § 6.6 "Backpressure — provider-side write buffer": 256-chunk
buffer per request, pause generation on full, resume at 50%.

**FR-29. Local HTTP server coexistence.**
The provider's local HTTP server (§ 6.0–6.4) continues to run
alongside WS-tunneled inference. WS-tunneled inference is an
additional code path, not a replacement. The local HTTP server is
used for `GET /v1/health` diagnostics and for direct-tunnel buyer
traffic (if the provider also has a public URL).

**FR-30. Drain interaction.**
Coordinator-initiated drain (§ 6.5 drain message) MUST NOT terminate
WS-tunneled inference for in-flight requests. The provider completes
all outstanding `inference_request` responses before closing the
WebSocket. This composes with the v1.1.3 `drainFromCoordinator()` path
(drop WS, keep HTTP, reconnect after grace).

**FR-31. Endpoint URL in hello.**
The provider sends `endpoint_url` in hello per § 6.5 if it has a
configured public URL. If omitted or null, the coordinator treats
this provider as WS-tunneled. See § 6.5 for field semantics.

**FR-32. Hello_ack tier and version fields.**
The provider parses `tier` and `recommended_binary_version` from
hello_ack per § 6.5. Logs the tier on connection. Warns if
binary_version < recommended_binary_version.

### Operations

**FR-18. Health endpoint.**
`GET /v1/health` returns a JSON object with the binary's current state:
model loaded (bool), model id, uptime seconds, requests served (total),
requests in-flight, requests queued, total errors, memory usage (RSS),
current health state (from FR-15), and the per-tier capacity values.
This endpoint is unauthenticated and intended for local diagnostics
(the contributor checking their own binary). It is not exposed through
the coordinator. Returns 200 when healthy, 503 when degraded or
unavailable (same JSON body shape, different `status` value).

**FR-19. Configuration layering.**
Configuration is loaded in this precedence order (highest wins):
1. CLI flags (`--port`, `--model`, `--coordinator`, `--config`, etc.)
2. Environment variables (`MACPROVIDER_PORT`, `MACPROVIDER_MODEL`, etc.)
3. Config file (YAML, default path: `~/.config/macprovider/config.yaml`,
   override with `--config` or `MACPROVIDER_CONFIG`)
4. Built-in defaults

**Native-MTP mode (SPEC-048).** The closed configuration surface is YAML
`native_mtp_mode`, environment `MACPROVIDER_NATIVE_MTP_MODE`, and CLI
`--native-mtp`; the ordinary precedence above applies. The only values are
`off` and `auto`, with default `auto` (v1.9.51). An absent value resolves
silently to the default; an explicit `off` at any layer is the provider's
native-MTP kill switch; an explicit empty or invalid value resolves to `off` and emits a local
configuration error. `auto` only permits the
SPEC-048 selector to choose `native_mtp` when every signed-artifact, tuple,
request, memory, scheduler, and release gate in that spec passes. It is not a
force flag and MUST NOT bypass an ineligible request or tuple. Config reload and
warm-swap capture the resolved value in the served snapshot: accepted requests
finish on their captured value, while newly accepted requests use the new one.

**Provider-credential exception (v1.8.2).** After the general layering above is
resolved, a non-empty `provider_id` selects the CLI-owned Keychain item. If that item
exists, it is authoritative even when the layered config contains a different token.
If it is absent and a layered `provider_token` exists, the CLI MUST import it and
verify an exact readback before reporting restart-safe custody. If Keychain access
fails while a layered token remains available, the process MAY continue from that
private migration source but MUST report its typed Keychain failure,
`source=config_fallback`, `restart_safe=false`, and MUST NOT remove that source. A
differing Keychain/YAML pair MUST use Keychain, report `state=conflict`, and preserve
YAML for explicit repair. With
neither an accessible CLI-Keychain item nor a compatibility token, an established
provider joining the coordinator MUST fail explicitly rather than silently connect
bearerless. The deliberate exceptions are local/no-join or donor mode and a fresh
high-entropy `mp-<32hex>` principal using the tokenless first-claim bootstrap protocol.

`malibu-cli credentials import --config <path>` MUST import the exact
`provider_id`/top-level `provider_token` pair from the selected file only when the
Keychain item is absent or already equal. An existing mismatch MUST fail without
mutation. Both commands return only redacted result metadata.
`credentials verify --config <path>` MUST load the selected
file without inherited `MACPROVIDER_*` overrides and compare it with the CLI-Keychain
value. Running `verify` as a second process is the compatibility transaction's
fresh-process staging proof. It is not coordinator admission and never authorizes
Malibu to delete the live migration source.

`malibu-cli credentials status --config <path>` MUST be non-mutating and emit
credential contract version 1 with `credential_store`, `operation`, `provider_id`,
`source`, `condition`, `restart_safe`, `migration_pending`, `recoverable`, and
`action`. `malibu-cli credentials repair --config <path>` MUST require an
owner-owned regular file with mode no broader than 0600, reject symlinks, and verify
the file's device/inode/size/mtime identity before using its token. Repair MAY add an
absent item only through the absent-or-equal import primitive and MAY replace an item
only when the preceding read classified its stored bytes as corrupt. Ready custody is
verified, while conflict, locked, permission-denied, unavailable, degraded, and
unconfigured conditions MUST refuse mutation. Every successful mutation requires an
exact Keychain readback. Neither stdout nor stderr may contain bearer material.

When a process starts with a Keychain credential exactly matching the YAML migration
source, status MUST set `migration_pending=true`. Only after that process authenticates
to the coordinator and successfully publishes its first state update may the CLI
remove the top-level YAML credential. Removal MUST occur under the config lock and
only when the on-disk value and a fresh Keychain read both exactly match the admitted
in-memory bearer. Mismatch or I/O failure preserves YAML and the pending state.
Only the selected YAML file can set `migration_pending`; an environment value or
`--token-file` may seed Keychain custody but is not an on-disk source for this cleanup.
Automatic autotune backups MUST omit top-level `provider_token`, and admission cleanup
MUST redact legacy machine-owned `config.yaml.bak-<unix>-<counter>` snapshots before
removing the live source. Operator-named archives are outside that automatic cleanup.
If a current-target autoupdate rollback marker exists, YAML cleanup MUST wait until the
rollback owner has accepted the same serving proof and finalized the update. The
coordinator-owned path commits its rollback before cleanup; a `self_update`-owned marker
remains parent-owned, so the child process retains both rollback state and YAML.

Routine `uninstall` preserves the CLI-Keychain credential because it also preserves the
provider principal for safe reinstall. It MUST reject unrecognized manifest labels,
stop the watchdog before the provider, and prove every managed launchd job absent again
after the complete stop phase before removing an executable or plist. `launchctl print`
status 0 means still loaded, the documented service-not-found status 113 proves absence,
and every other result fails closed as indeterminate. Credential destruction requires a
future explicit full-identity-reset operation; routine uninstall is not that operation.

The local `GET /v1/status` response includes a versioned envelope. Contract v1 has
`minimum_reader_version=1`, names `macprovider_cli` as `lifecycle_owner`, and advertises
only fields a reader may trust through these capabilities:
`buyer_serving_authority_v1`, `catalog_status_v1`, `credential_status_v1`,
`status_observation_v1`, `service_instance_v1`, `lifecycle_transition_v1`,
`capacity_provenance_v1` (FR-17 local capacity provenance), `coordinator_origin_v1`
(FR-20a coordinator origin), `referral_bootstrap_v1`, `referral_status_v1`, `referral_advocacy_v1`,
`referral_fragment_links_v1`, `model_liveness_token_v1`, and
`legacy_reader_fallback_v1`. A build implementing SPEC-048 additionally
advertises `native_mtp_status_v1`, which gates exactly the closed local
`native_mtp` object defined by SPEC-048-R010. The capability and object are
local diagnostics only: this revision adds no `native_mtp` member to a
coordinator heartbeat, `state_update`, receipt, or buyer response.
`model_liveness_token_v1` gates the `model_liveness`
object (a monotonic model-thread progress token + monotonic age; SPEC-025 §5.2), an
advisory observability signal that carries no buyer-serving authority. A reader MUST suppress a typed field when its capability
is absent and MUST suppress all typed fields when the minimum reader exceeds its
supported version. An absent envelope is the legacy-reader path.

**Conversation-cache diagnostics (Related: #2153).** `GET /v1/status` adds
`conversation_cache` (capability `conversation_cache_counters_v1`), also
carried by the existing provider heartbeat. Its
`process_id` identifies the counter epoch; `models` is an array keyed by
`model_id`. Cumulative counters survive cache clears and model unloads within
that process: `lookups`, `hits`, `cached_prompt_tokens`, `misses` and `evictions`
(reason-to-count maps), `cold_snapshot_skips`, `disk_hits`, and `disk_writes`.
Disk writes count successful committed writes, not queued attempts. Miss reasons
retain the cache's existing diagnostic vocabulary; LRU evictions distinguish
`lru_count_limit`, `lru_token_limit`, and `lru_byte_limit`. Current gauges are
`entries`, `tokens`, `bytes`, and `hot_byte_limit` (the shared computed hot-tier
budget, repeated per model, not a per-model allocation). When multiple limits
bind, one eviction reason is charged per victim in count, token, byte priority.
These are observe-only diagnostics and carry no billing, routing, admission,
or buyer cache-credit authority. Existing status fields remain unchanged.
The coordinator projects observations per provider and model only on the
operator-authenticated `/admin/providers` list/detail surface. With
`cache_history=1`, `conversation_cache_history` includes bounded, volatile
coordinator receipt-time samples (up to 24 hours at minute resolution plus
latest, capped at 8 MiB per provider); `conversation_cache` is the latest
observation. Session-independent retention survives disconnects and serves
offline operator views, bounded globally to 128 providers, 8192 samples and
64 MiB in addition to bounded live-provider histories. The telemetry carrier
accepts up to 256 lifetime models and 256 KiB per payload; data beyond those
supported bounds is omitted rather than blocking an inference heartbeat.
Rates use adjacent
samples from the same process epoch and disclose actual observed coverage;
missing baselines, process resets, and coordinator restarts are not zero traffic.
`scripts/ops/cache-hit-report.py` reads that operator surface, follows pagination,
and reports per-model hit rate, cached tokens per lookup, misses and evictions
for the requested window without inspecting provider logs.

`network_state` for a catalog-verified, locally ready serve process is
`buyer_serving` when `/v1/pool/check?details=readiness` returns
`buyer_serving=true`, `not_buyer_serving` when it returns `false`, and
`buyer_serving_unknown` only when the verdict is indeterminate **and** this
process has never confirmed `true`. After a confirmed `true`, an indeterminate
refresh MUST keep `buyer_serving` until an authoritative `false`.

**Buyer-serving holds (v1.9.21).** An authoritative `buyer_serving=false` MAY
carry `buyer_serving_hold`, a closed coordinator reason the CLI MUST hold its
accepted websocket session through instead of reconnecting, re-reading
readiness on its poll cadence and promoting to `serving_buyers` once the
coordinator confirms `true`. The closed set is:

- `model_admission_pending` — the session is bound to a BYOM candidate whose
  admission is pending (SPEC-047-R003(iv)); dropping the session would clear
  the binding settlement needs (SPEC-047-R006).
- `catalog_material_missing` — verified-model settlement is in `enforce` and
  the network Tier-2 catalog has no route-snapshot material for the served
  model, so the coordinator cannot route buyers to it (SPEC-022-R002 R-2.7).
  Only a network catalog update clears it; a reconnect cannot.

A value outside the closed set MUST be treated as no hold (fail closed to the
reconnect path), and a `false` without a known hold keeps the existing
reconnect contract. A build that holds through `catalog_material_missing` MUST
advertise `tier2_capabilities.catalog_material_hold_v1: true` in its
`auth_request` (additive; a coordinator that does not know the key ignores
it). The coordinator names `catalog_material_missing` only to such a session
and otherwise keeps its pre-R-2.7 verdict (SPEC-022 v0.1.9). The local
`/v1/status` `buyer_serving_hold` (capability `buyer_serving_hold_v1`) is the
coordinator's value, reported only while `network_state` is
`not_buyer_serving` and `null` otherwise; it is advisory diagnostics with no
buyer-serving authority and is never synthesised locally.

The capability names enumerated in this paragraph are only the subset owned by
this section; a build also advertises other local-status and command capability
tokens defined in later SPEC-001 sections or companion specs (the authoritative
runtime set is `HTTPServer.localStatusCapabilities`), and readers MUST NOT treat
this paragraph's list as the exhaustive valid universe. The `capabilities` array
below is therefore **illustrative, non-exhaustive**. When a build advertises
`model_liveness_token_v1`, the response additionally carries the `model_liveness`
object defined in SPEC-025 §5.2.

```json
"local_status_contract": {
  "version": 1,
  "minimum_reader_version": 1,
  "lifecycle_owner": "macprovider_cli",
  "capabilities": ["status_observation_v1", "service_instance_v1", "lifecycle_transition_v1", "referral_bootstrap_v1", "referral_status_v1", "referral_advocacy_v1", "referral_fragment_links_v1", "model_liveness_token_v1"]
},
"model_liveness": {
  "token": 148213,
  "token_age_ms": 42,
  "active_inference": true,
  "active_inference_age_ms": 42,
  "last_advanced_at": "RFC 3339 timestamp or null"
},
"observation": {
  "id": "per-response UUID",
  "observed_at": "RFC 3339 timestamp",
  "valid_for_ms": 5000
},
"service_instance": {
  "instance_id": "stable process-lifetime UUID",
  "pid": 1234,
  "boot_session": "macOS boot-session UUID or null",
  "started_at": "RFC 3339 timestamp",
  "role": "serve"
},
"lifecycle": {
  "transition_id": "UUID",
  "transition_at": "RFC 3339 timestamp",
  "state": "ready | busy | degraded | unavailable",
  "reason_code": "machine-readable transition reason",
  "authority": "macprovider_cli"
},
"credential": {
  "source": "cli_keychain | config_fallback | none",
  "state": "ready | missing | locked | permission_denied | corrupt | conflict | unavailable | degraded | unconfigured",
  "restart_safe": true,
  "migration_pending": false,
  "recovery_action": "none | retry | unlock_keychain | authorize_keychain | repair_from_protected_source | restore_or_reenroll"
}
```

These objects are local diagnostics only and MUST NOT include the bearer, a prefix, a
hash, or any other stable token-derived value. The service instance identifies a
process, not a provider principal or credential. Observation IDs change per response;
service instance IDs remain stable only for that running `serve` process; transition
IDs change only on a reported lifecycle edge. Older clients MUST tolerate all objects'
absence. `referral_bootstrap_v1` means the running installed CLI implements the
complete SPEC-026 protected handoff: `bootstrap-auth --referral-code-file`,
owner/mode and bounded-content validation, identical initial/proof transmission,
Keychain persist-before-adopt, and safe journal retirement. It is not evidence
that a code is valid or referral enforcement is enabled; it gates only whether
Malibu may offer referral input to that installed CLI.

`GET /v1/status` advertises referral capabilities but does not embed the
coordinator referral projection. When `referral_status_v1` is advertised,
Malibu obtains that projection over the owner-only provider control socket with
`referral_status_request` and this flattened response shape:

```json
{
  "type": "referral_status_response",
  "campaign": "prebeta",
  "join_base_url": "https://configured-public-origin/j",
  "social_state": "locked_until_first_serving | eligible | pending | failed | matured | revoked",
  "base_capacity": 1,
  "configured_bonus_capacity": 2,
  "bonus_capacity": 0,
  "redemptions": 0,
  "remaining": 1,
  "first_serving_seen": true,
  "social_bonus_enabled": false,
  "invite_code": "shareable-code",
  "invite_url": "https://configured-public-origin/j#/shareable-code",
  "observed_at": "RFC 3339 timestamp",
  "pending_challenge": {
    "expires_at": "RFC 3339 timestamp"
  }
}
```

The status capability covers only the request/response projection. Missing,
unknown, or newer `referral_status_v1` suppresses all referral status and action
UI. `referral_advocacy_v1` is separately advertised only when the CLI implements
the complete typed `referral_challenge_request`,
`referral_challenge_reopen_request`, `referral_verify_request`, and
`referral_challenge_cancel_request` flows and their response/error frames.
Malibu requires both capabilities before presenting any advocacy mutation; a
status-capable CLI without `referral_advocacy_v1` remains read-only.
`referral_fragment_links_v1` is additionally required for any referral UI and
asserts that generation, projection, onboarding, and X verification use the
exact fragment grammar. Its absence makes referral status unavailable rather
than falling back to the legacy path/query representation.

The invite URL is a shareable admission capability, distinct from the provider
bearer; it remains reusable referral material and MUST stay out of request URLs,
logs, storage, and diagnostics. All provider secrets and raw onboarding inputs
remain omitted. A successful status response
MUST contain the campaign, join base, social state, counts, serving/social
booleans, and observation time. Invite code/URL and pending challenge are
optional. Coordinator/authentication/unavailability failures use the typed
`referral_error` frame; they MUST NOT be converted into zero balances or local
eligibility. `join_base_url` MUST be credential-free HTTPS and end in `/j`
without a trailing slash. When invite code and URL are present, `invite_url`
MUST equal the exact `join_base_url#/<invite_code>` value supplied by the
authenticated coordinator status. Malibu repeats that exact binding before
presenting or copying the invite. `revoked` is distinct from `failed`:
revocation is an authoritative issuer/policy action, while failure is a
social-verification result; exhaustion is derived from authoritative
`remaining == 0`, not a locally invented social state.

The config file schema includes at minimum: `port`, `model` (HuggingFace
model path), `coordinator_url`, `log_format` (`json` or `text`),
`log_file` (optional path; if set, logs are also written to this file),
`max_context_override`, `max_concurrency_override`, `drain_timeout_s`,
`warmup_enabled` (bool), `max_request_body_bytes` (Stage 1 pre-flight limit).

**Idle-prewarm config (reconciled v1.7, FR-16).** Six keys govern the shipped
`IdlePrewarmer` (config keys under `idle_prewarm.*`; matching CLI flags shown):

| Config key | CLI flag | Default | Range |
|---|---|---|---|
| `idle_prewarm.enabled` | `--idle-prewarm` / `--no-idle-prewarm` | **on** | bool |
| `idle_prewarm.idle_threshold_seconds` | `--idle-prewarm-idle-threshold-s` | 30 | 5…3600 |
| `idle_prewarm.tick_seconds` | `--idle-prewarm-tick-s` | 5 | 1…60 |
| `idle_prewarm.max_tokens` | `--idle-prewarm-max-tokens` | 1 | 1…8 |
| `idle_prewarm.prompt` | `--idle-prewarm-prompt` | `"warm"` | 1…64 bytes |
| `idle_prewarm.run_on_battery` | `--idle-prewarm-on-battery` | **off** | bool |

The YAML config keys (`idle_threshold_seconds`, `tick_seconds`, `run_on_battery`)
differ in spelling from their CLI flags (`--idle-prewarm-idle-threshold-s`,
`--idle-prewarm-tick-s`, `--idle-prewarm-on-battery`); the parser
(`Config.swift`) keys on the YAML spellings shown in the left column.

These supersede the legacy `warmup_enabled` bool as the operative warm-up
controls (the shipped warm-up is idle-triggered, not startup/wake-triggered;
see FR-16). `warmup_enabled` is retained for backward compatibility.

**FR-20. Startup self-test.**
On launch, after loading a catalog (MLX) model, `serve` runs the FR-17
startup probe once, at serve startup only: prompt `"Reply with a short greeting."`, at most 8 tokens
(`ModelRuntime.startupThroughputProbeMaxTokens`). Tokens produced divided by
elapsed time, prefill included, is the `throughput_tps_estimate` in FR-17; a
probe that fails or produces no tokens reports 0 and does not stop `serve`.
An autotune candidate `serve` does not probe: it reports 0 with
`throughput_source: none`.
A loopback serving runtime (v1.9.29, #1690) runs the same probe once at
startup through its upstream `/v1/chat/completions` leg: the same prompt and
token budget, streamed with `stream_options.include_usage`, temperature 0.
The bound identity is checked immediately before the generation and again
after it (for llama.cpp including the `/props` served-file check every request
runs); a mismatch fails the probe. One 60 s bound covers both checks and the
generation, and cancelling `serve` ends the probe and closes the upstream
request. The estimate is the native quantity: completion tokens over the total
elapsed time of the request, from request start to stream end, prefill and any
upstream model load included, computed by the native probe's formula. The
upstream count is its own `usage.completion_tokens`, else `timings.predicted_n`
for `runtime_source: llamacpp_loopback` only (any other runtime's
`predicted_n` is ignored); an upstream rate such as
`timings.predicted_per_second` is ignored. The second independent count is the
served snapshot's trusted pinned tokenizer recount of the complete assistant
content returned by the probe when a trusted binding is expected (every MLX
snapshot, and GGUF with a signed sibling snapshot digest). In that case the counted tokens are the minimum of the
upstream count and that tokenizer recount; both counts must be positive and
independently `<= max_tokens`, so neither the upstream usage nor tokenizer
fragmentation can inflate the rate. A GGUF runtime with no signed sibling
binding instead uses the upstream count alone, requiring it to be positive
and `<= max_tokens`. This provider-reported advisory estimate is not an
independently verified count and cannot authorize usage or settlement. A
configured sibling binding that is unavailable must not fall back. The chunk
count alone is never a count.
The probe fails closed when no content streamed (`no_content`), the upstream
reports no count (`no_tokens`), an expected trusted tokenizer is unavailable before the
probe deadline (`tokenizer_unavailable`, with no upstream POST), the tokenizer
cannot count the content because the pinned identity changed
(`tokenizer_identity_changed`), the result contains any `tool_calls`
(`tool_calls`), either count exceeds the requested `max_tokens`, or the elapsed
time is not finite and positive. The probe is never usage, billing, a
request-log entry or a receipt, and no prompt or completion text is logged.
Success reports `throughput_source: startup_probe` with the served
model ref as `throughput_probe_model` and logs
`event=loopback_startup_throughput_probe outcome=ok tps=<n> runtime_source=<rs>`.
Failure (`identity_unbound`, `upstream_unavailable`, `upstream_status_<n>`,
`malformed_response`, `no_content`, `no_tokens`, `tokenizer_unavailable`,
`tokenizer_identity_changed`, `tool_calls`, `usage_exceeds_max_tokens`,
`recount_exceeds_max_tokens`, `no_elapsed_time`, `timeout`, `cancelled`,
`encode_failed`) reports 0 with
`throughput_source: none`, logs
`event=loopback_startup_throughput_probe outcome=failed reason=<code> runtime_source=<rs>`,
and does not stop `serve`.
The loopback probe runs at `serve` startup only. The standalone `self-test`
command loads a catalog (MLX) model, runs the native probe with at most 4
tokens, prints `self-test passed: throughput_tps=<n>`, and exits
nonzero when the model does not load or the probe produces no tokens.

**FR-20a. Post-change verification (`provider verify`, v1.9.22).**
`malibu-cli provider verify [--config <path>] [--port <n>] [--timeout <s>] [--json]`
MUST be read-only: it never writes config, state, or processes. It polls until
every layer passes, a terminal failure occurs, or `--timeout` (default 180 s,
0…3600) expires, sleeping with exponential backoff (2 s doubling to 15 s,
never past the deadline). `--timeout` bounds the whole run's wall clock: no
request starts once the deadline has passed, and a request still in flight is
cancelled at the deadline or after 5 s, whichever comes first. `--timeout 0`
checks once, with that single pass bounded by 5 s in total. When the deadline
ends the run, the result is the last evaluation that completed: a pass is not
started once the backoff sleep reaches the deadline, and a pass the deadline
cuts short (a request stopped or cancelled by it) is discarded for the previous
complete one, so exit `3` or `5` is reported as observed rather than `2` for a
local status request the deadline never let run. Redirects are never
followed: a 3xx is the answer, and a response is accepted only for exactly the
URL requested. Each poll evaluates three layers:

1. **Local** passes when `GET 127.0.0.1:<port>/v1/status` reports
   `model_loaded=true` with `status` `ready` or `busy`, and `GET /v1/models`
   lists that `model`.
   Pause exception: a serve reporting `model_loaded=true` (or
   `model_released_for_operator_pause=true`, #2772) whose `lifecycle.state`
   is `paused_by_operator` (it reports `status` `unavailable`) fails this layer
   with the pause reason below, and the outcome is `network_not_serving`
   (exit `3`), not `local_not_ready`, because resuming it, not a local repair,
   restores serving.
2. **Network** passes when `/v1/status` reports `coordinator.connected=true`
   and `network_state=buyer_serving`. A `buyer_serving_hold` of
   `catalog_material_missing` is a distinct, terminal failure reported with its
   label, because only a network catalog update clears it. Any other state,
   including `model_admission_pending`, keeps polling. When the network state
   is not `buyer_serving` and `/v1/status` `lifecycle.state` is
   `paused_by_operator`, the reason is `paused by operator (resume it from
   Malibu or its control socket)`, whether or not the coordinator is
   connected, with the same not-serving outcome.
3. **Public feed** reads `GET /v1/stats/routability` (SPEC-017) on the
   coordinator the running provider reports in `/v1/status` `coordinator_origin`
   (`wss`/`https` map to `https`; `ws`/`http` only for a loopback host), never on
   the invoking CLI's configured `coordinator_url`: a shell whose config or
   `MACPROVIDER_COORDINATOR_URL` names another coordinator than the launchd
   service must not produce agreement. When the running provider does not
   advertise `coordinator_origin_v1` (an older serve), reports a `null` origin,
   or reports one whose feed may not be read under these scheme rules, the feed
   layer is `unverifiable` and terminal with exit `7`, never agreement; the reason may
   name the shell's configured coordinator only labelled as such. The served model matches a feed `model_id` equal to
   the local `model`, `catalog.model_id`, or `catalog.catalog_key`. The feed passes
   when it lists the model with `max_context_tokens` at least the local
   `capacity.max_context_tokens` and lists a `serving_capable` provider entry for
   the model whose `slots_total` equals the local `capacity.max_concurrency`. A
   lower feed context, a missing model, or no entry with the local slot count is
   a disagreement. A 503 stale response, an unreachable feed, or a snapshot whose
   `generated_at` predates the local `service_instance.started_at` is stale and
   keeps polling. A 404 means the coordinator does not publish the feed and is
   terminal. The feed anonymizes provider refs and publishes context only as a
   per-model maximum, so the provider ID and this Mac's own context are reported
   as unverifiable, never as agreement.

Human output prints one `✓` (pass), `✗` (fail), `…` (pending), or `?`
(unverifiable, terminal) line per layer with its reason, then
either the proof line `Verified: provider <id> · model <model> (artifact
<first 12 hex of catalog.artifact_sha256, else model_hash>) · context <n> ·
slots <n> · catalog release <release_id> · public feed <generated_at> (lag
<s>s)` or `Not verified: <first non-passing layer> — <reason>`. Default human
output follows the public-language policy. `--json` emits
`schema_version: provider_verify.v1` with `outcome`, `exit_code`, `layers[]`
(`layer`, `state` ∈ {`pass`,`fail`,`pending`,`unverifiable`}, `reason`),
`proof`, and `unverifiable_fields`. Exit codes: `0` all agree, `2` local not
ready, `3` network not serving, `4` public feed disagrees, `5` timed out on a
stale or unreachable feed, `6` `catalog_material_missing`, `7` feed cannot be
checked (not published, or the running provider does not report its
coordinator). The first failing layer in the order local, network, feed decides
the code, except that an operator-paused loaded serve exits `3` (pause
exception, layer 1).

**Coordinator origin (capability `coordinator_origin_v1`).** When the local
status contract advertises `coordinator_origin_v1`, `GET /v1/status` carries a
top-level `coordinator_origin`: the `coordinator_url` the running serve resolved
at start, normalized to `scheme://host[:port]` with a lowercased scheme
(`ws`, `wss`, `http`, or `https`) and host, and no userinfo, path, query, or
fragment; `null` when the serve has no usable coordinator URL. It is additive
local diagnostics, never sent to the coordinator, with no routing or
buyer-serving authority; a reader without the capability MUST ignore it.

**FR-20b. Operator context workflow (`provider context`, v1.9.23).**
An operator changes the serve context without editing YAML:

- `malibu-cli provider context explain [--config] [--port]` MUST be
  read-only. It prints the effective context and its FR-17 source (from
  `/v1/status` when the provider runs, else from config), the configured
  `max_context_override` and who owns it, the RAM-tier default, the model limit
  (`config.json` declared maximum and tokenizer `model_max_length` when
  readable from `model_artifact_path`), the slot count, a KV-memory estimate
  for context × slots, and the value `/v1/status` advertises to the network. It
  warns when the effective cap is under half of `min(RAM-tier default, model
  limit, SPEC-028 draft cap when a `draft_model` is configured)`, when the
  effective context is above the served model's declared maximum (the value is
  not changed; the warning names the command to lower it), and when a
  recommendation-generated value was generated for a model other than the
  configured one. The model limit is read for the model the running provider
  serves (the configured artifact for the configured model, else the signed
  catalog copy), and the slot count is the running provider's, else the count
  serve resolves from `config.yaml` (`max_concurrency_override`, else 1). It shows the draft cap when a `draft_model` is configured.
  The config values, their owner, and their provenance come from
  `config.yaml` alone: the launchd service does not inherit the invoking
  shell's environment, so a `MACPROVIDER_MAX_CONTEXT_OVERRIDE` set in that
  shell is printed on its own line as a shell overlay the service does not
  inherit, never as the config value. `rollback` likewise computes the
  expected context from the restored file alone.
- `malibu-cli provider context set <tokens> [--preflight] [--apply]
  [--timeout <s>]` MUST refuse a value outside 4,000…1,000,000 tokens, above
  the known model limit, or, when a `draft_model` is configured, above the
  SPEC-028 draft cap or beside a `max_concurrency_override` above 1 (serve would
  exit `draft_model_capacity_shortfall`). It estimates KV memory as `kv_bytes_per_token × tokens
  × slots` (`kv_bytes_per_token` from the SPEC-023 KV geometry of the model
  `config.json`) against three quarters of the RAM left after the artifact's
  safetensors weights and the SPEC-023 safety margin, and MUST refuse, writing
  nothing, when it does not fit. Slots are the count serve runs after a restart
  from `config.yaml`, resolved by the same function serve uses (1 with a draft
  model, else `max_concurrency_override`, else 1), never the running provider's
  `max_concurrency`, because `--apply` restarts from the file; when they differ
  the output names both and where the file's count comes from. Every value checked comes from the
  config file alone, read without the invoking shell's environment.
  The check is a transaction: the model inspection runs without the
  provider-config lock and records the fields it depends on (model, artifact
  path and catalog identity, `max_concurrency_override`, `draft_model`,
  `max_context_override` and its provenance); under the lock the writer
  re-reads the file, and when any of them changed it re-runs the preflight on
  the new file, at most three attempts in total before refusing with nothing
  written. Under the lock it validates the complete config it is about to
  write (model limit, draft cap and draft slot limit, KV memory) before any
  backup or write. An estimate that cannot be computed is reported
  and does not block. `--preflight` without `--apply` writes nothing. Otherwise
  it backs up the current config as `config.yaml.bak-<unix>-<counter>` (without
  `provider_token`), then, in one atomic write under the provider-config lock,
  writes `max_context_override` and removes `max_context_override_provenance`,
  so the value is operator-owned even when it equals the generated one (a
  failed write changes nothing), and with `--apply` restarts the launchd provider the way `credentials`
  restart proofs do (`launchctl kickstart -k`) and runs FR-20a verification that
  additionally requires the local `capacity.max_context_tokens` to equal the new
  value. A failed verification prints the rollback command; it never rolls back
  on its own. The restart kicks the installed `live.malibu.provider` job, so
  `--apply` MUST first find that job by its plist, never by the config's
  `credential_store` (a GUI install may use `protected_file`): it reads
  `~/Library/LaunchAgents/live.malibu.provider.plist` (domain `gui/<uid>`) and
  `/Library/LaunchDaemons/live.malibu.provider.plist` (domain `system`), keeps
  each that parses as a serve job, and when both do, takes the one `launchctl
  print <domain>/live.malibu.provider` reports loaded; both or neither loaded
  is ambiguous. For the job found it resolves the config it serves (`serve
  --config <path>`, else its `MACPROVIDER_CONFIG`, else the default) and its
  port (`--port`, else that config and the job's environment), and refuses,
  writing nothing, unless both match the command's config (compared after
  resolving symlinks) and port, or when no job or an ambiguous pair is found.
  The refusal names what was found (`the installed service <domain>/<label>
  runs <config> on port <n>; this config is <config> on port <n>`, `none
  found`, or both ambiguous jobs), says to restart that provider by hand, and
  names the `provider verify --config <path> --port <n>` command. The restart
  runs in the domain the job was found in: `launchctl kickstart -k
  gui/<uid>/live.malibu.provider` as the invoking user, or `sudo -n launchctl
  kickstart -k system/live.malibu.provider`. `explain` prints the same
  detection read-only as an `Installed:` line: `<domain>/<label> (config
  <path>, port <n>)`, `none found`, or `ambiguous: …`.
- `malibu-cli provider context rollback [--timeout <s>] [--no-restart]` restores the
  recommendation-owned fields (which include
  `max_context_override_provenance`) from the newest backup after saving the
  current config as a new backup (so a second rollback undoes the first), then
  restarts and verifies as above. The restart is subject to the same
  installed-service check as `set --apply`, made before anything is restored;
  `--no-restart` restores only and prints the restart and `provider verify`
  next steps. When the restored config has no
  `max_context_override`, verification requires the context serve resolves
  without one, the RAM-tier default clamped for a configured draft model, and
  the matching `max_context_source` (`ram_tier_default` or `draft_clamp`). "Newest" is the backup the config
  writer created last, named in `config.yaml.latest-backup`, so the order does
  not depend on the wall clock; without a usable pointer (backups from an older
  CLI) it is the highest `<unix>-<counter>` name. The value and its
  provenance come from the same backup in one atomic write, so a restored
  generated value stays `recommendation_apply` and a backup without a record
  restores `operator_config`. A provenance record written as a YAML block (or a
  flow mapping continued over several lines), which the loader accepts, is
  captured and restored in the one-line flow form, here and in adoption crash
  recovery. Rollback validates the restored config with the `set` transaction
  beside the fields it does not restore (such as `draft_model`): a restored
  `max_context_override` above the model limit or the draft cap, a restored
  slot count a draft model forbids, or a KV estimate that does not fit is
  refused with nothing written, rather than written for serve to refuse. A
  restored config without an override is not refused for its memory, since
  serve resolves that default itself.
- `set --apply` and `rollback` accept `--timeout` only in 0…3600 seconds, the
  same bound `provider verify` enforces, and reject any other value before any
  preflight, backup, or write.
- `set` and `explain` list other `macprovider-cli serve` processes on the Mac
  neutrally (they may be separate providers on other ports and configs),
  excluding a serve that listens on the provider port (the provider being
  checked), and every process listening on the provider port. They only suggest; they MUST
  NOT stop any process, and MUST NOT tell the operator to stop a serve that is
  not on the provider port.
- `status --advanced` prints, under the context cap, a warning when the served
  context is above the served model's declared maximum, a line when serve
  lowered a generated value to fit its slots (the `recommendation_apply` value
  it serves is below the configured one), and otherwise a warning when the
  context × slots KV estimate does not fit memory. These are read from the
  running provider's status, `config.yaml` alone, and the served model's local
  `config.json`; they change nothing.

**Knob provenance in config.yaml.** `autotune --recommend --apply` (and any
recommendation adoption through the same config writer) writes, in the same
atomic config write as the value, one top-level key placed right after
`max_context_override`:
`max_context_override_provenance: {source: "recommendation_apply", value:
<int>, model: "<model id>", benchmark_id: "<id>", generated_at: "<RFC3339>"}`
(`benchmark_id` only when known; strings are always double-quoted). It is a
recommendation-owned field, so the provider-config lock, the atomic write,
`config.yaml.bak-*` backups, rollback, and the recommendation-adoption journal
and its crash recovery treat it exactly like the value it describes. It holds no
secret; backups keep it (they drop only `provider_token`). A recommendation's
`serve_config` never carries it; only the apply writes it. Config loaders that
predate v1.9.23 ignore the unknown key, and every first-party writer of
`config.yaml` (the credential lifecycle, serve's `model_artifact_path`
canonicalization, the installer's merge, the Malibu app) edits named lines and
keeps other lines, so it survives them.

The binding is field-scoped. The config loader reports `max_context_source =
recommendation_apply` iff the record's `source` is `recommendation_apply`, its
`model` (the model the value was generated for) is present and non-empty, and
its `value` equals the configured `max_context_override`. Nothing about other
config keys matters: serve's `model_artifact_path` canonicalization, the
credential lifecycle's `provider_token` lines, or an operator's edit to another
key leave a generated value generated. Ownership moves to the operator only
through an explicit act: `provider context set` (removes the record in the same
write), a rollback to an operator-owned backup (which has no record), or a hand
edit of `max_context_override` to a different value. Accepted trade-off: a hand
edit to exactly the generated number cannot be told from the generated value
and stays `recommendation_apply`; the consequence is that a later model switch
recomputes it to the memory-safe value for the new model, which is the
conservative outcome. An absent record, one that is not a mapping, lacks
`model`, has another `source`, or records another value means
`operator_config`: every doubt resolves toward preserving the operator's value.
A malformed record never fails the config load. A writer that edits
`max_context_override` without knowing the key (an older CLI, or a hand edit)
leaves a record for the old value, which no longer matches, so the value reads
as `operator_config`.

**Model switch.** A generated `max_context_override` follows the served model;
an operator-owned one does not. When `serve` starts with `max_context_source =
recommendation_apply`, it computes, for every warm-switch target with a signed
catalog row and a locally verified artifact, the context
`autotune --recommend` would write for that model on this Mac (SPEC-023-R018:
`min(RAM-tier default, declared model max, memory-safe context, SPEC-028 draft
cap when a `draft_model` is configured)` from the verified `config.json`), lowered to the largest context at
which serve's slot count (`max_concurrency_override`, else 1) fits the same
memory envelope, never below 4,000 tokens (SPEC-023-R018 item 9: the context
gives way, the operator's slots do not, unless even 4,000 tokens do not fit
them: then the context is `min(recomputed, 4000)` and that target is served
with the slot count that fits there). A `models switch` to such a target serves that value,
carried through the same swap knobs an adoption uses with KV bits unchanged
and slots unchanged except in that floor case, and reports `max_context_source = recommendation_adoption`; a switch
to the model the value was generated for, or back to the configured model,
serves the recorded value, or the value serve lowered it to at start. At start,
when `max_context_source = recommendation_apply` and the slot count serve runs
(`max_concurrency_override` after `--max-batch` and the environment, else 1)
does not fit the same memory envelope at the recorded value (from the
configured model's verified `config.json` and its signed catalog row), serve
lowers the served context to the largest one that fits, never below 4,000
tokens, keeps `max_context_source = recommendation_apply`, logs the change on
stderr, and never rewrites `config.yaml`; `status --advanced` reports it. When
even 4,000 tokens do not fit that slot count, serve starts at 4,000 tokens with
the slot count that fits there (at least 1), logs both on stderr, and a switch
back to the configured model restores that started count; `status --advanced`
warns that slots were lowered. An
operator-owned value is never lowered; `status --advanced` warns when it does
not fit. Only a switch to the model the record names (any id
of that model) reports `recommendation_apply`; any other target reports
`recommendation_adoption`, even when its recomputed value equals the recorded
one (for example, both at the draft cap). The switch never rewrites `config.yaml`: it does not
change the configured `model` either, so after a restart the configured model
and its recorded context apply again, and the record stays true. Any other
source (operator config, a value its record no longer matches, environment,
CLI flag, draft clamp) is kept for every model, and
`models switch` prints one line on stderr when it is under half of
`min(RAM-tier default, target model limit)`, the `explain` comparison. When a
generated value changes, `models switch` prints the recomputed value. For any
source, it prints instead a warning when the served context is above the
target's declared maximum; the value is not changed. Both
lines are built from what serve applied, never recomputed by the client: the
SPEC-011 `switch_progress` frame with `state: loaded` carries two optional
fields, `max_context_tokens` (int) and `max_context_source` (the FR-17 enum),
set together from the `/v1/status` capacity after the swap. They are additive:
no other state carries them, SPEC-011 decoders ignore keys they do not know,
and a client talking to a serve that omits them prints no context line.
`autotune --recommend --apply` and `models adopt-recommendation` already write
the target model's recomputed context with its provenance record; they replace
the context by design, since the operator asked to apply that recommendation.

**Draft term.** Every writer of `max_context_override` and
`max_concurrency_override` (`autotune --recommend --apply`, including its
calibrations, `models adopt-recommendation`, `provider context set`) takes the
SPEC-028 draft term from the draft model serve will use: `draft_model` in the
config file being written, read without the invoking shell's environment (the
launchd service does not inherit it, so an empty or invalid shell variable
neither hides nor adds a draft model); the warm-switch recompute uses serve's
own resolved config. A whitespace-only `draft_model` is not "no draft model":
serve refuses to start on it (`--draft-model must be non-empty`), so a writer
refuses to write from such a file, as from a file serve cannot load. With a
draft model the written context is at most the draft cap and
`max_concurrency_override` is 1. `models adopt-recommendation` refuses a
recommendation with more slots or a larger context
(`draft_model_capacity_shortfall`) before the runtime prepares it or anything is
written, and likewise refuses a signed slot count above the SPEC-023-R018
item 9 memory-fit cap at the signed context. `autotune --recommend` caps its values, calibration results included,
and the config writer re-reads the file under the provider-config lock right
before writing, so a draft model added during the run still caps the written
values (with a stderr warning).

---

## 5. Non-functional requirements

**NFR-1. Throughput parity.**
The binary achieves at least 90% of `mlx_lm.server`'s throughput on an
identical model and hardware configuration, measured as tokens per second
on a standardized 200-token generation from a 500-token prompt. Both
streaming and non-streaming modes meet this bar.

**NFR-2. Cold start time.**
From `macprovider-cli start` to the first request being serviceable
(model loaded, self-test passed, HTTP server listening): under 30
seconds on M4 hardware with a 7B 4-bit model. Under 60 seconds on M1
8GB with a 3B 4-bit model.

**NFR-3. Memory stability.**
Under sustained load (continuous requests at 80% of max concurrency for
24 hours), RSS memory growth does not exceed 5% above the post-startup
baseline. No unbounded growth in heap allocations, file descriptors,
or NIO event loop resources.

**NFR-4. Startup robustness.**
If the model path is invalid, the model files are corrupt, or the model
requires more memory than available, the binary exits with code 1 and
a clear diagnostic message to stderr. It does not hang, segfault, or
leave orphaned Metal processes. The diagnostic message includes: what
failed, the model path attempted, available memory, and a suggested
action. No partial server state is left running.

**NFR-5. Build system.**
Swift Package Manager only. No Xcode project file required (though one
may be generated for IDE convenience). No Xcode-only dependencies.
The binary builds on any Mac with Xcode command-line tools and Swift 5.9+.

**NFR-6. Code signing.**
The release binary is signed with a Developer ID certificate for macOS
Gatekeeper approval. First version is not notarized (notarization
requires an Apple Developer Program subscription and adds review
latency). Contributors may need to right-click -> Open on first launch,
or the operator provides a `xattr -d com.apple.quarantine` instruction.

**NFR-7. Logging.**
All log output goes to stdout in structured JSON lines format by
default. Each log line includes: ISO 8601 timestamp, log level, message,
and structured fields (request_id, model, latency_ms, etc.). A `text`
format option is available for human readability during development.
Log level is configurable via `--log-level` (default: `info`). The
binary never logs prompt content or response content at `info` level
(privacy default). `debug` level may log truncated previews. If
`log_file` is set in config, logs are also appended to that file.

**NFR-8. No network calls on startup except coordinator.**
The binary does not phone home, check for updates, or make any outbound
HTTP requests at startup. The only outbound connection is the optional
coordinator WebSocket. The tokenizer config for stop-token derivation
must be bundled with the model files locally (it is — HuggingFace
model repos include `tokenizer_config.json`).

---

## 6. Interface contracts

### 6.0. Global HTTP behavior

**Unknown paths:** Any request to a path not defined below returns
HTTP 404:
```json
{"error":{"message":"Not found","type":"invalid_request_error","code":"path_not_found"}}
```

**Wrong method:** A request with an unsupported HTTP method returns
HTTP 405 with an `Allow` header listing the supported methods.

**Malformed JSON body:** If the request body of a POST is not valid
JSON, return HTTP 400:
```json
{"error":{"message":"Invalid JSON in request body","type":"invalid_request_error","code":"invalid_json"}}
```

**Streaming errors after headers sent:** If an error occurs after the
SSE response headers have been sent (e.g., inference engine failure
mid-stream), emit a final SSE event with the error, then `[DONE]`:
```
data: {"error":{"message":"Inference engine error","type":"server_error","code":"internal_error"}}

data: [DONE]

```
Do not change the HTTP status code mid-stream.

### 6.0.1. Provider-local stateless APIs

**SPEC-001-R009 — Local Responses, Messages and client authorization.** The provider's
loopback HTTP listener MUST support `POST /v1/responses` as a stateless adapter
onto its existing Chat Completions inference path. It MUST remain bound to
loopback. Its authorization policy is trust in local OS processes that can
connect to the listener: it has no bearer authentication, does not validate or
forward a supplied bearer token, and MUST NOT claim per-user isolation. This is
not SPEC-045's authenticated local buyer proxy. Browser fetch metadata identifying cross-site access and nonlocal or malformed
Origin values (including `null`) MUST be rejected before dispatch. The existing
local-origin policy permits HTTP(S) origins with host `localhost`, `127.0.0.1`
or `::1`, regardless of port; it is not per-origin authentication. The listener
MUST NOT grant permissive CORS access.

Requests MUST supply the full input. `store:false` (also the effective default)
MUST never create retained response state. The supported text, function-tool,
structured-output and streaming subset MUST translate using gateway-compatible
Responses semantics. Unsupported parameters and media MUST fail explicitly
before generation. Nonempty `previous_response_id`, retained responses,
conversation state, background execution and automatic truncation are unsupported.
Retrieval, deletion and cancellation by response ID are out of scope and MUST
NOT create or consult a response store. Generated response IDs identify only the
current reply. Function calls and results in full-input history MUST retain
pairing; structured output MUST use the existing validator and model capability
checks rather than claim support from parsing a request alone.

Streaming MUST preserve ordered Responses event types, function-call argument
deltas, output indices and monotonic sequence numbers. A late inference or
transport failure MUST terminate as failure, never `response.completed`;
length-limited output MUST be incomplete. Client disconnect MUST cancel the
underlying runtime request through the existing request handle. Local Responses,
local Chat Completions and network requests MUST share existing runtime admission,
capacity, cancellation and cleanup ownership; no independent engine or weight
copy is permitted. Local requests are admitted to that shared capacity only under
SPEC-001-R011: they are not billable, not counted as served work, and lower
priority than network buyers. Model/status discovery MUST advertise the exact supported
local endpoints and model-dependent utilities without implying remote endpoint
or runtime capabilities. `GET /v1/capabilities` MUST expose a `responses` object with `endpoint`,
`stateless:true`, `store:false`, `stream:true`, `retained_responses:false`,
`available`, `model`, `model_hash`, `generation`, `tool_choice_modes`,
`text_formats`, `upstream_text_formats` and `structured_output_enforcement`.
Each model-dependent capability object MUST carry its own runtime-owned identity
snapshot; clients MUST NOT combine capability fields from separately sampled
model generations. Tool-choice modes MUST reflect the selected model/runtime's
existing tool-selection policy.

For native `mlx_cache`, `text_formats` is `["text", "json_object", "json_schema"]`,
`upstream_text_formats` is empty, and enforcement is
`json_object_and_strict_json_schema_validated`. This names JSON-object and
**strict** JSON-schema validation; accepting a non-strict schema does not promise
schema-constrained output. For external runtimes, `text_formats` is `["text"]`,
`upstream_text_formats` is `["json_object", "json_schema"]`, and enforcement is
`upstream_dependent`: forwarding a format is not provider validation or a claim
that the external runtime enforces it. When unavailable, identity is null, all
three capability lists are empty, and enforcement is `unavailable`.

Shared Go/Swift contract fixtures MUST cover accepted inputs, unsupported
controls, function tools, structured output, streaming and terminal errors.

The listener MUST also support `POST /v1/messages` as a stateless Anthropic
Messages adapter onto that same Chat Completions path; other methods MUST return
405 with `Allow: POST`. It follows the same local-process trust and browser-origin
policy above. A supplied Anthropic authentication token is not authentication or
billing authority and MUST NOT be forwarded. The caller MUST send exactly one
`X-MacProvider-Origin: local-app` to receive SPEC-001-R011 local-work treatment;
setting `ANTHROPIC_BASE_URL` alone does not establish local classification.

Messages translation MUST preserve supported system text blocks, assistant
`tool_use` and user `tool_result` history with call/result pairing, declared tools
and tool choice, `max_tokens`, and `stop_sequences`. `thinking` maps to the
SPEC-018 reasoning effort: disabled to `none`, enabled/adaptive to `medium`, and
an enabled budget of at least 16,384 tokens to `high`. Unsupported controls and
media MUST fail explicitly before generation, never disappear silently.
Nonstreaming replies MUST use Anthropic message content blocks, usage and stop
reasons. Streaming MUST emit ordered `message_start`, `content_block_start`,
`content_block_delta`, `content_block_stop`, `message_delta` and `message_stop`
events, including tool argument deltas and requested thinking. Translation MUST
follow the gateway Messages semantics for the supported subset. Errors MUST use
Anthropic `type:"error"` envelopes; after stream headers, failures MUST emit an
`error` event and MUST NOT report a successful message terminal. This includes
`local_preempted`, retaining its retryable code so the client can end the turn.
Client Stop/disconnect MUST cancel the existing underlying runtime request.

`GET /v1/status` MUST advertise `local_anthropic_messages_v1` when this adapter
is present. `GET /v1/capabilities` MUST expose a `messages` object naming
`endpoint:"/v1/messages"`, `stateless:true` and `stream:true`, with availability
and model identity drawn from a runtime-owned snapshot. Endpoint support MUST
NOT imply that the loaded model is tool-qualified or that Claude Code has passed
an actual multi-turn coding session. Messages local work MUST share the existing
capacity, preemption and unbilled counters; it MUST NOT create a second engine,
settlement receipt or earnings. Tests MUST cover request/response translation,
tool round trips, thinking, stream termination and Anthropic-shaped errors.
Actual Claude Code multi-turn tools, streaming, Stop and customer preemption on
the designated lab Mac remain separate acceptance gates.

The listener MUST additionally expose `POST /v1/images/generations` under
SPEC-001-R014. This endpoint requires SPEC-001-R011's explicit local-app
classification; unmarked and coordinator-origin requests MUST be rejected
before download, admission or model loading. Images MUST NOT be accepted
through coordinator forwarding, relay frames or the gateway. Local capability
discovery MUST keep image generation distinct from language-model or remote
buyer capabilities.

**SPEC-001-R014 — Local image generation and creative hold.** The loopback
listener MUST accept `POST /v1/images/generations` only from a loopback peer
with exactly one `X-MacProvider-Origin: local-app` header and no settlement
metadata. Missing, duplicate, conflicting or coordinator-origin headers MUST
be rejected. Other HTTP methods MUST return 405 with `Allow: POST`. The
request MUST contain a nonempty `prompt` of at most 4,000 Unicode characters
(after rejecting whitespace-only input), `size` equal to
`512x512` or `1024x1024` (default `512x512`), integer `steps` in 1–4
(default 4), optional unsigned 64-bit integer `seed`, `n:1` and
`response_format:"b64_json"` (the latter two MAY be omitted to use those
fixed defaults); malformed and unsupported values MUST
fail explicitly before work starts. Success MUST be the OpenAI images shape
`{"created":<unix-seconds>,"data":[{"b64_json":<PNG-base64>}]}`. One generation
may run at a time; another generation MUST receive HTTP 429 with a clear busy
message. Cancellation MUST abort download/generation and start restoration;
an explicit local-app-only cancel endpoint MAY provide this alongside client
disconnect cancellation.

The only supported preset is `sdxlTurbo`. The implementation MUST vendor the
MIT-licensed StableDiffusion sources from `ml-explore/mlx-swift-examples` tag
`2.29.1`, preserve their license and list them in the shipped third-party
notices. It MUST compile with the existing pinned MLX dependency graph without
adding a package dependency. Weights MUST come from `stabilityai/sdxl-turbo`
fp16 variant files at one immutable revision with a SHA-256 manifest per file.
First-use downloads MUST use provider model storage, report bytes/progress,
support resume and verify files before loading; a hash mismatch MUST fail and
MUST NOT load the unverified file. Tests MUST use a fake backend and MUST NOT
load real weights.

Physical RAM at most 16 GiB MUST select quantized mode. `1024x1024` MUST be
refused below 32 GiB physical RAM with a clear reason. The memory decision MUST
compare currently free unified memory, after the loaded language model, with
the selected preset peak plus a 1.5 GB margin. The measured peaks are 7.4 GB
for quantized 512 px, 10.2 GB for fp16 512 px and 13.3 GB for fp16 1024 px.
Insufficient physical memory for the image workload and margin MUST produce
an unavailable reason rather than an attempted load.

If the free-memory comparison fails, the provider MUST enter a local creative
hold: stop admitting customer work with the operator-pause admission
mechanism, let in-flight work finish within a bounded wait, unload the
language model, then load the image model and generate. Drain timeout MUST
fail safely and restore admission without unloading an in-use model. The
image model MUST stay warm for 120 seconds after the last completed image;
then it MUST unload, reload the prior language model through the existing
warm-swap/load path and release the creative hold. Failure or cancellation at
any stage MUST initiate that restoration immediately. Customer admission MUST
never remain paused because a creative operation failed, and an independent
operator pause MUST remain authoritative. With sufficient free memory, image
generation need not unload the language model or hold customer admission.

Local status MUST advertise `local_image_generation_v1` in
`local_status_contract.capabilities` and expose a `local_image_generation`
object with `state`, `progress` (0–1), `downloaded_bytes`, `total_bytes`,
`available`, `unavailable_reason` and `physical_memory_bytes`. Its state is
`idle`, `downloading` (with progress and total download size),
`holding_customers`, `generating`, `warm` or `restoring`, plus enough physical
memory/availability information for the app to gate size and explain refusal.
This capability MUST NOT be advertised as coordinator or buyer capability.
Images MUST NOT increment customer request, token, heartbeat, billing,
settlement or earnings figures. Fake-backend tests MUST cover request and
origin validation, coordinator rejection, memory decisions across RAM/model
sizes, the complete hold/warm/restore sequence, failure and cancellation
restoration, single flight, status and manifest verification. Real-weights
lab acceptance remains a separate pending gate.

**SPEC-001-R015 — Decode progress for held output.** While a streaming
request generates tokens into output the provider holds back (a tool call held
until it is complete, or structured-output content held until it validates),
the provider MUST send `inference_response_progress` (§6.6) at most once per
second. The first held step starts the clock and any buyer-visible chunk
restarts it, so a hold shorter than one second sends none. The frame carries
only `type` and `request_id`: no `seq`, no output bytes, no usage. It is not a
chunk. It never changes `chunks_sent`, the SPEC-015 delivered-prefix or
receipt binding, or SPEC-041 relay-blind digests. It is sent in plaintext on
every session, Tier-2 included, since it carries no content; privacy-class and
relay-blind requests do not send it. The held output itself is unchanged: the
call is still emitted whole, canonical and capped (SPEC-018), and a direct HTTP
stream writes nothing for it.

The coordinator MUST accept the frame only for a streaming request active on
the sending session and drop it otherwise without closing the session. For a
caller that sent `X-MacProvider-Decode-Progress: 1` on an incremental stream,
it writes one SSE comment line `: macprovider-decode-progress` between whole
events, after headers commit and before `[DONE]`, at most once per second,
outside delivered-output accounting. It writes nothing for any other caller or
streaming mode. The gateway consumes the line under SPEC-006-R026.

**SPEC-001-R010 — Exact loaded-model token utilities.** `POST /v1/tokenize`,
`POST /v1/detokenize` and `POST /v1/apply-template` MUST use the tokenizer/template of the
selected loaded model. Each operation MUST bind lookup, execution and result to
one loaded-model generation across warm swaps; it MUST never resolve a tokenizer
and later use a replacement generation's template or identity. These operations
MUST use existing runtime ownership without loading another engine or weights.
Runtimes lacking exact tokenizer or template access MUST reject the utility
explicitly; byte estimates, guessed templates and remote completion probes MUST
NOT substitute for exact access. Model discovery MUST indicate this distinction.

Requests MUST require `model` plus exactly `text` (tokenize), `tokens`
(detokenize), or `messages` (apply-template); duplicate or unsupported keys MUST
fail. The body limit is 65,536 bytes, input/output token limit 16,384, output
text limit 262,144 UTF-8 bytes, and template message limit 1–128. Bounds MUST
be checked before unbounded work or response buffering. Tokenize adds no special
tokens; detokenize preserves special tokens. Apply-template returns exact
template token IDs and their decoded text. Successful results identify `model`
and `generation` (and `model_hash` when available). `GET /v1/capabilities` MUST
advertise these bounds, endpoints, local-client authorization policy, stateless
Responses scope and utility availability for the current loaded model. The
`token_utilities` object MUST carry its own `model`, `model_hash` and `generation`
snapshot, `supported`, available `endpoints`, and the four numeric limits
`max_input_bytes`, `max_tokens`, `max_output_bytes`, `max_messages`. Detokenize
MUST reject malformed, negative and out-of-Int32-range token IDs. Apply-template MUST validate the supported message shape and reject
unsupported media or controls. Errors MUST be explicit OpenAI-shaped errors, and
utility work MUST remain bounded under simultaneous generation and warm swaps.
Unsupported exact access is HTTP 501 `token_utilities_unsupported`; unsupported
templates are HTTP 422 `chat_template_unsupported`; invalid utility requests are
HTTP 400 `invalid_token_utility_request`; bound violations are HTTP 413
`token_utility_limit_exceeded`.
No utility result is billing, settlement, trust-tier or hardware acceptance
evidence. Studio hardware acceptance and approved released-provider acceptance
remain pending until independently recorded; fixtures alone MUST NOT promote
these requirements to live conformance.

**SPEC-001-R011 — Local use is unbilled, uncounted and yields to buyers.**
A request on the loopback listener is *local* only when the peer is loopback
and it carries exactly one `X-MacProvider-Origin: local-app` and neither
`X-MacProvider-Origin: coordinator` nor an `X-MacProvider-Settlement-Metadata`
header (parsable or not). Every other request, including coordinator canary
and warmup probes, observe-mode dispatches and unmarked loopback clients, is
*network* work. The coordinator sends `X-MacProvider-Origin: coordinator` on
every HTTP-direct dispatch (buyer requests with or without settlement
metadata, canary probes and warmup gates). SPEC-001-R010 token utilities are
always local. WebSocket relay requests are always network. Under the
SPEC-001-R009 local-process trust policy this is a classification, not an
authentication boundary.

SPEC-001-R014 image generation is local work subject to the same origin and
accounting boundary. Its memory-driven local creative hold is the explicit
exception to ordinary local language work yielding to buyers: it uses the
operator-pause admission fence, lets admitted customer work drain within a
bounded wait, and restores customer serving when the image residency ends.
It MUST NOT overwrite a pre-existing operator pause or clear a pause requested
during creative work. Images have no coordinator dispatch or settlement path.

*Accounting.* Local work MUST NOT be counted in the heartbeat
`requests_served_since_last`, latency, throughput, `slots_free`, request,
token or error totals, persisted request statistics, or any coordinator frame.
It MUST NOT produce a v0.4 settlement receipt, and it earns nothing. A
SPEC-015 v0.3 provenance receipt on a local response is unchanged; it carries
no coordinator settlement binding, cannot be settled, and is not billing,
earnings or served-work evidence. Receipt-audit and KV-cache request log
lines for local requests carry a `local:`-prefixed `request_id`. A local request without `X-Request-ID` runs under a provider-generated request id; a network request without one gets none. `GET /v1/status` MUST report local work only under a
separate `local_usage` object with `billable:false`, `heartbeat_counted:false`,
`priority:"customers_first"`, `requests_in_flight`, `requests_total`,
`requests_completed`, `requests_failed`, `requests_preempted`,
`requests_cancelled`, `requests_declined`, `prompt_tokens_total`, `completion_tokens_total`,
`reserved_buyer_slots`, `preemption_window_ms` and `queue_wait_ms`. Every
admitted local request ends in exactly one of completed (including a
successful token utility), failed, preempted or cancelled, which sum to
`requests_total`; `requests_declined` counts every request never admitted
(queue full or timed out, unavailable, or cancelled while waiting).
`reserved_buyer_slots` is the effective reservation (0 while paused). These
counters cover the current process only. The local-status capability
`local_chat_priority_v1` and a `local_priority` object in
`GET /v1/capabilities` advertise this policy.

*Priority.* Paying network buyers always win, on the serial and the
continuous-batching path alike, because admission happens before either
engine path:

1. With *S* served slots and *S* > 1, local work MUST NOT hold more than
   *S* − *R* slots, where *R* is the buyer reservation
   (`local_reserved_buyer_slots`, default 1, capped at *S* − 1). Local work
   MUST also not take a slot that network work holds. With *S* = 1, *R* = 0.
2. Local work that does not fit MUST wait behind network work and MUST NOT
   delay a network request's admission. It is admitted before it registers any
   runtime state, so a waiting local request holds no runtime capacity. At
   most 16 local requests wait at once; another, or one still waiting after
   30 seconds, MUST fail with HTTP 503 `local_preempted` (`retryable:true`)
   without running.
3. When a network request is admitted while network plus local work would
   exceed *S*, the provider MUST preempt the most recently admitted local
   requests, one per excess slot, no later than the preemption window
   (`local_preemption_window_ms`, default 0, at most 2,000 ms) after that
   admission. With a nonzero window the provider MUST re-check at the window's
   end and preempt only if network work still needs the slot, choosing the
   newest local request whose window has ended or is pending. Preemption
   cancels the local request through the existing cancellation path (the
   request's cancellation predicate and task), which is checked while waiting
   for the inference gate, before and after prompt preparation, between serial
   prefill chunks of a local request, and at every decode step; the slot is released at the next such point. A local client still
   connected receives HTTP 503 `local_preempted`; a stream that already
   started receives the same error as a terminal SSE event followed by
   `[DONE]` and never a success terminal. A local request whose generation
   already completed when preemption takes effect completes normally.
4. An operator pause fences network work only: its drain waits for network
   work and leaves local work running, and while paused local work MAY use
   every slot (*R* = 0). A paused native MLX provider MAY release its model
   weights once no work is in flight (#2772); while released, a new local
   request first reloads the same verified model and is then admitted, and
   status reports `model_released_for_operator_pause=true` with
   `model_loaded=true`. A draining
   provider or one with no loaded model (other than one released for an
   operator pause) MUST reject new local work with the same 503
   `provider_paused` a buyer gets.
   A coordinator-initiated drain leaves admitted local work running. A runtime
   (warm-swap) drain preempts admitted local work. Process-exit
   and update drains MUST preempt admitted local work, settle queued local
   requests with 503 `provider_paused`, wait for both, and keep local admission
   closed until the drain times out or the provider publishes ready again.
5. Internal work that yields to network requests (idle prewarm, the
   continuous-batching self-check) MUST also yield to local work, without
   counting local work in any buyer-facing figure. The bounded SPEC-038
   self-check admission hold fences new local work, including queued requests
   and token utilities, with HTTP 503 `continuous_batching_stream_backpressure`
   and the hold's `Retry-After` guidance. The hold preempts admitted local work
   when it begins and drains it before running the check; drain timeout
   reopens admission without running the check. A drain timeout during which
   no network request was in flight is reported as `local_drain_timeout` and
   does not escalate the next hold's drain bound. A pause ends the hold under SPEC-038,
   after which the operator's ordinary local-use permission remains intact.
6. A local request is never native-MTP eligible. A network request's
   native-MTP active-row count excludes local rows. While a network request
   runs or is queued for native MTP on continuous batching, or is short of
   memory or KV blocks, local rows MUST wait: they hold no decode row, no KV
   blocks (a retained conversation prefix included) and no shared-memory
   charge, and they do not count against the network queue limit. A waiting
   local request MUST continue by itself, without losing or repeating a token,
   once no network request is queued and the need has been gone for a short
   calm period. A drain skips the calm period. While it waits, its stream
   carries a keepalive comment and an empty content delta at the keepalive
   interval, so clients keep it open; this stops when the scheduler makes no
   progress. A local request that runs outside the scheduler cannot wait; the
   provider preempts it when a network request is, or already was, admitted
   native.
   While more than one slot is served and the provider is not operator-paused,
   at most one local request is admitted at a time.
7. Network direct-HTTP requests keep the pre-R011 order: handle acquisition
   (with warm-swap snapshot semantics) precedes provider admission. Only local
   requests are admitted before handle acquisition and observe the actual swap
   state.

Contract tests MUST cover counter separation including the heartbeat,
reservation, queueing, preemption and the preemption window on serial-shaped
and continuous-batching-shaped admission, a local row that waits for a
native-MTP network row and continues, and the 503 `local_preempted`
semantics. Fixtures alone MUST NOT promote this requirement to live
conformance.

### 6.1. GET /v1/models

**Request:** No body. No required headers.

**Response (200):**
```json
{
  "object": "list",
  "data": [
    {
      "id": "mlx-community/Qwen2.5-7B-Instruct-4bit",
      "object": "model",
      "created": 1716768000,
      "owned_by": "macprovider"
    }
  ]
}
```

`created` is the binary's start time as a Unix timestamp. `id` is the
model's HuggingFace identifier as passed in config. `owned_by` is
always `"macprovider"`.

The `id` field returned by `/v1/models` MUST be emitted with
unescaped forward-slash characters (`/`). Producers MUST set their JSON
encoder to suppress the legal-but-cosmetic `\/` escape — for Swift
`JSONEncoder`, this means
`outputFormatting.formUnion(.withoutEscapingSlashes)`.

Consumers MUST tolerate the escaped form `\/` for backward compatibility
with pre-v1.2.4 phase3-binaries (the v1.2.0..v1.2.2 series may emit
either form depending on encoder defaults). RFC 8259 § 7 permits both,
so consumer tolerance is required by spec.

The producer-side MUST applies to v1.2.4 and later. v1.2.3 binary
happens to already comply but was not specifically required to; this
clause catches the spec up to v1.2.3's behavior and locks it for
v1.2.4+.

Example legacy response (with `\/`), which consumers MUST still tolerate:

```json
{
  "object": "list",
  "data": [
    {
      "id": "mlx-community\/Llama-3.2-3B-Instruct-4bit",
      "object": "model",
      "owned_by": "macprovider",
      "created": 0
    }
  ]
}
```

**Response (503):** Returned if model is not loaded.
```json
{
  "error": {
    "message": "Model not loaded",
    "type": "server_error",
    "code": "model_not_loaded"
  }
}
```

### 6.2. POST /v1/chat/completions

#### Request schema

**Required fields:**

| Field | Type | Constraint |
|---|---|---|
| `model` | string | Must match the loaded model's id using ASCII case-insensitive comparison. Mismatch returns 404. |
| `messages` | array | Non-empty array of message objects. |

**Optional fields:**

| Field | Type | Default | Constraint |
|---|---|---|---|
| `max_tokens` | int | Remaining context capacity | Must be > 0 |
| `temperature` | float | 1.0 | 0.0 to 2.0 |
| `top_p` | float | 1.0 | 0.0 to 1.0 |
| `n` | int | 1 | MUST be 1. Values > 1 rejected with 400 (single-tenant). |
| `stream` | bool | false | |
| `stream_options` | object | null | `{include_usage: bool}`. Per FR-7, binary always emits the usage chunk when `stream=true`; a client-provided `include_usage=false` is silently ignored (not an error). Documented to remove ambiguity for buyers expecting strict opt-out semantics. |
| `stop` | string or array | null | Max 4 stop sequences. |
| `presence_penalty` | float | 0.0 | MUST be omitted or `0.0`. Valid non-zero values within the legacy `-2.0` to `2.0` range are rejected with HTTP 400 `unsupported_sampling_penalty` and `param: "presence_penalty"` until the native MLX runtime applies the penalty in every serving path; malformed or out-of-range values remain `invalid_request`. Relay-blind providers reject the same non-zero plaintext after decrypting the envelope but before generation or billing. |
| `frequency_penalty` | float | 0.0 | MUST be omitted or `0.0`. Valid non-zero values within the legacy `-2.0` to `2.0` range are rejected with HTTP 400 `unsupported_sampling_penalty` and `param: "frequency_penalty"` until the native MLX runtime applies the penalty in every serving path; malformed or out-of-range values remain `invalid_request`. Relay-blind providers reject the same non-zero plaintext after decrypting the envelope but before generation or billing. |
| `seed` | int | null | Passed to MLX for deterministic decoding if supported. |
| `user` | string | null | Logged at DEBUG level for diagnostics only. |
| `response_format` | object | `{type:"text"}` | `type` is `"text"` or `"json_object"`. `"json_object"` engages MLX structured-decoding hint if available. Any other value rejected with 400. |
| `tools` | array | null | Parsed and validated syntactically (see below). |
| `tool_choice` | string or object | null | Parsed, not acted upon in Tier 1. |

Unknown top-level fields are silently ignored (forward-compatible) and
logged at DEBUG level.

The `model` field in `/v1/chat/completions` requests and the `id`
field returned by `/v1/models` are compared case-insensitively in
ASCII by the provider. A request for `Mlx-Community/Llama-...` against
a provider hosting `mlx-community/Llama-...` MUST be served, not
404'd. This matches `mlx_lm.server` behavior and mirrors the existing
case-insensitivity of HTTP header field names (RFC 9110 § 5.1).
Non-ASCII code points in model identifiers are out of scope; provider
behavior with such identifiers is undefined.

#### Per-message validation

Each entry in `messages` must satisfy:

| Role | Required fields | Rules |
|---|---|---|
| `"system"` | `content` (string) | Must be non-empty string. |
| `"user"` | `content` (string) | Text-only content must be non-empty. The bounded native image profile and ordered user content in SPEC-006-R022 are the only native media exception. |
| `"assistant"` | `content` (string) or `tool_calls` (array) | At least one must be present and non-null. `content` may be null if `tool_calls` is present. Both null/absent -> 400. |
| `"tool"` | `tool_call_id` (string), `content` (string) | Both required. |

Any other `role` value is rejected with 400.

#### Tool-call validation

**`tools` array** (top-level request field): Each tool object must have
`type: "function"` and a `function` object with `name` (string) and
`parameters` (valid JSON Schema object). If any tool is malformed,
reject with 400:
```json
{"error":{"message":"Invalid tools[0]: missing function.name","type":"invalid_request_error","code":"invalid_tools"}}
```

**`tool_calls` in assistant messages** (message history): Each entry
must have `id` (string), `type: "function"`, and `function` with `name`
(string) and `arguments` (string containing valid JSON). If `arguments`
is not valid JSON, reject with 400.

The binary validates tool shapes syntactically but does not execute
tool calls in Tier 1.

#### Validation order

The request handler processes validation in this sequence. The first
failure short-circuits:

| Step | Check | Failure response |
|---|---|---|
| 1 | JSON parse | 400 `invalid_json` |
| 2 | Required fields present (`messages` non-empty) | 400 `invalid_request` |
| 3 | Field types and ranges (temperature, top_p, n, etc.) | 400 `invalid_request` |
| 4 | Per-message role and content validation | 400 `invalid_request` |
| 5 | Tool/tool_call shape validation (if present) | 400 `invalid_tools` |
| 6 | Model match (`model` field vs loaded model, ASCII case-insensitive) | 404 `model_not_found` |
| 7 | Stage 1 pre-flight (envelope bytes) | 413 `context_length_exceeded` |
| 8 | Stage 2 pre-flight (token count) | 413 `context_length_exceeded` |
| 9 | Semaphore admission (FR-11) | *blocks* on a permit — **no** failure response; the ≤ v1.6 `429 rate_limit_exceeded` was never shipped |

#### Non-streaming response (200)

```json
{
  "id": "chatcmpl-abc123",
  "object": "chat.completion",
  "created": 1716768000,
  "model": "mlx-community/Qwen2.5-7B-Instruct-4bit",
  "choices": [
    {
      "index": 0,
      "message": {
        "role": "assistant",
        "content": "Hello! How can I help you today?"
      },
      "finish_reason": "stop"
    }
  ],
  "usage": {
    "prompt_tokens": 25,
    "completion_tokens": 9,
    "total_tokens": 34
  }
}
```

`id` is a unique identifier per request (format: `chatcmpl-{uuid-hex}`).
`finish_reason` is `"stop"` (natural end or stop token hit) or `"length"`
(max_tokens reached).

The provider's usage object (non-streaming body and streaming usage chunk)
also carries additive vendor fields. They do not change billing or OpenAI
compatibility. Each timing field is an integer in milliseconds, or JSON
`null` when the instant was not reached.

| Field | Meaning |
|---|---|
| `macprovider_queue_ms` | Provider admission to leaving the queue (prefill or cache restore begins; for continuous batching, the scheduler admits the row). |
| `macprovider_first_token_ms` | Provider admission to the first sampled token of any channel. A continuous-batching waiter that attached to a row already in flight counts its first replayed delivery. |
| `macprovider_first_answer_ms` | Provider admission to the first content or tool-call delta emitted to the buyer after output filtering. A non-streaming response emits it when the whole body is ready. |
| `macprovider_decode_ms` | First sampled token to the last sampled token. |
| `macprovider_generation_ms` | Wall time the autotune throughput probe divides decoded tokens by. Its window differs by path: serial streaming measures the first decoded token of any channel to the generate result; continuous batching, native MTP and a shard group measure the whole runtime call, queue and prefill included; serial non-streaming and the draft-model speculative stream report `null`. A tool-choice stream that holds output reports what its non-streaming run reports. |

The four timeline fields have the same meaning on serial, continuous-batching,
native-MTP and shard-group paths; a shard group uses the head node's clock.
The usage object carries no row counts, serving-path name or MTP counters.

The usage object the provider sends through the coordinator relay (the
response body or final streaming usage chunk, and the `inference_response_end`
frame) carries the same four timeline fields with the same meaning, also when
the usage is unattested and its token counts are omitted. It does not carry
`macprovider_generation_ms` or `macprovider_generated_completion_tokens`,
which serve the autotune probe on the direct endpoint only. Billing reads only
the token-count keys; the privacy-class response builds its own closed usage
object and carries none of these fields.

#### Error responses

| Status | Condition | Error code |
|---|---|---|
| 400 | Missing/invalid fields, malformed tools, n>1 | `invalid_request` or `invalid_tools` |
| 404 | `model` field doesn't match loaded model | `model_not_found` |
| 413 | Prompt exceeds context capacity (FR-8) | `context_length_exceeded` |
| ~~429~~ | ~~Request queue full~~ — **not shipped (v1.7)**: the HTTP path blocks on the FR-11 semaphore rather than returning 429; `rate_limit_exceeded` is unused on the inference path. The WS-tunneled path signals capacity via `error_queue_full` (FR-27), not an HTTP status. | ~~`rate_limit_exceeded`~~ |
| 503 | Model not loaded or draining | `model_not_loaded` |

All error responses use the OpenAI error envelope:
```json
{"error":{"message":"...","type":"...","param":null,"code":"..."}}
```

Note: HTTP 500 is not an expected response. Internal inference errors
are caught and returned as structured errors (400 for input issues,
503 for model issues). If a 500 escapes, it indicates a bug in the
binary. See AC-2.

#### v1.3 provider CLI additions (serve + models)

The `macprovider-cli` top-level subcommand inventory gains `models` as
the sixth subcommand alongside the existing `serve`, `status`,
`self-test`, `update`, and `uninstall` commands. The `models`
subcommand has actions `models list`, `models switch <model-id>
[--force]`, `models status`, and (v1.4) `models browse` —
see §6.13 for the v1.4 fit guard and §6.14 for `browse`.

**v1.4 amendment to `--force` semantics on `models switch`:** v1.3's
"suppresses ONLY the CLI-side cooldown soft guard" prose is superseded.
`--force` now bypasses BOTH the SPEC-011 v0.5 R-3.1.3 cooldown soft
guard AND the v1.4 §6.13 fit guard (wontFit hard-block, tight warning,
and unknown-on-HF-shape fail-closed override). It still does NOT bypass
`SupportedModels.validate` (catalog membership) or the server-side
concurrency rejection (an in-flight load returns `loadingInProgress`
per SPEC-011 v0.5 R-3.1.x).

The `serve` command gains the following additive flags:

- `--supported-models <ids>` — comma-separated list of HuggingFace
  model IDs or local paths per SPEC-010 v1.5 R-3.6.1. Resolution
  priority is CLI > ENV (`MACPROVIDER_SUPPORTED_MODELS`) > config key
  `supported_models: [string]`. Default unset. When unset after
  resolution, the binary MUST send `supported_models: [model_id]`
  (single-entry) on the v2 `auth_request` initial-stage frame per
  SPEC-010 v1.5 R-3.6.2 and AC-19. This single-entry default is the
  L-1 baseline: it does not change observable routing or `/v1/status`
  shape relative to a pre-SPEC-010 binary per SPEC-010 v1.5 §4.1
  back-compat analysis. Local pre-flight per SPEC-010 v1.5 R-3.6.3
  validates `model_id ∈ supported_models` (case-folded), array length
  <= 64, and each entry <= 256 UTF-8 bytes. Validation failures exit
  code 2 with specific stderr per SPEC-010 v1.5 R-3.6.3 / R-3.1.9.
- `--publish-supported-models <bool>` — opt-in flag per SPEC-010
  v1.5 R-3.6.4. Default `false`. Resolution priority is CLI > ENV
  (`MACPROVIDER_PUBLISH_SUPPORTED_MODELS`) > config key
  `publish_supported_models: bool`, mirroring `--supported-models` per
  SPEC-010 v1.5 AC-10. When `true`, populates
  `publishes_supported_models: true` on the v2 `auth_request`
  initial-stage frame per SPEC-010 v1.5 R-3.1.6 and AC-21. When
  `false` (default), the field is omitted from the wire per SPEC-010
  v1.5 AC-21 unless a future locked SPEC-010 revision requires
  explicit `false` emission.
- `--enable-warm-swap` — opt-in gate per SPEC-011 v0.5 R-3.1.0.
  Boolean: presence enables; explicit `=true` / `=false` are supported.
  Default DISABLED. When disabled, the binary MUST NOT host the §6.8 state
  machine (legacy synchronous load path remains), MUST NOT accept/emit the
  warm-swap control frames, and MUST NOT emit `loading` or
  `model_hash` heartbeat fields. This preserves the SPEC-011 v0.5 L-1
  byte-identical default for the **warm-swap** surface. **Reconciled v1.7:**
  disabling warm-swap alone does **not** guarantee the control socket is
  absent — receipt rotation independently opens it (R-6.9.1,
  `enableWarmSwap || receiptRotator != nil`); the socket is absent only when
  *neither* is enabled. This flag is exclusive to `serve`; it is not valid on
  `models <subcommand>`.
- `--swap-drain-timeout-seconds <N>` — drain budget per SPEC-011
  v0.5 §3.4 and R-3.9.1. Default `20`. Range `5 <= N <= 600` per
  SPEC-011 v0.5 R-3.9.1; out-of-range values cause `serve` to exit
  code 2 with stderr diagnostic at startup per R-3.9.1. Only
  meaningful when `--enable-warm-swap` is set.
- `--ctl-socket-path <path>` — override the macOS-native default per
  SPEC-011 v0.5 R-3.1.5. Default `$TMPDIR/macprovider-cli/ctl.sock`,
  resolved via `FileManager.default.temporaryDirectory`. Socket parent
  directory mode is `0700`; socket mode is `0600`. Meaningful whenever the
  control socket opens — i.e. when `--enable-warm-swap` **or** receipt rotation
  is enabled (R-6.9.1 reconciled v1.7), not warm-swap only.
- `--switch-state-path <path>` — override the cooldown state file per
  SPEC-011 v0.5 R-3.1.4. Default
  `$HOME/Library/Application Support/macprovider-cli/last-switch.ts`.

### 6.3. POST /v1/chat/completions (streaming)

**Request:** Same as 6.2, with `"stream": true`.

**Response:** `Content-Type: text/event-stream; charset=utf-8`

First chunk includes `delta.role`:
```
data: {"id":"chatcmpl-abc123","object":"chat.completion.chunk","created":1716768000,"model":"mlx-community/Qwen2.5-7B-Instruct-4bit","choices":[{"index":0,"delta":{"role":"assistant","content":""},"finish_reason":null}]}

```

Content chunks:
```
data: {"id":"chatcmpl-abc123","object":"chat.completion.chunk","created":1716768000,"model":"mlx-community/Qwen2.5-7B-Instruct-4bit","choices":[{"index":0,"delta":{"content":"Hello"},"finish_reason":null}]}

```

Final content chunk has `finish_reason`:
```
data: {"id":"chatcmpl-abc123","object":"chat.completion.chunk","created":1716768000,"model":"mlx-community/Qwen2.5-7B-Instruct-4bit","choices":[{"index":0,"delta":{},"finish_reason":"stop"}]}

```

Usage chunk (FR-7), immediately before `[DONE]`:
```
data: {"id":"chatcmpl-abc123","object":"chat.completion.chunk","created":1716768000,"model":"mlx-community/Qwen2.5-7B-Instruct-4bit","choices":[],"usage":{"prompt_tokens":25,"completion_tokens":9,"total_tokens":34}}

```

Terminator:
```
data: [DONE]

```

Each SSE event is followed by two newlines (`\n\n`). No comment lines.
No blank `data:` lines between events.

### 6.4. GET /v1/health

**Response (200 when healthy, 503 when degraded/unavailable):**
```json
{
  "status": "ready",
  "model": "mlx-community/Qwen2.5-7B-Instruct-4bit",
  "model_loaded": true,
  "uptime_s": 3600,
  "requests_total": 142,
  "requests_in_flight": 1,
  "requests_queued": 0,
  "errors_total": 3,
  "memory_rss_mb": 4200,
  "capacity": {
    "ram_gb": 16,
    "ram_tier": "16GB",
    "max_context_tokens": 50000,
    "max_concurrency": 1,
    "throughput_tps_estimate": 19.8
  }
}
```

Same JSON body shape at both 200 and 503. The `status` field
distinguishes the state.

### 6.5. Coordinator WebSocket envelope

All messages are JSON. Direction indicated as C->P (coordinator to
provider) or P->C (provider to coordinator).

#### Native image capability extension (v1.9.36)

**SPEC-001-R008 — Native image implementation identity.** Provider `hello`,
v2 initial `auth_request`, and `heartbeat` frames MAY carry
`vision_runtime_capabilities`. Each entry binds `model_id`, `model_hash`,
`model_hash_algorithm`, `weights_manifest_sha256`, `processor_digest`,
`runtime`, `runtime_revision`, and `media_profile`. Values are strings; the
first profile is `qwen2vl-inline-v1` on `mlx_cache`. The runtime revision is
the full pinned MLX dependency revision. The processor digest binds the pinned
image processor; the model snapshot hash binds weights, tokenizer and template.
The provider MUST derive this assertion from the loaded and verified container
captured with the same runtime snapshot, never solely from the requested name.
Absent identity, a different artifact, a loopback runtime or an unloaded/swapping
container MUST NOT emit a vision entry. An omitted capability on heartbeat
withdraws prior eligibility. The extension does not authorize image dispatch
without the additional coordinator qualification in SPEC-006-R022.

This field is an additive exception to the legacy hello comparison in
AC-18.11. Omitting the new field when no vision tuple is loaded preserves old
text-provider frames. Receivers that do not implement R008 ignore it; a new
receiver MUST fail closed rather than infer capability from legacy metadata.
Native media on unsupported models, endpoints or combinations MUST fail before
processor preparation or generation, including mixed text/image input. The
complete prepared visual input stays with the request's captured generation.

#### Tool-selection capability extension (v1.9.35)

**SPEC-001-R007 — Tool-selection capability and failure wire shape.** Provider
`hello`, v2 initial `auth_request`, and `heartbeat` frames MAY carry
`tool_selection_capabilities`, an array of objects whose members are
`model_id` (string), `runtime` (string), `modes` (array of strings),
`validation` (string) and, since v1.9.44, the optional `schema_profiles`
(array of strings; `ordinary-parameters-v1` is the one defined value, owned by
SPEC-018-R006). The implemented enforcement method is
`validation:"schema-holdback-v1"`; its model/runtime/mode matrix and
validation behavior are owned by SPEC-018-R006. Mode vocabulary is `auto`,
`none`, `required`, `named`; `named` describes an object selection, not a
request string. A capability MUST bind the session's current loaded model and
runtime, and MUST NOT survive a heartbeat that omits it or a change to an
incompatible serving identity. Missing claims preserve legacy auto behavior
and MUST NOT enable a non-auto guarantee. Old receivers ignore this additive
field; new receivers MUST fail closed on absent, mismatched or unknown
capabilities for guaranteed-mode dispatch, per SPEC-006-R021. The field grants
no model admission, attestation, receipt or settlement authority.

On legacy `hello`, this field is an explicit additive exception to the current
frame comparison in AC-18.11. Removing only `tool_selection_capabilities` MUST
leave the pre-existing legacy fields and values unchanged; the extension MUST
NOT add warm-swap fields when warm swap is disabled. Its presence does not
authorize unrelated new keys or change the legacy handshake version.

An `inference_response_end` with generated-output tool-selection failure uses
`status:"tool_selection_validation_failed"` and `retryable:false`. It MUST
NOT be represented as `complete`, ordinary assistant prose, a successful
`tool_calls` finish, or a fabricated/repaired call. SPEC-018-R006 defines the
full holdback requirement; SPEC-006-R021 defines the corresponding buyer
failure. Request validation remains a pre-inference rejection and MUST NOT
be reclassified as this generated-output failure.

(v1.9.68) An auto tool_choice turn with no prose whose every tool call was
dropped (SPEC-018 §3.1.1) ends with `status:"tool_calls_dropped"`,
`retryable:false`, and `error` naming the dropped calls. The model ran the
turn, so the frame MUST carry the turn's `usage` (`prompt_tokens`,
`cached_prompt_tokens`, `completion_tokens`, `total_tokens`, and
`completion_tokens_details.reasoning_tokens` when reasoning was generated);
the coordinator bills it like a completed reply. Under settlement metadata
the frame MUST also carry the turn's v0.4 settlement `receipt`, built as for
a `complete` frame (`normal_done`, the frame's usage, the output the buyer
received; SPEC-018 §3.1.1), with `terminal_state_ts_unix_ms`,
`receipt_pending_deadline_seconds` and `late_receipt_settlement`. Required
and named selection keep `tool_selection_validation_failed`.

#### Handshake (P->C) — sent on WebSocket open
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
  "max_concurrency": 1,
  "throughput_tps_estimate": 19.8,
  "binary_version": "0.1.0",
  "attestation": null,
  "endpoint_url": null
}
```

**`provider_id` is normative and stable (v1.1.2 clarification).** It is
the operator-issued identifier that the coordinator looks up in its
static `config.providers[]` map (SPEC-002 v1.0.4 § 7.1, Finding F-2).
The same `provider_id` MUST be reused across reconnects, restarts, and
binary upgrades — it represents the persistent identity of this
provider in the trust pool, not the lifetime of the current process.

Concretely, the phase3-binary obtains `provider_id` from (in priority
order):
1. `--provider-id` CLI flag
2. `MACPROVIDER_PROVIDER_ID` environment variable
3. `provider_id` field in the YAML config file

If none are set, the binary generates a per-instance UUID as a fallback
suitable for development and local testing only. Production
coordinators will reject any unrecognized `provider_id` with WebSocket
close code **4002 `unknown_provider_id`** (per § 6.5 close codes and
SPEC-002 FR-P13), so dev-fallback UUIDs cannot connect to a production
pool without first being enumerated in the coordinator config.

`attestation` is `null` on the legacy `hello` frame and **stays `null`** in the
shipped binary (`CoordinatorClient.swift` always emits `attestation: null`
here). The originally-envisioned "Tier 2 populates it via the
`AttestationProvider` hook" never shipped; the shipped Tier-2 attestation rides
the v2 `auth_request` proof stage (`attestation_token`) owned by SPEC-008 (FR-14
reconciled v1.7), not this legacy field.

**`endpoint_url` determines inference routing mode (v1.2 addition).**
This field is OPTIONAL (may be absent or null). When present and
non-empty, it declares the provider's HTTPS endpoint for HTTP-
forwarding mode (same as SPEC-002 v1.0.4's static `config.providers[]`
endpoint_url, but now self-reported by the provider). When absent or
null, the provider operates in WS-tunneled mode and receives inference
traffic via § 6.6 messages over this WebSocket.

When `endpoint_url` is absent or null in hello, this is the provider-
side signal for WS-tunneled mode. The coordinator's final mode
determination uses BOTH the hello field AND the static
`config.providers[]` map; see SPEC-002 v1.1.1 § 3 for the complete
mode resolution rule. Existing v1.1.x binaries do not send
`endpoint_url`; the coordinator resolves their mode via the static
config map. Net: zero binary changes required for existing providers.

#### Handshake acknowledgement (C->P)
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

The coordinator may override the heartbeat interval.

**`tier` and `recommended_binary_version` (v1.2 addition).** Both
fields are OPTIONAL and informational.

`tier` is `"pinned"` or `"provisional"` (see SPEC-002 v1.1 § 7.5 for
admission tier semantics). The provider uses this for display purposes
(e.g., `malibu-cli status` output) and MUST NOT change its
inference behavior based on tier.

`recommended_binary_version` is a semver string. If the provider's
`binary_version` (from hello) is older than this value, the provider
SHOULD log a warning: "A newer version is available (vX.Y.Z). Run
'malibu-cli update' to upgrade." The coordinator does NOT enforce
the version — providers running older binaries continue to function.

#### 6.5.1. `pair_ot` and `claim_url` on `hello_ack` (NEW in v1.5)

`hello_ack` MAY include two optional GitHub-claim pairing fields in the
same ack object as `assigned_provider_token` from SPEC-003 FR-C9.3:

```json
{
  "type": "hello_ack",
  "coordinator_version": 1,
  "assigned_id": "provider-pool-id",
  "heartbeat_interval_s": 30,
  "tier": "provisional",
  "recommended_binary_version": "1.5.0",
  "assigned_provider_token": "<64-hex-token>",
  "pair_ot": "<opaque-token>",
  "claim_url": "https://portal.example/claim?ot=<opaque-token>"
}
```

| Field | JSON type | Required | Encoding / meaning |
|---|---|---|---|
| `pair_ot` | string | No | Opaque pairing token matching `^[A-Za-z0-9_\-]{1,256}$`. It is not a provider credential and conveys only the ability to attempt a provider-ownership bind in a downstream auth flow. |
| `claim_url` | string | No | HTTPS URL of the form `https://<portal-host>/claim?ot=<pair_ot>`. The `ot` query value MUST be the same opaque token carried in `pair_ot`. |

The reference coordinator wire struct is the existing `HelloAck` in
`phase4-coordinator/internal/ws/messages.go`, with the additive Go fields:

```go
PairOT   string `json:"pair_ot,omitempty"`
ClaimURL string `json:"claim_url,omitempty"`
```

Both fields are OPTIONAL and use `omitempty` semantics. Absence means
"no pairing material on this ack" and MUST be treated identically to
SPEC-001 v1.4 behavior. The coordinator-side emission policy is defined
by SPEC-003 v0.10 FR-C10; SPEC-001 v1.5 defines only the field names,
types, encodings, and compatibility obligations.

Compatibility: pre-v1.5 Swift binaries ignore unknown `hello_ack` keys
under the same `Codable` / `decodeIfPresent` discipline used for
SPEC-003 FR-C9.3's `assigned_provider_token`. A v1.5 binary connected
to a v1.4 coordinator sees absent optionals and behaves exactly as it
does today.

##### `auth_state` on `hello_ack` / `auth_response` (NEW in v1.8.4)

The same accept ack object (v1 `hello_ack` and v2 proof-stage-accepted
`auth_response`) MAY carry an OPTIONAL `auth_state` string field:

| Field | JSON type | Required | Encoding / meaning |
|---|---|---|---|
| `auth_state` | string | No (`omitempty`) | The coordinator's admission verdict for the registered session. Domain is the closed set `{"bearer_validated", "self_minted", "bearerless_duplicate"}` (the `pool.AuthState` names). `mint_failed` and the reject paths close the connection and MUST NOT appear on an ack. Absent means the coordinator declined to state a verdict (e.g. no token issuer) and the binary MUST fall back to its own inference. |

Reference coordinator wire struct: the existing `HelloAck` / `AuthResponse` in
`phase4-coordinator/internal/ws/messages.go`, additive Go field
`AuthState string \`json:"auth_state,omitempty"\``. SPEC-001 v1.8.4 defines only
the field name, type, encoding, and domain; the coordinator EMISSION policy is
owned by SPEC-003 FR-C9.2a and the autoupdate-trust INTERPRETATION (the
bearerless-duplicate notify-only floor, and fail-closed handling of an
unrecognized value) by SPEC-020 v0.1.7. Compatibility: pre-v1.8.4 binaries
ignore the unknown key (same `decodeIfPresent` discipline as
`assigned_provider_token`); a binary connected to a coordinator that omits the
field behaves exactly as it does today.

#### Capacity heartbeat (P->C) — sent every `heartbeat_interval_s`
```json
{
  "type": "heartbeat",
  "status": "ready",
  "model_id": "mlx-community/Qwen2.5-7B-Instruct-4bit",
  "model_params_b": 7.0,
  "ram_gb": 16,
  "max_context_tokens": 50000,
  "max_concurrency": 1,
  "slots_free": 1,
  "slots_total": 1,
  "throughput_tps_estimate": 19.8,
  "requests_served_since_last": 12,
  "avg_latency_ms_since_last": 450.0,
  "throughput_tps_since_last": 18.5,
  "decode_tps_since_last": 24.7,
  "native_mtp_proposed_tokens_since_last": 0,
  "native_mtp_accepted_tokens_since_last": 0
}
```

Static fields (`model_id`, `model_params_b`, `ram_gb`, `max_context_tokens`,
`max_concurrency`) are repeated in every heartbeat so the coordinator can
re-establish state after a coordinator restart without requiring a new
handshake.

The window fields cover buyer requests completed since the previous
heartbeat; local (SPEC-001-R011) requests are excluded.

| Field | JSON type | Meaning |
|---|---|---|
| `throughput_tps_since_last` | number or null | Buyer-visible completion tokens over the summed admission-to-finish wall time of the window's requests. Queue and prefill are in the denominator, and concurrent rows each add their own wall time. Unchanged; the coordinator drift check reads it. |
| `decode_tps_since_last` | number or null | Per-row decode rate: the sum over completed requests of generated tokens after the first (all channels, so a gpt-oss analysis channel counts) over the sum of their first-sampled-token to last-sampled-token time. Requests with fewer than two generated tokens, no decode interval, or a continuous-batching replay waiter are left out. `null` when no request qualifies. |
| `native_mtp_proposed_tokens_since_last` | integer | Native-MTP draft tokens proposed (accepted plus rejected) by the window's continuous-batching rows. 0 when native MTP did not run. |
| `native_mtp_accepted_tokens_since_last` | integer | Native-MTP draft tokens the target accepted, out of those proposed. |

The three fields after `throughput_tps_since_last` are observability only.
The coordinator decodes the heartbeat into a key map and reads named fields
only, so a coordinator that predates them ignores them. They are computed from
each request's timeline and row counters when the request completes; nothing
is recorded per token for them. `spec_decode_acceptance_rate` keeps covering
draft-model speculative decoding only.

#### 6.5.2. `needs_claim` coordinator status signal (NEW in v1.5)

`needs_claim` is an optional coordinator-to-provider boolean status
signal carried by the §6.12 `ownership_status` frame. It is C->P only;
the provider-to-coordinator capacity heartbeat above MUST NOT carry
`needs_claim`.

```json
{
  "type": "ownership_status",
  "provider_id": "p_01HK4Z3VYE...",
  "needs_claim": true
}
```

| Field | JSON type | Required | Default when absent | Meaning |
|---|---|---|---|---|
| `needs_claim` | boolean | No | `false` | A coordinator-to-binary status signal that this connected provider should surface a user claim / ownership-binding action. |

SPEC-001 v1.5 owns this carrier placement: `needs_claim` is an
`ownership_status` field, not a provider heartbeat field and not a
binary-to-coordinator request. SPEC-003 v0.10 FR-C10 owns only the
emission policy: when the coordinator sends the status frame, whether it
is one-shot per WebSocket session, and when it must be suppressed after
a successful ownership event.

This field does not add any binary-to-coordinator request field, and
SPEC-001 v1.5 does not define a WebSocket refresh request for pairing
tokens. Compatibility: pre-v1.5 binaries ignore the unknown key on a
recognized C->P frame or handle an unknown C->P frame per §6.5
`nak code=unknown_message_type`. A v1.5 binary MUST treat an absent
`needs_claim` field as `false`, preserving SPEC-001 v1.4 behavior
byte-for-byte when the coordinator omits the field.

#### State update (P->C) — sent on state change, independent of heartbeat
```json
{
  "type": "state_update",
  "state": "degraded",
  "reason": "coordinator warm_up requested",
  "since": "2026-05-27T14:30:00Z",
  "metrics_snapshot": {
    "slots_free": 1,
    "slots_total": 1,
    "requests_served_since_last": 0,
    "avg_latency_ms_since_last": null,
    "throughput_tps_since_last": null
  }
}
```

`state` is one of `ready`, `busy`, `degraded`, `draining`, `unavailable`.
Fired whenever the state changes, independent of the heartbeat schedule.

#### Drain status (P->C) — sent during drain sequence
```json
{
  "type": "drain_status",
  "phase": "in_progress",
  "inflight_requests": 2,
  "estimated_drain_seconds": 15
}
```

`phase` is `"starting"` (SIGTERM just received), `"in_progress"` (waiting
for in-flight requests), or `"complete"` (all drained, about to close
WebSocket). Sent when the binary enters drain (FR-12) or receives a
coordinator `drain` command.

#### Pre-flight check (C->P) — coordinator asks before routing
```json
{
  "type": "preflight",
  "request_id": "buyer-req-uuid",
  "estimated_tokens": 8500
}
```

#### Pre-flight response (P->C)
```json
{
  "type": "preflight_ack",
  "request_id": "buyer-req-uuid",
  "accepted": true,
  "estimated_wait_ms": 0
}
```

The provider MUST answer `preflight` without waiting on runtime work, the
status actor, or earlier inbound frames: the coordinator stops waiting after
2 s and treats a late ack as unexpected.

If `accepted` is false, the provider includes a reason and relevant context:

The shipped provider emits exactly these four rejection reasons
(`CoordinatorClient.swift`); the ≤ v1.6 `queue_full` and `tier_mismatch` reasons
were **never shipped** (there is no WS queue — FR-25; and no tier-mismatch
preflight rejection) and are struck:

| Reason | Additional fields | Meaning |
|---|---|---|
| `context_exceeds_capacity` | `max_context_tokens` | Prompt too large for this provider |
| `draining` | — | Provider is shutting down |
| `model_not_loaded` | — | Model failed to load or is loading |
| `unhealthy` | — | Provider in unavailable state |
| ~~`queue_full`~~ | ~~`estimated_wait_ms`~~ | **not shipped (v1.7)** — no WS queue; advertised-capacity relay rejects overflow at dispatch with `error_queue_full`, not at preflight |
| ~~`tier_mismatch`~~ | ~~`provider_tier`~~ | **not shipped (v1.7)** — no tier-mismatch preflight path |

Example rejection:
```json
{
  "type": "preflight_ack",
  "request_id": "buyer-req-uuid",
  "accepted": false,
  "reason": "context_exceeds_capacity",
  "max_context_tokens": 50000
}
```

#### Drain signal (C->P) — coordinator tells provider to stop registering
```json
{
  "type": "drain"
}
```

**Normative (v1.1.3 clarification).** The coordinator-initiated drain
stops *coordinator registration only*. On receipt the provider MUST:

1. Send `state_update` with `state: "draining"`.
2. Send the `drain_status` sequence: `starting` → `in_progress` →
   `complete` (matching the SIGTERM path in FR-12, since the
   coordinator's accounting is symmetric).
3. Wait for in-flight coordinator-routed requests to complete (subject
   to `drain_timeout_s`).
4. Close the WebSocket cleanly (close code 1000).
5. Attempt to reconnect to the coordinator after a grace period
   (recommended: 10–15 s, longer than typical coordinator restart).

After sending `drain_status: complete` and closing the WebSocket, the
provider MUST re-enter the same reconnect loop used at process start.
The first reconnect attempt MUST occur within 15 seconds of the WS
close (matching the coordinator-side grace period defined in SPEC-002
§ 6). If the first three reconnect attempts fail in a row, the provider
MUST log at WARN level with the attempt count and the last error; it
MUST NOT exit the process. The reconnect cadence follows the same
backoff as the initial-connect path.

This requirement exists because conflating drain with process exit was
the bug fixed in v1.1.3 (Entry 18); v1.1.3/v1.1.4 then exposed a second
bug where reconnect was structurally enabled but not exercised
post-drain. The implementation MUST treat post-drain reconnect as a
first-class path with its own test coverage, not a side effect of the
connect loop's natural retry.

The provider MUST NOT terminate its local buyer HTTP server in
response to this message. The local server continues to serve
direct-to-tunnel buyer traffic (e.g., `https://m4.malibu.tech/...`)
across the coordinator's drain/restart cycle. Coordinator drain is
about pool membership, not provider lifetime.

The local SIGTERM drain (FR-12) is the only path that ends the
provider process. Implementations MUST keep these two drain paths
distinct — conflating them (i.e., calling `exit()` on coordinator
drain) breaks tunnel-direct buyer traffic during every coordinator
restart and is a critical bug. This was discovered the hard way in
phase3-binary v1.1.2 during the first coordinator redeploy on
2026-05-28 (see Decision log Entry 15).

#### Warm-up command (C->P) — no-op acknowledgement (reconciled v1.7)
```json
{
  "type": "warm_up"
}
```

The shipped provider treats `warm_up` as a **no-op**: it emits
`state_update: degraded` (`reason: "coordinator warm_up requested"`)
immediately followed by `state_update: ready` (`reason: "warm_up complete"`),
running **no** synthetic inference in between (`CoordinatorClient.swift`). It is
a stateless two-message acknowledgement — the ≤ v1.6 "runs the warm-up
inference" contract was never shipped. Real prewarming is idle-triggered
(FR-16, `IdlePrewarmer`), independent of this command.

#### Negative acknowledgement (P->C) — protocol error response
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

Sent when the binary receives a malformed or unrecognized coordinator
message. The binary continues operating; a `nak` is informational.

### 6.6. Inference message types (WS-tunneled mode)

**Normative scope.** This section applies ONLY to providers operating
in WS-tunneled mode (determined by the absence of `endpoint_url` in
their `hello` AND the absence of a corresponding `endpoint_url` in the
coordinator's `config.providers[]` entry). Providers operating in
HTTP-forwarding mode MUST NEVER receive these messages from the
coordinator. If an HTTP-forwarding provider receives an
`inference_request`, it SHOULD respond with
`nak code=unknown_message_type` per § 6.5 nak semantics.

Four message types enable the coordinator to deliver buyer inference
requests to providers over the existing WebSocket connection, receive
streamed responses, and propagate cancellations.

#### inference_request (C→P)

Sent by the coordinator when routing a buyer request to a WS-tunneled
provider.

```json
{
  "type": "inference_request",
  "request_id": "req-550e8400-e29b-41d4-a716-446655440000",
  "stream": true,
  "max_output_tokens": 4096,
  "body": "{\"model\":\"mlx-community/Qwen2.5-7B-Instruct-4bit\",\"messages\":[{\"role\":\"user\",\"content\":\"Hello\"}],\"max_tokens\":100,\"stream\":true}"
}
```

| Field | Type | Required | Description |
|---|---|---|---|
| `type` | string | Yes | Always `"inference_request"` |
| `request_id` | string | Yes | UUID assigned by coordinator. Format: `req-{uuid}`. Used for response correlation and cancellation. |
| `stream` | boolean | Yes | Whether the buyer requested streaming. Determines whether the provider sends `inference_response_chunk` per token (true) or a single chunk with the full response (false). |
| `max_output_tokens` | integer | No | Authenticated coordinator dispatch ceiling, >= 0. The provider uses `min(body.max_tokens, max_output_tokens)` when the body is explicit and uses this value when the body omits `max_tokens`. This field is not part of `body` or the SPEC-015 prompt hash. Under SPEC-008 it is inside the authenticated encrypted plaintext. |
| `body` | string | Yes | The buyer's original request body, JSON-serialized as a string. The provider parses this as if it were a `POST /v1/chat/completions` request body per § 6.2. |
| `relay_blind_settlement` | object | No | (v1.9.28) Closed relay-blind settlement metadata, only on a relay-blind dispatch with an R-14 route snapshot. Schema and rules: SPEC-001-R005. |

**Why `body` is a string, not an embedded object:** The buyer's
request may contain fields the coordinator does not parse
(forward-compat). Serializing as a string preserves the exact byte
sequence, avoiding any JSON round-trip lossy-ness (e.g., floating-point
precision, key ordering). The provider parses `body` through its
existing request validation pipeline (§ 6.2).

For HTTP-forwarding, the coordinator carries the same optional limit in
`X-MacProvider-Max-Output-Tokens`. The provider MUST reject a present malformed
or negative value and MUST apply a valid value with the same minimum rule. The
header changes runtime generation only; receipt canonicalization continues to
use the original body value, including `null`/omitted.

Every coordinator HTTP-direct dispatch to `/v1/chat/completions` (buyer
requests, canary probes and warmup gates) MUST carry
`X-MacProvider-Origin: coordinator`, with or without settlement metadata. The
provider classifies a request carrying it as network work under
`SPEC-001-R011`; only a loopback request marked `X-MacProvider-Origin:
local-app` without either coordinator signal is local. It is a classification, not an authentication boundary, and
it never creates a settlement receipt without settlement metadata. If a
provider still answers a coordinator dispatch with HTTP 503 `local_preempted`,
the coordinator MUST treat it as a retryable provider failure: the attempt is
logged with error code `local_preempted`, advances under the buyer's retry
budget as a 502, never reaches the buyer verbatim, and neither degrades the
provider nor counts as a breaker fault.

**Size limit:** The coordinator MUST NOT send an `inference_request`
(or any other text frame) larger than the session's WebSocket message limit;
see `SPEC-001-R012` (§6.15.5).

#### inference_response_chunk (P→C)

Sent by the provider for each SSE chunk (streaming) or for the
complete response (non-streaming).

```json
{
  "type": "inference_response_chunk",
  "request_id": "req-550e8400-e29b-41d4-a716-446655440000",
  "seq": 0,
  "data": "data: {\"id\":\"chatcmpl-abc123\",\"object\":\"chat.completion.chunk\",\"created\":1716768000,\"model\":\"mlx-community/Qwen2.5-7B-Instruct-4bit\",\"choices\":[{\"index\":0,\"delta\":{\"role\":\"assistant\",\"content\":\"\"},\"finish_reason\":null}]}\n\n"
}
```

| Field | Type | Required | Description |
|---|---|---|---|
| `type` | string | Yes | Always `"inference_response_chunk"` |
| `request_id` | string | Yes | Matches the `inference_request.request_id` |
| `seq` | integer | Yes | Zero-based monotonically increasing sequence number within this `request_id`. Used for gap detection and debugging. |
| `data` | string | Yes | For streaming: one SSE event line (including `data: ` prefix and trailing `\n\n`). For non-streaming: the complete JSON response body (no SSE framing). |

**Streaming (`stream: true`):** The provider emits one
`inference_response_chunk` per SSE event that it would have written
to an HTTP response. This includes the `data: [DONE]\n\n` event,
sent as the final chunk before `inference_response_end`.

**Non-streaming (`stream: false`):** The provider emits a single
`inference_response_chunk` with `seq: 0` containing the complete JSON
response body (same shape as § 6.2 non-streaming response). The `data`
field contains the raw JSON string (no `data: ` prefix, no SSE framing).

#### inference_response_progress (P→C)

(v1.9.50, `SPEC-001-R015`) Sent at most once per second while a streaming
request generates tokens into output the provider holds back. It is not a
chunk and carries no output.

```json
{
  "type": "inference_response_progress",
  "request_id": "req-550e8400-e29b-41d4-a716-446655440000"
}
```

#### inference_response_end (P→C)

Sent by the provider when inference is complete, cancelled, or failed.

```json
{
  "type": "inference_response_end",
  "request_id": "req-550e8400-e29b-41d4-a716-446655440000",
  "status": "complete",
  "chunks_sent": 47,
  "usage": {
    "prompt_tokens": 25,
    "completion_tokens": 46,
    "total_tokens": 71
  }
}
```

| Field | Type | Required | Description |
|---|---|---|---|
| `type` | string | Yes | Always `"inference_response_end"` |
| `request_id` | string | Yes | Matches the `inference_request.request_id` |
| `status` | string | Yes | One of: `"complete"`, `"cancelled"`, `"error_model_not_loaded"`, `"error_context_exceeded"`, `"error_queue_full"`, `"error_internal"` |
| `chunks_sent` | integer | Yes | Total `inference_response_chunk` messages sent for this request. Coordinator verifies it received all chunks. |
| `usage` | object | No | Token usage. Present when `status` is `"complete"` and when `status` is `"cancelled"` in response to `cancel_request`. Contains `prompt_tokens`, `completion_tokens`, `total_tokens`. |
| `error` | string | No | Human-readable error message. Present when `status` starts with `"error_"`. |
| `relay_blind_settlement_receipt` | string | No | (v1.9.28) Exactly one SPEC-015 §N.13 receipt envelope, present on the terminal frame exactly when the dispatch carried valid `relay_blind_settlement` (SPEC-001-R005). |
| `served_path` | object | No | (v1.9.56) Present only when `status` is `"complete"`: `{"path": ..., "rows": ...}`, defined below. |

When `inference_response_end` is sent in response to a `cancel_request`
(per § 6.6's cancel handling), the provider MUST include a `usage` field
in the `inference_response_end` message with:

- `prompt_tokens`: the tokens consumed for the input prompt.
- `completion_tokens`: the actual number of tokens generated before
  cancellation was honored (may be 0 if cancel arrived before generation
  started).
- `total_tokens`: `prompt_tokens + completion_tokens`.

This requirement enables downstream consumers (gateways per SPEC-006,
accounting systems, billing infrastructure) to settle usage exactly
rather than estimating. Estimation produces small but consistent under-
or over-counts that compound across high-volume cancellation scenarios.

Pre-v1.2.4 phase3-binaries (v1.2.3 and earlier) MAY omit the `usage`
field in cancel-response `inference_response_end`. Consumers SHOULD
fall back to estimation when usage is absent (gateway example:
`ceil(bytes_emitted_so_far / 4)` per SPEC-006 v0.4 D-CROSS-1).

**Invariant:** After sending `inference_response_end`, the provider
MUST NOT send any more `inference_response_chunk` messages for that
`request_id`.

**`served_path` (v1.9.56).** A provider that implements this sends, on every
`inference_response_end` with `status: "complete"` that its own runtime
served, `served_path`, a JSON object with exactly two members and nothing
else, for example `"served_path":{"path":"continuous_batching","rows":3}`:

- `path`, a string: how this request ran.
  - `shard_group` when a SPEC-051 shard group served it (the frame comes from
    the group head);
  - else `native_mtp` when the request's continuous-batching row proposed
    native-MTP draft tokens (SPEC-048) on at least half of its decode steps;
  - else `continuous_batching` when a SPEC-038 scheduler row produced it
    (including a native-MTP row below that half);
  - else `serial` (one request decoding alone, with or without draft-model
    speculative decoding).
- `rows`, a JSON integer 1..256. For `continuous_batching` and `native_mtp`,
  the mean number of active scheduler rows (prefilling plus decoding, this row
  included) over the request's own decode steps, rounded to the nearest
  integer (a half rounds up) and clamped to 1..256. Self-check cohort rows
  that share a scheduler step with the request count as active rows. A
  lockstep window that decodes several tokens in one step counts as one step
  in the mean. A request that finishes with zero decode steps reports
  `continuous_batching` with `rows` 1. A batched structured-output request
  that ends on the SPEC-019 idle timeout reports `continuous_batching` with
  `rows` 1: its row counters are not read. For `serial` it is 1. A shard
  group head reports `rows` 1: it has no row counters.

A result replayed from a finished row (`non_settling_replay`) carries no
`served_path`. When several waiters share one scheduler row (the same request
ID), only the row's first waiter carries it; every other waiter's result
carries none. Tier-2 sessions that are not privacy-class report it like any
other plaintext dispatch. The provider MUST NOT send `served_path` on any other status,
on a relay-blind or privacy-class dispatch, or for a request served by an
external loopback runtime (SPEC-046-R002 `runtime_source`), which cannot
observe its upstream's batching. It MUST NOT add `served_path`, a path name or
a row count to `usage`, to the response body, to a receipt or to the direct
HTTP endpoint's response: the row count tells how many other requests shared
the provider. The value is self-reported and unverified. The coordinator
checks it for consistency with the provider's own R006 profile and
shard-group advertisement as recorded at dispatch, stores an inconsistent one
as `unknown`, and uses it only as a telemetry label (SPEC-002-R007).

#### Relay-blind settlement receipt wire (NEW in v1.9.28)

**SPEC-001-R005 — Relay-blind settlement receipt wire.** The provider and
coordinator MUST implement exactly these three additions for the SPEC-022 R-14
relay-blind settlement lane, and nothing else on these frames changes:

1. **Capability.** A provider that implements this requirement and SPEC-015
   §N.13 MUST advertise `tier2_capabilities.relay_blind_settlement_receipt_v1:
   true` in its initial-stage `auth_request` (§6.15.1). The coordinator does
   not echo it. A legacy `hello` cannot carry it. Under SPEC-022 `enforce`,
   the coordinator MUST NOT reserve or dispatch relay-blind work to a session
   that did not advertise it (SPEC-022 R-14.2).

2. **`relay_blind_settlement` on `inference_request` (C→P).** The coordinator
   attaches this closed object only to a relay-blind dispatch
   (`body_encoding: relay-blind-request-v1`) for which it committed an R-14
   route snapshot. Under SPEC-008 it is inside the authenticated encrypted
   payload. It has exactly these members, all required and non-null; unknown
   or duplicate members are invalid. The coordinator MUST emit the object
   without duplicate members; the provider's JSON parser keeps one copy of a
   duplicated member and cannot observe the duplicate, so duplicate-member
   detection is coordinator-side (the SPEC-015 §N.13 verifier also rejects a
   receipt tuple whose bytes are not canonical):

   | Field | Type | Value |
   |---|---|---|
   | `account_scope` | string | Snapshot `account_scope`. |
   | `request_id` | string | Coordinator settlement request id, the ledger row's id. It may differ from the frame `request_id`, which is the SPEC-041 envelope `request_id`. |
   | `attempt_n` | integer | Snapshot `attempt_n`, >= 0. |
   | `provider_id` | string | Snapshot `provider_id`; MUST equal the provider's own id. |
   | `provider_receipt_key_id` | string | Snapshot-pinned `ed25519-sha256:<hex>`; MUST equal the provider's own receipt key id. |
   | `model_id` | string | Snapshot `model_id`; MUST resolve to the runtime handle SPEC-041-R005 pins. |
   | `expected_catalog_model_hash` | string | 64 lowercase hex. |
   | `catalog_id` | string | Snapshot `catalog_id`. |
   | `catalog_body_digest` | string | 64 lowercase hex. |
   | `route_snapshot_digest` | string | 64 lowercase hex. |
   | `route_snapshot_policy_version` | string | Snapshot policy version. |
   | `route_snapshot_mode` | string | `observe` or `enforce`. |
   | `pending_deadline_seconds` | integer | 1..900. |
   | `paid_entrypoint` | string | Exactly `coordinator_buyer_v1_relay_blind_chat_completions`. |
   | `prompt_hash_basis` | string | Exactly `relay_blind_envelope_digest_v1`. |
   | `relay_blind_envelope_digest` | string | SPEC-041 `envelope_digest`; MUST equal `relay_blind_context.envelope_digest` and the provider's own recomputation over `body`. |

   The `settlement` member stays forbidden on a relay-blind dispatch, and
   `relay_blind_settlement` is forbidden on a plaintext dispatch. If the
   provider gets either one, or a malformed or mismatched
   `relay_blind_settlement`, it MUST reject the dispatch before decryption
   and before the SPEC-041-R005 execution claim. It rejects the same way it
   rejects a `settlement` member on relay-blind dispatch today. A dispatch
   without `relay_blind_settlement` produces no receipt. This is the
   `observe`/`off` path.

3. **`relay_blind_settlement_receipt` on `inference_response_end` (P→C).**
   For a dispatch that carried valid `relay_blind_settlement`, passed the
   execution claim, and reached a pinned runtime handle, the provider MUST put
   exactly one SPEC-015 §N.13 envelope string in this member of the terminal
   frame. This applies to every terminal status (`complete`, `cancelled`,
   `error_*`). It is never sent on a chunk, a validation frame, or any other
   frame. The existing `receipt` member MUST be absent on relay-blind terminal
   frames. The coordinator ingests the value internally and MUST NOT copy it
   to any buyer header, body, or SSE event. Under SPEC-008 it is inside the
   protected payload.

   The provider MUST withhold the receipt, and send the terminal frame
   without this member, when the attempt ends after the execution claim but
   before `relay_blind_settlement` evidence can be bound: a SPEC-041 `open()`
   decryption or validation rejection; a claimed relay-blind terminal for a
   duplicate active `request_id`, a full admission queue, a body over the
   provider limit, or a paused or draining provider; or a failure of the
   runtime's relay-blind prepare step. It MUST also withhold the receipt when
   the pinned handle has no model hash, when the metadata `model_id` does not
   resolve to that handle, or when no SPEC-041 `validated` usage exists for
   the attempt, and whenever receipt construction fails. It MUST NOT sign a
   receipt with a placeholder hash or usage. The coordinator treats a
   withheld receipt as missing evidence under SPEC-022 R-14.6: the attempt is
   pending until the snapshot deadline and is then quarantined, the buyer is
   refunded, and the provider receives no credit.

The coordinator MUST NOT treat a provider without the capability as an error
under `observe` or `off`. Relay-blind behavior there is unchanged.

#### cancel_request (C→P)

Sent by the coordinator when the buyer disconnects or the request
times out.

```json
{
  "type": "cancel_request",
  "request_id": "req-550e8400-e29b-41d4-a716-446655440000",
  "reason": "buyer_disconnected"
}
```

| Field | Type | Required | Description |
|---|---|---|---|
| `type` | string | Yes | Always `"cancel_request"` |
| `request_id` | string | Yes | The `request_id` of the inference to cancel |
| `reason` | string | Yes | One of: `"buyer_disconnected"`, `"timeout"`, `"coordinator_shutdown"` |
| `delivered_output_bytes` | integer | No | (v1.9.30) On a `buyer_disconnected` cancel of a streaming attempt: the SPEC-015 §N.5 canonical delivered output bytes the buyer received before the coordinator retired the request. Absent when the coordinator does not track it (relay-blind, other reasons). |

**Delivered-output boundary (v1.9.30, #1690 BUG-2).** When a
`buyer_disconnected` `cancel_request` carries `delivered_output_bytes`, the
provider's `buyer_cancel` receipt binds exactly the prefix of the content it
sent whose SPEC-015 §N.5 canonical byte length equals that value, and its
usage covers that prefix only (SPEC-015 §N.12 item 7). The prefix MUST end at
the end of a content frame the provider sent, and no tool-call frame may have
been sent; a value of `0` binds the empty prefix. When no sent content frame
ends at the boundary, the provider MUST NOT issue a receipt for the attempt.
The value MUST be an exact non-negative JSON integer that fits a signed 64-bit
integer; a present value that is not (a boolean, a fraction or other
floating-point number, a negative or out-of-range number, a string, or `null`)
binds nothing, and the provider MUST NOT issue a receipt for the attempt.
Only an absent field keeps the pre-v1.9.30 rule: the provider binds all
content it sent. For a loopback runtime the receipt's usage MUST be the
upstream's attested count through exactly the bound prefix; when the upstream
attested no per-chunk count for it (for example a plain, non-SSE JSON body
and a partial delivery), the usage is unattested and the provider MUST NOT
issue a receipt.

**Provider behavior on receipt (reconciled v1.9.19 — advertised-capacity relay, no queue):**
1. If the `request_id` is currently being processed: abort inference,
   release the slot, send `inference_response_end` with
   `status: "cancelled"`.
2. If the `request_id` is unknown: behavior is path-dependent in the shipped
   relay (`InferenceRelay.swift`). On the plaintext relay path it acknowledges
   idempotently (`inference_response_end status: "cancelled"`, `chunks_sent: 0`);
   on the Tier-2 path an unknown ID **silently returns** with no ack. The ≤ v1.6
   "always send a cancelled ack for unknown IDs" contract does not hold uniformly.
3. There is **no case-3 queue removal** — the relay has only an *active* request
   map bounded by advertised relay capacity and no pending queue (FR-25), so a
   not-yet-started queued request cannot exist. The ≤ v1.6 "remove from queue"
   step is struck.

#### Request ID lifecycle and error handling

**Unknown request_id (coordinator-side).** If the coordinator receives
an `inference_response_chunk` or `inference_response_end` with a
`request_id` it did not issue (or that has already been cleaned up),
the coordinator MUST log at warn level and discard the frame. The
coordinator MUST NOT propagate unknown-`request_id` data to any buyer.
The coordinator MUST NOT close the WebSocket — the stale frame may be
from a request that completed or timed out moments ago.

**Duplicate active request_id (provider-side).** The coordinator MUST
NEVER reuse a `request_id` while the prior request with that ID is
still in-flight (i.e., no `inference_response_end` received and no
coordinator-side timeout expired). If a provider receives an
`inference_request` with a `request_id` that is already in its active
map, this is a coordinator protocol error. The provider MUST send
`nak` with `code: "duplicate_request_id"` and the original request
continues unaffected. The provider MUST NOT start a second inference
for the duplicate ID.

**Completed request_id cleanup.**
- **Coordinator:** Removes a `request_id` from its active map after
  receiving `inference_response_end` OR after the coordinator-side
  timeout expires (SPEC-002 `routing.request_timeout_s`, default 300 s).
- **Provider:** Removes a `request_id` from its active map upon
  sending `inference_response_end` OR upon receiving `cancel_request`
  and sending the acknowledging `inference_response_end`.

#### Ordering guarantees

**Within a single `request_id`:** The provider MUST send
`inference_response_chunk` messages in `seq` order (0, 1, 2, ...).
The coordinator MUST relay them to the buyer in `seq` order. If a
chunk arrives out of order, the coordinator buffers it for up to 5
seconds waiting for the missing chunk. If the gap is not filled, the
coordinator treats it as a provider error, sends `cancel_request`, and
returns HTTP 502 to the buyer.

**Across `request_id` values:** No cross-request ordering guarantee, and the
`request_id` is the demultiplexing key. When advertised relay capacity is greater
than 1, chunks for different admitted requests MAY interleave on the same
WebSocket; the coordinator MUST demultiplex by `request_id` and preserve ordering
only within each request.

#### Multiplexing

A single provider WebSocket carries up to the provider's advertised current
relay capacity in in-flight inference requests (reconciled v1.9.19). The shipped
`InferenceRelay` reads live `ProviderStatus` capacity at admission time and uses
its startup `maxActiveRequests` only as a non-positive-snapshot fallback; a
coordinator MAY send concurrent `inference_request` frames on one WS up to that
advertised capacity, and the provider hard-rejects only overflow with
`error_queue_full` (FR-25/FR-27). Each WS text frame is one complete JSON message
— no multi-frame messages, no application-layer fragmentation. There is still no
pending queue.

#### Retransmission policy

**No retransmission at the application layer.** If the WS connection
drops, all outstanding requests on that connection are failed. TCP
guarantees in-order delivery on an established connection. WS frame
loss only happens on connection failure, at which point all in-flight
state is lost. Application-layer retransmission adds complexity without
benefit for the v1 single-WS architecture.

#### Backpressure — provider-side write buffer

The provider maintains a bounded write buffer for outgoing
`inference_response_chunk` messages per active `request_id`:

- **Buffer size:** 256 chunks per request. At 30 tok/s, this absorbs
  ~8.5 seconds of WS write latency.
- **High-water behavior:** If the per-request buffer fills, the
  provider pauses token generation for that request. The provider
  MUST NOT drop chunks — every generated token must be delivered or
  the response is corrupt.
- **Buffer drain:** The provider resumes generation when the buffer
  drops below 50% capacity (128 chunks). This hysteresis prevents
  rapid pause/resume oscillation.

### 6.7. v2 `auth_request` handshake (NEW in v1.3)

Locked SPEC-001 v1.2.4 §6.5 documents the legacy `hello` handshake.
The v2 `auth_request` two-stage handshake has been in code since
SPEC-001 v1.2.x but was never normatively documented in SPEC-001; this
section closes that gap. **Reconciled v1.7 — handshake selection is
mode-based, not first-connect-vs-reconnect.** Every (re)connect re-enters the
same connect path (`connectAndRun()`): a **WS-tunneled or credential-bootstrap**
connection performs a **fresh v2 `auth_request` challenge/proof handshake on
each reconnect** (re-negotiating identity/attestation and the encrypted leg);
the legacy `hello` handshake at §6.5 is used **only** by legacy
HTTP-forwarding-mode connections. So `hello` is not a universal "back-compat
reconnect path" — a WS-tunneled provider re-runs the full v2 handshake when it
reconnects.

#### 6.7.1. Initial-stage frame (P->C)

R-6.7.1 **When the v2 handshake applies** (WS-tunneled or credential-bootstrap
mode — R-6.7.8; a legacy HTTP-forwarding connection sends `hello` at §6.5
instead), the binary MUST send the v2 initial-stage frame with
`type == "auth_request"`, `version == 2`, and `stage == "initial"` per
SPEC-010 v1.5 R-3.1.1 through R-3.1.10 and the parser-required field
table in SPEC-010 v1.5 §3.1.A.

The initial-stage frame field table is the SPEC-010 v1.5 §3.1.A table:

| Field | JSON name | Type | Parser requiredness | Notes |
|---|---|---|---|---|
| Message type | `type` | string, exactly `"auth_request"` | REQUIRED by frame validator | parser rejects with `bad_message_type` otherwise |
| Protocol version | `version` | int, exactly `2` | REQUIRED by frame validator | parser rejects with `bad_version` otherwise |
| Stage | `stage` | string, exactly `"initial"` here | REQUIRED by frame validator | parser routes to `parseAuthInitial` for `"initial"`, `parseAuthProof` for `"proof"` |
| Provider ID | `provider_id` | string (operator-provided; **not** constrained to ULID by the provider — an arbitrary configured string is accepted, else a generated UUID; `Config.swift` / `CoordinatorClient.swift`) | REQUIRED by `parseAuthInitial` | ULID is the *recommended* operator format, not a provider-enforced constraint |
| Hostname | `hostname` | string | REQUIRED by `parseAuthInitial` | struct tag is `omitempty` but parser requires it |
| Loaded model | `model_id` | string | REQUIRED by `parseAuthInitial` | struct tag is `omitempty` but parser requires it |
| Model hash | `model_hash` | string sha256-hex | optional | SPEC-008 Pillar A |
| Model params (B) | `model_params_b` | float | REQUIRED by `parseAuthInitial` | |
| RAM (GB) | `ram_gb` | int | REQUIRED by `parseAuthInitial` | |
| Max context tokens | `max_context_tokens` | int | REQUIRED by `parseAuthInitial` | |
| Max concurrency | `max_concurrency` | int | REQUIRED by `parseAuthInitial` | |
| Throughput TPS estimate | `throughput_tps_estimate` | float | REQUIRED by `parseAuthInitial` | |
| Model load time | `model_load_time_ms` | int64 | optional | |
| Binary version | `binary_version` | string | REQUIRED by `parseAuthInitial` | |
| Endpoint URL | `endpoint_url` | string pointer (nullable) | optional | |
| Provider ECDH public key | `provider_ecdh_public_key` | string **unpadded base64url** (32-byte x25519) | REQUIRED by `parseAuthInitial` | SPEC-008 Tier-2; base64url per SPEC-008, not standard padded base64 |
| Provider receipt public key | `provider_receipt_public_key` | string standard padded base64 of 32-byte ed25519 public key | optional, ADDED by SPEC-015 v0.1.3 / SPEC-001 v1.6 | parser-optional; initial-stage only; absent means the provider is not receipt-issuing |
| Provider admission public key | `provider_admission_public_key` | string standard padded base64 of 32-byte Ed25519 public key | optional, SPEC-026 §4.3 | current local key; during explicit recovery, the staged recovery key |
| Provider next admission public key | `provider_admission_next_public_key` | string standard padded base64 of 32-byte Ed25519 public key | optional, SPEC-026 §4.3 | one idempotently staged rotation candidate; transcript-bound |
| Admission recovery marker | `provider_admission_recovery` | bool | optional, SPEC-026 §4.3 | true only for operator-authorized lost/App-custody recovery |
| Tier-2 capabilities | `tier2_capabilities` | object `{encrypted_leg: bool, attestation: bool, aead_suites: []string, response_chunk_plaintext_envelope: bool, in_band_aead_rekey_v1: bool}` | REQUIRED by `parseAuthInitial` | SPEC-008 Tier-2; the v1.8 implementation sends all booleans `true` and `aead_suites:["A256GCM"]`. The additive sub-field transport is carried in §6.15.1; SPEC-008 v0.5 owns in-band rekey semantics |
| Supported models | `supported_models` | array of strings | optional, ADDED by SPEC-010 v1.5 | rules per SPEC-010 v1.5 R-3.1.1 through R-3.1.9 and R-3.6.1 through R-3.6.3 |
| Publishes supported models | `publishes_supported_models` | bool | optional, ADDED by SPEC-010 v1.5 | rules per SPEC-010 v1.5 R-3.1.6 and R-3.6.4 |

R-6.7.2 The binary MUST populate the frame from the same flag
resolution as legacy `hello`: `provider_id` from CLI > ENV > config and
`model_id` from `--model`, plus SPEC-010 fields resolved per §6.2 and
SPEC-010 v1.5 R-3.6.1 through R-3.6.4.

R-6.7.3 The `supported_models[]` and `publishes_supported_models`
fields are SPEC-010 fields controlled by `--supported-models` /
`--publish-supported-models` per SPEC-010 v1.5 R-3.6.1 and R-3.6.4,
independent of the SPEC-011 heartbeat/control-socket gate per
SPEC-011 v0.5 R-3.1.0 and R-3.3.0. `supported_models[]` is ALWAYS
emitted by a v1.3 binary on the v2 `auth_request` initial-stage
frame: when `--supported-models` is set after CLI/ENV/config
resolution, the resolved list is emitted; when unset, the binary
MUST emit `supported_models: [model_id]` (single-entry) per SPEC-010
v1.5 R-3.6.2 and AC-19. `publishes_supported_models` is the bool
that the operator opts into; when `false` (default), the field is
OMITTED from the wire per SPEC-010 v1.5 AC-21; when `true`, the
field is emitted as `publishes_supported_models: true`. They MUST
NOT be treated as warm-swap heartbeat fields.

Wire example with all parser-required fields plus SPEC-010 additions
(structure copied from SPEC-010 v1.5 §3.1.B):

```json
{
  "type": "auth_request",
  "version": 2,
  "stage": "initial",
  "provider_id": "p_01HK4Z3VYE...",
  "hostname": "mac-mini-01.local",
  "model_id": "mlx-community/Qwen2.5-7B-Instruct-4bit",
  "model_params_b": 7.6,
  "ram_gb": 64,
  "max_context_tokens": 32768,
  "max_concurrency": 1,
  "throughput_tps_estimate": 42.5,
  "binary_version": "1.8.32",
  "provider_ecdh_public_key": "<unpadded-base64url-32-byte-x25519-public-key>",
  "tier2_capabilities": {
    "encrypted_leg": true,
    "attestation": true,
    "aead_suites": ["A256GCM"],
    "response_chunk_plaintext_envelope": true,
    "in_band_aead_rekey_v1": true
  },
  "supported_models": [
    "mlx-community/Qwen2.5-7B-Instruct-4bit",
    "mlx-community/Llama-3.1-8B-Instruct-4bit",
    "mlx-community/Mistral-7B-Instruct-v0.3-4bit"
  ],
  "publishes_supported_models": true
}
```

**Reconciled v1.7, extended v1.8.** Binary 1.8.31 unconditionally advertises
`tier2_capabilities` with `encrypted_leg: true`,
`attestation: true`, `aead_suites: ["A256GCM"]`, the 4th sub-field
`response_chunk_plaintext_envelope: true`; binary 1.8.32 adds the v1.8 5th
sub-field `in_band_aead_rekey_v1: true` (`CoordinatorClient.swift`) — the
earlier all-`false`/empty example reflected the never-shipped "v1.3 adds no
encrypted-leg/attestation behavior" stance and is corrected above.
`provider_ecdh_public_key` is **unpadded base64url** (not standard padded
base64) per SPEC-008. Tier-2 fields (`provider_ecdh_public_key`,
`tier2_capabilities`) are parser-required in the v2 initial-stage frame; their
semantics and the encrypted-leg / attestation pipeline are owned by **SPEC-008**
(§6.15). See §6.15.1 for the additive capability fields.

#### 6.7.2. Proof-stage frame (P->C)

R-6.7.4 The binary MUST send the v2 proof-stage frame with the
SPEC-010 v1.5 §3.1.C field set and MUST echo the coordinator-generated
`auth_attempt_id` from the prior `auth_challenge` per SPEC-010 v1.5
R-3.1.10.

| Field | JSON name | Type | Parser requiredness | Notes |
|---|---|---|---|---|
| Message type | `type` | string, exactly `"auth_request"` | REQUIRED by frame validator | shared with initial stage |
| Protocol version | `version` | int, exactly `2` | REQUIRED by frame validator | shared with initial stage |
| Stage | `stage` | string, exactly `"proof"` | REQUIRED by frame validator | parser routes to `parseAuthProof` |
| Auth attempt ID | `auth_attempt_id` | string | REQUIRED by `parseAuthProof` | echoes coordinator-generated value from prior `auth_challenge` |
| Provider ID | `provider_id` | string | REQUIRED by `parseAuthProof` | must match initial-stage provider ID |
| Attestation token | `attestation_token` | JSON raw | conditional per SPEC-008 Tier-2 | |
| Supported models | `supported_models` | array of strings | optional, ADDED by SPEC-010 v1.5 R-3.1.10 | absent is not a mismatch |
| Publishes supported models | `publishes_supported_models` | bool | optional, ADDED by SPEC-010 v1.5 R-3.1.10 | absent is not a mismatch |
| Identity signature | `identity_signature` | string standard base64 of 64-byte Ed25519 signature | conditional, SPEC-026 §4.3 | proves coordinator-selected admission key |
| Identity transcript hash | `identity_signature_transcript_sha256` | string standard base64 of 32-byte SHA-256 | conditional, SPEC-026 §4.3 | hash of canonical initial frame, including rotation/recovery fields |

R-6.7.5 The coordinator generates `auth_attempt_id` at
`phase4-coordinator/internal/ws/server.go` (`authAttemptID := "auth-" +
s.newUUID()`, ~L1091). The binary MUST NOT
generate this value; it echoes the value received on `auth_challenge`
on the proof-stage frame per SPEC-010 v1.5 R-3.1.10.

R-6.7.6 If the binary re-sends `supported_models[]` or
`publishes_supported_models` on the proof-stage frame, the values MUST
be byte-identical to the initial-stage values per SPEC-010 v1.5
R-3.1.10.

#### 6.7.1.5. Coordinator-sent handshake frames — inbound schema carried here (reconciled v1.7)

The coordinator's two handshake responses carry fields that the shipped binary
**requires** but that no downstream spec fully names; SPEC-001 carries them as
transport owner of last resort (`CoordinatorClient.swift`):

**`auth_challenge` (C->P), after the initial-stage `auth_request`:**

| Field | JSON name | Type | Requiredness | Notes |
|---|---|---|---|---|
| Type | `type` | string `"auth_challenge"` | REQUIRED | else the binary aborts the handshake |
| Version | `version` | int `2` | REQUIRED | |
| Assigned ID | `assigned_id` | string | REQUIRED | coordinator-assigned session/provider id |
| Coordinator ECDH key | `coordinator_ecdh_public_key` | string | REQUIRED | SPEC-008 Tier-2 key agreement |
| Selected AEAD suite | `selected_aead_suite` | string | REQUIRED | e.g. `A256GCM` |
| Auth attempt ID | `auth_attempt_id` | string | REQUIRED | echoed on the proof frame |
| Bootstrap identity key | `bootstrap_identity_public_key` | string standard base64 | **conditional** | when present, the binary selects and persists the matching durable receipt-identity signing key for this bootstrap (SPEC-003 credential bootstrap pairing); absent otherwise |
| Admission identity key | `admission_identity_public_key` | string standard base64 | **conditional** | exact local key the coordinator requires for this proof; recovery challenges the staged recovery key |
| Admission identity generation | `admission_identity_generation` | positive int | **conditional** | authoritative generation before the proposed transition |

**Accepted `auth_response` (C->P), after the proof-stage frame** — the binary
requires **all** of:

- `type: "auth_response"`, `version: 2` (rejected otherwise);
- `status: "accepted"` (a non-accepted status is treated as a rejection);
- `tier2_session.encrypted_leg` with `enabled: true` and matching `alg` (the
  provider-selected AEAD) and `kid` (the session key id), optionally
  `response_chunk_plaintext_envelope: true` and
  `in_band_aead_rekey_v1: true` (§6.15.1). Absence of the latter keeps the
  authenticated epoch valid but the binary MUST reject in-band rekey frames;
- `catalog_compatible: true` **when the provider advertised a signed-catalog
  admission block** (i.e. `catalog_release_id` was sent). A catalog-bearing
  session whose `auth_response` lacks `catalog_compatible: true` is rejected by
  the binary. This boolean is not named by SPEC-010 (which leaves catalog
  signing out of scope) or SPEC-022; SPEC-001 carries it here.
- for signed CLI admission, `admission_identity_public_key` (authoritative active
  key), `identity_generation`, and `identity_admission_key_role` (`current`,
  `previous`, or `recovery`). The binary commits local Keychain mutation only when
  these authenticated fields match the staged transaction; previous-key admission is
  degraded and never overwrites local custody.

A spec-only coordinator MUST emit these fields or the shipped binary fails
admission.

#### 6.7.2.1. `pair_ot` and `claim_url` on accepted `auth_response` (NEW in v1.5)

The v2 proof-stage-accepted `auth_response` MAY include the same optional
pairing fields defined for `hello_ack` in §6.5.1. The example below is
**abbreviated** to the pairing fields only — a real accepted `auth_response`
also carries the required `version: 2`, `status: "accepted"`, `tier2_session`,
and (for catalog-bearing sessions) `catalog_compatible: true` per §6.7.1.5:

```json
{
  "type": "auth_response",
  "version": 2,
  "status": "accepted",
  "assigned_provider_token": "<64-hex-token>",
  "pair_ot": "<opaque-token>",
  "claim_url": "https://portal.example/claim?ot=<opaque-token>"
}
```

| Field | JSON type | Required | Encoding / meaning |
|---|---|---|---|
| `pair_ot` | string | No | Opaque pairing token matching `^[A-Za-z0-9_\-]{1,256}$`. |
| `claim_url` | string | No | HTTPS URL of the form `https://<portal-host>/claim?ot=<pair_ot>`. |

The reference coordinator wire struct is the existing `AuthResponse` in
`phase4-coordinator/internal/ws/messages.go`, with the additive Go fields:

```go
PairOT   string `json:"pair_ot,omitempty"`
ClaimURL string `json:"claim_url,omitempty"`
```

These fields are valid only on proof-stage-accepted `auth_response`
frames. They MUST NOT appear on `auth_challenge` frames or on
rejection-shaped `auth_response` frames; a rejected handshake carrying
usable pairing material is a protocol violation. The coordinator-side
conditions for including the fields on an accepted response are defined
by SPEC-003 v0.10 FR-C10.

Compatibility matches §6.5.1: pre-v1.5 Swift binaries ignore unknown
accepted-response keys, and v1.5 binaries treat absent fields from a v1.4
coordinator as empty optionals with no behavior change.

#### 6.7.3. Two opt-ins, four matrix cells

R-6.7.7 The binary MUST treat SPEC-010 catalog publication and
SPEC-011 warm swap as orthogonal opt-ins per SPEC-010 v1.5 R-3.6.1 /
R-3.6.4 and SPEC-011 v0.5 R-3.1.0 / R-3.3.0.

The cells below describe the `auth_request` **field content** in the mode where
the v2 handshake applies (WS-tunneled / credential-bootstrap — R-6.7.8). These
opt-ins do **not** select v2 vs legacy `hello`; the transport mode does. In
legacy HTTP-forwarding mode the equivalent catalog fields ride the `hello` frame.

| `--supported-models` | `--enable-warm-swap` | Behavior cell |
|---|---|---|
| unset | unset | LEGACY-EQUIVALENT: v2 `auth_request` initial-stage frame emits `supported_models: [model_id]` (single-entry) per SPEC-010 v1.5 R-3.6.2 / AC-19; `publishes_supported_models` is OMITTED per SPEC-010 v1.5 R-3.6.4 / AC-21; no `model_hash` or `loading` heartbeat fields per SPEC-011 v0.5 R-3.3.0; no control socket per SPEC-011 v0.5 R-3.1.0. This is the L-1 baseline cell: no NEW SPEC-010 or SPEC-011 surface beyond the single-entry catalog (which SPEC-010 v1.5 §4.1 establishes as observably indistinguishable from a pre-SPEC-010 binary on routing, `/v1/status`, and `/v1/models`). Buyer HTTP behavior is unchanged from SPEC-001 v1.2.4. |
| set | unset | SPEC-010 only: provider publishes the explicit catalog list per SPEC-010 v1.5 R-3.6.1, with `publishes_supported_models: true` (when `--publish-supported-models=true`) per SPEC-010 v1.5 R-3.6.4. No warm swap; no `model_hash` / `loading` heartbeat fields per SPEC-011 v0.5 R-3.3.0; no control socket per SPEC-011 v0.5 R-3.1.0. |
| unset | set | SPEC-011 only: warm swap enabled per SPEC-011 v0.5 R-3.1.0; heartbeat carries `model_hash` / `loading` per SPEC-011 v0.5 R-3.3.0 / R-3.3.1; effective catalog is `supported_models: [model_id]` (single-entry, from R-3.6.2 default resolution) and `publishes_supported_models` remains OMITTED per SPEC-010 v1.5 R-3.6.4 / AC-21. |
| set | set | BOTH: explicit catalog emitted per SPEC-010 v1.5 R-3.6.1 / R-3.6.4 and warm swap surfaces enabled per SPEC-011 v0.5 R-3.1.0 / R-3.3.0. |

> **Socket caveat (reconciled v1.7).** The "no control socket" phrasing in the
> two warm-swap-*unset* cells is scoped to the SPEC-011 warm-swap surface. A
> third orthogonal opt-in — **receipt rotation** (`--enable-receipts` with a
> provider ID + coordinator) — opens the *same* control socket independently of
> warm swap (R-6.9.1, `enableWarmSwap || receiptRotator != nil`). So a
> warm-swap-unset binary in receipts mode **does** have an open control socket
> (which answers `status_request` but rejects `switch_request`). "No control
> socket" holds only when neither warm-swap nor receipts is enabled.

#### 6.7.4. Back-compat with legacy hello

R-6.7.8 (reconciled v1.7) A v1.3 binary selects the first-connection handshake
**by mode**, not universally: a **WS-tunneled or credential-bootstrap**
connection uses the v2 `auth_request` two-stage handshake per SPEC-010 v1.5 §3.1
and R-3.1.1 through R-3.1.10; a **legacy HTTP-forwarding-mode** connection uses
the legacy §6.5 `hello` (`CoordinatorClient.swift` `connectAndRun()` selects on
`wsTunneledMode` / credential-bootstrap; the first-connect test confirms
`wsTunneledMode=false` sends `hello`). The SPEC-010 catalog / SPEC-011 warm-swap
opt-ins do not themselves force v2 — the transport mode does. The coordinator
accepts the v1 `hello` path unless encrypted-leg enforcement is enabled
(`server.go`).

R-6.7.9 (reconciled v1.7) The legacy `hello` handshake at §6.5 is the reconnect
mid-session path **only for legacy HTTP-forwarding-mode connections** (per
SPEC-011 v0.5 §3.8 / R-3.8.3, including WS drop reconnect after a
warm-swap-in-flight in that mode). A **WS-tunneled or credential-bootstrap**
connection instead re-runs the **full v2 `auth_request` challenge/proof
handshake on every reconnect** (`CoordinatorClient.swift` `connectAndRun()`); it
does not fall back to `hello`. The mode, not the connect/reconnect distinction,
selects the handshake.

R-6.7.10 A pre-v1.3 (v1.2.x) binary uses legacy `hello` on first
connect; the coordinator accepts both paths per SPEC-010 v1.5 §3.1 and
SPEC-011 v0.5 R-3.8.3 compatibility notes.

#### 6.7.5. SPEC-015 receipt pubkey initial-stage field (NEW in v1.6)

SPEC-015 v0.1.3 §7.2 adds the optional initial-stage field
`provider_receipt_public_key` to publish the provider's receipt
verification key for non-streaming inference receipts. When present,
the field value MUST be standard padded base64 of exactly 32 bytes of
ed25519 public key material. The coordinator parser MUST accept an
absent field so pre-v1.6 binaries continue to admit; an absent field
means the provider is not receipt-issuing for SPEC-015 v0.1.x.

The field is valid on the v2 `auth_request` initial-stage frame only.
The proof-stage field table in §6.7.2 is unchanged; the binary MUST NOT
echo `provider_receipt_public_key` on proof-stage frames. SPEC-015
v0.1.3 deliberately restricts this absorption to one additive field and
does not introduce any receipt-specific WebSocket control frame.

### 6.8. Warm-swap opt-in gate + runtime state machine (NEW in v1.3)

SPEC-011 v0.5 §2 L-1 locks the byte-identical default and L-2 locks
operator initiation. The §6.8 state machine and §6.10 heartbeat extension
activate ONLY when the operator invokes `serve` with `--enable-warm-swap`. In
disabled mode, the binary follows the SPEC-001 v1.2.4 synchronous-load path: the
current `ModelRuntime` actor populates a single immutable container at boot.
**Reconciled v1.7:** the §6.9 control *socket* itself is **not** exclusive to
warm-swap — receipt rotation opens the same socket independently (R-6.9.1). Only
the warm-swap *frames* and state machine are gated on `--enable-warm-swap`; a
receipts-only socket exists but rejects `switch_request`.

#### 6.8.1. ModelRuntime refactor (REQUIRED when warm swap enabled)

R-6.8.1 When `--enable-warm-swap` is enabled, the existing immutable
`let container` / `let modelID` / `let modelHash` fields in
`ModelRuntime` (`phase3-binary/Sources/macprovider-cli/ModelRuntime.swift`
lines 25-68, 86-147) MUST be refactored to actor-isolated mutable state
per SPEC-011 v0.5 R-3.2.1.

R-6.8.2 The actor MUST expose `currentContainer() -> ModelContainer`
for snapshot reads and `swap(new: ModelContainer, newID: String,
newHash: String)` for atomic replacement per SPEC-011 v0.5 R-3.2.1 and
R-3.2.4.

#### 6.8.2. State enumeration

R-6.8.3 Runtime state values are `ready`, `loading`, `draining`, and
`failed` with the semantics of SPEC-011 v0.5 R-3.2.3. The SPEC-011
v0.5 §3.2 state machine diagram is incorporated by reference and MUST
NOT be redrawn here.

#### 6.8.3. Inference-while-loading rejection

R-6.8.4 In `loading` or `draining`, NEW HTTP inference requests to the
binary MUST be rejected with HTTP 503 and OpenAI envelope
`{error: {type: "service_unavailable", code: "provider_loading"}}` per
SPEC-011 v0.5 R-3.2.3 and R-3.4.4. In-flight requests started in
`ready` MUST continue to completion using their snapshot reference per
SPEC-011 v0.5 R-3.2.2. This applies to both local and settlement-classified
HTTP inference, including the Responses adapter and token utilities. HTTP
admission MUST check the actual runtime state atomically with handle capture;
it MUST NOT use the relay's old-model-during-loading snapshot policy.
`GET /v1/capabilities` MUST report local inference and token utilities
unavailable during loading or draining. An already-captured HTTP handle keeps
its old snapshot and may finish normally.

#### 6.8.4. No-starve rule

R-6.8.5 The async load task MUST run on Swift task isolation distinct
from the WebSocket receive loop, the WebSocket send loop including
heartbeat emission, and the HTTP inference server accept loop per
SPEC-011 v0.5 R-3.2.5. Heartbeat MUST continue at the negotiated
cadence throughout `loading` and `draining`, anchoring SPEC-002 §11
J.1's v1.1.6 35s heartbeat-miss kill incident as cited by SPEC-011
v0.5 R-3.2.5.

#### 6.8.5. Rollback semantics

R-6.8.6 If async load fails, `current_container` remains unchanged,
state transitions `loading -> failed -> ready`, heartbeat emits
`loading: false` with the OLD `model_id` and OLD `model_hash`, the CLI
receives typed `switch_progress` with `state: "failed"` and REQUIRED
`reason`, and the CLI exits code 5 per SPEC-011 v0.5 R-3.2.6.

#### 6.8.6. Boot path unchanged

R-6.8.7 Startup-time synchronous load (`--model X` at boot) populates
`current_container` once and transitions directly to `ready` without
going through `loading` per SPEC-011 v0.5 R-3.2.7. This preserves
existing boot semantics and L-1 back-compat.

### 6.9. Control socket protocol (NEW in v1.3)

R-6.9.1 (reconciled v1.7) The serve process opens the control socket when
**either** `--enable-warm-swap` (SPEC-011 v0.5 R-3.1.0 / R-3.1.5) **or**
receipt-key rotation is enabled — the latter requires `--enable-receipts` with a
non-empty `provider_id` and a configured coordinator (`MacProviderCLI.swift`:
`enableWarmSwap || receiptRotator != nil`). The ≤ v1.6 "socket absent unless
`--enable-warm-swap`" wording was too narrow: it would make receipt rotation
impossible in receipts-only mode and understates when this same-EUID privileged
surface exists. The socket is absent only when **neither** warm-swap nor receipt
rotation is enabled. (The SPEC-011 warm-swap *frames* remain gated on
`--enable-warm-swap`. Note the detection nuance: the server answers
`status_request` **whenever the socket is open** — including receipts-only mode
(`ControlSocket.swift`), so `models list` against a receipts-only socket gets a
`status_response` and treats the socket as *present and responsive*, **not** the
§6.9.3 case-3 "warm-swap not enabled" path. There is in fact **no
machine-distinguishable "warm-swap disabled" result** on a receipts-only socket:
a `switch_request` is rejected with a **generic** error (`ControlSocket.swift`
returns `.other`; `models` prints only "switch rejected", `ModelsSubcommand.swift`),
which an operator *interprets* as warm-swap-not-enabled but which is not a
distinct status code. The `status_request` probe never surfaces it at all.)

The macOS-native default path is `$TMPDIR/macprovider-cli/ctl.sock`,
resolved via `FileManager.default.temporaryDirectory`, per SPEC-011
v0.5 R-3.1.5. Why not `$XDG_RUNTIME_DIR`: that variable is a Linux /
freedesktop convention and is not set on stock macOS; SPEC-011 v0.5
R-3.1.5 records the empirical platform check.

#### 6.9.1. Wire format

R-6.9.2 The control socket protocol is newline-delimited JSON and every
frame MUST include a REQUIRED `type` field per SPEC-011 v0.5 R-3.1.5.
Messages with missing or unknown `type` MUST be discarded, and the
receiver MUST close the connection with an error log line per SPEC-011
v0.5 R-3.1.5.

The SPEC-011 v0.5 R-3.1.5 field reference table is incorporated here:
`type`, `target_model_id`, `requested_at_ms`, `accepted`, `reason`,
`current_target`, `seconds_remaining`, `state`, `elapsed_ms`,
`current_model_id`, and `runtime_state` retain the requiredness and
enum constraints from SPEC-011 v0.5 R-3.1.5.

#### 6.9.2. Frame types

R-6.9.3 The binary MUST implement the SPEC-011 v0.5 R-3.1.5 frame
schemas for `switch_request`, `status_request`, `switch_ack`,
`switch_progress`, and `status_response`.

R-6.9.4 `switch_ack` frames MUST include the REQUIRED `type:
"switch_ack"` field and the REQUIRED `accepted` field per SPEC-011
v0.5 R-3.1.5 and R-3.7.3.

R-6.9.3a **Full frame inventory (reconciled v1.7).** SPEC-001 owns the
control-socket **transport** (§6.9.1 wire format, §6.9.4 permissions/
lifecycle); the `ControlSocketFrame` enum shipped in the binary
(`ControlSocket.swift`) carries **15** frame `type`s. The five above are the
SPEC-011 warm-swap set; the remaining ten were added by later specs and
their **semantics are owned by those specs** — SPEC-001 enumerates them here
for transport completeness but does not re-specify their behavior (the
cross-referenced spec governs on any conflict). A binary MUST accept/emit
only these `type`s and MUST reject unknown types per §6.9.1.

| `type` | Direction (app↔serve) | Owner spec | SPEC-001 §6.9 |
|---|---|---|---|
| `switch_request` | app → serve | SPEC-011 v0.5 | specced |
| `status_request` | app → serve | SPEC-011 v0.5 | specced |
| `switch_ack` | serve → app | SPEC-011 v0.5 | specced |
| `switch_progress` | serve → app | SPEC-011 v0.5 | specced |
| `status_response` | serve → app | SPEC-011 v0.5 | specced |
| `rotate_receipt_key_request` | app → serve | **SPEC-015** (receipt-key rotation); field `provider_id` | schema here (see note) |
| `rotate_receipt_key_result` | serve → app | **SPEC-015**; fields `status` (`accepted`/`rejected`/`committed_unconfirmed`), `accepted` (bool = `status==accepted`), conditional `error` | schema here (see note) |
| `metrics_request` | app → serve | **SPEC-025 §5.2** (App track) | transport only |
| `metrics_response` | serve → app | **SPEC-025 §5.2** (carries `ControlMetricsSnapshot`) | transport only |
| `pause_request` | app → serve | **SPEC-025** | transport only |
| `pause_ack` | serve → app | **SPEC-025** | transport only |
| `resume_request` | app → serve | **SPEC-025** | transport only |
| `resume_ack` | serve → app | **SPEC-025** | transport only |
| `shutdown_request` | app → serve | **SPEC-025** (carries `grace_seconds`) | transport only |
| `shutdown_ack` | serve → app | **SPEC-025** | transport only |

The receipt-key-rotation and App-track metrics/pause/resume/shutdown frames are the
App-track control surface (SPEC-015 / SPEC-025). Admission identity signing is not a
local-control operation: `macprovider-cli` owns the durable admission key and signs
the coordinator proof directly (SPEC-026 §4.3). None of these ten alter the §6.9.3
`models`-CLI detection precedence, which keys only on `status_response`.

**Peer authentication is EUID-only.** The control socket authenticates its peer
by matching effective UID (`ControlSocket.swift`), **not** by verifying it is
Malibu.app; any same-EUID local process can connect and may initiate receipt
rotation. Admission proofs and admission-key material never traverse this socket.
Hardening the receipt-rotation peer check is a carried follow-up.

**Receipt-rotation frame schema owner.** SPEC-015 §7.5 defines reconnect/Keychain
rotation semantics but **not** the local `rotate_receipt_key_*` request/result
wire schema, and SPEC-025 only names the pair; neither is sufficient for an
independent compatible implementation. SPEC-001 therefore carries the concrete
schema inline (request `provider_id`; result `status` ∈
{`accepted`,`rejected`,`committed_unconfirmed`}, `accepted` bool, conditional
`error`) as the transport owner of last resort until a downstream spec fully
specifies it.

**App-track frame schemas (SPEC-025) — carried here.** SPEC-025 §5.2 gives only
abbreviated signatures for the App-track control frames; the shipped
`ControlSocketFrame` codec (`ControlSocket.swift`) is the concrete schema, carried
here as owner of last resort:

- `metrics_request` — `{type}` (no payload).
- `metrics_response` — `{type}` plus these members (types from
  `ControlMetricsSnapshot.swift`; the decoder coerces via `NSNumber`, so integer
  fields tolerate fractional/boolean JSON with truncation rather than strictly
  rejecting): REQUIRED
  `earnings_usdc` (number/Double), `malibu_accrued` (number/Double),
  `uptime_sec` (int); OPTIONAL (omitted when nil) `gpu_c` (number/Double),
  `latency_p50_ms` (int), `requests_served_today` (int),
  `requests_served_all_time` (int), `requests_per_minute` (number/Double),
  `input_tokens_today` (int64), `output_tokens_today` (int64),
  `input_tokens_all_time` (int64), `output_tokens_all_time` (int64),
  `queue_depth` (int).
- `pause_request` / `resume_request` — `{type}` (no payload).
- `pause_ack` / `resume_ack` — `{type, accepted: bool}` plus optional
  `reason` (string).
- `shutdown_request` — `{type, grace_seconds: int}`; `shutdown_ack` — `{type}`.

**SPEC-001-R004 — Operator resume crosses a fresh-session boundary.** After a
successful local `resume_request`, the CLI MUST make the local provider ready,
publish an `operator_resumed` state update when an accepted coordinator session
exists, and close that accepted WebSocket so the ordinary reconnect loop performs
a fresh authenticated registration. It MUST NOT treat the old session's
provider-originated `ready` update as buyer-serving proof. Buyer-serving
readiness and any pending admission-boundary finalization MUST be derived from
the newly accepted session. Resume without an accepted coordinator session
MUST remain locally successful and reconnect through the ordinary loop.

#### 6.9.3. Detection precedence

R-6.9.5 The `models` CLI MUST use the SPEC-011 v0.5 R-3.1.5.x
three-case detection precedence: ENOENT exits 4 with
`"malibu-cli serve is not running on this host (no control socket
at <socket_path>)"`; ECONNREFUSED exits 4 with `"stale control socket
at <socket_path> (no listener); remove the file and restart serve"`;
connect-success plus missing `status_response` within 2s exits 4 with
`"serve is running but warm-swap is not enabled (or serve is
unresponsive); restart serve with --enable-warm-swap"`.

#### 6.9.4. Permissions and lifecycle

R-6.9.6 Socket parent directory mode MUST be `0700` and socket mode
MUST be `0600`; the socket opens on `serve` startup when `--enable-warm-swap`
**or** receipt rotation is enabled (R-6.9.1 reconciled v1.7) and closes on
`serve` shutdown per SPEC-011 v0.5 R-3.1.5. Stale-socket reclaim after
ECONNREFUSED requires operator removal of the socket file before restart per
SPEC-011 v0.5 R-3.1.5.x case 2. **Implementation note (v1.7):** the shipped
server sets these modes with `chmod` but does **not** check the return value —
it proceeds to listen even if `chmod` fails (`ControlSocket.swift`); the
independent EUID peer check (§6.9.2) is the load-bearing access control, with the
`0700`/`0600` modes as defense-in-depth.

### 6.10. Heartbeat extension (NEW in v1.3, additive when warm-swap opt-in is enabled)

§6.10 specifies what the BINARY emits. COORDINATOR-side handling,
including the hash-clearing REPLACEMENT for `ApplyHeartbeat` at
`phase4-coordinator/internal/pool/provider.go:411-432`, is covered by
the SPEC-002 v1.3.5 candidate per SPEC-011 v0.5 §6.2 and is NOT in
scope for SPEC-001 v1.3.

#### 6.10.1. Opt-in gating

R-6.10.1 The `model_hash` and `loading` heartbeat fields MUST be
emitted by the binary ONLY when `--enable-warm-swap` is enabled (per
R-3.1.0 of SPEC-011 v0.5); in disabled mode, both fields MUST be omitted
from the wire entirely per SPEC-011 v0.5 R-3.3.0. This preserves L-1
byte-identical default.

#### 6.10.2. Field definitions

R-6.10.2 `model_hash` MUST be a raw 64-character lowercase hex string
matching the output of `modelWeightArtifactManifestHash()` at
`phase3-binary/Sources/macprovider-cli/ModelRuntime.swift:294-325`
(which formats the SHA-256 of the artifact manifest via the
`hexString()` byte→hex helper at
`phase3-binary/Sources/macprovider-cli/ModelRuntime.swift:340`) per
SPEC-011 v0.5 R-3.3.1.

R-6.10.3 `loading: bool` MUST reflect the §6.8 state machine:
`true` in `loading` or `draining`, `false` in `ready`, per SPEC-011
v0.5 R-3.3.3 and R-3.2.3.

#### 6.10.3. Emission cadence

R-6.10.4 Heartbeat MUST continue at the SPEC-002 §7.1 negotiated
cadence throughout all state-machine states per SPEC-011 v0.5 R-3.2.5.
The `loading: true` transition is communicated by the first heartbeat
after state enters `loading`; the new `model_hash` is communicated by
the first heartbeat after atomic swap into `ready` per SPEC-011 v0.5
R-3.2.4 step 4.

#### 6.10.4. Hash source-of-truth on reconnect (WS drop)

R-6.10.5 (scope reconciled v1.7) After a WS drop mid-swap **in legacy
HTTP-forwarding mode**, the binary reconnects via legacy `hello` per SPEC-011
v0.5 §3.8 and R-3.8.3, and the `hello.model_hash` field MUST carry the hash of
the container currently referenced by `current_container` at reconnect time, not
the in-progress load target. (A WS-tunneled / credential-bootstrap connection
re-runs the v2 handshake on reconnect instead — R-6.7.9 — and communicates the
same `model_hash` continuity via the post-reconnect heartbeat, not a `hello`.)
If the swap was mid-`loading` when the WS dropped, the load continues
independently of the WS; on reconnect `hello.model_hash` is the OLD
hash, and the next post-reconnect heartbeat carries the new hash once
the swap completes per SPEC-011 v0.5 R-3.8.3.

### 6.11. Concurrent switch + WS drop policies (NEW in v1.3)

#### 6.11.1. Concurrent operator-pushed switch

R-6.11.1 If `models switch <Y>` arrives while a prior `models switch
<X>` is still in `loading` or `draining`, the serve process MUST reply
with typed `switch_ack` `{type: "switch_ack", accepted: false, reason:
"loading_in_progress", current_target: "X"}` per SPEC-011 v0.5 R-3.7.1.
The CLI MUST exit code 3 per SPEC-011 v0.5 R-3.1.2.

R-6.11.2 The serve process MUST NOT queue the second switch per
SPEC-011 v0.5 R-3.7.2.

#### 6.11.2. WS drop mid-load

R-6.11.3 WS drop MUST NOT abort an in-flight load; the in-process state
machine continues independently of WS connectivity per SPEC-011 v0.5
R-3.8.1 and R-3.8.5.

R-6.11.4 (scope reconciled v1.7) **In legacy HTTP-forwarding mode**, reconnect
uses legacy `hello` per SPEC-011 v0.5 R-3.8.3, not v2 `auth_request`, carrying
the same `provider_id` identity and the OLD `model_hash` while the load remains
in progress, using the §6.10.4 source-of-truth rule per SPEC-011 v0.5 R-3.8.3. A
**WS-tunneled or credential-bootstrap** connection instead re-runs the full v2
`auth_request` handshake on reconnect (R-6.7.9 / R-6.10.5) and carries the same
`model_hash` continuity on its post-reconnect heartbeat rather than via `hello`.

#### 6.11.3. Cooldown soft guard

R-6.11.5 The CLI tracks last-switch timestamp at the macOS-native state
file path defined by §6.2 `--switch-state-path`; default cooldown window
is 10s. v1.3 stated that `--force` suppresses ONLY this soft guard;
v1.4 §6.13 extends `--force` to also bypass the new fit guard.
SPEC-011 v0.5 R-3.1.4 and R-3.1.3 references are unchanged at the
SPEC-011 layer.

---

### 6.12. Ownership server-pushed frames (NEW in v1.5)

SPEC-001 v1.5 defines two coordinator-to-provider ownership frames on
the existing server-push WebSocket channel used by §6.5 coordinator
commands and status coordination. `ownership_event` reports a concrete
ownership metadata change. `ownership_status` reports current ownership
status hints that do not themselves represent a completed ownership
change.

#### 6.12.1. `ownership_event`

`ownership_event` is a coordinator-to-provider frame on the existing
server-push WebSocket channel used by §6.5 coordinator commands and
status coordination. It notifies a connected binary that ownership
metadata for its `provider_id` changed in the coordinator.

```json
{
  "type": "ownership_event",
  "provider_id": "p_01HK4Z3VYE...",
  "github_login": "octocat",
  "event": "bound"
}
```

| Field | JSON type | Required | Description |
|---|---|---|---|
| `type` | string | Yes | Exactly `"ownership_event"`. |
| `provider_id` | string | Yes | Provider identifier whose ownership metadata changed. |
| `github_login` | string | Yes | GitHub login associated with the ownership change. |
| `event` | string | Yes | `"bound"` or `"unbound"`. |

`event: "bound"` is the v1.5 value consumed by the current downstream
GitHub-auth flow. `event: "unbound"` is reserved for a post-v1.5
operator-unlink flow; v1.5 binaries that receive `"unbound"` SHOULD log
the event and otherwise ignore it unless a later spec defines local
cleanup behavior. The coordinator-side conditions for emitting each
variant are defined by SPEC-003 v0.10 FR-C10; SPEC-001 v1.5 defines the
frame shape only.

Forward compatibility: a pre-v1.5 binary that does not decode
`ownership_event` SHOULD handle it as an unknown coordinator message
using the existing §6.5 `nak code=unknown_message_type` extensibility
path while continuing to heartbeat and serve traffic.

#### 6.12.2. `ownership_status`

`ownership_status` is a coordinator-to-provider status frame for
ownership-related hints that are not ownership changes. It carries the
`needs_claim` signal defined in §6.5.2.

```json
{
  "type": "ownership_status",
  "provider_id": "p_01HK4Z3VYE...",
  "needs_claim": true
}
```

| Field | JSON type | Required | Description |
|---|---|---|---|
| `type` | string | Yes | Exactly `"ownership_status"`. |
| `provider_id` | string | Yes | Provider identifier whose ownership status is described. |
| `needs_claim` | boolean | No | Optional claim-needed hint. Absent means `false`; see §6.5.2. |

`ownership_status` MUST NOT carry `github_login` because it does not
assert a GitHub owner. The coordinator-side conditions for emitting this
frame are defined by SPEC-003 v0.10 FR-C10; SPEC-001 v1.5 defines the
frame shape only.

Forward compatibility: a pre-v1.5 binary that does not decode
`ownership_status` SHOULD handle it as an unknown coordinator message
using the existing §6.5 `nak code=unknown_message_type` extensibility
path while continuing to heartbeat and serve traffic.

### 6.13. `models switch` RAM fit guard (NEW in v1.4)

**R-6.13.1 Verdict tiers.** Before the CLI sends `switch_request` over
the control socket, it MUST evaluate the local fit verdict for the
target model id against the host's physical RAM (via Foundation's
`ProcessInfo.physicalMemory`, rounded up to whole GB). Weights are
estimated from the model id using the same name-parsing rules as the
installer (SPEC-003 v0.9 FR-D2.1 step 4): a "NxMB" Mixture-of-Experts
prefix takes precedence over a plain `[0-9]+(\.[0-9]+)?B` suffix; the
quantization byte cost is inferred from `4bit|q4` (0.5 B/param),
`8bit|q8` (1.0), `bf16|fp16|-f16` (2.0), or 2.0 as the unknown-quant
fallback.

The verdict has four cases:

| Verdict | Condition | Default action without `--force` |
|---|---|---|
| `.fits` | `ramGB >= estGB + 6` | silent, proceed |
| `.tight` | `ramGB >= estGB + 2` and not `.fits` | stderr warning, proceed |
| `.wontFit` | otherwise | stderr error, `ExitCode(2)`, do not proceed |
| `.unknown` | model id name cannot be parsed | see R-6.13.3 |

The headroom constants 6 GB (comfortable) and 2 GB (tight) MUST equal
the SPEC-003 v0.9 FR-D2.1 step 4 constants. Drift between the two
surfaces is a SPEC violation.

**R-6.13.2 `--force` override.** When `--force` is set, `.wontFit`
MUST log a one-line warning to stderr and proceed; `.tight` MUST be
silent (consistent with `--force` meaning "I know what I'm doing,
don't shout"); `.fits` is silent as before.

**R-6.13.3 `.unknown` fail-closed for HF-shape ids.** When the parser
cannot extract a size from the target id, the binary MUST inspect the
id shape:
- If the id contains `/` and does not start with `.` or `/` (i.e. it
  looks like a HuggingFace `org/name` reference), `.unknown` MUST
  fail closed with `ExitCode(2)` unless `--force` is set. This blocks
  malicious or oddly-named oversized HF repos from bypassing the
  guard silently.
- Otherwise (synthetic test IDs, local paths starting with `./` or
  `/`, single-segment names), `.unknown` MUST log a one-line note
  ("skipping fit check") and proceed.

**R-6.13.4 Ordering.** The fit guard MUST run AFTER
`SupportedModels.validate` (so an out-of-catalog id is rejected with
the catalog error, not a fit error) and BEFORE the cooldown soft
guard (so a `.wontFit` fails before we burn the cooldown window).

**R-6.13.5 Output discipline.** All fit-guard messages MUST go to
stderr. Stdout of `models switch` is reserved for the existing
control-socket progress lines per §6.9.

---

### 6.14. `models browse` subcommand (NEW in v1.4)

**R-6.14.1 Action.** `malibu-cli models browse` performs an
unauthenticated GET against the HuggingFace API at
`https://huggingface.co/api/models` with the following query params:

- `author=mlx-community` (fixed in v1.4; future revisions MAY add
  `--author` and `--all-authors` flags per the SPEC-001 v1.4 change
  log architect MAJOR-1 forward-looking note)
- `sort=downloads`
- `direction=-1`
- `limit=<--limit>`
- `search=<--family>` (omitted if `--family` is unset)

**R-6.14.2 Flags.**

| Flag | Type | Default | Constraint |
|---|---|---|---|
| `--family` | string | unset | substring search, passed verbatim |
| `--limit` | int | 30 | `1 <= N <= 200`; violations exit code 2 |
| `--fits-only` | flag | off | drop rows where verdict is not `.fits` |
| `--max-gb` | int | unset | when set, MUST be `> 0`; drops rows whose estimated GB exceeds the cap |

**R-6.14.3 Authentication.** If the `HF_TOKEN` environment variable
is set and non-empty, the request MUST carry
`Authorization: Bearer <HF_TOKEN>`. The underlying `URLSession` MUST
refuse cross-origin redirects (different scheme or host than the
original request) to prevent the bearer header from leaking on an
HF or edge 3xx to an attacker-controlled origin.

**R-6.14.4 Status code routing.** Response status is routed as:

| Status | CLI behavior |
|---|---|
| 200 | parse JSON, annotate with fit verdict, render |
| 401, 403 | exit code 4, stderr advises setting `HF_TOKEN` |
| 429 | exit code 4, stderr advises retry-after-a-minute |
| other | exit code 4 with the numeric status |
| network error (DNS / TLS / offline / timeout) | exit code 4, one-line `localizedDescription` |

**R-6.14.5 Resource limits.** The CLI MUST set a request timeout
(default 15 s) and resource timeout (default 30 s) on the
`URLSession` configuration. v1.4 hardcodes both; future revisions
MAY expose them as flags.

**R-6.14.6 Output.** Stdout receives a tab-separated table with
columns `model_id`, `est_gb`, `fit`. The `fit` column is one of the
stable strings `fits`, `tight`, `wont_fit`, or `unknown`. Stderr
receives a one-line summary (`N models on a M GB Mac` or
`no models match the current filters on a M GB Mac`).

**R-6.14.7 Output sanitization.** HF-returned ids are user content
(anyone can publish to HuggingFace). Before rendering, the CLI MUST
replace U+0000–U+001F and U+007F in the id with U+FFFD so a
malicious model name cannot break the TSV layout (embedded tab or
newline) or paint terminal escape sequences. Characters at U+0080 and
above MUST pass through unchanged.

**R-6.14.8 Module placement.** v1.4 places the `HFClient` and
`ModelFit` types in the existing `MacProviderCore` library next to
`SupportedModels`. A future revision SHOULD extract these into a
`MacProviderModelCatalog` target once the next consumer set lands —
expected drivers include download-at-switch with byte-accurate
sizing (via `/api/models/<id>` per-id metadata), multi-model
`supported_models` mutation, and a gated-repo flow via `HF_TOKEN`
at switch time. The catalog target is named here so reviewers of
future PRs can refer to a stable concept, but the boundary is not
yet enforced at the package level.

### 6.14a. Model command taxonomy and legacy JSON compatibility oracle (BYOM preflight)

SPEC-001 owns the provider CLI command taxonomy and the legacy Malibu
model-management compatibility surface. SPEC-046 and SPEC-047 may reserve new
BYOM behavior, but they MUST NOT silently redefine these live commands,
capabilities, manifest tokens, or fallback assumptions.

For compatibility with shipped CLI/Malibu model management, the accepted
compatibility oracle is:

- `specs/design/BUILD_SPEC_953_MALIBU_MODEL_SWITCHING.md` sections
  BS953-DC001A through BS953-DC001C for the legacy JSON command envelopes.
- The checked-in Swift CLI wire tests for `models_list.v1`,
  `models_browse.v1`, `model_catalog_error.v1`, `model_switch_event.v1`, and
  `model_adoption_event.v1`.
- The checked-in Malibu capability manifest for `model_catalog_json_v1` and
  the command-schema tokens `models list.v1`, `models browse.v1`,
  `model_catalog_error.v1`, `models switch.v1`, and
  `models adopt-recommendation.v1`.
- The BYOM contract-lock regression test that asserts the exact strings above
  remain present before `models discover`, `models evaluate`, `models offer`,
  or `models admission` ships provider-visible behavior.

The exact v1 taxonomy is:

| Command | Authority | Output / behavior boundary |
|---|---|---|
| `models list` | SPEC-001 plus BUILD_SPEC_953 BS953-DC001B | Current MacProvider runtime / installed serving model management. `--json` emits `schema_version: "models_list.v1"` under capability `model_catalog_json_v1`. Rows may carry an `action_model_id` only when the model is a real CLI action target. |
| `models switch` | SPEC-001 plus BUILD_SPEC_953 BS953-DC001B / BS953-R014 | Launchd-managed switch of the installed serving model with CLI-owned RAM/cooldown preflight. `--json` emits `schema_version: "model_switch_event.v1"` under capability tier `model_ready_switch_v1` (command-schema token `models switch.v1`). A live runtime-mutation command; SPEC-046/047 MUST NOT redefine it or reuse its schema token for BYOM discovery/admission. |
| `models adopt-recommendation` | SPEC-001 plus BUILD_SPEC_953 BS953-R015 | One-tap adoption of a signed autotune recommendation into a launchd-managed switch transaction. `--json` emits `schema_version: "model_adoption_event.v1"` under capability tier `model_recommendation_apply_switch_v1` (command-schema token `models adopt-recommendation.v1`). A live runtime-mutation command; SPEC-046/047 MUST NOT redefine it or reuse its schema token for BYOM discovery/admission. |
| `models browse` | SPEC-001 plus BUILD_SPEC_953 BS953-DC001C | Signed MacProvider/HuggingFace MLX catalog browsing and fit annotation. `--json` emits `schema_version: "models_browse.v1"` under capability `model_catalog_json_v1`. Browse rows are advisory and MUST keep `action_model_id: null` and `actionable: false`. |
| `models discover` | SPEC-046 | Provider-local BYOM inventory across supported adapters. JSON MUST use `schema: "provider_byom_discovery.v1"` and MUST NOT be decoded as `models_browse.v1` or as a signed catalog row. |
| `models evaluate` | SPEC-046 | Bounded local evaluation for a discovered candidate. JSON MUST use the SPEC-046 evaluation envelope and MUST NOT mutate production serving config or coordinator state. |
| `models offer --dry-run` | SPEC-047 | Local/coordinator preflight explanation without submitting state. JSON MUST use `schema: "model_admission_offer_dry_run.v1"`. |
| `models offer` | SPEC-047 | Provider-signed offer submission to the coordinator. Submission authority requires SPEC-047 signing, replay, privacy, and state-machine checks. |
| `models admission status` | SPEC-047 | Coordinator-backed admission readback. JSON MUST use `schema: "model_admission_status.v1"` and consume, not infer, coordinator admission state. |
| `models admission withdraw` | SPEC-047 | Provider-initiated withdrawal of a previously offered or admitted candidate. JSON MUST use `schema: "model_admission_withdraw.v1"` and append a SPEC-047 withdrawal event without deleting local artifacts. |

**Earning-verdict-first human output (BYOM provider surface).** For the
BYOM commands `models discover`, `models evaluate`, `models offer` (including
`--dry-run`), and `models admission status`, the provider-facing human
(non-`--json`) rendering of each candidate MUST lead with exactly one plain
earning-verdict line, deterministically mapped from the
`provider_guidance.earning_path_class` of that candidate, before any
machine-state, capability, or price detail. The `provider_guidance` object
shape and its closed `earning_path_class` enum are defined by SPEC-046-R003 and
carried through the SPEC-047-R002 offer/status envelopes; `models discover` and
`models evaluate` MUST render the verdict from that same `earning_path_class`
(for a purely local candidate that is `local_inventory_only`) and MUST NOT defer
the verdict line until admission or dry-run logic exists:

- `settlement_capable` -> **"Eligible to earn on qualifying settled requests"**.
- `not_earning_yet_catalog_or_receipt_path_exists` -> **"Not earning yet — "**
  followed by the single concrete next action from
  `provider_guidance.next_action`.
- `no_earning_path_in_v0_1` -> **"Can't earn in this release"**.
- `local_inventory_only` -> **"Local only — not offered to the network"**.

The verdict line is a v0.1 slice-1 contract requirement, not a later Malibu
surface concern; the 12 machine admission states remain in `--json` unchanged.
The `local_only` admission state is not readiness evidence and MUST NOT by itself
be rendered as prepared, installed, ready, reachable, or usable. Any such claim
MUST come from independently validated readiness/runtime fields for that same
candidate and projection.
Its exact English source state meaning is **Retained as local inventory only;
this admission state does not claim the model is prepared, installed, ready,
reachable, or usable.** The exact English source meanings for source-aware
`not_offered` are **Coordinator offer state is unavailable or has not been
queried.** for `local_default:not_offered` and **Coordinator reports no active
network offer for this model.** for `coordinator:not_offered`. Local-default
rendering MUST NOT assert that no offer has ever existed. Every shipped
localization and accessibility fixture MUST preserve those source-aware
meanings while keeping readiness claims dependent on the independent evidence
above.
Provider-facing human output MUST NOT imply earning from a candidate whose
`earning_path_class` is `no_earning_path_in_v0_1` or `local_inventory_only`,
consistent with SPEC-047-R004. Malibu and the CLI human surface MUST source the
verdict from `earning_path_class`; they MUST NOT re-derive an earning claim from
runtime-reported model names, provider-proposed prices, or admission state alone.
The `settlement_capable` verdict states only that the provider/candidate pair is
eligible to participate in positive settlement when a later request satisfies
every route-time and receipt predicate. It MUST NOT imply that the model is
prepared, serving, receiving demand, currently generating income, or guaranteed
to produce a qualifying settled request.

Malibu MUST continue to treat absence of `model_catalog_json_v1`, malformed
legacy envelopes, missing command-schema manifest tokens, or stale local-status
capabilities as a fallback condition for the legacy static/current-model UI.
Malibu MUST NOT inspect local runtime files, model caches, or BYOM adapter
endpoints directly to bridge a missing CLI capability.

New provider-visible model-command PRs MUST include tests proving that:

- `models list` and `models browse` keep their existing JSON schema values,
  manifest tokens, and non-actionability/actionability boundaries.
- Browse/catalog rows cannot be confused with SPEC-046 BYOM candidates.
- `provider_byom_discovery.v1`, `model_admission_offer_dry_run.v1`,
  `model_admission_status.v1`, and `model_admission_withdraw.v1` remain
  separate schema values owned by their respective specs.
- Old Malibu/current-model fallback behavior remains available when capability
  negotiation does not prove the exact required tier.

### 6.14b. Catalog-economics transaction invocation (Build 1 authority)

**SPEC-001-R003 - Catalog-economics transaction invocation.**

The installed CLI owns all catalog-economics reads and mutations. Each
generation has three required advertisement values: selection capability
`model_catalog_economics_v1`, command token `models catalog-economics.v1`, and
schema companion `model_catalog_economics.v1` for v1; and
`model_catalog_economics_v2`, `models catalog-economics.v2`, and
`model_catalog_economics.v2` for v2. The schema companion is required
compatibility evidence and never selects a generation alone. A manifest tier
MUST be keyed byte-for-byte by the selection capability and MUST place that
selection capability in `local_status_capabilities`. It MUST place the command
token and schema companion in `command_schemas`, with all other tier
prerequisites preserved. A manifest MAY declare v1 and v2 in
separate complete tiers. Fresh local status is a flat set and a serving CLI
MUST advertise exactly one complete three-value generation trio while omitting
all three values of the other generation.

Generation parsing is limited to exact values in the three namespaces whose
strings begin `model_catalog_economics_v`, `models catalog-economics.v`, or
`model_catalog_economics.v`. Any other value beginning one of those prefixes,
any missing trio member, mixed or dual generations in flat status or within a
single tier, category misplacement, stale status, or disagreement between the
status trio and available complete manifest tiers is malformed and permits no
catalog-economics call. Unrelated existing capability and schema values outside
those namespaces MUST NOT invalidate negotiation. A CLI MUST NOT select a
response generation from caller identity, terminal state, environment, or
request timing. A CLI advertising the exact v2 trio MUST accept
exactly these public forms:

```text
malibu-cli models catalog-economics --json
malibu-cli models catalog-economics --run <transaction-id> --json
malibu-cli models catalog-economics --cancel <transaction-id> --json
```

`--run` and `--cancel` are mutually exclusive, each occurs at most once, and
each takes exactly one nonempty transaction ID produced by the current
projection. `--json` is required in all three forms. Positional modes or IDs,
aliases, extra positionals, duplicate options, unknown options, and a detached
or background option MUST fail before state or network access. Option order is
not semantically significant. These forms are non-interactive even on a TTY:
they MUST NOT prompt, emit ANSI styling, or alter their machine envelope based
on terminal detection. Provider confirmation occurs in Malibu before `--run`.
The read form writes one
`model_catalog_economics.v2` object. The run form remains attached and writes
only `model_catalog_transaction_event.v1` JSON lines. The cancel form is a
short-lived process and writes exactly one
`model_catalog_transaction_cancel_ack.v1` object. Machine output is stdout;
bounded diagnostics are stderr.

Exit status is closed for these forms: `0` means a valid read, a terminal
`succeeded` run event, or a syntactically valid cancellation acknowledgement;
`2` means invalid grammar, unsupported capability/schema, or malformed input
rejected before work; `3` means the referenced action is semantically stale,
unavailable, or conflicts after immutable action-identity validation and after
the initiating run process has become the attached non-live failure worker;
`4` means signed authority, root,
network, transfer, or resource admission failed; `5` means verification,
publication, cleanup, recovery, or internal processing failed after worker
start; `124` means the worker emitted terminal `timed_out`; and `130` means it
emitted terminal `cancelled`. The cancellation acknowledgement's outcome, not
its exit status, distinguishes `recorded`, `already_recorded`, `terminal`,
`not_active`, `stale`, and the bounded lock-acquisition outcome `busy`. A
syntactically valid `busy` acknowledgement exits 0, echoes the validated
transaction ID, carries a null attempt ID, and makes no marker or phase
mutation, as defined by SPEC-044.

Only the attached run worker may allocate `event_sequence` or emit transaction
events. After syntax/framing and immutable projected-action identity validation,
but before semantic freshness, availability, or conflict checks, a valid run
creates a fresh attempt and enters SPEC-044 v0.2.10's bounded
`failure.lock`-then-`cancel.lock` lifecycle.
For exit 3 it MUST durably write the bounded private non-live
`model_catalog_failed_dispatch.v1` record before emitting exactly one terminal
`failed` event at sequence 1. That record carries the validated transaction,
kind, immutable event model key, root locator/identity, tuple and projection
binding, fresh attempt, and error code; it creates no active attempt, marker,
network/staging work, model/adoption/runtime mutation, or incumbent displacement.
Conflict reporting is not a second active worker. All failed-dispatch creation,
compaction, eviction, recovery, and cancel-visible reads use the exhaustive
SPEC-044 v0.2.10 lock graph. A failure-only path takes `failure.lock` then
`cancel.lock`; a normal or recovery path takes `operation.lock`, then
`failure.lock`, then `cancel.lock`. Failure-only failure-then-cancel uses one
total `CLOCK_MONOTONIC_RAW` deadline. A successful nonblocking
`operation.lock` acquisition starts one new total deadline for the normal
operation-then-failure-then-cancel phase. In either phase both subordinate locks
must be held strictly before 2.000 seconds. Otherwise the process releases every held lock,
writes exactly `{"error_code":"dispatch_state_busy"}` plus LF to bounded
stderr, writes no stdout event, exits 5, and makes no durable, model, or network
mutation. This result occurs before durable worker attachment and is outside
semantic exit 3. Failed records share the existing 256-record bounded history.
Crash recovery compacts durable failure records without
fabricating stdout or replaying work. The cancel process MUST NOT emit, merge,
or synthesize an event and MUST NOT kill the worker. No `models transactions`
family, public transaction-status
schema, public crash or late-cancellation state, authority-refresh frame,
daemon, background service, or new control-socket frame is part of this
contract. A v2-capable Malibu invokes the unchanged read form only after
observing an exact v2 trio in fresh flat local status and a complete,
correctly categorized v2 manifest tier. Otherwise it invokes v1 only after the
equivalent exact v1 status trio and v1 manifest-tier proof, and otherwise uses
the legacy static fallback without a catalog-economics call. The current v1
manifest plus current v1 status therefore selects v1; a new Malibu retaining a
complete v1 tier selects v1 with the old CLI; the current v1-only Malibu plus a
v2-only CLI falls back; and a new complete v2 manifest tier plus exact v2
status trio selects v2. No supported trio, a capability, command token, or
schema companion without both other members, any partial generation, either
partial generation combined with a value from the other generation, dual
generations in flat status or within one tier, any other mixed-generation or
unrecognized generation-namespace set, category misplacement, stale local-
status evidence, a missing matching manifest tier, or disagreement between
manifest and local status is malformed. Unrelated values outside the three
generation namespaces remain valid. Every malformed case
MUST show only the static current-model card with no error indicator, no retry,
and no read, run, cancel, action, or economics. Only a projection request
launched after one valid complete matching generation trio that then fails,
times out, or returns malformed output shows exact English source warning
**model catalog unavailable**, warning code `projection_unavailable`, and retry,
with no action or economics.
Therefore an old v1 Malibu paired with a new v2-only CLI makes no
catalog-economics call and uses its static fallback, while a new Malibu
retaining the complete v1 tier paired with an old v1-only CLI requests and
strictly decodes v1 without attempting v2 actions. Partial, conflicting,
category-misplaced, or dual-generation advertisement is malformed
and uses the static fallback with no mutation call. Production-boundary tests
MUST launch the built CLI through Malibu's production process adapter and prove
the complete matrix below, including exact stdout, stderr, exit status, and strict
decoder behavior. Clients lacking the exact v2 generation trio and matching
manifest tier retain the existing fallback and MUST NOT invoke the v2 mutation
options. SPEC-044 v0.2.10
owns the
projection, event, cancellation-acknowledgement, preparation-copy, action, and
storage-accounting contracts.

The production-boundary compatibility matrix MUST use byte-exact manifest and
flat-status fixtures and include, for each v1 and v2, the complete correctly
categorized trio and one-fault removal of each trio member. It MUST include
one-fault category misplacement of each manifest member, addition of one
opposite-generation member, both complete generations in flat status, every
mixed-generation partial set, one unrecognized value in each of the three
generation namespaces, stale local-status capabilities, a missing matching
manifest tier, and manifest/local-status disagreement in both directions. It
MUST also add unrelated existing capability and schema values and prove they do
not change a valid selection. The fixtures MUST prove current manifest/current
v1 status, new Malibu/old v1 CLI, current Malibu/new v2-only CLI, and a new v2
manifest/status trio. Only a valid matching v1 or v2 trio may launch a catalog-
economics read. All advertisement
negatives MUST prove the static card, no error indicator, no retry, zero
catalog-economics process launches, and zero mutation calls. Projection
failure, timeout, and malformed response after each valid trio MUST separately
prove the unavailable warning/retry state and no action or economics.

The production process adapter MUST bound every machine-output path. A read
projection stdout object is capped at 4,194,304 bytes and a cancellation
acknowledgement at 4,096 bytes. Run stdout MUST be decoded incrementally as
UTF-8 JSONL without retaining whole-worker output; a partial line MUST be
rejected as soon as it exceeds the SPEC-044 16,384-byte line cap. Stderr
retention is capped at 65,536 bytes while the pipe continues to drain and
discard excess bytes. Decoded event delivery MUST use a fixed-capacity queue
with terminal capacity reserved and the coalescing/rate/backpressure contract
owned by SPEC-044; it MUST NOT enqueue an unbounded MainActor task per line.
Catalog refresh reads use app-owned request generations or serialization so an
older completion cannot replace a newer projection. Cancelling a superseded
refresh MUST NOT terminate, detach, or stop reading an already attached action
worker.

### 6.15. Additive coordinator-wire surface reconciled in v1.7 and extended in v1.8

Between SPEC-001 v1.6 (2026-06-22) and the current binary (`binary_version`
1.8.32) the coordinator↔binary wire gained fields and frames that later specs
own but that transit the SPEC-001 binary. SPEC-001 enumerates them here for
wire completeness; **the cross-referenced spec owns the semantics** and governs
on any conflict. All are additive — a coordinator that ignores an unknown field
sees pre-v1.7 behavior. (This section is §6.15 — it follows the existing §6.12
"Ownership server-pushed frames", §6.13, and §6.14; the earlier v1.7 draft
mis-numbered it §6.12 and collided with the ownership section.)

#### 6.15.1. `auth_request` fields (beyond §6.7.1)

Builder: `CoordinatorClient.swift` (`authInitialMessage` for the initial stage,
plus `appendCatalogAdmissionMetadata`).

Initial-stage fields:

- `tier2_capabilities.response_chunk_plaintext_envelope: true` — a 4th sub-field
  beyond the §6.7.1 `{encrypted_leg, attestation, aead_suites}` schema. SPEC-008
  defines only the first three capability fields, so SPEC-001 carries this one as
  transport owner of last resort (schema below).
- `tier2_capabilities.relay_blind_settlement_receipt_v1: true` — (v1.9.28)
  provider support for the SPEC-001-R005 relay-blind settlement wire and the
  SPEC-015 §N.13 receipt. Advertise-only; the coordinator does not echo it.
- `tier2_capabilities.in_band_aead_rekey_v1: true` — provider support for the
  single-WebSocket four-frame fresh-epoch handoff in SPEC-008 v0.5 §6.9. The
  coordinator confirms selection at
  `tier2_session.encrypted_leg.in_band_aead_rekey_v1: true`; the binary MUST
  accept rekey frames only after that confirmation.
- `credential_bootstrap: true` — provider opt-in to the provisional
  credential-bootstrap / TOFU token-mint path (**SPEC-003** open onboarding,
  FR-C9 / `allow_tokenless_provisional_bootstrap`). SPEC-026 §4.3 does **not**
  define this flag — it owns only the identity-signature binding it pairs with.
- `referral_code: <string>` — OPTIONAL untrusted admission input from the
  CLI-owned onboarding journal. It MUST be omitted outside a referral attempt,
  bounded to the SPEC-034 code limit, and redacted from logs. Its presence never
  grants admission by itself.
- Signed-catalog admission block: `catalog_release_id`, `catalog_policy_version`,
  `catalog_candidate_sha256`, `catalog_signer_key_id`, `catalog_row_identity`
  (**SPEC-010 / SPEC-022** signed-catalog admission). This block is **also**
  appended to the legacy `hello` frame (`CoordinatorClient.swift`), not only to
  the initial-stage `auth_request`. Neither SPEC-010 (which leaves catalog
  *signing* out of scope) nor SPEC-022 (which delegates hash authority to
  SPEC-008) defines this block's wire schema, so SPEC-001 carries it (schema below).

**`response_chunk_plaintext_envelope` — schema carried here (SPEC-008 owns only
the capability bit).** The provider advertises the capability `true` in the
initial-stage `tier2_capabilities`. The coordinator confirms it in the
**auth-response** at `tier2_session.encrypted_leg.response_chunk_plaintext_envelope:
true` (`CoordinatorClient.swift`). When confirmed, each encrypted
`inference_response_chunk` wraps its plaintext in an inner JSON envelope
**before** AEAD sealing: `{ "type": "inference_response_chunk_plaintext", "seq":
<int>, "data": <string> }` (serialized with Foundation `JSONSerialization`
`.sortedKeys` — lexicographic key ordering, **not** full RFC 8785 JCS —
`Tier2ProviderSession.swift`); when
not confirmed, the sealed plaintext is the raw UTF-8 string with no envelope.

**Signed-catalog admission block — schema carried here.** Five **independent
optional strings** (`catalog_release_id`, `catalog_policy_version`,
`catalog_candidate_sha256`, `catalog_signer_key_id`, `catalog_row_identity`;
`CoordinatorClient.swift`). None is individually required; the provider emits any
partial subset that is populated, subject to model-match and
catalog-invalidation guards (a field is dropped if its catalog admission was
invalidated). A coordinator MUST treat each field as independently optional.

Proof-stage `auth_request` (the second handshake message) can additionally
carry `credential_bootstrap` and the same `referral_code` (**SPEC-003**
FR-C9/FR-C9.7), `identity_signature`, and
`identity_signature_transcript_sha256` (**SPEC-026 §4.3** identity binding;
`CoordinatorClient.swift`).

#### 6.15.2. Heartbeat fields (beyond §6.5 / §6.10)

Builder: `CoordinatorClient.swift` heartbeat frame.

- `hardware_summary` — optional provider-reported hardware descriptor consumed
  as a **display-capacity fallback** through the **SPEC-017** stats-rollup
  pipeline; it is **untrusted** and verified `chip_hardware_profiles` inventory
  overrides it (`beta/DECISION_CRITERIA.md` Entry 105/109). It is explicitly
  **not** a trusted capacity source and cannot confer attestation. SPEC-017
  defines the *aggregate stats output* fields, not this provider-heartbeat
  *input* object, so SPEC-001 carries its wire sub-schema (owner of last resort,
  `ProviderHardwareSummary.swift`): an object of up to five optional members —
  `chip` (string), `bandwidth_gb_per_s` (number), `network_power_kw` (number),
  `gpu_cores_total` (int), `cpu_cores_total` (int); each member is omitted when
  zero/empty (and `chip` is additionally omitted when it is the literal
  `"unknown"`), and the whole object is omitted if all are absent.
- All six speculative-decoding fields (**SPEC-028**): `spec_decode_enabled`,
  `spec_decode_draft_model_id`, `spec_decode_num_draft_tokens`,
  `spec_decode_drafted_tokens_since_last`, `spec_decode_accepted_tokens_since_last`,
  `spec_decode_acceptance_rate`.
- `last_autoupdate_event` — last auto-update transition. This is a **SPEC-001
  wire-schema extension** (SPEC-020 R-6.3 consumes it) emitted on **both** the
  heartbeat **and** `state_update` payloads (`CoordinatorClient.swift`); the
  value is a structured object ≤4096 UTF-8 bytes.
- `last_supervisor_event` — last companion-watchdog supervisor event
  (`macprovider.supervisor-event.v1`; SPEC-025 §5.4). A **separate** SPEC-001
  wire-schema extension emitted on the heartbeat **and** `state_update`, distinct
  from `last_autoupdate_event` and never merged into it; the value is a structured
  object ≤4096 UTF-8 bytes. Observability-only (no admission/routing/serving/trust
  authority). The coordinator treats it best-effort: a value that is malformed,
  oversized, wrong-schema, or a `seq`/counter sanity violation is discarded while
  the heartbeat/state_update is still accepted (it does NOT reject the frame the way
  a malformed `last_autoupdate_event` does). The coordinator treats `boot_id` as a
  declared partition key (wrong-boot staleness is dropped CLI-side before uplink,
  not re-checked here); ordering is by `seq` alone and provider timestamps never
  gate acceptance — SPEC-025 §5.4 is authoritative for the precise ingest/ordering
  rules.
- `service_instance_id` — the opaque per-process `/v1/status`
  `service_instance.instance_id` (bounded string), carried on the heartbeat **and**
  `state_update` so the coordinator can distinguish a genuinely new post-restart
  process instance from a reconnect. It MUST be a random, process-lifetime
  identifier (UUID-style) and MUST NOT encode or derive from the PID, hostname,
  provider id, filesystem path, wallet, or any user data — it is an opaque
  correlation nonce. Diagnostic/correlation only; it gates nothing. Used by
  SPEC-025 §5.4 to correlate a supervisor `restart` event (which targets the old
  instance) with the new instance's sustained-serving dwell.

These are additive to the §6.10 opt-in-gated `model_hash` / `loading` fields.
**Correction (v1.7):** unlike the §6.10 warm-swap fields, several of these ride
the heartbeat **independently of `--enable-warm-swap`** — in particular
`hardware_summary` is built and emitted unconditionally
(`CoordinatorClient.swift`; the warm-swap-*disabled* test explicitly expects it,
`CoordinatorClientTests.swift`). So the §6.10 "L-1 byte-identical heartbeat when
warm-swap is disabled" invariant does **not** hold once these v1.7 fields are
present; the byte-identical claim is scoped to the SPEC-011 `model_hash` /
`loading` additions only, not to `hardware_summary` / spec-decode /
`last_autoupdate_event`.

#### 6.15.2.1. Engine profile (NEW in v1.9.33, #1355)

**SPEC-001-R006 — Engine profile heartbeat object.** A provider MUST send the
optional heartbeat member `engine_profile` as one closed, versioned JSON object
describing how the session's loaded model is served. The object has exactly
these members, all required:

| Member | Type | Rule |
|---|---|---|
| `version` | string | Exactly `engine-profile-v1`. |
| `engine_family` | string | `native_mtp` when native MTP is active for the session's model (SPEC-048 status mode `active`); else `continuous_batching` when continuous batching is active (SPEC-038); else `general_mlx`. |
| `cb_granted_slots` | integer | Slots the continuous-batching scheduler currently grants, 0 when it is not active. Range 0..256. |
| `native_mtp_active` | boolean | `true` exactly when the SPEC-048 status mode is `active`. |
| `chip_class` | string | `mN`, `mN_pro`, `mN_max` or `mN_ultra` for an Apple M-series chip with generation N in 1..9, derived from the local chip name; `unknown` otherwise. |
| `ram_class_gb` | integer | The largest of 8, 16, 24, 32, 48, 64, 96, 128, 192, 256, 512 not above the reported `ram_gb`; 8 when `ram_gb` is below 8. |
| `max_stable_context_tokens` | integer | The context length the provider serves for this model, equal to the heartbeat `max_context_tokens`. Range 0..10000000. |

A provider serving through an external loopback runtime (SPEC-046-R002
`runtime_source`) omits the object, because its runtime class is already
recorded at auth. The object is a self-report. It MUST NOT carry measured timings; prefill rate,
decode rate and time to first token are measured by the coordinator from
served traffic (SPEC-002-R005). It never confers a trust tier, admission,
attestation, catalog or settlement authority, and the provider MUST NOT rely
on the coordinator acting on it.

Compatibility: a coordinator that predates this requirement ignores the
unknown heartbeat key. A coordinator that implements it MUST accept the
heartbeat whatever the object holds: a member outside the table, a missing or
out-of-range member, an unknown `version`, or an object larger than 512 bytes
makes the coordinator drop the profile for that heartbeat (treated as absent),
never reject the frame. A profile whose `engine_family` is `native_mtp` while
`native_mtp_active` is false (or the reverse), or whose `engine_family` is
`general_mlx` with a non-zero `cb_granted_slots`, or whose
`max_stable_context_tokens` or `ram_class_gb` disagrees with the same
heartbeat's `max_context_tokens` or `ram_gb`, is dropped the same way. A
provider that predates this requirement sends no
profile, and the coordinator routes it exactly as a provider without evidence
(SPEC-002-R006 fallback).

#### 6.15.3. New inbound (coordinator server-push) frames

Dispatch: `CoordinatorClient.swift`. The dispatcher recognizes the documented
frame set and otherwise replies `nak unknown_message_type`.

- `se_liveness_challenge` → binary replies `se_liveness_response` (§6.15.4) —
  Secure-Enclave liveness challenge (**SPEC-008 Pillar C**). This is the only new
  inbound *server-push control* frame in v1.7. (The `losslessness_probe_v1.*`
  probe family below is also inbound, but is a distinct request/result protocol
  owned by SPEC-030, not a control-frame push.)
- `aead_rekey_request` → after validating the current assigned ID, old key ID,
  AEAD, expiry, capability selection, and relay-idle boundary, the binary replies
  `aead_rekey_response` with a fresh X25519 public key and derived key ID.
- `aead_rekey_commit` → fresh C→P sequence-0 AEAD proof. The binary validates
  every outer/proof binding, installs that candidate epoch only after the relay
  is idle, and replies `aead_rekey_committed`. Both frames and all failure
  semantics are owned by SPEC-008 v0.5 §6.9.

> **Not wire frames.** `encrypted_leg_invalidated`, `tier_demoted`,
> `token_revoked`, and `attestation_state_degraded` are **not** inbound
> coordinator frames — the earlier v1.7 draft wrongly listed them as such. They
> are internal string labels: `encrypted_leg_invalidated` is produced by a local
> `InferenceRelay` AEAD-failure callback, and the other three are internal
> auto-update / trust demotion *reason* labels (`CoordinatorClient.swift`). A
> coordinator MUST NOT send them as frames; the binary would `nak` them.

These extend the §6.7 / §6.6 inbound frame set (`hello_ack`, `ownership_event`,
`ownership_status`, `preflight`, `inference_request`, `cancel_request`, `drain`,
`warm_up`).

#### 6.15.4. New outbound (binary → coordinator) frames

- `idle_prewarm_event` — the **single** frame type emitted by the `IdlePrewarmer`
  (FR-16). Its `event` field carries the raw transition string forwarded
  unchanged from `IdlePrewarmer`: `idle_prewarm_fired`, `idle_prewarm_completed`,
  `idle_prewarm_failed`, `idle_prewarm_cancelled_by_real_request`, or
  `idle_prewarm_skipped`; a `reason` is attached only on the skipped event. There
  is **no** distinct `idle_prewarm_skipped` frame type, and one prewarm run emits
  *multiple* lifecycle frames (e.g. `idle_prewarm_fired` then
  `idle_prewarm_completed`). Owner: SPEC-001 (FR-16) — this frame is SPEC-001's
  own, new in v1.7.
- `se_liveness_response` — reply to `se_liveness_challenge`; fields `version`,
  `nonce`, `timestamp`, `public_key`, `signature` (**SPEC-008 Pillar C**). Per
  SPEC-008, the coordinator verifies the signature against the stored
  attestation-time key, **not** the response's `public_key`.
- `aead_rekey_response` — reply to `aead_rekey_request`; fields `version`,
  `rekey_id`, `assigned_id`, `old_kid`, `new_kid`, and
  `provider_ecdh_public_key`.
- `aead_rekey_committed` — fresh P→C sequence-0 AEAD proof echo after local
  epoch installation; its clear binding carries `version`, `rekey_id`,
  `assigned_id`, `old_kid`, and `new_kid`, plus `encrypted:true` and `enc`.
  SPEC-008 v0.5 §6.9 owns both outbound frames.

**Losslessness-probe frames (SPEC-030).** The binary also handles a
`losslessness_probe_v1.*` family (`LosslessnessProbeProtocol.swift`). The
**top-level dispatched** wire types are: inbound `losslessness_probe_v1.request`
and `losslessness_probe_v1.encrypted_request`; outbound
`losslessness_probe_v1.result` and `losslessness_probe_v1.encrypted_result`. The
`.request_plaintext` / `.result_plaintext` variants are **not** top-level frames
— they exist only *inside* the encrypted envelope (`Tier2ProviderSession.swift`)
and are never dispatched directly. Owner: **SPEC-030** (losslessness-probe
protocol / transport; the canonical owner), with SPEC-008 owning the tier-2
verification semantics that consume it; SPEC-001 carries the transit only.

These extend the §6.5 outbound set (`auth_request`, `hello`, `heartbeat`,
`state_update`, `drain_status`, `nak`, `preflight_ack`).

The rekey exchange is control traffic on the existing WebSocket. It does not
retransmit an inference request/response and does not alter §6.6's application
retransmission policy, advertised-capacity relay admission, or request-ID
lifecycle.

#### 6.15.5. WebSocket message size limits (NEW in v1.9.45)

**SPEC-001-R012 — The serving connection survives any single request's size.**
A WebSocket client may end the whole session when one message exceeds its
limit (Foundation's `URLSessionWebSocketTask` fails the task with
`NSPOSIXErrorDomain` 40 and closes with 1009). One request MUST NOT be able to
do that.

*Provider: advertise and accept.* The provider's coordinator
WebSocket MUST accept text messages up to 64 MiB (67,108,864 bytes) and MUST
advertise the limit it enforces as the integer
`auth_request.tier2_capabilities.ws_max_message_bytes` on the initial stage.
64 MiB covers the worst-case encoding of a 4 MiB chat body (the SPEC-006 body
limit): six-byte JSON escapes of every content byte, the sealed plaintext
envelope and base64 come to about 32 MiB. The provider MUST bound coordinator messages it has
received but not yet handled to 256 MiB in total and end the session (then
reconnect) past that, so the larger limit cannot grow its memory without
bound. Before the session is accepted it MUST NOT parse a
handshake message (`auth_challenge`, `auth_response`) larger than 1 MiB.

*Coordinator: never write an over-limit frame.* The coordinator MUST treat a
session's limit as the advertised value clamped to [1 MiB, 64 MiB], and as
1 MiB (1,048,576 bytes) when the member is absent, not a JSON integer that fits
in 64 bits, or smaller; such a value never fails the `auth_request`.
It MUST NOT write a text frame larger than that limit. For an encrypted-leg
`inference_request` it MUST compute the sealed frame's exact length before
sealing and refuse without spending the C2P sequence number or a nonce, so the
session stays in step with the provider. A refused frame leaves the session
open and routable and is not a provider fault. A buyer request refused this way
ends `413` with error code `request_too_large`; it is not retried on another
provider and is not breaker-qualifying. Raw WebSocket control frames are not
text messages and are not checked.

*Provider-to-coordinator frames.* The coordinator's
`ws.max_frame_bytes` MUST be at least 4 MiB (4,194,304 bytes); configuration
below that is rejected. A provider MUST keep every provider-to-coordinator frame
within 4 MiB. A limit counts the whole message, however it is fragmented. Before
the session is accepted the coordinator MAY refuse a message larger than
256 KiB, and a provider MUST keep its `hello` and `auth_request` within that.
Output is bounded by the request's `max_tokens`; a non-streaming
response at the gateway's 32,768-token ceiling stays well under 4 MiB after
JSON escaping and base64.

*Gateway.* A chat body over the gateway's `limits.request_body_bytes` is
answered `413 request_too_large` by the gateway before any provider is
selected. The coordinator's 413 `request_too_large` reaches the buyer
unchanged.

### 6.16. Multi-model warm set (NEW in v1.9.57)

A provider process MAY keep a **warm set**: several models loaded at once,
each served concurrently. `supported_models` (SPEC-010) keeps meaning
willingness only; the warm set is what is loaded now and is always a subset of
it. A provider with one warm model is a warm set of one and stays valid
unchanged on the wire. The coordinator side is `SPEC-002-R011`; adding a
model through demand-pull is SPEC-012 R-4.4.10, which is specified but not
built (the coordinator never sends `set_model`); replacing a member by warm
swap is SPEC-011 §3.10.

**SPEC-001-R016 — Warm set state and wire.** Each warm-set member has its own
runtime: its own model container (with any draft or native-MTP drafter
container), its own scheduler and its own KV pool. Requests are routed to a
runtime by model id, never by arrival order.

*Primary model.* Exactly one warm member is the **primary**: the boot
`model`, the target of the latest SPEC-011 swap of the primary, or the warm
member the latest switch promoted (SPEC-011 R-3.10.3), and the top-level
`model_id` is always its id. On the wire a promotion takes effect in one
step: the provider status names the new primary's member, and the same step
moves the top-level identity and capacity. Which entry is the primary, and
which runtime the top-level fields are read from, both come from that one
step, so a handshake or heartbeat built at any point of a promotion lists
every member exactly once, with one primary, listed first, that is the
top-level model; the demoted member publishes its own values before the
step. The
existing single-model fields of `hello`, the v2 `auth_request`, `heartbeat`,
`state_update.metrics_snapshot` and `/v1/status` (`model_id`, `model_hash`,
`model_hash_algorithm`, `weights_manifest_sha256`,
`weights_manifest_algorithm`, `model_params_b`, `max_context_tokens`,
`max_concurrency`, `slots_free`, `slots_total`, `throughput_tps_estimate`,
`loading`, `cb_self_check`, `engine_profile` and the SPEC-028 fields) keep
their current meaning and describe the primary only. The SPEC-012 term
`loaded_model` names the same primary. A promotion moves them, with the
provider status, the preflight answer and the idle prewarmer, to the promoted
member. The KV disk tier (SPEC-037) stays with the runtime the process
started, whether or not it is still the primary.

*Primary entry and top level.* On a coordinator handshake and heartbeat the
primary's `warm_models` entry and the top-level fields are built together:
the entry takes the top-level values, and then each of `model_id`,
`max_context_tokens`, `throughput_tps_estimate`, `model_hash`,
`model_hash_algorithm`, `weights_manifest_sha256`,
`weights_manifest_algorithm`, `model_params_b`, `cb_self_check` and
`engine_profile` that the entry carries is written back to the top level. The
two are therefore identical for every one of these fields; in particular the
top-level `throughput_tps_estimate` is the primary's contended estimate
(R018), which equals its solo rate when no sibling is busy. The primary
entry's `slots_total` and `slots_free` are the top-level `slots_total` and
`slots_free`, and its `state` is `loading` exactly when the top-level
`loading` is true (a `loading` primary entry carries no `slots_free`). The
coordinator rejects a frame where any of these disagree (SPEC-002-R011).

*Member binding.* A further member loads from the signed catalog row and the
locally verified artifact a switch to that model would load (SPEC-011), and
its runtime verifies the loaded artifact against that hash exactly as it does
the primary's. Its entry's `model_hash` is that hash. While the primary is
bound to a verified catalog artifact, a member without such a binding, or one
that fails artifact verification, is refused and never becomes `warm`. An
unbound primary's members load by model id, as the primary does.

*`warm_models`.* A provider process that loads its primary model itself (an
MLX runtime in this process) has a warm set and MUST send `warm_models` on
the v2 `auth_request` initial stage, on the legacy `hello`, and on every
`heartbeat`, also while its warm set has one member. A process whose model is
served by an external loopback runtime (SPEC-046) or that is a shard-group
head or member has no warm set and never sends the field; such a process
refuses a `warm_models` configuration at start. Only models in the
session's declared `supported_models` are listed (for a legacy `hello`, which
declares none, only the top-level model): a further member outside them is
left out, and when the primary itself is outside them (a warm swap to a model
the session never declared) the frame carries no `warm_models` at all, which
the coordinator reads as a warm set of one built from the top-level fields.
It is an array with one entry per listed member, the primary included and
listed first:

| Field | Type | Meaning |
|---|---|---|
| `model_id` | string | Served model id, unique in the array (folded per SPEC-010: Unicode NFC, then lowercase). |
| `state` | string | `loading`, `warm` or `evicting`. Only `warm` is routing-eligible. |
| `primary` | bool | True on exactly one entry. |
| `pinned` | bool | Pinned members are never evicted (R017). |
| `slots_total`, `slots_free` | int | Rows this model may hold and may admit now (R017). |
| `max_context_tokens` | int | Per-model context capacity. |
| `throughput_tps_estimate` | number | Per-model decode estimate under current contention (R018). |
| `model_hash`, `model_hash_algorithm`, `weights_manifest_sha256`, `weights_manifest_algorithm` | string | This member's identity, with the SPEC-010 §3.7 semantics. |
| `model_params_b` | number | As the top-level field. |
| `cb_self_check`, `engine_profile` | object | This member's values, same schema as the top-level fields. |
| `tool_selection_capabilities`, `vision_runtime_capabilities` | array | Further members only: this member's own lists, same schema as the top-level lists (R019). |

A `loading` or `evicting` entry carries no `slots_free` (absent means zero).
`supported_models` MUST contain every entry's `model_id`. The array is at most
`supported_models` long and each entry is bounded as SPEC-002-R011 states.
A further member's identity, context, throughput and per-member objects are
absent until its runtime has published them. Its `engine_profile` carries its
own continuous-batching and native-MTP state and the chip and memory classes
of the primary's profile, and is sent only when the primary sends one. An entry changes state only through R017 (load, evict) or SPEC-011
(swap; the SPEC-012 `add` is not built); the next heartbeat reports the
change.

*Request routing.* `preflight` and `inference_request` (§6.6) gain an
optional `served_model_id`; an HTTP-forwarded dispatch carries the same value
in `X-MacProvider-Served-Model`. When present it names the warm entry the
coordinator chose, and the provider MUST serve the request on that runtime or
reject it: `preflight_ack` reason `model_not_loaded`, or the existing
retryable `model_not_loaded` dispatch failure, when no entry with that id is
`warm`. When absent the provider serves on the primary, exactly as today. A
loopback local request is served on the warm entry whose id equals the body
`model` (case-folded), else on the primary. The buyer body is never rewritten.
Every model-id comparison of the warm set (config validation of
`supported_models`, `warm_models` and `warm_model_limits`, the warm-set table,
the `warm_models` filter, and request and preflight routing) uses one fold,
Unicode NFC then lowercase, the fold the coordinator applies.
`served_model_id` is routing metadata of the outer `inference_request` frame,
beside `request_id` and `stream`: it is never inside a SPEC-008 encrypted
payload or a SPEC-041 relay-blind envelope, and the provider reads it from the
outer frame for those requests too. It names only the model the coordinator
already chose and already sees, which SPEC-049 §1.2 lists as request metadata
those modes do not hide.

*Compatibility.* A provider built before this section sends no
`warm_models`; a coordinator MUST treat the top-level fields as a warm set of
one, so such a provider is served exactly as today. For a warm set of one the
top-level fields and the single entry say the same thing. An old coordinator
ignores `warm_models` and `served_model_id` is never sent, so a multi-model
provider serves that coordinator its primary only, exactly as a single-model
provider; its other members take no network traffic from it.

*Trust.* The warm set changes no trust tier or attestation label: the process
keeps one provider id, one session and one SPEC-008 trust tier, applied
equally to every member. Each entry's `model_hash` applies to that entry's
`model_id` (the SPEC-008 §5.4 "multi-model shape"), and the SPEC-008 §5.5 hash
state is computed per (provider, model) pair: a mismatch on one member
excludes that pair only, as SPEC-008 §5.5 allows when multi-model support
exists.

**SPEC-001-R017 — One memory budget.** All members share one process memory
budget under one wired-memory limit. The budget is charged with the resident
weights of every `loading`, `warm` and `evicting` member (draft and drafter
containers included), the KV and working memory of every admitted row of
every member, and the runtime's existing reserve. Process-global MLX state
(the buffer cache limit, cache clears, the wired limit, settings read once at
Metal device creation, and the model liveness tracker) has one owner per
process; a runtime MUST NOT set or reset it for itself, and a cache clear by
one runtime MUST NOT free memory another runtime's rows hold. The MLX
command-buffer budget (`MLX_MAX_MB_PER_BUFFER`) is read once, at Metal device
creation: a member whose model family has no explicit requirement runs under
whatever value the process has; a member whose family explicitly requires a
value MUST NOT load when the process's effective value differs (the device
kept MLX's default, or another family set another value), unless the
operator set the value (any non-empty value, an integer or not), which never
conflicts. The model
liveness tracker (SPEC-025 §5.2) is fed by buyer inference on any member; it
does not track a warm-set load, so a member's load neither counts as
inference nor as a stall.

- *Row admission.* A row of any member is admitted only if its KV growth to
  the request's token bound fits the shared budget at admission. A row that
  does not fit fails exactly like today's over-capacity dispatch (retryable);
  it never evicts a model. The primary's `slots_free` is the top-level
  value. A further member's `slots_free` is its `slots_total` less the
  requests holding it (leased from routing to their terminal point). The
  shared budget can admit fewer, so per-member values are not additive and
  admission, not the advertised count, is authoritative.
- *Load.* A load is admitted only if the model's weights fit the budget after
  evicting idle unpinned members (below); otherwise it is refused with
  `insufficient_memory` and the warm set is unchanged.
- *Eviction.* Only an idle unpinned member may be evicted: no in-flight,
  admitted or queued row. A member with any in-flight row MUST NOT be
  evicted. Candidates are evicted least-recently-used first (by last row
  admission). An evicting member is routing-ineligible, admits no new row and
  is unloaded once idle.
- *Pinning.* The primary and every model in the boot `warm_models`
  configuration are pinned. A load MUST NOT reduce a pinned member's
  `slots_total` below its value before the load; a load that would is
  refused with `insufficient_memory`.
- *Configuration.* `model` stays the primary. An optional `warm_models` list
  (config file, `MACPROVIDER_WARM_MODELS`, `--warm-models`, with the
  SPEC-010 R-3.6.1 precedence) names further models loaded at boot in list
  order while they fit. When `supported_models` is set it MUST contain each of
  them; when it is unset the effective `supported_models` is the primary
  followed by `warm_models`. Its absence is a warm set of one.
- *Limits.* An optional `warm_model_limits` mapping (config file only; older
  CLIs ignore the key) gives a further model its own `context_tokens`, an
  integer of at least 1, and `slots`, an integer from 1 through 32 (the bound
  of `max_concurrency_override`). Each key MUST name an entry of
  `warm_models` (case-folded, at most once) and any other field is refused,
  so serve never starts with a misspelt limit. A further model without an
  entry, or with a field left out, takes the primary's
  `max_context_override` or `max_concurrency_override` for it (serve's own
  default when that is unset). Every config write that makes a model the
  primary (apply, restore, rollback) also takes that model out of
  `warm_models` and `warm_model_limits`.
- *Inherited context.* Because a further model without its own
  `context_tokens` is served at `max_context_override`, `provider context
  set` and `provider context rollback` check the new value against the
  context limit read from each such model's local files as well as the
  primary's, and refuse it, writing nothing, when it is above any of them; a
  model with its own `context_tokens` is not checked. The config fields those
  commands re-read under the config lock include `warm_models` and each
  model's `context_tokens`, so a change to them between the check and the
  write makes the command start over.
- *Current limits.* MLX holds one applied KV bytes per token per process,
  the last loaded model's. With one model loaded admission reads that
  model's figure; with several, a row admission names its member and reads
  that member's own figure, but a caller that names no member reads the
  last loaded model's.

*Control socket.* The operator control socket (SPEC-011 R-3.1.5) carries one
request and one reply per warm-set action:

- `{"type":"warm_set_request","action":A,"model_id":M}`, where `A` is
  `status`, `load`, `check` or `unload`, and `model_id` is required for
  `load`, `check` and `unload` and ignored for `status`. A `load` or `check`
  MAY add `context_tokens` and `slots`, bounded as in `warm_model_limits`;
  when it names either, the two replace the model's configured
  `warm_model_limits` entry for that load (a field it leaves out takes the
  primary's value), and when it names neither the configured entry applies.
- `{"type":"warm_set_response","action":A,"status":S,"model_id":M,"detail":D,"entries":[...]}`,
  where `model_id` echoes the request and `detail`, when present, is a short
  reason code. `entries` is the warm set after the action, primary first;
  the primary is the member the provider status names, the source the
  heartbeat's `warm_models` reads (R016), so at a promotion `status` and the
  wire name the same primary; without one the warm-set table decides. Each
  entry has the `warm_models` fields `model_id`, `state`, `primary`,
  `pinned`, `slots_total`, `slots_free` (only while `warm`),
  `max_context_tokens`, `throughput_tps_estimate`, `model_params_b`,
  `model_hash`, `model_hash_algorithm` and `weights_manifest_sha256` (each
  absent when unknown), plus `leases`, the requests holding the member. A
  `check` reply also carries `check` when the load decision was reached:
  `decision` (`fits`, `fits_after_eviction`, `insufficient_memory` or
  `limit_unavailable`), `limit_bytes` (absent when no limit is known),
  `required_bytes`, `loaded_resident_bytes`, `estimated_resident_bytes` and
  `evict`, the idle unpinned members the load would evict.

`status` is `ok` for `status`. A `load` answers `loaded`, `already_warm`,
`insufficient_memory`, `unsupported_model` (not in `supported_models` or not on
this Mac), `command_buffer_budget_conflict` (the model's family requires a
command-buffer budget other than the process's, above) or `load_failed`; the
`warm_model_load` log event's `outcome` carries the same code. An `unload` answers `unloaded`, `not_loaded`, `primary` (the
primary is never unloaded), `busy` (a request holds the member) or `failed`.
A missing `model_id` or an unknown action answers `invalid_request` (detail
`model_id_required` or `unknown_action`), and a `load` whose `context_tokens`
is below 1 or whose `slots` is outside 1 through 32 answers `invalid_request`
(detail `invalid_limits`) without loading; a process without a warm set
answers `unavailable` (detail `no_warm_set`) with no entries. A load runs
through R017 exactly as a boot load does. An `unsupported_model` answer for a
model outside the `supported_models` serve started with carries detail
`not_in_supported_models`. A `check` takes the steps a `load` takes up to the
memory decision (the supported-model check, the load spec, the command-buffer
check, then the R017 load decision against the loaded members, the pending
loads and the process limit) without taking the load turn and without
loading or evicting anything. When the decision plans an eviction, the
check also makes the decision a `load` makes after unloading the planned
members (the same call with those members left out, under the live limit)
and answers `fits_after_eviction` only when that decision fits without a
further eviction; otherwise it answers `insufficient_memory` and its `check`
object carries that second decision. It answers `fits`, `fits_after_eviction`, or
what a `load` would answer instead (`already_warm`, `insufficient_memory`,
`unsupported_model`, `command_buffer_budget_conflict`, or `load_failed` with detail `member_loading` or
`member_evicting` for a member in transition), with the same `detail`. A
load run later decides again and can differ when the warm set or memory
changed in between.

*Fit plan.* Whether a named model fits beside the primary, and with what
context and slots, is estimated by arithmetic alone: nothing is loaded,
measured, evicted or downloaded, and the primary is never lowered. It is an
estimate from local files, not the running provider's decision, and says so:
its JSON carries `estimate` true and its text starts with a label saying
nothing was loaded and the provider decides again when it loads the model.
It is
computed only when the operator names the model (`models warm check`, or
`autotune --recommend --warm-set`). Its inputs are this Mac's physical memory
and Metal recommended working set; for each of the two models the weight
bytes of its local copy (the verified catalog artifact when there is one), its
KV bytes per token and declared context limit from its local `config.json`,
its model family and its signed catalog row; the primary's current context
and slots; whether the primary is bound to a verified artifact; and any
operator `MLX_MAX_MB_PER_BUFFER`. It applies the runtime's rules to those
estimates: the command-buffer check a load runs first, then the R017 load
decision against the memory limit the primary's runtime would apply, with the
primary pinned at its current row reservation. Its estimated weights and
limit can differ from the measured resident memory and applied limit of a
running provider, so only the `check` action states what that provider would
do. It has three outcomes:

- `fits`: the model loads beside the primary as it is. It gets the primary's
  context, capped by its declared limit and never below the runtime's
  4096-token minimum row, and as many of the primary's slots as the memory
  left over allows (what the limit leaves after both models' weights, the
  primary's rows and the per-member margins, and never more than the
  autotune memory envelope for the two models together leaves after the
  primary's rows); when not even one slot fits, one slot at the largest
  context that fits, never below the minimum row.
- `primary_must_shrink`: the load is admitted only with less memory reserved
  for the primary. The plan names the largest primary reservation that
  admits it (`primary_fit`: the primary's current context with fewer slots,
  else one slot at a smaller context) and the second model at one slot of the
  minimum row (or of its declared limit when that is smaller); it changes
  nothing.
- `does_not_fit`, with a reason: `insufficient_memory` (not even a primary
  with no rows reserved admits it), `command_buffer_budget_conflict`,
  `not_on_this_mac`, `not_in_signed_catalog` (the primary is bound to a
  verified artifact and this model has no signed catalog row and verified
  local artifact), `same_model` or `memory_limit_unavailable`.

*Operator commands.* `models warm check <model>` (with optional `--context`
and `--slots`) first sends the running provider a `warm_set` `check` and
prints its answer as one line, or with `--json` one object: `schema_version`
`models_warm_check.v1`, `model_id`, `source` `running_provider`, `estimate`
false, `status`, `detail` when present and the reply's `check` object. A
provider without a warm set (`unavailable`) exits 4. When no provider runs,
or one built before the `check` action answers `unknown_action`, it prints
the fit plan instead, labelled as an estimate: the text starts with the
label, and the JSON is `schema_version`, `model_id`, `source` `estimate`,
then the plan's `decision`, `reason`, `members` (the primary first, then the
model, each with `model_id`, `role`, `context_tokens`, `slots` and `bytes`),
`primary_fit`, `limit_bytes`, `required_bytes` and `estimate` true. The main
model's context and slots for the estimate come from the older provider's
`warm_set` status when it answers, else from config.yaml's
`max_context_override` and `max_concurrency_override`; with neither it exits
4, and with no main model in config.yaml it exits 2. `autotune --recommend
--warm-set` prints the same labelled estimate.
`models warm load` takes `--context` and `--slots` (sent as the request's
limits). `models warm load` and `unload` take `--save`, which writes the
change to config.yaml through the config writer, so it lasts after a restart:
a load adds the model to `warm_models` (and to `supported_models` when that
key is present) and sets its `warm_model_limits` entry to exactly the
`--context` and `--slots` given (none removes it); an unload takes it out of
`warm_models` and `warm_model_limits` and leaves `supported_models` as it is.
The result must load as a valid config, or nothing is written. The change is
saved after serve answers `loaded`, `already_warm` or `unloaded`, and also
after `not_loaded` for an unload. When serve answers `unsupported_model` with
detail `not_in_supported_models`, the change is saved and the command says to
restart the provider to use the model. When serve is not running, `--save`
saves the change for the next start. Exit codes: 0 on success (including each
saved case above); 2 for a refused request, `primary`, or a change that could
not be saved; 3 for `busy`; 4 when serve is not running and `--save` is not
given, when a stale control socket has no listener, or when serve does not
answer or answers `unavailable`.

**SPEC-001-R018 — Sharing one GPU.** Rows of different models MUST NOT be
batched in one forward; continuous batching (SPEC-038) batches rows of one
member only. Members take turns on the GPU through one submission order for
the process (one GPU stream), and sharing the GPU MUST NOT change any row's
tokens: a row's output is identical to the same request served with no
sibling busy.

- *Fairness.* No warm member with admitted rows may be starved by another
  member's prefill or decode. While any member has decoding rows, every other
  member's prefill MUST be chunked so that decode steps of busy members run
  between chunks. Chunk size and the share of GPU time owed to decode are
  implementation constants fixed by measurement, not by this SPEC.
- *Advertised capacity.* Each entry's `throughput_tps_estimate` is the
  member's solo rate times the GPU share it measurably gets while sibling
  members are busy (rounded to 0.1 token/s when scaled), never above the
  solo rate:
  - *Window.* The share is read from the process's GPU turn counters (GPU
    time each member held and waited for) over the last completed window of
    at least 5 s. Before the first window completes the solo rate stands.
  - *No contention.* With a warm set of one, or when no other member held
    the GPU during the window, the estimate is the solo rate unchanged.
  - *Busy member.* A member that held or waited for the GPU in the window
    gets `held / (held + waited)`.
  - *Idle member.* A member that neither held nor waited gets the GPU time
    its busy siblings left, `1 - (siblings' held time / window)`, but never
    less than an even split with them, `1 / (busy siblings + 1)`.
  - *Solo rate.* The primary's solo rate is the top-level estimate from the
    start-up throughput probe the process runs for its boot model. A further member's is a start-up probe run once
    when it loads, before it serves; when a sibling was busy during that
    probe, the measured rate is divided by the share the probe held. A
    member loaded in autotune-candidate mode runs no probe and reports 0.
  - *Current limits.* After a promotion (SPEC-011 R-3.10.3) the top-level
    `throughput_tps_estimate`, and so the new primary's entry, keeps the
    start-up estimate measured for the original boot model, scaled by the new
    primary's share. The demoted model keeps, as its solo rate, the unscaled
    start-up estimate the top level advertised while it was the primary, and
    its entry is that rate scaled by its own share; in autotune-candidate mode
    that estimate is 0. A promotion runs no probe and re-measures neither.

**SPEC-001-R019 — Per-member policy, self-check and settlement.** Signed
continuous-batching admission (SPEC-038), signed native-MTP admission
(SPEC-048-R014) and the batched-isolation self-check (`cb_self_check`) are
evaluated and reported per warm member against that member's own tuple.
Loading, evicting or swapping another member MUST NOT turn continuous batching
or native MTP off for a warm member, or change its admitted tuple. A receipt
(SPEC-015) and its usage bind the `model_id` and `model_hash` of the member
that served the request, read from that member's own hash-tracking state
(SPEC-015 §M.2.4); a request never settles against another member.

- *Per-member report.* A further member's `warm_models` entry carries its own
  `tool_selection_capabilities` (always, by the rule the top-level list
  follows for the primary), its own `vision_runtime_capabilities` (one
  object, only when the member's runtime serves a qualified vision profile),
  its own `cb_self_check`, its own `engine_profile` and its own hash fields.
  The primary's values are the top-level fields (R016).
- *One self-check at a time.* The continuous-batching self-checks of all
  members, the primary's included, take one process-wide turn, first come
  first served, so no two checks share the GPU or the self-check journal. A
  further member's check acts only while every member is `warm` and no
  warm-set load, eviction or swap runs; a check never holds up a load.
- *Member hold.* A further member's self-check holds that member only: while
  it runs, the member's `warm_models` entry and control-socket entry report
  `slots_free` 0, a request still routed to the member is leased and waits
  behind the check, and the check waits only for the member's requests that
  were leased before the hold began. The primary and every other member keep
  serving and keep their `slots_free`. The hold is refused while the member
  is not `warm`, while it is the primary or already held, and while the
  provider is not serving or a warm-set load, eviction or swap runs. The
  primary's own self-check holds the provider exactly as a single-model
  provider's does.
- *Per-session coordinator state.* The SPEC-047 session-to-candidate model
  admission binding and the SPEC-031-R033 native-MTP canary state belong to
  the session and describe the primary only. The coordinator clears both on
  a further member's entry (SPEC-002-R011), so a further member fails closed
  wherever either is required.
- *Admission after load.* A further member's signed native-MTP admission is
  resolved when that member loads, against the catalog release the process
  started on (its start-up catalog trust), also for a member loaded later. A
  later release that newly admits a further member is not picked up for that
  member while the process runs; it takes effect at the next process start
  (current limit). The running-provider admission pickup (SPEC-048-R013)
  follows the boot model: it restarts the process only while the boot
  model's runtime is the primary, and once another member has been promoted
  (SPEC-011 R-3.10.3) it is abandoned with nothing cut and reports
  `restart_required`, so a restart never undoes a promotion.

---

## 7. Dependencies and references

### 7.1. Direct dependencies (use as libraries)

| Dependency | License (SPDX) | Version pin | Purpose |
|---|---|---|---|
| [mlx-swift-lm](https://github.com/ml-explore/mlx-swift-examples) | MIT | Tag `2.29.1`, commit `9bff95ca5f0b9e8c021acc4d71a2bbe4a7441631` (verified 2026-05-27). Build session may bump with documented reason in implementation-notes.html. | MLX model loading and inference |
| [swift-nio](https://github.com/apple/swift-nio) | Apache-2.0 | 2.65.0 (starting pin) | HTTP server and WebSocket client |
| [swift-log](https://github.com/apple/swift-log) | Apache-2.0 | 1.6.0 (starting pin) | Structured logging |
| [swift-argument-parser](https://github.com/apple/swift-argument-parser) | Apache-2.0 | 1.5.0 (starting pin) | CLI flag parsing |
| [Yams](https://github.com/jpsim/Yams) | MIT | 5.1.0 (starting pin) | YAML config parsing |

**Runtime requirements:** Swift 5.9+, macOS 14+ (Sonoma), Apple Silicon.

Version pins are starting points. The build session may bump versions
after testing, with a documented reason in `implementation-notes.html`.

Provider-authentication **policy and coordinator-side validation** are specified
in SPEC-002 (and SPEC-008 / SPEC-026 for attestation/identity). The binary-side
credential transport and proof generation (bearer token, the mode-selected v2
challenge/proof handshake used in WS-tunneled / credential-bootstrap mode per
R-6.7.8, attestation-token generation) are in scope and shipped — see FR-13,
§6.7, and §6.15 (reconciled v1.7).

### 7.2 Reference hygiene — strict clean-room for d-inference

This binary is built strict clean-room with respect to d-inference.

PROHIBITED references for this spec and the Phase 3 binary build:
- The d-inference GitHub repository (https://github.com/Layr-Labs/d-inference)
- Any d-inference source files, including the README and config files
- Any third-party analyses that quote or reproduce d-inference source
- Reverse-engineered analyses of any compiled Darkbloom binary

Reason: the DARKBLOOM LICENSE AGREEMENT (Eigen Labs, Inc., copyright 2026;
SPDX NOASSERTION; canonical URL https://github.com/Layr-Labs/d-inference/blob/master/LICENSE
as inspected 2026-05-27) explicitly prohibits in Section 3 the use of the
Software to "provide, operate, or enable any hosted service, platform,
marketplace, or product that offers AI inference coordination, private
inference services, or decentralized compute marketplace capabilities
that compete with Darkbloom." Mac Provider fits this description.

PERMITTED references:
- Darkbloom / Eigen Labs published academic papers (cite by URL/DOI)
- Darkbloom blog posts, conference talks, marketing pages (public)
- Third-party reviews that do NOT reproduce d-inference source
- mlx-swift-lm (MIT, Apple/mlx-swift-examples, unrelated to Darkbloom)
- swift-nio, swift-log, swift-argument-parser (Apache 2.0)
- Yams (MIT)
- Apple MLX documentation
- OpenAI API reference (https://platform.openai.com/docs/api-reference)
- HuggingFace tokenizer_config.json schema
- This repository: Phase 1 docs/legacy/phase1/PHASE1_REPORT.md, Phase 2 DECISION_CRITERIA.md,
  harness.py, workloads_adversarial.py

Patent analysis is separate from license. Darkbloom holds patents around
their privacy/attestation model. Tier 1 of this binary does not implement
that model. **Reconciled v1.7:** the original *middleware hooks*
(`TrustGate` / `InputDecryptor` / `ResponseSeal` / `AttestationProvider`) remain
designed-in but unimplemented — however Tier-2 itself is **no longer entirely
future**: a coordinator-wire Tier-2 pipeline owned by **SPEC-008** (v2
`auth_request` `tier2_capabilities`, proof-stage `attestation_token`,
`se_liveness`; §6.15) has shipped in `binary_version` 1.8.31 via a different
mechanism than the middleware hooks. Patent-risk analysis for the SPEC-008
Tier-2 pipeline lives in SPEC-008, not here.

If during implementation you are uncertain how Darkbloom solved a problem,
STOP and add an open question to implementation-notes.html. Do not resolve
it by reading their source.

### 7.3. Public spec sources

- Darkbloom / Eigen Labs published academic papers (cite by URL/DOI)
- [Apple MLX documentation](https://ml-explore.github.io/mlx-swift/latest/)
- [OpenAI API reference](https://platform.openai.com/docs/api-reference/chat)
- [HuggingFace tokenizer_config.json](https://huggingface.co/docs/transformers/main_classes/tokenizer) schema

### 7.4. Internal sources

- Phase 1 evidence: `docs/legacy/phase1/PHASE1_REPORT.md`
- Phase 2 decision log: `beta/DECISION_CRITERIA.md`
- Phase 2 adversarial workloads: `beta/workloads_adversarial.py`
- Phase 2 stop-token derivation: `beta/stop_tokens.py`
- Phase 2 harness: `beta/harness.py`

---

## 8. Phase 1 + 2 findings the binary must encode

This section maps every decision log entry from
`beta/DECISION_CRITERIA.md` to functional requirements.

### Coverage matrix

| Decision log entry | Coverage | FRs | Notes |
|---|---|---|---|
| D1 — 502 vs 530 routing | Fully covered (binary scope) | FR-13, FR-15 | Backoff/tunnel-signal logic is coordinator-side; deferred to SPEC-002 |
| D2 — Post-wake throughput dip | Fully covered | FR-16 | |
| D3 — Stop-token leakage status | Fully covered | FR-6 | Defensive; may be no-op if upstream clean |
| D4 — Cross-provider throughput inversion | Fully covered (binary scope) | FR-17, FR-20 | Buyer-facing model choice is coordinator-side; deferred to SPEC-002 |
| D5 — Timeline compression | Process-only | — | No binary behavior; accelerated Phase 3 timeline by 11 days |

### v1.2.4 audit lesson — advertised vs enforced capability

Advertised provider capability MUST match enforced runtime capability.
Spec values that the code never realizes are a drift class equivalent to
Entry 18's SIGTERM=drain conflation and Entry 19's WithTokenValidator
always-on: both produce silent failures of the form "the system
describes a capability that does not exist in practice." Future spec
revisions documenting capacity MUST cite the code path that realizes
them.

### D1 — 502 vs 530 routing distinction

**Observation:** M4 sleep transition produced two distinct failure modes:
HTTP 502 (Cloudflare tunnel up, mlx_lm.server down, persisted ~14 min)
then HTTP 530 (full tunnel disconnect). Tunnel API `conns_active_at`
lagged actual buyer-visible failure.

**FR mapping:**
- **FR-15** (health state reporting): The binary reports `degraded` vs
  `unavailable` states via `state_update` messages.
- **FR-13** (coordinator WebSocket): Clean WebSocket close protocol
  allows the coordinator to distinguish graceful shutdown from crash.

Backoff behavior (e.g., short 30s retry for degraded providers) and
tunnel-signal monitoring (`cfd_tunnel` connection count) are coordinator
responsibilities, deferred to SPEC-002.

### D2 — Post-wake throughput dip

**Observation:** M4 post-wake first request was -12% throughput vs
baseline. mlx weights survived sleep but first inference was slower.

**FR mapping (reconciled v1.7):**
- **FR-16** (idle prewarmer): the shipped mitigation is an idle-triggered
  `IdlePrewarmer`, **not** wake detection. It runs a synthetic inference after
  an idle period (default ≥ 30s) to keep the model cache warm; it does **not**
  detect wake events and does **not** change the health state. The coordinator
  `warm_up` command is a no-op two-message acknowledgement (§6.5). The ≤ v1.6
  "detects wake events / reports `degraded` during warm-up" contract was never
  shipped.

### D3 — Stop-token leakage status

**Observation:** Day-0 showed 0% stop-token leakage on both Qwen (M4)
and Llama (M1), contradicting Phase 1 which observed leakage on every
short response. Likely upstream `mlx-lm` update fixed stripping.

**FR mapping:**
- **FR-6** (defensive stripping): Still implemented, but no longer
  considered critical-path. The binary reads `tokenizer_config.json`
  and strips defensively. If upstream is clean, the stripping is a no-op
  with negligible cost.

### D4 — Cross-provider throughput inversion

**Observation:** Llama 3B on M1 8GB (22-25 tok/s) outperformed Qwen 7B
on M4 16GB (17-20 tok/s). Even TTFT favored M1 (646 vs 708 ms).

**FR mapping:**
- **FR-17** (capacity includes model + throughput): The capacity
  heartbeat includes `model_params_b` and `throughput_tps_estimate`.
  The coordinator MAY use these to route by actual measured performance.
- **FR-20** (startup self-test): The self-test measures tok/s, which
  becomes the `throughput_tps_estimate` in the capacity advertisement.

Buyer-facing model-size choice or auto-routing by latency/quality
preference is a coordinator responsibility, deferred to SPEC-002.

### D5 — Timeline compression

**Observation:** Day 0 already captured 3 Phase 3 spec changes. 14-day
timeline compressed to 3 days.

**Classification:** Process-only. No binary behavior; this decision
accelerated Phase 3 start by 11 days. Intentionally excluded from FR
mapping per the "every row maps" rule because it has no binary-level
requirement.

### Additional Phase 1 findings (from REPORT.md)

**Metal GPU OOM at ~26K tokens on M1 8GB:**
- **FR-8** (context pre-flight): Tokenize and reject before inference.
- **FR-9** (per-RAM capacity): 8 GB tier capped at 20K tokens.

**SSE keepalive comments (`: keepalive N/M`):**
- **FR-5** (no keepalive comments): Binary generates its own SSE; does
  not proxy `mlx_lm.server`.

**Extra response fields (`system_fingerprint`, `tool_calls`):**
- **FR-2, FR-3**: The binary's responses include only the standard
  OpenAI fields. No extra fields. Clean contract.

**Server stops on client disconnect (BrokenPipeError):**
- **FR-10** (disconnect cleanup): *aspirational* — the 5-second slot release is
  **not shipped** (streaming runs in a detached task with `shouldCancel: false`,
  no channel-close → cancel wiring; see FR-10 reconciled v1.7). Carried
  follow-up, not a current guarantee.

**mlx_lm.server omits usage from SSE streams:**
- **FR-7** (usage synthesis): Binary counts tokens and emits usage chunk.

---

## 9. Acceptance criteria

**AC-1 through AC-10 must ALL pass for the binary to be considered
build-complete. No partial passes. No operator waivers without an
explicit waiver entry in `implementation-notes.html` explaining why.**

**AC-1. Phase 2 cooperative workload parity.**
All 6 cooperative workloads from `beta/workloads.py` (`short_chat`,
`medium_with_system`, `long_context`, `code_completion`, `agent_style`,
`streaming_check`) pass when the Phase 2 harness targets the binary's
HTTP endpoint instead of `mlx_lm.server`. Pass means: HTTP 200,
response content non-empty, throughput within 10% of Phase 2 baseline
for the same model and hardware. Baseline values are in
`beta/DECISION_CRITERIA.md` pre-launch facts table.

**Run by:** `cd beta && python harness.py --config config-phase3-test.yaml --batch cooperative --verbose` (The named script is not in the tree.)
where `config-phase3-test.yaml` points `tunnel_url` at the binary's local endpoint.
The build session creates this fixture file.

**AC-2. Phase 2 adversarial workload survival.**
Each adversarial workload (`retry_storm`, `concurrent_burst_8way`,
`midstream_disconnect`, `malformed_tool_call`, `long_context_oom_probe`)
must complete with NO HTTP 500 responses. Acceptable responses during
adversarial load are: 200 (success), 400 (malformed request),
413 (payload too large). The local HTTP inference path has **no** 429 —
excess concurrent requests block on the FR-11 semaphore rather than being
rejected (the ≤ v1.6 429/queue-full response was never shipped); WS-tunneled
capacity is signalled out-of-band via `error_queue_full` (FR-27), not an HTTP
status. The binary
must remain healthy (passes `GET /v1/health` with 200) within 30
seconds of workload completion. Any 500 response or process crash is
a hard failure of AC-2.

**Run by:** `cd beta && python harness.py --config config-phase3-test.yaml --batch adversarial --verbose` (The named script is not in the tree.)

**AC-3. 24-hour soak test.**
On M4 hardware with a 7B 4-bit model, the binary runs for 24 hours
under continuous load (one request every 5 seconds, mixed workloads).
Criteria: zero crashes, zero process restarts, memory RSS growth <5%
from post-startup baseline, no file descriptor leaks, no degradation
in throughput beyond 5% from hour-1 to hour-24.

**Run by:** `phase3-binary/scripts/soak-test.sh` — created during the
build session. Wraps a long-running harness invocation with a
memory-pressure monitor that samples RSS every 60 seconds.
(The named script is not in the tree.)

**AC-4. Harness swap compatibility.**
`beta/harness.py` can be configured (by changing `tunnel_url` in
`config-phase3-test.yaml` to the binary's local endpoint) and run with
`--batch cooperative` with zero test failures. The harness's SSE
parsing, stop-token detection, and response validation all pass
without modification.

**Run by:** Same command as AC-1. AC-4 verifies that the existing
harness code requires zero modifications.

**AC-5. Coordinator mock integration.**
The binary connects to a mock coordinator (a simple WebSocket echo
server that validates JSON message shapes) **in legacy HTTP-forwarding mode**
(the `hello`-handshake mode; a WS-tunneled / credential-bootstrap connection
would instead run the v2 `auth_request` handshake — R-6.7.8) and successfully:
1. Sends a `hello` message with all required fields.
2. Receives a `hello_ack` and honors the `heartbeat_interval_s`.
3. Sends at least 3 capacity heartbeats with all FR-17 fields.
4. Responds to a `preflight` request with a valid `preflight_ack`.
5. Responds to a `drain` command by entering draining state, sending
   `drain_status` messages, and closing the WebSocket.

**Run by:** `phase3-binary/scripts/test-coordinator.sh` — created during
the build session. Spins up a mock WebSocket server that exchanges
handshake, 5 heartbeats, a preflight check, and a drain command.
(The named script is not in the tree.)

**AC-6. Graceful SIGTERM drain (with FR-12 exit-code gating).**
With 3 in-flight streaming requests, sending SIGTERM causes the binary to drain
all requests to completion within 30 seconds. `drain_status` messages are logged.
Zero mid-stream response truncations. The **exit code** depends on stop intent
(FR-12): (a) under a **validated local stop intent** (uninstall /
operator-disable / local `stop`) the binary exits **0**; (b) an **unsolicited**
SIGTERM/SIGINT (a stray `kill -TERM` with no stop-intent marker) drains
identically but exits **nonzero**, so a launchd `KeepAlive{SuccessfulExit:false}`
service restarts it. A coordinator `drain` message never triggers this path
(registration-only, no process exit).

**Run by:** Manual test during build. (a) With a stop-intent marker set, start 3
concurrent streaming requests, `kill -TERM <pid>`, verify all 3 complete and the
binary exits 0. (b) Without a marker, `kill -TERM <pid>` and verify the binary
drains then exits nonzero (and launchd relaunches the consumer service).

**AC-7. Warm-up command + idle prewarm (reconciled v1.7).**
Two independent checks, since `warm_up` no longer performs inference:
1. **`warm_up` no-op ack.** Sending a `warm_up` command produces exactly the
   `state_update: degraded` → `state_update: ready` pair with no intervening
   synthetic inference and no throughput change attributable to the command.
2. **Idle prewarm.** After an idle period ≥ `idle_prewarm.idle_threshold_seconds`
   (with prewarm enabled, on AC power, model loaded), the binary emits an
   `idle_prewarm_event` (`event: "idle_prewarm_fired"` then
   `"idle_prewarm_completed"`) and the next real
   request shows throughput within 95% of the long-running baseline (tok/s on
   `short_chat`). The prewarmer does **not** move the health state.

**Run by:** (1) Send `warm_up` via mock coordinator; assert the two `state_update`
frames and no inference. (2) Idle the binary past the threshold; assert the
`idle_prewarm_event` frames on the mock coordinator, then fire `short_chat` via
harness and compare tok/s to the AC-1 baseline.

**AC-8. Health endpoint.**
`GET /v1/health` returns 200 with JSON containing at minimum: `status`,
`model`, `uptime_s`, `requests_in_flight`, `requests_queued`,
`capacity.max_concurrency`. Returns 503 with same JSON shape when the
binary is in `degraded` or `unavailable` state.

**Run by:** `curl -s http://localhost:8080/v1/health | python -m json.tool`
during AC-1 run (healthy) and during model-load-failure test (unhealthy).

**AC-9. Config precedence.**
Override `port` at each precedence layer and verify the binary binds
to the correct port: CLI flag beats env var beats config file beats
default.

**Run by:** Manual test during build with 4 invocations.

**AC-10. Startup self-test failure.**
Point the binary at a nonexistent model path. Verify: exits with code 1,
prints diagnostic to stderr, no HTTP server starts, no partial state.

**Run by:** `malibu-cli --model /nonexistent/path 2>&1; echo "exit: $?"`

**AC-11. WS-tunneled inference (non-streaming).**
A mock coordinator sends `inference_request` with `stream: false` over
the WebSocket. The binary processes it through the existing inference
pipeline, returns `inference_response_chunk` with the complete response
and `inference_response_end` with `status: "complete"`.

**Run by:** `phase3-binary/scripts/test-ws-inference.sh` (The named script is not in the tree.)

**AC-12. WS-tunneled inference (streaming).**
A mock coordinator sends `inference_request` with `stream: true`. The
binary returns multiple `inference_response_chunk` messages (one per
SSE event) with monotonically increasing `seq` values, followed by
`inference_response_end`. Time-to-first-chunk is within 100 ms of the
local HTTP streaming baseline.

**Run by:** `phase3-binary/scripts/test-ws-streaming.sh` (The named script is not in the tree.)

**AC-13. Cancellation acknowledgement.**
A mock coordinator sends `inference_request` then `cancel_request`
after 2 chunks are received. The binary aborts inference and sends
`inference_response_end` with `status: "cancelled"` within 5 seconds.
The request slot is freed (verifiable via `/v1/health`).

**Run by:** `phase3-binary/scripts/test-ws-cancellation.sh` (The named script is not in the tree.)

**AC-14. WS advertised-capacity admission and overflow rejection (reconciled v1.9.19).**
Required behavior: with default advertised capacity 1, a second WebSocket
`inference_request` while the first is in flight receives
`inference_response_end status: "error_queue_full"` (FR-25/FR-27). With
`max_concurrency_override: 8` advertised, eight concurrent requests on the
same WebSocket are admitted, a ninth is rejected with `error_queue_full`, and
the eight admitted requests complete with correct `request_id` correlation.

**Unit coverage:** focused relay admission tests in
`phase3-binary/Tests/macprovider-cliTests/InferenceRelayTests.swift`:
`testOneAdvertisedSeatRejectsSecondRelayRequest`,
`testEightAdvertisedSeatsSetRelayAdmissionLimit`,
`testRelayAdmissionExpandsAfterProviderStatusCapacityWarmSwap`,
`testRelayAdmissionContractsAfterProviderStatusCapacityWarmSwap`, and
`testCoordinatorRelayAdmissionFollowsConfiguredSeats`. These tests do not
claim the eight-concurrent-request, ninth-overflow, or normal-completion E2E
result; that evidence remains pending on signed live Tier-2 WS hardware. The legacy
`phase3-binary/scripts/test-ws-multiplexing.sh` harness is not current
acceptance evidence for this AC until it is updated for the Tier-2
`auth_request` handshake. The signed E2E must also prove full
coordinator/binary integration.

**AC-15. Backward compatibility — unknown message type.**
A mock coordinator sends `{"type": "inference_request", ...}` to a
binary running in HTTP-forwarding mode (or a v1.1.x binary). The
binary responds with `nak code=unknown_message_type` per § 6.5 nak
semantics. The binary remains healthy and continues heartbeating.

**Run by:** `phase3-binary/scripts/test-ws-nak-fallback.sh` (The named script is not in the tree.)

**AC-16. Post-drain reconnect.**
With the binary running and joined to a local coordinator at
`state: ready`, the operator sends a drain directive (for example,
`POST /admin/drain?provider_id=<id>` on the coordinator's provider
port). The binary MUST:

1. Reply `drain_status: complete` per § 6.5.
2. Close the WS.
3. Within 30 seconds of the close, re-connect over a new WS using the
   **mode-selected handshake** (R-6.7.8): a fresh `hello` in legacy
   HTTP-forwarding mode, or a fresh v2 `auth_request` challenge/proof in
   WS-tunneled / credential-bootstrap mode.
4. Reach `state: ready` again in the coordinator pool within 60 seconds
   total elapsed from drain initiation.

**Run by:** Tail both the binary log (look for `reconnect attempt 1`)
and the coordinator's `/poolz` endpoint while issuing the drain
directive.

**AC-17. Cancel-usage normative reporting.**
With the binary running and joined to a local coordinator, the
coordinator sends a `cancel_request` mid-stream after `N` tokens of
generated output. The binary MUST: (1) honor the cancel within the
existing cancellation latency budget; (2) send `inference_response_end`
with `usage.prompt_tokens` > 0, `usage.completion_tokens` == `N` (the
actual generated count), and `usage.total_tokens` ==
`prompt_tokens + N`.

**Run by:** Mock coordinator unit test plus hardware integration test
against a local coordinator.

**AC-18.0. L-1 baseline default — no NEW SPEC-010/SPEC-011 surface.**
A v1.3 binary built per this spec, invoked with neither
`--supported-models` nor `--enable-warm-swap`, MUST satisfy ALL of:
(a) **when the connection is WS-tunneled or credential-bootstrap** (the modes
that use the v2 handshake; in legacy HTTP-forwarding mode the equivalent fields
ride the legacy `hello` — R-6.7.8) the v2 `auth_request` initial-stage frame
emits `supported_models: [model_id]` (single-entry) per SPEC-010 v1.5
R-3.6.2 / AC-19 and OMITS `publishes_supported_models` per SPEC-010
v1.5 R-3.6.4 / AC-21;
(b) heartbeat frame OMITS `model_hash` and `loading` fields entirely
(byte-identical **with respect to the SPEC-011 warm-swap fields**, not
"additional fields tolerated") per SPEC-011 v0.5 R-3.3.0 / AC-18. **Reconciled
v1.7:** this byte-identical guarantee is scoped to `model_hash` / `loading`; the
v1.7 additive heartbeat fields (`hardware_summary`, spec-decode,
`last_autoupdate_event`, §6.15.2) may still be present, as they ride the
heartbeat independently of `--enable-warm-swap`;
(c) no control socket file exists at
`$TMPDIR/macprovider-cli/ctl.sock` while serve is running per
SPEC-011 v0.5 R-3.1.0 / R-3.1.5 / AC-18 — **provided receipt rotation is also
disabled** (R-6.9.1 reconciled v1.7: receipts-mode opens the socket
independently of warm swap);
(d) coordinator-observable routing, `/v1/status`, and `/v1/models`
behavior is indistinguishable from a pre-SPEC-010 binary per SPEC-010
v1.5 §4.1 back-compat analysis.
This is the L-1 BASELINE cell, scoped to "no NEW SPEC-010/SPEC-011
fields, sockets, or runtime state" — the single-entry catalog default
is part of SPEC-010 v1.5's locked binding contract and is the
back-compat-equivalent baseline. Traces to SPEC-011 v0.5 AC-18 and
SPEC-010 v1.5 AC-2 + AC-19 + AC-21.

**AC-18.1. SPEC-010 opt-in.**
A v1.3 binary invoked with `--supported-models A,B,C
--publish-supported-models=true --model A` **and connecting in WS-tunneled or
credential-bootstrap mode** (the mode, not the catalog opt-in, is what selects
v2 — R-6.7.8) MUST send v2 `auth_request` initial-stage with
`supported_models: [A, B, C]`, `publishes_supported_models: true`, and
`model_id: A`. (In legacy HTTP-forwarding mode the same catalog fields ride the
legacy `hello`.) Traces to SPEC-010 v1.5 AC-1 and AC-21.

**AC-18.2. SPEC-010 pre-flight.**
A v1.3 binary invoked with `--supported-models A,B --model C` MUST
exit code 2 BEFORE opening the coordinator WS with stderr containing
`"--model C not in --supported-models"`. Traces to SPEC-010 v1.5 AC-9.

**AC-18.3. SPEC-011 opt-in gate — disabled mode (ENOENT path).**
A v1.3 binary `serve` started with **neither** `--enable-warm-swap` **nor**
receipt rotation enabled (i.e. not `--enable-receipts` with a provider ID +
coordinator; see R-6.9.1 reconciled v1.7) MUST NOT
create any file at `$TMPDIR/macprovider-cli/ctl.sock`. A
`malibu-cli models list` invocation against that binary MUST
take the R-6.9.5 / R-3.1.5.x ENOENT case-1 path: exit code 4 with
stderr containing `"malibu-cli serve is not running on this
host (no control socket at"` (followed by the resolved socket path).
Traces to SPEC-011 v0.5 AC-18 case-1 and SPEC-001 v1.3 R-6.9.5. (Note: a
receipts-only socket **does** exist and answers `status_request`; a
`switch_request` against it is rejected with a generic error, not a distinct
"warm-swap disabled" status — see R-6.9.1.)

**AC-18.4. SPEC-011 opt-in gate — enabled mode.**
A v1.3 binary `serve --enable-warm-swap` MUST create the control socket
with mode `0600` and parent dir mode `0700`. Traces to SPEC-011 v0.5
AC-22 and AC-26.

**AC-18.5. macOS-native socket path.**
The default control socket path resolves to
`$TMPDIR/macprovider-cli/ctl.sock` via
`FileManager.default.temporaryDirectory`. Linux/freedesktop runtime-dir
environment paths MUST NOT appear anywhere in the binary's runtime path
resolution; they are unset on stock macOS. Traces to SPEC-011 v0.5
AC-26.

**AC-18.6. Atomic swap.**
Under `models switch <Y>` while serving an in-flight inference request,
the in-flight request MUST complete using the OLD weights; a NEW
request arriving AFTER atomic swap completion MUST be served by the NEW
weights. No caller observes mixed state. Traces to SPEC-011 v0.5 AC-9.

**AC-18.7. No-starve heartbeat.**
Heartbeat cadence MUST NOT pause during `loading` or `draining`. A
SPEC-002 §7.1 heartbeat-miss threshold MUST NOT be triggered by a model
swap. Traces to SPEC-011 v0.5 AC-12.

**AC-18.8. Heartbeat hash format.**
When `--enable-warm-swap` is set, `model_hash` on heartbeat frames MUST
be a 64-char lowercase hex string with no `sha256:` prefix and no
uppercase characters. Traces to SPEC-011 v0.5 AC-10 and AC-20.

**AC-18.9. Four matrix cells.**
Test matrix exercises all four cells of the SPEC-010 × SPEC-011 opt-in
matrix per §6.7.3, **with the connection in WS-tunneled or credential-bootstrap
mode** so the v2 `auth_request` frame is the one emitted (transport mode, not the
opt-ins, selects v2 vs legacy `hello` — R-6.7.8; the four-cell matrix varies only
the catalog/warm-swap field *content*, not the handshake choice). Each cell's
expected wire behavior is verified by capturing the v2 `auth_request` frame and
first heartbeat:
- Cell 1 (unset/unset): frame carries `supported_models: [model_id]`
  per SPEC-010 v1.5 R-3.6.2 / AC-19; OMITS `publishes_supported_models`
  per SPEC-010 v1.5 R-3.6.4 / AC-21; heartbeat OMITS `model_hash` /
  `loading` per SPEC-011 v0.5 R-3.3.0 / AC-18.
- Cell 2 (set/unset): frame carries the explicit `supported_models[]`
  list; `publishes_supported_models: true` when
  `--publish-supported-models=true`; heartbeat OMITS SPEC-011 fields.
- Cell 3 (unset/set): frame carries `supported_models: [model_id]`
  per R-3.6.2; OMITS `publishes_supported_models`; heartbeat carries
  `model_hash` (raw lowercase hex) and `loading` per SPEC-011 v0.5
  R-3.3.1 / AC-10 / AC-20.
- Cell 4 (set/set): frame carries explicit catalog + heartbeat carries
  SPEC-011 fields.
Each cell's expected shape is byte-asserted against the captured frame,
not "additional fields tolerated." Traces to SPEC-010 v1.5 AC-1, AC-2,
AC-19, AC-21 and SPEC-011 v0.5 AC-10, AC-18, AC-20, AC-23.

**AC-18.10. NEW §6.7 v2 handshake documented (scope reconciled v1.7).**
The check is a **projection test, not set-equality**: restricted to the fields
**owned by the SPEC-010 v1.5 §3.1.A table**, the SPEC-001 §6.7 handshake
documentation matches it byte-for-byte (no SPEC-010-owned field appears in one
and not the other). Every field SPEC-010 does **not** own is explicitly **exempt**
from this comparison — including, non-exhaustively, the 4th `tier2_capabilities`
sub-field, `credential_bootstrap`, the signed-catalog admission block, the
coordinator-sent `auth_challenge` / accepted-`auth_response` fields (§6.7.1.5),
`provider_receipt_public_key` (SPEC-015 v0.1.3 / SPEC-001 v1.6), and the
proof-stage `identity_signature` / `identity_signature_transcript_sha256`
(SPEC-026 §4.3). These are owned/carried by their respective specs (§6.15.1) and
are outside SPEC-010's field-table authority, so a literal whole-frame set-equality
test is **not** the criterion. Traces to SPEC-010 v1.5 AC-16 and AC-18.

**AC-18.11. No drift in §6.5.**
SPEC-001 v1.3 §6.5 (Coordinator WebSocket envelope — legacy `hello`
handshake) is byte-identical to SPEC-001 v1.2.4 §6.5. v1.3 adds the v2
handshake as a new §6.7; it does NOT modify the legacy `hello`
documentation. Verifiable by `diff` of the two versions' §6.5 sections.
Traces to SPEC-011 v0.5 AC-18 and SPEC-010 v1.5 AC-16.

**Current-frame reconciliation (v1.9.35).** The version-to-version documentation
comparison above remains historical. Current legacy `hello` frames MAY include
the optional `tool_selection_capabilities` extension defined by SPEC-001-R007.
For this extension, compatibility is checked by validating that field against
R007 and comparing the remaining legacy fields and values to their pre-extension
behavior. In particular, warm-swap-disabled frames MUST still omit
`supported_models`, `publishes_supported_models` and `loading`. This exception
does not permit other field or value drift.

**AC-18.12. Control-socket detection precedence — ECONNREFUSED.**
A v1.3 binary `serve --enable-warm-swap` running with a stale socket
file at `$TMPDIR/macprovider-cli/ctl.sock` left by a prior crashed
process (file exists but no listener) MUST cause `macprovider-cli
models list` to take the R-6.9.5 / R-3.1.5.x ECONNREFUSED case-2
path: exit code 4 with stderr containing `"stale control socket at"`
and `"remove the file and restart serve"`. Traces to SPEC-011 v0.5
R-3.1.5.x case 2 and SPEC-001 v1.3 R-6.9.5.

**AC-18.13. Control-socket detection precedence — handshake timeout.**
If the binary connects to the control socket successfully but no
`status_response` arrives within 2 seconds, `malibu-cli models
list` MUST take the R-6.9.5 / R-3.1.5.x case-3 path: exit code 4
with stderr containing `"serve is running but warm-swap is not
enabled (or serve is unresponsive)"`. Traces to SPEC-011 v0.5
R-3.1.5.x case 3 and SPEC-001 v1.3 R-6.9.5.

**AC-18.14. Cooldown soft guard + `--force` bypass.**
A v1.3 binary `serve --enable-warm-swap` that has successfully
processed a `models switch <X>` within the last 10 seconds MUST cause
the next `malibu-cli models switch <Y>` to exit code 6 with
stderr containing `"swap on cooldown for"` and `"Re-issue with
--force to bypass"` per SPEC-011 v0.5 R-3.1.4 / R-3.1.2 step 4. The
same invocation with `--force` MUST bypass the cooldown soft guard
per SPEC-011 v0.5 R-3.1.3 AND, as of v1.4, MUST ALSO bypass the
§6.13 fit guard per R-6.13.2 (`.wontFit` becomes a warning, `.tight`
is silenced, HF-shape `.unknown` fail-closed is overridden). The
v1.3 spelling of this AC said "ONLY the cooldown soft guard"; v1.4
explicitly supersedes that "ONLY" claim because PR #70 (R2) extended
the override to the fit guard. `--force` MUST NOT bypass either the
SPEC-010 R-3.6.3 pre-flight validation (verified by AC-18.2 path)
or the server-side concurrency rejection (an in-flight load still
returns `loadingInProgress` per SPEC-011 v0.5 R-3.1.x).
Traces to SPEC-011 v0.5 R-3.1.2 / R-3.1.3 / R-3.1.4, AC-24, and
v1.4 R-6.13.2.

**AC-18.15. WS drop reconnect — legacy `hello` in HTTP-forwarding mode (scope reconciled v1.7).**
This AC applies to a warm-swap-enabled binary running in **legacy
HTTP-forwarding mode**: when its WebSocket drops mid-load it reconnects using the
legacy §6.5 `hello` handshake per R-6.11.4 and SPEC-011 v0.5 R-3.8.3 / §3.8 —
NOT a fresh v2 `auth_request` — and the reconnect `hello.model_hash` MUST carry
the hash of the container currently referenced by `current_container` at
reconnect time per R-6.10.5 (the OLD hash if the swap is still in-flight), with
the first post-reconnect heartbeat after atomic swap carrying the new
`model_hash`. **A WS-tunneled or credential-bootstrap connection instead re-runs
the full v2 `auth_request` handshake on reconnect** (R-6.7.9) — the `hello`
reconnect assertion does not apply there; that path preserves model-hash
continuity via the §6.10.4 reconnect rule on the post-reconnect heartbeat rather
than via a `hello` frame. Traces to SPEC-011 v0.5 R-3.8.3 / §3.8 and SPEC-001
v1.3 R-6.10.5 / R-6.11.4.

**AC-18.16. Runtime state-value enumeration.**
A v1.3 binary `serve --enable-warm-swap` runtime MUST expose
exactly the four observable state values defined in §6.8.2 /
SPEC-011 v0.5 R-3.2.3: `ready`, `loading`, `draining`, `failed`.
Status responses on the control socket MUST report one of `ready`,
`loading`, `draining` per SPEC-011 v0.5 R-3.1.5 `runtime_state`
enum (the `failed` state is internal-only-transient per R-3.2.3 and
MUST NOT appear in `status_response.runtime_state`). Traces to
SPEC-011 v0.5 R-3.2.3 and R-3.1.5 field reference.

---

## 10. Open questions for operator

**OQ-1. Streaming usage chunk — client compatibility.** _RESOLVED 2026-06-26 (`docs/OPEN_QUESTIONS.md` triage): closed implicitly — gateway `chat_proxy.go:439` actively forwards this shape and 6+ months of production traffic produced no client-compat report._
FR-7 specifies the usage chunk with `choices: []`. Some clients (e.g.,
LiteLLM, certain OpenAI SDK versions) may not expect a chunk with empty
choices. Alternative: embed usage in the final content chunk alongside
`finish_reason`. The spec picks `choices: []` (matches OpenAI's current
behavior as of May 2025). Operator should confirm which downstream
clients will consume this and test.

**OQ-2. Tier announcement format.** _RESOLVED 2026-06-26 (`docs/OPEN_QUESTIONS.md` triage): closed as superseded — SPEC-008 v0.3 locked the tier scheme; tier-1.5 never surfaced as a real requirement. If it does, file a new SPEC._
FR-14 sends `tier: 1` as an integer. Should this be a version string
(`"tier-1"`) or a structured object (`{"level": 1, "capabilities": [...]}`)
to allow for tier 1.5 or partial upgrades? The spec picks integer for
simplicity. This is **settled**: SPEC-008 v0.3 locked the tier scheme and the
shipped Tier-2 uses the v2 `auth_request` `tier2_capabilities` object (§6.15),
not a `hello.tier` string/upgrade — so the legacy integer `tier: 1` stays as-is
and there is no open revisit.

**OQ-3. Binary distribution method.** RESOLVED in SPEC-003 v0.3
FR-C1, FR-C2. Distribution channel is GitHub Releases via
`https://get.malibu.tech/install.sh`. No longer an open question.

**OQ-4. WS frame size limit for large completions.**
A 32K-token streaming response at ~5 bytes/token generates ~160 KB of
SSE data, split across ~32,000 `inference_response_chunk` messages
(one per token). Each chunk is small (~200-500 bytes including
envelope). The concern is not individual frame size but total message
count and WS throughput. At 30 tok/s, that's 30 WS frames/s — well
within typical WS capacity. But a non-streaming response for a 32K
completion would be a single `inference_response_chunk` with a ~200 KB
`data` field, which fits in one WS text frame (gobwas/ws default max:
unbounded; network MTU handles fragmentation).

**Current position (v1.9.45):** Resolved by `SPEC-001-R012` (§6.15.5):
coordinator-to-provider messages are bounded by the provider's advertised
limit (legacy 1 MiB), provider-to-coordinator frames by 4 MiB.

**OQ-5. Provider-side WS write buffer sizing.**
FR-28 specifies 256 chunks per request as the provider-side write
buffer (§ 6.6 "Backpressure — provider-side write buffer"). This is a
starting estimate — 256 absorbs ~8.5 seconds of WS write latency at
30 tok/s. In practice the buffer should rarely fill because WS writes
are fast on local networks.

**Scope:** This OQ concerns the **provider-side** buffer only
(gobwas/ws or URLSessionWebSocketTask config on the binary). The
coordinator-side write buffer sizing is SPEC-002 v1.1.1 OQ-10.

**Current position:** 256 is a conservative default. Tune based on
production telemetry.

---

## 11. Implementation hand-off

### Hand-off to implementer

The build session should follow this sequence. Each step has a clear
deliverable that can be tested before moving to the next.

**Step 1. Create Swift package.**
Initialize `phase3-binary/` as a Swift Package Manager project. Add
dependencies per Section 7.1 version pins. Verify the package resolves
and compiles an empty main.

**Step 2. CLI entry and config loader.**
Implement argument parsing (FR-19) and YAML config loading. The binary
accepts `--port`, `--model`, `--coordinator`, `--config`, `--log-level`.
Deliverable: `malibu-cli --help` prints usage.

**Step 3. Model loader.**
Wrap `mlx-swift-lm` to load a model from a HuggingFace path. Read
`tokenizer_config.json` and extract special tokens for FR-6. Deliverable:
binary loads a model and prints its parameter count to stdout.

**Step 4. /v1/models endpoint.**
Stand up a minimal Swift NIO HTTP server. Implement `GET /v1/models`
returning the loaded model, plus global 404/405 handling. Deliverable:
`curl localhost:8080/v1/models` returns valid JSON matching Section 6.1.

**Step 5. /v1/chat/completions non-streaming.**
Implement `POST /v1/chat/completions` with `stream: false`. Wire the
full request validation chain (Section 6.2), inference, stop-token
stripping, and response formatting. Deliverable: valid completion with
usage; malformed requests return 400.

**Step 6. SSE streaming.**
Add `stream: true` support. Implement the SSE framing (FR-4), usage
chunk synthesis (FR-7), and stop-token stripping on streamed tokens.
Deliverable: streaming response with clean deltas, usage chunk before
`[DONE]`.

**Step 7. Context pre-flight and capacity.**
Implement FR-8 (two-stage pre-flight) and FR-9 (per-RAM capacity at
startup). Deliverable: a prompt exceeding the context cap returns
HTTP 413.

**Step 8. Semaphore serialization and concurrency.**
Implement FR-11 (blocking `AsyncSemaphore`, value = `max(1, max_concurrency)`;
excess requests await a permit via an **unbounded FIFO waiter list** — not a
depth-capped queue — and no 429). Deliverable: requests beyond max concurrency
block on the semaphore until a permit frees (FIFO); the WS-tunneled relay
(advertised-capacity, no queue) admits up to the advertised seat count and
rejects overflow with `error_queue_full`. **Carried follow-up (not shipped):**
FR-10 mid-stream disconnect detection →
`Task.cancel` and 5-second slot release is *not* wired in the shipped binary
(detached tasks, `shouldCancel: false`); implementers should treat it as
outstanding, not done. (The ≤ v1.6 "bounded queue + HTTP 429" plan was
never shipped and is retired in v1.7.)

**Step 9. Coordinator WebSocket client.**
Implement FR-13 (outbound WebSocket), FR-14 (hello + tier), FR-15
(health states + state_update), FR-16 (warm-up), FR-17 (capacity
heartbeat with all fields), and the §6.7 v2 `auth_request` handshake. Test
against a mock WebSocket server. Deliverable: binary connects (legacy `hello`
in HTTP-forwarding mode, v2 `auth_request` in WS-tunneled / credential-bootstrap
mode — R-6.7.8), heartbeats, responds to preflight and drain.

**Step 10. Graceful shutdown and self-test.**
Implement FR-12 (SIGTERM drain with drain_status messages, including the
validated-stop-intent exit-code gating — exit 0 only under a validated local stop
intent, else drain then exit nonzero) and FR-20 (startup self-test).
Deliverable: binary passes self-test on start; SIGTERM drains, and exits 0 under a
validated stop intent or nonzero for an unsolicited signal.

**Step 11. Acceptance testing.**
Run AC-1 through AC-10. Fix issues. Deliver a binary that passes all
acceptance criteria.

### File structure (expected)

```
phase3-binary/
├── Package.swift
├── Sources/
│   └── macprovider-cli/
│       ├── main.swift
│       ├── Config.swift                 # FR-19
│       ├── ModelLoader.swift            # Step 3, FR-6
│       ├── StopTokenFilter.swift        # FR-6
│       ├── HTTPServer.swift             # Swift NIO server setup
│       ├── Router.swift                 # Route dispatch, 404/405
│       ├── RequestValidator.swift       # Section 6.2 validation chain
│       ├── ModelsHandler.swift          # FR-1
│       ├── ChatCompletionsHandler.swift # FR-2, FR-3
│       ├── HealthHandler.swift          # FR-18
│       ├── SSEWriter.swift              # FR-4, FR-5, FR-7
│       ├── ContextPreflight.swift       # FR-8 (both stages)
│       ├── CapacityManager.swift        # FR-9, FR-11
│       ├── CoordinatorClient.swift      # FR-13, FR-14, FR-15, FR-17
│       ├── ModelsSubcommand.swift       # §6.2, §6.9 models list/switch/status
│       ├── ControlSocket.swift          # §6.9 newline-delimited JSON control socket
│       ├── RuntimeStateMachine.swift    # §6.8 state machine + atomic swap
│       ├── IdlePrewarmer.swift          # FR-16 (idle prewarm; shipped name — was WarmupManager.swift in the v1.3 design layout)
│       ├── SelfTest.swift               # FR-20
│       ├── Middleware/                   # NOTE (v1.7): original design layout —
│       │   ├── TrustGate.swift          #   these Tier-2 middleware-hook files
│       │   ├── InputDecryptor.swift     #   were NEVER created; shipped Tier-2
│       │   └── ResponseSeal.swift       #   is SPEC-008 wire (Tier2ProviderSession.swift)
│       └── Logging.swift                # NFR-7
│   └── MacProviderCore/
│       └── SupportedModels.swift        # §6.2 SPEC-010 resolution/pre-flight
├── Tests/
│   └── macprovider-cliTests/
│       ├── RequestValidatorTests.swift
│       ├── StopTokenFilterTests.swift
│       ├── ContextPreflightTests.swift
│       ├── SSEWriterTests.swift
│       ├── CoordinatorClientTests.swift
│       └── CapacityManagerTests.swift
├── scripts/
│   ├── soak-test.sh                     # AC-3
│   └── test-coordinator.sh              # AC-5
├── implementation-notes.html            # Populated by build session
└── THIRD_PARTY_NOTICES.md
```

Expected v1.3 implementation modifications to existing files:

- `phase3-binary/Sources/macprovider-cli/ModelRuntime.swift` —
  refactored per §6.8.1 from immutable `let` fields to actor-isolated
  mutable `current_container`.
- `phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift` —
  extended v2 `auth_request` builder to emit SPEC-010 fields when
  opt-in flags are set; heartbeat builder gains opt-in-gated
  `model_hash` / `loading` fields per §6.10. Existing `helloMessage`
  hash source-of-truth follows §6.10.4 on reconnect.
- `phase3-binary/Sources/macprovider-cli/MacProviderCLI.swift` — adds
  `models` subcommand to the existing subcommand list (currently lines
  7-15).

---

## Appendix A: References used during spec writing

| Source | What was taken |
|---|---|
| `docs/legacy/phase1/HANDOFF.md` | Full project context, Phase 1 findings, strategic decisions, differentiation |
| `docs/legacy/phase1/PHASE1_REPORT.md` | Phase 1 evidence: OOM at ~26K, SSE quirks, latency data, concurrency data |
| `beta/PHASE2_UPGRADED_PLAN.md` | Phase 2 design upgrades: adversarial crons, corpus sampling, companion telemetry |
| `beta/DECISION_CRITERIA.md` | Decision log entries D1-D5: 502/530 routing, post-wake dip, stop-token status, throughput inversion, timeline compression |
| `beta/harness.py` | SSE parsing approach, per-model leak detection pattern, adversarial workload runner interface |
| `beta/workloads_adversarial.py` | Adversarial workload definitions: retry_storm, OOM probe, burst, disconnect, malformed |
| `beta/stop_tokens.py` | Stop-token derivation from tokenizer_config.json: extraction logic, caching, fallback |
| OpenAI API reference | Chat completions request/response schema, SSE streaming format, error envelope |
| `specs/SPEC-001-audit.md` | Audit findings (2 CRITICAL, 17 MAJOR, 9 MINOR) driving v1.1 revision |

**Clean-room note:** v1.0 (2026-05-27) consulted the d-inference public
README for repo structure and license verification. v1.1 established
strict clean-room policy (Section 7.2). No d-inference source files
were read during either v1.0 or v1.1. The v1.0 README consultation
predates the clean-room policy and is recorded here for transparency.
No further d-inference references are permitted.
