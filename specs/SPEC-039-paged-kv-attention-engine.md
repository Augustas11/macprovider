# SPEC-039 — Paged KV / paged-attention engine

Version: v0.1.41
Status: draft (normative design). v0.1.41 adds the FR-PKV12
`deepseek/deepseek-v4-flash-abliterated` identity (`deepseek_v4`). v0.1.40 adds the FR-PKV12
`hygaard/sage-s2.1-flash-oq4e-mtp` identity (`glm5_next`). v0.1.39 adds the `inkling2` paged family:
the flat per-visit layout (each layer visit's attention cache, then its
four-slot convolution tails as row-local recurrent state), row attention
through the model, and a provisional FR-PKV12 entry for the exact
`thinkingmachines/inkling-2-mini` identity. v0.1.38 adds the FR-PKV12
`radixark/daisyrose-27b` identity (dense `qwen3_5` hybrid). v0.1.37 lifts the 8-flattened-token cap
from `qwen4_exp` decode: a decode forward over a `pagedQwen4ExpKV` topology
takes the device decode-row bound (11 rows on the M3 Ultra), while its prefill
keeps the 8-token cap. v0.1.36 adds the `qwen4_exp` paged
family: a `pagedQwen4ExpKV` cache kind that pages each Qwen4-Exp QSA
attention layer's keys, values and indexer keys on one block table, a
four-slot recurrent state for its PLE layers whose fourth slot holds integer
token ids, and a provisional FR-PKV12 entry for the exact
`latent-variable/qwen3.8-flash-next-heretic-2-oq4e-mtp` identity. v0.1.35 defines the `gemma4` mixed cache
class (keep=0 sliding-window layers and full-attention layers from
`text_config`, both paged on one block table, decode keys in ring order) and
adds the provisional FR-PKV12 `google/gemma-4-12b-it` identity so its attach
probes and FR-CB10 self-check can run. v0.1.34 states that the hybrid attach-time
proof keeps its at-most-512-token partition for the hybrid Qwen MoE family,
which now serves chunks of up to 2048 tokens like `glm5_next` (SPEC-038
v0.3.59 FR-CB2, Related: #2402); the proof is unchanged. v0.1.33 removes the `gpt_oss` family from
the model-family KV-quant default and makes an explicit `kv_bits` for a
gpt-oss model fail closed: gpt-oss attention sinks have no quantized-KV
attention path. v0.1.32 records the attach, isolation,
scheduler-leftovers and msb-throughput evidence for the FR-PKV12
`zai-org/glm-5.3-flash-uncensored` identity on the signed CLI 1.8.283, which a signed CB
policy entry now names. v0.1.31 adds the provisional FR-PKV12
`zai-org/glm-5.3-flash-uncensored` identity. v0.1.30 states the `kv_bits` precedence at
attach: only an explicit operator `kv_bits` reaches the paged-KV gate; the
model-family KV-quant default applies to serially served requests only.
v0.1.29 defines the `gpt_oss` mixed cache
class (keep=0 sliding-window layers and full-attention layers, both paged on
one block table, decode keys in ring order) with an exact per-layer layout
check, and adds the provisional FR-PKV12 `openai/gpt-oss-20b` identity so its
attach probes and FR-CB10 self-check can run. v0.1.28 adds the `minimax_m3` paged
family: a `pagedIndexedKV` cache kind that pages each MiniMax M3
block-sparse attention layer's keys, values and lightning-indexer keys on one
block table, and a provisional FR-PKV12 entry for the exact
`minimaxai/minimax-m3.1-flash` identity. v0.1.27 adds the FR-PKV12
`zai-org/glm-5.3-flash-abliterated` identity (same `glm5_next` layout as the
GLM-5.3-Flash entry). v0.1.26 adds the provisional, exact
LFM2.5 ordinary-hybrid identity below; production attach and
qualification remain pending. v0.1.24 permits direct row-owned cache
updates and bounded pipelined DeepSeek decode under SPEC-038 v0.3.30;
failed rows and stopped rows with untrimmed lookahead are discarded.
v0.1.23 defines the `deepseek_v4`
row-owned pooled-cache batching adapter and its boundary from paged K/V.
v0.1.22 (follows SPEC-038 v0.3.23) counts
the SPEC-038 FR-CB10 admission hold as the self-check's idle window.
v0.1.21 notes that a signed policy entry may
also carry a served-slot ceiling (SPEC-038 v0.3.22 FR-CB11); it only lowers
the count the FR-CB10 self-check may serve. v0.1.20 records the FR-PKV12 `glm5_next`
evidence, so the GLM-5.3-Flash entry advertises its exact identity. v0.1.19 bounds every shared forward that
carries a `glm5_next` row at 8 flattened tokens, gives `glm5_next` a 256-token
default pool block, and states the `pagedMLA` gather count. v0.1.18 names the `glm5_next` catalog key
(`zai-org/glm-5.3-flash`) and counts the native-MTP next-N layer's
sparse-attention cache in the FR-PKV13 sizing input. v0.1.17 adds the `glm5_next` hybrid paged
family (epic #2029): a `pagedMLA(kpool:)` cache kind that pages the MLA latent
and the indexer's pooled keys of each DeepSeek-sparse-attention layer through
the unchanged `macprovider_paged_kv_gather_v1` kernel, KDA linear-attention
layers on the existing recurrent `MambaCache` path, its own parity label, a
sparse-attention-length attach probe, and an FR-PKV12 entry for the exact
GLM-5.3-Flash identity that the code may advertise only after that identity's
recorded parity and isolation evidence. v0.1.16 is editorial: the FR-PKV12
gpt-oss-120b evidence record moved to `docs/evidence/`. v0.1.15 (follows SPEC-038 v0.3.15) turns
paged KV on by default for a coordinator-joined provider unless
`paged_kv.enabled` is set explicitly or the CB emergency off is set, and
moves the FR-PKV13 overhead ceiling from per-tuple signed acceptance to each
Mac's SPEC-038 FR-CB10 on-device self-check (aggregate gain over stock serial
on that Mac); the signed policy only revokes. v0.1.14 admits the measured
`openai/gpt-oss-120b` sliding-window/full-attention identity to FR-PKV12 after
Studio packaged-runtime 1024-token prefill / 48-token parity plus isolation,
replay, and drain evidence. v0.1.13 clarifies that keep=0
`RotatingKVCache` support preserves full paged storage but feeds attention a
rotating-equivalent presentation: at most `window - 1` prior tokens plus the
incoming chunk, with masks sized to that presentation. v0.1.12 clarifies that SPEC-023's signed
continuous-batching policy may distribute FR-CB10 acceptance, while this SPEC
continues to own only provider-local descriptor/attach/probe correctness; the
policy feed is never descriptor self-certification. v0.1.11 sizes an unset pool
(`max_physical_blocks` not given by CLI, env, or YAML) to cover the provider's
advertised `max_context_tokens`: `max(1024, ceil(max_context_tokens /
block_size_tokens))`, clamped to the resolver maximum. The 16,384-token default
had rejected every request above 16k at admission while the provider advertised
200k. An explicit operator value is never changed. v0.1.10 teaches the paged engine a keep=0
sliding-window cache kind (full-history paged KV plus a windowed causal mask)
so isolated harnesses can measure gpt-oss-class models. Only the later
v0.1.14 `openai/gpt-oss-120b` identity is admitted to FR-PKV12; no
family-wide sliding-window grant is added. v0.1.9 adds the individually measured
`qwen/qwen3.5-27b`, `qwen/qwen3.5-35b-a3b`, and `qwen/qwen3.8-27b` hybrids to
the FR-PKV12 per-identity allowlist after exact serial/shared-forward parity,
row-isolation, lifecycle-leftovers, and rows=8 throughput evidence on the
packaged runtime. Support is never generalized by family or architecture
prefix.
v0.1.7 adds FR-PKV15, the per-row transactional checkpoint/stage/commit/rewind
primitive SPEC-048 native-MTP verification requires.
v0.1.6 lets a retained or positive-cache-credit
hybrid request batch only where the SPEC-038 FR-CB10 accepted tuple covering it
records `cached_turns_accepted` (the SPEC-038 AC-26 recurrent-handoff proof).
v0.1.5 names how the FR-PKV13 overhead
ceiling gates real traffic: through SPEC-038 FR-CB10 acceptance coverage bound
to the measured runtime revision. v0.1.4 admits only the measured Qwen3.6
mixed layout for first-turn batching: recurrent Mamba state remains row-local
and only full-attention KV is paged. It does not authorize sliding-window
attention or retained hybrid cross-turn state. v0.1.3 clarifies that gather-feeds-SDPA is
the parity/correctness scaffold and default fail-safe proof path, not by
itself a production-throughput claim for continuous batching; real serving
enablement must pass the FR-PKV13 overhead ceiling and SPEC-038 real-serving
gate. v0.1.2 admits `gpt_oss` as the first non-Qwen/Llama paged-KV family only
through config-derived family identity plus the same per-model runtime
exact-parity and batched-isolation measurement gates; other catalog families
remain fail-closed until their own family fixtures are added. v0.1.1 clarified
FR-PKV12 / AC-13: the attach-class probe evaluates the paged path's cache with
the serve memory cap removed (`maxKVSize = nil`), so a full-context model that
is `RotatingKVCache` only because the serve path caps KV for memory attaches to
paged mode (the block pool bounds memory), while a genuine sliding-window model
stays fail-safe. IMPL lands with this revision.
Owner: provider runtime / inference engine
Change log v0.1.41 (2026-11-29): FR-PKV12 gains the catalog key
`deepseek/deepseek-v4-flash-abliterated` with `DeepseekV4ForCausalLM`
(Related: #2530). Its verified artifact splices the abliterated weights into
the served layout of the `deepseek/deepseek-v4-flash` artifact; every file
other than the steered weights and the model card is byte-identical to the
base, `config.json` included, so it has the same `deepseek_v4` architecture,
compress ratios and sliding window. It gets the base entry's row-owned pool
layout through the same exact config checks and fails closed the same way;
the attach parity and isolation probes still gate every attach. The entry is
exact: no other DeepSeek identity or prefix is admitted. No signed CB policy
entry or native-MTP tuple exists for it yet. Refines SPEC-039-R012.

Change log v0.1.40 (2026-11-26): FR-PKV12 gains the catalog key
`hygaard/sage-s2.1-flash-oq4e-mtp` with `Glm5NextForConditionalGeneration`
(Related: #2466). Its artifact `Hygaard/Sage-S2.1-Flash-oQ4e-mtp` @ `a972e256`
is a GLM-5.3-Flash fine-tune (`internlm/Sage-S2.1-Flash`) with the same
`glm5_next` architecture fields and layer layout as the `zai-org/glm-5.3-flash`
entry. Lab msb-throughput batched-versus-serial parity passed on that artifact
(Studio run `20261124T104526Z`, 4 rows, every batched row matching). The same
config checks apply and the entry fails closed the same way; the attach parity
and isolation probes still gate every attach, and no signed CB policy entry
exists. No other code change. Refines SPEC-039-R012.

Change log v0.1.39 (2026-11-25): FR-PKV12 gains the `inkling2` class and
the provisional catalog key `thinkingmachines/inkling-2-mini` with
`Inkling2LoopForConditionalGeneration` (Related: #2505). Inkling 2 builds one
`CacheList(attention, ArraysCache(4))` per layer visit; the paged batch keeps
them flat and pages only attention. Each batched row attends alone, over the
keys its one-row cache returns, through the model's own attention
(`KVCacheRowAttentionProtocol`), because a padded batch cannot express the
model's per-row relative band, query-dependent sink and ring-ordered window.
Refines SPEC-039-R012.

Change log v0.1.38 (2026-11-23): FR-PKV12 gains the catalog key
`radixark/daisyrose-27b` with `Qwen3_5ForConditionalGeneration` (Related:
#2465). Its artifact `mlx-community/DaisyRose-27B-4bit` @ `895983ea` is an
RL post-train of Qwen3.8-27B with the same `qwen3_5` architecture and
affine 4-bit group-64 format as the `qwen/qwen3.8-27b` entry. Lab
msb-throughput batched-versus-serial parity passed on that artifact (4 rows,
256 tokens, every batched row matching). The attach parity and isolation
probes still gate every attach; the identity's native-MTP admission is the
SPEC-048 MTP-13 variant of `qwen/qwen3.8-27b`. No other code change. Refines
SPEC-039-R012.

Change log v0.1.37 (2026-11-19): the FR-PKV12 `qwen4_exp` entry
(Related: #2409) drops the 8-flattened-token bound from its decode forwards.
Qwen4-Exp decodes through its own fork kernels, not the GLM-5-Next fused
ones, and its batched decode is bit-identical to each row decoded alone up
to the device bound, so a decode forward over a `pagedQwen4ExpKV` topology
carries up to the device decode-row bound (11 rows on the M3 Ultra). Its
prefill keeps the 8-flattened-token cap, so each row still prefills in its
own forward in the serial chunk stride. `pagedIndexedKV` (MiniMax M3),
`pagedMLA` (GLM-5-Next) and the DeepSeek V4 pool keep 8. The FR-CB10
self-check key changes with the bound, so no grant measured at the 8-row
bound is reused. Refines SPEC-039-R012.

Change log v0.1.36 (2026-11-18): adds the `qwen4_exp` family
(Qwen3.8-Flash-Next, Related: #2409). FR-PKV4 defines the `pagedQwen4ExpKV`
layout and its three gathers per layer per forward; FR-PKV12 adds the
provisional `latent-variable/qwen3.8-flash-next-heretic-2-oq4e-mtp` entry
(`Qwen4ExpForConditionalGeneration`, `pagedQwen4ExpKV` at every
`full_attention` index, the recurrent path at every `linear_attention` index,
the four-slot PLE state on exactly the `ple_layer_ids` layers, the
8-flattened-token forward bound, runtime cache identity `mixed`,
first-turn/cache-miss only) and its attach-probe span. The parity label is
`qwen4-exp-qsa-indexed-kv-parity-v1`. Refines SPEC-039-R004 and
SPEC-039-R012.

Change log v0.1.35 (2026-11-14): defines the `gemma4` mixed cache class
(#2154). FR-PKV12 adds a provisional, SPEC-first `google/gemma-4-12b-it`
entry with `architectures == ["Gemma4UnifiedForConditionalGeneration"]` and
top-level `model_type` `gemma4_unified`. Its topology is read from
`text_config`: `model_type` `gemma4_unified_text`, an explicit `layer_types`
array, `num_kv_shared_layers` present and 0, and the `gpt_oss` class rules
for the per-layer layout (keep=0 `RotatingKVCache` of `sliding_window` tokens
at every `sliding_attention` index, `KVCacheSimple` at every
`full_attention` index). The family is dense, so no MoE dispatch proof
applies. `gemma4` joins the recognized families; every other `gemma4`
artifact or layout stays an unverified `mixed` class and fails closed with
`paged_fallback_cache_class`. FR-PKV4 states that the attach proof's prompt
passes the model's window: `max(513, sliding_window + 2 × block_size_tokens)`
tokens, so the 128-token `gpt_oss` window keeps 513. The model attends
through the cache's own attention for every layer whose K/V no KV-shared
layer and no drafter reads (mlx-swift-lm `e198b9b`), so batched rows at
different key offsets attend only over their own keys (SPEC-038 FR-CB2). No
new kernel. Refines SPEC-039-R004 and SPEC-039-R012.

Change log v0.1.33 (2026-11-10): FR-PKV5 drops `gpt_oss` from the family
KV-quant default and refuses an explicit `kv_bits` for it (#2201). gpt-oss
attention uses learned attention sinks. The engine's quantized-KV attention
(`quantizedScaledDotProductAttention`) takes no sinks, so with `kv_bits` set
the full-attention layers dropped them and served attention that differs from
the model's; mlx-lm refuses the same combination. The serial path therefore
serves gpt-oss with fp16 KV, as mlx-lm does, and an explicit operator or
adopted `kv_bits` for a gpt-oss model is rejected at serve preflight, at model
load and at warm swap with reason `kv_bits_attention_sinks_unsupported`,
rather than downgraded. The `gemma4` default is unchanged. Refines
SPEC-039-R005.

Change log v0.1.32 (2026-11-10): the FR-PKV12 `zai-org/glm-5.3-flash-uncensored`
entry is no longer provisional. Its evidence is recorded under
`docs/evidence/solstice-cb-283-2026-11-10/`, all on the signed provider CLI 1.8.283
(CDHash `06e8b09c…`, release metallib `3d9b4a74…`). On the canary serve,
`paged_kv_decision=attached` with `local_proof_result=passed`, so the load-time paged
parity probe and the batched-isolation gate, which includes MoE expert-dispatch isolation,
passed. A Studio window recorded the scheduler leftovers (isolation, replay, drain and
48-token parity, all pass) and paged msb-throughput at rows 1 to 4 (aggregate 0.96x, 1.39x,
1.45x and 1.58x production serial; peak footprint 181.8 GB). A signed CB policy entry names
this identity with `max_served_slots` 4 and rollout `canary`; the FR-CB10 self-check still
gates the served slots. No code change. Refines SPEC-039-R012.

Change log v0.1.31 (2026-11-09): FR-PKV12 gains the provisional catalog key
`zai-org/glm-5.3-flash-uncensored` with `Glm5NextForConditionalGeneration`,
the catalog model whose verified artifact is
`Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2` @
`bff40d24efb689d33e094083ce4a5d6835601730` (snapshot-manifest `242f8fcf…`).
It has the GLM-5.3-Flash `glm5_next` architecture fields and layer layout; its
weights, per-module bit widths and chat template differ. The same config checks
apply and the entry fails closed the same way. The entry only lets the
runtime evaluate this identity: the attach parity and isolation probes still
gate every attach, and no signed CB policy entry exists. Lab token parity
(256/256 at 1K and 8K) and msb-throughput rows 1 and 4 are recorded on #2244.
The attach proof, MoE expert-dispatch isolation and scheduler leftovers are not
yet recorded and are required before a CB policy entry. Refines SPEC-039-R012.

Change log v0.1.30 (2026-11-06): FR-PKV5 states which `kv_bits` the attach
gate sees (#2200). The model-family KV-quant default (T3-03:
`KVQuantRecommendation`, 8 for `gpt_oss` and `gemma4`) is a serial-path
default. It applies to requests the provider serves serially, and never
reaches the paged-KV attach gate, the continuous-batching capability or the
FR-CB10 self-check's batched rows. An explicit operator `kv_bits` (config,
environment, CLI or an adopted recommendation) keeps today's meaning: paged
attach falls back with `paged_fallback_quantized` and every request uses it.
Before this revision the family default fed the attach gate, so every
gpt-oss provider fell back with `paged_fallback_quantized` and no FR-CB10
self-check ran, although the CB policy's `kv_dtype` is fp16. Refines
SPEC-039-R005.

Change log v0.1.29 (2026-11-06): defines the `gpt_oss` mixed cache class
(#2200). FR-PKV12 names its topology: one cache per decoder layer in
`layer_types` order, keep=0 `RotatingKVCache` of `sliding_window` tokens at
every `sliding_attention` index and `KVCacheSimple` at every `full_attention`
index (the model's alternating default when `layer_types` is absent). Both
kinds page on the row's one block table; a sliding-window layer keeps full
history in paged storage and presents the rotating-equivalent suffix in the
slot order the serial ring holds (the #2223 ring-order rule). The
`openai/gpt-oss-120b` entry now also requires this exact layout, and a
provisional, SPEC-first `openai/gpt-oss-20b` entry with the same class is
added. FR-PKV4 states the exactness rule for rows that cross the sliding
window. No new kernel: the class uses `macprovider_paged_kv_gather_v1` and
the `sdpa-parity-v1` label. Any other `mixed` layout still fails closed with
`paged_fallback_cache_class`. Refines SPEC-039-R004 and SPEC-039-R012.

Change log v0.1.28 (2026-11-04): adds the `minimax_m3` family (#2189).
FR-PKV4 defines the `pagedIndexedKV` layout and its three gathers per layer
per forward; FR-PKV12 adds the provisional `minimaxai/minimax-m3.1-flash`
entry (all-sparse `MiniMaxM3SparseForConditionalGeneration`, one
`pagedIndexedKV` cache per decoder layer, the 8-flattened-token forward
bound, runtime cache identity `mixed`, first-turn/cache-miss only) and its
attach-probe span; FR-PKV14 makes 256 the `minimax_m3` default block. The
parity label is `minimax-m3-indexed-kv-parity-v1`. Refines SPEC-039-R004,
SPEC-039-R012 and SPEC-039-R014.

Change log v0.1.27 (2026-11-01): FR-PKV12 gains the catalog key
`zai-org/glm-5.3-flash-abliterated` with `Glm5NextForConditionalGeneration`,
the catalog model whose verified artifact is
`grant-ai/GLM-5.3-Flash-Abliterated-MLX-4bit` @
`cbf4e8bd80e9227aa0a60c19b550bef6b390c04c` (snapshot-manifest `d47ec628…`).
It has the GLM-5.3-Flash `glm5_next` architecture fields, layer layout,
tokenizer and set of quantization-override modules; its weights, some
per-module bit widths and the chat template differ. The
same config checks apply and the entry fails closed the same way. Its
attach proof, MoE expert-dispatch isolation, msb-throughput rows 1/2/4 and
scheduler leftovers on the signed 1.8.277 provider are recorded under
`docs/evidence/glm53-abliterated-2026-11-01/`. Refines SPEC-039-R012.

Change log v0.1.23 (2026-10-24): FR-PKV11/12 distinguish the
`deepseek_v4` row-owned pooled-cache batching family from paged storage.
The adapter reuses scheduler lifecycle and bounded capacity accounting while
the fork owns each row's compressed pools, pending windows, sliding window
and indexer. Ragged single-token decode may share model projections; prompt
prefill remains row-local under SPEC-038 v0.3.29. Positive signed policy and
local probes are still required; no paged-gather or real-model acceptance
evidence is asserted. AC-21 covers this separate cache topology.

Change log v0.1.20 (2026-10-17): the FR-PKV12 GLM-5.3-Flash entry's
evidence is recorded under `docs/evidence/glm53-flash-t4-2026-10-17/`, on the
exact identity (snapshot-manifest `7299b6a7…`, M3 Ultra, Metal library
`589e56e0…`), at the pinned mlx-swift-lm `18ca526` in `final-18ca526/`:
the AC-20 fixture (`b1-20261017T091600Z-ac20-selfcheck/leg1-fixture.log`:
48 exact greedy tokens at 2,800 prompt tokens, 1,166 gather calls,
byte-equal pending windows, attach probe established); the attach proof and
row isolation from a lab serve (`b1-…/selfcheck/serve.log`: parity
established over 11 sparse layers in 36 forwards, MoE expert-dispatch
isolation on first decode and on rejoin, batched isolation with 0 cross-row
divergences; the SPEC-038 FR-CB10 self-check's rows exact at k = 2..4); and
isolation, replay, drain and 48-token parity from the scheduler leftovers
harness (`b2-20261017T094515Z-msb-leftovers/leftovers.*`, all `pass=true`),
the record the `openai/gpt-oss-120b` entry used. The same records at the
earlier `7d8dbf5` pin are kept there as superseded. The entry now advertises the tuple; load-time probes, the per-Mac
FR-CB10 self-check and the signed SPEC-023 policy still gate serving.
Refines SPEC-039-R012.
Change log v0.1.19 (2026-10-17): FR-PKV12 caps a shared forward over
`pagedMLA` layers at 8 flattened tokens (rows x tokens per row): the GLM-5-Next
batched decode kernels and quantized projections keep a batched row bitwise
equal to its serial run only up to that size on the measured hardware. Decode
steps split, packed verifications group, and a shared prefill that would
exceed it runs per row. FR-PKV14 makes 256 the `glm5_next` default
`block_size_tokens` when the operator sets none. FR-PKV4 states that the
attach-time gather count for a `pagedMLA` layer is two per forward (latent and
pooled keys) over every prefill chunk and decode forward, and that both
buffers use the same physical block order. Refines SPEC-039-R004, R012, R014.
Change log v0.1.18 (2026-10-17): the FR-PKV12 GLM-5.3-Flash entry keys on
catalog model id `zai-org/glm-5.3-flash` plus `Glm5NextForConditionalGeneration`.
The FR-PKV13 `glm5_next` sizing input is computed from the admitted config
and adds the next-N layer's cache (SPEC-048 R012): 1,003,257,856 bytes per
64k row with native MTP, 931,954,688 without. Selecting a per-family pool
block size (256 for `glm5_next`) remains IMPL work. No requirement changes.
Change log v0.1.17 (2026-10-17): FR-PKV12 gains the `glm5_next` mixed
topology (`MambaCache` on `linear_attention` layers, `pagedMLA(kpool:)` on
`deepseek_sparse_attention` layers) and a SPEC-first allowlist entry keyed by
`Glm5NextForConditionalGeneration` (the `architectures[0]` of
`Jundot/GLM-5.3-Flash-oQ4e-mtp` @ `36defc5042d92a992a7948e83d6f110b8df69329`).
The entry advertises nothing until its AC-20 fixture and attach-time
parity/isolation evidence are recorded. FR-PKV3 keeps the kernel identifier
and gives `glm5_next` the parity label `glm5-next-mla-parity-v1`. FR-PKV4 adds
the latent/pooled-key fixture rules. The attach probe for a sparse-attention
family is at least `index_topk + 2 × block_size_tokens` prompt tokens so the
indexer's sparse selection runs. FR-PKV15 names the `pagedMLA` transactional
components. No other family is admitted; refines SPEC-039-R003, R004, R012,
R013, and R015.
Change log v0.1.14 (2026-10-01): FR-PKV12 admits the exact
`openai/gpt-oss-120b` identity with `GptOssForCausalLM` in the artifact's
`config.json` architectures. Evidence is recorded in
`docs/evidence/2026-10-01-1780-gpt-oss-120b-evidence.md`: Mac Studio (`Mac15,14`),
isolated lab binary, 1024-token prefill, 48-token parity,
`standalone=[true,true]`, `batched=[true,true]`, isolation pass, replay pass,
drain pass. stdout SHA-256:
`ca05b28d8cbbb55fd1db530109a0c8e1c7de782149bb127a89607036f2013f0e`;
stderr SHA-256:
`648b75892ed8b47023fe253cf3874dacd0c25582e82c6ecb7d1ed32942d58b87`.
This does not admit `gpt-oss-20b`, path-only aliases, or the `gpt_oss` family.
Change log v0.1.13 (2026-10-01): keep=0 `RotatingKVCache` measurement support
now mirrors upstream rotating-cache presentation instead of relying on a
full-history attention surface. The paged store MAY retain full history for
materialization/accounting, but attention MUST see only the rotating-equivalent
suffix (`window - 1` prior tokens plus the incoming chunk). Masks are computed
against that presentation. This revision alone was measurement support, not a
serving-identity admission.
Change log v0.1.10 (2026-09-29): the paged shared-forward backend recognizes
keep=0 `RotatingKVCache` layers as a third cache kind and pages them as full
history with a windowed causal mask, including single-token decode. `keep>0`
sink-token rotating caches stay unrecognized. Isolated `msb-throughput` may
drive the layout. Production attach remains fail-closed unless a later
revision admits an exact measured sliding-window identity. `gpt_oss` family
recognition is not cache-class admission. Refines SPEC-039-R012; does not
broaden the allowlist.
Change log v0.1.12 (2026-09-30): FR-PKV13/FR-PKV12 references to SPEC-038
acceptance now include the SPEC-023 signed CB policy feed as a distribution
surface for exact FR-CB10 coverage. Descriptor membership and attach probes
remain necessary but insufficient for production authorization.
Change log v0.1.9 (2026-09-28): FR-PKV12 admits the measured
`qwen/qwen3.5-27b`, `qwen/qwen3.5-35b-a3b`, and `qwen/qwen3.8-27b` identities.
Each passed exact 48-token serial/shared-forward parity at prompt lengths 511,
512, and 513 using the production 512-token partition, plus isolation, replay,
drain, usage, and rows=8 throughput gates. No family-wide admission is added;
refines SPEC-039-R012.
Change log v0.1.8 (2026-09-28): FR-PKV12 mixed-layout exception becomes an explicit per-identity allowlist; admits the measured `qwen/qwen3.6-35b-a3b` MoE hybrid alongside `qwen/qwen3.6-27b`. The same-architecture `qwen3.5` (dense + MoE) and `qwen3.8-27b` hybrids failed measured batched token parity and stay excluded. No new requirement; refines SPEC-039-R012.
Change log v0.1.7 (2026-09-27): FR-PKV15 defines the per-row transactional
checkpoint/stage/commit/rewind primitive required by SPEC-048 native-MTP
verification. It does not admit sliding-window caches or broaden persistence.
Decision source: `docs/research/RESEARCH_232_ADDENDUM_PAGED_REDECISION_2026-07-29.md` plus the verified spike sequence `SPIKE_PAGED_ATTN_PHASE0_RESULT_2026-07-29.md` (`e5ded571`), `SPIKE_PAGED_ATTN_PHASE2_RESULT_2026-07-29.md` (`acc30b1e`), and `SPIKE_PAGED_ATTN_PHASE3_MOE_RESULT_2026-07-29.md` (`da21af53`).
Audit history: three-lane codex SPEC audit (code / security / architect). Convergence and any carried LOW/INFO findings are recorded in the SPEC PR body and `audits/2026-07-29/SPEC-039-rN-audit.md`.

## 1. Purpose and scope

Define the provider-local paged KV cache and paged-attention engine that gives
a Mac a **correctness-preserving paged KV residency** layout for its inference
engine. This is **memory-servability** infrastructure: it changes KV residency
and memory layout inside the provider inference engine, not buyer-visible
billing, receipts, request schemas, model identity, or settlement.

**Scope of the v0.1 claim (proven vs deferred).** v0.1 claims only
correctness-preserving paged *residency*: KV is stored in non-contiguous
physical blocks and gathered back into logical order before attention. The
v0.1 default **gather-feeds-SDPA** mode (FR-PKV3) materializes a transient
**contiguous** K/V copy per attention op before calling stock SDPA, so v0.1
does **not** claim an attention-time peak-memory reduction; that peak-memory
win requires the fully-fused paged-attention op, which is deferred (out of
scope below; FR-PKV3). Framed honestly: **fp16 KV at batch size 1 is the
correctness-proven foundation of this engine, not its servability payoff.** The
throughput payoff comes from continuous batching (SPEC-038) sharing one paged
pool across rows; the peak-memory payoff comes from quantized KV (future). Both
are built on top of the exact-parity correctness this SPEC proves. The
servability envelope this residency layout unlocks over the stock contiguous
path — which model/context sizes fit on the 32 GB live-30B envelope that stock
cannot — is a normative define-and-record obligation (FR-PKV13), not a v0.1
performance claim.

**Serving-path honesty.** This SPEC deliberately separates three surfaces:
(1) the **parity scaffold**, where gather-feeds-SDPA proves block tables,
logical ordering, allocator invariants, descriptor admission, and exact fp16
parity; (2) a **production serving path**, which may consume the same
descriptor, allocator, block-table handle, and FR-PKV10 materialize/retain
primitives but MUST pass the recorded overhead ceiling and SPEC-038 packaged
serving gate before real traffic; and (3) a future **fully-fused or
block-aware paged-attention path**, which is the performance class used by
mature paged-attention systems but is explicitly out of scope until a later
SPEC/IMPL revision. A gather-every-step path that is correct but too slow is
valid proof evidence; it is not sufficient production enable evidence.

The v0.1 engine is additive on macprovider's pinned production stack,
`mlx-swift-lm 3.31.4` -> `mlx-swift 0.31.4`. It MUST NOT require a fork of
`mlx` or `mlx-swift` for the default path. The verified non-forking injection
surface is a `PagedKVCache` conforming to `mlx-swift-lm`'s public `KVCache`
protocol and passed through `model(_:cache:)`, so the existing model attention
modules continue to apply RoPE, GQA/MQA grouping, and causal masking.

This SPEC stands alone. It is useful at batch size 1 because paging changes KV
residency and gives the provider an explicit, hard-bounded KV pool plus the
consumer-facing block-table primitives (FR-PKV10) that SPEC-024 cross-turn
cache reuse and SPEC-038 continuous batching consume. SPEC-038 continuous
batching is a consumer of this engine, not a prerequisite.

In scope for v0.1:

- A provider-owned `PagedKVCache` for the production fp16 KV path.
- Fixed-size physical KV blocks, per-sequence block tables, and a Swift block
  allocator with allocation, free-list, eviction, and reclaim semantics.
- A custom Metal kernel registered through public `MLXFast.metalKernel`,
  used as the v0.1 parity/fail-safe scaffold to gather paged, non-contiguous
  KV into logical order before feeding stock
  `MLXFast.scaledDotProductAttention`.
- Exact greedy-argmax parity gates against the stock contiguous fp16 path on
  dense and MoE models.
- Default-off, provider-local activation with fail-safe fallback to the stock
  contiguous cache path.
- Deliberate packaging of the MLX `default.metallib` resource required by
  Metal-backed MLX execution.

Out of scope for v0.1:

- Any change to LOCKED SPEC-015 receipts, SPEC-024 cache billing semantics,
  SPEC-005 billing arithmetic, buyer API response schemas, or settlement.
- Any buyer-visible receipt, usage, or model identity field identifying paged
  KV, block tables, kernel mode, or allocator state.
- Paged **quantized** KV. `kvBits` is a distinct numerical surface and needs
  its own path targeting `QuantizedKVCacheProtocol` /
  `quantizedScaledDotProductAttention`.
- A fully-fused paged-attention op replacing SDPA. The spike proved numerical
  feasibility at production dimensions, but installing it requires a light
  `mlx-swift-lm` fork of internal attention/helper code and is optional
  future work.
- Cross-provider or **cross-conversation** block sharing, global
  content-addressed KV deduplication, or buyer-controlled block residency.
  This exclusion is scoped to sharing blocks *between distinct conversations*
  and to buyer-directed residency control. It does **not** exclude
  **same-conversation** retain-and-reattach of a sequence's own blocks across
  turns, nor materializing a sequence's own block table into a standalone
  contiguous cache: those are the normative FR-PKV10 consumer primitives that
  keep SPEC-024 cross-turn cache reuse eligible and are explicitly in scope.
- Any cross-buyer, cross-account, global-prefix, salted-prefix, or
  content-addressed prefix-sharing policy. A future broader sharing design MUST
  specify tenant/account scope, salt/key derivation, privacy disclosure,
  receipt/billing attribution, purge semantics, and cache-hit observability
  before any implementation can serve real traffic.
- Continuous-batching scheduling, admission, row lifecycle, per-request
  accounting under a shared forward, and MoE expert dispatch under batching
  (SPEC-038 territory).
- Runtime offload to SSD/remote memory, LRU eviction policy under multi-request
  pressure, priority-aware cache eviction, preemptive evict-and-recompute, and
  disaggregated prefill/decode cache transfer. FR-PKV2 exposes the allocator
  mechanism; these policies are future SPEC-038/SPEC-039 work.

## 2. Dependencies and authority

- **SPEC-001** — provider binary/config surface. This SPEC consumes provider
  configuration and packaging authority without changing the wire protocol.
- **SPEC-010** — model catalog identity. Paged residency MUST preserve the
  served `model_sha256`, tokenizer identity, and model/cache compatibility
  envelope.
- **SPEC-015** — LOCKED receipts. Untouched; paged KV MUST NOT add or alter
  any receipt field.
- **SPEC-024** — provider prefix-cache billing isolation. Untouched; paged KV
  changes residency/layout only and MUST preserve `cached_prompt_tokens`
  computation wherever SPEC-024 reuse is otherwise eligible.
- **SPEC-037** — KV survival across restarts. SPEC-039 **exposes** paged
  layout metadata that a SPEC-037 implementation **MAY** consume if paged KV
  becomes the resident in-memory layout; the decision whether SPEC-037 MUST
  consume the paged layout (vs. keeping its serial layout flag-isolated from
  persistence, SPEC-037 §8) belongs to the SPEC-037 owner, not to this SPEC
  (FR-PKV9).
- **SPEC-038** — continuous batching. SPEC-038 consumes this engine when it
  needs per-sequence block tables under a shared scheduler; SPEC-039 MUST NOT
  depend on SPEC-038.

SPEC-039 owns the authority domain `paged-kv-attention`: the provider-local
paged KV layout, block-table contract and validation, physical-block allocator
semantics, the machine-readable capability descriptor and cache-class
allowlist, the consumer-facing cache-extraction / same-conversation retention
primitive, paged-gather kernel mode, optional fused-op boundary, fp16
correctness gate, quantized-KV scope boundary, fail-safe fallback, operator
config surface, servability/sizing obligation, and metallib packaging
invariant.

## 3. Terms

| Term | Meaning |
|---|---|
| Stock contiguous path | The existing `KVCacheSimple` / contiguous cache path feeding stock `scaledDotProductAttention`. |
| Paged KV cache | A provider-owned `KVCache` implementation whose logical per-sequence K/V tensors are stored in fixed-size physical blocks. |
| Physical block | A fixed-capacity K/V storage unit in the provider-local KV pool. |
| Block table | Per-sequence logical-block-index to physical-block-id map, with a valid-token count for the tail block. |
| Logical KV order | The token order the model would observe if all KV were contiguous. |
| Gather-feeds-SDPA mode | The v0.1 default: a custom Metal gather restores logical KV order and stock SDPA computes attention. |
| Parity scaffold | The gather-feeds-SDPA proof/fallback surface used to validate logical order, allocator invariants, descriptor admission, and exact fp16 parity. It can prove correctness even when its overhead is too high for production throughput. |
| Production serving path | A measured path allowed to serve real traffic only after FR-PKV13 overhead evidence and SPEC-038 real-serving gates pass. It may consume SPEC-039 descriptors, handles, and FR-PKV10 primitives without claiming the parity scaffold itself is performant. |
| Fully-fused mode | Optional future path where one paged-attention op gathers, masks, softmaxes, and accumulates values without feeding stock SDPA. |
| fp16 KV path | The production/default provider KV dtype path when `kv_bits` is unset. |
| Quantized KV path | A `kvBits` cache path using quantized weights/scales/biases and quantized SDPA. |
| Residency optimization | A provider-local memory/layout optimization that may change which contexts fit but not receipt, usage, billing, or settlement semantics. |
| Capability descriptor | The engine's machine-readable advertisement of what it can serve: block size, supported model families, allowed cache classes, KV dtype, and MoE-dispatch support (FR-PKV11). |
| Cache extraction | The engine operation that materializes one sequence's paged block table into a standalone contiguous `KVCache` in logical token order (FR-PKV10). |
| Same-conversation retention | Retaining a sequence's own physical blocks between its turns and reattaching them to a new decode, preserving SPEC-024 token-granular LCP/trim, without sharing blocks across conversations (FR-PKV10). |
| Block-table handle | The engine-issued reference a consumer holds for one sequence's block table; the engine allocates the physical blocks, the consumer binds/extends/releases through the handle (FR-PKV2, FR-PKV10). |
| Broader prefix sharing | Any reuse beyond the same conversation's own blocks: cross-conversation, cross-buyer, cross-account, global content-addressed, or salted-prefix sharing. Not in v0.1. |
| Paged MLA layout (`pagedMLA(kpool:)`) | The `glm5_next` sparse-attention layer layout (v0.1.17): one paged MLA latent buffer (`[B, 1, T, kv_lora_rank]`, token stride `kv_lora_rank`) plus one paged pooled-indexer-key buffer (one key of `index_head_dim` per `kpool` tokens), both addressed by the sequence's single block table. The not-yet-complete pool window (fewer than `kpool` tokens of indexer keys and gate scores) is row-local auxiliary state, not paged. |
| Paged indexed-KV layout (`pagedIndexedKV`) | The `minimax_m3` block-sparse attention layer layout (v0.1.28): paged keys and values (`[B, kv_heads, T, head_dim]`) plus one paged single-head lightning-indexer key buffer (`[B, 1, T, sparse_index_dim]`, one key per token), all three addressed by the sequence's single block table. |
| Paged Qwen4-Exp layout (`pagedQwen4ExpKV`) | The `qwen4_exp` QSA attention layer layout (v0.1.36): paged keys and values (`[B, kv_heads, T, head_dim]`) plus one paged single-head QSA indexer raw-key buffer (`[B, 1, T, indexer_head_dim]`, one key per token), all three addressed by the sequence's single block table. |
| Sparse-attention family | A family whose attention layers select a top-`index_topk` subset of prior positions through an indexer once the context exceeds `index_topk`, and attend densely below it (v0.1.17: `glm5_next`). |
| KV offload | Moving KV blocks outside the resident unified-memory pool (SSD, remote memory, or another process). Not in v0.1. |

## 4. Normative requirements

Requirement IDs `SPEC-039-R001`..`R015` are the conformance units; FR labels
below are the prose anchors. MUST / MUST NOT / SHOULD are RFC-2119 normative.

### FR-PKV1 — public KVCache injection seam (SPEC-039-R001)

The v0.1 default path MUST inject paged KV by providing a `PagedKVCache` that
conforms to `mlx-swift-lm`'s public `KVCache` protocol and is passed to
`model(_:cache:)`. It MUST NOT require subclassing or replacing internal
attention modules, forking `mlx`, or forking `mlx-swift` for the default
gather-feeds-SDPA path.

`PagedKVCache` MUST be architecture-general for model families that funnel
attention through `MLXLMCommon.attentionWithCacheUpdate` and the `KVCache`
protocol. The same cache implementation MUST cover dense Llama/Qwen-family
models and MoE models whose attention path uses ordinary per-layer
`KVCacheSimple`-equivalent caches. Architecture-specific code MAY exist only
as an explicit compatibility adapter for a model family with a different
public cache contract; it MUST NOT be the default injection mechanism.
The `glm5_next` sparse-attention layers use such an adapter (v0.1.17): the
pinned model consumes its own `GLM5NextAttentionCache` (MLA latent plus pooled
indexer keys) rather than `attentionWithCacheUpdate`, so the `pagedMLA(kpool:)`
adapter (FR-PKV12) stores that cache's latent and pooled keys in paged blocks
and hands the model logical-order arrays through the same cache contract. The
model's MLA projection, indexer scoring, top-k selection, sparse attention,
and logits stay on the unmodified model path.

The cache MAY reshape or gather K/V internally, but it MUST leave RoPE,
GQA/MQA mapping, causal masks, and logits computation to the unmodified model
path in v0.1.

### FR-PKV2 — paged storage and block allocator (SPEC-039-R002)

The engine MUST store K/V in fixed-size physical blocks managed by a
provider-local allocator. A v0.1 implementation MUST define one configured
`block_size_tokens` for a resident cache pool at activation time; all
sequences in that pool use the same block size until the pool is recreated.
The block size MUST be a positive integer selected before serving begins and
recorded in compatibility metadata for tests, telemetry, and any persistence
consumer.

Each resident paged pool MUST also have a hard configured capacity, expressed
as `max_physical_blocks`, `max_pool_bytes`, or an equivalent bound from which
both are derivable. The capacity MUST be selected before serving begins,
recorded in diagnostics and acceptance fixtures, and enforced before request
admission or GPU dispatch. The allocator MUST reserve the blocks needed for a
sequence extension before that extension can become buyer-visible. Capacity
exhaustion MUST produce a reason-coded preflight failure or stock-contiguous
fallback before any partial response, usage accounting, receipt construction,
or unreclaimable paged state is emitted. It MUST NOT rely on Swift, MLX, or
Metal out-of-memory failure as the capacity-control mechanism.

For every active sequence, the block table MUST map logical block indices
`0..<ceil(sequence_kv_tokens / block_size_tokens)` to physical block IDs in
logical order. The last logical block MUST carry the count of valid tokens.
Attention code MUST treat bytes beyond that valid-token count as unreadable
padding. A block table with a missing physical block, duplicated physical
block for writable sequence state, out-of-range block ID, negative logical
length, or valid-token count outside `1...block_size_tokens` for a non-empty
tail MUST be rejected before GPU dispatch.

The allocator MUST maintain an explicit free list or equivalent exact free
set, allocate whole physical blocks, and reclaim whole physical blocks only
after no live sequence table references them. Reclaim is **mechanism only**:
the engine MUST NOT reclaim any physical block that is referenced by an
in-flight decode step, and the eviction/reclaim **policy** (which sequence's
blocks to reclaim under pressure, and when) is deferred to the consumer —
SPEC-038 owns it under batching. The engine exposes eviction as a
sequence-scoped mechanism only, unless a future SPEC defines safe subsequence
or shared-prefix ownership. A failed allocation MUST either trigger a
reason-coded fallback to the stock contiguous path before paged state becomes
visible, or fail preflight with a reason-coded error; it MUST NOT produce
partial paged state.

**Ownership boundary (engine vs. consumer).** The engine owns physical-block
allocation, the free list, block-table validation, and issues block IDs and a
per-sequence block-table handle; the verb **"allocate"** is reserved for the
engine. A consumer (e.g. the SPEC-038 scheduler) owns the per-request
logical→physical mapping *lifecycle* — request allocation, bind, extend,
release — through the engine-issued handle; it MUST NOT reach past the handle
into free-list or block-storage internals.

**Concurrency model.** All allocator state transitions (allocate, free,
reclaim, block-table validation) MUST be serialized by a single-driver
isolation domain (a single Swift actor or equivalent single-owner domain), so
no two callers mutate the free list or a block table concurrently.

**Default pool capacity.** When `max_physical_blocks` is not set explicitly,
serve MUST size the pool before serving begins so its token capacity is `>=`
the provider's advertised `max_context_tokens` (`max(1024,
ceil(max_context_tokens / block_size_tokens))`, clamped to the resolver
maximum). An explicit operator value MUST be used as given. A capacity
rejection at admission MUST be logged with the request's prompt and output
reservation and the pool capacity.

**Batch-size-1 pool sizing (mid-stream exhaustion structurally impossible).**
At batch size 1 the resident paged pool capacity MUST be `>=` the worst-case
single-sequence context the request may reach: admission MUST reject at
preflight (reason-coded) when the request's `max_tokens` (prompt + generated
ceiling) cannot be guaranteed to fit within the pool for that lone sequence.
Because the whole worst-case footprint is reserved at preflight, a batch-1
sequence can never run out of blocks mid-decode; block-pool exhaustion is a
preflight/pre-first-token condition, not a mid-stream one (FR-PKV7). Behavior
of block-extension failure under a *shared* pool with multiple rows is a
SPEC-038 scheduler concern (admission back-pressure plus request-local
failure), not an engine mid-stream partial-response path.

### FR-PKV3 — paged-attention kernel modes (SPEC-039-R003)

The v0.1 normative proof mode is **gather-feeds-SDPA**. The implementation
MUST register a custom Metal kernel through public `MLXFast.metalKernel` that
reads K/V from non-contiguous physical blocks via block tables and emits
logical contiguous K/V tensors for stock
`MLXFast.scaledDotProductAttention`. The kernel inputs MUST include enough
shape, block-size, and valid-length information to prevent reading invalid
tail padding or unassigned blocks. The gather output dtype MUST match the
stock fp16 KV path.

The gather kernel MUST NOT change attention math. It reorders storage only:
RoPE'd keys, grouped heads, causal masking, scale, softmax, and value
accumulation remain owned by the existing model/SDPA path.

**`pagedMLA` (v0.1.17).** The `glm5_next` latent and pooled-key buffers use the
same registered kernel, `macprovider_paged_kv_gather_v1`, with no new kernel
and no new kernel identifier. The latent gather runs with
`block_size_tokens` and token stride `kv_lora_rank` (512 for the admitted
identity); the pooled-key gather runs with block size
`block_size_tokens / index_kpool` and token stride `index_head_dim` (128).
Both read the same physical block IDs in the same logical order. The gathered
arrays feed the model's own MLA sparse attention and indexer instead of stock
SDPA; that path, not the gather, owns latent up-projection, indexer scores,
top-k selection, the tail-window selection, masking, and softmax. The
runtime parity label for a `glm5_next` tuple is `glm5-next-mla-parity-v1`, so
SPEC-038 FR-CB10 coverage and the SPEC-023 CB policy can never carry a
`glm5_next` result onto an `sdpa-parity-v1` tuple or the reverse. The Metal
library SHA-256 and kernel identifier in that runtime identity are unchanged
by this revision.

**`pagedIndexedKV` (v0.1.28).** The `minimax_m3` keys, values and indexer
keys use the same registered kernel, `macprovider_paged_kv_gather_v1`, with
no new kernel and no new kernel identifier. All three gathers run with
`block_size_tokens` (one indexer key per token, token stride
`sparse_index_dim`, 128 for the admitted identity) and read the same physical
block IDs in the same logical order, so the attach-time gather count for a
`pagedIndexedKV` layer is three per forward. The gathered arrays feed the
model's own block selection and attention; that path, not the gather, owns
indexer scores, block top-k, the local block, masking and softmax. Each row
of a shared forward selects blocks and attends against its own cache, as its
serial run does; the shared forward batches only the projections and MoE. The
runtime parity label for a `minimax_m3` tuple is
`minimax-m3-indexed-kv-parity-v1`.

**`pagedQwen4ExpKV` (v0.1.36).** The `qwen4_exp` keys, values and QSA
indexer raw keys use the same registered kernel,
`macprovider_paged_kv_gather_v1`, with no new kernel and no new kernel
identifier. All three gathers run with `block_size_tokens` (one indexer key
per token, token stride `indexer_head_dim`) and read the same physical block
IDs in the same logical order, so the attach-time gather count for a
`pagedQwen4ExpKV` layer is three per forward. The model writes a forward's
attention keys before its indexer keys; the indexer keeps its own token count
between the two writes, as the serial `Qwen4ExpAttentionCache` does. The
gathered arrays feed the model's own QSA path, which owns block pooling,
block scores, top-k, the own partial block, masking and softmax. Each row of
a shared forward selects blocks and attends against its own cache, as its
serial run does; the shared forward batches only the projections and MoE.
The runtime parity label for a `qwen4_exp` tuple is
`qwen4-exp-qsa-indexed-kv-parity-v1`.

**Production-throughput boundary.** A gather-every-step path MAY satisfy
correctness, descriptor, allocator, and fail-safe proof obligations, but it is
not automatically production serving evidence. If measured gather overhead
exceeds the FR-PKV13 recorded ceiling for a target tuple, paged mode MUST NOT
serve real traffic on that tuple through that path. SPEC-038 MAY consume
SPEC-039's descriptor, allocator, block-table handle, and FR-PKV10
materialize/retain primitives through another measured production path (for
example a compiled shared-forward path) only when that path preserves the same
fp16 logical-order, request-isolation, and overhead gates. That serving path
does not retroactively turn gather-feeds-SDPA into a performance claim.

A **fully-fused paged-attention op** MAY be added later for maximum
performance. That extension MAY require a light `mlx-swift-lm` fork because
the relevant attention modules/helpers are internal. It MUST NOT require an
`mlx` core fork. A fused-op implementation MUST pass the same acceptance
fixtures as gather-feeds-SDPA and MUST be explicitly mode-gated; it MUST NOT
silently replace the v0.1 default.

### FR-PKV4 — fp16 exactness invariant (SPEC-039-R004)

For the fp16 KV path, paged KV MUST be numerically exact against the stock
contiguous path for deterministic greedy generation. The acceptance gate is
exact greedy-argmax token parity over at least 32 generated tokens, with KV
exercised on every layer and every decode step. A passing test MUST prove the
paged kernel ran for every K and V cache update under test; a test that
bypasses paged gather is invalid.

The parity fixtures MUST exercise a **non-degenerate** paged layout, not a
single-block identity case: the context under test MUST span at least two
physical blocks (`>= N` blocks where `N >= 2` for the configured
`block_size_tokens`), the block table MUST use a **non-identity permutation**
(physical block IDs not in ascending logical order), and the 32+ token decode
MUST cross at least one block boundary (a tail block filling and a new block
being allocated mid-decode). A parity pass on a layout that never leaves the
first block, or whose block table is the identity permutation, does not
satisfy this gate.

The parity fixture set MUST include at least:

1. a dense Llama-family model;
2. a dense Qwen-family model or documented equivalent second dense
   architecture; and
3. a MoE Qwen3-family model matching the production attention/cache shape.

Any newly admitted model family beyond Llama/Qwen MUST add its own
environment-gated real-model fixture before the family is added to the
attach-time admission allowlist. For v0.1.2, the first additional admitted
family was `gpt_oss`, with a fixture over `gpt-oss-20b-MXFP4-Q8`; that 20b
fixture did not prove `gpt-oss-120b`. For v0.1.14,
`openai/gpt-oss-120b` adds its own exact-identity packaged-runtime evidence.
(v0.1.35) `google/gemma-4-12b-it` enters provisionally under the same rule:
its attach probes and FR-CB10 self-check are the evidence path. Other `gemma4`
artifacts, `glm4_moe`, `nemotron_h`, and other catalog families remain outside
the allowlist until they have equivalent FR-PKV4 evidence.

**`gpt_oss` sliding-window/full-attention class (v0.1.29).** For the FR-PKV12
`gpt_oss` mixed class, the oracle is the stock serial cache of each layer:
keep=0 `RotatingKVCache` on `sliding_attention` layers and `KVCacheSimple` on
`full_attention` layers. In addition to the rules above:

1. *Ring order.* A sliding-window layer's paged storage keeps full history,
   but the keys and values it presents to attention MUST be the
   rotating-equivalent suffix in the slot order the serial ring holds at the
   same point: after a multi-token update the window is temporal; each later
   one-token decode presents it rotated by the ring's write position. SDPA
   reduces keys in buffer order, so temporal order alone is not exact. Rows
   decoding in one lockstep batch each take their own rotation; a trim or
   state restore restarts the ring as the serial cold prefill to that length
   would.
2. *Crossing the window.* Exactness MUST hold for rows whose prompt is longer
   than the window, rows whose prompt is shorter and that cross it during
   decode, and chunked prefill whose last chunk crosses it. The decode under
   test MUST run past at least one full ring wrap (`window` decode steps after
   the crossing).
3. *Gate.* The attach-time proof below (48 exact greedy tokens after a
   513-token prompt in production chunks) already starts decode past a
   128-token window. The local fixture compares presented keys, values and
   decode attention outputs bit for bit against the serial caches, with the
   gather on a non-identity block order.

**`gemma4` sliding-window/full-attention class (v0.1.35).** The `gemma4`
mixed class follows the three `gpt_oss` rules above with the same oracle.
Its 1024-token window is longer than the 513-token proof, so the attach
proof's prompt is `max(513, sliding_window + 2 × block_size_tokens)` tokens
and decode starts past the window. The local fixture is a tiny random-weight
`gemma4_unified` model with the admitted layer kinds: rows whose prompts are
shorter than, equal to and longer than the window decode together past more
than one ring wrap, and each row's greedy tokens MUST equal bit for bit the
same row decoded alone on the paged backend and the stock serial caches.

**`glm5_next` latent / pooled-key fixture (v0.1.17, AC-20).** The `glm5_next`
family's fixture runs the exact admitted artifact (environment-gated, real
weights) and MUST satisfy all of the following in addition to the rules
above:

1. *One block table, two buffers.* The configured `block_size_tokens` MUST be
   a positive multiple of `index_kpool`; otherwise attach fails closed with
   `paged_fallback_allocator`. Logical block `j` of the latent buffer holds
   tokens `[j·b, (j+1)·b)` and logical block `j` of the pooled-key buffer
   holds the `b / index_kpool` pooled keys of exactly those tokens, at the
   same physical block ID. The fixture MUST prove both buffers are read
   through the same non-identity permutation.
2. *Non-degenerate span.* The prompt MUST be at least
   `index_topk + 2 × block_size_tokens` tokens (2560 for `index_topk` 2048 and
   the 256-token `glm5_next` block), so the context exceeds `index_topk`
   before decode begins, the indexer's dense bypass is off, and every decode
   step selects a strict subset of pooled windows. A fixture whose context
   never exceeds `index_topk` exercises only dense attention and does not
   satisfy this gate.
3. *Boundaries.* The decode MUST cross at least one latent block boundary and
   complete at least one pool window (`index_kpool` tokens) during decode, so
   a pooled key is appended to the paged buffer mid-decode.
4. *Coverage proof.* The gather MUST be shown to run for the latent and the
   pooled-key buffer of every `deepseek_sparse_attention` layer on every
   prefill chunk and decode step under test (v0.1.19: exactly
   `2 × sparse layers × (prefill chunks + decode forwards)` gather calls once
   the first pool window is complete, with the pooled-key buffer read through
   the same physical block order as the latent). `linear_attention` (KDA) layers
   stay on `MambaCache` and are not paged; their state is compared exactly
   under FR-PKV12's recurrent-row rules.
5. *Row-local window.* The incomplete pool window (pending indexer keys and
   gate scores, fewer than `index_kpool` tokens) is row-local state. It MUST
   be byte-equal to the stock cache's pending window after every step under
   test, and it MUST NOT be stored in or read from another row's blocks.
6. *Gate.* At least 48 exact greedy tokens against the stock
   `GLM5NextAttentionCache` path over the same prompt, prefilled in the
   production at-most-512-token chunks. The latent and pooled keys stay in the
   model's unquantized activation dtype; `kv_bits` remains unsupported
   (FR-PKV5).

The T3 single-stream evidence for this artifact
(`docs/evidence/glm53-flash-t3-parity-2026-10-16/`: native engine 256/256
greedy tokens against the reference at 1k, 8k, and 64k) proves the stock
`GLM5NextAttentionCache` path. It is the oracle for this fixture, not a
substitute for it.

The implementation MUST fail closed if parity is not established for a model
or cache class selected for paged mode. Tolerance-based tensor comparison MAY
be used as a diagnostic, but it is not a substitute for exact greedy token
parity in the acceptance gate.

### FR-PKV5 — KV dtype scope and quantized-KV boundary (SPEC-039-R005)

The v0.1 normative and production path is fp16 KV, matching provider behavior
when `kv_bits` is unset. Paged fp16 KV MUST target fp16 stock SDPA parity.

Quantized KV is out of scope for v0.1. A future paged-quantized cache MUST
target the quantized numerical surface, not fp16. It MUST conform to the
relevant quantized cache protocol, feed `quantizedScaledDotProductAttention`,
and gather quantized block tuples `(wq, scales, biases)` or their exact
library-equivalent representation. It MUST NOT reinterpret quantized K/V as
plain fp16 tensors, silently disable requested `kvBits`, or claim fp16 parity
as proof of quantized correctness.

If an operator enables paged KV while `kvBits` is configured before a
quantized paged path exists, the provider MUST route to the stock contiguous
path or fail preflight with an observable reason-coded result. Silent
quantization downgrade is forbidden.

**Family KV-quant default (v0.1.30).** "Configured" above means an explicit
operator `kv_bits`: config, environment, CLI or an adopted recommendation's
knob. The model-family default (T3-03, `KVQuantRecommendation`) is not a
configured value. It applies only to requests the provider serves on the
serial path; there it takes the place of an unset `kv_bits`, and is
recomputed for the loaded model after a warm swap. The paged-KV attach gate,
the continuous-batching capability and the FR-CB10 self-check's batched rows
MUST see only the explicit value, so a model with a family default and no
explicit `kv_bits` attaches fp16 paged KV. Its batched rows run fp16 KV (the
signed CB policy's `kv_dtype`), and its serially served requests keep the
family default. This is not a silent downgrade: no request had its
`kv_bits` requested, and each path keeps its own exact reference. The
FR-CB10 self-check's serial baseline is the serial path as served, family
default included.

**Families without a quantized-KV path (v0.1.33).** A family whose attention
the quantized-KV attention path cannot compute exactly has no family default
and MUST NOT serve with quantized KV. `gpt_oss` is such a family: its
attention sinks have no quantized-KV attention path. Its family default is
unset, so it serves fp16 KV on every path. An explicit `kv_bits` for a gpt-oss
model (config, environment, CLI or an adopted recommendation's knob) MUST fail
closed with reason `kv_bits_attention_sinks_unsupported`: serve preflight
rejects it when the configured model is gpt-oss, the model load rejects it,
and a warm swap or adoption to a gpt-oss target is refused before the runtime
leaves `ready`. The provider MUST NOT drop the requested `kv_bits` silently,
and MUST NOT serve quantized KV without the sinks. The family default is 8
for `gemma4` only.

### FR-PKV6 — provider-local default-off invariants (SPEC-039-R006)

Paged KV MUST be disabled by default. When disabled, provider behavior MUST
match the stock contiguous path in request schemas, response schemas, receipt
field set, usage computation, billing arithmetic, advertised model identity,
and observable buyer semantics.

When enabled, paged KV remains provider-local. It MUST NOT add a SPEC-015
receipt field, alter any existing SPEC-015 field computation, add a usage
field, change SPEC-024 `cached_prompt_tokens` semantics, alter SPEC-005
billing arithmetic, or expose block-table/kernel/cache-mode identity to
buyers. Non-receipt operator diagnostics MAY expose paged-mode status,
allocator capacity, fallback counts, and parity/packaging gate state.

The implementation MUST preserve served model identity: `model_sha256`,
served model ID, tokenizer identity, chat-template identity, and cache-class
compatibility metadata used by SPEC-010/SPEC-024/SPEC-037 gates. If paged
activation misses any compatibility or correctness gate, the provider MUST
fall back to the stock contiguous path or fail preflight before serving the
request in paged mode.

### FR-PKV7 — fail-safe fallback and observability (SPEC-039-R007)

Paged mode MUST be fail-safe. Any paged allocator, block-table validation,
kernel registration, kernel dispatch, metallib loading, model compatibility,
pool-capacity, or parity-gate failure MUST NOT corrupt resident stock cache
state and MUST NOT emit a buyer-visible partial response that mixes paged and
stock state.

For permissive policy, the runtime MAY route the affected request or resident
model to the stock contiguous path. For strict policy, it MAY fail preflight.
Both branches MUST emit an operator-observable, reason-coded result. A
configured paged mode MUST NOT silently become stock contiguous without such
operator observability.

**Fallback is a preflight / pre-first-token decision.** Reason-coded
stock-contiguous fallback and preflight rejection apply **before any
buyer-visible token, SSE frame, usage accounting, or receipt state** is
emitted for the request. There is no mid-stream fallback: once a request has
emitted its first token in paged mode, a subsequent engine failure MUST fail
the request closed through the normal terminal path and MUST NOT stitch paged
and stock output for one request. Because batch-1 pool footprint is fully
reserved at preflight (FR-PKV2), block-pool exhaustion cannot arise mid-stream
at batch size 1; multi-row shared-pool pressure is a SPEC-038 scheduler
concern.

Fallback MUST preserve cache isolation: paged physical blocks that were
allocated for a rejected or fallback-routed sequence MUST be reclaimed before
the sequence can be admitted again.

**Closed reason-code enum (exhaustive, normative — like SPEC-037 FR-KVP12).**
Every paged-mode fail-safe or fallback outcome MUST map to exactly one code in
this closed list; the IMPL MUST NOT invent additional codes without a SPEC
revision:

- `paged_fallback_cache_class` — cache class / `kv_bits` not on the paged
  allowlist (FR-PKV12);
- `paged_fallback_allocator` — allocation/block-table validation failure or
  pool exhaustion at preflight (FR-PKV2);
- `paged_fallback_kernel` — Metal kernel registration or dispatch failure
  (FR-PKV3);
- `paged_fallback_metallib` — the packaged MLX metallib (`mlx.metallib` or
  `mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib`) missing,
  version-mismatched, or undiscoverable (FR-PKV8);
- `paged_fallback_parity` — a required parity gate is not established for the
  selected model/cache class (FR-PKV4);
- `paged_fallback_identity` — a required served-model/cache compatibility
  identity input is unavailable or mismatched (FR-PKV6);
- `paged_fallback_quantized` — `kv_bits` configured with no paged-quantized
  path (FR-PKV5);
- `paged_preflight_reject` — strict-policy preflight rejection for any of the
  above (the strict-mode counterpart of a permissive fallback).

### FR-PKV8 — metallib packaging invariant (SPEC-039-R008)

The provider build and release path MUST package the MLX Metal library
required by the pinned MLX stack deliberately. The release ships it as
`mlx.metallib` (adjacent to the CLI binary, or under `Contents/MacOS/` in the
Malibu.app bundle) together with the mlx-swift resource bundle's
`mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib` — the names the
release-artifact checker accepts (`scripts/check-tier2-provider-artifact.sh`).
A plain `swift build` artifact MUST NOT be assumed to have regenerated or
bundled that resource, and the runtime metallib gate MUST probe those shipped
names (not only the bare `default.metallib`).

The acceptance suite MUST include a packaging check that exercises a
Metal-backed MLX operation in the packaged provider artifact, not only in an
Xcode or local development build. If the packaged metallib is absent,
version-mismatched, or not discoverable at runtime, paged mode MUST fail
closed before serving in paged mode.

### FR-PKV9 — SPEC-037 and SPEC-038 composition (SPEC-039-R009)

Paged KV is the resident memory layout authority for paged-mode inference.
SPEC-039 **exposes** the layout metadata a persistence consumer would need to
serialize paged resident state: at least the block size, logical length,
per-layer shape/dtype metadata, block-table version, allocator/pool
compatibility epoch, source MLX/MLXLM revision identities, served model
identity, tokenizer identity, cache class, and quantization scope. SPEC-039
does **not** mandate that SPEC-037 consume the paged layout. Whether SPEC-037
**MUST** consume this layout (materializing paged state into its opaque record)
or instead keep its serial layout **flag-isolated from persistence** — the
alternative SPEC-037 §8 already permits — is a decision reserved to the
SPEC-037 owner. If a SPEC-037 implementation does choose to consume the paged
layout, it MAY materialize paged state into its existing opaque record only
when doing so preserves SPEC-037's validation, promotion, purge, and rollback
invariants exactly, and any resulting break in SPEC-037 v1 round-trip
compatibility requires a new payload codec ID plus an ABI-epoch bump (never a
silent format change), consistent with SPEC-037 §8.

SPEC-038 continuous batching is a consumer of SPEC-039. A continuous-batching
scheduler MAY request allocation of, bind, extend, and release per-sequence
paged blocks through the engine-issued block-table handle (the engine performs
the underlying physical-block allocation and reclaim, FR-PKV2), but SPEC-039
MUST remain usable without SPEC-038 at batch size 1. SPEC-039 MUST NOT include
batch admission, row lifecycle, per-request usage under a shared forward, or
scheduler throughput claims. Those remain SPEC-038 authority.

### FR-PKV10 — cache-extraction / same-conversation retention primitive (SPEC-039-R010)

The engine MUST expose two **normative consumer-facing operations** over a
sequence's own block table, so a consumer (SPEC-038 scheduler for cross-turn
continuation, or the SPEC-024 conversation-cache path directly) can keep
cross-turn cache reuse eligible:

1. **Cache extraction (materialize).** Given a sequence's block-table handle,
   the engine MUST materialize that sequence's paged K/V into a **standalone
   contiguous** `KVCache` in exact logical token order, suitable for handoff to
   the stock contiguous conversation-cache path. The materialized cache MUST be
   byte-exact (fp16) against what the stock contiguous path would hold for the
   same token sequence.
2. **Same-conversation retain-and-reattach.** The engine MUST allow a
   sequence's own physical blocks to be **retained** past a decode's end and
   **reattached** to a subsequent decode of the *same conversation*, without
   copying through a contiguous cache.

Both operations MUST preserve **SPEC-024 token-granular LCP/trim semantics
exactly**: an extracted or reattached cache MUST support token-granular trim
where every KV layer trims exactly the requested count (a shortfall is a miss,
SPEC-024 FR-CI2/FR-CI3), including a trim at a **mid-block** boundary (the tail
block's valid-token count is adjusted, no whole-block rounding). These
operations are **same-conversation only**: they MUST NOT share, expose, or
reattach one conversation's blocks to a different conversation (the
cross-conversation exclusion in §1 stands), and they grant no buyer-controlled
residency.

**No broader sharing by implication.** FR-PKV10 is not a salted-prefix,
cross-buyer, cross-account, global content-addressed, or LRU prefix-cache
sharing authority. A future broader prefix-sharing design MUST define, in a
SPEC revision before implementation, the tenant/account scope, salt/key
derivation, hit/miss attribution, purge propagation, privacy disclosure,
receipt/billing effect, and diagnostic observability. Until that exists, any
attempt to reattach or expose blocks outside the same conversation MUST fail
closed before serving.

### FR-PKV11 — capability descriptor handshake (SPEC-039-R011)

The engine MUST advertise a **machine-readable capability descriptor** that a
consumer reads to decide whether a requested tuple can be served in paged mode.
The descriptor MUST include at least: `block_size_tokens`, supported model
families, the **allowed cache classes** (the FR-PKV12 allowlist), KV dtype
(fp16 in v0.1), and whether MoE expert-dispatch-shaped models are supported by
the paged path. The descriptor is the single source of truth for paged
capability: a consumer's activation predicate MUST be `requested tuple ∈
engine-advertised descriptor`, never a separately self-declared support matrix
that could drift from what the engine actually serves. The descriptor MUST be
derivable at attach time and MUST reflect the FR-PKV12 attach-time allowlist
result for the resident model.

Family identity MUST be derived from the resident model's `config.json`
metadata when available, using `model_type` / `architectures` rather than only
repository-name substrings. Malformed or unknown config metadata MUST NOT
expand support by guesswork: the resident tuple remains outside the descriptor
unless its canonical family label is in the explicit admission allowlist and
all runtime measurement gates pass.

**Row-owned pooled-family boundary (v0.1.23).** A descriptor MAY identify
`deepseek_v4` as a continuous-batching adapter whose compressed caches remain
row-owned in the pinned fork. That advertisement MUST distinguish its pool
cache kind from paged K/V and `pagedMLA`; it MUST NOT assert paged-gather
coverage or reuse either family's parity result. Allocator reservations MAY
provide conservative scheduler capacity bounds without implying that the
compressed tensors reside in physical K/V pages. The adapter still obeys
request identity, generation ownership, bounded admission, cancellation and
release rules. Buyer admission additionally requires the positive signed
policy entry in SPEC-038 FR-CB10; family recognition alone grants nothing.

### FR-PKV12 — cache-class allowlist and attach-time admission gate (SPEC-039-R012)

**DeepSeek V4 row-owned adapter (v0.1.23).** The `deepseek_v4` model's
`DeepseekV4PoolCache` topology MAY use the separate row-owned batching adapter
defined in FR-PKV11. This is not an addition to the paged-storage allowlist
below. The runtime MUST validate the resident model's cache count, layer
order, compression ratios and 128-token window against its configuration;
unknown or incompatible layouts fail safe to serial with an observable reason.
Each row MUST own its completed compressed pools, incomplete compression
windows, sliding attention window, pooled indexer and absolute offset. A
batched forward MUST reconstruct its inputs from the currently participating
rows and commit each result only to that row. Membership changes MUST NOT
carry packed peer state into another request, and ragged padding MUST NOT
become a row's cache history. Prefill MUST use SPEC-038 FR-CB2's reference
plan. The adapter's own exactness and leave/join probes MUST establish local
correctness before any capability grant; neither the generic paged-gather
probe nor GLM's paged-MLA evidence substitutes for this proof. This revision
does not grant retained cross-turn caches or native-MTP transactions to the
new family.
Ratio-0 layers use the validated sliding-window cache; ratio-4 and ratio-128
layers use `deepseekV4Pool(ratio:windowTokens:)`. A forward updates each
participating row's persistent caches directly. Whole-cache staging is not
required: a failed forward MUST invalidate the affected rows and MUST NOT
publish or reuse their partially advanced state. Shared decode is bounded
to 8 rows; the pipelined window follows SPEC-038 FR-CB2's commit-after-stop
rule. A stopped row with untrimmable lookahead MUST lose its entire cache;
no overshoot state may enter a retained or resumed request. The local window
stores keys only because this model uses the same tensor for keys and values.

At model attach, the engine MUST inspect the runtime `newCache()` class and the
`kv_bits` setting against a **paged allowlist**. The v1 allowlist is:
**non-rotating contiguous `KVCacheSimple`-equivalent, fp16, `kv_bits` unset.**
Mixed-layout support is an **explicit per-identity allowlist**, never a
family- or architecture-prefix generalization: an unmeasured variant (for
example a sliding-window Qwen layout) paged through the v0.1 gather-feeds-SDPA
path would produce wrong-but-billed tokens, so each admitted hybrid tuple MUST
be individually measured before it is added. The v1 allowlist is:

- `qwen/qwen3.6-27b` with `Qwen3_5ForConditionalGeneration` in the artifact's
  `config.json` architectures (dense hybrid decoder);
- `qwen/qwen3.6-35b-a3b` with `Qwen3_5MoeForConditionalGeneration` in the
  artifact's `config.json` architectures (MoE hybrid decoder; the paged path
  MUST additionally pass cross-row MoE expert-dispatch isolation).
- `qwen/qwen3.5-27b` with `Qwen3_5ForConditionalGeneration` in the artifact's
  `config.json` architectures (dense hybrid decoder);
- `qwen/qwen3.5-35b-a3b` with `Qwen3_5MoeForConditionalGeneration` in the
  artifact's `config.json` architectures (MoE hybrid decoder; the paged path
  MUST additionally pass cross-row MoE expert-dispatch isolation);
- `qwen/qwen3.8-27b` with `Qwen3_5ForConditionalGeneration` in the artifact's
  `config.json` architectures (dense hybrid decoder).
- `qwen/qwen3.8-27b-uncensored` with `Qwen3_5ForConditionalGeneration` in the
  artifact's `config.json` architectures (dense hybrid decoder; shares the base
  `qwen/qwen3.8-27b` topology, #2760).
- (v0.1.38) `radixark/daisyrose-27b` with
  `Qwen3_5ForConditionalGeneration` in the artifact's `config.json`
  architectures (dense hybrid decoder; artifact
  `mlx-community/DaisyRose-27B-4bit`).
- `openai/gpt-oss-120b` with `GptOssForCausalLM` in the artifact's
  `config.json` architectures (MoE sliding-window/full-attention decoder; the
  paged path MUST additionally pass cross-row shared-forward isolation).
  (v0.1.29) The entry also requires the exact `gpt_oss` class layout below.
- (v0.1.29, provisional, SPEC-first) `openai/gpt-oss-20b`, the catalog model
  whose verified artifact is `mlx-community/gpt-oss-20b-MXFP4-Q8`, with
  `architectures == ["GptOssForCausalLM"]` and `model_type` `gpt_oss` in the
  artifact's `config.json` (MoE sliding-window/full-attention decoder; the
  paged path MUST additionally pass cross-row MoE expert-dispatch
  isolation). It uses the `gpt_oss` class below. The code entry keys on the
  catalog model id plus the exact `architectures` array; a path-only alias,
  another gpt-oss artifact or a config that does not yield the exact layout
  fails closed. This exception permits evaluation by the real attach-time
  parity and isolation probes and the automatic FR-CB10 self-check; it is
  not parity evidence, a signed grant or production qualification, and
  attach fails closed until those gates pass.
- (v0.1.35, provisional, SPEC-first) `google/gemma-4-12b-it`, the catalog
  model whose verified artifact is `Jundot/gemma-4-12B-it-oQ8e-mtp`, with
  `architectures == ["Gemma4UnifiedForConditionalGeneration"]` and top-level
  `model_type` `gemma4_unified` in the artifact's `config.json` (dense
  sliding-window/full-attention decoder; no MoE dispatch proof applies). It
  uses the `gemma4` class below. The code entry keys on the catalog model id
  plus the exact `architectures` array; a path-only alias, another Gemma 4
  artifact or a config that does not yield the exact layout fails closed. The
  exception has the same scope as the `openai/gpt-oss-20b` one: it permits
  evaluation by the real attach-time parity and isolation probes and the
  automatic FR-CB10 self-check, and is not parity evidence, a signed grant or
  production qualification.

**`gpt_oss` mixed class (v0.1.29).** The runtime cache identity is `mixed`.
The topology is exactly one cache per decoder layer, in `layer_types` order:
keep=0 `RotatingKVCache` with `maxSize == sliding_window` at every
`sliding_attention` index (`slidingWindow(windowTokens: sliding_window)`) and
`KVCacheSimple` at every `full_attention` index (`pagedAttention`). When
`layer_types` is absent the layout is the model's default, sliding at even
indices and full at odd ones, and `num_hidden_layers` MUST be even.
`layer_types` MUST have `num_hidden_layers` entries drawn only from those two
types, with at least one of each, and `sliding_window` MUST be positive. Both
kinds page on the row's one block table through
`macprovider_paged_kv_gather_v1`; no other kernel is used. A sliding-window
layer stores full history and presents the rotating-equivalent suffix in
serial ring order (FR-PKV4). The parity label is `sdpa-parity-v1`. A
different count, order, window, a keep>0 sink-token layer, a recurrent layer
or any other cache kind fails closed with `paged_fallback_cache_class`.

**`gemma4` mixed class (v0.1.35).** The runtime cache identity is `mixed`.
The layout comes from `text_config`, which MUST have `model_type`
`gemma4_unified_text`, an explicit `layer_types` array, and
`num_kv_shared_layers` present and equal to 0, so every decoder layer owns
one cache (the pinned model builds caches only for layers below
`num_hidden_layers - num_kv_shared_layers`, and defaults that count to 20).
Within `text_config`, the `gpt_oss` class rules above set the topology:
keep=0 `RotatingKVCache` with `maxSize == sliding_window` at every
`sliding_attention` index and `KVCacheSimple` at every `full_attention`
index, `layer_types` of `num_hidden_layers` entries with at least one of
each, and a positive `sliding_window`. The admitted artifact has 48 layers,
five sliding then one full, repeating, and a 1024-token window. Kernel,
parity label, ring order and fail-closed cases are the `gpt_oss` class's.
- (v0.1.17, SPEC-first) the GLM-5.3-Flash identity `zai-org/glm-5.3-flash`
  (catalog key from v0.1.18), the catalog model whose verified artifact is `Jundot/GLM-5.3-Flash-oQ4e-mtp` @
  `36defc5042d92a992a7948e83d6f110b8df69329`, with
  `architectures[0] == "Glm5NextForConditionalGeneration"`, top-level
  `model_type` `glm5_next`, and `text_config.model_type` `glm5_next_text` in
  the artifact's `config.json` (KDA/DSA MoE hybrid decoder; the paged path
  MUST additionally pass cross-row MoE expert-dispatch isolation). The code
  entry keys on that exact `architectures[0]` value plus the catalog model
  id; a path-only alias, another `glm5_next` artifact, or a config whose
  `architectures` array differs fails closed. The entry MUST NOT advertise
  the tuple in the FR-PKV11 descriptor until the AC-20 fixture, the attach
  proof below, and row-isolation, replay, and drain evidence for this exact
  identity are recorded under `docs/evidence/`; until then attach fails
  closed with `paged_fallback_parity`. (v0.1.20) Evidence recorded under
  `docs/evidence/glm53-flash-t4-2026-10-17/` (README lists each record).
- (v0.1.27) the abliterated GLM-5.3-Flash identity
  `zai-org/glm-5.3-flash-abliterated`, the catalog model whose verified
  artifact is `grant-ai/GLM-5.3-Flash-Abliterated-MLX-4bit` @
  `cbf4e8bd80e9227aa0a60c19b550bef6b390c04c`, with the same
  `architectures[0]`, `model_type` and `text_config.model_type` requirements
  as the entry above, keyed the same way (catalog model id plus exact
  `architectures[0]`). Evidence: `docs/evidence/glm53-abliterated-2026-11-01/`.
- (v0.1.31; evidence v0.1.32) the uncensored GLM-5.3-Flash identity
  `zai-org/glm-5.3-flash-uncensored`, the catalog model whose verified
  artifact is `Solstice-AI/GLM-5.3-Flash-UNCENSORED-mlx-oQ4e-DFlash2` @
  `bff40d24efb689d33e094083ce4a5d6835601730`, with the same
  `architectures[0]`, `model_type` and `text_config.model_type` requirements
  and the same keying. Evidence: `docs/evidence/solstice-cb-283-2026-11-10/`
  (attach proof, MoE expert-dispatch isolation, scheduler leftovers and
  msb-throughput on the signed CLI 1.8.283). A signed CB policy entry names it.
- (v0.1.40) the Sage S2.1 Flash identity `hygaard/sage-s2.1-flash-oq4e-mtp`,
  the catalog model whose verified artifact is
  `Hygaard/Sage-S2.1-Flash-oQ4e-mtp` @
  `a972e256db2553562bd718e677d100089aca5fce` (snapshot-manifest `d59ecd85…`),
  with the same `architectures[0]` (`Glm5NextForConditionalGeneration`),
  `model_type` and `text_config.model_type` requirements and the same keying.
  Evidence: `docs/evidence/sage-s2.1-flash-intake-2026-11-26/`
  (batched-versus-serial parity PASS, Studio run `20261124T104526Z`). No signed
  CB policy entry names it yet.
- (v0.1.28, provisional, SPEC-first) the MiniMax M3.1 Flash identity
  `minimaxai/minimax-m3.1-flash`, with
  `architectures == ["MiniMaxM3SparseForConditionalGeneration"]` and top-level
  `model_type` `minimax_m3_vl` in the artifact's `config.json` (block-sparse
  MoE decoder, served on its text path; the paged path MUST additionally pass
  cross-row MoE expert-dispatch isolation). `text_config` MUST set
  `sparse_attention_config.use_sparse_attention` true with
  `sparse_attention_freq` 1 at every one of its `num_hidden_layers` layers,
  and positive `sparse_block_size` and `sparse_topk_blocks`. The code entry
  keys on the exact `architectures` array plus the model id; a path-only
  alias, another artifact id, a dense layer or a different `architectures`
  array fails closed. The runtime topology is exactly one `pagedIndexedKV`
  cache per decoder layer (60 for the admitted layout); the runtime
  recognizes a `MiniMaxM3SparseCache` as `pagedIndexedKV`. Every shared
  forward over a `pagedIndexedKV` topology carries at most 8 flattened
  tokens, as for `pagedMLA` below. The runtime cache identity of this
  topology is `mixed` (SPEC-023 closes the CB policy's `cache_class` to
  `KVCacheSimple` and `mixed`). This exception permits evaluation by the real
  attach-time parity and isolation probes and the automatic FR-CB10
  self-check; it is not parity evidence, a signed grant or production
  qualification, and attach fails closed until those gates pass.
- (v0.1.36, provisional, SPEC-first) the Qwen3.8-Flash-Next identity
  `latent-variable/qwen3.8-flash-next-heretic-2-oq4e-mtp`, with
  `architectures == ["Qwen4ExpForConditionalGeneration"]` and top-level
  `model_type` `qwen4_exp` in the artifact's `config.json` (QSA/gated-delta
  MoE hybrid decoder, served on its text path; the paged path MUST
  additionally pass cross-row MoE expert-dispatch isolation). `text_config`
  MUST have `model_type` `qwen4_exp_text`, a `layer_types` array of
  `num_hidden_layers` entries with `full_attention` exactly at every
  `full_attention_interval`-th layer and `linear_attention` elsewhere, a
  non-empty duplicate-free `ple_layer_ids` (counted from 1) naming only
  `linear_attention` layers, a positive `indexer_budget` of at least
  `indexer_compress_ratio`, and `indexer_kv_heads` 1. The code entry keys on
  the exact `architectures` array plus the model id; a path-only alias,
  another artifact id or any other layout fails closed. The runtime topology
  is exactly one cache per decoder layer in layer order: `pagedQwen4ExpKV` at
  every `full_attention` index (12 for the admitted 48-layer layout) and the
  recurrent path at every `linear_attention` index; the runtime recognizes a
  `Qwen4ExpSparseCache` as `pagedQwen4ExpKV`. Recurrent layers keep
  `MambaCache`'s two floating-point slots, except the `ple_layer_ids` layers
  (one, decoder index 1, for the admitted artifact), whose four-slot cache
  adds the PLE short-convolution state (floating point) and, in the fourth
  slot, the n-gram token history (integer token ids XOR `eos_token_id`). Row
  packing, row sync and recurrent checkpoints carry that slot exactly, as an
  integer tensor; a floating-point fourth slot, an integer slot elsewhere, a
  PLE layer with two slots or a two-slot layer with four fails closed. A
  joining row's absent state packs as zeros, which the model reads as a
  prompt start. Every shared prefill forward over a `pagedQwen4ExpKV`
  topology carries at most 8 flattened tokens, as for `pagedIndexedKV`, and
  its rows prefill in the serial path's chunk stride. (v0.1.37) A decode
  forward over that topology has no flattened-token cap: it carries up to the
  device decode-row bound (11 rows on the M3 Ultra). The runtime cache identity is `mixed`. This
  exception permits evaluation by the real attach-time parity and isolation
  probes and the automatic FR-CB10 self-check; it is not parity evidence, a
  signed grant or production qualification, and attach fails closed until
  those gates pass. It authorizes ordinary CB only, never native MTP.

- (v0.1.39, provisional, SPEC-first) the Inkling 2 Mini identity
  `thinkingmachines/inkling-2-mini`, whose verified artifact is
  `mlx-community/Inkling-2-Mini-oQ4e-mtp`, with
  `architectures == ["Inkling2LoopForConditionalGeneration"]` and top-level
  `model_type` `inkling2_loop` in the artifact's `config.json` (looped MoE
  decoder; the paged path MUST additionally pass cross-row MoE
  expert-dispatch isolation). It uses the `inkling2` class below. The code
  entry keys on the model id plus the exact `architectures` array; a
  path-only alias, another artifact id or any other layout fails closed. This
  exception permits evaluation by the real attach-time parity and isolation
  probes and the automatic FR-CB10 self-check; it is not parity evidence, a
  signed grant or production qualification, and attach fails closed until
  those gates pass. It authorizes ordinary CB only, never native MTP.
- (provisional, SPEC-first, #2760) the uncensored Inkling 2 Mini identity
  `openuncensored/inkling-2-mini-uncensored`, whose verified artifact is
  `aug11/Inkling-2-Mini-oQ4e-mtp-uncensored`, with
  `architectures == ["Inkling2LoopForConditionalGeneration"]` and top-level
  `model_type` `inkling2_loop` in the artifact's `config.json`. It shares the
  identical `inkling2` mixed class and `PagedKVInkling2Layout` flattening as
  `thinkingmachines/inkling-2-mini`, subject to the same attach-time parity,
  cross-row MoE isolation, and FR-CB10 self-check gates.

**Standard GQA `mistral` family (#2760).** `PagedKVAttachGate.recognizedModelFamilies`
recognizes `mistral` (`model_type`/`architectures` containing `mistral`, or
model name containing `mistral` after `/` so org prefixes such as
`mistralai/Mixtral-*` and `mistralai/Pixtral-*` remain unrecognized). Standard
GQA Mistral models (`sliding_window: null`, runtime `KVCacheSimple`, e.g.,
`cognitivecomputations/dolphin-mistral-24b-venice-edition`) attach through the
base `KVCacheSimple` allowlist; sliding-window Mistral variants that construct
`RotatingKVCache` remain rejected on `allowedCacheClasses`. `google-gemma-4-26b-a4b-it`
(`gemma4` / `gemma4_text`) remains excluded from the allowlist.

**`inkling2` mixed class (v0.1.39).** The runtime cache identity is `mixed`.
`text_config` MUST have `model_type` `inkling2_loop_text`, a positive
`num_hidden_layers` and `sliding_window_size`, and `local_layer_ids` naming
decoder layers. A `loop_config`, when present, MUST be fixed-loop
(`is_varloop` false) with `0 <= core_start < core_end <= num_hidden_layers`
and `num_passes >= 1`; the layer visits are then the prelude, the core
`num_passes` times, then the coda (48 visits for the admitted 24-layer
artifact). The model builds one `CacheList(attention, ArraysCache(4))` per
visit; caches are never shared between passes. The paged topology is that
list flattened: per visit, keep=0 `slidingWindow(windowTokens:
sliding_window_size)` at a `local_layer_ids` layer or `pagedAttention`
otherwise, then a recurrent entry (40 sliding, 8 full and 48 recurrent
entries for the admitted artifact). The recurrent entry is the visit's
convolution tails: four floating-point `[1, 3, C]` slots (key, value,
attention-output and MLP-output convolutions) in an `ArraysCache(4)` (the
model builds the fork's `ConvolutionTailCache` subclass, which is a plain
`ArraysCache` outside a speculative round; both are accepted),
packed and synced by row like other recurrent state and carried by the
hybrid checkpoints; a joining row's absent tails pack as zeros, a fresh
row's start. Both attention kinds page on the row's one block table; a
sliding visit stores full history and presents the rotating-equivalent
suffix in serial ring order (FR-PKV4). A row outside a batch slot that
appends one token to a full window writes it into its presented ring in
place and MAY defer the history write: at most `window - 1` such tokens
wait in the ring, and they are written to the history before anything
else reads or writes it (a multi-token update, batch attach or detach,
staging, trim, state export or import, block export), so the history a
reader sees is always complete. Batched rows attend one row at a
time over exactly that row's presented keys, with the ring's rotation, as
the model's one-row path attends. Projections and the tails stay batched;
a batch of one-token rows takes the one-row projection spans, and each row
routes its experts as it does alone (the multi-row score product reduces in
a different order and can swap a near-tie expert); the global visits'
log-scaling positions are per row. The head is one batched product, with
every row whose two largest logits are closer than the verify margin
recomputed by the one-row product (SPEC-048's verify head). A batch of one
row decodes on that row's own caches with no batch layer cache, as serial
decode does. Rows prefill one row per forward on the serial partition
(SPEC-038 v0.3.67) and take no prompt checkpoints, as serial Inkling takes
none. The
batch keeps no padded K/V; a model that asks the batch for padded K/V marks
the forward as attended outside the cache and fails it (SPEC-038 FR-CB2).
Rows prefill at equal offsets only. Native-MTP batches over this class fail
closed.

- (v0.1.25, provisional, SPEC-first) only
  `prism-ml/Ternary-Bonsai-2-2B-mlx-2bit`, with `schema_version == 2`,
  `model_type == "prism_hadamard_qwen35"`, `base_model_type == "qwen3_5"`,
  and `tensor_namespace == "mlx-vlm-qwen3_5"`. Its `text_config` MUST have
  `model_type == "qwen3_5_text"`, exactly 24 hidden layers, and
  `full_attention_interval == 4`: every fourth `layer_types` entry is
  `full_attention`, all others `linear_attention`. Runtime caches MUST match
  this same 24-layer order, with `KVCacheSimple` at full-attention indices and
  `MambaCache` elsewhere. `mtp_num_hidden_layers` MUST be zero and
  `mtp_use_dedicated_embeddings` false; this exception authorizes ordinary CB
  only, never native MTP. The 4B variant, aliases and other Prism identities
  remain excluded. This provisional exception permits evaluation by the real
  attach-time parity/isolation probes and automatic FR-CB10 self-check; it is
  not measured PASS evidence, a signed grant, or production qualification.
  Existing artifact identity, hardware sizing, parity and row-isolation gates
  remain mandatory; absent proof, attach fails closed. The 513-token/48-token
  lab proof and three-row parity/isolation pass are recorded in
  `docs/evidence/bonsai2b-hybrid-2026-10-27.json`: exact serial/standalone/
  batched parity at three rows and cancellation isolation passed without
  swap growth. Production attach and automatic self-check remain pending;
  the lab result does not authorize skipping their runtime gates.

- (v0.1.26, provisional, SPEC-first) only
  `LiquidAI/LFM2.5-24B-A2B-MLX-4bit`, with
  `architectures == ["Lfm2MoeForCausalLM"]`, `model_type == "lfm2_moe"`,
  `hidden_size == 2048`, 40 hidden layers, `conv_L_cache == 3`,
  `conv_bias == false`, 32 attention heads, 8 key/value heads, 2 dense
  layers, 64 experts, and 4 experts per token. `layer_types` MUST have
  `full_attention` only at indices 2, 6, …, 38 and `conv` at every other
  index. Runtime caches MUST match that exact 40-layer order, with
  `KVCacheSimple` at those full-attention indices and `MambaCache` elsewhere.
  Each non-empty recurrent LFM cache/checkpoint layer MUST contain exactly one
  short-convolution state slot; an unknown, two-slot, or mixed recurrent state
  fails closed. Fresh rows may begin with an empty recurrent cache and receive
  the model's one slot during their first forward. This exception authorizes
  ordinary CB evaluation only, never native MTP. Aliases, other LFM artifacts,
  and any config/topology deviation remain excluded. It is not parity,
  isolation, signed-policy, or production-qualification evidence: existing
  identity, hardware-sizing, runtime parity, row-isolation, and FR-CB10 gates
  remain mandatory and attach fails closed until they pass.

Membership is per identity and evidence-gated, never per architecture. A
same-architecture identity is admitted only after it individually passes the
parity and isolation gates on the packaged runtime. For an allowlisted hybrid,
the attach-time proof MUST compare at least 48 exact greedy tokens after a
513-token prompt partitioned in at-most-512-token chunks. The proof keeps
this 512 partition; the production chunk is 2048 for `glm5_next` and the
hybrid Qwen MoE family (SPEC-038 FR-CB2). A shorter, differently
partitioned, or non-exact proof fails closed. For a
sparse-attention family (`glm5_next`) the attach-time proof prompt MUST
instead be at least
`max(513, index_topk + 2 × block_size_tokens)` tokens, read from the resident
model's `config.json` and the pool's configured block size (2560 for the
admitted identity at block 256), in the same production chunks: a 513-token
probe stays below `index_topk`, runs only the indexer's dense bypass, and
proves nothing about sparse selection over paged pooled keys. For
`minimax_m3` (v0.1.28) the span is
`max(513, sparse_block_size × sparse_topk_blocks + 2 × block_size_tokens)`
(2560 at block 256): selection starts only past the 2048 keys the top-k
blocks cover. For `qwen4_exp` (v0.1.36) the span is
`max(513, indexer_budget + 2 × block_size_tokens)` (2560 at block 256): the
QSA indexer selects blocks only once the context exceeds `indexer_budget`.

Each allowlisted identity requires the exact runtime cache topology measured
for that identity: Qwen hybrid rows use `MambaCache` on recurrent layers and
`KVCacheSimple` on full-attention layers, while `openai/gpt-oss-120b` uses
keep=0 `RotatingKVCache` on sliding-window layers and `KVCacheSimple` on
full-attention layers in the exact `gpt_oss` class layout above (v0.1.29;
`openai/gpt-oss-20b` the same, and (v0.1.35) `google/gemma-4-12b-it` in the
`gemma4` class layout). The `glm5_next` identity uses exactly one cache per
decoder layer in layer order: `MambaCache` at every `linear_attention` index of
`text_config.layer_types` (34 KDA layers for the admitted artifact) and
`pagedMLA(kpool: text_config.index_kpool)` at every
`deepseek_sparse_attention` index (11 layers, `index_kpool` 4). The runtime
recognizes a `GLM5NextAttentionCache` as `pagedMLA` only when its pool width
equals the config's `index_kpool`; any other count, order, or class fails
closed. The native-MTP next-N layer is not part of this topology; its state
belongs to SPEC-048. The KDA layers ride the existing recurrent
(`.recurrentMamba`) path unchanged. **Forward size bound (v0.1.19).** Every
shared forward over a `pagedMLA` topology MUST carry at most 8 flattened
tokens (rows × tokens per row). The GLM-5-Next batched decode kernels and the
model's quantized projections keep each batched row bitwise equal to its
serial run only up to that size on the measured hardware (past the core's
per-device `qmv` limit the projections switch to `qmm` and rows diverge). A
decode step with more rows MUST split into forwards of at most 8 rows, packed
native-MTP verification MUST group rows so each group carries at most 8 target
tokens, and a shared prompt prefill whose rows × chunk length exceeds 8 MUST
prefill each row in its own forward. The bound is a property of the code path,
not an operator setting; the SPEC-038 FR-CB10 self-check still decides the
served slot count, and its stored key records the bound the rows were measured
under, so a grant never survives a change to it. The engine MUST preserve each row's recurrent state
where present, page only attention KV, and pass token-parity and multi-step
batched row-isolation gates, including row leave and join, before advertising
the exact tuple. Adding a further mixed identity to this allowlist is a
reviewed SPEC change plus the matching per-identity code entry, gated on that
tuple passing the same measured parity and isolation proof. This exception covers first-turn/cache-miss requests only;
retained or positive-cache-credit hybrid requests MUST stay on the serial path
unless the SPEC-038 FR-CB10 accepted tuple covering the requested runtime tuple
records `cached_turns_accepted: true`. That grant is the recurrent-state
handoff's reviewed proof: the SPEC-038 AC-26 packaged proof, including a
checkpoint-resumed turn, on that exact tuple and runtime revision.
The engine MAY represent keep=0 `RotatingKVCache` layers with full-history
paged storage plus a rotating-equivalent attention presentation for isolated
harness and future measured attach. The attention presentation MUST contain at
most `window - 1` prior tokens plus the incoming chunk, with the model's
sliding-window causal mask computed over that presented suffix. That
representation is **not** a family admission grant: only exact identities named
above are on the FR-PKV12 allowlist in this revision. keep>0 sink-token
rotation MUST remain unrecognized. A mixed
rotating+simple layout (gpt-oss) MUST NOT ride the Qwen Mamba+attention
hybrid exception or the 120b grant unless its exact identity/config pair is
listed above and its runtime probes pass.

A model whose runtime cache class is **not** on the allowlist — enumerated
non-allowlisted classes include unverified `mixed` sliding-window layouts,
`RotatingKVCache` (including keep>0 sink-token rotation),
`CacheList` (unproven hybrid), and `QuantizedKVCache` — MUST **fail safe to the stock
contiguous path** with an **observable reason code** (`paged_fallback_cache_class`,
FR-PKV7), logged **once at attach**. Paged mode MUST NOT be advertised in the
FR-PKV11 descriptor for a non-allowlisted class.

This gate is correctness-load-bearing, not merely an optimization guard. A
sliding-window layer paged through a full-context attention surface would
attend keys outside the model's window and produce **wrong tokens billed as
correct**. The engine MUST therefore present only the rotating-equivalent
suffix to attention once history exceeds the window. Single-token decode over
that already-windowed presentation may use the no-mask fast path; multi-token
prefill that crosses the window MUST use a mask sized to the presented suffix.
That engine path does **not** admit sliding-window identities by family: keep=0
`RotatingKVCache` layers MAY be represented this way so an isolated harness can
measure a candidate, and `keep>0` sink-token rotating caches remain
unrecognized. Production attach MUST still fail closed with
`paged_fallback_cache_class` until the exact identity is added to the FR-PKV12
allowlist after packaged-runtime parity past the model's window, isolation, and
leftovers proof. Recognizing `gpt_oss` as a model family (v0.1.2) is
identity-family only; gpt-oss alternating sliding/full layers remain an
unallowlisted `mixed` class except for the exact `openai/gpt-oss-120b` and
(v0.1.29) `openai/gpt-oss-20b` identity/config pairs named above, each in the
exact `gpt_oss` class layout. Recognizing `gemma4` (v0.1.35) is likewise
identity-family only: only `google/gemma-4-12b-it` in the exact `gemma4`
class layout is allowlisted.

**Serve-time memory cap vs. model attention type (v0.1.1 clarification).** The
runtime `newCache()` class conflates two independent reasons a model presents a
`RotatingKVCache`: (a) the model's **attention type** genuinely needs windowing
(sliding-window / hybrid), and (b) the **serve path capped KV size** for memory
(`maxKVSize != nil`) on an otherwise **full-context** model, which makes
`LanguageModel.newCache` return a `RotatingKVCache` even though the model's
attention is full-causal and its KV layout is contiguous. Only case (a) is a
correctness hazard for the full-context gather. The attach-time class the engine
inspects MUST therefore be the class the **paged path itself** would use — i.e.
evaluated with the serve memory cap removed (`maxKVSize = nil`), because a paged
row's memory is bounded by the FR-PKV2 block pool, not by KV rotation. A
full-context model that resolves to `KVCacheSimple` uncapped is allowlisted and
attaches (the block pool assumes the memory-bounding role the cap held for the
non-batched serve cache); a model that resolves to `RotatingKVCache` (or another
non-allowlisted class) **even uncapped** genuinely needs windowing/hybrid/
quantized handling and MUST still fail safe with `paged_fallback_cache_class`.
This preserves the windowed-masking correctness invariant above while not
rejecting a paging-compatible full-context model solely for a memory cap that
paging replaces.

### FR-PKV13 — servability / sizing obligation and overhead ceiling (SPEC-039-R013)

The v0.1 engine claims correctness-preserving residency, not a measured
performance win (§1). To keep the servability rationale honest, the IMPL PR
MUST define and record — the **obligation to define is normative even though
the values are IMPL-set**, exactly as FR-PKV2's capacity bound is:

- a **sizing table** for the live production 30B model, apportioning the
  **32 GB** unified-memory envelope across model weights, per-request
  activation, and the paged block pool, showing the block-pool capacity that
  fits alongside weights and activation;
- the **minimum model/context envelope the paged path serves that the stock
  contiguous path cannot** — the differentiated servability the layout buys —
  recorded with real model/context memory evidence (an obligation to define
  and record, not a fixed v0.1 number). Consistent with §1, this delta **MAY be
  recorded as null or negligible for the v0.1 batch-1 fp16 path** (the payoff
  arrives with batching and quantized KV); the obligation is to record the
  measured value honestly, not to manufacture a positive envelope;
- a **paged-attention overhead ceiling**: a bound on the per-op gather (and,
  for the fused path or another measured production serving path when it
  exists, per-op attention/shared-forward) overhead versus the stock contiguous
  path, enforced as an **IMPL gate** — paged mode that exceeds the recorded
  ceiling fails the gate rather than shipping a regression. A correct
  gather-feeds-SDPA proof path whose overhead exceeds the ceiling MAY remain a
  parity scaffold and fallback diagnostic, but it MUST NOT be used as the real
  traffic enable path for that tuple.

These are normative define-and-record obligations; the specific byte and
percentage values are chosen by the IMPL against real evidence and recorded in
diagnostics and acceptance fixtures.

**`glm5_next` sizing input (v0.1.17, computed in v0.1.18).** A `glm5_next`
row's resident state is the paged latent (`kv_lora_rank` values per token per
sparse layer), the paged pooled keys (`index_head_dim` values per
`index_kpool` tokens per sparse layer), and the row-local KDA recurrent and
short-convolution state of every `linear_attention` layer. For the admitted
config (bf16 latent and pooled keys, fp32 recurrent state) each sparse layer
holds `512 × 2 + 128 × 2 / 4 = 1,088` bytes per token, each KDA layer holds
`64 × 128 × 128 × 4 + 3 × 24,576 × 2 = 4,341,760` bytes, and one row at a
65,536-token context holds 11 × 71,303,168 + 34 × 4,341,760 = 931,954,688
bytes. A native-MTP row adds the next-N layer's own sparse-attention cache,
71,303,168 bytes at that context (SPEC-048 R012), for 1,003,257,856 bytes.
The recorded design point is 4 slots at 64k with 256-token blocks
(4,013,031,424 bytes with native MTP). These are IMPL sizing inputs recorded
with the evidence; the served slot count stays a SPEC-038 FR-CB10 on-device
decision.

The overhead ceiling is enforced per tuple through SPEC-038 FR-CB10 acceptance
coverage, not by a startup micro-benchmark. A throughput measurement at
process start is too short and too noisy to gate on, and a false failure would
turn batching off at random. The ceiling MUST be measured on the packaged
build, serial versus batched in the same window on the same hardware, before
the operator records acceptance for that tuple. SPEC-023's signed
`macprovider.continuous-batching-policy.v1` feed may distribute that exact
acceptance, but the feed does not replace this SPEC's descriptor, attach,
parity, and row-isolation obligations. Acceptance coverage binds the runtime
revision (Metal library SHA-256 and paged-KV kernel identifier) plus the exact
SPEC-038 model/cache/KV/hardware identity. A path that has not met the ceiling
on that revision has no acceptance, so it serial-routes in canary and fails
closed in strict `on`. A new runtime revision
must re-measure before it can serve batched traffic.

**(v0.1.15)** The paragraph above is superseded for activation. The ceiling
is enforced on each Mac by the SPEC-038 FR-CB10 self-check: batched traffic is
served only at a slot count whose measured median gain, on that Mac and
runtime revision, is at least 1.2x stock serial decode in the same idle
window, with every row equal to the same prompt alone on the paged engine or
first differing only at a near-tie under the load-time isolation probe's
rule (SPEC-038 FR-CB10). On a Mac that already batches the model, throughput
alone never removes the grant (SPEC-038 FR-CB10 v0.3.15). A longer idle-time measurement over every granted slot count replaces
the startup micro-benchmark this paragraph rejected. The signed policy may
only revoke a model artifact on a runtime revision (Metal library SHA-256 and
kernel identifier); it no longer grants acceptance. (v0.1.22) The check
phase of a SPEC-038 FR-CB10 admission hold is such an idle window: it starts
only after the hold's drain has finished every in-flight buyer request, and
no buyer request is admitted until it ends.
**(v0.1.21)** A positive
entry may also carry `max_served_slots`, which caps the slot count the
self-check may measure or serve for that model artifact (SPEC-038 FR-CB11
v0.3.22); it never raises one.

### FR-PKV14 — operator configuration surface (SPEC-039-R014)

Paged KV MUST expose an operator configuration surface mirroring the SPEC-037
FR-KVP11 pattern: a triple-source (YAML file → environment → CLI override)
precedence with a **default-off** enable flag. The surface MUST include at
least:

| YAML `paged_kv:` key | Env var | CLI flag | Default | Rule |
|---|---|---|---|---|
| `enabled` | `MACPROVIDER_PAGED_KV_ENABLED` | `--paged-kv-enabled` | `false` | bool; invalid ⇒ paged disabled, error logged |
| `block_size_tokens` | `MACPROVIDER_PAGED_KV_BLOCK_SIZE_TOKENS` | `--paged-kv-block-size-tokens` | IMPL-set (v0.1.19: 256 for `glm5_next`; v0.1.28: 256 for `minimax_m3`) | positive integer, fixed per pool (FR-PKV2); invalid ⇒ disabled |
| `max_physical_blocks` | `MACPROVIDER_PAGED_KV_MAX_PHYSICAL_BLOCKS` | `--paged-kv-max-physical-blocks` | unset ⇒ covers advertised `max_context_tokens` (min 1024) | pool capacity bound (FR-PKV2), or an equivalent `max_pool_bytes`; > 0; invalid ⇒ disabled |
| `fallback_policy` | `MACPROVIDER_PAGED_KV_FALLBACK_POLICY` | `--paged-kv-fallback-policy` | `permissive` | `permissive` (stock-route) or `strict` (fail preflight) (FR-PKV7); invalid ⇒ disabled |

**(v0.1.15)** With `enabled` unset, `serve` enables paged KV unless the
SPEC-038 `continuous_batching: off` emergency override is set; an explicit
`enabled` value (YAML, env or CLI) always wins. The FR-PKV7 permissive
fallback keeps any model or configuration the engine cannot attach on the
stock contiguous path, and the FR-PKV6 byte-identical guarantee still holds
for `enabled: false`.

Default-off invariants are FR-PKV6; the fallback-policy values select the
FR-PKV7 branch. Invalid configuration MUST disable paged mode with a logged
error, never a silent partial enable.

### FR-PKV15 — native-MTP transactional sequence state (SPEC-039-R015)

For a tuple admitted by SPEC-048 and SPEC-038-R018, the engine MUST expose a
sequence-scoped transactional primitive over every mutable state component used
by target verification: paged attention block tables and valid-token lengths,
plus each allowlisted hybrid/recurrent layer's convolution, delta, or other
position state. The closed operation sequence is `checkpoint`, `stage(N)`,
`commit(prefix_length)`, or `abort`. A checkpoint binds sequence handle,
row-generation, logical length, allocator epoch, served-snapshot identity, and
the complete allowlisted state topology. `stage(N)` owns a tail invisible to
other requests and to cache extraction. `commit(k)` with `0 <= k <= N` makes
exactly the accepted prefix durable and discards/rewinds the suffix; `abort`
restores the checkpoint exactly. Every operation rejects stale row generation,
wrong sequence, wrong allocator epoch, double commit/abort, or topology drift.
Here `N` counts proposed token positions only. A target-selected bonus token is
not part of that staged tail and gains target KV/state only through the next
target step or an explicitly qualified bonus-state operation; implementations
MUST NOT advance logical length for an unmaterialized bonus.

The engine MUST reserve all blocks and auxiliary-state staging required for the
complete proposed window before `stage(N)` mutates live state. Allocation or
kernel failure before first buyer-visible output may abort to the checkpoint;
after output begins, failure remains request-local and MUST NOT expose staged
suffix state or affect another row. Cancellation and warm-swap drain use the
same abort/commit ownership rules. The primitive MUST be safe under ragged
multi-row shared forwards: one row's shorter commit or abort MUST NOT change
another row's staged tail.

For a `pagedMLA` layer (v0.1.17) the checkpointed components are the latent
and pooled-key block tables with their valid lengths, and the row-local
pending pool window (indexer keys and gate scores of the incomplete
`index_kpool` window). `commit(k)` MUST leave the pooled-key count, the pending
window, and the latent length exactly as one-token-at-a-time decode of the
accepted prefix would, including when the accepted prefix completes or
splits a pool window; `abort` restores all three. KDA layers checkpoint their
recurrent and short-convolution state as other recurrent layers do.

Admission remains restricted to the FR-PKV12 descriptor plus an explicit
native-MTP transactional capability for the exact topology. Genuine
`RotatingKVCache`/sliding-window, unallowlisted `CacheList`, unproven recurrent
state, and quantized KV remain outside the descriptor and route ordinary or
fail preflight as their owning specs require. This requirement does not
authorize SPEC-037 persistence or SPEC-024 conversation retention for native
MTP state.

## 5. Outcome tables

| Configuration | Required result |
|---|---|
| Paged flag off | Stock contiguous path; no buyer-visible behavior change. |
| Paged flag on, fp16 KV, allowlisted cache class, gates pass | Paged KV may serve; exact greedy parity with stock is required. |
| Paged flag on, non-allowlisted cache class at attach (`RotatingKVCache`/sliding-window, `CacheList`/hybrid, `QuantizedKVCache`) | Fail safe to stock contiguous with `paged_fallback_cache_class`, logged once at attach; paged not advertised in descriptor (FR-PKV12). |
| Paged flag on, batch=1, `max_tokens` cannot fit the worst-case single-sequence context in the pool | Reason-coded preflight rejection (`paged_fallback_allocator`); no mid-stream exhaustion (FR-PKV2). |
| Paged flag on, allocator or block-table invalid | Reason-coded stock fallback or preflight failure before paged serving. |
| Paged flag on, `kvBits` configured and no paged-quantized path exists | Reason-coded stock fallback or preflight failure; no silent quantization downgrade. |
| Metal kernel or `default.metallib` unavailable | Reason-coded stock fallback or preflight failure before paged serving. |
| Gather-feeds-SDPA exact parity passes, but overhead ceiling fails | Valid correctness/parity evidence only; paged mode MUST NOT serve real traffic through that path for the tuple. |
| SPEC-038 consumes descriptor/handles/FR-PKV10 through another measured shared-forward path | Allowed only if that path preserves this spec's logical-order, descriptor, fallback, isolation, and overhead gates and passes SPEC-038 real-serving evidence. |
| Fully-fused op configured | Explicit mode-gated extension; must pass all fp16 parity fixtures before use. |
| `glm5_next` identity at attach, AC-20 and attach-proof evidence not yet recorded | Fail safe to stock with `paged_fallback_parity`; paged not advertised (FR-PKV12). |
| `glm5_next` pool block size not a multiple of `index_kpool` | Fail safe to stock with `paged_fallback_allocator` (FR-PKV4). |

## 6. Acceptance criteria (fixtures)

The implementation PR for this SPEC MUST include fixtures that prove:

- **AC-1 dense exact parity:** paged fp16 KV produces exact greedy-token
  parity against stock contiguous KV for a Llama-family model over at least
  32 generated tokens, with every layer and step exercising paged K and V.
  The fixture MUST use a **non-degenerate** layout (FR-PKV4): the context spans
  `>= 2` physical blocks, the block table is a **non-identity permutation**,
  and the decode **crosses at least one block boundary** (a new block allocated
  mid-decode).
- **AC-2 second dense exact parity:** the same cache implementation produces
  exact parity on a second dense architecture, preferably Qwen-family, with
  paged K and V exercised every layer and step, under the same non-degenerate
  multi-block / non-identity-permutation / boundary-crossing layout as AC-1.
- **AC-3 MoE exact parity:** the same cache implementation produces exact
  parity on a Qwen3 MoE model matching the production attention/cache shape,
  with paged K and V exercised every layer and step, under the same
  non-degenerate multi-block / non-identity-permutation / boundary-crossing
  layout as AC-1.
- **AC-18 admitted-family exact parity (`gpt_oss`):** the first admitted
  non-Qwen/Llama family has its own real-model fixture
  (`gpt-oss-20b-MXFP4-Q8`) proving the same FR-PKV4 exact gather parity. Since
  `gpt_oss` is MoE-shaped, the fixture set MUST also include the SPEC-038
  batched shared-forward input-isolation probe for that resident model before
  paged attach may open. The `openai/gpt-oss-120b` identity has its own
  packaged-runtime 1024-token prefill / 48-token parity plus row
  isolation/replay/drain evidence and is admitted only by exact identity/config
  pair. Other parsed family labels (`gemma4` other than the provisional
  `google/gemma-4-12b-it` entry, `glm4_moe`, `nemotron_h`, etc.)
  are explicitly non-admitted and fail closed until this
  acceptance criterion is repeated for each family.
- **AC-4 allocator/block-table correctness:** allocation, free-list reuse,
  eviction/reclaim, out-of-range block IDs, duplicate writable blocks,
  missing blocks, invalid tail lengths, and logical ordering are covered by
  unit tests.
- **AC-5 pool capacity fail-safe (preflight arm):** exhausting the configured
  paged pool produces reason-coded stock fallback or preflight failure without
  process OOM, leaked blocks, partial buyer-visible output, usage accounting,
  or receipt side effects. The fixture MUST include the **batch-1 preflight
  arm**: a request whose `max_tokens` worst-case single-sequence context
  exceeds the pool is **rejected at preflight** (`paged_fallback_allocator`),
  proving mid-stream exhaustion is structurally impossible at batch size 1
  (FR-PKV2). No fallback occurs after a first token is emitted.
- **AC-6 fp16 floor:** fp16 KV is the normative path and passes all exactness
  gates before paged mode can be enabled.
- **AC-7 quantized boundary:** a `kvBits` configuration without a
  paged-quantized implementation is reason-coded stock fallback or preflight
  failure, never a silent fp16 reinterpretation or quantization disable.
- **AC-8 fail-safe fallback:** kernel registration/dispatch failure,
  allocator exhaustion, block-table validation failure, and model
  compatibility miss leave stock contiguous serving intact and reclaim paged
  blocks.
- **AC-9 metallib packaging:** the packaged provider artifact can load the
  pinned MLX `default.metallib` and execute a Metal-backed MLX operation; a
  missing/mismatched resource fails closed before paged serving.
- **AC-10 receipt and usage invariance:** enabling paged mode adds no
  SPEC-015 receipt field, no usage field, and no buyer-visible cache-mode
  field; SPEC-024 `cached_prompt_tokens` and SPEC-005 billing arithmetic are
  unchanged.
- **AC-11 SPEC-037 composition:** if persistence consumes paged resident
  state, its format records the paged layout identity and preserves
  validation, promotion, purge, and rollback invariants.
- **AC-12 SPEC-038 independence:** paged KV passes batch-size-1 parity and
  fallback tests without the continuous-batching scheduler enabled.
- **AC-13 cache-class allowlist attach gate (FR-PKV12):** attaching a model
  whose runtime cache class is off the paged allowlist — a `RotatingKVCache`
  (sliding-window), a `CacheList` (hybrid), and a `QuantizedKVCache` are each
  exercised — fails safe to the stock contiguous path with an observable
  `paged_fallback_cache_class`, logged once at attach, and paged mode is not
  advertised in the FR-PKV11 descriptor; an allowlisted fp16 `KVCacheSimple`
  attaches to paged mode. This mirrors SPEC-037 AC-10. **The attach-class probe
  is evaluated with the serve memory cap removed (`maxKVSize = nil`):** a
  full-context model that the serve path caps to a `RotatingKVCache` for memory
  resolves to `KVCacheSimple` uncapped and **attaches** (the block pool bounds
  memory), while a genuine sliding-window model resolves to `RotatingKVCache`
  **even uncapped** and stays fail-safe. Both cases are exercised.
- **AC-14 capability descriptor handshake (FR-PKV11):** the engine advertises a
  machine-readable descriptor (block size, model families, allowed cache
  classes, KV dtype, MoE-dispatch support) that reflects the attach-time
  allowlist result; a fixture asserts a consumer admitting `requested tuple ∈
  descriptor` and rejecting/fallback-routing a tuple outside it, never from a
  separate self-declared matrix.
- **AC-15 cache-extraction / same-conversation retention + token-granular trim
  (FR-PKV10):** materializing a paged sequence's block table into a standalone
  contiguous `KVCache` is byte-exact (fp16) against the stock contiguous cache
  for the same tokens; retain-and-reattach continues the *same* conversation
  without a contiguous round-trip; both preserve SPEC-024 token-granular
  LCP/trim, including a **mid-block** LCP prefix-reuse where the tail block's
  valid-token count is trimmed with no whole-block rounding. Cross-conversation
  reattach is rejected.
- **AC-16 servability / sizing obligation (FR-PKV13):** the IMPL records the
  32 GB live-30B sizing table (weights + activation + block pool), the minimum
  model/context envelope paged serves that stock cannot (which **MAY be recorded
  as null/negligible for the batch-1 fp16 path**), and enforces the
  paged-attention overhead ceiling as an IMPL gate (paged mode exceeding the
  recorded ceiling fails the gate). The fixture MUST distinguish a
  gather-feeds-SDPA parity pass from a production-serving pass: if gather
  every step exceeds the ceiling, the evidence may satisfy FR-PKV4 but not a
  real-traffic enable gate.
- **AC-17 operator config surface (FR-PKV14):** the triple-source
  (YAML/env/CLI) precedence resolves `enabled` (default `false`),
  `block_size_tokens`, pool capacity, and `fallback_policy`
  (`permissive`/`strict`); invalid values disable paged mode with a logged
  error and never a silent partial enable.
- **AC-19 native-MTP transaction (FR-PKV15):** for both a dense paged tuple and
  every allowlisted hybrid tuple, reject at each proposal position and prove
  `commit(k)` matches an ordinary one-token-at-a-time cache/state oracle; prove
  `abort` byte/logical-state equality with the checkpoint; inject allocator,
  kernel, cancellation, stale-generation, wrong-sequence, and warm-swap faults;
  and run two ragged rows whose unequal commits leave each row equal to its own
  oracle with no cross-row block or recurrent-state mutation. A sliding-window,
  unallowlisted hybrid, or quantized-KV tuple MUST lack the transactional
  capability and fail native-MTP admission.
- **AC-20 `glm5_next` paged MLA exact parity (FR-PKV4, FR-PKV12, v0.1.17):**
  on the exact admitted artifact, the `pagedMLA` latent and pooled-key buffers
  meet every FR-PKV4 `glm5_next` rule (one block table for both buffers,
  non-identity permutation, prompt of at least
  `index_topk + 2 × block_size_tokens` tokens, a latent block boundary and a
  completed pool window during decode, gather coverage on every sparse layer
  and step, byte-equal row-local pending window) and produce at least 48 exact
  greedy tokens against the stock `GLM5NextAttentionCache` path. The fixture
  also runs the batched shared-forward input-isolation and MoE
  expert-dispatch isolation probes, row leave and join, replay, and drain
  with KDA rows on `MambaCache`. The runtime identity carries the kernel
  identifier `macprovider_paged_kv_gather_v1` and the parity label
  `glm5-next-mla-parity-v1`. A block size that is not a multiple of
  `index_kpool` and a `GLM5NextAttentionCache` whose pool width differs from
  the config both fail closed.

- **AC-21 `deepseek_v4` row-owned pooled-cache exactness (FR-PKV11/12,
  v0.1.23):** the tiny fork fixture MUST compare exact temperature-zero token
  streams against serial at 1, 2, 4 and 8 rows with ragged prompt offsets,
  then exercise peer leave and row join while surviving rows continue. The
  fixture MUST preserve reference prefill partitions and cover both
  compression ratios (4 and 128), the 128-token window and indexer state.
  A cache fixture MUST cover incomplete multi-token continuation without
  negative slicing, then complete a pooling window and compare the result
  with the same row's serial state. Provider tests MUST reject incompatible
  topology and missing positive signed admission. These are CPU correctness
  fixtures; production qualification and the SPEC-038 throughput gate remain
  pending until the separate operator measurement window.

## 7. No-go list

- No `mlx` or `mlx-swift` fork for v0.1 gather-feeds-SDPA.
- No `d-inference` / `Layr-Labs/*` source consultation.
- No receipt, usage, billing, buyer API, or settlement field changes.
- No silent fallback from configured paged mode.
- No `kvBits` support claim until a quantized paged path targets quantized
  SDPA directly.
- No batching throughput claim from this SPEC alone.
- No attention-time peak-memory-reduction claim from the v0.1
  gather-feeds-SDPA path (it materializes a transient contiguous copy per op).
- No serving a non-allowlisted cache class (`RotatingKVCache`/sliding-window,
  `CacheList`/unproven hybrid, `QuantizedKVCache`) in paged mode; attach fails
  safe to stock contiguous. The measured Qwen3.6 first-turn exception in
  FR-PKV12 does not authorize retained recurrent state or other hybrids.
- No global, cross-conversation, or buyer-visible KV block sharing
  (same-conversation retain/reattach is in scope, FR-PKV10).
- No salted-prefix, cross-buyer, cross-account, or content-addressed prefix
  sharing without a future SPEC revision defining scope, salts, purge,
  attribution, privacy disclosure, and billing/receipt effects.
- No KV offload, LRU eviction policy, priority cache eviction, or
  evict-and-recompute preemption claim from v0.1. The engine exposes allocator
  mechanism only; serving policy belongs to future SPEC-038/SPEC-039 work.

## 8. Open questions carried

- Production block size and pool capacity values are implementation
  parameters, but the existence of a hard capacity bound is normative. The
  implementation must choose the values with real model/context memory evidence
  and record them in diagnostics and test fixtures.
- Fully-fused paged attention is numerically de-risked but remains a future
  performance extension because its installation surface requires a light
  `mlx-swift-lm` fork.
- Paged quantized KV remains a future numerical surface if the provider later
  enables `kvBits` in production.
- Broader sliding-window **admission** remains future work: v0.1.13 gives the
  engine a keep=0 rotating layout (full-history paged storage plus
  rotating-equivalent attention presentation and masks) for isolated
  measurement, and v0.1.14 admits only the exact measured
  `openai/gpt-oss-120b` identity/config pair.
  `keep>0` sink-token rotating caches, and Gemma-4 shared-KV layouts that emit
  fewer caches than layers, stay unrecognized. The existing uncapped attach
  probe prevents false rejection of full-context models capped for memory.
  Qwen3.x first-turn exceptions and the exact `openai/gpt-oss-120b`
  sliding-window/full-attention tuple remain the only measured mixed-layout
  grants. The v0.1.17 `glm5_next` entry was SPEC-first; its evidence is
  recorded in v0.1.20 (`docs/evidence/glm53-flash-t4-2026-10-17/`).
- KV offload and LRU/priority eviction policy remain future work. v0.1 owns a
  bounded resident pool and sequence-scoped reclaim mechanism, not an
  offloaded or globally shared cache manager.
- Catalog / autotune product-surface interaction: how the paged servability
  envelope (FR-PKV13 — the larger model/context classes a Mac can serve under
  paging) should surface in the SPEC-010 model catalog and the SPEC-023
  installer-autotune recommendation (which models/contexts a given hardware
  tier advertises) is an open product-surface question, deferred to those
  specs' owners. This SPEC defines only the provider-local engine, not the
  catalog/autotune advertisement.
