# SPEC-038 — Continuous batching for concurrent provider inference

Version: v0.3.77
Status: draft (normative contract; runtime enablement is default-on per Mac behind the FR-CB10 on-device self-check, v0.3.15)
Owner: provider runtime / inference scheduler
Decision source: `docs/research/RESEARCH_232_MULTISTREAM_BATCHING_MEMO.md` (original memo, commit `8d80f6c4`), `docs/research/RESEARCH_232_ADDENDUM_PAGED_REDECISION_2026-07-29.md`, `docs/research/SPIKE_PAGED_ATTN_PHASE0_RESULT_2026-07-29.md` (commit `e5ded571`), `docs/research/SPIKE_PAGED_ATTN_PHASE2_RESULT_2026-07-29.md` (commit `acc30b1e`), and `docs/research/SPIKE_PAGED_ATTN_PHASE3_MOE_RESULT_2026-07-29.md` (commit `da21af53`).
Audit history: v0.2 is subject to three-lane codex SPEC audit (code / security / architect). Convergence and any carried LOW/INFO findings are recorded in the SPEC PR body and `audits/2026-07-29/SPEC-038-v0_2-rN-audit.md`.
Depends on: SPEC-005, SPEC-010, SPEC-015, SPEC-023, SPEC-024, SPEC-028, SPEC-032, SPEC-037, SPEC-039.
**Change log v0.3.77 (2026-12-05, FR-CB2: GLM pagedMLA long prefill shares time with decode and short arrivals):**
FR-CB2: on the GLM pagedMLA family (`glm5_next`) only, (1) after a prefill
turn that ran while rows were decoding, those rows are owed decode time of
half that turn's time (capped at 30 s) before the next prefill turn, so a
long prompt keeps about two thirds of the GPU; (2) while time is owed, an
arrival below prompt offset 4096 with at most one chunk left (counting what
remains, so a shallow cached turn counts its uncached part) still prefills
first; (3) a wide forward (#2451)
is taken only with no request waiting for admission and only when the row's
last measured chunk time times the forward's chunks is at most 2 s (with no
measurement, only below prompt offset 4096); (4) with no row decoding and a
free row slot, a long
prompt's next turn waits at most 1 s for requests on the attached batched
route that are still preparing on the model container. Every other family
schedules as before. Measured on GLM-5.3-Flash with a 134K cold prompt:
probe latency median 20.4 s to 7.5 s; four rows decoding 8K tokens each go
from 9.7 to 25.9 tok/s combined during the prefill, and the prompt's
first token moves from 433 s to 606 s with them; alone it takes 371 s
instead of 401 s (16K and 64K prompts: within 1.5%). Greedy outputs are
identical.

**Change log v0.3.76 (2026-12-03, FR-CB10 item 7: both leg (a) keys are admitted, Related: #2530):**
The cold turn of AC-26 leg (a) runs under the same cached-turns admission as
the warm turn. A GLM-5-Next row gets its SPEC-024-R005 chunk plan only under an
admitted key, so without a matching signed grant the cold turn missed the warm
row's later splits and leg (a) compared two different prefills. A leg (a)
failure stored by an earlier probe revision applies until it is measured again;
a pass stays.

**Change log v0.3.75 (2026-12-01, every Mac serves its measured best, Related: #2548):**
FR-CB10: (1) the self-check's throughput gain is decode-only for every
family, measured like `msb-throughput`: a 256-token decode window per row
after the first token, the batch as a cohort, prefill not charged to the
batch. The 48-token end-to-end probe read 1.27-1.32x where `msb-throughput`
measured 1.52-1.91x (Llama-3.1-8B, M5 32 GB) and kept gpt-oss-20b serial at
1.06-1.08x against 1.18-1.33x. The exactness probe and the 1.2x bar are
unchanged; the throughput passes are checked for exactness over that probe
length only. Both sides decode exactly 256 tokens per row past any stop
token, and a pass with a shorter cohort window gives no result. Every key
moves to probe version `cb-probe-v4` (v2 and v3
retire), so stored results re-measure and a prior grant carries the Mac
through. (2) A width's first crash is retried once after 1 h; only a repeat
crash at that exact width bans it on the key, a finished ladder that could
try it clears it, and a ban under an older key carries to a new key as a
first crash. FR-CB11: the 5-row cap on Apple M1/M2 GPUs other
than Ultra is removed; it had only a synthetic test, and the FR-CB2 per-forward
row bound already splits wider decode. FR-CB10 DeepSeek V4: default-on
admission like every family; a signed positive tuple entry is no longer
required (row-pool CB parity at 1, 2, 4 and 8 rows and 1.96x at 4 rows, #2151).

**Change log v0.3.74 (2026-12-01, FR-CB10 item 7: the leg (a) cold turn runs the warm row's forward shapes, Related: #2530):**
The cold turn of AC-26 leg (a) now ends a prefill chunk at every position the
warm row fed one token at a time: from turn 1's last prompt token (a family
that prefills the last prompt token alone, Inkling 2) or its first generated
token (every other family) up to the warm turn's `cached_prompt_tokens`, and
then resumes the warm row's chunk plan. Before, the cold turn prefilled the
whole prompt in its normal chunks, so a hybrid family whose tokens depend on
the chunk partition failed leg (a) with a correct restore (Inkling 2 Mini,
Studio run 20261130T234536Z: warm and cold prompts equal, 243 cached tokens,
greedy reasoning tokens differing at output 5). Both turns must also report
the same prompt token count. A stale or wrong restored state still fails: a
checkpoint below the cached length is no usable handoff, and a wrong state
changes the warm output. A hit inside turn 1's prompt splits the cold turn at
the hit only. Lab builds only (`DEBUG` or `MACPROVIDER_LAB_HARNESS`) let an HTTP
leg (a) cold request name the same chunk ends in its conversation key
(`~labsplit:`); release builds do not compile it, so no buyer key splits a
prefill. Every other rule of item 7 is unchanged.

**Change log v0.3.73 (2026-11-30, FR-CB11: a signed slot ceiling binds only its own hardware class, Related: #2530):**
FR-CB11 item 5: a Mac whose hardware class no positive entry for the served
model carries no longer inherits the lowest `max_served_slots` over every
positive entry. A ceiling signed for other hardware is not evidence about this
Mac (an M5 Ultra serving `zai-org/glm-5.3-flash` was capped at 4 because the
only GLM entry is for the M3 Ultra 256 GB). With no matching entry, or an
unknown hardware class, there is no policy ceiling; the FR-CB10 self-check
(exactness probe and net gain at each width) and the memory fit bound the
rows. Entries for this Mac's hardware class still decide the ceiling as in
v0.3.70. Rollout-off revocations, the emergency override, the unverified
policy rule and every other bound are unchanged.

**Change log v0.3.72 (2026-11-30, signed policy load pairs a fresh catalog at serve start, Related: #2530):**
A catalog-mismatched policy is still equivalent to no acceptance coverage.
What changed is where the catalog comes from: a `serve` start now reads the
candidate catalog and the CB policy past the local HTTP cache (SPEC-023
v0.22.54 §3.8 rule 7). Before, a start within the feeds' `max-age` of an
earlier fetch, just after a catalog activation, paired the previous
release's cached catalog with the new release's policy, resolved
`update_required_empty_off_fallback`, and served with CB off. A start that
races an activation between its two reads can still see a mismatch; the
policy then stays off exactly as before, which only a restart re-resolves
(the policy, slot plan and self-check are fixed at load). Its session still
moves to the new catalog: the hello ack re-hellos it with the verified
envelope (SPEC-023 §3.6).

**Change log v0.3.71 (2026-11-29, FR-CB10: the exactness probe fits a lowered served context, Related: #2530):**
FR-CB10 exactness probe items 1 and 5: on GPUs whose route boundary is 4096
keys, the long probe row needs 4,616 prompt tokens plus its completion, so a
served context below that recorded `probe_shape_unavailable` and the Mac
could never batch. A served row reads at most C − 1 keys (C = prompt plus
completion budget, which the scheduler caps), so a context C ≤ 4096 never
reaches the two-pass kernel; its probe crosses the 1024-key boundary instead
and its key says `route1024`, so its result never qualifies a context that
reaches 4096 keys. A context above 4096 that cannot hold the full long row
shortens that row to fit, still starting at or past 4096 keys. The probe
keeps rows on both sides of its boundary, a crossing row from three rows,
unequal lengths, its comparison and tolerance. Contexts that hold the full
shape keep their shape and key. A context from 4,097 to 4,095 + the
completion length (4,143 at the default 48 tokens) still fits no row past
the boundary and stays `probe_shape_unavailable`.

**Change log v0.3.70 (2026-11-29, FR-CB11: hardware-scoped `max_served_slots`, Related: #2530):**
FR-CB11 item 5: the signed served-slot ceiling was the lowest
`max_served_slots` over every positive entry for the model on any hardware,
so evidence measured on one Mac class capped every other class, the owner pin
included (an M3 Ultra pinned to 8 served 4 for `qwen3-8b` and
`llama-3.1-8b`, whose only capped entries are for an M3 16 GB and an M5
32 GB). Positive entries carrying this Mac's `hardware_class` now decide the
ceiling, and entries for other hardware do not cap it. A Mac whose hardware
class no positive entry for the model carries keeps the previous rule (the
lowest over every positive entry), so the ceiling is never lifted without
signed evidence for that hardware. Rollout-off revocations, the unverified
policy rule and every other bound are unchanged.

**Change log v0.3.69 (2026-11-29, FR-CB10: a first `no_net_gain` is re-measured, Related: #2530):**
FR-CB10 item 2: on a Mac with no prior grant, a `no_net_gain` decision is no
longer final on its first sample. It schedules a re-measurement of the full,
unchanged check after 1 h, then 2 h, waiting for an idle window like every
re-measurement of a stored decision. Three consecutive `no_net_gain` results
settle the key serial (no re-measurement scheduled), which is when FR-CB9 reads
it as a one-row verdict for the serial-only small-row route; until then the
key counts as a pending re-check. A grant resets the count. Batching still
serves only on a measured exact gain of at least 1.2x.

**Change log v0.3.68 (2026-11-27, FR-CB1/FR-CB11/FR-CB16/FR-CB17/AC-24: paged reservation raises above full-context fit, running-build revocation, owner-pin warm swap, and suspend-plus-preempt pool pressure handling, Related: #2530):**
FR-CB11 item 3: scheduler row capacity for an autotune-derived provider is the
larger of the full-context `memory_fit_cap` at the served context (or the
chip/RAM tier constant when that fit is unknown) and the SPEC-023-R018
paged-reservation fit, so the paged plan only raises and never serves fewer
rows than the full-context fit. A 1-row result keeps the served context, except
an Inkling continuous-batching cache priced at full history across every visit
(SPEC-023 v0.22.50), which serves the largest context fitting two
paged-reservation rows (or one honest row when two do not, or when withheld,
emergency-off, or capped at 1). Rollout-off revocation withholds one row only
when the loaded model SHA-256, Metal library SHA-256, and kernel identifier all
match (a missing digest does not withhold), including on owner-pinned warm
swaps. An owner-pinned warm swap keeps the owner pin (bounded by the target
model's signed ceiling, running-build revocation, and physical memory cap) and
its full-context memory bound; an autotune-derived warm swap uses the target's
planned row count and paged-context rule. FR-CB1 / FR-CB16 / FR-CB17 / AC-24:
multi-row admission continues to reserve `prompt + decodeHeadroomTokens` against
a paged-KV pool sized to `context + (rows − 1) × min(context, 4000)` (maxed
across warm-switch targets) so omitted `max_tokens` never serializes CB. On
`capacityExceeded`, the scheduler first evicts idle non-leased retained
paged-KV entries from `ConversationCache` in LRU order and retries before
suspending, preempting, or failing. When a batched or reattached cached-turn
row still hits `capacityExceeded` on single-step block extension, it suspends
until blocks free; if every active row is suspended, the scheduler preempts a
victim with no buyer-visible output (`outputTokens.isEmpty`, newest prefill
first, bounded by `maxPreemptionsPerRow`), parks it so it resumes at
`minCapacity` as soon as blocks fit without blocking waiting requests that fit,
and recomputes its committed KV prefix via prefill on resume (note: prefill
recompute uses prefill numerics and skips the serial last-token boundary, so
greedy output after a resume can differ from uninterrupted decode). If every
deadlocked active row already has buyer-visible output (or no-output victims
exhausted `maxPreemptionsPerRow`), the newest row fails at once with
`continuous_batching_pool_capacity_preempted` instead of parking past the
gateway idle timeout. Only an unresolvable lone row fails with
`continuous_batching_block_extension_failed`.

**Change log v0.3.67 (2026-11-26, FR-CB2: an Inkling 2 row prefills on the serial route's step, Related: #2505):**
FR-CB2: a family whose rows reserve their last prompt token for a one-token
forward (`inkling2`, SPEC-039 v0.1.39) prefills on the serial route's exact
partition: the operator's `prefill_step_size`, when set, is the chunk even
above the family ceiling, and the serial stride takes the whole chunk. This
keeps the CB row's tokens equal to serial decode; the row's prefill peak is
the serial route's own peak at the same setting. Every other family keeps the
ceiling and the per-iteration budget.

**Change log v0.3.66 (2026-11-24, FR-CB2: with no row decoding, a ragged peer joins the head only when it finishes with it, Related: #2478):**
On a backend that shares a prefill group in one forward (no
flattened-token cap), while no row decodes, a prompt row at another offset
than the head joins the head's forward only when it has as many prompt tokens
left as the head. Rows that arrive while a prompt prefills therefore wait for
its first token and then prefill together at one offset. Before, the
per-iteration leftover let some of them ride the head's forwards: the head's
first token paid for their chunks, and the rows that rode left the others at
offset 0, so the arrivals prefilled in two groups instead of one. In the
SPEC-048 R015 `s4-p1536-o512` gated cell this happened only on the native arm,
whose text preparation lane (`qwen3_5_mtp_v1`) admits arrivals during the
head's forwards; it cost the native row about 1.2 s of first-token latency
and the gated TTFT p95 about +6% against ordinary CB with no MTP drafting.
In those cells the ordinary arm's arrivals miss the head's second forward by
about 4 ms, so the ordinary arm already prefills them as one group; the rule
makes the native arm's prefill grouping deterministic and identical to the
ordinary arm's. Measured (Studio window r2, 12 blocks per arm, A1/B/A2): s4
gated native TTFT p95 20.61 -> 19.54 s, and the R015 TTFT, TPOT and throughput
bounds against ordinary CB all PASS. s2 native TTFT p95 10.25 -> 10.60 s
(+3.4%) because the arrival no longer shares the head's second forward (head
TTFT -18%, head TPOT about +7%, per-request e2e about -2.3%); the s2 TPOT bound
failure reflects the per-step held-row overhead tracked in #2489.
While a row decodes, and on a serial-cohort backend (v0.3.24, v0.3.49), the
rule is unchanged. Each row keeps its own chunk partition, so no token
changes.

**Change log v0.3.65 (2026-11-23, FR-CB9 `mixed`: the stored route is read only for a turn that can hit, and a stock order entry beside `row_invariant` takes the cheaper of re-prefill and split, Related: #2462):**
Admission reads the stored conversation-cache entry only for an ordinary
request that may take a conversation-cache lease in a `mixed` process, and
only when `begin`'s own reuse predicate (one function both call, so they
cannot drift) accepts it for that prompt with the request's own arguments;
the lookup also returns the prompt tokens the hit would reuse. A request whose entry is
`stock_order` admitted while a `row_invariant` request is in flight keeps
`stock_order` (reason `conversation_cache`, two forwards per step while both
decode) only when reused tokens x prefill cost per token exceed expected
overlap tokens x the cost of the extra forward per step; otherwise it joins
`row_invariant` and re-prefills (new reason `conversation_cache_join`). A
`stock_order` conversation overlapping `row_invariant` therefore pays at
most min(re-prefill, split) instead of either one unconditionally. A
`conversation_cache` admission whose lease then misses logs
`event=small_m_route_admission_miss reason=stored_route_stale`. A request
without `max_tokens`, or one beside a native request reserved but not yet
admitted (its budget unknown), takes its overlap from a budget near the
context limit, so it nearly always joins. Every other case is unchanged.

**Change log v0.3.64 (2026-11-23, FR-CB9 `mixed`: a stored conversation-cache entry decides first; every `row_invariant` request is joinable, Related: #2462):**
In a `mixed` process an ordinary request whose conversation key has a hot
stored conversation-cache entry is admitted on that entry's route (reason
`conversation_cache`) even while requests of the other route are in flight,
so the turn reuses its KV instead of re-prefilling on the other route; the
scheduler runs one forward per route while both routes are active (v0.3.65
bounds that cost). Otherwise an
ordinary request joins `row_invariant` while any `row_invariant` request is
in flight, now including one admitted `conversation_cache` (reason
`native_active`), else takes `stock_order` (reason `idle`). The worst case
equals the process-wide `row_invariant` serve (every row one route, every
turn hits) except for a split while a `stock_order` conversation turn
overlaps a `row_invariant` row: a hit beats a re-prefill, whose cost grows
with the context (v0.3.65 replaces this with a cost rule). The v0.3.63 lab window measured both
gaps: an unkeyed row beside a keyed `row_invariant` turn ran its own
forward (aggregate 31.39 against 40.99 tok/s process-wide, -23.4%), and a
keyed turn with a `stock_order` entry admitted beside a native row
re-prefilled on `row_invariant` (TTFT 5.38 s against 0.71 s). An entry is
still never reused across routes (AC-26, SPEC-037 v0.2.8 route class). The
`joinable_row_invariant` log field now counts every `row_invariant` request
in flight. No other behaviour changes.

**Change log v0.3.63 (2026-11-22, FR-CB9 `mixed`: ordinary requests join `row_invariant` while one is in flight, Related: #2462):**
In a `mixed` process an ordinary request admitted while any `row_invariant`
request (native, or ordinary admitted this way) is in flight, active, queued
or decided native at registration and not yet admitted, is admitted on
`row_invariant` for its whole life. With none in flight it takes the route of
the hot conversation-cache entry stored for its key, so a keyed
conversation's next turn reuses its KV, and otherwise `stock_order` as
before. A request on `row_invariant` only for its own conversation-cache
entry does not pull other ordinary requests onto `row_invariant`. The lab window measured two forwards
per step (one per route) at 1 native + 2 ordinary rows on Qwen3.8-27B: mix
aggregate output 34.7 against 44.7 tok/s on a process-wide `row_invariant`
(-22%), because each step read the weights twice. The rule keeps such a step
one forward per decode kind. A native request admitted while `stock_order`
rows are in flight still splits forwards per route until those rows finish;
later ordinary arrivals join `row_invariant`, so the `stock_order` set
drains. Each admission logs `event=small_m_route_admission route=...
reason=native_admitted|native_active|conversation_cache|idle`, and local
`/v1/status` adds
`continuous_batching.small_m_route_admissions`. No other behaviour changes.

**Change log v0.3.62 (2026-11-22, FR-CB9 `mixed` keeps out of NAX GPUs; prefill pauses stay on one route, Related: #2462):**
On a GPU where the MLX core takes its NAX quantized-matmul kernels (macOS
26.2 or later, architecture generation 17 or later, 18 for a phone), both
small-row routes select the same kernels, so `mixed` would split forwards
and caches for no gain: such a process keeps `row_invariant` process-wide,
as before v0.3.61, with its native reason, checked before a fallback or
the operator override. So does a lab build that kept an inherited
`MLX_METAL_QMV_MMA_WK` (reason `native_mtp_qmv_mma_wk_inherited`): the core
applies it to both routes' ops. The SPEC-039 attach isolation probe runs on
the process route. A DeepSeek V4 prefill decode pause (FR-CB4) serves only
decoding rows on the prefill's route. A one-row verdict recorded by a
`mixed` process logs the next start's mode from the same decision as
startup. No other behaviour changes.

**Change log v0.3.61 (2026-11-22, FR-CB9 `mixed` small-row route: stock order process, row-invariant native requests, Related: #2462):**
FR-CB9 adds a fourth process mode, `mixed`. A `serve` process that today
keeps `row_invariant` only because native MTP may activate (no draft model,
no shard-group role, no other warm-swap target, no further model, not an
autotune child, batching can activate, no `stock_order_fallback` and no
operator override) now runs on `stock_order`, and each native-admitted
request runs on `row_invariant`, fixed at admission for its whole life
(prefill chunks, decode, native verify, ordinary fallback before or after
output). A forward never holds rows of two routes: when both kinds are
active the scheduler runs one forward per route, so every existing
`row_invariant` and `stock_order` guarantee holds for its rows unchanged.
The MLX core captures the route and its `qmv_mma` partial-sum count per
quantized-matmul op at graph build from a thread-scoped value (default: the
process value, read once); both are part of primitive equivalence and of the
compile cache key. FR-CB10 verdicts stay keyed by the process route
(`+small_m_stock_order`); a `stock_order_fallback` for the startup identity
disables `mixed` (the process takes `row_invariant` as before). The
v0.3.56 drafter-load refusal becomes: refused on `stock_order`, allowed in
`mixed`. The SPEC-039 two-row attach probe runs within one route. SPEC-037
v0.2.8 tags cache entries with the request's route class. Basis: on a
process pinned to `row_invariant` for native MTP, ordinary rows ran at
0.90x of `stock_order` in the CB self-check and 0.87x in the lab layer
benchmark for a 27B model (26.45 against 30.38 ms per pass), and native
requests measured 0.85-0.88x of stock-order ordinary decode at about 30K
tokens of context, one row. Native requests are unchanged (SPEC-048 R003
0.1.121).

**Change log v0.3.60 (2026-11-18, FR-CB14 width selection uses a 3% noise band instead of the calibrator's 15% tie band, Related: #2409):**
The self-check prefers the lowest k within 3% of the best gain, not 15%.
Candidate widths are already memory-bounded and verified exact, so the band
only absorbs measurement noise (repeated same-window one-row runs spread 0.4-0.6%); the 15% band hid real
gains (1.349/1.513/1.660 at 2/3/4 now selects 4). The calibrator's own 15%
is unchanged for its other uses.

**Change log v0.3.59 (2026-11-16, FR-CB2 hybrid Qwen MoE family prefills in chunks of up to 2048 tokens, Related: #2402):**
FR-CB2: the hybrid Qwen MoE family (paged-KV family `qwen`, MoE dispatch and
recurrent gated-delta layers: Qwen3.6-35B-A3B and Qwen3.5-35B-A3B) takes the
2048-token prompt chunk ceiling on the batching path, like `glm5_next`,
whether or not other rows decode. Its rows prefill in balanced chunks of up
to 2048 tokens (1527-1533 tokens for a prompt of about 3060, 2001-2044 for
long prompts). Non-hybrid Qwen MoE models (Qwen3-30B-A3B-Instruct-2507,
Qwen3-Coder-30B-A3B-Instruct), dense Qwen and every other family keep 512
until measured. An operator-set `prefill_step_size` still lowers the
ceiling, and the prefill decode window scales to 32, capped by the 16-step
lockstep window, so it is 16. With no row decoding, the family's idle
prefill cohort is sized by the 512-token chunk, so rows arriving together
share at most the per-iteration budget (2048 tokens by default) in one
forward, as before the change, and each row keeps its own chunks: four equal
long prompts prefill one row per forward. While a row decodes, a turn takes
at most the per-iteration budget as before. Several rows prefilling at once
was not measured for time or memory. Measured on one lab-harness build, M3
Ultra (256 GB), Qwen3.6-35B-A3B, batching path, route `row_invariant` set by
a lab override, one row prefilling: one request's time to first token
1.472/1.491 s at 512 vs 1.358/1.392 s at 2048 with about 3060 prompt
tokens, and 6.386/6.382 s vs 5.666/5.615 s with about 12250. Decode speed
changed by about 1% (means -0.4% and -0.9%, largest single trial
-1.2%: 107.7-107.8 to 107.2-107.4 tok/s; 101.8 to
100.6-101.2). With native MTP active (native-mtp-bench s1 cells, 2048 for
the lone row, exploratory bench policy) native TTFT went from 1.804 to
1.588 s at p3500 and from 8.137 to 6.931 s at p14000 with 0 parity
mismatches; the p14000 row is beyond the signed admission's 4096-token
prompt cap (lab-only), and one of its two blocks stopped at 29 tokens in
both arms. Memory: process RSS stayed about 18.4 GiB in every arm; peak
physical footprint in the bench rose from 20.5-20.8 to 21.4 GiB at p3500
and from 22.0-22.1 to 22.5-22.8 GiB at p14000; serve `top` memory (1 GiB
resolution) went from 20 to 22-23 GiB at about 3060 prompt tokens and from
22 to 24 GiB at about 12250. Text: answers differ between chunk 512 and
chunk 2048 in every one-request cell. At the first differing token of the
six prompts run alone, one full-prompt mlx-lm forward has a top-two logit
gap of 0, 0, 1, 1, 3 and 5 steps of the logit spacing (at most 0.625
logit); in five the two builds' tokens are that forward's top two and in
one the 512 build's token is not; the forward's top token is the 2048
build's in three and the 512 build's in two. A row's text under load equals
its text alone at both chunk sizes. The FR-CB10 self-check in the 2048 arm
was granted with every width conformant; its 2-slot width measured gain
0.98 (1.04 and 1.03 in the other arms, one sample each). A hybrid Qwen MoE
scheduler prefilling above 512-token chunks keys its FR-CB10 result on the
chunk (`+chunk2048`), so a grant measured at 512 re-runs the probes; every
other model's key is unchanged. An idle-only design (2048 while no row
decodes, 512 otherwise) was measured on the same build and dropped: it made
a prompt's text depend on load and gave nothing under load. Cost: a row
decoding while a second ~12.1k-token prompt prefills waits up to about
1.2 s per chunk instead of 0.38 s (inter-token p95 794-806 ms vs 275 ms,
max 1197-1223 ms vs 381-382 ms), while the second prompt's TTFT falls from
8.356/8.398 to 6.541/6.635 s. Not measured: other chips; several rows
prefilling at once. Dense Qwen stays 512 because its serial-path gain was
0.5-1.7%. The change sits in the decode-path manifest, so the decode-path
digest changes (SPEC-048 R013).

**Change log v0.3.58 (2026-11-16, paged KV rows leave a decode batch only on the model container, Related: #2396):**
No normative change. The provider's paged-KV backend detached the layer
caches of rows still decoding when `finish` for a batch-mate ran on the
scheduler while the next decode window repacked those caches, so a row
failed with `paged_kv_block_table_mismatch` after one window decoded with
some layers missing their history. `finish` and the native-MTP verify entry
now only drop the decode session under the backend lock; the next operation
on the model container releases its rows. The block-table check is unchanged.
The decode-path digest changes.

**Change log v0.3.57 (2026-11-16, further models keep the row-invariant route, Related: #2338):**
FR-CB9 item 3: a `serve` process configured with further models
(`warm_models`, SPEC-001-R017) counts as having another model and keeps
`row_invariant` (reason `switch_targets` unless an earlier rule already
names one), because the route is decided once
from the startup model and a further model's native MTP needs the
row-invariant pair. A process without `warm_models` is unchanged. A further
model loaded later into a `stock_order` process (`models warm load`) runs its
own FR-CB10 self-check on that route and its native-MTP drafter load is
refused there, as for the startup model.

**Change log v0.3.56 (2026-11-15, stock order small-row route, Related: #2389):**
FR-CB9 adds a third MLX small-row route, `stock_order`
(`MLX_METAL_SMALL_M_ROW_INVARIANT=2`): one row takes upstream's one-row
kernel, a forward of exactly two rows an exact kernel whose rows equal the
lone row bit for bit, and forwards of 3-16 rows the batch kernel. A `serve`
process that can batch ordinary rows and has no native MTP that may
activate, no draft model, no shard-group role, no other warm-swap target and
is not an autotune child now takes it instead of `row_invariant`; every
process that needs the row-invariant pair keeps it, and the serial-only rule
is unchanged. A native-MTP drafter load is refused on `stock_order`. FR-CB6
states how the accepted numerical tolerance covers the 3+-row difference.
FR-CB10: on `stock_order` a width of three or more rows is compared with
each prompt's same-order reference (the prompt run as three identical rows,
row 0) instead of its lone run; the reference's rows must be identical, and
the stored key carries the route. From three rows the throughput passes
also run as cohorts, and a probe, reference or pass is judged only if every
row decoded each token beside its whole cohort (each row then keeps one
forward and one kernel order); a run that may mix orders is a shape not met,
never a divergence. The gain keeps its end-to-end definition but no longer
credits prefill overlapping decode at those widths. A width whose
same-order references (three copies of a probe prompt) do not fit the
paged-KV pool is not measured on this route. A failure found on
`stock_order` (a row divergence, a crash, a failed SPEC-039 attach probe or
an unfit reference) never sends a start to `serial_only`: the verdict store
records a sticky `stock_order_fallback` for the startup identity and the
next start takes `row_invariant`, whose own grant and self-check are
untouched; a failure measured on `row_invariant` keeps the existing rule.
SPEC-037 v0.2.7 gives the route its own disk decode-path class. Run in the provider on an M3 Ultra: one request
over HTTP, and a lab serve with batching granted at 1, 2, 3, 4 and 8
concurrent requests on Llama 3.1 8B and a 27B model. The config key
`small_m_route: row_invariant` puts a process that would take `stock_order`
on `row_invariant` (reason `operator_row_invariant`) in every build, with
batching left on; it accepts no other value.
**Change log v0.3.55 (2026-11-15, FR-CB2 bypass count resets when a row leads, Related: #2366):**
FR-CB2: a row that leads a prefill turn counts its bypass turns from zero
again. An aged long prompt therefore leads one turn and then yields to the
shorter prompts again. Before, it led every turn until its prompt was done.
Measured on an M3 Ultra (GLM-5.3-Flash, 4 served rows, a 71K-token prompt,
nine 4.3K-token requests arriving during its prefill): the first two short
requests got their first token in 31 s and 42 s. The other seven waited
224-292 s, for the whole remaining long prefill, after the long row aged. A
long prompt under a steady stream of shorter ones now leads one turn after
every 8 turns in which later-queued rows pass it, so it still finishes, and
its first token comes later than before under that load. This is a deliberate trade
in favour of short-request latency.

**Change log v0.3.54 (2026-11-14, DeepSeek V4 prefill yields between tiles, Related: #2352):**
While a `deepseek_v4` reference chunk stays one forward, ordinary rows that
are already decoding may take one decode step between evaluated prefill
tiles. Those steps are separate decode forwards. The prefill token span is
unchanged, and decode tokens are not part of that forward. Grammar rows,
native-MTP rows, and rows with a non-zero presence or frequency penalty do
not take these steps.

**Change log v0.3.53 (2026-11-14, `probe_shape_unavailable` settles the small-row route, Related: #2325):**
FR-CB9: `probe_shape_unavailable` (configured rows >= 2 but not even two
exactness-probe rows fit the served context or the paged-KV pool) now settles
the key, so a Mac that records it, such as an 8 GB Mac on its default
configuration, takes the serial route from its next start and serves one row.
The startup identity now also keys the resolved paged-KV block size and pool,
the last input to that bound it did not cover. Stored verdicts re-key once:
the next start reads no verdict, runs the invariant route and re-measures.

**Change log v0.3.52 (2026-11-14, FR-CB14 MSB-03 bar for per-row prefill backends, Related: #2331):**
FR-CB14: on a backend whose prefill group runs one forward per row (its
flattened-token cap is below the group's tokens, as FR-CB2 v0.3.49 names it),
batching cannot shorten prefill, so MSB-03's makespan ratio is bounded by
`(P + D_serial) / (P + D_batched)`. For such a backend the MSB-03 bar is
short-request TTFT at most 2x serial and makespan above 1.0x serial, with the
measured ratio recorded per release. Backends that share the prefill forward
keep the above-1.2x bar. `msb-throughput --scenario msb03` reports the bar and
the prefill kind. GLM-5.3-Flash (M3 Ultra, prompts 512/1024/1536/2048,
`--decode-tokens 128 --runs 3`) measured 1.18x and 1.19x, at the lower edge of
its 1.19x to 1.22x ceiling. msb03's usage check now expects the request's
`decodeTokens + 1` completion tokens (the prefill's sampled token plus the
timed decode steps), which the scheduler reports.

**Change log v0.3.51 (2026-11-14, small-row route from resolved state, Related: #2335):**
FR-CB9 decides the serial small-row route from resolved state instead of
explicit configuration only. Native MTP `auto` counts as inactive when the
admission set the loader reads (the baked feed on an ordinary install) has no
verified entry for the loaded model and artifact digest; an unreadable or
unverifiable set keeps the invariant route. A decided one-row self-check verdict on the key
the startup identity resolved to counts as batching unable to activate, so an
ordinary install whose self-check found no net gain takes the serial route from
its next start. Re-checks wait for a start on the invariant route. Warm-swap
targets keep the invariant route. Only a one-row reason that settles the key
counts (`no_net_gain`, a row divergence, a crash, a configured single row); a
reason that re-runs on ladder-bound growth keeps the invariant route, and a
serial-only process serves with continuous batching off and reports its
stored one-row decision as a refused self-check whatever the signed policy
says. The route follows the core's C `atoi` parse of the variable, and every
other command that runs MLX compute pins the invariant route, removing an
inherited value.

**Change log v0.3.50 (2026-11-13, serial-only small-row route, Related: #2335):**
FR-CB9 states that a row must compute the same bits alone and inside a batch
in every process that can batch, and names the one configuration that can
never batch: continuous batching set `off` explicitly, native MTP `off`, no
draft model, no shard-group role, not an autotune child. Such a `serve`
process takes the MLX fork's pre-window small-row quantized route (per-row
`qmv` below the `qmm` limit)
(`MLX_METAL_SMALL_M_ROW_INVARIANT=0`), builds no scheduler and keeps disk KV
on a separate decode-path class; every other command runs the invariant route. Every other
state, including a self-check still pending, keeps the row-invariant route.

**Change log v0.3.49 (2026-11-14, FR-CB2 serial-cohort backends run the head's forward first, Related: #2345):**
FR-CB2 prefill packing: on a backend whose prefill group runs each row in its
own forward and returns after the last one (its flattened-token cap is below
the group's tokens; `glm5_next` pagedMLA, 8 tokens), the head and the peers
with as many prompt tokens left as the head prefill first, and the other
peers selected for the turn prefill right after them in the same turn.
Grouping there gains no speed, so a peer in the head's group only delayed the
head's first token. With the serve path's 2048-token turn budget and 512-token
chunks (the msb-throughput harness since #2309), msb03 on GLM-5.3-Flash put all
four rows' first chunks in the head's group, and the 512-token row's first
token waited four forwards (3.84x serial). Each turn holds the same chunks in
the same row order, with the same decode windows, so chunk partitions, kernel
routes, tokens and makespan are unchanged. A backend that shares the forward
keeps the group whole.

**Change log v0.3.48 (2026-11-12, DeepSeek V4 encoder identity and campaign gate, Related: #2111):**
The timed queue-wait deadline restarts while a request with a free slot
waits only on another row's prefill (FR-CB1), so long DeepSeek V4 prompts
admitted one after another do not expire the rows behind them.
DeepSeek V4's chat-template identity binds the real reference encoder bytes
ported by its built-in renderer, rather than an absent Jinja template. The
signed policy schema and exact tuple matching remain unchanged. FR-CB14 adds
the DeepSeek V4 campaign gate: four-row aggregate decode at least 1.8x the
same build's production serial throughput in the same window, with exact
256-token parity at 1/2/4/8 rows. MSB-02 >1.5x and two-row MSB-04 >1.3x
remain. The 67.44 tokens/s mlx-vlm result is informative only.

**Change log v0.3.47 (2026-11-10, FR-CB2 one head chunk per turn while rows decode):**
FR-CB2 prefill packing: while any row is decoding, the head's prompt gets one
original chunk per turn; the v0.3.46 continuation (the head leading a fresh
group in the same turn) applies only when no row is decoding. A decode window
therefore follows every chunk, so a running row waits one chunk, not the whole
turn budget, per decode window. On an M5, staggered 1K/4K/8K/16K rows under
v0.3.46 gave running rows 4.2 s per token while a prompt prefilled, against
1.9 s for upstream mlx-swift-lm PR #771. Head-first ordering, the peer budget
rule (the head's prompt holds `min(tokens left, budget)`, so a peer shares only
the head's last budget of chunks) and every chunk partition are unchanged.

**Change log v0.3.46 (2026-11-10, FR-CB2 the head's prompt takes the turn budget first):**
FR-CB2 prefill packing: the turn's token budget goes to the head's prompt
first. After each forward the head leads a fresh group with its next
original chunk in the same turn while the per-iteration budget has room
(separate forwards, so no row's chunk partition, chunk length or kernel route
changes), unless a request arrived during the turn and a slot is free for
it: then the turn ends so the new request is ordered at the next turn. A peer that
cannot finish with the head joins its forward only within the budget the
head's prompt leaves (`min(tokens left, budget)` held for the head). Before,
an 8K head and a 16K peer at the same offset shared every 512-token forward,
so on an M5 the staggered 1K/4K/8K/16K run gave the 8K row its first token
after 16 shared forwards (71-82 s against 39 s for upstream mlx-swift-lm PR
#771), and the 16K row, once alone, prefilled only 512 tokens per turn. Rows
with as many tokens left as the head still share its forwards (the cohort
rule), the prefill order (fewest tokens left first, aging) is unchanged, a
continuation never spends the idle cohort allowance, and a turn still ends
with a decode window. A turn's prefill work stays within the configured
budget except for the existing single boundary extension.

**Change log v0.3.45 (2026-11-10, FR-CB2 bypass charging follows arrival):**
FR-CB2 prefill order: a passed-over row is charged a bypass turn only when
the head was admitted after it. Before, a later and longer prompt passed by an
earlier, shorter head aged after 8 turns and then led until its own prompt was
done, holding the earlier prompt's remaining chunks behind it: on an M5,
staggered 1K/4K/8K/16K prompts (8K admitted 5 s before 16K), the 8K row's
first token came at 80 s against 44 s for upstream mlx-swift-lm PR #771,
which finishes one prompt before the next. A stream of later, shorter prompts
still ages an earlier long prompt after 8 turns, so the starvation bound is
unchanged; the fewest-tokens-left order, the idle cohort rule and every
grouping, chunk and kernel-route rule are unchanged. The prefill decode
window stays 8 steps per 512 prefilled tokens: on the M3 Ultra, staggered
1K/5K/10K/20K Qwen3-8B rows at 2 steps gave running rows 308 ms per token
while a prompt prefilled, against 100 ms at 8.

**Change log v0.3.44 (2026-11-10, release UX: self-check authorizes CB and cached turns, Related: #2281):**
FR-CB10: a granted self-check authorizes CB without a signed positive entry;
the signed policy is revocation-only (as v0.3.15 stated), and `/v1/status`
reports `authorized` from the self-check too. Item 7: AC-26 leg (a), a keyed
two-turn cached-prefix parity probe through the serving path, runs inside the
self-check after a granted decision and is stored with it. Passed: cached
turns resume in the batch. Failed or not yet proven: a positive-cached turn
re-prefills cold inside a CB row (`cached_prompt_tokens` 0) and never
serial-routes or leaves the batch; strict `on` no longer fails it. A signed
`cached_turns_accepted` grant is provisional until leg (a) runs. Legs (b) and
(c) are inherited by backend family. `continuous_batching_cached_turns`
defaults on and stays the operator kill switch; emergency off and exact
revocation are unchanged.

**Change log v0.3.40 (2026-11-10, same-architecture variant cached-turns grant, Related: #2189):**
FR-CB10 and AC-26: an entry MAY record `cached_turns_accepted: true` on a
granted donor's AC-26 proof when both name the same `backend_family`, the
entry names the donor as `cached_turns_donor` and equals it on every field
except model, tokenizer, template, the grant and provenance, its own attach
proof and scheduler leftovers passed on its bound binary, and its own AC-26
leg (a) passed there and is cited in its evidence id. Legs (b) and (c) come
from the donor; leg (b) only while the variant has no native-MTP admission.
Catalog generation refuses a `true` entry without that backing and never
refuses `false`; `catalog-activate.sh status` reports a `false` entry whose
family is granted. Every other entry and the runtime are unchanged.

**Change log v0.3.39 (2026-11-09, FR-CB10 admission hold admits buyer arrivals, Related: #2257):**
FR-CB10 item 3: the 20 s buyer-wait bound counts only buyer requests, and
only the time each waits behind the check's exclusive probe residency (held
or queued ahead of it). A compute-score job or KV seed, a buyer queued behind
ordinary work during the drain, or a queue that existed at hold start no
longer ends the hold. A buyer admitted during the drain may still hold an
inference permit when the probe queues. That wait is not check time: it does
not consume the check bound and has its own budget of the hold's drain bound,
ending as a drain timeout (`reason=residency_wait_bound`).

FR-CB10 item 3: a buyer request that arrives during a self-check admission
hold is admitted and waits behind the check's probe, instead of being
refused with the retryable `continuous_batching_stream_backpressure`
(direct HTTP) or `error_queue_full` (relay). On CLI 1.8.281 a provider with
no buyer request in flight refused four sequential direct requests in about
1 ms each while the hold's step ran; on a single-provider model the buyer
had nowhere else to go. The hold keeps the v0.3.23 guarantee: an arrival
does not end it, and the drain does not wait for buyers admitted during the
hold. It yields only once a buyer has waited 20 s
(`selfCheckBuyerWaitYieldSeconds`, about twice the ~11 s hold measured on
1.8.281). The hold still reports no free slot, a cancelled step is deferred
as before, and local-use requests stay declined for the hold.

**Change log v0.3.38 (2026-11-08, MLX memory limit below the GPU working set, Related: #2226, Related: #2249):**
FR-CB2: native runtime startup MUST set MLX's process memory limit to 90% of
Metal's `recommendedMaxWorkingSetSize`, never above 90% of physical RAM, and
re-apply it once the model is resident. MLX's default,
`min(1.5 x working set, 0.95 x RAM)`, sits above the working set on every
Mac, so long prefills and wide batches could ask Metal to keep more bytes
resident than it can. A model that fits the working set but not the 90% cap
keeps its resident bytes plus 512 MiB, never more than the working set.
FR-CB2: an unset `mlx_cache_limit_mb` on a Mac above 8 GiB now defaults to
2048 MiB instead of MLX's own default, which reclaims freed buffers only near
the memory limit. On a 256 GB M3 Ultra, GLM-4.5-Air (56 GB) at a 32K prompt
through `msb-throughput` peaked at 212 GiB physical footprint with no cache
bound. A reference runtime on the same cell with a 4 GB cache bound peaked at
67.5 GB, at the same decode speed (26.6 vs 27.0 tok/s). Every command that
loads a model outside `serve`, and serve's shard-stage path, applies serve's
cache bound and memory limit through one shared selection.
FR-CB17: prompt admission holds a row whose initial KV would take MLX past
that limit while other rows run, and admits it once the scheduler is idle.
FR-CB18: a native-MTP round's complete window must also fit under the limit;
otherwise its depth steps down, as with the existing R012 headroom bound.
Neither path turns continuous batching or native MTP off. A model that fits
keeps its rows and depths.

**Change log v0.3.37 (2026-11-07, FR-CB14 MSB-03 makespan aggregate, Related: #2253):**
FR-CB14: MSB-03's aggregate gate measures end-to-end throughput: decoded
tokens over the makespan, from the first request's arrival to the last row's
last token, against the same requests served one after another on the
production serial path, timed as one back-to-back interval. The old
decode-interval aggregate (earliest first token to latest last token, over the
short prompt's serial decode rate) stays in the report as a non-gating field.
For a prefill-bound model the decode interval contains whatever prefill runs
after the earliest first token, so serving the short request sooner lowered it
without changing completion time: on GLM-5.3-Flash msb03 (M3 Ultra) the v0.3.36
prefill order moved the short row's first token from about 6.0 s to 1.56 s,
both runs finished all four rows at about 23.3 s, and the decode-interval
aggregate fell from 0.70x to 0.55x of serial. The 1.2x threshold, the
short-request TTFT gate (p95 at most 2x its serial baseline) and every
equal-length scenario's gate and aggregate are unchanged.

**Change log v0.3.36 (2026-11-07, FR-CB2 prefill order, Related: #2253):**
FR-CB2: the prompt row with the fewest prompt tokens left leads each prefill
turn; ties keep the round-robin turn order. A row passed over while it stood
ahead of the head in that order is charged one bypass turn, and after 8 it
leads, with other such rows in turn order, until its prompt is done. The idle
cohort turn (no row decoding) may still take more than the per-iteration
budget, but only for rows with as many prompt tokens left as the head.
Mixed-length rows arriving together therefore no longer hold the shortest
row's first token behind the longer rows' chunks: on GLM-5.3-Flash msb03
(512/1,024/1,536/2,048), CLI 1.8.281, the 512-token row's TTFT p95 was
5.99 s against 1.60 s serial (3.8x; gate 2.0x), because its first token
waited for all four rows' first chunks. Equal-length rows arriving together
are unchanged: same order, same cohort forwards. Chunk partitions, kernel
routes, budgets and admission (FR-CB1) are unchanged. The change sits in the
decode-path manifest (`ContinuousBatchScheduler.swift`), so the decode-path
digest changes (SPEC-048 R013).

**Change log v0.3.35 (2026-11-05, MiniMax M3 serial prefill stride, Related: #2189):**
FR-CB2: a `minimax_m3` row (`pagedIndexedKV`) prefills in the serial path's
stride, chunks of exactly the prompt chunk limit from its cursor, instead of
balanced chunks. A chunk that crosses the 2,048-key block-selection threshold
selects blocks for every query in it, so a balanced chunk starting below the
threshold changed the row's tokens against serial (a 2,100-token prompt
diverged at its third token). Grouping, budgets and every other family are
unchanged.
FR-CB6: the batched-isolation attach probe compares `pagedIndexedKV` rows
token for token against the production serial iterator, as it already did
for hybrid rows, instead of a full-prompt recompute. The reference runtime's
own incremental decode differs from its full recompute on this model, so the
recompute reference rejected rows that matched serial exactly.
FR-CB10: MiniMax M3 sizes its own KV cache, as GLM-5-Next and DeepSeek V4
do, so its serve parameters carry no `maxKVSize`. Its sparse caches keep the
whole context for the indexer, and the serve cap made the self-check's serial
baseline fail with `incompatibleCapacity(expected: 65536, count: 60)`.

**Change log v0.3.34 (2026-10-27, Related: #2153, Related: #2143):**
FR-CB2: a GLM resume-boundary chunk may be followed immediately by its row's
next original-shaped chunk in the same bounded prefill turn. The per-forward
chunk limit, original numerical partitions, backend grouping rule and
cancellation checks remain unchanged. No peer row or decode window is inserted
between boundary continuations. A turn MAY exceed its configured token budget
by at most one original-shaped prefill group, then MUST yield; total prefill
work is at most twice the configured token budget. This avoids making a short
boundary chunk spend a full additional turn when the next unchanged chunk uses
the configured forward budget. Reference-plan backends retain their existing
schedule. This changes scheduling only, never CB slots or native-MTP selection.

**Change log v0.3.33 (2026-10-27, bounded 8 GiB serving and probe residency, Related: #2154):**
FR-CB11 bounds every serving row allocation and grant to three rows on Macs
with positive physical RAM at most 8 GiB, retaining tighter limits. FR-CB1
uses caller-bounded production admission without the diagnostic scheduler's
30-second queue deadline. FR-CB10 holds exclusive residency until cancelled
probe work and its native retirement finish; cleanup failure keeps admission
closed for that runtime. AC-25 distinguishes caller cancellation from an
explicit diagnostic queue timeout. The v0.3.32 allocator-cache default in
FR-CB2 remains unchanged.

**Change log v0.3.31 (2026-10-25, GLM-5-Next cached turns on CB rows, Related: #2143):**
FR-CB4 admits a second usable handoff: a GLM-5-Next prompt snapshot
(SPEC-024-R005). Under the unchanged AC-26 grant a positive-cached GLM turn
installs the snapshot into its own CB row (block table starting at the
snapshot length, arrays shared until the row's first write) and resumes
chunked prefill there, with native MTP when the snapshot carries the MTP
head state (SPEC-048 0.1.57). AC-26 adds the GLM proof. Without the grant
every GLM row behaves as in v0.3.30, and every other family is unchanged.

**Change log v0.3.30 (2026-10-24, DeepSeek pipelined decode):**
FR-CB2 permits a bounded lockstep window with one queued lookahead step.
Projection, RoPE and attention run across rows; ragged padding is masked.
Rows own their caches directly. A failed forward invalidates the affected
rows. A stopped row's untrimmed lookahead state is discarded and MUST NOT
be published or reused. Retained-cache handoff remains unsupported.

**Change log v0.3.29 (2026-10-24, DeepSeek V4 pooled-cache batching):**
FR-CB2 admits a `deepseek_v4` backend with row-owned compression pools,
sliding windows and indexer state; decode shares model projections while
retaining each row's absolute offset and attention history. Prompt processing
keeps the reference 2048-token partition and final singleton token per row.
FR-CB10 requires a positive signed policy entry for this new family, plus its
local correctness probes and self-check. This is deployment state, not an
additional default-off runtime flag. No DeepSeek production qualification or
throughput result is asserted by this revision. SPEC-039 v0.1.23 defines the
nonpaged-cache boundary; AC-16 adds the tiny-model exactness fixtures.

**Change log v0.3.28 (2026-10-22, FR-CB2 per-family prompt chunk):**
FR-CB2: the serve path's per-row prompt chunk limit is the backend family's
ceiling. A `glm5_next` (pagedMLA) backend takes 2048 tokens; every other
family keeps 512. An operator-set `prefill_step_size` may only lower the
limit, and the per-iteration token budget still bounds it. The prefill decode
window scales with the chunk, never below its default, under the lockstep
window. Studio M3 Ultra, GLM-5.3-Flash, 8k prompt, same build and oracle:
224.0 prefill tok/s at 512 versus 308.7 at 2048, 16/16 top-1 parity at both,
189 GB peak (#2100). Grouping, kernel-route, FCFS and failure rules are
unchanged. The change sits in the decode-path manifest
(`ServeDecodePath.swift`), so the decode-path digest changes (SPEC-048 R013).
**Change log v0.3.27 (2026-10-21, FR-CB10 target-hardware evidence):**
Qualification-campaign evidence may come from the operator-designated target
hardware under SPEC-023 R025 v0.22.29. Legacy provenance fields retain their
names and bind the actual qualifying build and immutable record, not an
unmeasured signed release. Runtime correctness and admission gates are unchanged.
**Change log v0.3.26 (2026-10-21, FR-CB2 Qwen prompt admission and grouping):**
FR-CB2 and AC-16: a backend bound to the validated `qwen3_5_mtp_v1`
admission adapter may include native-MTP prompt rows in a shared ragged
prefill forward. Each row keeps its own target cache and hidden-state slice;
only native rows seed a drafter. Text prompt preparation for this capability
also proceeds independently of the target-forward lock, so arriving requests
can reach scheduler admission during an occupied target forward. This does
not guarantee that staggered arrivals form a compatible group. Existing chunk,
FCFS, kernel-route, recurrent-state and failure rules remain in force. Other
adapters retain the equal-offset restriction or the existing serial-cohort
path. Acceptance requires real-model target-cache, output and drafter-seed
parity, including a subsequent capacity downgrade to ordinary decode.
Preparation parity, generation ownership and admission during an occupied
target forward are tested separately from hardware performance acceptance.

**Change log v0.3.25 (2026-10-21, FR-CB6 explicit sampling controls):**
Active top-k/repetition controls cannot enter a row sampler that cannot
represent them. Existing canary serial fallback and strict refusal apply;
identity controls preserve routing and signed native admission is unchanged.

**Change log v0.3.24 (2026-10-19, FR-CB2 serial prefill cohorts):**
FR-CB2: on a backend that prefills every row of a prefill step in its own
forward (no two-row shared forward fits its flattened-token cap at the
smallest chunk that may group; `glm5_next`: 8 tokens against 144-token
chunks), the rows of a step are a serial prefill cohort, which claims no
batched prefill, and a native-MTP prompt row now joins it like an ordinary
row. It still prefills alone, on the serial path, so no forward changes
shape; only the order of chunks does. Kept out of the group, a native row
prefilled alone and ahead of the rows that arrived with it, whose prefill
then stalled its decode: on the GLM-5.3-Flash R015 gated cells (CLI
1.8.256), where every native row ran at depth zero, the native arm's first
row got its first token about 1 s earlier and the windowed decode rate read
-6% (2 rows) and -10% (4 rows) at an end-to-end ratio of 0.99. Backends on
which grouped rows can share a forward keep the equal-offset rule for native
rows.

**Change log v0.3.23 (2026-10-19, FR-CB10 admission hold for a due check):**
FR-CB10 item 3: a check that must run on a key with no stored decision (a
new runtime identity on a Mac with a prior grant, `prior_grant_pending_recheck`,
or a first qualification) never found an idle window under steady buyer
traffic; on CLI 1.8.250, 1.8.251 and 1.8.256 the operator stopped the buyer
traffic by hand. Once such a check has been due for 2-17 minutes on a busy Mac,
the provider holds admission: it stops admitting new requests (they are
refused with the retryable queue-pressure status and routing sees no free
slot), lets in-flight requests finish within the drain bound without
cancelling any, runs the check for a bounded interval (initially 5 minutes,
doubling after consecutive bound yields up to 20 minutes), and re-opens admission.
The prior grant keeps serving until the check decides. A hold never starts
under an operator pause, a drain or a valid lifecycle lease, and one that
appears during it ends the hold as a yield. Re-measurements of a stored
decision still wait for an idle window. `/v1/status` reports the hold.

**Change log v0.3.22 (2026-10-19, FR-CB11 signed served-slot ceiling):**
FR-CB10 and FR-CB11: a positive signed policy entry may carry
`max_served_slots` (SPEC-023 v0.22.28), the most slots its model artifact may
serve on any Mac. The self-check's ladder measured every width up to the
scheduler rows, which come from the memory fit, the paged-KV pool and the
served hard cap; none of these is a throughput bound. On the 256 GB Studio,
GLM-5.3-Flash was granted 16 slots while its throughput evidence covers 1, 2
and 4 rows. Only an owner pin bounded it, and autotune drops the owner source
when it re-applies. The ceiling now caps the scheduler rows at startup, the
ladder bound, every stored, prior or provisional grant, the owner pin and the
warm-swap count. It never raises a count, and an entry without it behaves as
before.

**Change log v0.3.21 (2026-10-17, FR-CB10 decode-only gain for glm5_next):**
FR-CB10: for `glm5_next` models only, the self-check's throughput gain
compares decode rates instead of end-to-end rates. Its slow prefill
dominates the short-prompt throughput passes, which pulled the ratio toward
1 (1.04-1.06x at k = 2..4 on the Studio while its steady batched decode
measured 1.18x / 1.40x at 2 / 4 rows). The serial rate is each prompt's
tokens after its first over the time from that first token to its last; the
batch runs as a cohort and its rate is the cohort's decode tokens over the
common span in which every row decoded together. Its key carries probe
version `cb-probe-v3`. Every other model family keeps the end-to-end
measurement and `cb-probe-v2`, so their stored results are unchanged.

**Change log v0.3.20 (2026-10-15, FR-CB10 exactness probe):**
FR-CB10: the self-check's isolation probe now exercises the failure it
missed. On the Studio, main's self-check granted 16 rows while 16 rows in one
forward flipped 30-38 greedy tokens: its short prompts were prefilled a few
at a time, so rows rarely decoded all together, and its 1.0-logit near-tie
rule excused the flips it did see (two, at a 0.125 logit gap). Each width k
now first runs an exactness probe: k rows with unequal prompt lengths on both
sides of the device's vector-attention route boundary (1024 keys on
Max/Ultra-class GPUs, 4096 on the others) and, from k = 3, one row that
crosses it while decoding. None is admitted before all are queued, and none decodes while
another is still prefilling, so all k decode in the same forwards, split by
the FR-CB2 row bound exactly as served. Every row must decode at least
max(16, serve window) tokens beside the whole cohort, and must equal its lone
run token for token. A first difference is excused only at an exact tie
(stock serial top two within 1/1024 logit), and is counted. A width whose
rows did not all decode together, or a Mac whose pool or served context
cannot hold the probe at a width, verifies no width at or above it, and that
shape bound also caps stored, prior and provisional grants. The stored key
gains the probe version and route boundary, so results re-run once; a
stored grant keeps serving during the re-run.

**Change log v0.3.19 (2026-10-14, #1570 — relay preflight before the opening chunk):** The coordinator commits a buyer's streaming response on the provider's first chunk, and the relay sent its opening role chunk before tokenizing the prompt. A prompt over the served context therefore failed after commit, as a mid-stream `provider_error`, although v0.3.5 specifies a pre-commit 413. The relay now runs the runtime's full preflight (tokenization, the `context_length_exceeded` check and the paged-KV attach check) before the opening chunk, as the direct HTTP path already did, so that rejection ends as `error_context_exceeded` with `chunks_sent: 0` (coordinator 413 `context_exceeds_capacity`, not retried, not breaker-qualifying). A relay-blind request, already tokenized and context-checked by its relay-blind preparation on the same handle, keeps the paged-KV attach check only. A `cancel_request` that arrives during preflight ends the request before the opening chunk with the usual `cancelled` end frame. Rejections that only the scheduler can make (a prompt that leaves no room for one output token, pool capacity, queue-wait timeout) still happen after the opening chunk; making them pre-commit needs an admission signal from the scheduler to the relay and is not in this version.

**Change log v0.3.18 (2026-10-11, decode and verification row isolation):**
FR-CB2: the kernel-route rule now also covers shared decode and packed MTP
verification. Rows of different lengths share one KV buffer padded to the
longest row. MLX's vector attention kernels pick one or two passes, the
two-pass partition count and a no-mask GQA variant from the key length of
the call, so through one padded call a row's reduction order could depend on
its neighbours. On the Studio, before this change, served-model decode rows
of 600 and 901 keys beside longer rows had logits up to 0.75 apart from
their lone runs. A padded row whose own key length selects another route
than the padded call now attends in its own call over exactly its own keys.
Rows on the padded call's route keep sharing it, because within one route
padding does not change a row's bits. A decode forward also carries fewer
rows than the device's smallest quantized-matmul vector limit, so every
projection stays on `qmv`; at 16 rows in one forward on the Studio, rows
differed from their lone runs in 255 of 256 steps and 30-38 greedy tokens
flipped. Packed native-MTP verification is bounded the same way, counting
rows x width target tokens. A padded forward whose model attended outside
the per-row path fails its rows before sampling, and the model then decodes
and verifies one row per forward.

**Change log v0.3.17 (2026-10-11, self-check ladder bounded by the queue limit):**
FR-CB10: the self-check submits all k rows of a width at once, so the
scheduler's waiting-queue limit (`continuous_batch_queue_limit`, default
2 x rows) bounds the widths it probes, alongside the scheduler rows, an owner
pin and a crashed width. A Mac configured with a queue limit below its rows
was refused with backpressure at every wider step, backed off for minutes and
never granted above the limit. The bound a decision was measured under is
stored with it, and a decision whose ladder reached that bound re-runs when
the bound grows (a raised queue limit, more rows or a raised owner pin). Like
the scheduler rows, the bound caps a wider prior grant at the `verified_k` the
completed ladder reached. A
backpressure refusal of the check's own probe, with no buyer request during
the step, is retried once after the poll interval. A second refusal at that
width stops the ladder without a correctness result: a Mac already serving a
wider grant keeps it and resumes the ladder there after 1 h; otherwise the
decision uses the widths verified below it and the full ladder is re-measured
after 1 h. It never lowers a prior grant and does not grow the deferral
backoff. FR-CB11 item 1 now states the owner-pin clamp to `verified_k` that
FR-CB10 item 4 already required.

**Change log v0.3.16 (2026-10-10, hybrid models use the 16-step decode window):**
FR-CB2's lockstep window no longer drops to 1 for hybrid models (gated-delta
recurrent plus attention layers, e.g. Qwen3.5/3.6 A3B); they decode in the
same window as KV-only models. Packed recurrent state advances one token per
window step and is split back to rows at the window end, and the next window
repacks from those rows, so a window is a sequence of one-step decodes. A row
whose stop sequence matches mid-window still runs to the window end, which
carries its recurrent state past the stop; the backend therefore keeps that
row's recurrent state at the stop step and at the step after (the model-stop
and request-stop covered lengths) and fails closed for any other length inside
the window, so FR-CB4 hybrid checkpoints never carry a mislabeled state.
Before a release ships the hybrid window, the FR-CB2 hybrid window proof MUST
pass on the served artifact. The load-time isolation and parity probes decode
hybrid rows in the serve window, and the FR-CB10 self-check (v0.3.15) runs
through the serve-path scheduler, so both gates cover the served window. The
self-check key gains the decode lockstep window, so a result measured at
window 1 (or stored before the window was keyed) never qualifies window 16:
the check re-runs, and an older grant only carries the Mac through the re-run
under the FR-CB10 continuation rule.
Measured on the M3 Ultra (#1906, lab override): 16 rows of the served A3B went
from 196 to 270 tok/s output-heavy.

**Change log v0.3.15 (2026-10-10, default-on CB qualified per Mac):**
Follows SPEC-023 v0.22.24, SPEC-039 v0.1.15 and SPEC-048 v0.1.32. Continuous
batching is on by default for every model the local SPEC-039 engine admits.
Each Mac qualifies itself (FR-CB10): the load-time SPEC-039 parity and
isolation probes stay the quality gate against stock serial decode, and a new
on-device self-check proves that every row of a k-row batch produces the same
greedy tokens as that prompt alone on the same paged engine, at every k it may
grant, and that the batch beats stock serial decode by more than 20% aggregate.
It runs only while the provider is idle, yields to real requests, and stores
its result per (model SHA-256, Metal library SHA-256, kernel identifier,
hardware class, macOS version and build). The served slot count (FR-CB11) is that result, bounded by
the memory-fit recommendation for the Mac; an owner pin keeps its count. The
signed SPEC-023 policy becomes revocation-only: a `rollout: off` entry forces
serial for its model artifact on its Metal library and kernel; positive
entries are a provisional grant until the self-check decides and keep the
AC-26 cached-turn grant; an absent, stale or invalid policy revokes nothing;
`expires_at` stays structural. The FR-CB15 per-tuple Studio campaign is no
longer the activation gate. The emergency `continuous_batching: off` override
is unchanged.
**Change log v0.3.14 (2026-10-10, route-invariant ragged prefill groups):**
FR-CB2: the kernel-route rule (v0.3.12/v0.3.13) applies to ragged groups as
well as equal-offset groups. A grouped row now always prefills its own
balanced chunk: the scheduler no longer shortens a chunk to meet a peer's
length, because a shortened chunk moves the row's later chunks and a short
remainder can take another kernel route than the row's lone partition. In a
ragged forward each row attends separately over exactly its own keys with
the causal mask, the attention call it makes alone: over keys padded to the
longest row, MLX's unfused SDPA (head dims 192 and 256, every Qwen3.5/3.6
attention layer) does not reproduce the lone row's bits.

**Change log v0.3.13 (2026-10-10, dense prefill route bound):**
FR-CB2: the kernel-route rule covers every quantized projection, not only
sorted-gather MoE experts. A shared prefill flattens `rows x chunk` into one
quantized matmul, whose `qmv`/`qmm` switch sits at most at 33 rows, so a chunk
co-batches only at or above 33 tokens on every model (MoE: the larger of 33
and the sorted-gather bound). A model whose configuration declares no
quantization, or excludes a layer from it, prefills every chunk alone.

**Change log v0.3.12 (2026-10-10, kernel-route-invariant prefill groups):**
FR-CB2: rows share a prefill forward only when the shared call takes the
kernel route each row's own chunk takes alone. On sorted-gather MoE models a
chunk co-batches only at or above `ceil(max(16, 64, 4 x experts) / top-k)`
tokens; shorter chunks prefill alone, and an MoE model whose expert count or
top-k cannot be read from its configuration prefills every chunk alone.

**Change log v0.3.11 (2026-10-09, ragged shared prefill):** FR-CB2 now lets
prompt rows at different prompt offsets share one prefill forward when every
row prefills the same chunk length from its own committed KV and the backend
gives each row its own positions and a per-row causal mask. Staggered arrivals
rarely sit at one offset, so before this change most prompt chunks ran alone
while decode waited. Sliding-window layers and native-MTP prompt rows keep the
equal-offset rule. The scheduler may shorten a row's chunk to meet a group
length, never below half of the row's own balanced chunk. The token budget,
per-row chunk limit, FCFS head, recurrent checkpoint boundaries and isolation
rules are unchanged. AC-16 adds a ragged-offset group with per-row parity.
The unset per-iteration prefill token budget rises from 1024 to 2048 so four
balanced chunks of 1.5k-token prompts share one forward; on the Studio M3
Ultra with Qwen3.6-35B-A3B and 1536-token prompts this measured 132 vs 115
tok/s aggregate and 74 vs 301 ms ITL p95 at 8 rows against the pre-change
serve, with TTFT p95 5.5 vs 4.4 s, and 136.5 vs 126.8 tok/s at 16 rows
(`docs/research/issue-1906/prefill-2026-10-09/`). Ragged sharing is on by
default wherever the backend supports it; there is no separate config key.
A peer joins a ragged group only while (max offset + chunk) <= 2 x (min
offset + chunk), so no row attends over more than twice the keys it needs.
That evidence used uniform 1536-token prompts only: mixed-length prompts were
not benchmarked, and the spread cap is what bounds that case. A failed ragged
forward fails every row in its group (no per-row fallback, since each row's
cache already took the chunk). Streaming receipts on continuous-batching rows
report TTFT at the row's first buyer-visible chunk, ignoring replay
deliveries; non-streaming receipts keep full generation latency (SPEC-015).
No wire or acceptance-coverage change.
**Change log v0.3.10 (2026-10-09, policy expiry is structural):**
Follows SPEC-023 v0.22.14. The signed policy's `expires_at` must follow
`generated_at` but no longer gates authorization: a tuple stays authorized
past the date, so a missed renewal cannot turn CB off fleet-wide. Rollback is
the emergency-off override or a newer release that omits the tuple.

**Change log v0.3.9 (2026-10-09, CLI identity is provenance, not a gate):**
Follows SPEC-023 v0.22.13 (#1893). A signed policy entry's provider CLI
version, live executable cdhash, and package digest are recorded provenance of
the build that qualified the tuple; coverage MUST NOT require them to equal the
running CLI. A signed tuple keeps authorizing CB across signed CLI releases
while its decode-path identity (model, tokenizer, chat template, hardware,
cache class, KV dtype, MoE, Metal library, kernel identifier) still matches.
The release canary (CB active on the packaged build) is the regression check.

**Change log v0.3.8 (2026-10-02, per-step emission inside decode windows):**
FR-CB2 emission is per step, not per window. A multi-token hop still runs
inside one backend call, but each step's sampled tokens go through stop,
visibility and token delivery as soon as that step's tokens are on the host,
so buyers on non-hybrid models (lockstep window 16) no longer receive tokens in
window-sized bursts. Release and terminal removal stay at the hop boundary
because the backend still writes every row's blocks until the hop returns. The
hop's returned tokens stay authoritative: streamed tokens MUST be a prefix of
them, or the row fails with `continuous_batching_decode_stream_mismatch`. A
terminal or failure decided while streaming is not overtaken by a later
cancel. A hop MAY end before `W` steps only once every row in it is cancelled
(their state is then not recorded); rows that stopped normally keep the hop
running because their blocks were extended for all `W` steps. A backend
cancellation ends a running hop at the next step boundary. A failure after streamed
tokens is reported as post-inference and not retryable, and a returned row
longer than `W` fails.

**Change log v0.3.7 (2026-10-01, hybrid reply-end recurrent checkpoint handoff):**
Aligns scheduler-owned hybrid conversation-cache handoff with SPEC-024 v0.2.9.
At normal terminal, retained and serial-format hybrid cache publication append
the covered reply-end recurrent checkpoint when it is distinct from prompt
checkpoints. Cached turns can therefore resume through the previous assistant
reply when their LCP reaches that terminal checkpoint. The reply-end boundary is
the canonical covered length after dropping a trailing model-stop token. Hybrid
retained handoff fails closed when the terminal recurrent snapshot cannot be
captured; it MUST NOT publish a shorter serial-format cache as a fallback for
that terminal. The reply-end checkpoint may be the only checkpoint when no
prompt checkpoint was eligible.

**Change log v0.3.6 (2026-09-30, reservation-bound omitted output):** The
SPEC-038 v0.3.5 out-of-band dependency is now implemented by SPEC-001 v1.9.27,
SPEC-002 v1.6.4, and SPEC-006 v0.9.41. Gateway traffic that omits `max_tokens`
still hashes and forwards an unmodified body, while authenticated dispatch
metadata caps serial and batched provider generation at the gateway's reserved
completion budget. Direct coordinator/provider traffic without that metadata
retains the remaining-context default. An explicit body limit and a dispatch
limit compose by taking the smaller value.
**Change log v0.3.5 (2026-09-30, batched row context budget):** A batched row's token cap (prompt + output budget) is the provider's served context (`max_context_tokens`, including `max_context_override`), set by the one serve-path scheduler configuration used at load and every rebuild; a fixed 131,072 cap below a 200k served context made every request that omitted `max_tokens` fail with a retryable relay `error_internal` (buyer 502) on the live Studio. The batched output budget is SPEC-001's `max_tokens` default, the remaining context `max_context_tokens - prompt_tokens`; there is no provider-side output constant. An explicit `max_tokens` is honoured up to that remaining context and clamped above it, because a paged row cannot slide its KV window past the served context the way the serial rotating cache does; request validity is therefore the same on the serial and batched paths (SPEC-001: `max_tokens` > 0, prompt within the context). A batched row that stops on its output budget (explicit or clamped) reports `finish_reason: "length"`, never `stop`. The one batched-only rejection is a prompt that leaves no room for one output token (`prompt_tokens >= max_context_tokens`; serial accepts `prompt_tokens == max_context_tokens` and rotates): it is rejected before admission with the serial HTTP 413 `context_length_exceeded` (relay `error_context_exceeded`; coordinator 413 `context_exceeds_capacity` per SPEC-002 FR-P14.1 on both non-streaming and pre-commit streaming attempts, not retried and not breaker-qualifying), and the provider logs `event=batching_rejected code=context_length_exceeded prompt_tokens=… max_output_tokens=… cap=…`. Settlement is zero credit / zero debit (SPEC-005 X-1); the receipt follows SPEC-015 §7.6: the provider's direct HTTP path signs a zero-token error receipt for a settlement-eligible runtime, serial or batched. The relay `inference_response_end` error frame carries no receipt for any null-usage status (all codes, serial and batched, before this version too); closing that §7.6 gap on the relay is a SPEC-001/015 wire change outside this version. The omitted-`max_tokens` budget is not filled in by the gateway or coordinator: `max_tokens` is a SPEC-015 §4.2 `prompt_hash` field that §4.5 requires to reach the provider unmodified, so a rewrite would invalidate the buyer's receipt. Aligning the gateway's `limits.max_tokens_per_request` reservation (SPEC-006) with the provider's omitted budget needs an out-of-band budget field outside the canonical prompt; that is a SPEC-001/002/006 wire change outside this version.

**Change log v0.3.4 (2026-09-30, signed CB policy authority):**
FR-CB10 may obtain production acceptance coverage from the SPEC-023
`macprovider.continuous-batching-policy.v1` static feed when that feed is
release-bound, same-signer as the candidate catalog, exact-identity matched,
unexpired, present in the current signed policy, and locally re-proven at load. The default committed
policy has no `entries`; packaged Studio acceptance remains required before
any enabling entry may be authored.
**Change log v0.3.3 (2026-09-28, operator-tunable prefill token budget):** The per-iteration prefill token budget of FR-CB2 is now an operator config key, `continuous_batch_prefill_tokens_per_iteration` (env `MACPROVIDER_CONTINUOUS_BATCH_PREFILL_TOKENS_PER_ITERATION`, CLI `--continuous-batch-prefill-tokens-per-iteration`). It caps how many prompt tokens a single scheduler iteration prefills across compatible rows. Unset ⇒ the scheduler default (1024, unchanged). A Studio benchmark (1024 vs 2048 vs 8192 at 1.5k-8k prompts) found this per-iteration total budget NON-BINDING: single-stream large-prompt TTFT is compute-bound (~300 tok/s prefill) and the per-row chunk (`prefill_step_size`) governs per-row prefill, so the total budget does not move TTFT or concurrent-8k admission. The key is therefore exposed for operator tuning/observability, not as a TTFT lever, and the default is left unchanged. Serve startup rejects a value outside `1…65536` whatever the batching mode, mirroring the `continuous_batch_queue_wait_timeout_ms` bound. No wire, receipt, or acceptance-coverage change.
**Change log v0.3.2 (2026-09-28, final-prefill sampling parity):** FR-CB2
requires every prompt token to be committed during prefill. Non-final chunks
remain cache-only; the final chunk evaluates its final-position vocabulary
logits and samples the first generated token, which then enters the normal
per-row stop, emission, usage, and settlement pipeline. Production partitions
fresh prompts into at most 512-token chunks, and hybrid promotion requires
exact 48-token serial parity across the 511/512/513 boundary campaign.
**Change log v0.3.1 (2026-09-27, native-MTP verification windows):**
FR-CB12 is narrowed to SPEC-028 classic external-draft decoding. FR-CB18 adds
the ragged row/position mapping, complete-window capacity reservation, sticky
depth degradation, and shared-forward evidence contract consumed by SPEC-048.
**Change log v0.3 (2026-09-27, batched prefill):** FR-CB2 now admits
separate-phase, decode-first batched prefill for compatible prompt rows. The
scheduler may prefill multiple compatible rows in one backend shared forward
under a bounded per-iteration token budget, while preserving FCFS fairness,
bounded cancellation and receipt boundaries, cross-row isolation, serial
fallback for incompatible or ragged groups, and paged-pool backpressure for
concurrent long prompts. AC-16 expands from chunked single-row prefill to the
multi-row prefill acceptance gate.
**Change log v0.2.15 (2026-09-26):** Gate A5 schema v4 binds a closed
candidate frame and per-stratum order, derives focal row-zero events from raw
source captures, requires an independently signed post-run source review, and
states the manual reviewer-custody/quality/timing assumptions.
**Change log v0.2.14 (2026-09-26):** Gate A5 now uses a schema-v3 signed
canonical plan, independent reviewer commitment receipt, three disjoint strict
single-principal trust roots, and a bounded raw-event bundle. A5 establishes
future package eligibility only; production rollout is a separate review.
**Change log v0.2.13 (2026-09-26, Gate A5 audit hardening):** FR-CB15 now
requires a closed schema, bounded authenticated input, a complete predeclared
sample, unique observation identities, real shared-forward versus explicit
serial provenance, minimum sample sufficiency, an exact one-sided confidence
bound, cryptographic evidence bindings, and atomic durable output. It also
reconciles Gate A5 explicitly with SPEC-032: this is only an offline manual
release-quality decision about the continuous-batching feature, never provider
trust/tier, routing, punitive, money-path, or live-configuration enforcement.

**Change log v0.2.12 (2026-09-26, Gate A5 OPoI measurement):** FR-CB15 now
defines the paired batch/serial numerator, denominator, UTC window, exact tuple
and challenge binding, bounded pair gap, strict `< 5%` comparison, and
fail-closed invalid/inconclusive handling used by the offline campaign counter.
The counter is evidence for manual promotion review only and does not change
SPEC-032's observability-only enforcement boundary.
v0.2.3 lets canary admit conversation-keyed first-turn / cache-miss requests
into the scheduler. Any positive `cached_prompt_tokens` still serial-routes
until AC-26, even when a retained FR-PKV10 paged-KV handoff exists. v0.2.2
clarifies the API-visible admission/replay/terminal contract, records
decode-first scheduling as a conservative v0.2 choice rather than a claim of
vLLM/SGLang-style unified-token scheduling, and tightens the real-serving
evidence gate for retained paged-KV reuse.

**Change log v0.2.11 (2026-09-25, tool-bearing and structured-output rows):**
FR-CB6 and the new AC-6c admit requests with enabled tools or a JSON
`response_format` (json_object / json_schema) into the shared forward. Neither
constrains a logit: the serial path renders them into the prompt and applies
them after generation, and a batched row now reuses exactly that prompt
rendering and post-generation finalize. That covers tool-call parsing, the
SPEC-018 byte caps, structured validation, and the streamed tool-call deltas
and structured accumulator. A serial tool turn (`parallel_tool_calls` omitted
or false) ends where the serial path stops generating. Harmony models with
tools or structured output, logit-bias requests and logprob requests still
serial-route.

**Change log v0.2.10 (2026-09-25, bounded decode windows):** FR-CB2 now
describes the decode hop as the implementation runs it. One hop advances every
active decode row by a bounded window of W tokens, applying sampling, stop and
emission to each token in order. W is at most the lockstep window (16 in
production) and is capped by each row's remaining output budget.

- W is 1 whenever a request waits for a free slot or is being admitted, so it
  joins at the next hop boundary.
- While a prompt is mid-prefill and nothing else waits to join, W is at most
  the prefill decode window (8 in production). The rule was one token per
  prefill chunk, which left active rows at about 0.6 tok/s behind a long
  prompt on the M3 Ultra, because a 512-token chunk costs about as much as
  30–50 decode steps.

Non-final prefill chunks evaluate only cache state. The final prefill chunk
evaluates the vocabulary projection at the prompt's final position and samples
the row's first generated token; that token is outside the timed decode window
but is included in completion usage and passes through the normal stop and
streaming pipeline.

**Change log v0.2.9 (2026-09-24, per-tuple cached-turn acceptance):** AC-26
is satisfied per tuple and per runtime revision. The FR-CB10 accepted-tuple
entry gains an optional boolean `cached_turns_accepted` (default false). A
positive-`cached_prompt_tokens` turn enters the scheduler only when
`continuous_batching_cached_turns` is on, the lease carries a usable retained
handoff, AND the accepted tuple covering the requested runtime tuple records
`cached_turns_accepted: true`. Without that grant the fence holds with reason
`cached_turns_not_accepted`: canary serial-routes and `on` fails closed. The
operator records the grant only after the AC-26 packaged proof on that exact
revision. A hybrid retained install also validates the checkpoint's state
layout (slot count, rank, batch 1, floating-point dtype, identical across
recurrent layers) and fails closed before installing anything.

**Change log v0.2.8 (2026-09-24, opt-in cached-turn batching):** A new
provider config flag `continuous_batching_cached_turns` (default off; env
`MACPROVIDER_CONTINUOUS_BATCHING_CACHED_TURNS`, CLI
`--[no-]continuous-batching-cached-turns`) lets a positive
`cached_prompt_tokens` turn enter the scheduler in `canary`/`on` when its
conversation-cache lease carries a usable retained FR-PKV10 handoff. For a
hybrid model the handoff is usable only with a recurrent checkpoint at exactly
the cached length. With the flag on, a keyed hybrid row retains its paged KV
plus its checkpoints instead of committing the v0.2.7 serial-format entry.
Everything else keeps today's behaviour: the flag off, or a lease without a
usable handoff, still serial-routes in canary and fails closed in `on`. The
AC-26 packaged real-serving proof is still required before the flag is enabled
on a live provider.

**Change log v0.2.7 (2026-09-24, hybrid first-turn conversation cache):**
FR-CB4 now covers hybrid models (attention plus recurrent layers, e.g.
Qwen3.6). A keyed batched first turn snapshots its own recurrent state at the
SPEC-024 FR-CI2 checkpoint positions during prefill. At a normal terminal it
commits a serial-format conversation-cache entry. Keyless, cancelled and
failed rows commit nothing. A positive-`cached_prompt_tokens` follow-up still
serial-routes until AC-26 and reuses that entry on the serial path.

**Change log v0.2.6 (2026-09-24, sampled batched rows):** FR-CB6 and AC-6b
admit sampled (non-greedy) requests into the shared forward. Each row samples
from its own logits with the serial path's sampler for its temperature and
top_p, using row-local randomness seeded from its request identity and step. No
random state is shared across rows or carried between steps. Presence and
frequency penalties are ignored because the serial path ignores them.
Increment 1's greedy-only admission is lifted. Tool-bearing, structured-output,
logit-bias and logprob requests still serial-route.

**Change log v0.2.5 (2026-09-24, runtime-revision-bound acceptance):** FR-CB10
acceptance coverage now binds the runtime revision the evidence was measured
on (Metal library SHA-256 and paged-KV kernel identifier) in addition to model,
cache, KV dtype, MoE and hardware identity. A build with a different metallib
or kernel does not inherit an earlier acceptance entry; it must be re-measured,
including the SPEC-039 FR-PKV13 overhead ceiling, and re-accepted. This is how
the FR-PKV13 ceiling is enforced for real traffic.

**Change log v0.2.4 (2026-09-24, relay backpressure surface):** Names the
existing client-visible surface for the queue-full and queue-wait-timeout rows
on the coordinator-relayed path: SPEC-001 FR-27 `error_queue_full`, which
SPEC-002 FR-P14.1 re-routes to the next candidate and otherwise answers with a
503 carrying the gateway's bounded `Retry-After`. No new wire code or status.

**Change log v0.2.3 (2026-09-21, keyed first-turn canary):**
- A conversation key alone MUST NOT keep a request out of canary/`on`
  scheduler admission. Pearl auto-prefix and buyer conversation keys on a
  cache-miss (`cached_prompt_tokens = 0`) MAY share the decode batch.
- Any positive `cached_prompt_tokens` MUST stay out of the scheduler until
  AC-26 packaged sticky/cross-turn proof, even when retained paged KV exists.
  Canary serial-routes with `sticky_cache_handoff_unavailable`. Strict `.on`
  MUST fail closed with that named reason (FR-CB8), not silently serial-route.
- Keyless loopback 200 is not buyer-enable evidence.

## 1. Purpose and scope

Build the provider's **multi-slot throughput axis** — the ability to serve
several concurrent decode streams from one shared model forward — **ahead of
deliberately-recruited multi-slot (Ultra) demand**, on the SPEC-039 servability
flywheel. This SPEC moves the shared-model decode step from today's **parallel
single-stream decode** (each admitted request runs an independent
`TokenIterator` under an `AsyncSemaphore` permit) to **continuous batching**:
active decode rows share one model forward and join or leave the batch
dynamically between decode steps.

The framing is deliberate and matches the RESEARCH_232 addendum decision:
throughput is the **secondary axis, built ahead of the demand it serves**, the
way datacenter batching was built before 50-stream demand existed — not behind
it. Higher provider aggregate throughput (and therefore provider **earnings**)
is the **downstream payoff once multi-slot demand is manufactured** by the
deliberate Ultra-provider strategy that SPEC-039 memory-servability enables; it
is not the standalone justification, and today's mostly-1-slot fleet is not an
argument against building the capability (gating demand-enabling infrastructure
on current demand is the addendum's rejected melting-ice-cream circularity).

v0.2 replaces v0.1's falsified activation theory. v0.1 depended on a reviewed
upstream `mlx-swift-lm` batch API and a dense contiguous KV layout. The
2026-07-29 re-decision found that upstream path permanently unsatisfiable and
proved the strategic engine should be locally owned and paged. This SPEC now
defines the **scheduler and serving layer**. The companion forward reference
`SPEC-039` owns the paged KV storage and paged-attention engine. This SPEC
consumes that capability; it does not redefine the engine.

This is a **money-path** change. Under one shared forward, per-request token
usage, stop conditions, cancellation, and the receipt each request emits are
no longer isolated by separate iterators. Correctness of that per-request
accounting is the load-bearing invariant of this SPEC (FR-CB6). A single
mis-attributed token is a billing and provider-earnings defect, not merely a
serving glitch.

**(v0.3.15)** The feature is on by default for every model the local engine
admits, gated per Mac by the FR-CB10 on-device self-check; the rest of this
paragraph describes the pre-v0.3.15 posture. The feature was **disabled by
default** and enabled nothing on merge of either this SPEC or its IMPL. When the flag is off, the provider MUST behave
byte-for-byte as it does today (FR-CB9). Turning it on for real traffic is
gated on the acceptance criteria of §7 and, decisively, on the real-hardware
enable gate of FR-CB15. A green CI/audit/unit-test pass is not the enable gate
for this runtime feature.

In scope for v0.3:

- An actor-isolated batch scheduler behind the existing generation path
  (`ModelRuntime`), with FCFS admission, bounded queues, prefill/decode phase
  separation, one shared decode forward, and dynamic per-row insert/remove
  (FR-CB1..FR-CB5).
- Separate-phase batched prefill for compatible prompt rows: multiple admitted
  rows MAY share one prompt-phase backend forward when their model/cache/runtime
  shape is compatible, but prefill and decode remain distinct scheduler phases
  and the per-iteration prefill token budget remains bounded (FR-CB2).
- Scheduler-owned per-request block tables over the `SPEC-039` paged engine.
  `SPEC-039` owns paged KV storage, block allocation internals, and the
  attention kernel; `SPEC-038` owns which request maps to which blocks and
  when those mappings enter or leave a batch (FR-CB4).
- Per-request sampling, stop, cancellation, usage, and receipt state that is
  provably isolated under the shared forward (FR-CB6), owned by a single actor
  (FR-CB7).
- Explicit, observable rejection of unsupported cache classes, paged-engine
  capabilities, and `kv_bits` modes - never a silent downgrade (FR-CB8,
  FR-CB10).
- A serial fallback path identical to today's behavior when the flag is off,
  and as a safe mode after scheduler failure or for unsupported models
  (FR-CB9).
- Exact Entry 110 capacity mapping: the active-row cap equals the persisted
  `max_concurrency_override`; queued work never inflates advertised capacity
  (FR-CB11).
- SPEC-028 classic external-draft decoding remains single-slot and mutually
  exclusive with batching in this release (FR-CB12). SPEC-048 native MTP is a
  separate path admitted only through FR-CB18.
- Warm-swap drain semantics and served-model-snapshot binding for accepted
  and queued work (FR-CB13).
- The MSB-01..05 throughput-replication gate: no throughput number ships
  unless it was measured on real macprovider catalog models (FR-CB14).
- The real-hardware enable gate (FR-CB15) and the scheduler/engine boundary
  with `SPEC-039` (FR-CB16).
- The API-visible lifecycle mapping for queue-full, queue-timeout,
  cancellation, duplicate request IDs, reconnect/replay, stream terminal
  events, post-admission scheduler failure, usage finalization, and
  `Retry-After` / retry guidance. These are scheduler/gateway boundary
  obligations over existing SPEC-001/SPEC-006 error/streaming envelopes, not
  new receipt or billing fields.

Out of scope for v0.3:

- Any change to LOCKED SPEC-015 receipts, or to the SPEC-024
  `cached_prompt_tokens` / prefix-reuse wire semantics, the reuse predicate,
  or SPEC-005 billing arithmetic. The scheduler preserves these; it does not
  re-own them.
- Implementing the `SPEC-039` paged KV / paged-attention engine in this SPEC
  PR. This SPEC states scheduler obligations over that engine.
- Combined SPEC-028 classic external-draft decoding and continuous batching.
  Native MTP is the separately gated FR-CB18 extension.
- Batch-aware quantized KV. `kv_bits` batching is a separate future promotion
  gate; unsupported quantized-KV configurations are rejected at preflight, or
  reason-coded serial-routed only when the operator explicitly selects
  permissive behavior (FR-CB8).
- Mixed-phase (prefill-plus-decode in one heterogeneous model call) batching;
  v0.3 keeps prompt and decode phases separate (FR-CB2). Compatible prompt
  rows may share a prompt-phase forward, but a prompt-phase forward and a
  decode-phase forward are never merged into one heterogeneous call. This is a
  deliberate conservative first-serving contract, not a claim that v0.3 matches
  unified-token or mixed-phase schedulers in vLLM/SGLang/TensorRT-LLM under
  highly mixed prompt lengths.
- Priority, deadline, or buyer-class scheduling economics; v0.3 is FCFS
  (FR-CB1).
- Disaggregated prefill/decode, preemptive KV eviction/recompute,
  cross-request prefix-aware scheduling, and scheduler-owned prefix sharing.
  These are future optimization surfaces that require their own SPEC updates
  before serving real traffic.
- Advertising capacity above the persisted Entry 110 recommendation
  (FR-CB11).

## 2. Dependencies and authority

- **SPEC-023 installer autotune / Entry 110** - the persisted
  `max_concurrency_override` recommendation pipeline. This SPEC's scheduler
  consumes that capacity policy; it MUST NOT synthesize new hardware tiers or
  advertise capacity above it. Authority domain `installer-autotune-policy` is
  preserved, not re-owned.
- **SPEC-028** - classic external-draft speculative decoding. Preserved single-slot; the
  `effective_max_batch = 1` and `draft_model_capacity_shortfall` preflight are
  unchanged (FR-CB12). Authority domain `speculative-decoding` untouched.
- **SPEC-015** - LOCKED receipts. Untouched; the scheduler preserves the
  locked per-request receipt tuple and adds no batch identifier to receipt
  identity (FR-CB6, FR-CB13).
- **SPEC-024** - provider prefix-cache billing isolation. The
  `cached_prompt_tokens` wire/mirror semantics, the reuse predicate, the
  `conv:` key-validation rules, and the TTL eligibility bound are unchanged;
  the scheduler converts per-conversation cache state into and out of batched
  rows without changing eligibility (FR-CB6, FR-CB4).
- **SPEC-005** - billing arithmetic/eligibility. Untouched.
- **SPEC-010** - model catalog identity; the served `model_sha256` / model
  hash the scheduler must bind to each accepted request's snapshot (FR-CB13).
- **SPEC-037** - KV survival across restarts. This SPEC registers as a
  consumer of that domain: batched state must either preserve SPEC-037's v1
  opaque-record round-trip at scheduler boundaries or remain flag-isolated
  from persistence so SPEC-037's serial path is unaffected (FR-CB16). Any
  persisted batched or paged layout that breaks the SPEC-037 v1 round-trip
  MUST require an explicit **payload codec-ID plus ABI-epoch bump and MUST NOT
  be a silent format change** (SPEC-037 §8), cross-referencing SPEC-039
  FR-PKV9's exposed layout metadata.
- **SPEC-039** - locally owned paged KV / paged-attention engine, the
  companion spec landing alongside this v0.2. It owns the paged engine
  authority domain (`paged-kv-attention`) and `SPEC-038` is its
  scheduler/serving consumer. The scheduler consumes SPEC-039 through two
  named surfaces: the **capability descriptor** (SPEC-039 FR-PKV11) that this
  spec's activation predicate matches against (FR-CB8, FR-CB10), and the
  **cache-extraction / same-conversation retention primitive** (SPEC-039
  FR-PKV10) that this spec's per-request block-table lifecycle uses to keep
  SPEC-024 cross-turn reuse eligible (FR-CB4). The engine owns physical-block
  allocation; the scheduler holds an engine-issued block-table handle and
  drives request allocation/bind/extend/release through it (SPEC-039 FR-PKV2).

SPEC-038 owns the authority domain `continuous-batching-serving`: the batch
admission/scheduling contract, shared-forward per-request isolation
invariants, scheduler-owned request-to-block-table lifecycle, support-matrix
and rejection rules, Entry 110 capacity mapping for batched serving, MoE
batching scheduler obligations, and the batching throughput-replication and
enable gates. It also owns the provider-side batching contribution to
API-visible lifecycle semantics: admission backpressure, queue timeout,
duplicate request handling, reconnect/replay, cancellation, stream terminal
events, scheduler-failure boundaries, and usage/receipt finalization for
batched requests. SPEC-006 remains the buyer API error-envelope authority and
SPEC-001 remains the provider wire/streaming envelope authority.

## 3. Terms

| Term | Meaning |
|---|---|
| Serial path | Today's shipped behavior: one `AsyncSemaphore` permit per request, each running an independent `TokenIterator`. The flag-off fallback. |
| Batch scheduler | The single-owner actor that owns admission, the prompt-processing set, the active decode batch, per-row lifecycle, and request-to-block-table mappings. |
| Shared forward | One model call whose input carries one current token for every active decode row (conceptually `[B, 1]`), producing per-row logits in one pass. |
| Shared prefill forward | One prompt-phase backend call that advances multiple compatible prompt rows together, without producing sampled output tokens. |
| Decode row | An admitted request that has completed prefill and is participating in the shared decode forward. |
| Prompt-processing batch | The bounded set of newly admitted requests undergoing prefill before they become decode rows. |
| Compatible prefill group | A subset of the prompt-processing batch whose rows can share one prompt-phase backend forward without changing model semantics, cache representation, runtime revision, prompt-offset shape required by the backend, or per-row accounting. |
| Active rows | Requests currently consuming inference capacity (prefill or decode). Capped by Entry 110 (FR-CB11). |
| Waiting queue | Received work not yet admitted to an active phase; entries are either pre-admission queued or accepted queued per FR-CB13. Only accepted queued work is snapshot-bound and drain-obligated. Bounded (FR-CB1); never counted as capacity. |
| Queue-full rejection | A pre-admission outcome where no queue slot is available; it is client-visible backpressure, carries no settlement/receipt side effect, and MAY include `Retry-After` / retry guidance through the existing API error surface. |
| Queue-timeout rejection | A pre-admission timeout while waiting for capacity. It is non-settling, emits no receipt, and MUST be distinguishable from a post-admission model/runtime failure in request logs and telemetry. |
| Terminal stream event | The single terminal SSE/error/HTTP outcome for a request. Batching MUST NOT create duplicate terminal events, duplicate usage finalization, or a terminal success after a non-settling cancellation/failure. |
| Paged engine | The locally owned `SPEC-039` capability that stores KV in blocks and provides the paged-attention execution surface consumed by this scheduler. |
| Per-request block table | The scheduler-owned mapping from one request's logical token positions to `SPEC-039` KV blocks. It is request-private and leaves the batch only through explicit scheduler lifecycle transitions. |
| Served snapshot | The `(model artifact, model hash, weights generation)` bound to a request when it is accepted, immutable across a later warm swap (FR-CB13). |
| Entry 110 capacity | The persisted `max_concurrency_override` from the SPEC-023 autotune pipeline; the exact active-row cap (FR-CB11). |
| Local batching capability | The runtime-proved in-repo capability composed of the scheduler plus the `SPEC-039` paged engine, where support for a requested model/cache/KV tuple is determined by membership in the SPEC-039 capability descriptor plus acceptance coverage. It replaces v0.1's upstream revision gate. |
| Capability descriptor | The machine-readable advertisement the `SPEC-039` engine exposes (block size, model families, allowed cache classes, KV dtype, MoE-dispatch support); the scheduler's activation predicate is `requested tuple ∈ descriptor` (SPEC-039 FR-PKV11, FR-CB8/FR-CB10). |
| Cache-extraction / retention primitive | The `SPEC-039` operation (FR-PKV10) that materializes one sequence's block table into a standalone contiguous `KVCache`, or retains-and-reattaches its own blocks across turns of the same conversation, preserving SPEC-024 token-granular LCP/trim; the scheduler uses it for cross-turn cache continuity (FR-CB4). |
| Block-table handle | The engine-issued reference the scheduler holds for one request's block table; the engine allocates the physical blocks, the scheduler requests allocation/binds/extends/releases through the handle (SPEC-039 FR-PKV2, FR-CB4). |
| Enable gate | The FR-CB15 real-hardware exercise required before the flag may serve real traffic; distinct from a green CI/audit pass. |
| MSB-01..05 | The five throughput-replication scenarios of RESEARCH_232 Part 3, measured on real catalog models (FR-CB14). |

## 4. Normative requirements

Requirement IDs `SPEC-038-R001`..`R018` are the conformance units; the
`FR-CB*` labels below are the human-readable anchors. MUST / MUST NOT / SHOULD
are RFC-2119 normative.

### FR-CB1 - FCFS admission with bounded queues (SPEC-038-R001)

The scheduler MUST admit requests in first-come-first-served order. It MUST
NOT implement paid priority, deadline, or buyer-class ordering in v0.2. It
MUST maintain a bounded waiting queue; when the queue is full, further work
MUST be rejected with an explicit, client-visible backpressure signal before
unbounded prompt payloads or relay state accumulate. The queue limit MUST be a
bounded configured value (benchmark default `2 x slots_total`, not a permanent
policy). Relay and local HTTP admission MUST share one admission policy and
one capacity accounting; they MUST NOT maintain independent unbounded queues.

Production relay and direct HTTP requests MUST acquire the same bounded
runtime admission guard before CB prompt preparation, keeping active
preparation and inference within the served row count. Waiting production
requests use caller-bounded admission: they wait for capacity until admitted
or cancelled by the caller/outer request lifecycle, subject to the queue's
count and retained-payload bounds. They MUST NOT fail merely because the
scheduler's diagnostic queue deadline elapsed, and MUST NOT retry rejected
CB work through serial inference. The configured scheduler queue-wait timeout
(default 30 seconds) remains available to diagnostics and explicitly timed
scheduler callers; caller-bounded admission changes no wire field or receipt
semantics. (v0.3.48) That timed deadline bounds a wait behind a saturated
batch, not behind progress: while a queued request has a free slot of its
own (within the served limit, no self-check rows resident) and waits only
because an earlier row is still admitting or prefilling, its deadline
restarts instead of expiring, so a long prompt ahead of it never turns the
wait into `continuous_batching_queue_wait_timeout`. The same holds when the
expiry is evaluated after that prefill, while the row ahead decodes: a long
prefill keeps the scheduler busy, so the request often reaches the admission
pass already past its deadline. A request re-queued on pool capacity or the
FR-CB2 memory limit keeps its absolute deadline, and so does one queued
while the scheduler has no admitting, prefilling or decoding row.

Admission MUST be gated by **paged-block-pool availability, not slot count
alone.** A request MUST NOT be admitted to prefill/decode unless the SPEC-039
engine can reserve the blocks the row's **initial footprint — prompt plus a
configured decode headroom, not the full generation ceiling** — requires within
the shared pool; when the pool cannot fund that initial footprint, admission
applies back-pressure (holds the request in the bounded queue or rejects at the
bound). A multi-row batch MUST NOT reserve each row's full worst-case generation
ceiling — that would collapse effective concurrency toward depth 1 (especially
when `max_tokens` is omitted and defaults to `context - prompt`) — so an
admitted or reattached cached-turn row MAY still encounter pool pressure when
extending its blocks. **(v0.3.68)** On `capacityExceeded`, the scheduler first
evicts idle non-leased retained paged-KV entries from `ConversationCache` in
LRU order and retries. If pressure persists in a multi-row batch, the row
suspends until blocks free; if every active row is suspended, the scheduler
preempts a victim with no buyer-visible output (`outputTokens.isEmpty`, newest
prefill first, bounded by `maxPreemptionsPerRow`), parks it (resuming at
`minCapacity` whenever blocks fit without blocking waiting requests that fit),
and recomputes its KV prefix via prefill on resume. If every active row already
has buyer-visible output (or every no-output candidate hit
`maxPreemptionsPerRow`), the newest row fails at once with
`continuous_batching_pool_capacity_preempted` rather than parking past the
gateway idle timeout; an unresolvable lone row falls back to the deterministic
request-local failure path (FR-CB5). This
reconciles the Entry-110 active-row cap (FR-CB11) with real pool state: the cap
is an upper bound on rows, and pool availability is the admission-time gate
underneath it (FR-CB17).

### FR-CB2 - decode-first separate phases with bounded batched prefill (SPEC-038-R002)

Native runtime startup on Macs with at most 8 GiB physical RAM MUST default
MLX's freed-buffer allocator cache to physical RAM divided by 32 (256 MiB on
an 8 GiB Mac), before loading the model. Explicit `mlx_cache_limit_mb` values,
including zero, override this default and MUST pass the existing range check.
**(v0.3.36)** Every other Mac, and a Mac whose RAM cannot be read, MUST
default it to 2048 MiB, so serve never runs with MLX's cache unbounded. MLX's
own default reclaims freed buffers only near its memory limit. On a 256 GB M3
Ultra, a 56 GB model at a 32K prompt then peaked at 212 GiB physical
footprint, while a 4 GB bound held the same cell to 67.5 GB at the same
decode speed. This is a buffer-reuse
budget, not an active weights/KV limit, a row-cap grant or permission to bypass
the memory floor. It MUST NOT turn continuous batching off or raise signed
admission ceilings. Native serve, self-test and benchmark loading MUST use
the same selection; preloaded/test runtimes MUST NOT reset process allocator
state. **(v0.3.36)** "Benchmark loading" covers every command that loads a
model outside `serve` and serve's shard-stage path. Each MUST derive its cache
bound for a given `mlx_cache_limit_mb` setting (unset included) from the same
selection serve uses, including model-scoped caps, and MUST apply the memory
limit below.

**(v0.3.36) MLX memory limit.** Native serve, self-test and benchmark loading
MUST set MLX's process memory limit before loading the model and again once it
is resident (initial load and every warm swap). The limit is
`min(W - W/10, P - P/10)`, raised to `min(W, R + 512 MiB)` when that is larger.
`W` is Metal's `recommendedMaxWorkingSetSize`, `P` is physical RAM and `R` is
MLX's active memory after the load. `W/10` is set by observed faults: on a
256 GB M3 Ultra (`W` 239.14 GB, MLX's unset default 261.1 GB) the kernel
logged IOGPU `prepare` faults (`preparedBytes != requiredBytes`) from the
provider at 198-215 GB prepared, at most 214.67 GB, while GLM-5.3-Flash
served (#2249). `W - W/10` is 215.2 GB there, at that largest fault size,
and GLM-5.3-Flash's measured serving peaks (182-198 GB) still fit. A 5%
headroom (227.2 GB) would leave every observed fault size allowed.
`P/10` is the SPEC-048-R012 10% free-memory
floor. The `R` floor keeps a model that fits the working set loadable on small
Macs. The limit MUST NOT exceed `W`. When Metal reports no working set,
MLX's default stays. The runtime MUST log the effective limit, `W`, `P`, `R`
and the model's KV bytes per token at each application
(`event=mlx_memory_limit`). This is a ceiling on MLX's allocations, not a
row-cap grant. It MUST NOT turn continuous batching off, lower signed
admission ceilings or change any row's tokens.

The scheduler MUST keep prompt processing (prefill) and decode as separate
phases; it MUST NOT combine arbitrary prefill and one-token decode work into
one heterogeneous model call in v0.3. A request joins the shared decode batch
only after its prompt prefill completes and its request-private block table is
initialized over `SPEC-039` blocks. Scheduling MUST be decode-first: each
iteration advances the current decode batch by a bounded window of `W >= 1`
tokens. Per-row sampling, stop conditions and emission are applied to every
token in order. The iteration then removes terminal rows, processes
cancellation at a safe boundary, and only then admits and prefills new prompt
work into free capacity.

`W` is capped by each row's remaining output budget and by the configured
lockstep window. It MUST be 1 while a request is waiting for a free slot or
being admitted, so that request joins at the next hop boundary (FR-CB5). While
a prompt is mid-prefill and nothing else is waiting to join, `W` MUST NOT
exceed the prefill decode window. The prefill decode window gives active rows
several tokens per prefill turn rather than one, so long prompts slow them by
a bounded factor instead of stalling them.

When `W > 1`, each step's sampled tokens MUST be handed to stop handling,
visibility and token delivery as soon as they exist, without waiting for the
hop to return, so buyer-visible cadence follows decode steps rather than
`W`-token bursts. (Delivery latency after hand-off is subject to scheduler
actor scheduling; the backend does not wait for it.) A row
that reaches a terminal token or fails delivery mid-hop stops streaming at that
token; its release and terminal result wait for the hop boundary. A cancelled
row stops streaming at once. The hop's returned tokens are authoritative:
tokens already streamed MUST be a prefix of them, otherwise the row MUST fail
with `continuous_batching_decode_stream_mismatch`. Validation of returned
windows (stream mismatch, more than `W` tokens, out-of-vocabulary tokens) MUST
precede cancellation processing so a late cancel cannot mask it. A terminal or failure is decided when the scheduler
applies the token that causes it, as at a one-token hop boundary; once
decided while streaming it MUST NOT be overtaken by a later cancel of the same
row (a cancel that lands before the token is applied wins, as it always did).
A returned row with more tokens than `W` MUST fail. A failure after a stream
already delivered tokens MUST be reported as post-inference and not
retryable. Streamed steps MUST be
validated against the hop's row order and step sequence before any of their
tokens are delivered; a malformed step halts streaming for the hop and the
returned window decides the remaining tokens. A hop MAY end before `W` steps
only when every row in it is cancelled, and the backend MUST then not record
those rows' cache state. A backend cancellation MUST end a running hop at the
next step boundary.

**Hybrid models (v0.3.16).** The configured lockstep window is the same for
hybrid models (recurrent plus attention layers) as for KV-only models. Inside
a hop, each step MUST advance every row's recurrent state by exactly that
step's token, and the hop MUST hand each row its own recurrent state at the
hop end; the next hop MUST rebuild any packed recurrent state from those row
states, never reuse a packed state across hops. A hybrid row whose stop
sequence matches at step `k < W - 1` MUST keep its recurrent state after step
`k` and, when the hop runs it, after step `k + 1`; a recurrent snapshot that
names any other length below the hop end MUST fail closed (FR-CB4). A release
that serves a hybrid tuple at `W > 1` MUST first pass the hybrid window proof
on the served artifact and hardware class: a fixed greedy batch of at least
16 rows, every prompt longer than the 512-token prefill chunk the proof runs
(the hybrid Qwen MoE family serves chunks of up to 2048 tokens, FR-CB2),
decoded at the production window and at `W = 1` through the production
backend path, with
the `W = 1` run repeating itself exactly and every row's tokens identical
across the two windows (`msb-throughput --scenario hybrid-window`,
`scripts/lab/cb-studio/hybrid-window-proof.sh`). Unit coverage with a tiny
real hybrid model covers the fixed batch, a stop inside a window and its
checkpoints, and rows joining and leaving between hops. The load-time batched
isolation self-test and the shared-forward parity probe MUST decode hybrid
rows in the serve path's lockstep window (the isolation self-test runs its
first shared decode as one such window before the peer leave/join), so the
gate that turns batching on covers the served window; a probe failure keeps
batching off. The FR-CB10 on-device self-check submits its alone and batched
runs through the serve-path scheduler, so for a hybrid model it also checks
the 16-step window. The isolation challenge MUST distinguish the rows at the
window's first step and at the rejoin step, and every window step MUST be
conformant with the row's own serial reference.

Prefill MUST be bounded by a configured per-iteration prefill token budget. A
single row MUST NOT consume more than its configured per-row chunk limit in one
forward; each compatible group MUST NOT consume more than the configured token
budget in one forward. (v0.3.46) The turn's budget goes to the head's prompt
first: after a forward, the head MAY lead a new group with its next
original-shaped chunk in that same turn while the cumulative prefill work
stays within the per-iteration budget, never the idle cohort allowance, and
MUST NOT when a request waits for admission with a free slot; a peer that cannot finish with the head MUST join the
head's forward only within the budget left after `min(head tokens left,
budget)`; (v0.3.66) on a backend without a flattened-token cap, while no row
decodes, such a peer at another offset than the head MUST NOT join it.
(v0.3.49) On a backend that runs a group past its flattened-token cap
as one forward per row, such a peer MUST prefill after the forwards of the
head and the rows finishing with it, in the same turn, with its chunk
unchanged. A row ending on a SPEC-024-R005 resume or snapshot
boundary MAY run its next original-shaped chunk in that same turn; forwards
stay separate and there is no intervening decode window or peer prefill. The
next chunk MUST NOT be shrunk, merged or repartitioned to fit a remaining turn
budget. Boundary continuations MAY continue while cumulative prefill work is
within the configured turn token budget. At most one original-shaped group MAY
cross that budget, after which the turn MUST yield immediately. Consequently,
total work in a turn MUST NOT exceed twice the configured token budget. Rotate
each selected row once at turn end, preserving FCFS order. A fixed
reference-plan backend is unchanged. The scheduler MUST preserve
FCFS fairness across admitted prompt work: older rows are not bypassed by newer
compatible rows except when the older row is incompatible with the current
backend prefill group, cannot be funded by the paged pool, is cancelled, is
passed over by the prefill order below, or is
otherwise in a reason-coded fallback/rejection state. A row that cannot join
one compatible prefill group MUST continue to make progress through a later
compatible group, a safe serial prefill path, or a client-visible
backpressure/rejection outcome; starvation is non-conformant.

**(v0.3.36) Prefill order.** Each prefill turn MUST offer the admitted prompt
rows to group selection in this order: first every aged row, in round-robin
turn order; then the other rows by fewest prompt tokens left (prompt length
minus committed prefill cursor), ties in round-robin turn order. The first row
offered is the group head. A row that stands ahead of the head in round-robin
turn order, is not selected for the turn and was admitted before the head
(v0.3.45) MUST be charged one bypass turn; a row passed by a head admitted
before it is not charged; a row with 8 bypass turns (`ContinuousBatchPrefillOrder.maxBypassTurns`) is
aged. (v0.3.55) The head of a turn MUST reset its bypass count to zero, so an
aged row leads one turn and then is ordered by prompt tokens left again. No
row is passed over more than 8 times between two of its turns, so under any
stream of shorter prompts a row keeps leading a turn after at most 8 bypass
turns and finishes. When no row decodes, a
turn MAY take more prompt tokens than the configured per-iteration budget (up
to `maxPrefillRowsPerIteration` chunks), but a peer whose chunk takes the
group past the configured budget MUST join only when it has exactly as many
prompt tokens left as the head: rows that finish together share the turn, and
no head's first token waits for a peer that cannot finish with it. Chunk
lengths, partitions, the kernel-route rule, the key-spread cap and the
native-MTP grouping rules are unchanged; the order decides only which row
leads and which compatible peers are considered first.

**Per-row chunk limit (v0.3.28, v0.3.59).** On the serve path the per-row
chunk limit is the backend family's prompt chunk ceiling: 2048 tokens for a
`glm5_next` (pagedMLA) backend, whose rows prefill alone, and for the hybrid
Qwen MoE family (paged-KV family `qwen`, MoE dispatch and recurrent
gated-delta layers: Qwen3.6-35B-A3B, Qwen3.5-35B-A3B), and 512 for every
other family, non-hybrid Qwen MoE and dense Qwen included. With no row
decoding, the hybrid Qwen MoE idle cohort MUST be sized by the 512-token
chunk (`maxPrefillRowsPerIteration` x 512), so one shared prefill forward
carries at most the larger of that and the per-iteration budget; a row's
chunk partition is unchanged.
An operator-set `prefill_step_size` MAY lower the limit and MUST NOT raise it
above the ceiling; when it is unset the limit is the ceiling. The one
exception (v0.3.67) is a family whose rows reserve their last prompt token
(`inkling2`): its rows prefill on the serial route's partition, so an
operator step is the chunk at any size, bounded by the same peak the serial
route reaches at that setting, and the serial stride is not split by the
per-iteration budget. The
per-iteration budget still bounds every chunk. The prefill decode window MUST
scale with the limit, keeping active rows' decode steps per prefilled token:
the default (8) at a 512-token chunk, proportionally more at a larger chunk,
never below the default, and never above the lockstep window. A family's
ceiling rises only with a same-build measurement of its prefill throughput and
greedy parity at the new chunk.

**MiniMax M3 serial prefill stride (v0.3.35).** A `minimax_m3` row MUST
prefill in chunks of exactly the prompt chunk limit from its cursor, the
serial path's legacy-remainder partition, with only its last chunk shorter;
a span boundary (FR-CB2 checkpoint, snapshot or resume boundary) still ends
a chunk. This is the row's own chunk for grouping: peers join only at that
length, as for every family. The scheduler MUST NOT balance this row's
chunks, because a chunk that crosses the block-selection threshold attends
through block selection from its first query and its numerics depend on
where it starts. The FR-CB6 batched-isolation probe MUST compare this row
token for token against the production serial iterator, not a full-prompt
recompute, because block selection makes incremental decode and recompute
numerically different paths.

**DeepSeek V4 reference prefill (v0.3.29).** A `deepseek_v4` row MUST
prefill alone with the same reference partition as serial: consume up to 2048
tokens per forward while leaving the last prompt token for its own singleton
forward. The scheduler MUST NOT balance chunks against another row, combine
prompt rows in a shared forward, or repartition this row using the generic
512-token limit. Its admission and iteration budgeting MUST accommodate the
next reference chunk without shortening it; incompatible configured limits
MUST use serial fallback or a reason-coded refusal. Pooling boundaries are
part of correctness, so changing this partition requires new exactness proof.
While that chunk is one forward, ordinary rows already decoding may take one
decode step between evaluated prefill tiles. Each such step is its own decode
forward: its tokens are not mixed into the prefill, and the prefill token
span is unchanged. Grammar rows, native-MTP rows, and rows with a non-zero
presence or frequency penalty do not take these steps. In a FR-CB9 `mixed`
process (v0.3.62) only rows on the prefill's small-row route take them, so
the step forward holds one route; a row on the other route decodes after
the prefill forward.

DeepSeek decode MUST share model projections across compatible rows while
each row retains its own absolute token offset, compression-ratio-4 and
compression-ratio-128 pending windows and completed pools, 128-token sliding
attention window, and indexer state. Ragged offsets MUST drive row-local RoPE,
pool completion, selection and masking. Padding or a peer's offset MUST NOT
advance a row's state or enter its attention history. Joining and leaving
rows MUST preserve every surviving row's state and token stream. State is
packed only for the current forward and committed back to its owning row;
reusing a packed cache across membership changes is non-conformant. A
multi-token continuation that does not complete a pooling window MUST retain
the incomplete window without constructing a negative slice. These caches
use the SPEC-039 FR-PKV12 row-owned pooled-family adapter; they MUST NOT be
advertised as ordinary paged K/V or as paged-gather proof.
Every DeepSeek shared decode forward MUST carry at most 8 rows. A bounded
lockstep decode window MAY queue one lookahead forward before reading the
preceding sampled tokens. It MUST recognize stops in generation order,
return only the accepted prefix, and discard a stopped row's complete cache
if lookahead advanced it past that prefix. Such state MUST NOT be published,
retained, or reused. Continuing rows commit only their accepted endpoint;
joining or reordering rows MUST rebuild the next batch from those owners.
Failed forwards MUST invalidate affected rows rather than reuse partially
advanced caches. All cache writes and sampled tokens of a step MUST be
scheduled together. This rule grants no retained-cache handoff.

Rows in one compatible prefill group MUST be processed by one backend shared
prefill forward. An implementation MUST NOT claim batched prefill when it
serially prefills compatible rows one at a time. When the backend cannot prove
that a set of rows is compatible - including unequal chunk lengths, ragged
prompt offsets outside the conditions below, cache classes, runtime revisions,
model shapes, recurrent-state boundaries, or adapter/tooling constraints that
the backend cannot represent safely - the scheduler MUST split the group or use
the serial fallback path.

**(v0.3.11) Ragged prompt offsets.** Rows at different prompt offsets MAY form
one compatible prefill group when all of these hold:
- every row prefills the same chunk length `L`, starting exactly at its own
  committed KV length;
- the backend applies each row's own absolute positions (a per-row RoPE
  offset) and a per-row causal mask, so query `q` of row `b` attends only key
  positions `<= offset_b + q` and never another row's tokens or the padding
  of a shorter row;
- no layer presents a per-row trimmed K/V window (sliding-window layers keep
  the equal-offset rule);
- no row is a native-MTP prompt row, except for the validated Qwen
  capability below; serial prefill cohorts remain a separate path.

**(v0.3.24) Serial prefill cohorts.** On a backend on which no shared
forward of two rows fits at the smallest chunk length that may group (its
flattened-token cap is below twice `minimumGroupedChunkTokens`), the rows the
scheduler selects for one prefill step are a *serial prefill cohort*, not a
compatible prefill group: the backend prefills each of them in its own
forward, in selection order, and the cohort claims no batched prefill. The
one-shared-forward requirements above, and the requirement that the backend
declare the ragged shape as one forward, apply to compatible prefill groups
only. A cohort is selected under the same rules as a ragged group (FCFS head
leads, its own balanced chunk sets the length, key-spread, row and token
bounds, no chunk crosses a recurrent checkpoint), and a native-MTP prompt row
MUST be selected for it exactly like an ordinary row, so its prompt
progresses as it would on the ordinary path. It still prefills alone, with
its own drafter seeding, and never shares a forward. Native rows on other
backends keep the equal-offset rule unless they satisfy the Qwen capability
below.

**(v0.3.26) Qwen native ragged prefill.** A backend bound to a validated
native-MTP admission capability whose family adapter is exactly
`qwen3_5_mtp_v1` MAY declare that native prompt rows join shared ragged
prefill. The capability MUST be absent by default and MUST NOT be inferred
from a model name or an unvalidated adapter string on the production path.
All ordinary ragged-group constraints above and below still apply. The
shared forward MUST preserve each row's target cache and select only that
row's target hidden-state slice when seeding its native drafter; ordinary
rows MUST NOT acquire drafter state. Target-cache and output parity against
the same row's ordinary target path, and native drafter-seed parity against
the row's standalone definition, MUST hold over the same chunk partition.
Admission bounds and depth-zero capacity downgrades are unchanged: sharing
prompt work MUST NOT authorize a speculative decode or a verification
forward that the runtime gate would otherwise forbid. GLM serial cohorts
retain their existing behavior.

For this validated Qwen capability, attached continuous-batch text request
preparation MUST NOT wait for an active target forward before it can reach
scheduler admission. Both streaming and non-streaming requests, including
ordinary capacity-fallback rows on that loaded target, MUST use preparation
state bound to the same loaded generation as their request handle. Reloading
or swapping the model MUST NOT substitute a new tokenizer, template or model
metadata into an in-flight request. Preparation MUST preserve prompt tokens,
tool-call prefill, buyer and model stops, recurrent checkpoint positions and
cancellation behavior. Only CPU-owned token and metadata values may cross the
preparation boundary; model caches and mutable tensor state remain under the
target's existing ownership. Multimodal requests and other adapters retain
their existing preparation paths. This separation MUST NOT change arrival
timing, grouping bounds, chunk partitions or performance acceptance limits.

The scheduler MUST form a ragged group only when the backend declares that it
runs this shape in one forward. A backend whose ragged shared forward cannot
complete MUST fail that group's rows rather than retry them serially, because
the forward has already appended each row's chunk to its own cache. A chunk
MUST NOT cross the row's prompt end or a recurrent checkpoint boundary.
**(v0.3.14)** The scheduler MUST NOT shorten a row's chunk to make chunk
lengths meet: every grouped row, at any offset, prefills exactly its own
balanced chunk (the chunk it prefills when it runs alone), so grouping never
changes a row's chunk partition. Keys of a
ragged group are padded to its longest row, so the scheduler MUST admit a row
at another offset only while `(max offset + L) <= 2 x (min offset + L)` over
the group including that row (`maxRaggedKeySpreadFactor`); equal-offset groups
are unaffected. The FCFS head always leads the group, and its own balanced
chunk is the group length. Fallback MUST
preserve FCFS accounting, cancellation boundaries, receipt boundaries,
request-local block-table isolation, and every FR-CB6 per-request isolation
rule.

**(v0.3.12)** A compatible prefill group MUST NOT change any row's kernel
route: the shared call MUST take, for each row, the kernels that row's own
chunk takes alone, so a row's prefill numerics never depend on its batch
neighbours. MLX's sorted-gather quantized MoE projections switch from
`gather_qmv` to `gather_qmm_rhs` once a call carries at least 16 expert
selections and at least 4 per expert, and mlx-swift-lm sorts the gather at 64
selections; a group carries every row's selections. On such a model a chunk
MAY share a prefill forward only when `chunk x top-k >= max(16, 64,
4 x experts)`, read from the loaded model's configuration (Qwen3.6-35B-A3B,
256 experts, top-8: 128 tokens). A shorter chunk prefills alone. A model that
reads as MoE without both an expert count and a top-k, or whose configuration
cannot be read, prefills every chunk alone.

**(v0.3.13)** The rule also covers every dense quantized projection
(attention, MLP, shared expert, router, linear-attention projections and the
output head). A shared prefill feeds `[rows, chunk]` tokens, which MLX flattens
into one quantized matmul of `rows x chunk` rows; the call takes `qmv` below
the projection's vector limit and `qmm` at or above it, and that limit is at
most 33 for every shape and device in the pinned MLX core. A chunk MAY
therefore share a prefill forward only when it is at least 33 tokens on a
dense model, and at least the larger of 33 and the sorted-gather bound on an
MoE model (Qwen3.6-27B: 33 tokens; Qwen3.6-35B-A3B: 128). Unquantized matmuls
choose split-K partitions from the row count, so a model whose configuration
declares no `quantization` (or `quantization_config`) object, or excludes a
layer from quantization, MUST prefill every chunk alone.

**(v0.3.14)** The kernel-route rule applies to ragged groups as it applies to
equal-offset groups: a chunk shorter than the bound MUST NOT share a ragged
forward either. A ragged group adds one route input of its own, the key
length: through a single batched attention call every row would attend over
keys zero-padded to `max offset + L` under a per-row boolean mask, while the
same row alone attends over its own `offset_b + L` keys under the causal
mask. For prompt chunks of head dim 192 or 256 (every Qwen3.5/3.6 attention
layer) the pinned MLX core runs the unfused SDPA, whose result depends on the
padded key length (Studio, bfloat16: up to 2.4e-4 apart). A ragged shared
forward MUST therefore compute each row's attention over exactly that row's
own keys with the causal mask, the call the row makes alone; every other
operator stays batched. A backend that cannot route a model's attention that
way MUST stop forming ragged groups for that model once it observes it.

**(v0.3.18)** Shared decode and packed native-MTP verification MUST NOT
change any row's attention route. Rows of different lengths are stored
left-aligned in one buffer padded to the longest row. In the pinned MLX core,
a call with at most 8 query tokens takes the vector attention kernels. They
choose one or two passes, the two-pass partition count and, without an
array mask, a GQA first-pass variant from the call's key length. Both
kernels deal key `i` to partition `i mod P` and skip masked keys, so a
padded row gets its lone bits exactly when its own key length selects the
same route as the padded call. When rows differ in key length, or a
verification row has fewer real columns than the call:
- one padded call MAY serve every row whose lone route equals the padded
  call's route. The implementation ports the core dispatch for this, cites
  the core file, lines and fork tag, and pins every route boundary in a
  test. A row whose route cannot be determined MUST NOT share the padded
  call;
- every other padded row MUST attend in its own call over exactly its own
  keys and query columns, with the mask its lone call takes: none for one
  decode token, its own slice of the packed verification mask, and the
  causal mask for a prompt chunk. Padded verification columns attend nothing
  and produce zeros;
- prompt chunks (more than 8 query tokens) take the unfused path at head
  dims 192 and 256, whose GEMM blocking follows the key length, or the fused
  steel kernel at other head dims; every padded prompt row attends in its
  own call either way.

Rows of one length, with full-width verification columns, keep the single
call. Every other operator stays batched. Sliding-window decode rows attend
over their own presented suffix. A split row synthesizes its lone mask only
under a mask the batch cache built that restricts nothing but padding and
causality. Under any other array mask, each split row attends with its own
slice of that mask, so a model's mask semantics (for example a window) are
kept, and the padded call is not shared, because only a cache-built mask is
known to exclude every row's padding. A padded call the cache cannot isolate MUST be treated like a model
that attends outside the cache path (below). These rules hold inside
a multi-step lockstep window: every step attends over each row's keys as of
that step.

A shared decode forward multiplies every quantized projection by `M`
rows, one token per row. MLX takes `qmv` while `M` is below the projection's
vector limit `get_qmv_batch_limit(K, N, device)`, and `qmm` at or above it.
So a decode forward MUST carry fewer rows than the device's smallest vector
limit over every K and N. In the pinned core that is 11 rows on Ultra
devices, 5 on M1/M2 non-Ultra (6 on `applegpu_g13s`) and 12 on M3-or-later non-Ultra. When more
rows are active, the scheduler MUST decode them in consecutive forwards of
at most that many. This is a per-forward bound, not the slot count.

Packed native-MTP verification multiplies each quantized projection by
`rows x width` target tokens, so the same bound applies to verification: a
packed verify forward MUST carry at most that many target tokens (rows times
the widest row of the forward). A larger round MUST verify in consecutive
packed forwards in packed-row order. A single row wider than the bound
verifies alone, because its lone verification has the same shape. Split
rounds MUST keep each row's packed row index, acceptance, finalize and abort
semantics.

The isolation rules hold only when the model attends through the batch
cache (`KVCacheAttentionProtocol.updateAndAttend`). A padded forward (rows
of different key extents, prefill, decode or verification) in which the
model attended outside that path (it called SDPA itself) MUST be failed
before any token is sampled or any row state is committed. Its rows fail
and are released, not retried, because each row's paged cache may already
hold the forward's tokens. From then on, for that model, the backend MUST
form no ragged prefill groups and MUST decode and verify one row per
forward.

For a fresh prompt, prefill MUST commit the complete prompt sequence; it MUST
NOT hold back the final prompt token for a decode call. Every non-final chunk is
cache-only. The final chunk MUST sample the first generated token from the
logits at the final prompt position when `max_output_tokens > 0`; that sampled
token MUST enter the same row-local sampling, stop, streaming, usage, replay,
and settlement accounting used by later decode tokens. A zero-output request
MUST still commit the complete prompt but MUST NOT sample or emit a token. The
production per-row partition is at most the FR-CB2 per-row chunk limit (512
prompt tokens; 2048 for `glm5_next` and the hybrid Qwen MoE family), bounded
further by the configured prefill step size. Serial and shared-forward parity
proofs MUST use the same partition so the proof cannot compare different model
execution shapes. A ragged-offset parity proof compares each row with the same
row prefilled alone over the identical chunk partition.

Paged-pool pressure during concurrent long prompts MUST degrade gracefully. The
scheduler MUST apply the FR-CB1/FR-CB17 admission and pool-availability gates
before admitting prefill work, MUST keep unfunded rows in the bounded queue or
reject them with the existing client-visible backpressure surface, and MUST
NOT convert pool pressure into cross-row state mutation, duplicate terminal
events, or stitched receipts. Cancellation observed before or during a prefill
turn MUST take effect at a bounded scheduler boundary and release only that
row's reservations.

Only the final prefill chunk samples, and only when the request has a positive
output budget. Earlier chunks remain cache-only.

Long-prefill time share (v0.3.77, GLM pagedMLA only:
`ContinuousBatchSchedulerConfiguration.prefillTimeShare`). After a prefill
turn that ran while rows were decoding and still left rows decoding, the
scheduler MUST owe those rows decode time equal to
`decodeSharePerPrefillTimeNumerator / decodeSharePerPrefillTimeDenominator`
(1/2) of that turn's time, added to what is owed and capped at
`maxDecodeShareNanoseconds` (30 s), and MUST run decode windows instead of the
next prefill turn until it is paid. A decode pass that applied no token, or no
row left decoding, ends the debt. While time is owed, a prompt row that has run
no prefill forward since admission or since its resume after preemption, whose
prompt offset is below `shortArrivalPrefillOffsetLimit` (4096), and whose
remaining prompt (`prefillTokens.count - prefillCursor`) fits one chunk, MUST
still take the prefill turn; a long prompt's own last chunk and a deep cached
follow-up do not. A wide forward MUST NOT be taken while a request
waits for admission or binding, and once the row has a measured chunk time
only when that time times the forward's chunks is at most
`widePrefillForwardBoundNanoseconds` (2 s); a row with no measurement (reset
on park and on resume after preemption) MAY go wide only below
`widePrefillUnmeasuredCursorLimit` (4096). With no row decoding and a free
row slot, before a long prompt's next prefill turn, the scheduler MAY wait at most
`arrivalPreparationWaitNanoseconds` (1 s) while `ContinuousBatchArrivalGauge`
reports a request preparing on the attached batched route: an entry counts
only while its request holds its buyer permit (from preflight's permit until
50 ms after preflight returns, and again from the serving path's permit until
submit) and ends on every exit, at most 30 s after it began. The wait MUST end
on drain, backend cancellation or fail-closed cleanup. None of this changes a
row's chunk partition, slices or sampled tokens. Every other family keeps one
decode window per prefill turn and no wait.

This decode-first split is a v0.3 safety choice. It preserves simple
per-request accounting, cancellation, and receipt boundaries while adding
same-phase prefill batching. It MUST NOT be described as equivalent to a
unified-token, mixed-phase, priority, or disaggregated-prefill scheduler: those
may improve utilization under mixed prompt lengths, but they are future
optimization work and require new correctness/evidence gates before serving
real traffic.

### FR-CB3 - one shared forward for active decode rows (SPEC-038-R003)

Each decode iteration MUST invoke the model once for all active decode rows
together (one shared `[B, 1]`-shaped forward), not as `B` independent model
calls. This shared forward is the defining behavior of the feature; a
configuration that merely runs multiple concurrent iterators is the serial
path, not batching, and MUST NOT be reported as continuous batching in
telemetry (FR-CB14).

### FR-CB4 - scheduler ownership of per-request block tables (SPEC-038-R004)

The scheduler MUST own each request's block table lifecycle over the
`SPEC-039` paged engine through the **engine-issued block-table handle**
(SPEC-039 FR-PKV2). The verb **"allocate" is reserved for the engine**: the
scheduler MUST **request allocation of, bind, extend, release-completed-rows,
detach, and release** request block-table mappings only at scheduler-owned
lifecycle boundaries: admission, prefill completion, decode-step completion,
cancellation, terminal stop, request-local failure, batch-level failure, cache
commit, and warm-swap drain. The scheduler MUST NOT expose one request's block
table, cache handle, or logical token positions to another request. The
scheduler MUST NOT redefine `SPEC-039` storage layout, block size,
paged-attention kernel semantics, or allocator internals; it consumes only the
capability the engine advertises in its **capability descriptor** (SPEC-039
FR-PKV11). Per-request extraction back into standalone conversation-cache state
MUST use the SPEC-039 **cache-extraction / same-conversation retention
primitive** (SPEC-039 FR-PKV10) and MUST preserve exact SPEC-024 LCP/trim
semantics (including a mid-block LCP boundary).

For a hybrid model (paged attention plus recurrent layers), whose recurrent
state cannot be retained or trimmed as paged KV, a conversation-keyed batched
row with zero cached tokens MUST end a prefill chunk exactly on each SPEC-024
FR-CI2 prompt recurrent checkpoint position (scaffold end and last-turn start)
and snapshot only its own recurrent-layer state there. At a normal terminal
(stop or length), before releasing its blocks, it MUST commit a serial-format
conversation-cache entry: its attention KV materialized through FR-PKV10 into
contiguous caches covering a prefix of the canonical token list (prompt plus
generated tokens, trailing model stop dropped), and the snapshots plus the
covered reply-end recurrent checkpoint as that entry's recurrent checkpoints.
The reply-end checkpoint length MUST NOT exceed the canonical token list length;
if it cannot be captured at the covered terminal length, the hybrid cache entry
MUST be discarded rather than published with only prompt checkpoints or with a
shorter fallback prefix. The reply-end checkpoint MAY be the only recurrent
checkpoint for a hybrid row with no eligible prompt checkpoint and a covered
terminal length at or above the SPEC-024 LCP threshold.
Keyless, cancelled and failed rows MUST commit nothing and MUST release every
block and snapshot they hold. A later turn with positive
`cached_prompt_tokens` resumes its cache only under AC-26; otherwise it
re-prefills cold inside the batch (v0.3.44).

**Cached turns (v0.2.8; default on from v0.3.44).** A positive-`cached_prompt_tokens` turn MAY
resume its cache in the scheduler only when the provider flag
`continuous_batching_cached_turns` is on (default on; `false` is the
operator kill switch) AND its lease carries a
usable retained handoff. A usable handoff is a retained FR-PKV10 paged-KV
sequence and, for a hybrid model, the recurrent checkpoint the lease resumes
from; **(v0.3.31)** or, for GLM-5-Next, a SPEC-024-R005 prompt snapshot at
exactly the cached length, which the row installs (sparse latent and pooled
keys at the snapshot length, recurrent state, and on a native-MTP row the MTP
head state) before prefill resumes at that length. A snapshot that does not
match the row's cache layout fails admission closed. The row never writes
into the stored snapshot's buffers. **(v0.3.44)** It additionally requires AC-26 acceptance for the tuple
on this Mac: the FR-CB10 self-check's leg (a) result for the loaded tuple
(FR-CB10 item 7). Until leg (a) has run, a signed `cached_turns_accepted:
true` on the accepted-tuple entry covering the requested runtime tuple is a
provisional grant; a leg (a) result replaces it either way, and an exact
revocation always wins. Any other positive-cached turn is fenced: the
provider drops the hit, takes a fresh lease without the cold tier, and the
turn re-prefills cold inside a CB row with `cached_prompt_tokens` 0 (no cache
discount) and commits its own cache for the next turn. It MUST NOT
serial-route, and strict `on` MUST NOT fail it. The provider logs
`event=continuous_batching_cached_turn action=cold_prefill` with reason
`cached_turns_not_accepted` when only acceptance is missing and
`sticky_cache_handoff_unavailable` otherwise. With the flag off, behaviour MUST be identical to v0.2.7 for every
model. With the flag on, for a hybrid model:
- A conversation-keyed row that reached at least one checkpoint MUST, at a
  normal terminal, retain its paged attention KV through FR-PKV10 together with
  those checkpoints plus the covered reply-end checkpoint, in place of the
  serial-format entry above. For a model-stop terminal, the retained logical
  token count is the canonical count after dropping that stop token. A retained
  delivery without any checkpoint, or without a checkpoint exactly at the
  retained canonical length for a hybrid row, MUST be discarded, not committed;
  it MUST NOT fall back to publishing a shorter
  serial-format hybrid cache.
- `begin` on a retained hybrid entry MUST resume from the largest checkpoint C
  with `lcpThreshold <= C <= lcp` and report `cached_prompt_tokens = C`, which
  is the value the serial path reports for the same checkpoint hit (SPEC-024
  FR-CI2). If no checkpoint qualifies, the turn misses with
  `recurrent_checkpoint_diverged` and the retained sequence is discarded.
- Admission MUST reattach the retained sequence trimmed to exactly C. The
  backend MUST install the paged attention layers from the handoff and restore
  every recurrent layer from the checkpoint at exactly C. It MUST fail closed
  when that checkpoint is missing, has another length, or lacks a recurrent
  layer, and (v0.2.9) when any recurrent layer's state has the wrong slot
  count, a rank below 2, a batch dimension other than 1, a non-floating-point
  dtype, or a shape or dtype that differs from the other recurrent layers. The
  check runs before any row state is installed. It MUST NOT install a zero
  recurrent state. Prefill resumes at C.
- Stored checkpoints below C that fall on the new prompt's checkpoint
  positions carry forward into the row's checkpoints; the row snapshots the
  rest itself and retains again at terminal, so the conversation keeps
  chaining.
- A cancel recorded during the reattach or install awaits MUST win: the row
  never prefills and its blocks are released.
- A positive-cached request that is serial-routed anyway (for example a
  tool-bearing request) discards the retained entry, and the serial path
  misses.

### FR-CB5 - dynamic insertion and removal between decode steps (SPEC-038-R005)

The scheduler MUST support inserting a newly prefilled row into, and removing
a terminal/cancelled row from, the active decode batch between decode steps,
without disturbing the token stream, sampler state, stop state, or block table
of any other row. A request leaves when it reaches a stop sequence, its
output-token limit, is cancelled, or hits a request-local error. A
request-local failure MUST NOT terminate healthy rows when isolation is
possible; a model-forward failure affecting the whole batch MAY fail every
participating request, and that batch-level failure path MUST perform
deterministic cleanup (FR-CB7).

A **mid-decode block-extension failure** — an active decode row cannot extend
its block table because the shared paged pool is exhausted — is a
**request-local, deterministic failure of that row only** (FR-CB17): it fails
that row through the request-local terminal path, releases the row's blocks,
and leaves every other row's stream, sampler, stop state, and block table
intact. It is **not** a whole-batch failure and **not** true preemption
(evict-and-recompute); v0.2 does not preempt (FR-CB16, FR-CB17). Admission
back-pressure (FR-CB1) is the primary defense that makes this path rare.

### FR-CB6 - per-request isolation under the shared forward (SPEC-038-R006)

This is the load-bearing invariant. Under one shared forward the scheduler
MUST guarantee, per request:

- exactly one terminal result per accepted request;
- no token attributed to the wrong request;
- no cross-request sampler state, stop-sequence state, or logit-processor
  state;
- no cross-request conversation-cache or block-table exposure;
- per-request `prompt_tokens`, `output_tokens`, `cached_prompt_tokens`, and
  terminal status computed exactly as on the serial path;
- the receipt built for each request preserving the LOCKED SPEC-015
  per-request field set and computation rules, with no batch identifier in
  the receipt identity tuple.

Batch metadata (row index, batch depth, mean fill, cohort) MAY appear only in
non-receipt diagnostic telemetry (FR-CB14) and MUST NOT alter buyer-visible
token accounting. Deterministic (temperature-0) output for a request under
batching MUST match its serial-path output within the accepted numerical
tolerance.

A sampled (non-greedy) request MAY batch. Its row MUST select each token with
exactly the sampling algorithm the serial path uses for the same request
parameters (temperature, top_p), applied only to that row's own logits. The
row's randomness MUST be row-local:
- it is derived from that request's identity and the step index;
- it is never shared with another row;
- it is never carried in hidden cross-step state.

Sampled output is therefore equal in distribution to the serial path, not
token-identical to a particular serial run (the serial path is not seeded). A
replay of the same request identity reproduces the same draws. Parameters the
serial path ignores (presence and frequency penalties) MUST be ignored on the
batched path too, so batching never changes what a request asks for.

Active native Chat Completions `top_k` (greater than zero) or
`repetition_penalty` (not one) MUST be considered unrepresentable until the
row sampler carries their complete SPEC-006 semantics, including request-local
full-prompt repetition history. Such a request uses the existing canary serial
fallback or strict-mode explicit refusal. Zero/absent top-k and identity/absent
repetition penalty retain existing routing. No native-MTP capability or signed
admission is expanded by this serial support (SPEC-048-R009 stays conservative).

**(v0.2.11)** A request with enabled tools or a JSON `response_format` MAY
batch, because neither constrains a logit. Its row MUST use the serial path's
prompt rendering (response-format instruction, tool schemas in the chat
template) and, on the row's generated text, the serial path's post-generation
steps:
- the SPEC-018 response and per-call byte caps and tool-call parsing, with the
  same `tool_calls` and `finish_reason: tool_calls` in non-streaming bodies;
- the serial streaming text step, so streamed tool-call deltas, assistant
  content suppression and the SPEC-019 structured-content accumulator produce
  the serial SSE sequence;
- structured validation with the serial error, raised after the same chunks
  as on the serial path, and the SPEC-019 structured-streaming idle timeout.

A serial tool turn (`parallel_tool_calls` omitted or false) MUST end where the
serial path stops generating: at the first token whose decoded prefix holds a
complete valid tool call. The row MAY decode past that token before it stops.
The completion MUST then be computed from the tokens up to that point only,
for text and billed tokens, and a row that decoded past it MUST NOT commit a
conversation-cache entry. Requests on a Harmony model with tools or structured
output stay serial-routed, because the batched stream has no Harmony channel
parser. Logit-bias and logprob requests stay serial-routed too.

The accepted numerical tolerance recognizes that a shared batched forward and
a serial forward differ only in floating-point ACCUMULATION ORDER (batched
matmuls and MoE expert routing versus a single row), which can flip greedy
argmax between two near-tied tokens of the SAME request's own distribution. For
the load-time batched isolation self-test (the MoE input-isolation probe), a
row's greedy token is therefore conformant when it is EITHER the row's own
serial-path argmax, OR the row's own serial-path runner-up whose logit is within
a fixed small tolerance of that row's serial argmax logit — a genuine
own-distribution numerical tie. Any other token is a divergence; in particular a
token equal to ANOTHER row's serial argmax MUST always be treated as a
divergence (a leak), never as a tie. This tolerance applies ONLY to the
batched-versus-serial argmax comparison; it does NOT relax the SPEC-039 single-
row paged-gather parity gate, which shares the serial computation's accumulation
order and so remains exact.

**(v0.3.56) Stock order.** On the FR-CB9 `stock_order` small-row route the
serial path of a lone request runs upstream's one-row kernel, and a row of a
decode forward of three or more rows runs the batch kernel, whose arithmetic
may differ from it in low bits. That is an accumulation-order difference of
the kind the accepted numerical tolerance already recognizes: a
temperature-0 batched request MAY take a different greedy token than its
serial path only where the two tokens are a near tie of the request's own
distribution, and a token from another row is still a leak. A row decoded in
a forward of one or two rows matches the serial path bit for bit. Because the
row count of a forward follows the requests in the batch, a near-tied token
MAY differ when a third request joins or leaves. The FR-CB10 self-check
enforces this rule with its exact-tie tolerance against a same-order
reference. The tolerance does not relax the SPEC-039 single-row parity gate
or its two-row attach probe, which stay exact on every route. (v0.3.61) In
a FR-CB9 `mixed` process this rule applies to the stock-order rows only, and
the forward size that decides a row's kernel counts only rows of its route;
native-admitted requests run on `row_invariant`. A native request and an
ordinary request of the same prompt in one `mixed` process MAY therefore
differ at a near-tied greedy token, the same accumulation-order difference
this tolerance already accepts.

### FR-CB7 - single-owner actor isolation (SPEC-038-R007)

All mutable batch state (queue, prompt set, decode batch, per-row lifecycle,
request block tables, cache handles, admission reservations, and terminal
bookkeeping) MUST be owned by a single Swift actor or an equivalently
single-owner isolation domain. Supported batched rows and unsupported
independent serial iterators MUST NOT run against the same resident model
concurrently without a proof of thread safety. Cancellation MUST be observed
at a bounded scheduler boundary. Cleanup after a batch-level failure MUST be
deterministic.

### FR-CB8 - explicit rejection of unsupported cache / kv_bits modes (SPEC-038-R008)

The scheduler's support determination MUST be `requested tuple ∈
engine-advertised descriptor`: it reads the **SPEC-039 capability descriptor**
(FR-PKV11 — block size, supported model families, allowed cache classes, KV
dtype, MoE-dispatch support) and admits a tuple to batching only when the
descriptor advertises it. The scheduler MUST NOT maintain a separately
self-declared support matrix that could drift from what the engine actually
serves. For a cache class, `SPEC-039` capability, MoE/expert-dispatch surface,
or quantized-KV (`kv_bits`) configuration **outside** the engine-advertised
descriptor, the runtime MUST either route the request to the serial path when
policy permits, or fail preflight with an observable, reason-coded error. It MUST NOT silently disable
configured KV quantization, silently reinterpret a quantized conversation
cache as ordinary KV, or silently downgrade the request. A requested batching
mode MUST NOT silently fall back to serial unless the operator has explicitly
selected permissive behavior; otherwise the unsupported combination fails
preflight with a named reason. Both branches MUST be observable and
reason-coded: a permissive-mode serial route MUST emit an observable
`batching_unsupported(serial_routed, <reason>)` signal, and a preflight
rejection MUST emit an observable reason-coded error.

### FR-CB9 - serial fallback identical to today (SPEC-038-R009)

When the feature flag is off (the default), provider behavior MUST be
identical to the current serial path in every observable respect: response
schemas, receipt fields and computation, per-request accounting,
`slots_total`/`slots_free`, telemetry field set, and - under greedy decoding
with no cache-residency difference - byte-identical response bodies. The
existing `AsyncSemaphore` serial path MUST be retained as (a) the flag-off
default, (b) a preflight-guarded fallback for unsupported models, and (c) a
safe mode after scheduler failure. Enabling the flag MUST NOT be a precondition
for correct serving.

**Small-row route (v0.3.50, resolved state v0.3.51, #2335).** Every process
that can batch decode rows (a CB row, the FR-CB10 self-check, a SPEC-048
native-MTP round, a shard-group head) MUST run the MLX core's row-invariant
small-row route, so a row computes the same bits alone and inside a batch,
except a `serve` process that takes the stock order route below (v0.3.56),
which batches ordinary CB rows and runs the FR-CB10 self-check only. A
`serve` process that cannot batch for its whole lifetime MAY take the MLX
fork's pre-window small-row route (`qmv` per row below the `qmm` limit), which
is faster for one row. The provider decides once, from resolved state before
any model loads, and sets `MLX_METAL_SMALL_M_ROW_INVARIANT=0` only when all of
these hold:

1. native MTP is inactive for the whole process: `native_mtp_mode` is `off`,
   or `auto` and the admission set the startup loader reads (the
   feed-resolved sidecar, else `native-mtp-admission.json` beside or in the
   model directory) has a valid signature and no entry whose `model_key` and
   `artifact_hash` equal the loaded model id and verified artifact digest,
   the loader's broadest match (a same-architecture variant has its own
   signed entry, SPEC-048-R013). No set, or no verified artifact digest,
   also counts as inactive; a set that cannot be read, parsed or verified
   does not. The baked static feed every ordinary install fetches names only
   its admitted models, so any other model qualifies. Only startup activates
   native MTP (a creative-hold restore reloads only the tuple startup
   activated), and a serial-only process refuses the drafter load even if a
   feed refresh adds an entry later;
2. continuous batching cannot activate: it is set `off` explicitly by YAML,
   environment or CLI (the emergency override, which no signed policy,
   self-check or warm swap lifts), or the FR-CB10 store holds a decided
   verdict serving one row that settles the key (`no_net_gain`, a row
   divergence or leak, a crash, `single_row` for a configured single row, or
   `probe_shape_unavailable`, whose probe shape is fixed by the startup
   identity) on the self-check key this startup identity resolved to, with no
   unfinished step and no re-measurement scheduled. A one-row decision that
   re-runs when the ladder bound grows (`serial_baseline_unavailable`,
   `probe_shape_unmet_at_<k>`) keeps a batching route (the invariant route,
   or `stock_order` where it applies, v0.3.56), the only routes on which the
   self-check can run. The startup identity covers the inputs the
   key and the ladder bound derive from: model bytes, CLI version, decode-path
   digest, MLX pins, OS build, chip and memory, signed CB policy, rows, owner
   pin, queue limit, context, `kv_bits`, prefill chunk, cached turns, paged-KV
   setting, paged-KV block size and pool, and native-MTP mode;
3. no draft model, no shard-group role, no other warm-swap target (it would
   be served without its own self-check), no configured further model
   (`warm_models`, v0.3.57), and not an autotune child (a child
   measures candidate configurations that may batch on the invariant route;
   autotune compares children only with each other, cached child results
   and catalog gates, never with the stopped incumbent's numbers, v0.3.56).

A provider with no verdict for its startup identity starts on a batching
route (`stock_order` when items 1 and 3 hold, v0.3.56), runs its self-check
as before, records the self-check key it applied, and logs
`event=small_m_route action=verdict_recorded ... next_start=serial_only`
when the verdict serves one row (`next_start=stock_order` otherwise, or
`next_start=row_invariant fallback=<reason>` after a stock order failure,
below); its next start takes the serial route. A verdict measured on the invariant route
stays valid on the serial route: it says batching gives no net gain against
the invariant serial baseline, and the serial route's baseline is faster, so
the verdict only gets more true. A no-gain verdict measured on
`stock_order` stays valid too: its serial baseline already runs the one-row
kernel the serial route runs. A row divergence or crash measured on
`stock_order` is not a one-row verdict; it is a stock order fallback
(below). A
serial-only process never measures, so no serial-route number is ever compared
with a batched one. In a serial-only process:

- the scheduler factory MUST return no scheduler and the scheduler
  initialiser MUST refuse to construct one; the self-check driver does not
  start (`event=cb_self_check action=deferred reason=small_m_route_serial_only
  next=restart`), the runtime exposes no self-check target and refuses a
  self-check batch, and the native-MTP drafter load is refused, so no batched
  row, self-check or native-MTP round can start;
- the effective continuous-batching mode MUST be `off` whatever the signed
  policy entry for the model says, so the process serves serially as a
  refused self-check does (no strict-mode error, no per-request canary
  serial routing), and `continuous_batching.self_check` reports the stored
  one-row decision as refused (`small_m_route_serial_only` when batching is
  off by configuration), never `pending`. It serves, and reports, the count
  the invariant route serves for the same Mac: the FR-CB10 served count for
  the stored decision (owner pin capped by the verified count), or the
  planned count (the owner pin, else one) with batching off by
  configuration;
- SPEC-037 disk KV and prompt snapshots carry the route in their decode-path
  class (SPEC-037 v0.2.5), so an entry written on one route misses on the
  other;
- startup prints `event=small_m_route mode=... reason=...` with the value of
  every condition above, and local `/v1/status` reports
  `continuous_batching.small_m_route` and `small_m_route_reason`.

**Stock order route (v0.3.56).** The MLX core runs affine quantized matmuls
of 1-16 rows on one of three routes:

| Route (`small_m_route`) | Variable | Kernels | Guarantee |
|---|---|---|---|
| `row_invariant` | unset, or parses to neither 0 nor 2 | one row: a single-row kernel with the batch kernel's reduction order; 2-16 rows: the batch kernel | a row computes the same bits alone and in any forward of 1-16 rows |
| `serial_only` | parses to 0 | the fork's pre-window per-row `qmv` below the `qmm` limit | none across row counts; only for a process that can never batch |
| `stock_order` | parses to 2 | one row: upstream's one-row kernel; exactly two rows: an exact two-row kernel; 3-16 rows: the batch kernel | a lone row equals the same row of a two-row forward bit for bit; rows of 3-16-row forwards equal each other bit for bit; a row MAY differ in low bits between a lone or two-row forward and a forward of three or more rows, so a near-tied greedy token MAY differ when a third request joins or leaves |
| `mixed` (v0.3.61) | parses to 2; native-admitted requests scoped to the row-invariant route per op | ordinary requests admitted on a stored `stock_order` entry, or (no entry) with no `row_invariant` request in flight: the `stock_order` kernels; native-admitted requests, ordinary requests admitted on a stored `row_invariant` entry, and (v0.3.63) ordinary requests without an entry admitted while one is in flight: the `row_invariant` kernels; never both in one forward | each request keeps its own route's guarantee above for its whole life |

A `serve` process MUST take `stock_order` when items 1 and 3 above hold and
item 2 does not: native MTP cannot activate, there is no draft model, no
shard-group role, no other warm-swap target and no configured further
model, it is not an autotune child,
and continuous batching can activate (the self-check verdict is absent, on a
changed key, pending a re-check, or grants batching). Its reason is the
self-check verdict (`self_check_verdict_absent`, `self_check_key_changed`,
`self_check_recheck_pending`, `self_check_grants_batching`). Every other
process that can batch keeps `row_invariant` with its existing reason, except
a process that takes `mixed` (below, v0.3.61). A native-MTP verify window is
depth + 1 rows of one request and MUST equal that request's own ordinary
one-row decode (SPEC-048 R015/R016), which from three rows only the
row-invariant pair gives, so every native-admitted request runs on
`row_invariant`: process-wide in a `row_invariant` process, per request in a
`mixed` process. A `stock_order` process refuses the
native-MTP drafter load (`small_m_route_stock_order`) if an admission set
appears after startup, as a serial-only process does; a `mixed` process
allows it (v0.3.61). In a `stock_order`
process the scheduler is built, the FR-CB10 self-check runs (item 3 of its
exactness probe names the reference it uses) under a key that carries the
route, served output follows FR-CB6 (v0.3.56), SPEC-037 disk KV and prompt
snapshots carry the class `ordinary+stock_order_small_m` (SPEC-037 v0.2.7),
and local `/v1/status` reports `continuous_batching.small_m_route:
stock_order`. The SPEC-039 two-row attach probe compares a two-row shared
forward with serial decode exactly; it stays valid on `stock_order` because
the two-row kernel is exact against the lone row. Basis: the lab layer
benchmark (`scripts/lab/parity-grid/qmm_layers_bench.py`, every quantized
linear of a 4-bit model chained once per pass) on an M3 Ultra measured one
row at 8.76 ms per pass on `stock_order` against 9.96 ms on `row_invariant`
for Llama 3.1 8B, and 26.45 ms against 30.38 ms for a 27B model; from three
rows both routes run the same kernel. In the provider, one request over HTTP
on that Mac measured 0.94-0.97 of stock mlx-lm on Llama 3.1 8B and 1.00-1.02
on a 27B model on this route. A lab serve with batching granted on that Mac
(self-check conformant at widths 2 to 8) served two concurrent requests with
text equal to their lone runs on both models; with three or more concurrent
requests most rows of the 27B model differed in text from their lone runs.

**Stock order fallback (v0.3.56).** A failure found on `stock_order` MUST
NOT send a later start to `serial_only`. A `stock_order` process records a
`stock_order_fallback` reason for its startup identity in the verdict store
(`small-m-route.json`, the same file and entry as the one-row verdict; no
second store) when, for the startup model:

- its FR-CB10 decision is a row divergence or leak, or any measured width
  diverged, including a same-order reference whose rows disagree
  (`stock_order_divergence`);
- a self-check step crashed (`stock_order_crash`);
- the SPEC-039 attach probes ran and failed: the paged parity probe did not
  establish parity, or the two-row shared-forward probe saw a row fail, rows
  diverge or, with a distinguishing challenge, tokens differ from serial
  decode (`stock_order_attach_failed`); probes that did not run, or a
  challenge that cannot distinguish its rows, are not failures;
- a width the ladder would probe has same-order references that do not fit
  the pool (`stock_order_reference_unfit`, FR-CB10 item 4).

A start whose identity has a fallback takes `row_invariant` with the
fallback as its reason (after the draft, shard, autotune, native-MTP,
switch-target and batching-off checks, and after a one-row verdict measured
on `row_invariant`). The fallback replaces a one-row verdict measured on
`stock_order`, so it is never read as one. It is sticky: the first reason
recorded stays, later records for the identity keep it, and a
`row_invariant` process never writes one, so routes never alternate. Only a
new startup identity (a new runtime build, CLI version or any other input
it covers) decides the route again. The row-invariant self-check key is
separate from the stock order key (FR-CB10 item 5), so its stored grant
stays in force, and it serves as the prior grant on the next start until
`row_invariant` re-checks. A one-row verdict measured on `row_invariant`
afterwards (including a divergence) sends the identity to `serial_only`
exactly as before; a re-check scheduled on that key returns it to
`row_invariant`, never to `stock_order`. The process that found the failure
keeps serving its current, stock-order-verified decision until it restarts,
and logs `event=small_m_route action=stock_order_fallback_recorded
reason=<reason> next_start=row_invariant` (or the `verdict_recorded` line
with `fallback=<reason>`).

**Operator row-invariant override (v0.3.56).** The provider config key
`small_m_route` accepts exactly one value, `row_invariant`; any other value
MUST fail config validation, and an absent key decides the route as above. In
every build, a `serve` process whose decision would be `stock_order` or
`mixed` (v0.3.61) takes
`row_invariant` instead, with reason `operator_row_invariant`. The key MUST
NOT change a `serial_only` decision or any other `row_invariant` decision or
its reason, and it does not turn continuous batching off: only the small-row
kernel route changes.

**Mixed route (v0.3.61, #2462).** A `serve` process MUST take `mixed` when
it would take `row_invariant` only because native MTP may activate (item 1
does not hold) and every other condition for `stock_order` holds: item 3
holds (no draft model, no shard-group role, no other warm-swap target, no
configured further model, not an autotune child), item 2 does not
(continuous batching can activate), the startup identity has no
`stock_order_fallback`, the operator override is absent, and the GPU does
not take the MLX core's NAX quantized-matmul kernels (v0.3.62: core
`is_nax_available`, macOS 26.2 or later and architecture generation 17 or
later, 18 for a phone; there both routes select the same kernels). Its
reason is `native_mtp_per_request`. A NAX process whose native MTP may
activate keeps `row_invariant` process-wide with its native reason, and a
lab build that kept an inherited `MLX_METAL_QMV_MMA_WK` keeps it with
reason `native_mtp_qmv_mma_wk_inherited`; both are checked before the
fallback and the operator override. A process whose native MTP may activate and that
would otherwise take `serial_only` (item 2 holds) keeps `row_invariant` as
before. Every condition that keeps a process on `row_invariant` today still
keeps it there process-wide: the operator override
(`operator_row_invariant`), an autotune child, a draft model, a shard-group
role, another warm-swap target, a configured further model, and a recorded
`stock_order_fallback`. In a `mixed` process:

- the process route is `stock_order`: the provider sets
  `MLX_METAL_SMALL_M_ROW_INVARIANT=2` before any model loads, and every
  ordinary request runs on it exactly as in a `stock_order` process;
- each request's route is fixed once, at admission, and never changes. In
  order (v0.3.64): `row_invariant` when the request is admitted native (its
  SPEC-048 native admission selects the native path, reason
  `native_admitted`); for an ordinary request whose conversation key has a
  hot stored conversation-cache entry it can reuse (v0.3.65, below), that entry's route
  (`row_invariant` or `stock_order`, reason `conversation_cache`), so the
  turn reuses its KV, except that a `stock_order` entry with a
  `row_invariant` request in flight follows the cost rule below; else `row_invariant` for an ordinary request
  admitted while any `row_invariant` request is in flight (admitted and not
  yet returned by the scheduler, decoding or queued, or decided native at
  registration and not yet admitted: such a request is counted from its
  native decision, and released on every exit path), with reason
  `native_active`; else `stock_order` (reason `idle`). Every `row_invariant`
  request counts as in flight for this rule, one admitted
  `conversation_cache` included. An ordinary request without a reusable
  stored entry is never admitted on `stock_order` while a `row_invariant`
  request is in flight;
- (v0.3.65) the stored entry is read at admission only in a `mixed`
  process, only for an ordinary request whose conversation-cache lease is
  allowed, and only when `begin`'s reuse predicate accepts it for the
  request's prompt with the arguments `begin` gets (model, KV bits, prefix of
  at least the lcp threshold with new tokens after it, retained handoff,
  recurrent checkpoint, prompt snapshot extension and resume boundary,
  window and trimmable layer classes): `begin` and the lookup call one
  non-mutating function. The lookup returns the entry's
  route and the prompt tokens the hit would reuse (`reusable`). It reads the
  hot tier only: a cold-tier lookup is disk I/O on the admission path, so a
  turn whose entry lives only on disk is admitted as if it had none, and a
  cold promotion serves it only when the envelope's route class matches the
  admitted route (SPEC-037 v0.2.8). Admission also applies the request's fleet
  grant check and the AC-26 cached-hit fence (`cachedHitFenceReason`, on the
  same handoff facts the lease path reads: CB mode, cached turns enabled and
  accepted, a usable retained paged-KV handoff or attachable prompt
  snapshot), so an entry the lease path would re-begin cold gives no stored
  route. What can still miss: a trim underflow (found only by trimming), an
  eviction or expiry between admission and `begin`, and two turns of one key
  admitted before either begins (the second waits for the first and finds
  the entry it stored, or none). Each such turn logs
  `event=small_m_route_admission_miss route=<route> reason=stored_route_stale`
  and prefills fully on its admitted route, and its own commit stores a
  fresh entry, so the miss is bounded to that turn;
- (v0.3.65) cost rule: a request whose reusable entry is `stock_order`,
  admitted while a `row_invariant` request is in flight, keeps `stock_order`
  (reason `conversation_cache`) only when `reusable x prefill cost per token
  > overlap x split cost per step`, where `overlap` is the smaller of its own
  output budget and the largest remaining output budget (budget less tokens
  produced) among the `row_invariant` requests in flight; a native request
  reserved but not yet admitted has an unknown budget, which leaves
  `overlap` the request's own budget, and with neither known it joins. A
  request without `max_tokens` has a budget near the context limit, so with
  an unknown in-flight budget or none of its own the overlap is large and
  the request nearly always joins.
  Otherwise it is admitted `row_invariant` and re-prefills (reason
  `conversation_cache_join`). The cost ratio is one constant,
  `splitStepPrefillTokens = 8` prompt tokens per extra single-row decode
  forward, from lab rerun `20261122T165705Z` (re-prefill 4.67 s for 1384
  tokens = 3.37 ms per token; the extra forward is about one single-row
  decode step, 26 ms at 38 tok/s): the runtime measures a prefill rate but
  not a model's single-row decode step time. A `stock_order` conversation
  overlapping `row_invariant` rows therefore pays at most min(re-prefill,
  split). A `row_invariant` entry, or a `stock_order` entry with nothing
  `row_invariant` in flight, keeps its route as in v0.3.64. Under
  continuous `row_invariant` overlap the rule drifts one way: each
  `conversation_cache_join` stores the conversation's next entry on
  `row_invariant`, and no rule moves a `row_invariant` conversation back to
  `stock_order` (its entry keeps it there), so under sustained native
  traffic keyed conversations converge on `row_invariant`, the route of the
  process-wide serve. The check and
  the count of the new request are one atomic step, so concurrent admissions
  see each other. A native
  request keeps `row_invariant` for its whole life: every prefill chunk
  (only chunks of 16 rows or fewer reach the small-row kernels), every
  decode step and native verify window, and any ordinary fallback, before or
  after output. A request never changes route after admission: an ordinary
  request admitted on `row_invariant` stays on it after every native request
  finishes, and one admitted on `stock_order` never moves to `row_invariant`.
  A native request takes `row_invariant` even when it is the only native row
  at depth 1;
- a forward (prefill, decode or native verify) MUST hold rows of one route
  only. When rows of both routes are active, the scheduler runs one forward
  per route for that step, and the row count of each forward counts only
  that route's rows. The `row_invariant` and `stock_order` guarantees in the
  table above and in FR-CB6 (v0.3.56) therefore hold for every row as they
  do in a process on that route alone: a native request's tokens equal its
  own one-row ordinary decode on `row_invariant` (SPEC-048 R015/R016), and an
  ordinary row's forwards of one or two rows equal its serial path on its
  route. Running two forwards reads the weights twice in that step; with the
  v0.3.63 admission rule it applies only while `stock_order` rows admitted
  before the first `row_invariant` request, or (v0.3.64) admitted
  `conversation_cache` on a `stock_order` entry under the v0.3.65 cost
  rule, are in flight beside `row_invariant` rows;
- the FR-CB10 self-check runs on the process route, under the
  `+small_m_stock_order` key (FR-CB10 item 5); its verdict decides batching
  for the process, and its grant bounds the process's concurrent rows across
  both routes. A failure it finds records a `stock_order_fallback` exactly
  as in a `stock_order` process, and a start whose identity has one takes
  `row_invariant` with the fallback as its reason, never `mixed`. The
  SPEC-048 MTP-16 self-check runs on `row_invariant`. The SPEC-039 two-row
  attach probe compares a two-row shared forward of one route with serial
  decode on the same route, so it never pairs rows of two routes;
- the native-MTP drafter load is allowed (the v0.3.56 refusal applies to
  `stock_order` only), and a further model loaded later (`models warm
  load`) follows the same per-request rule;
- SPEC-037 in-memory conversation-cache entries and disk KV and prompt
  snapshots carry the class of the request that wrote them (`ordinary` for a
  `row_invariant` request, `ordinary+stock_order_small_m` for a `stock_order`
  request, SPEC-037 v0.2.8), and a lookup by a request of the other route is
  a miss;
- startup prints `event=small_m_route mode=mixed
  reason=native_mtp_per_request`, and local `/v1/status` reports
  `continuous_batching.small_m_route: mixed` and
  `continuous_batching.small_m_route_requests`, the count of in-flight
  requests per route (`stock_order`, `row_invariant`), and (v0.3.63)
  `continuous_batching.small_m_route_admissions`, the admissions since start
  per reason (`native_admitted`, `native_active`, `conversation_cache`,
  (v0.3.65) `conversation_cache_join`, `idle`). Each admission
  logs `event=small_m_route_admission route=<route> reason=<reason>
  in_flight_row_invariant=<n> in_flight_stock_order=<n>
  joinable_row_invariant=<n>` (v0.3.64: every `row_invariant` request in
  flight other than this one), and (v0.3.65) for a request with a reusable
  stored entry ` stored_route=<route> cached_tokens=<n>
  overlap_tokens=<n|unknown>`; `route` is the route chosen. Every other mode
  omits `small_m_route_requests` and `small_m_route_admissions` and logs no
  admission line.

**MLX core per-op route (v0.3.61).** The core captures the small-row route
and the `qmv_mma` partial-sum count (4 on `row_invariant`; on `stock_order` 8 on
GPU generations 13 and 15 and 4 elsewhere) on each
affine quantized-matmul op when the op is added to the graph, not when it is
dispatched, from a value scoped to the current thread. With no scope set
the value is the process route, which the core still reads once from the
variable. Both values are part of the op's primitive equivalence and of the
compile cache key, so a compiled trace or a simplified graph never merges
ops of two routes, and a compiled function holds one trace per route. The
provider sets the scope for a forward and clears it in synchronous code,
with no suspension point between, and each forward is built under exactly
one scope. Ops that do not read the route (`gather_qmm`, `gather_qmv` and
the fused MoE kernels) are unchanged, and on a GPU that does not use the
small-row `qmv_mma` kernels the route selects no different kernel.

The MLX core reads the variable once with C `atoi` semantics: unset, or a
value that parses to neither 0 nor 2, keeps the invariant route; any value
that parses to 0 (`0`, `""`, `false`, `00`, `-0`, ` 0`, `0x1`) takes the
serial route; any value that parses to 2 (`2`, `02`, ` 2`) takes the stock
order route, and the provider labels its route by the same parse. Every other
command that runs MLX compute (`self-test`, `msb-throughput`,
`msb-compute-score`, `hardware-check` and `performance-check` (and their
legacy `spec028-canary` and `spec028-benchmark` names), `shard-bench`,
`glm-parity`, `dsv4-parity`, `native-mtp-bench`, `native-mtp-hardware-e2e`,
`native-mtp-journey-e2e`, `native-mtp-request-shape-replay`, the
`native-mtp-qualify bench` and `replay`, `relay-blind-fixture`) MUST
pin the invariant route before MLX starts, removing an inherited value;
`decode-bench` applies its own `--small-m-route` option (`row-invariant`,
`serial-only` or `stock-order`).

A missed case costs single-row speed, never exactness.

Scheduler-failure fallback MUST NOT stitch batched and serial output for one
request. It MAY apply (a) to subsequent requests, or (b) to an individual
in-flight request only before any buyer-visible token, SSE frame, receipt
state, or request-log terminal state has been emitted for that request - in
which case the retry MUST reuse the request's served snapshot (FR-CB13) and
carry over no partial batched cache state. If a scheduler failure occurs after
any such visible/receipt/request-log side effect, the request MUST fail closed
through the existing SPEC-001 error/streaming terminal path and MUST NOT emit
a settlement receipt for output assembled across the batched and serial paths
(mirroring the SPEC-028 fallback boundary).

### FR-CB10 - locally owned activation capability (SPEC-038-R010)

The IMPL MUST NOT gate activation on a reviewed upstream `mlx-swift-lm` batch
API, upstream revision, or calendar fallback. The upstream pin path is removed
from this SPEC. The continuous-batching `on` state MUST activate only when a
locally owned batching capability exists for the requested
hardware/model/cache/KV/runtime tuple: the scheduler defined here plus the
`SPEC-039` paged engine capability, where support is determined by
**membership of the requested tuple in the SPEC-039 engine-advertised
capability descriptor** (FR-PKV11, FR-CB8) plus acceptance coverage for that
tuple — not a self-declared matrix. Until that local capability exists,
strict `on` MUST fail closed with an observable reason naming the missing
local capability; permissive/canary modes MAY route to serial only with
explicit operator policy and reason-coded telemetry. The activation reason
MUST reference the local capability and MUST NOT cite a missing upstream pin
as the path to success.

Production acceptance coverage MUST come from the SPEC-023 signed
`macprovider.continuous-batching-policy.v1` feed. Legacy explicit accepted
tuples MAY remain available only for isolated `--no-join` expert/test use and
MUST NOT authorize a coordinator-joined provider. Coverage MUST bind the runtime revision and
release evidence the acceptance was measured on: model key, model id, model
SHA-256, tokenizer SHA-256, chat-template SHA-256, exact hardware class, cache
class, KV dtype, MoE requirement, `cached_turns_accepted`, Metal library
SHA-256, paged-KV kernel identifier, rollout mode, feed expiry, tuple digest,
and immutable qualification-campaign evidence digests (the legacy
`studio_campaign_sha256` field follows SPEC-023 R025). The entry also records the
provider CLI version, live executable cdhash, and package digest that
qualified it; these are provenance (v0.3.9) and MUST NOT be compared with the
running CLI. Under the current runtime descriptor
contract, the policy tuple's `model_id` is the served/catalog key and MUST
equal `model_key`; `model_sha256` binds the candidate row. An entry missing
any of these fields MUST be rejected at configuration or policy load, and an
entry recorded on a different runtime revision MUST NOT cover the requested
tuple. An operator
MUST NOT record acceptance for a tuple until that exact runtime revision has
met the SPEC-039 FR-PKV13 overhead ceiling on the packaged build. Acceptance
coverage is therefore the per-tuple gate that keeps a path over the ceiling
from serving real traffic. Derived or per-boot descriptor fields (parity label,
pool epoch) remain the descriptor's job.

For `deepseek_v4`, the built-in renderer ports the artifact's
`encoding/encoding_dsv4.py` instead of using a Jinja template. Its
chat-template SHA-256 MUST hash `encoding/encoding_dsv4.py`, a NUL byte,
then that file's actual bytes, only when the file's raw SHA-256 equals the
reference encoder revision implemented by the renderer. A missing or
different encoder leaves the template identity unavailable; a synthetic
hash or an unrelated Jinja file MUST NOT stand in for it. This identity
rule does not change rendering, signed-policy schema, or other families.

The signed SPEC-023 policy is distribution authority, not local proof. A
policy record with `rollout` `canary` or `on` authorizes the exact tuple only
after its signature, signer equality with the candidate catalog, release
binding, a non-future `generated_at`, candidate row identity, and tuple
identity pass (`expires_at` is structural only, v0.3.10).
The runtime MUST report this policy authorization separately from local proof,
and MUST activate batching only after local runtime identity and load-time
parity/isolation probes also pass. A missing,
stale, malformed, unsigned, wrong-signer, revoked, catalog-mismatched, or
identity-mismatched policy is equivalent to no acceptance coverage.

**(v0.3.15) Default-on with on-device qualification.** The two paragraphs
above are superseded where they conflict:

**DeepSeek V4 admission (v0.3.29, superseded v0.3.75).** `deepseek_v4` takes
the revocation-only default below like every other family: its local
descriptor, load-time exactness, row isolation and this Mac's self-check
decide batching, and a signed revocation still wins. A signed positive entry
for the exact tuple is no longer required (it made the family fail closed on
every hardware class no entry named). Isolated lab entry points keep their
exact signed-tuple check.

1. Acceptance coverage for a coordinator-joined provider is every tuple the
   local SPEC-039 descriptor admits, minus signed revocations. A signed policy
   entry with `rollout: off` revokes its model artifact (`model_sha256`) on its
   runtime revision (`metallib_sha256` plus `kernel_identifier`) on every Mac;
   hardware class and the other recorded fields do not narrow it. An absent,
   stale, malformed, unsigned, wrong-signer or catalog-mismatched policy
   revokes nothing. Old policy files parse unchanged.
2. Batching runs for a non-revoked tuple only after this Mac's self-check
   grants it. The check runs automatically when a model loads or swaps and
   whenever the (model SHA-256, Metal library SHA-256, kernel identifier,
   hardware class, macOS version and build, pinned MLX fork identity, decode
   lockstep window) key has no stored result; an OS upgrade, MLX pin change or
   decode-window change (v0.3.16) therefore re-runs it. A result stored before
   the window was keyed matches no window and re-runs. It
   runs through the production scheduler, so it probes at the serve path's
   own decode lockstep window, and its prompts have unequal lengths because
   batched decode pads keys to the longest row, which can change a
   neighbour's attention route (v0.3.19: the exactness probe below). Every
   slot count k from 2 to the ladder bound is checked (a grant covers every
   row count below it); the bound is the scheduler rows, lowered by the
   items below and, from v0.3.19, by the widest probe shape the Mac holds:
   it submits k distinct fixed greedy prompts together. (v0.3.17) The ladder
   also stops at the scheduler's waiting-queue limit, because a wider probe is
   refused with backpressure before any row runs (and at an owner pin and
   below a crashed width, and, from v0.3.22, at the signed `max_served_slots`
   for the model artifact, FR-CB11 item 5). The bound is stored with the decision; a decision
   whose every width up to that bound passed re-runs when the bound grows.
   Like the scheduler rows, the bound is configuration, not a measurement: a
   prior or provisional grant wider than it is served only up to the
   `verified_k` the completed ladder reached (item 4), and raising the bound
   re-runs the ladder. A
   backpressure refusal of the check's own probe at width k, with no buyer
   request in flight or started during the step, is retried once after the
   poll interval. A second consecutive refusal at k stops the ladder: if the
   Mac already serves a grant wider than the widths verified below k (its
   current served count, or a prior or provisional grant), that grant stays and the ladder resumes at k after 1 h;
   otherwise the decision uses the widths verified below k and the full
   ladder is re-measured after 1 h. A refusal is neither a divergence nor a
   crash, never lowers a prior grant, and does not grow the deferral backoff;
   with no width verified yet it is an ordinary deferral. Every row MUST equal
   that prompt run
   alone on the same paged engine (on the FR-CB9 `stock_order` route, from
   three rows, its same-order reference, exactness probe item 3), or first
   differ only at an exact tie
   (v0.3.19): at the first differing position both tokens are the stock
   serial top two for the shared prefix, within `nearTieLogitTolerance`
   (1/1024 logit), and the batched token is not another row's token at that
   position unless it is the stock argmax. A row that fails stops the ladder; that k and above are
   not granted. Batched and contiguous serial decode reduce attention in a
   different order and MoE gathers group rows differently, so exact
   serial-vs-batched token identity is not required; the load-time SPEC-039
   parity and isolation probes remain the quality gate against stock serial
   decode. On the SPEC-023-R009 ladder rungs each k runs three repeats of
   stock serial decode then the batch, back to back on the same prompts; the
   gain is the median batch/serial ratio (widths between rungs are verified
   for isolation but not picked). (v0.3.75) For every family both rates are
   decode rates, measured as `msb-throughput` measures them: each throughput
   row completes 257 tokens (one prefill token, then a 256-token decode
   window). Neither side stops on a model stop token: the serial run drives
   its token iterator to the 257-token bound and the batched rows carry no
   stop set, so both time the same 256 decode tokens per prompt. The serial
   rate is each prompt's tokens after its first over the
   time from that first token to its last, summed over the prompts. The
   batch runs as a cohort, held until every row has prefilled, and its rate
   is the cohort's decode tokens over the common wall-clock span in which
   every row decoded together, so prefill is not charged to the batch. A
   pass in which any row decoded fewer than 256 tokens beside the full
   cohort is not stored and ends the width as `probe_shape_unmet`. The
   throughput passes are checked for exactness over their first
   exactness-probe completion length (48 tokens at the default window), the
   span the earlier 48-token passes covered. Lone
   and same-order references use the same completion length; stored lone
   outputs record the length they were requested at and are re-run only
   when it differs. It grants the rung with the highest gain, preferring the lowest k
   within 3% of it (a noise band only: widths reaching selection are already
   memory-bounded by the auto-served-slots cap and verified exact), only when that gain is at least 1.2x; otherwise a fresh
   Mac serves serially. (v0.3.69) A fresh Mac's `no_net_gain` result schedules
   a re-measurement of the full, unchanged check (1 h, then 2 h); the key
   settles serial only after three consecutive `no_net_gain` results, and any
   grant resets the count. The highest k whose rows all passed is recorded as
   `verified_k`.
   **Throughput noise never switches batching off.** On a Mac that already
   batches the model (a signed provisional grant, the previous result on this
   key, or a grant under an older Metal library, kernel or macOS build for the
   same model and hardware), only a correctness result (a divergence or leak
   beyond the probe rule, or a crashed step) may revoke or lower the grant,
   and never below `verified_k`. A throughput result may raise it but not
   lower it. A no-gain result keeps the grant (`kept_prior_grant_*`, logged)
   and schedules a re-measurement (1 h, doubling with each consecutive clear
   loss, i.e. best exact gain below 1.0x); throughput alone never lowers or
   removes the grant. While a new
   runtime identity is checked, a Mac with an older grant for the same model
   and hardware keeps serving it (`prior_grant_pending_recheck`).
3. The check MUST yield to serving under the retirement rules below. It runs
   only while no request is in flight after an idle interval and abandons a
   step when a request arrives;
   completed steps persist, so a busy Mac resumes where it stopped, and
   consecutive deferrals back off (doubling, at most 15 minutes).
   (v0.3.23) **Admission hold.** A check on a key with no stored decision
   (`prior_grant_pending_recheck`, `pending` or `deferred`) that has been due
   for 2 minutes plus a per-Mac random offset of up to 15 minutes (to spread
   holds across Macs that re-key together) while the Mac is not idle MUST run
   under an admission hold, and MUST NOT otherwise hold admission (a
   re-measurement of a stored decision keeps waiting for an idle window, and
   an idle Mac runs the check without a hold). Under the hold heartbeats and
   capacity updates report the provider busy with no free slot, so routing
   sends new requests elsewhere. (v0.3.39) A buyer request that still
   arrives (a direct HTTP request, a relay request, or one a coordinator
   that still counts its own forwarded requests routes meanwhile) MUST be
   admitted and MUST NOT be refused because of the hold, with
   `continuous_batching_stream_backpressure`, `error_queue_full` or any other
   status. A buyer that finds a free inference permit before the probe queues
   is served at once; otherwise it waits behind the check's exclusive probe
   residency (below) and is served when that residency is released. It MUST
   NOT end the hold by arriving. The drain waits only for work admitted before
   the hold; a buyer admitted during the hold is not drained. (v0.3.39) Time
   the probe spends queued behind a buyer holding a permit is not check time:
   it MUST NOT consume the check bound or count as a check-bound yield, and
   its total per hold is bounded by the hold's drain bound, past which the
   step is cancelled and the hold ends as a drain timeout
   (`reason=residency_wait_bound`). The hold MUST yield
   (`reason=buyer_wait_bound`) once the longest-waiting buyer has waited
   `selfCheckBuyerWaitYieldSeconds` (20 s) behind that residency, held or
   queued ahead of the buyer. Only buyer requests count, from no earlier than
   the probe's claim: a buyer queued behind ordinary work and other users of
   the inference gate (compute-score jobs, KV seed) MUST NOT end the hold. The
   bound is about twice the
   ~11 s hold measured on CLI 1.8.281, so a short check completes and the
   buyer sees only added time to first token, while a longer check yields
   and the buyer is served after its cancelled step retires. The bound stays
   below the 30 s default scheduler queue wait, whose clock starts only once
   the buyer holds an inference permit, so the wait never times the buyer
   out. A cancelled step is deferred and never becomes a measurement; a step
   that completes beside a waiting buyer counts, because the buyer never
   overlaps probe residency. Each wait decision is logged
   (`action=hold_buyer_waiting wait_s=... decision=wait|yield`). Local use
   (SPEC-001-R011) stays declined for the hold.
   The provider MUST let every in-flight
   request finish and MUST NOT cancel or drop one; if they have not finished
   within the drain bound (the configured drain timeout, doubled after each
   consecutive drain timeout up to 4x) the hold ends without a check. The
   check then runs for at most 5 minutes initially, doubled after each
   consecutive check-bound yield up to 20 minutes. Completed exactness probes
   and completed serial/batch throughput pairs persist, so an unfinished width resumes
   without repeating completed work. Cancelled or incomplete inference results
   MUST NOT become measurements or grant decisions. At the bound the check
   is cancelled and yields to the first buyer request; the ladder resumes at
   the next idle window or hold. Cancellation or a logical task return alone
   MUST NOT reopen residency admission: exclusive probe ownership covers both
   serial and CB probe work until all native work has retired and temporary
   row/KV state has been released. Buyers, including their prompt preparation,
   MUST NOT overlap that residency. Cleanup MUST complete independently of the
   cancelled caller before the exclusive guard is released. If retirement or
   cleanup cannot be proved complete, the runtime MUST permanently keep
   admission closed rather than release the guard or resume serving on that
   resident model. This retirement rule applies to idle probes as well as
   admission-hold probes.
   Holds are at least 2 minutes apart, counted from the end of the previous
   one. The prior grant keeps serving until the check decides. A hold MUST
   NOT start under an operator pause, while the provider is draining,
   unavailable or degraded, or while a valid lifecycle (maintenance or
   startup) lease is held, and it ends as a yield the moment any of these
   appears or the self-check target changes (a model swap); a pause or drain
   keeps its own state when the hold ends. The hold is logged
   (`event=cb_self_check action=admission_hold_*`) and reported in
   `/v1/status` `continuous_batching.self_check_admission_hold` (active,
   started_at, expected_end_at, holds_total, last_outcome, last_ended_at,
   last_skip_reason, last_skipped_at); `active` is the admission state,
   whatever the scheduler's own free rows. Each width
   is journaled before any inference for it runs (its alone runs included),
   and a width whose journal write fails is not run: a step found unfinished
   on restart (the process died, e.g. a Metal OOM at a high k), including
   during a re-measurement of a kept grant, makes the decision use the widths
   that passed below it (`crashed_at_<k>` when none). (v0.3.75) A width's
   first crash bounds the ladder below it for 1 h, then the ladder may
   measure it once more; a repeat crash at exactly that width stores it
   with the key (the lowest banned width is kept), and neither it nor any
   wider count is measured again on that key. A crash at another width,
   a lower one included, is a new first crash there. A ladder that ends
   without a crash under a bound that let it try the first-crashed width
   clears that first crash. A key with no stored record takes the lowest
   width banned for the same model and hardware class under any other key
   (an older probe version, Metal library, kernel or macOS build) as a first
   crash, so a probe-version move keeps the ladder below it for 1 h and a
   repeat crash there bans it again. Self-check serial runs stop
   generating as soon as a request arrives.
   Until it decides, the provider serves one slot serially, except that a
   signed positive entry for the served model artifact is a provisional grant
   that keeps its configured count and batching (so an already-enabled model
   never drops on a new build).
Accepted limits (security review): a party able to block the policy or
revocation feed can keep a revoked tuple eligible, because an absent policy
revokes nothing (operator decision; a verified revocation is enforced); and
the near-tie rule is a heuristic, so contamination that lands on a row's own
top-two token without matching another row's token at that position is not
detected by it. The load-time isolation probe and the per-width checks bound
both. (v0.3.19) The tie rule now excuses only an exact tie, and the FR-CB2
row bound, not this check, is the structural guard against kernel-route
divergence; the check is defence in depth.

4. The served count MUST NOT exceed `verified_k`, including an owner pin
   (a pin may lower the count, never raise it past what was verified). The
   decision (`granted`, `no_net_gain`, `row_divergence_at_<k>`,
   `crashed_at_<k>`, `serial_baseline_unavailable`, `kept_prior_grant_*`,
   `single_row`, `probe_shape_unavailable`, `probe_shape_unmet_at_<k>`
   (v0.3.19),
   `prior_grant_pending_recheck`, or `pending`/`deferred`
   before one exists), served slots, `verified_k`, deferral count and the
   runtime identity it was measured on are reported in `/v1/status`
   `continuous_batching.self_check` and on heartbeats as `cb_self_check`
   (coordinator observability; routing still uses advertised slots and the
   pool concurrency ceiling).
5. Positive entries authorize nothing else, except the per-tuple
   `cached_turns_accepted` grant below. The emergency `continuous_batching:
   off` override still forces serial. **(v0.3.22)** A positive entry's
   optional `max_served_slots` only lowers: it is one more ladder bound
   (item 1) and caps every grant served for that model artifact, scoped to
   the entry's hardware class from v0.3.70; from v0.3.73 it never caps a
   Mac of another hardware class (FR-CB11 item 5).

**(v0.2.9)** An accepted-tuple entry MAY carry `cached_turns_accepted`
(boolean, default false; any non-boolean value MUST be rejected at
configuration load). **(v0.3.44)** It is only a provisional grant for
positive-`cached_prompt_tokens` batching (FR-CB4) until this Mac's self-check
runs leg (a) (item 7 below), and neither a positive entry nor the grant is
required: a granted self-check authorizes CB, and leg (a) authorizes cached
turns. The signed policy is revocation-only for both.

**(v0.3.44) Item 7: AC-26 leg (a) inside the self-check.** After a granted
decision, while the provider is idle, the self-check runs leg (a) once per
self-check key through the serving path: a keyed two-turn conversation (one
prompt of about 200 tokens, 16 greedy output tokens per turn) whose later
turn MUST resume the earlier turn's cache inside a CB row (positive
`cached_prompt_tokens`, no serial route) and MUST produce the same output as
the same turn sent cold under a new key. **(v0.3.74)** The cold turn ends a prefill
chunk at each position the warm row fed alone (turn 1's last prompt token on a
family that prefills it alone, else its first generated token, through the
warm `cached_prompt_tokens`), so both turns run the same forward shapes and
only the restored state can make them differ; both MUST report the same
prompt token count. **(v0.3.76)** Both turns run under the same cached-turns
admission, and a failure stored by an earlier probe revision stays in force
until leg (a) runs once more on that key. Both keys are coordinator-invisible
(no receipt, usage or billing) and purged afterwards. The result is stored
with the decision and applied at every load of that key. Passed: cached turns
resume in the batch. Failed: they re-prefill cold inside the batch (FR-CB4).
Legs (b) and (c) are inherited by backend family from the granted proof
(below). The kill switch `continuous_batching_cached_turns: false`, the
emergency `continuous_batching: off` and exact revocation are unchanged.

**(v0.3.40) Same-architecture variant.** An entry MAY record
`cached_turns_accepted: true` on another entry's AC-26 proof (the donor) when
all of these hold:

1. The donor's signed entry records `cached_turns_accepted: true` after its
   own AC-26 proof.
2. Both artifacts have the same backend family (the `config.json`
   `model_type`). The CB policy source names it as `backend_family` on both
   entries, and the variant names the donor's `model_key` as
   `cached_turns_donor`. Both fields are source-only and are not part of the
   signed entry.
3. The entry equals the donor on every field except `model_id`,
   `model_key`, `model_sha256`, `tokenizer_sha256`, `chat_template_sha256`,
   `cached_turns_accepted` and `provenance`. The metallib and kernel are
   therefore the donor's runtime revision.
4. The entry's own attach proof (`paged_kv_decision=attached`,
   `local_proof_result=passed`) and scheduler leftovers (isolation, replay,
   drain, parity) passed on the binary its provenance binds.
5. AC-26 leg (a) passed on that binary for the entry. Tokenizer and template
   are the fields allowed to differ, and they set the snapshot boundary.
   Legs (b) and (c) come from the donor.

The entry's `provenance.evidence_id` MUST cite its own AC-26 leg (a)
evidence (an `ac26` token). Until that proof passes, the entry stays
`cached_turns_accepted: false` (or omits it): leg (a) runs with that signed
entry loaded. Catalog generation refuses a `true` entry that names no
`backend_family`, whose evidence id cites no AC-26 evidence, or whose
`cached_turns_donor` is not a donor meeting items 1-3. It never refuses a
`false` entry; `catalog-activate.sh status` reports one whose family is
granted.

**(v0.3.18)** The stored self-check result MUST be keyed by the
row-isolation policy and the device's decode and verify forward bounds, so
a decision measured under other routing re-runs. A grant from before the
change carries the Mac through the re-run. The check MAY probe widths above
the FR-CB2 decode row bound (v0.3.17 bounds it only by the scheduler rows,
the owner pin and the queue limit); the scheduler splits those decode
forwards into forwards of at most the bound, so the check measures and
grants the split execution that serves.

**(v0.3.19) Exactness probe.** Before its throughput passes, each width k
from 2 runs an exactness probe through the production scheduler:

1. Shape. k rows of fixed greedy prompts cut to exact token lengths. The
   rows repeat four kinds: short (about 160 tokens), long (past the route
   boundary B), crossing (starting below B and crossing it mid-completion)
   and mid (B/4). B is the smallest key length at which a GQA decode row
   takes the two-pass vector attention kernel in the FR-CB2 route table:
   1024 on Max/Ultra-class GPUs, 4096 on the others. Where B is above 1024,
   long and crossing rows after the first of each become short or mid rows,
   so small Macs stay within their pool. Every k has rows on both sides of B
   and, from k = 3, a crossing row, and no two rows share a length. The
   16384-key partition boundary is not crossed: the `qmv`/`qmm` switch
   depends on the row count, per-row attention already gives each row its
   own route (Studio, with the row bound: 256/256 bitwise at 300-16,380
   keys), and a 16k prompt per row is more prefill and KV than an 8 GB Mac
   holds at its row count. **(v0.3.71)** The shape fits the served context
   C (the scheduler's per-request cap on prompt plus completion budget)
   without losing a row on either side of the boundary. A decode or verify
   step of a served row reads at most C − 1 keys, so when C ≤ B no served
   row takes the two-pass kernel: the probe then uses B = 1024 (the
   smallest boundary of the route table) and keeps every other rule. When
   C > B and the first long row does not fit C with its completion, that row
   is shortened to C minus the completion length, provided it still starts
   at or past B, so its whole decode stays past B; otherwise the shape does
   not fit (item 4). A context that holds the full shape keeps it unchanged.
2. Cohort. The k rows are one cohort, identified by an id the self-check
   assigns. No row is admitted until all k are queued, and none beside a
   buyer row. A cohort still being submitted never holds up rows queued
   behind it. No cohort row decodes while another row of its cohort is
   still waiting or prefilling. The hold lasts only while a row reaches
   prefill or decode or a prefill chunk runs, so a pool-capacity bounce
   lets decode run. All k therefore decode in the same forwards, split by
   the FR-CB2 decode row bound as served. Each row counts the decode tokens
   it generated in scheduler decode steps that decoded its whole cohort and
   no other row, i.e. over the forwards the FR-CB2 split makes of the
   cohort, which is how a grant of k rows decodes when it serves. Each row
   generates max(48, R + 1) tokens, where R = max(16, serve window), the
   window counted up to 4096, is the decode tokens every row MUST reach at
   full cohort width.
3. Comparison. Every row is compared with the same prompt run alone on the
   same paged engine, under the item 2 rule with an exact-tie tolerance of
   1/1024 logit. Under the row bound, batched and lone rows are
   bit-identical (Studio, 256/256), so any flip means the logits differ. The
   flips the old 1.0-logit rule accepted sat at 0.125, one bfloat16 step at
   logits of 16-32. 1/1024 is below one bfloat16 step at any logit of
   magnitude 0.25 or more. Excused ties are counted (`near_tie_rows`).
   (v0.3.56) On the FR-CB9 `stock_order` route a width of two rows is
   compared with the lone runs exactly as above, because the two-row kernel
   is exact against the lone row. A width of three or more rows compares
   each row, in the exactness probe and in the throughput passes, with its
   prompt's same-order reference instead: the prompt submitted three times
   as one cohort (item 2) through the same scheduler entry point and at the
   same completion length, row 0's tokens taken. The three rows decode in the
   same batch-kernel forwards and MUST be identical; if they differ the width
   fails as a row divergence on its own. A row that equals its lone run
   exactly also passes, because the FR-CB2 decode row bound can leave it in a
   forward of one or two rows. Every other row is judged against the
   same-order reference under the same tie rule, tolerance and leak rule.
   Each row MUST equal its lone run or its same-order reference for its
   whole run, so on this route, from three rows, the throughput passes also
   run as cohorts (item 2), and a row's forward size, and so its kernel
   order, MUST NOT change during a judged run. Within a cohort run whose
   every decode step held the whole cohort and no other row, it cannot: the
   rows are the same in every step, their order in a step is admission
   order, the FR-CB2 split is positional by a fixed row bound (bound 5 and
   width 7 always give forwards of 5 and 2, rows 6 and 7 always in the
   two-row forward), and self-check rows carry no stop tokens, so every row
   ends at its full length in the same step. The cohort hold can release
   early (a paged-KV pool bounce while later rows wait), and then early rows
   decode some steps in narrower forwards: the order can change mid-run. So
   a probe, same-order reference or throughput run on this route from three
   rows is judged only if every row's decode tokens at full cohort width
   equal its tokens after the first; otherwise, checked before any row is
   compared, it has no correctness result either way (neither a divergence
   nor a pass), the pass is not stored, and the width is a shape not met
   (item 4). Same-order references are stored with the SHA-256 of their
   prompt and reused only for that prompt at that completion length, like
   lone outputs. A same-order reference holds three copies of its prompt in
   the pool at once, so on this route the reference bound is the widest
   width k, at most the item 4 shape bound, for which three copies of each
   of the first k probe prompts fit the pool together (widths 1 and 2 need
   no reference, so the bound is at least 2 when the shape bound is). When
   it is below the shape bound, the process measures nothing on this route
   and holds no admission for the check: it records the
   `stock_order_reference_unfit` fallback (FR-CB9) and keeps serving what it
   serves, so an unfit reference never lowers a grant, never records a
   one-row verdict and never runs a reference that cannot fit. The next
   start measures on `row_invariant`. The grant bound (item 4) is
   unchanged. The row-invariant route is unchanged.
4. Fail closed. A width is probed only if all k rows fit the scheduler's
   per-request cap and, together, its paged-KV pool (each row's prompt,
   completion and decode headroom rounded up to whole blocks). The ladder
   stops at the widest k that fits (`probe_shape_unavailable` when two rows
   do not; that decision re-runs once the bound reaches 2). Like the
   scheduler rows, this shape bound and the queue limit also cap every
   grant the Mac serves, stored, prior or provisional, so a smaller pool,
   context or queue never keeps a wider grant. A conformant width whose
   rows did not all reach R tokens at full cohort width, whose rows were
   not all admitted within the queue wait, or whose prompts cannot be cut
   to their lengths, ends the ladder with no correctness result, unless a
   buyer request was in flight or started during the step (then it is a
   yield). The decision then uses the widths verified below it
   (`probe_shape_unmet_at_<k>` when none), lowers a wider prior grant to
   them, and the full ladder is re-measured after 1 h. A row divergence is
   a correctness result even when the cohort shape was not met: the rows
   differed from their lone runs in the served path at a width at most k
   (on the `stock_order` route from three rows, item 3 checks the shape
   first and a run that may mix orders is not compared).
   With no width verified yet, a divergence, a crashed step or an unmet
   shape is the result even before a serial baseline exists, so it never
   reads as `serial_baseline_unavailable`, which keeps a prior grant.
5. Key. The stored key carries the probe version and the route boundary
   (`cb-probe-v4/route<B>`, one version for every family since v0.3.75,
   with B as item 1 chose it for the served
   context, v0.3.71). With the decode window already in the key, they fix
   the probe prompts and completion length (a shortened first long row also
   follows the served context). Each stored lone
   output is also bound to the SHA-256 of its prompt and reused only for
   that prompt at that completion length; the store file is read only when
   no other user can read or write it. A result measured by an older probe
   re-runs, and its grant carries the Mac through the re-run under the
   item 2 continuation rule, within item 4's shape bound. (v0.3.56) On the
   FR-CB9 `stock_order` route the key also ends in `+small_m_stock_order`, so
   no result measured on the row-invariant route qualifies a stock order
   process; every row-invariant key is unchanged. (v0.3.61) A FR-CB9
   `mixed` process measures and stores under its process route's key
   (`+small_m_stock_order`); it runs no self-check on `row_invariant`.

### FR-CB11 - Entry 110 capacity mapping (SPEC-038-R011)

The scheduler's maximum active decode rows MUST equal the effective Entry 110
concurrency after the bounds below apply to the persisted
`max_concurrency_override` for the detected hardware class; it MUST NOT
synthesize new tiers or advertise capacity above it. The three quantities -
advertised slots, active batch rows, and waiting-queue depth - MUST remain
distinct: `slots_total` equals the validated, bounded Entry 110 concurrency,
active accepted/runnable work MUST be `<= slots_total`, and queued work MUST
NOT inflate `slots_total`. `slots_free` MUST be derived from validated active
capacity minus active accepted/runnable work. Internal prompt-batch,
decode-batch, microbatch, paged-engine, and queue limits MAY differ but MUST
NOT change `slots_total`.

**(v0.3.15)** The Entry 110 concurrency is resolved by the provider itself
(SPEC-023-R009, automatic application):

1. An owner-pinned `max_concurrency_override` (config with
   `max_concurrency_source: owner`, `MACPROVIDER_MAX_CONCURRENCY_OVERRIDE`, or
   `--max-batch`) retains its configured intent, but MUST NOT be served above
   the physical-memory bound in item 6, the signed ceiling in item 5, or the
   self-check's `verified_k` (FR-CB10 item 4); the FR-CB10
   self-check otherwise only turns batching on or off. A config value without `max_concurrency_source`,
   or with `autotune`, is autotune-derived.
2. Otherwise, with a draft model configured or the emergency off set, the
   count MUST be 1 (FR-CB12).
3. Otherwise the scheduler is built with the SPEC-023-R009 / SPEC-023-R018
   planned row count for this Mac as its row capacity: the larger of the
   full-context `memory_fit_cap` at the served context (or the chip/RAM tier
   constant when that fit is unknown) and the paged-reservation fit (one row
   at the served context plus `N − 1` rows at 4,000 tokens, with Inkling CB
   priced at full history across every visit), so the paged plan only raises
   and never serves fewer rows than the full-context fit (v0.3.75: no
   per-chip row cap; on Apple M1/M2 the FR-CB2 per-forward row bound splits
   wider decode into forwards, and the self-check measures each width); at
   most a positive signed
   `max_served_slots` (item 5); and at most `max_concurrency_override_limit`
   (32). A rollout-off revocation withholds one row only when the loaded model
   SHA-256, Metal library SHA-256, and paged-KV kernel identifier all match
   the revocation (a missing digest does not withhold). A 1-row result keeps
   the served context, except an Inkling continuous-batching row whose honest
   full-history cost exceeds the KV budget, which serves the largest context
   fitting two paged-reservation rows (or one honest row when two do not, or
   when withheld, emergency-off, or capped at 1). Multi-row admission reserves
   `prompt + decodeHeadroomTokens` against a serve paged-KV pool sized to cover
   the planned rows (`context + (rows − 1) × min(context, 4000)`, maxed across
   warm-switch targets) unless the operator explicitly pins `maxPhysicalBlocks`,
   and resolves mid-decode or reattached-row extension contention by suspending
   and (on deadlock) deterministically preempting with prefix recompute (FR-CB17). `slots_total` starts at 1 (or the
   provisional grant's configured count) and becomes the FR-CB10 self-check's
   k, applied live: the serial-path gate and the advertised capacity change;
   the scheduler is not rebuilt, and the relay admits at most `slots_total`
   requests; the scheduler admits at most `slots_total` buyer rows (relay
   or direct HTTP) through its own bounded queue, retained-token budget,
   caller-bounded wait and cancellation (FR-CB1), so batched buyer rows never
   exceed the verified count. Self-check rows may use every scheduler row, and a buyer
   row is not admitted beside self-check rows (the self-check yields to the
   buyer after native retirement). Serial-routed buyer requests (features
   the batch cannot represent) use the same runtime admission guard as CB
   preparation and inference, sized to `slots_total`. Serving limits change
   in place, and each step of a live change
   re-checks the swap generation so a stale result never resizes a gate or
   caps a swapped-in scheduler. An owner-pinned provider with a signed
   positive entry also keeps its pin while its self-check runs; an
   older-runtime grant is never widened by a pin before re-verification. A capacity change is published at once. A
   stored self-check result for the loaded tuple applies at startup before
   the first advertisement, clamped to the rows after the startup memory
   bound; a provisional grant never exceeds a computable memory fit. On a warm
   swap or adoption, an owner-pinned provider keeps its pin (bounded by the
   target model's signed ceiling, physical memory bound, and full-context
   memory bound), while an autotune-derived provider uses the target model's
   planned row count and paged-context rule; served capacity stays at the
   owner pin or one slot until the new model's stored result, prior grant or
   self-check applies.
4. A tuple that cannot batch at all (no attached engine, revoked) serves 1.
5. **(v0.3.22)** When the verified signed policy carries `max_served_slots`
   on a positive entry for the served model (by catalog key before load, by
   model SHA-256 once loaded; the lowest value when several entries carry
   one), no count above it is built, measured or served. **(v0.3.70,
   v0.3.73)** The ceiling is hardware-scoped: only positive entries for the
   served model that carry this Mac's `hardware_class`
   (`apple-silicon:<chip>:ram-<N>gb`, as the runtime tuple records it) decide
   it (none of them carrying one means no ceiling). Entries for other hardware
   never cap this Mac. When no positive entry for the served model carries
   this Mac's hardware class, or the hardware class is unknown, there is no
   policy ceiling: the FR-CB10 self-check and the memory fit bound the rows.
   It caps the scheduler
   rows and the initial count at startup, an owner pin (the pin itself is kept,
   so a warm swap to another model applies that model's ceiling), the FR-CB10
   ladder bound, every stored, prior or provisional grant, and, on a warm
   swap or adoption, the rebuilt scheduler rows and the count served before
   its self-check applies. It never raises
   a count above another bound, and it does not apply while the policy is not
   verified (an unverified policy revokes nothing and bounds nothing). A
   bound that grows when the ceiling is raised or removed re-runs the ladder
   (FR-CB10 item 1). An entry without it changes nothing.

6. **(v0.3.33)** On a Mac with positive physical RAM at most 8 GiB, no
   scheduler or serving gate may be built or resized above three rows. The
   count MUST remain within `1...max_concurrency_override_limit`; any tighter
   memory-fit, signed-policy, or verified-grant bound otherwise applicable to
   that serving path still applies.
   This bound covers owner-pinned, autotune-derived, default, provisional,
   stored and prior grants at initialization, warm swap, adoption and rebuild;
   an owner pin's original intent is retained but cannot bypass it. Unknown
   physical RAM (zero) and RAM above 8 GiB add no tier-specific cap. A readable
   uncatalogued model MAY supply a memory-fit recommendation only when its
   config and positive, representable actual artifact bytes come from the
   verified loaded artifact binding; missing or unbound artifact information
   MUST NOT manufacture a fit from a catalog fallback.

Loopback runtimes (SPEC-046) and autotune children keep their configured count
subject to item 6. The coordinator's `pool.max_concurrency_ceiling` still
clamps routed slots.

### FR-CB12 - SPEC-028 classic-draft mutual exclusion (SPEC-038-R012)

Classic target-plus-external-draft speculative decoding (SPEC-028) MUST remain
single-slot and mutually exclusive with continuous batching in this release. A draft-enabled provider MUST keep
`effective_max_batch = 1` and the existing `draft_model_capacity_shortfall`
preflight failure for an explicit `max_concurrency_override > 1`; continuous
batching MUST NOT be engaged for draft-enabled requests. Combined speculative
continuous batching is deferred to a future research memo and SPEC; it MUST
NOT be silently enabled and MUST NOT be included in any advertised throughput
multiplier (FR-CB14). These constraints do not govern SPEC-048 `native_mtp`,
which carries no external draft model and is admitted only through FR-CB18.

### FR-CB13 - warm-swap drain and model-snapshot binding (SPEC-038-R013)

Waiting-queue work has exactly two normative states, and no request may exist
in between:

- **Pre-admission queued** - not yet bound to a served snapshot. It has made
  no receipt or settlement attempt and MUST make none. At warm-swap drain
  start it MAY be rejected without side effect.
- **Accepted** - bound to a served snapshot. It MUST capture its served
  snapshot (model artifact, model hash, weights generation) at the instant of
  acceptance, and from that instant is subject to the drain guarantees below.

The transition from pre-admission to accepted is the single point of snapshot
capture; a scheduler delay MUST NOT permit executing an accepted request
against later warm-swapped weights while retaining the old hash, and
pre-admission work MUST NOT be assigned a snapshot retroactively.

Warm-swap drain MUST include active prompt rows, active decode rows, accepted
queued requests, block-table lifecycle cleanup, cache commits, and terminal
receipt work; once draining begins, new admission MUST be rejected and every
request bound to the old served snapshot MUST finish or be cancelled before
weights are replaced, subject to a drain timeout that cancels or fails the
remainder. No decode row may survive across model generations. The IMPL MUST
choose explicitly between (a) binding accepted queued work to the resident
generation and draining it, and (b) rejecting queued work at drain start; the
receipt's model hash MUST always match the weight snapshot that served the
request. **Operator disable-while-serving** (flipping the flag off on a live
provider) MUST drain in-flight batched work through this same drain machinery —
new admission rejected, active rows finished or cancelled under the bounded
drain timeout — before the provider reverts to the serial path; it MUST NOT
drop in-flight rows abruptly.

Relay/HTTP reconnect and retry MUST be idempotent. A reconnect or retry of a
request that is already queued, in prefill, in decode, or draining MUST NOT
produce duplicate accepted work, a duplicate terminal result, or a duplicate
settlement receipt; the scheduler MUST either reattach to the existing request
or reject the duplicate, deterministically, at every lifecycle state.

### FR-CB14 - throughput-replication gate MSB-01..05 (SPEC-038-R014)

No throughput multiplier or aggregate-TG claim may be advertised, persisted as
a capacity signal, or used in OPoI/drift comparison unless it was measured on
real macprovider catalog models per the RESEARCH_232 Part 3 measurement
contract. Every advertised vendor/maintainer multiplier is an unreplicated
hypothesis and MUST NOT be shipped as a macprovider number. Aggregate
throughput MUST be computed as total decoded tokens over the common wall-clock
interval, never as a sum of per-request elapsed durations. OPoI/drift MUST NOT
compare batched aggregate TG against a single-stream per-stream baseline;
per-stream and aggregate throughput MUST be reported as distinct values. The
Gate A2 performance thresholds (MSB-02 > 1.5x MSB-01, MSB-03 > 1.2x MSB-01
or the v0.3.52 per-row prefill bar below, at least one Entry 110 multi-slot tier > 1.3x aggregate TG, within the memory
bound) are the promotion thresholds; failing them triggers profiling or pivot,
not a shipped number.

**(v0.3.37) MSB-03 aggregate.** MSB-03 mixes prompt lengths, so its rows reach
decode at different times and the decode interval of one row overlaps other
rows' prefill. Its aggregate gate MUST therefore be end-to-end: total decoded
tokens over the batched makespan, from the earliest request arrival to the
latest row's last token, divided by the same quantity for the same requests
served one after another on the production serial path, whose makespan is the
one wall-clock interval from the first serial request's start to the last
one's last token. The gate passes above 1.2x. The decode-interval aggregate
(earliest first token to latest last token) MUST still be reported for MSB-03,
as a non-gating field. The short-request gate is unchanged: the shortest
prompt's batched TTFT p95 MUST be at most 2x its serial TTFT p95. Equal-length
scenarios (MSB-02, MSB-04) keep the decode-interval aggregate and their gates.

**(v0.3.52) MSB-03 on a per-row prefill backend (Related: #2331).** Where a
backend's prefill group runs one forward per row (its flattened-token cap is
below the group's tokens, FR-CB2 v0.3.49), the summed prefill time P is the
same served serially or batched, and batching shortens only decode. The
makespan ratio is then at most `(P + D_serial) / (P + D_batched)`, with
D_serial the back-to-back serial decode time and D_batched the same tokens at
the batched aggregate decode rate. For such a backend MSB-03 passes when the
short-request TTFT gate passes (unchanged) and the makespan ratio is above
1.0x serial; the measured ratio is recorded per release. A backend that shares
the prefill forward across rows keeps the above-1.2x bar. Measured on
GLM-5.3-Flash (`glm5_next` pagedMLA, 8-token cap), M3 Ultra, `--runs 3
--decode-tokens 128`: serial makespan aggregate 18.72 tok/s (512 decoded
tokens in 27.35 s); same-window serial first-token times of 1.55 s (512-token
prompt), 3.06 s (1024) and 6.01 s (2048) put prefill at 330 to 341 tok/s, so P
is about 15.1 s for the 5120 prompt tokens and D_serial about 12.2 s;
equal-length four-row cells in the same window decode at 69.6 tok/s
(1024-token prompts) and 64.9 tok/s (2048), so D_batched is 7.4 to 7.9 s and
the ceiling 1.19x to 1.22x. Batched makespan measured 1.18x and 1.19x, at the
lower edge of that ceiling. Reaching 1.2x would need the mixed-length batch to
decode at 66.6 tok/s or more; the measured residual is about 65 tok/s (the
2048-token rate), so scheduling has no room left, and only a backend that
shares the prefill forward across rows moves it.

**DeepSeek V4 campaign gate (Related: #2111).** For the
`TensorFold/DeepSeek-V4-Flash-0731-MXFP4-MLX` artifact on the M3 Ultra
256 GB Studio, four-row CB aggregate decode output tokens/s MUST be at least
1.8x production serial output tokens/s measured from the same build in the
same window. Use the existing `msb-throughput` scheduler path, greedy,
1024-token prompts, `--decode-tokens 256`, one untimed warmup and the median
of three timed runs. Require exact 256-token serial/CB parity at 1, 2, 4 and
8 rows. MSB-02 MUST remain strictly above 1.5x serial and the MSB-04 two-row
cell strictly above 1.3x; a faster eight-row cell cannot substitute for the
four-row gate. A changed decode path requires fresh same-build serial and
CB controls. The 67.44 tokens/s mlx-vlm result is informative only.

Provenance: the supervisor amended this ratio gate to >=1.8x on 2026-10-30,
accepting the measured 1.8722x qmv gain under HARD RULE 11. The original
2.0x campaign target was adopted on 2026-10-27 after
reviewing the campaign's gate-provenance and ranked batched-decode research.
It preserves FR-CB14's promotion floors and adds the campaign's stricter
four-row requirement. The external reference was one mlx-vlm 0.7.10 run;
using our own simultaneous-build control avoids treating that runtime's
absolute number or an older fork's serial speed as this build's pass line.

**MoE throughput risk (gating expectation-setter).** On the live 128-expert /
8-active MoE (`Qwen3-Coder-30B-A3B`), a batch of 2-4 rows routes to largely
**disjoint** experts, so per-step weight-load amortization - the main source of
dense batching's uplift - is **weak**. Aggregate-TG on this MoE may therefore
**trail the dense uplift** and could fall **below the MSB-04 floor**. MSB-04 is
the **gating expectation-setter** for the MoE tuple: it MUST be measured on the
live MoE model (not extrapolated from dense MSB-02/03), and a MoE tuple that
fails MSB-04 does not ship a throughput number and remains unsupported for
batching (FR-CB16, AC-23). This is a real risk to quantify, not a promise of
dense-equivalent MoE speedup.

### FR-CB15 - real-hardware enable gate (SPEC-038-R015)

Continuous batching is a runtime feature; a green audit, CI, or unit-test pass
is not its enable gate. Before the flag may serve real traffic on a given
hardware/model/quantization/KV-mode/runtime-revision tuple, the operator MUST
complete a real-Mac exercise on that tuple demonstrating, at minimum:

- aggregate-TG measurement meeting the FR-CB14 / Gate A2 thresholds for that
  Entry 110 tier;
- per-request usage-correctness under the shared forward (per-request
  `prompt_tokens` / `output_tokens` / `cached_prompt_tokens` and receipt
  fields correct, zero cross-request attribution failure) - FR-CB6 exercised
  on real hardware, not only in unit fixtures;
- no cross-request state leak, no Metal command-buffer regression, peak RSS
  within the defined bound, warm-swap/receipt/model-hash parity (FR-CB13), and
  `SPEC-039` paged-engine support for the tuple.

**(v0.3.15)** Activation is no longer gated on this per-tuple campaign: each
Mac's FR-CB10 on-device self-check (row isolation at every granted k, measured
aggregate gain over serial) is the activation gate, and the signed policy only
revokes. The campaign above remains the evidence standard for release review
and for Gate A5 promotion below. Before v0.3.15: absent this evidence the flag
MUST remain off for real traffic. This mirrors
the Entry-199 lesson: a dormant, default-off feature with green gates is not a
production-enabled feature. The step-by-step enable-gate procedure for
operators is captured in a provider runbook (forward reference:
`docs/runbooks/continuous-batching-enable-gate.md`, authored with the IMPL PR),
analogous to the SPEC-037 KVS graduation runbook.

Promotion of the continuous-batching implementation to release-quality default
eligibility for a reviewed future package (as distinct from an operator-enabled
canary above) additionally requires the Gate A5 production-economics conditions
(§8) to hold on measured evidence:
`sku-econ` green, material sustained provider upside (not a short burst),
acceptable tail latency and rejection rate, and a predeclared focal row-zero
OPoI false-positive rate below 5%. Companion rows are membership/audit evidence,
not observations in this metric. All-row promotion requires separate per-row
evidence and is outside Gate A5.

The OPoI input MUST use the closed, strictly typed Gate A5 schema. It MUST bind
one campaign/provider/run, exact hardware/model/quantization/KV-mode/runtime-
revision/binary tuple, packaged artifact and runtime-bundle digests, canonical
evaluator and challenge-bank revisions, and raw source artifact/event digests.
Before the window, a signer MUST sign a canonical versioned PLAN envelope
binding schema/version, campaign/provider/run, exact tuple, artifact/runtime
digests, evaluator/challenge-bank revisions, window, maximum gap, sampling
design, a closed canonical candidate-frame manifest, and the complete scheduled
manifest. Each frame entry binds challenge ID, workload stratum, and challenge-
payload digest; duplicate identities and undeclared strata fail. The counter
MUST recompute SHA-256 ranking without replacement from the full frame, signed
seed, and frame revision and require scheduled focal challenges to equal the
derived selection. Arm order MUST derive from seed/stratum plus the within-
stratum ordinal and be balanced within every stratum (difference at most one).
Reviewer-controlled seed custody and commitment before plan signing is an
external manual control, not something the counter establishes. Completed evidence MUST reproduce
that exact plan byte-for-byte. A separate reviewer principal MUST sign a
commitment receipt binding its SHA-256 and a time before `window.start`; the
receipt requires reviewer-controlled append-only retention. Pair, request,
challenge-issuance, and event identities for both measured arms and every
companion MUST be predeclared; canonical event digests are post-collection
evidence. Missing, extra, duplicate, replayed, or unscheduled observations fail
closed. The raw-event identity set MUST exactly equal the predeclared event set,
with every identity occurring exactly once. The window MUST be positive and no
longer than 3,600 seconds; the declared positive pair gap MUST be no greater
than 60 seconds. There MUST be between 60 and 4,096 scheduled pairs and at
least 60 eligible pairs. Each arm MUST occur within the declared pair gap of
its signed scheduled time.

The counter MUST read a bounded raw source-capture bundle and recompute its exact
file digest. Every event has one immutable closed capture with a unique stable
locator, actual bounded challenge payload and response transcript with digests,
a closed evaluator output (`pass` or `fail`) and evaluator revisions, runtime
mode/forward/membership, artifact/runtime/campaign provenance, identities, and
observed time. The counter derives normalized `opoi_pass` solely from that
closed evaluator output and requires completed evidence to equal it;
duplicate normalized assertions are not a source of truth. Each eligible
observation is one recorded focal row-zero batching attempt paired with
an explicit serial control for the same signed binding and challenge issuance.
The batching evidence MUST identify one globally unique measured shared forward
with a complete membership record of the declared row count, distinct event/
request identities and row indexes, the measured row, and at least one explicit
predeclared companion. Companion source events MUST carry the identical full
membership record while `execution.row_index` equals their own scheduled row and
their own member entry matches. The
control evidence MUST identify serial execution with one row and no shared-
forward ID. Both UTC timestamps MUST fall in the declared half-open window and
within the declared gap. Observations MUST follow the predeclared strict arm
order: `batch_then_serial` means batch time is earlier than serial time, and
`serial_then_batch` means serial time is earlier than batch time; equality
fails. Every companion event MUST bind the plan campaign, tuple, artifact,
evaluator, pair and challenge issuance, its own scheduled challenge, workload,
request and event identities, the `batch_companion` arm, a closed evaluator
output, and the identical complete batch membership record. Derived companion
`opoi_pass` MUST NOT affect the paired numerator or denominator. The denominator
is all otherwise-valid focal row-zero pairs whose
serial control passes; the numerator is the subset whose batching attempt fails.
Batch fail plus serial fail and batch pass plus serial fail are inconclusive and
count in neither. Any invalid or inconclusive pair fails the measurement closed.

The comparison is strict (`numerator / denominator < 0.05`), so exactly 5%
fails. In addition, the one-sided exact Clopper-Pearson 95% upper confidence
bound MUST be below 5%. The counter MUST derive classification from paired
outcomes rather than accept a precomputed false-positive flag. It MUST reject
duplicate JSON keys, unknown object fields, Boolean versions, non-finite values,
completed file/stdin input above 4 MiB, raw-event bundles above 8 MiB, or over-
limit line, string, nesting, pair, or report sizes, and non-regular file inputs.
After collection, the independent reviewer MUST sign a closed source-review
object under a distinct namespace. It binds plan SHA-256, exact raw-bundle file
SHA-256, reviewer identity/role, review time, and an `approved` disposition.
Reviewer custody, review quality, append-only receipt timing, and seed commitment
are manual external trust assumptions. Counter success alone does not satisfy
Gate A5; final manual review MUST record those facts and the signed source review.
The evidence-custodian signature MUST cover the source-review object. The deterministic report MUST bind with SHA-256 the
canonical input, sampling manifest, counter source/revision, authenticated
detached signatures and reviewer trust file, and raw source artifact/event
digests. A success exit MUST occur only after create-only atomic durable output
completes; a broken output stream MUST be non-success.

Authenticity MUST use `/usr/bin/ssh-keygen` detached verification checked against
strict single-principal trust files for the plan author, independent reviewer,
and evidence custodian. The reviewer key signs both the pre-window receipt and
post-run source review under separate namespaces and its key/append-only store
remain reviewer-controlled. The exact key fingerprints MUST be recorded, and any
equality across the three roles MUST be rejected. Wildcards, options, multiple
principals, and ambiguous trust syntax are forbidden. Private signing material
MUST NOT reside in the repository or evidence bundle. This is offline evidence
for a manual
release-quality decision about the continuous-batching feature implementation.
It MUST NOT promote or demote a provider/model tier, mutate live configuration,
or feed admission, coordinator/provider routing, degrade/sanction, payout,
billing, receipts, settlement, or any other money/live-provider behavior.
SPEC-032 FR-PW2/FR-TD1 remains authoritative, and the OPoI observation remains
non-weight-binding. Failure keeps the feature in its experimental/default-off
release posture; it does not act on any provider or request.

### FR-CB16 - SPEC-039 boundary and MoE scheduler obligations (SPEC-038-R016)

This SPEC MUST maintain a clean boundary with `SPEC-039`: `SPEC-038` owns
admission, decode-step ordering, dynamic insert/remove, per-request
block-table lifecycle over the engine-issued handle, per-request accounting,
receipt bookkeeping, fallback, and serving telemetry; `SPEC-039` owns paged KV
storage, physical-block allocation, and paged-attention execution. The
scheduler MUST NOT duplicate `SPEC-039` kernel/storage requirements in this
spec or create an alternate engine authority path.

**Bounded no-output deadlock preemption (v0.3.68).** Under paged-pool pressure,
the scheduler applies admission back-pressure (FR-CB1), evicts idle non-leased
retained paged-KV entries from `ConversationCache` in LRU order before
suspending or failing, suspends any multi-row prefill, reattached cached-turn,
or decode row whose single-step block extension still hits `capacityExceeded`
until another row frees blocks, and — only when every active row is
simultaneously suspended — deterministically preempts a victim with no
buyer-visible output (`outputTokens.isEmpty`, newest prefill first, bounded by
`maxPreemptionsPerRow`), releases its blocks, resumes it at `minCapacity` when
blocks fit without blocking waiting requests, and recomputes its KV prefix via
prefill on resume (FR-CB17). If every deadlocked active row already has
buyer-visible output (or no-output candidates hit `maxPreemptionsPerRow`), the
newest row fails at once with `continuous_batching_pool_capacity_preempted`; an
unresolvable lone row fails request-locally (FR-CB5).

**MoE — scheduler obligation is per-row input isolation, not expert routing.**
The scheduler does **NOT** select or route experts; expert selection is
**model-internal** (the model's own router runs inside the shared forward). For
MoE models, including the live `Qwen3-Coder-30B-A3B`, the scheduler's
obligation is to feed **each row's correct current token** into the shared
`[B, 1]` forward so the model's router sees the correct per-row input, and to
keep the **per-row expert-affected outputs, load-balancing telemetry, and
terminal/cancel accounting request-isolated** under that shared forward.
Attention paging is orthogonal to MoE per the Phase-3 spike, but continuous
batching MUST NOT treat MoE as automatically supported until the batched
shared-forward path is exercised on the live MoE tuple, meets the MSB-04 floor
(FR-CB14), and is admitted by the SPEC-039 capability descriptor (FR-CB8,
FR-CB10, FR-CB15).

### FR-CB17 - paged-pool pressure: back-pressure, suspend, and bounded preemption (SPEC-038-R017)

Block-pool pressure under a shared paged pool MUST be handled by
**admission-time back-pressure, suspension on extension pressure, bounded
deterministic preemption on deadlock, and deterministic request-local failure
only when unresolvable (v0.3.68)**:

- **Admission-time back-pressure (FR-CB1).** A request MUST NOT be admitted
  unless the SPEC-039 engine can reserve the row's **initial footprint — prompt
  plus a configured decode headroom, not the full generation ceiling** — in the
  shared pool. Admission is gated by **pool availability**, not by Entry-110
  slot count alone (FR-CB11); when the pool cannot fund that initial footprint,
  the request is held in the bounded queue or rejected at the bound with the
  FR-CB1 client-visible backpressure signal. SPEC-039 FR-PKV2's stricter
  full-worst-case reservation applies **only to the batch-1 case** (reserving
  the whole single-sequence context there makes mid-decode exhaustion
  structurally impossible); a multi-row batch reserves only prompt-plus-headroom
  so omitted `max_tokens` never serializes CB.
- **(v0.3.36) MLX memory-limit back-pressure (FR-CB2).** Before it reserves
  blocks, admission MUST check MLX's active memory plus the new row's initial
  footprint at the model's KV bytes per token. It MUST also add the remaining
  initial footprint of rows still prefilling. When that total exceeds the
  FR-CB2 memory limit while another row is admitting, prefilling or decoding,
  the request MUST be held at the queue head under its FR-CB1 queue-wait
  bound. It MUST NOT be prefilled beside them. An idle scheduler admits the
  row, so a model that fits never loses continuous batching. Each deferral
  and idle admission is reason-coded (`memory_limit_deferred`,
  `memory_limit_idle_admitted`) and logged with the requested, active,
  pending and limit bytes. Unknown KV geometry counts as zero bytes per token.
- **(v0.3.68) Idle retained-cache reclamation, suspend, and bounded no-output
  preemption (FR-CB16).** On `capacityExceeded` during allocation or block
  extension, the scheduler MUST first evict idle (not currently leased or
  reattaching) retained paged-KV entries from `ConversationCache` in LRU order
  (`reason=paged_pool_pressure`) and retry before suspending, preempting, or
  failing. When an active multi-row decode, native-MTP, prefill, or reattached
  cached-turn row still hits `capacityExceeded` on single-step block extension,
  it MUST suspend (`extension_suspended`) while other active rows progress and
  free blocks (cleared on release, trim, retained discard, native scratch
  release, and transaction abort). If every active row is suspended
  simultaneously, the scheduler MUST prefer a victim with no buyer-visible
  output (`outputTokens.isEmpty`, newest active prefill row first, below
  `maxPreemptionsPerRow`), release its blocks, park it in `preemptedRows`
  (counted in `occupiedSlots` and `slotsFree`), resume it at `minCapacity` as
  soon as blocks fit without waiting for scheduler idle or blocking waiting
  requests that fit, and recompute its committed KV prefix via prefill on
  resume without duplicating emitted output. Because recompute rebuilds KV with
  prefill numerics and skips the serial last-token boundary, greedy output
  after a resume MAY differ from an uninterrupted decode. If every deadlocked
  active row already has buyer-visible output, or every no-output candidate
  exhausted `maxPreemptionsPerRow`, the scheduler MUST NOT park it; it MUST
  fail the newest active row at once with
  `continuous_batching_pool_capacity_preempted` and release its blocks so the
  remaining rows finish without hitting the gateway content-idle deadline.
- **Deterministic request-local failure (FR-CB5).** If a lone active row
  exceeds the entire pool on block extension after idle retained-cache
  reclamation, that **row alone** fails deterministically through the
  request-local terminal path (`continuous_batching_block_extension_failed`)
  and releases its blocks; healthy rows are undisturbed. This is not a
  whole-batch failure.

Both the admission-time and the mid-decode paths MUST be observable and
reason-coded, and MUST NOT emit a settlement receipt for output stitched across
a failed and a retried path (mirroring FR-CB9).

### FR-CB18 - native-MTP ragged verification extension (SPEC-038-R018)

SPEC-048 `native_mtp` MAY share a target verification forward across admitted
rows only through this extension. The scheduler MUST provide an explicit,
immutable mapping from every packed verification position to
`(request_id, row_generation, proposal_position)` and MUST scatter logits,
accepted tokens, cache writes, stop/cancel state, usage, and terminal state by
that mapping. It MUST NOT infer ownership from rectangular `[B, 1]` row order.
Rows may propose unequal lengths and may accept unequal prefixes; a row with
depth zero contributes no verification position and remains independently
runnable on its ordinary one-token target step under the same served snapshot.
(v0.3.61) In a FR-CB9 `mixed` process a shared verification forward holds
only `row_invariant` rows; a depth-zero native row's one-token step runs in a
`row_invariant` forward, never beside `stock_order` rows.

**(v0.3.36)** A native-MTP round's complete-window reservation MUST also fit
under the FR-CB2 MLX memory limit. MLX's active memory plus every outstanding
round reservation, this one included, MUST NOT exceed the limit. A refused depth steps down exactly as a refused
SPEC-048-R012 headroom reservation does. The refusal log names
`reason=mlx_memory_limit` with the MLX active and limit bytes.

The mapping MUST be produced by the scheduler as an engine-issued opaque
sequence handle plus `row_generation` and `proposal_position`; caller-supplied
request ids are diagnostic only and cannot authorize a scatter destination.
Before launching the backend forward, the engine MUST validate exact
cardinality among packed input positions, mapping records, and expected logit
rows; a bijection with complete coverage of every packed position; uniqueness
of every `(sequence_handle,row_generation,proposal_position)`; live-generation
ownership; proposal-position and tensor-shape bounds; and absence of missing,
duplicate, stale, or out-of-range records. After the forward, returned logit
row count and shape MUST match the validated mapping exactly. Any pre- or
post-forward validation failure atomically aborts the whole shared forward
before scatter, commit, buyer output, usage finalization, or counter mutation;
the scheduler restores every participating row's target KV, MTP/recurrent
state, block table, and reservation from the pre-forward checkpoint, then all
rows follow their bounded request-local failure path without using any returned
logits. Acceptance MUST inject missing, duplicate, stale,
cross-row, out-of-range, cardinality, and logit-shape faults and prove that none
can write another row's state or emit output.

Before each proposal round, the scheduler MUST atomically reserve the complete
worst-case verification window for every participating row: target KV/block
growth, MTP recurrent or auxiliary state, packed input/logit staging, and the
rollback checkpoint required by SPEC-039-R015. A partial reservation MUST NOT
launch a forward. When the complete window does not fit, the row first reduces
proposal depth, possibly to zero. If even its depth-zero target step cannot fit,
the row follows FR-CB17 request-local failure; another row's reservation MUST
NOT be consumed or corrupted. Once buyer-visible output begins, the selected
`native_mtp` path and served snapshot remain sticky even when its depth becomes
zero.

Admission remains the FR-CB1 bounded FCFS queue. Native-MTP work MUST NOT create
a second queue, skip an older compatible ready row, or reserve capacity while
waiting behind an older row. The active-row cap remains the validated Entry-110
value; this extension does not advertise eight slots unless Entry 110 has
separately validated eight for the exact hardware/runtime tuple.

Production evidence MUST exercise at least two simultaneous rows, at least half
of active rows at proposal depth `>= 1`, unequal proposal and accepted lengths,
rejection at every proposal position, dynamic row join/leave, depth reduction
to zero, cancel, and request-local capacity failure. Trace evidence MUST prove
one target backend forward contains verification positions from at least two
requests and that every output scatters to the mapped owner. A loop that invokes
one iterator or one target forward per request is serial multiplexing and does
not satisfy this requirement. The same tuple MUST pass FR-CB15 Gate A5; native
MTP does not create a weaker production gate.

### API-visible lifecycle outcomes (overlay for SPEC-038-R001/R006/R009/R013/R015)

The scheduler and its HTTP/relay integration MUST map every batched request to
exactly one API-visible terminal outcome. This overlay does not create new
requirement IDs; it binds existing admission, fallback, usage-isolation, and
snapshot-binding requirements to buyer-visible behavior:

| Lifecycle point | Required API-visible behavior | Settlement / receipt rule |
|---|---|---|
| Prompt leaves no room for one output token before admission | The batched output budget is the remaining context (`max_context_tokens - prompt_tokens`), an explicit `max_tokens` clamped to it, so prompt + budget never exceeds the served context; when no output token fits the provider rejects with HTTP 413 `context_length_exceeded` (`param: max_tokens`). On the coordinator relay it is `error_context_exceeded` (coordinator 413 `context_exceeds_capacity` on non-streaming and pre-commit streaming attempts; not retried, not failed over, not breaker-qualifying). The provider log line is `event=batching_rejected code=context_length_exceeded` with the prompt, output, and cap token counts. | Zero credit / zero debit (SPEC-005 X-1); receipt per SPEC-015 §7.6. |
| Queue full before admission | Reject through the existing client-visible backpressure/error surface; include bounded retry guidance (`Retry-After` or equivalent) when the gateway surface supports it. On direct HTTP that is `continuous_batching_stream_backpressure` with `Retry-After`; on the coordinator relay it is SPEC-001 FR-27 `error_queue_full` (re-route, else 503 with the gateway's `Retry-After`). No request state may be retained except non-receipt diagnostics. | Non-settling; no receipt. |
| Explicitly timed diagnostic queue wait expires before admission | Reject as queue timeout, not model failure. Production caller-bounded waiting does not expire on this diagnostic deadline. The response/log MUST distinguish timeout from scheduler crash and from unsupported tuple. On direct HTTP the code is `continuous_batching_queue_wait_timeout`; on the coordinator relay it is SPEC-001 FR-27 `error_queue_full`, and the provider log keeps the distinct code. | Non-settling; no receipt. |
| Unsupported tuple before admission | Strict mode fails preflight; explicit permissive/canary mode MAY serial-route with reason-coded telemetry. | Serial route settles only if the serial request succeeds; rejected path emits no receipt. |
| Duplicate stable request ID before acceptance | Deterministically attach to the existing queued request or reject as duplicate; MUST NOT create a second accepted unit of work. | At most one settling owner. |
| Duplicate stable request ID after acceptance | Deterministically reattach/replay the existing terminal result, or reject as non-settling replay when retention has rolled; MUST NOT duplicate inference or settlement. | At most one receipt. |
| Client cancellation before first buyer-visible token | Cancel at a bounded scheduler boundary and clean up any block-table reservation. | Non-settling unless the serial path's existing contract would already have settled before cancellation. |
| Client cancellation after buyer-visible output begins | Emit exactly one terminal cancellation/failure outcome through the existing stream envelope; do not continue emitting late tokens after terminal state. | No settlement receipt for an incomplete stitched output unless a later SPEC explicitly defines partial-output settlement. |
| Scheduler failure before any buyer-visible token/SSE/receipt/request-log terminal state | MAY retry serial under the same served snapshot with no carried batched cache state, or fail closed. | Serial retry may settle only if it completes under one coherent path. |
| Scheduler failure after any buyer-visible token/SSE/receipt/request-log terminal state | Fail closed through the existing terminal path; MUST NOT retry serial and stitch output. | Non-settling failure; no stitched receipt. |
| Successful batched completion | Emit one terminal success, one usage finalization, and one receipt whose model hash and token fields match the request's served snapshot and per-row state. | Exactly one receipt. |
| Warm-swap drain / operator disable | Active and accepted requests finish, cancel, or fail under the old snapshot before weights or path change; pre-admission queued work may be rejected. | Receipts, if any, bind to the old served snapshot only. |

The enable gate MUST prove these cases through the packaged provider's real
serving path, not only scheduler unit tests, before `canary` or `on` may serve
buyer traffic.

## 5. Outcome table - mode matrix

The flag has the three states carried by the PR #804 scaffold: **`off`**
(default, inert serial-identical), **`canary`** (operator-enabled above serial,
reason-coded, not a production default until Gate A5 / FR-CB15), and **`on`**
(a production-default state reached only by a separate reviewed release and
configuration decision after all evidence gates). Gate A5 never drives an
OPoI-based provider/model-tier transition. `canary` and `on` share the serving
path; rollout authority remains separate from A5 (FR-CB15, §8).

| Draft model (SPEC-028) | Flag | Entry 110 depth | Local batching capability | Result |
|---|---|---:|---|---|
| Disabled | off (default) | any | any | Serial path - today's behavior, unchanged (FR-CB9) |
| Disabled | canary or on | 1 | present | Serial path (single slot); batching is a no-op at depth 1 |
| Disabled | canary or on | 2-4 (validated) | present for tuple | Continuous batch path - shared forward over `SPEC-039` paged blocks (FR-CB3, FR-CB4, FR-CB10); `on` additionally requires Gate A5 (FR-CB15) |
| Disabled | canary or on | 2-4 (validated) | absent or unsupported | Strict mode fails closed, or explicit permissive mode serial-routes with reason-coded telemetry (FR-CB8, FR-CB10) |
| Enabled | any | 1 | any | Existing SPEC-028 single-slot path (FR-CB12) |
| Enabled | any | > 1 | any | Preflight failure `draft_model_capacity_shortfall` - unchanged (FR-CB12) |
| Any | canary or on | any | unsupported cache/`kv_bits`/MoE dispatch | Serial path or reason-coded preflight rejection - never silent downgrade (FR-CB8) |
| No external draft; SPEC-048 native MTP selected | canary or on | 2-4 (validated) | FR-CB18 + SPEC-039-R015 accepted for tuple | Ragged native-MTP verification may share a target forward; all SPEC-048 gates still apply |

## 6. Capacity, telemetry, and OPoI boundary

- `slots_total` MUST publish the validated persisted Entry 110
  recommendation; `slots_free` is derived from validated active capacity minus
  active work; queued work is reported separately and never inflates capacity
  (FR-CB11).
- Heartbeat MAY add diagnostic fields (scheduler mode, active prompt rows,
  active decode rows, waiting-queue depth, mean batch fill, recent aggregate
  TG, recent per-stream TG, local capability state, support-matrix reason, and
  paged-engine tuple id). These are diagnostic only; they MUST NOT silently
  alter coordinator routing or allocation semantics until a later protocol
  decision (FR-CB14).
- OPoI/drift MUST keep the single-stream verified baseline for per-stream
  drift and MUST NOT feed batched aggregate TG into the existing single-stream
  drift decision until a separately-verified aggregate baseline exists
  (FR-CB14). OPoI probes remain observability-only and MUST NOT be attributed
  to a request's usage.

## 7. Acceptance criteria (fixtures)

All are required tests in `phase3-binary/Tests/` unless marked as a
hardware-capability run or a static-review obligation. Every
`SPEC-038-R0xx` requirement is exercised by at least one AC below.

- **AC-1 per-request usage correctness under shared forward (FR-CB6):** N
  concurrent requests (N up to the tier's validated depth) with distinct
  conversation identities and distinct prompts run through one shared decode
  forward; each yields exactly one terminal result, correct per-request
  `prompt_tokens` / `output_tokens` / `cached_prompt_tokens`, and a receipt
  whose LOCKED SPEC-015 field set and computation match the serial path. Zero
  tokens are attributed to the wrong request.
- **AC-2 per-request stop correctness (FR-CB6):** distinct per-row stop
  sequences and distinct output-token limits; each row stops on its own
  condition only, emits no token past its stop, and does not affect any other
  row's stream or length.
- **AC-3 per-request cancellation (FR-CB5, FR-CB7):** cancelling one row
  mid-decode removes it at a bounded boundary, produces no duplicate terminal
  output for it, and leaves every other row's stream, sampler state, stop
  state, and block table intact; the cancelled row commits cache only per
  existing semantics and releases every reservation.
- **AC-4 join/leave mid-decode + shared-forward invocation count (FR-CB5,
  FR-CB3):** a request admitted while a batch is already decoding joins after
  prefill without disturbing in-flight rows; a row that terminates is filtered
  out and its freed capacity admits queued work; the shared forward shape
  tracks the live row set. The fixture MUST assert the shared-forward
  invariant: `B` active decode rows produce exactly one model forward per
  decode step, not `B` independent forwards.
- **AC-5 serial-fallback parity (FR-CB9):** flag-off vs flag-on-at-depth-1
  produce identical response/receipt schemas, field sets, computation rules,
  and `slots_total`/`slots_free`; under greedy (temperature-0) decoding with
  no cache-residency difference, response bodies are byte-identical; the only
  permitted difference where batching legitimately overlaps requests is
  aggregate timing, never a field or accounting difference. The parity fixture
  MUST also cover the other two serial-path entries of FR-CB9 -
  permissive-mode unsupported-capability serial routing, and
  post-scheduler-failure safe-mode for subsequent requests - asserting
  unchanged buyer-visible response/receipt/accounting/`slots_total`/
  `slots_free`/greedy bytes, with only reason-coded non-receipt telemetry
  permitted to differ.
- **AC-6 deterministic output equivalence (FR-CB6):** for a fixed
  temperature-0 request, the batched-path output matches the serial-path
  output, both as a lone row and as one row among a full batch. Under greedy
  decoding the sampled token sequence MUST be identical (byte/token-identical);
  a numerical tolerance applies only where the fixture explicitly compares raw
  logits, and then the exact threshold MUST be stated in the fixture.
- **AC-6b sampled-row equivalence and isolation (FR-CB6):** a unit fixture
  shows three things. With identical logits, parameters and seed, a batched
  row's token equals the serial sampler's token (same algorithm). A row's token
  is unchanged by its batch neighbours. A nucleus small enough to keep only the
  argmax yields the greedy token.
  On hardware, three things hold:
  - a sampled request's output for a given request identity is identical as a
    lone row and as one row among concurrent sampled rows;
  - it is identical across repeats;
  - there is no cross-row leak signal.
  Against the serial path's own sampler for the same parameters it matches
  within the FR-CB6 numerical tolerance. Differences are allowed only where the
  batched forward's logits differ by accumulation order, or at exact bf16 logit
  ties that sampling filters and argmax break differently. A tiny top_p is NOT
  equivalent to greedy even on the serial path, because of those ties.
  Distinct concurrent requests MUST NOT share a sampler seed.
- **AC-6c tool-bearing and structured-output row equivalence (FR-CB6,
  v0.2.11):** unit fixtures show, for identical generated text:
  - the batched finalize yields exactly the serial `tool_calls`,
    `finish_reason` and structured-validation verdict (including invalid JSON
    under `json_schema` and the SPEC-018 response byte cap), non-streaming and
    streaming;
  - the batched stream emits the serial tool-call delta and content chunk
    sequence;
  - a serial tool turn that decoded past its first complete tool call is
    truncated to the serial stop token for text and billed tokens.

  The routing gate admits tool-bearing and structured-output requests and
  still rejects logit-bias and logprob requests. On hardware, a tool-bearing
  request and a `json_schema` request each run as one row among concurrent
  batched rows, streaming and non-streaming. Each returns the same
  `tool_calls` (name and arguments) or schema-valid content that the serial
  path returns for the same greedy request.
- **AC-7 unsupported cache/`kv_bits`/local capability rejection (FR-CB8,
  FR-CB10):** a `newCache`-overriding model family, an unsupported
  `SPEC-039` tuple, an unsupported MoE expert-dispatch surface, and an
  unsupported quantized-KV (`kv_bits`) configuration each either route to the
  serial path (permissive mode) or fail preflight with a named, observable
  reason code; none silently downgrade KV quantization, reinterpret a
  quantized cache as ordinary KV, cite a missing upstream pin, or silently
  run serial.
- **AC-8 Entry 110 capacity mapping (FR-CB11):** `slots_total` equals the
  persisted `max_concurrency_override` across each hardware tier fixture;
  active rows never exceed it; a scheduler with `slots_total` active rows and
  a full waiting queue still advertises `slots_total`, not
  `slots_total + queue`.
- **AC-9 SPEC-028 exclusion (FR-CB12):** a draft-enabled provider keeps
  `effective_max_batch = 1`; an explicit `max_concurrency_override > 1` with a
  draft model fails preflight `draft_model_capacity_shortfall`; a
  speculative-routed request acquires no batch row and triggers no shared
  forward.
- **AC-10 warm-swap drain + snapshot binding (FR-CB13):** a warm swap with
  active prompt rows, active decode rows, and accepted queued work: accepted
  queued work (snapshot-bound) drains, cancels, or fails under the old snapshot
  before weights change, while pre-admission queued work may be rejected at
  drain start per the IMPL's declared policy; no row executes against new
  weights under the old hash; each receipt's model hash matches the serving
  weights; drain timeout cancels/fails the remainder deterministically.
- **AC-11 batch-level failure cleanup (FR-CB5, FR-CB7):** an injected
  whole-batch model-forward failure fails every participating request with
  deterministic cleanup (no leaked rows, block tables, caches, or busy keys),
  while a request-local error fails only its row when isolation is possible.
- **AC-12 SPEC-037 round-trip preservation (FR-CB16):** with the batching
  flag on, an eligible conversation entry serialized/restored through the
  SPEC-037 v1 opaque-record path round-trips identically, or all batched
  scheduler/engine state is proven flag-isolated from persistence
  (SPEC-037 serial path unaffected); no scheduler-owned block table is
  persisted through the serial opaque-record path unless `SPEC-039` declares
  that representation and its ABI compatibility.
- **AC-13 aggregate-TG measurement harness + full MSB-01..05 coverage
  (FR-CB14):** the MSB harness computes aggregate TG as total decoded tokens
  over common wall-clock, reports per-stream and aggregate TG as distinct
  values, excludes warm-up, and records the full RESEARCH_232 §3.1 measurement
  fields; it refuses to sum per-request elapsed durations. The harness MUST be
  able to run all five RESEARCH_232 scenarios with their memo thresholds and
  fields: MSB-01 single-stream baseline, MSB-02, MSB-03, MSB-04, and MSB-05.
  No throughput number outside these measured scenarios may be advertised.
- **AC-14 real-hardware enable gate (FR-CB15) - hardware-capability run, not
  a CI test:** on a real Mac of the target tuple, MSB-02/MSB-03 (and the
  tier's MSB-04 where applicable) meet the Gate A2 thresholds with zero
  cross-request attribution failure, no Metal regression, peak RSS within
  bound, warm-swap/receipt/model-hash parity, and `SPEC-039` local capability
  evidence. This run is the precondition for enabling the flag on that tuple
  for real traffic; a green CI/audit pass is explicitly insufficient.
- **AC-15 FCFS admission + bounded-queue backpressure + shared admission
  (FR-CB1):** requests are admitted in arrival order; when the waiting queue
  is at its bound, further work is rejected with an explicit client-visible
  backpressure signal (no unbounded payload/relay-state growth); the relay and
  local-HTTP paths exercise the same admission policy and capacity accounting
  (a fixture drives both surfaces and asserts one shared queue, not two
  independent ones).
- **AC-16 decode-first scheduling + bounded batched prefill (FR-CB2):** a
  fixture with active decode rows and at least two compatible admitted prompt
  rows proves that every scheduler iteration first advances decode, then
  removes terminal/cancelled rows, then runs prefill under the configured
  group token budget and per-row chunk limit. Compatible prompt rows MUST
  advance through one backend shared prefill forward; a path that serially
  prefills those compatible rows one at a time does not satisfy this AC.
  The fixture MUST prove FCFS progress and no starvation, including an older
  row that is temporarily incompatible with a younger compatible group. It
  MUST inject cancellation before and during a prefill turn and prove bounded
  cleanup with no duplicate terminal event, no cache commit for the cancelled
  row unless the serial path would commit it, and no receipt or token
  attribution change for any other row. It MUST include an incompatible prompt
  group (unequal chunk lengths, or ragged offsets the backend cannot run) that
  takes the safe split/serial fallback path, preserving
  receipt/accounting/cancellation boundaries. It MUST include a ragged-offset
  group with one chunk length that shares one forward, with greedy parity for
  every row against that row prefilled alone over the same partition. It MUST include
  concurrent long prompts that exceed the available paged-pool headroom and
  prove bounded queueing or reason-coded backpressure/rejection rather than
  `block_extension_failed`, cross-row mutation, or a stitched receipt.
  Prefill and decode MUST never merge into one heterogeneous model call.
  (v0.3.26) For the Qwen native ragged capability, a real tiny-Qwen fixture
  MUST mix native and ordinary rows at unequal offsets, compare each row's
  target cache and output with its ordinary target baseline, and compare the
  native drafter seed with the standalone hidden-state definition. A
  capacity-downgraded native row MUST retain ordinary depth-zero parity and
  issue no speculative verification until the gate permits it. (v0.3.36)
  Scheduler fixtures MUST prove the prefill order: mixed-length rows arriving
  together prefill shortest first and the shortest alone; equal rows arriving
  together keep one cohort forward per turn; a row passed over by a stream of
  shorter rows leads after at most 8 bypass turns, no row is charged more
  than 8 in a row, and (v0.3.55) a row that led yields to the shorter rows
  still waiting; and the idle cohort turn admits past the configured budget only rows
  with as many prompt tokens left as the head. Scheduler
  fixtures MUST preserve staggered-arrival FCFS and balanced chunk lengths;
  capability fixtures MUST reject default and non-Qwen adapter cases while
  preserving GLM's serial-cohort behavior.
  Streaming and non-streaming Qwen text admission fixtures MUST hold the
  target-forward lock and prove that another request reaches scheduler
  admission before that lock is released, including production preflight before
  streaming. A request drained while queued for preparation MUST fail before
  invoking the processor. The fixtures MUST also cover preparation
  parity for tool prefill, stops and keyed recurrent checkpoints, generation
  ownership across reload, and exclusion of multimodal and other-adapter
  paths. Passing these fixtures does not substitute for the hardware
  performance gates.
  (v0.3.29) A real tiny `deepseek_v4` fixture MUST produce exact greedy
  serial-versus-batched token streams at 1, 2, 4 and 8 rows, including unequal
  prompt offsets, a row joining and a peer leaving mid-stream. Each row's
  prefill MUST retain the 2048-token/reference-final-singleton partition.
  Pool-cache fixtures MUST cover multi-token continuation with an incomplete
  compression window, completion across a boundary, and preserved indexer and
  window state. CPU fixture success proves correctness only; the campaign's
  real-model gate remains exact serial token parity at all four widths and
  at least 67.4 aggregate decode tokens/s at 4 rows with 1024-token prompts
  and 256 output tokens per row. The hardware window is separate from CPU
  testing and MUST report that goal metric before further campaign tooling.
  (v0.3.18) Decode and verification isolation:
  - Backend-driven bitwise tests run rows with their own histories through
    the shared decode cache, the ragged prefill cache and the packed
    verification cache at served head dimensions, across route boundaries and
    across an 8-step lockstep window. Each row's attention output must match
    its lone call bit for bit, and each row cache must hold exactly its own
    history plus its new tokens.
  - A table test pins the vector-attention route port at every boundary.
  - A scheduler test requires every decode forward to carry at most the
    decode row bound; a grouping test and a tiny real-model packed-MTP
    scheduler run with a 2-token verify bound require grouped verification to
    keep every row's tokens, acceptance and abort semantics.
  - A source-digest test fails when the resolved core's routing regions
    change, so the ports are re-derived at each core rebase.
  - A padded forward that bypasses the cache's attention path fails its rows
    (ragged prefill test).
  - On the Studio, the served-model probe (16 unequal rows at the serve
    window) must be bit-identical to each row's lone run with the cap.
- **AC-17 request block-table lifecycle over SPEC-039 blocks (FR-CB4):**
  request-allocation, bind, extension, release-completed-rows, cancellation
  cleanup, extract-to-standalone (via the SPEC-039 FR-PKV10 primitive), and
  release each preserve the target request's logical token positions and never
  expose or mutate another request's block table. The fixture uses a
  `SPEC-039`-compatible fake or real paged engine interface (its capability
  descriptor and block-table handle) rather than redefining the engine
  internals in scheduler tests.
- **AC-18 single-owner actor isolation (FR-CB7):** a structural/static check
  plus a concurrency fixture proves all mutable batch state is owned by one
  actor and that supported batched rows and unsupported serial iterators are
  never run against the same resident model concurrently without a proof of
  thread safety; cancellation is observed at a bounded boundary.
- **AC-19 batched cache-billing parity (FR-CB6, SPEC-024/SPEC-005):** under
  batching, cache-billing eligibility matches the serial path across:
  a positive sticky-hit reuse (positive `cached_prompt_tokens`, correct
  discount, and matching settlement arithmetic), a non-sticky/ambiguous hit
  (`ambiguous_cache`, no discount, full-rate settlement), retry behavior
  (null/full-rate, no duplicate discount or receipt), an invalid-range
  quarantine (no discount and no cache-state exposure), and two concurrent
  distinct conversation keys with zero cross-key reuse or interference in one
  shared batch.
- **AC-20 relay/HTTP reconnect idempotence (FR-CB13):** reconnect or retry of
  a request that is queued, in prefill, in decode, and draining each yields no
  duplicate accepted work, no duplicate terminal result, and no duplicate
  settlement receipt; the scheduler deterministically reattaches or rejects.
- **AC-21 mid-request scheduler-failure boundary (FR-CB9):** a scheduler
  failure before any visible/receipt/request-log side effect may retry the
  request on the serial path reusing its served snapshot with no carried
  batched cache state; a failure after a buyer-visible token/frame/receipt
  state fails closed through the SPEC-001 terminal path and emits no
  settlement receipt for stitched batched+serial output; queued pre-admission
  work carries no snapshot and makes no settlement attempt, while accepted
  queued work binds its snapshot at acceptance (FR-CB13 two-state fixture).
- **AC-22 local capability activation gate (FR-CB10) - static-review
  obligation plus fixture:** strict `on` fails closed before the local
  scheduler-plus-`SPEC-039` capability exists; permissive mode serial-routes
  only with explicit operator policy and reason-coded telemetry; once the
  capability is registered, activation is tied to the local support matrix for
  the requested tuple. No activation code path or error text names a reviewed
  upstream batch API or missing upstream revision as the path to success.
- **AC-23 MoE batched per-row input isolation + MSB-04 (FR-CB16, FR-CB14):**
  for a MoE model fixture representative of `Qwen3-Coder-30B-A3B`, batched
  decode feeds each row's **correct current token** into the shared `[B, 1]`
  forward (the model's own router sees correct per-row input — the scheduler
  does not select experts), and the resulting **per-row expert-affected
  outputs, load-balancing telemetry, stop/cancel lifecycle, output-token
  accounting, and receipt state are request-isolated** with zero cross-row
  attribution. This is a **required correctness fixture, not a placeholder**;
  additionally, the MoE tuple's **MSB-04** aggregate-TG MUST be measured on the
  live model (FR-CB14). Until this fixture passes and MSB-04 is measured on the
  live MoE tuple, that tuple remains unsupported for continuous batching even
  though attention paging is separately proven orthogonal.
- **AC-24 paged-pool pressure: back-pressure, idle-cache reclaim, suspend,
  bounded no-output preemption, and immediate post-output failure (FR-CB17,
  FR-CB1, FR-CB5, v0.3.68):** with a batch actively decoding, admission of a
  further row whose initial prompt-plus-headroom footprint the shared paged
  pool cannot fund is held or rejected with the FR-CB1 client-visible
  backpressure signal, while N rows with omitted `max_tokens` admit
  concurrently against the serve paged pool; on `capacityExceeded`, idle
  retained paged-KV entries are evicted in LRU order before suspending,
  preempting, or failing so a lone growing row completes past idle cached
  turns; when concurrent or reattached cached-turn rows exhaust free blocks
  during extension, rows suspend and on deadlock a no-output row is preempted
  deterministically (up to `maxPreemptionsPerRow`) and resumes at `minCapacity`
  without blocking waiting requests that fit; if every deadlocked row already
  streamed buyer-visible output (or hit `maxPreemptionsPerRow`), the newest row
  fails at once with `continuous_batching_pool_capacity_preempted` instead of
  parking past the gateway idle timeout; and an unresolvable lone row fails
  request-locally (`continuous_batching_block_extension_failed`), releasing its
  blocks while healthy rows stay intact, with no settlement receipt emitted for
  stitched failed+retried output.
- **AC-24a MLX memory limit (FR-CB2, FR-CB17, FR-CB18, v0.3.36):** the limit
  computation never exceeds the working set or 90% of RAM, sits 10% below the
  working set, and keeps a resident model that fits the working set. A row
  whose initial footprint would pass the limit waits while another row
  decodes and joins once it finishes, never prefilling beside it. Rows that
  fit join with no memory diagnostic. A native-MTP round over the limit steps
  down to depth zero. If depth zero still does not fit, the row fails with
  `continuous_batching_native_mtp_round_memory_exhausted` before any proposal.
- **AC-25 API-visible lifecycle semantics (FR-CB1, FR-CB6, FR-CB9, FR-CB13,
  FR-CB15):** through the real HTTP/relay serving surface, not only scheduler
  units, prove queue-full backpressure, caller-bounded waiting beyond the
  diagnostic scheduler deadline and cancellation while waiting, unsupported
  tuple strict failure, permissive/canary serial-route telemetry, duplicate
  stable request ID before and after acceptance, reconnect/replay after a
  terminal result, client cancellation before and after first buyer-visible
  output, post-admission scheduler failure before and after side effects,
  successful usage finalization, and warm-swap/operator-disable drain. Each
  case MUST have exactly one terminal outcome, the correct settling/non-settling
  disposition, and no duplicate receipt. An explicitly timed diagnostic
  scheduler call MUST separately prove queue-timeout rejection; this is not
  a production HTTP/relay timeout requirement. The proof MUST also show that
  self-check cancellation retains exclusive residency until native retirement
  and cleanup complete, and that failed cleanup never reopens admission.
- **AC-26 retained paged-KV sticky serving path (FR-CB4, FR-CB6, FR-CB15,
  SPEC-039 FR-PKV10):** before sticky/cross-turn batching with positive
  `cached_prompt_tokens` can enter `canary`, a packaged real-serving proof MUST
  drive a sticky/cross-turn request through the gateway/relay path, reattach or
  materialize same-conversation paged KV via FR-PKV10, preserve a mid-block
  token-granular LCP/trim boundary, and emit correct usage, billing, receipt,
  and settlement fields. A harness that proves only the scheduler primitive
  without the buyer-serving path is not enable evidence. Conversation-keyed
  **first-turn / cache-miss** serving (auto-prefix or buyer `conv:` key with
  zero cached tokens) MAY enter canary without AC-26; those requests MUST NOT
  emit sticky cached-token credit. A retained paged-KV handoff produced by a
  first-turn MUST NOT admit a later positive-`cached_prompt_tokens` turn until
  this AC is satisfied. A keyless loopback 200 is not proof that Pearl-routed
  keyed traffic entered the batch. The v0.2.8 `continuous_batching_cached_turns`
  flag (FR-CB4) implements the admission path, but it does not satisfy this AC.
  **(v0.2.9)** This AC is satisfied per tuple and per runtime revision by the
  FR-CB10 accepted-tuple field `cached_turns_accepted: true`. The operator
  records it only after this packaged proof, covering the relay path and the
  usage, receipt and settlement fields, passes on that exact tuple and
  revision. A hybrid tuple's proof MUST include a checkpoint-resumed turn. The
  runtime admits positive-cached turns only where the grant is present, so the
  flag alone never lets such a turn into canary. **(v0.3.31)** A GLM-5-Next
  tuple's proof MUST, on the packaged build with the signed policy loaded so
  CB engages: (a) run a multi-turn keyed conversation through the relay whose
  later turns report `cached_prompt_tokens` equal to the previous snapshot
  length, enter a CB row (no `serial_routed` line), and produce the greedy
  tokens of the same turns sent cold under a new key; (b) include native-MTP
  rows resumed from a snapshot that keep `native_mtp` and match an ordinary CB
  row's tokens at the same row count, plus their tokens/s, acceptance and
  TTFT against ordinary CB at that row count (SPEC-048 R015 cells); and
  (c) carry correct usage, receipt and settlement fields for every turn.
  **(v0.3.40)** A same-architecture variant (FR-CB10, v0.3.40 clause) runs
  only leg (a) on its own tuple; legs (b) and (c) are the donor's. Leg (b)
  comes from the donor only while the variant has no native-MTP admission.
  **(v0.3.44)** Every Mac runs leg (a) itself inside the FR-CB10 self-check
  (item 7) for each loaded tuple, and that result, not a signed grant,
  admits positive-cached turns. Legs (b) and (c) are inherited by backend
  family: they exercise code shared by every artifact of a family (native-MTP
  resume and the usage, receipt and settlement fields), not the weights. A
  failed leg (a) never serial-routes; the turn re-prefills cold in the batch.

## 8. Go/no-go gates

- **G0 local capability existence** - a locally owned batching capability is
  present for the target tuple: scheduler plus `SPEC-039` paged engine,
  support matrix, reason-coded unsupported handling, and fixture coverage
  (FR-CB8, FR-CB10).
- **G1 correctness** - deterministic parity with the serial path, no
  cross-request state, per-row cancel/stop, correct conversation-cache
  continuation, unchanged receipt fields (FR-CB6). No-go on any
  cross-request state leak.
- **G2 performance** - the FR-CB14 thresholds, measured on real catalog models
  and computed as aggregate decoded tokens over a common wall-clock interval.
- **G3 lifecycle** - warm-swap drain, no relay-reconnect duplication, model
  hash bound to the served snapshot, deterministic batch-failure cleanup
  (FR-CB13).
- **G4 unsupported-mode honesty** - unsupported cache classes, quantized KV,
  missing paged-engine capabilities, and unsupported MoE dispatch surfaces are
  rejected or serial-routed only through explicit operator policy and
  reason-coded telemetry (FR-CB8, FR-CB10).
- **G5 production economics** - `sku-econ` green, material provider upside,
  acceptable tail latency and rejection rate, OPoI false-positive rate < 5%.
- **G6 API lifecycle readiness** - queue pressure, timeout, cancellation,
  duplicate/replay, warm-swap, and post-admission failure semantics are proven
  through the packaged serving path with correct settling and receipt behavior.

## 9. No-go list

- A reviewed upstream `mlx-swift-lm` batch API or upstream revision as the
  activation authority for this feature.
- Approach C (out-of-process oMLX / mlx-lm sidecar) as production serving
  under the current receipt/attestation model.
- Approach D (llama.cpp parallel runtime) as a batching-only change.
- Combined SPEC-028 speculative decoding and continuous batching in the first
  implementation (FR-CB12).
- Advertising higher capacity than Entry 110 recommends (FR-CB11).
- Enabling unsupported `kv_bits` modes by silently changing cache policy
  (FR-CB8).
- Shipping any throughput number not measured on real macprovider catalog
  models (FR-CB14).
- Enabling the flag for real traffic on green CI/audit alone, without the
  FR-CB15 real-hardware exercise.
- Inlining or redefining the `SPEC-039` paged KV / paged-attention engine in
  scheduler code or in this scheduler spec (FR-CB16).

## 10. Open questions carried (non-blocking for v0.3)

These questions must be resolved before a production default but do not block
this SPEC:

1. *(Resolved in v0.2)* The `SPEC-039` capability interface the scheduler
   consumes is now normative, not an open question: the scheduler matches
   `requested tuple ∈ engine-advertised capability descriptor` (SPEC-039
   FR-PKV11) for activation (FR-CB8, FR-CB10) and uses the SPEC-039
   cache-extraction / same-conversation retention primitive (FR-PKV10) for
   cross-turn cache continuity (FR-CB4). The remaining open item is only the
   concrete Swift signature, settled with the IMPL.
2. Actor boundary satisfying Swift Sendability without unnecessary KV copies.
3. Cancellation removal latency for a decode row.
4. Which `kv_bits` configurations must initially be rejected vs serial-routed.
5. Queue limit best matching coordinator retry behavior.
6. Whether a future unified-token or mixed-phase scheduler is worth the added
   receipt/accounting risk after v0.2's decode-first path is production-proven.
7. Whether M-Ultra depth four outperforms depth three after tail-latency
   penalties.
8. How aggregate-TG baselines are versioned for OPoI drift.
9. The first MoE **per-row input-isolation** fixture shape for
   `Qwen3-Coder-30B-A3B` (AC-23 defines the required correctness properties;
   the concrete fixture and the live-hardware MSB-04 run remain to be built).
10. The promotion sequencing between the `SPEC-039` engine PR and the
   `SPEC-038` scheduler IMPL PR.
