# MLX engine dependency-upgrade release gate

This is the mandatory correctness-first matrix for any change to `mlx-swift-lm`, `mlx-swift`, bundled core MLX/metallib, or adjacent generation APIs. It implements the acceptance surface tracked by #700. `phase3-binary/Package.resolved` is the production dependency authority.

## Hard rules

1. Resolve production only from the immutable fork tags in [Fork model](#fork-model), each pinned by full revision. Never resolve production from a branch, a version range, or a moved tag.
2. Record exact before/after versions and revisions for `mlx-swift-lm`, `mlx-swift`, `swift-transformers`, and `swift-jinja`.
3. Keep `swift-transformers` unchanged during the MLX engine migration; evaluate it separately under #966. Exception: a new model that needs a newer `swift-transformers` may bundle the move with its fork pin when the #966 token-exact gate passes over every served tokenizer (as #2231 did for 1.4.0).
4. Build, test, resolve, candidate, and release jobs that compile `phase3-binary` or Malibu.app run only on the protected build toolchain: Xcode 26.6 (17F113) at `/Applications/Xcode_26.6.app`, Swift 6.3.3, macOS SDK 26.5, on the `macos-26` / `macos-26-intel` images. It replaced Xcode 16.4 / Swift 6.1 in the reviewed release-toolchain migration that landed with the mlx-swift-lm 3.32.3 dependency upgrade (`mlx-swift 0.32.3` declares `swift-tools-version: 6.3`; Related: #1906, #700). The protected `macos-15-intel` signers stay on the pinned signer toolchain (Xcode 16.4) for the sealed OpenSSL bottle and never compile the package. Any further toolchain move needs its own reviewed migration and release-runner proof.
5. Correctness, token accounting, cache ownership, and artifact parity gate throughput. No performance waiver may override a red correctness row.

## Evidence header

Every run must attach:

- branch and commit;
- macOS, Xcode, Swift, Mac model/chip/RAM, power and thermal state;
- all four resolved package versions/revisions;
- executable SHA-256, model ID and artifact SHA-256;
- `default.metallib` SHA-256 and the MLX/core revision it was built from;
- generation parameters, random seed, prompt fixture revision, and cache/prefill/speculative settings;
- baseline and candidate JSON outputs containing prompt token IDs, generated token IDs, decoded bytes, stop reason, prompt/completion accounting, and tool/reasoning parse result.

## Fork model

The production MLX runtime is four operator-owned forks under `Augustas11`.
They are the permanent production runtime: MacProvider makes no upstream
contributions and does not wait for upstream to carry its patches. Each
upstream release MacProvider adopts is a rebase of all four patch stacks onto
the new upstream tags, new fork tags, and a pass of the per-rebase acceptance
gate below. SPEC-048 MTP-3 (R003) names the exact authorized tuple; a new tuple
needs a SPEC revision.

| Fork | Upstream | Tag scheme | Current tag | Revision | Upstream base |
| --- | --- | --- | --- | --- | --- |
| `Augustas11/mlx-swift-lm` | `ml-explore/mlx-swift-lm` | `<upstream>-macprovider.<n>` | `3.33.0-macprovider.94` | `da8742ddc45fd870b916f31c86f74cf7330e4ba2` | `3.33.0` (`ca661dc6…`) |
| `Augustas11/mlx-swift` | `ml-explore/mlx-swift` | `<upstream>-macprovider.<n>` | `0.33.0-macprovider.28` | `52ae025cbfac595328bd7fad23c8bce560bbe57c` | `0.33.0` (`7ede4fd6…`) |
| `Augustas11/mlx` (MLX core) | `ml-explore/mlx` | `v<upstream>-macprovider.<n>` | `v0.32.4-macprovider.18` | `cde15ff75e719a47677d7953657ee319ba50deee` | `v0.32.4` (`36969c09…`) |
| `Augustas11/mlx-c` | `ml-explore/mlx-c` | `v<upstream>-macprovider.<n>` | `v0.8.0-macprovider.5` | `33d88bf44b974d73f978ba3ebee046fd941d13bf` | `v0.8.0` (`a26f2d58…`) |

Tags are immutable: a change is a new `<n>`, never a moved tag. Each link pins
by full revision: `phase3-binary/Package.swift` pins mlx-swift-lm, its manifest
pins mlx-swift, and mlx-swift's `Source/Cmlx/mlx` and `Source/Cmlx/mlx-c`
submodules pin core and C. The C fork's standalone core fetch pins the same
core revision. Swift 6.3 is the effective minimum for the graph.

### Current tuple delta

As of 2026-12-01 the LM row is `3.33.0-macprovider.94` (`da8742d`), on
`3.33.0-macprovider.93` (#2533): Inkling 2: keep 1-token batched decode exact
at 16 rows and fuse CB router. No Swift, core or C pin changes.

As of 2026-11-28 the LM row is `3.33.0-macprovider.93` (`e914679`), on
`3.33.0-macprovider.92` (#2524): GLM-5.3-Flash KDA prefill runs the conv, SiLU
and q/k L2 norm, and the gated RMSNorm, as two fused bit-exact Metal kernels
(identical greedy tokens; TTFT -3.5% at 3,673 and -3.1 to -3.6% at 14,126
prompt tokens against both controls). No Swift, core or C pin changes.

As of 2026-11-26 the LM row is `3.33.0-macprovider.92` (`1ed7853`), on
`3.33.0-macprovider.91` (#2505): Inkling 2 continuous batching: each batched
row attends through the model's own one-row attention over its paged cache,
and batched one-token rows route experts, take the one-row projection spans
and the close-gap verify head as they do alone, so CB rows match serial greedy
tokens; no other model's code changes. No Swift, core or C pin changes.

As of 2026-11-26 the LM row is `3.33.0-macprovider.91` (`3c18714`), on
`3.33.0-macprovider.90` (#2474): a GLM-5.3-Flash sliced prefill projects only
the last 64 rows of its last slice to logits; no other model's path changes.
No Swift, core or C pin changes.

On 2026-11-25 the LM row was `3.33.0-macprovider.90` (`39f7e60`), on
`3.33.0-macprovider.89` (#2487): 3.33.0-macprovider.89 plus the Inkling 2
DSpark draft (Inkling2DSparkDraftModel, loaded from mtp.safetensors and bound
to the loaded target), staged and rewound rounds over the target's attention
rings and convolution tails (ConvolutionTailCache, CacheListRoundStrategy),
target hidden-state taps and exact one-dispatch verify rows; the shared
MLXLMCommon changes are opt-in (MTPExactVerifyLimitModel and
MTPChunkedPromptHiddenModel target protocols, and round staging of an
attention plus convolution-tail CacheList, which it refused before), so no
other model's decode path changes; the tag is cut from this revision at merge.
No Swift, core or C pin changes.

As of 2026-11-24 the LM row is `3.33.0-macprovider.89` (`10584fc`), on
`3.33.0-macprovider.88` (#2467): 3.33.0-macprovider.88 plus the Inkling 2 Mini
text model (inkling2_loop: model file, registry entry, tests and a tiny test
fixture) and its Ollama-ported decode kernels (fused attention inputs,
residual mix, message controllers, short convolutions, router top-k, ring
attention; new MLXLMCommon kernel files and a read-only
RotatingKVCache.ringRotation), rebased unchanged from
macprovider/2467-ollama-kernels (ea6f545c); no other model's code changes.
Measured on this revision (Studio run 20261124T073707Z): 64/64 greedy parity
against mlx-vlm on both layouts at 1K and 8K; on the oQ4e weights 45.3/43.9/40.2
decode tok/s at 1K/8K/32K, 156-163% of mlx-vlm, prefill 99-107%. No Swift, core
or C pin
changes.

As of 2026-11-24 the LM row is `3.33.0-macprovider.88` (`73eb9cf`), the fork
patch stack (through `3.32.3-macprovider.87`) rebased onto upstream `3.33.0`
(ml-explore/mlx-swift-lm #701 and #581 are in that release), with its mlx-swift
pin at `0.33.0-macprovider.28` (`52ae025`): the fork patch stack on mlx-swift
`0.33.0` plus mlx-swift PR 522, whose core gitlink is `cde15ff` and mlx-c is
`33d88bf`. The core row moves to `v0.32.4-macprovider.18` (`cde15ff`, `.17` plus
ml-explore/mlx #4883, #4881 and #4930). The C row moves to
`v0.8.0-macprovider.5` (`33d88bf`): mlx-c `v0.8.0` plus the reference-prefill
and small-M route bindings, with MLX core `cde15ff75` in its FetchContent pin.
Upstream ml-explore/mlx-swift-lm #633 (`c408452`, gated-delta q/k L2-norm eps)
is in `3.33.0` and changes every gated-delta Qwen model's greedy text on
purpose; a lab probe proved the new pin's logits minus #633 equal the old
pin's bit for bit, so #633 is the only model-output change. The tags are cut at
merge from these revisions.

As of 2026-11-23 the LM row is `3.32.3-macprovider.87` (`0efe040`), on
`3.32.3-macprovider.86` (#2451): one commit that only moves the mlx-swift pin
to `0.32.3-macprovider.27` (`e7243b3`), `.26` plus one commit that moves the
core gitlink and adds the QmmTileTests bit-identity test. The core row moves to
`v0.32.4-macprovider.17` (`6c2ac79`, one commit on `.16`: dense qmm_t takes a
64-row tile from 1024 rows for affine bfloat16 group-64 weights). The C row is
unchanged. The three tags are cut from these revisions at the campaign freeze.
No model source changes.

As of 2026-11-23 the LM row is `3.32.3-macprovider.86` (`bcffd49`), on
`3.32.3-macprovider.85` (#2462): one commit that only moves the mlx-swift pin
to `0.32.3-macprovider.26` (`aaa8265`), `.25` plus the per-op small-M route:
`SmallMRoute` and `withSmallMRoute`, a thread scope that QuantizedMatmul
captures at graph build, with no scope meaning the process route as before.
The core row moves to `v0.32.4-macprovider.16` (`dd68f1d`, three commits on
`.15`: the thread-scoped route on QuantizedMatmul, carried through vjp/jvp,
and a 2-row GPU route test) and the C row to `v0.6.0-macprovider.4`
(`70f188c`, one commit on `.2` binding the route scope; `.3` is a separate,
never-pinned line). The four tags are cut from these revisions at the
campaign freeze. No model source changes.

As of 2026-11-21 the LM row is `3.32.3-macprovider.85` (`8aa564d`), on
`3.32.3-macprovider.84` (#2451, #2448): Three GLM5Next commits on
3.32.3-macprovider.84 add prefill slices (`glm5NextPrefillSlicesKey`): the
routed and shared experts and dense MLPs run once over consecutive balanced
chunks, while router, hyper-connections and attention stay per chunk,
bit-identical to separate forwards; on NAX GPUs slices join only when the wide
gather_qmm call keeps their row tile. Plus a Qwen4Exp join/leave test and a
GLM5NextTests type-check split. Other model families and decode are unchanged.
No Swift, core or C pin changes.

As of 2026-11-19 the LM row is `3.32.3-macprovider.84` (`ddc6f97`), on
`3.32.3-macprovider.83` (#2409): Six commits on 3.32.3-macprovider.83 add the
native qwen4_exp / qwen4_exp_text text model (Qwen3.8-Flash-Next: QSA indexer,
hyper-connections, PLE n-gram) and its batched decode, each row bit for bit
its serial forward, with the rows' q/k norms, RoPE (one offset per row) and
output gate run once across the rows. New model files, the two registry
entries and their tests only; other model families are unchanged. No Swift,
core or C pin changes.

As of 2026-11-17 the LM row is `3.32.3-macprovider.83` (`a219eaf`), on
`3.32.3-macprovider.81` (#2373): Three commits on 3.32.3-macprovider.81 (tag
.82 is the first two and was never pinned): TokenIterator evaluates only the
token for the K/V buffers of KVCacheSimple and RotatingKVCache layers, as
mlx-lm's generate_step does, instead of naming them in every token's
evaluation; a zero-width buffer of such a layer (the DeepSeek V4 window
values) and the state of every other cache stay in the evaluation. It touches
Evaluate.swift and its test only; the serial route is the only serving path
that uses TokenIterator. No Swift, core or C pin changes.

As of 2026-11-16 the LM row is `3.32.3-macprovider.81` (`2639874`), on
`3.32.3-macprovider.80` (#2328): The three Gemma 4 commits of the campaign
(packed assistant drafter, embedded assistant loader and target state
emission; cache-owned attention for row-safe batching; the two K/V-read layers
attend through the cache too), first carried by 3.32.3-macprovider.65 on .63,
cherry-picked onto 3.32.3-macprovider.80 without conflicts; other model
families, the native-MTP read-column pruning and the Swift, core and C rows
are as in .80. No Swift, core or C pin changes.

As of 2026-11-16 the LM row is `3.32.3-macprovider.80` (`9317a90`), on
`3.32.3-macprovider.79` (#2393): On 3.32.3-macprovider.79, the last native-MTP
layer (GLM-5-Next nextn head, Qwen 3.5/3.6 MTP predictor) runs its
post-attention norm and MoE/MLP, and Qwen's final norm, on each row's read
column only, while attention and the drafter cache write still run on every
column (MLX_LM_MTP_LAST_COLUMN=0 runs every column again); carries the #2373
candidate: TokenIterator settles simple and rotating caches by their stored
buffers, and Llama and Qwen3 run SwiGLU as one compiled kernel. No Swift, core
or C pin changes.

As of 2026-11-16 the LM row is `3.32.3-macprovider.79` (`9245964`), on
`3.32.3-macprovider.78` (#2338): It is 3.32.3-macprovider.78 plus one commit
that only moves its mlx-swift pin to 0.32.3-macprovider.25
(12d26ef6c6d65ba3a265a2b65c3c9380d9c22bd7), 0.32.3-macprovider.24 plus two
Swift-layer commits: a synchronous eval schedules the graph and copies its
completion events under the process-wide evalLock, waits for the device
without the lock, then retakes the lock to finish; recursive entry, a CPU
stream and a failed asynchronous schedule keep the stock locked path. The core
and C rows are unchanged and no Metal kernel changed.

As of 2026-11-16 the LM row is `3.32.3-macprovider.78` (`6889f3b`), on
`3.32.3-macprovider.76` (#2389): three commits that only move its mlx-swift pin. The Swift row is `0.32.3-macprovider.24` (`7fbcada`, `.22` plus three commits that move the core gitlink and regenerate the quantized jit sources) and the core row `v0.32.4-macprovider.15` (`4e9a71d`, seven commits on `.14`): the SPEC-038 FR-CB9 stock-order small-row route, `MLX_METAL_SMALL_M_ROW_INVARIANT=2`, with 8 qmv_mma partial sums over K on that route only. The row-invariant route is unchanged. No C pin change.

As of 2026-11-16 the LM row is `3.32.3-macprovider.76` (`9489dde`), on
`3.32.3-macprovider.71` (#2381): Two upstream fixes as picks: the serial
prefill chunk loop clears the MLX buffer cache after each chunk
(ml-explore/mlx-swift-lm #710), behind PrefillParameters.clearsBufferCache
(default true) for hosts without a Metal library, and an MLX error raised on
the loader's worker threads is thrown instead of ending the process (port of
ml-explore/mlx-swift-lm #698). No model source, decode step or kernel route
changes; continuous-batch prefill does not use the chunk loop. No Swift, core
or C pin changes.

As of 2026-11-16 the LM row is `3.32.3-macprovider.71` (`29b5778`), on
`3.32.3-macprovider.63` (#2376): MiniMax M3 projects `alpha * r r^T` out of
the attention and MLP/MoE outputs of the decoder layers the optional
`refusal_ablation` config key names, so the abliterated M3.1-Flash variant
loads from the catalog artifact plus a `refusal_direction.safetensors` file.
The loader refuses `alpha` outside finite `0 < alpha <= 4` or a direction
that is not a finite unit `[hidden_size]` vector, and reads
`language_model.refusal_direction` from an indexed checkpoint. The text
sanitize drops stored `model.layers.N.refusal_direction` keys, so a
checkpoint cannot skip direction validation when the ablated range is a single
layer. `29b5778` (`04a1d29` plus the audit fixes) touches `MiniMaxM3.swift` and its tests only; a
model without the key runs the unchanged fused path. It changed no Swift, core or C pin.

As of 2026-11-14 the LM row is `3.32.3-macprovider.63` (`8f88216`), on
`3.32.3-macprovider.61` (#2352): DeepSeek V4 prefill can yield between
evaluated tiles so other continuous-batch rows decode while a reference
prefill is in flight. `8f88216` cherry-picks the `.62` pause hook (`505f368`,
`DeepseekV4.swift` only) onto `ef656c59`, so the Qwen VL dtype fix stays.
No Swift, core or C pin changes.

As of 2026-11-14 the LM row is `3.32.3-macprovider.61` (`ef656c5`), on
`3.32.3-macprovider.59` (#2327): Qwen2-VL and Qwen2.5-VL M-RoPE cos/sin take
the hidden-state dtype, so an image prefill no longer leaves the language
model and its KV cache in float32 (upstream ml-explore/mlx-swift-lm #766);
FastVLM image pixels take the patch-embed weight dtype and Mistral3 drops its
bfloat16 image-feature cast. No Swift, core or C pin changes.

As of 2026-11-14 the LM row is `3.32.3-macprovider.59` (`7ee1b3f`), on
`3.32.3-macprovider.58` (#2327): Qwen2-VL post-vision decode uses fused
non-traditional RoPE when the three M-RoPE axes share one rope delta; per-row
deltas and traditional RoPE stay on the position-id path. No Swift, core or C
pin changes.

As of 2026-11-14 the LM row is `3.32.3-macprovider.58` (`a3c93ea`), on
`3.32.3-macprovider.56` (#2335): MLX core v0.32.4-macprovider.14 (via mlx-swift
0.32.3-macprovider.22): one row of a qualifying affine weight takes
affine_qmv_mma1, a single-row kernel with qmv_mma's exact reduction order, and
rows 2-16 take qmv_mma; a row is bit-identical alone and in a batch because the
two kernels are bit-identical (checked on M5 and M3 Ultra GPUs; not on M1, M2 or
M4). The switch point is a speed choice (M3 Ultra, Llama 3.1 8B 4-bit, aggregate
tok/s: 1 row 93 on qmv_mma1 against 75 on qmv_mma, 2 rows 120 against 146).
MLX_METAL_SMALL_M_ROW_INVARIANT, read once per process, keeps that window by
default; 0 skips it for the fork's pre-window small-row routing (per-row qmv
below the qmm limit), which the provider sets only for a serial-only serve
process (SPEC-038 FR-CB9). Decode tok/s for the core change is not yet measured
on the merged build. The Swift row moves to `0.32.3-macprovider.22` (`0f93fa3`,
`.18` plus four commits that move the core gitlink and regenerate the quantized
jit sources) and the core row to `v0.32.4-macprovider.14` (`0f26bab`, four
commits on `.10`); the C row is unchanged.

As of 2026-11-13 (#2305) the LM row is `3.32.3-macprovider.56` (`e7a2560`): `.49`
plus four DeepSeek V4-only prefill commits (tile pipelining, grouped MoE expert launches, grouped gather_qmm, expert-batch memory bound). Attention and indexer prefill tiles are
evaluated one ahead (asyncEval, at most two in flight) and on the M3 Ultra the MoE prefill groups wide-route experts into one launch per row-count group and serves gathered plain and split-K runs with sorted gather_qmm (single-row experts and declined gathers stay per expert), in ascending-id expert batches of at most 49,152 routed rows, with the per-token sum over the selected experts in ascending expert order in float32, so the GPU stays fed between
tiles and expert groups. Outputs are bit-identical to the per-expert loop, no routing change;
the Swift, core and C rows are unchanged.

As of 2026-11-12 (#2307) the LM row is `3.32.3-macprovider.49` (`3ac5b02`): `.48`
plus one tests-only commit (GLM-5-Next row invariance up to the provider's
per-forward decode bound and TF32-derived test tolerances, no library code
changes). `.48` (`e246b8f`, #2111) is `.47`
plus the DeepSeek V4 campaign commits (reference arithmetic, DSpark drafter, shared
MXFP8 multi-row tiles, last-position serving prefill logits, row-invariant decode
selection and attention kernels). Other families keep `.47` arithmetic. `.47`
(`bfc88b9`, #2256) is `.44` (`ce950bf`, MiniMax M3) plus the mlx-swift `0.32.3-macprovider.18` pin. mlx-swift `.18` (`8f0ac45`) is
`.13` with the core gitlink on `v0.32.4-macprovider.10` (`26ac61533`), three commits on
`.7`: every small-M affine product whose `K` is not a multiple of 128 (gpt-oss,
`K = 2880`) goes through `qmv_wide` for every row count on gen 15 and 16 GPUs,
one row included (other shapes and gen 17 keep their routes), so a batched row keeps its serial result while up
to five rows share one read of the weights. `.44` (`ce950bf`, #2189, #2284) is `.43` plus four exact MiniMax M3 decode fusions and the
seeded fused-norm test, all in MiniMax M3 files. `.43` (`6f36fb8`, #2230)
is `.42` plus the Mamba2 segsum batch-mask fix and upstream #728 (cache-list masks
sized from the live rows), #703 (quantized-KV prefill through the fused SDPA kernel),
#712 and #754 (Nemotron 3.5) and #747 (rotating-cache keep mask). Upstream #740
(MLXFast gated delta) is left out: its chunked prefill breaks the serial-versus-batched
parity paged KV needs on Qwen3.6. `.42` (`e0cac07`, #2254, #2255) is `.40` plus two GPT-OSS commits: the SwiGLU clips with plain Float bounds
so the bf16 stream stays bf16, and a lab-only per-layer dump, off unless
`MLX_LM_GPTOSS_LAYER_DUMP` is set (GPTOSS.swift and its tests only). `.40`
(`a7374a8`, #2231) is `.38` plus the LiquidAI LFM3 text model (`lfm3`, upstream #750), its
registry entry and the #756 validation hardening. The same change moves
`swift-transformers` `1.3.5 → 1.4.0` (first release carrying
huggingface/swift-transformers#397 and #398, which LFM3's tokenizer needs) under
the token-exact round-trip gate over every served tokenizer. `.38` (`dab7764`) is
`.35` plus two commits. The first pins mlx-swift `0.32.3-macprovider.13`
(`5652692`, #2234); it is the same diff `.34` (`647b24d`) and `.31` (`9f30c01`)
put on `.32` and `.25`. The second (#2265) sends every GLM-5-Next projection of
1 to 8 decode or verification tokens to `glm5NextQMVBatch`. The GLM decode
kernels reduce in `qmv_fast` order and were bitwise to MLX only while MLX took
`qmv` for a row; on GPUs without NAX MLX now takes `qmv_mma`, so a token
projected alone (MLX) and with others (the GLM kernel) differed on the M3 Ultra
(CB rows and packed MTP verification off their serial decode). Core
`565070fe4` (tag `v0.32.4-macprovider.7`, one commit on
`v0.32.4-macprovider.6`) sends eligible affine small-M products to `qmv_mma`
from 1 to 16 rows on non-NAX GPUs, with a test that reads no row count. The
mlx-swift tag also ships the `gather_mm_offsets` and SDPA VJP kernels. The
mlx-c standalone core fetch still names `51edbb3`. `.37` (`aea3da1`) is the
same two commits on `.32`, without `.35`.

As of 2026-11-10 the LM row was `3.32.3-macprovider.35` (`c9d8a93`), on
`3.32.3-macprovider.32` (#2270): `2911424` adds the `ricursive` text model
(Ripple-65B Preview) and its registration, and `c9d8a93` sets its prefill
chunk to 2048 tokens, as mlx-lm does. New model files and one registry line;
no other model's code and no shared cache, attention or generation code
changes. No Swift, core or C pin changes. `.33` (GPT-OSS) and `.34` (#2265)
are other campaigns' tags on `.32`; whichever merges second carries both.

As of 2026-11-09 the LM row was `3.32.3-macprovider.32` (`6c27b74`),
on `3.32.3-macprovider.25`: its one commit (`6c27b74`, cherry-picked from
`73df016af`, #2244) maps a Hugging Face per-layer quantization map to module
paths in `loadWeights`, so the Solstice-AI uncensored GLM-5.3-Flash checkpoint
loads. The `GLM5Next` change is a load-time sanitizer and a value-identical
refactor of its weight-key rules; no decode line changes. No Swift, core or C
pin changes.

As of 2026-11-06 the LM row is `3.32.3-macprovider.25` (`da8f193`), on
`3.32.3-macprovider.24`: it adds `.23`'s one commit (`93234b6`, #2198), which
changes only `GLM5NextMTP.prepareDrafterState`, so the GLM-5.3 MTP head (NoPE)
prefills the last 4096 shifted prompt columns instead of all of them; prompts
within 4096 tokens are unchanged. No Swift, core or C pin changes.

As of 2026-11-05 the LM row is `3.32.3-macprovider.23` (`93234b6`), on
`3.32.3-macprovider.21` (#2198): `93234b6` changes only
`GLM5NextMTP.prepareDrafterState`, so the GLM-5.3 MTP head (NoPE) prefills the
last 4096 shifted prompt columns instead of all of them; prompts within 4096
tokens are unchanged. No Swift, core or C pin changes.

As of 2026-11-05 the LM row is `3.32.3-macprovider.24` (`39ccc0e`), on
`3.32.3-macprovider.22` (#2189): the MiniMax M3.1-Flash checkpoint loads
within 256 GB, because the gate/up tensors that load-time fusion replaces are
freed as each layer fuses instead of staying resident beside the fused weights
(`39ccc0e`). No Swift, core or C pin changes.

As of 2026-11-04 the LM row is `3.32.3-macprovider.22` (`7feb4c3`), on
`3.32.3-macprovider.21` (#2189): MiniMax M3 text model (`4f96c37`), faster
sparse decode (`3c0a551`) and one-launch RMS norms (`d755f93`), with each
sparse row keeping its own cache (`7feb4c3`) so a continuous batch matches a
serial forward of that row. No Swift, core or C pin changes.

As of 2026-11-03 the LM row is `3.32.3-macprovider.21` (`ae6aa78`), GLM-5.3
prefill commits on `3.32.3-macprovider.19` (#2198): `ad14e16` selects DSA
prefill pools with one radix-select kernel per chunk, `7f4afa3` runs the mHC
Sinkhorn as one kernel per half-layer in prefill, `bf788b9` attends sparse
prefill queries with one GEMM over their heads, and `ae6aa78` enables both
routes; `533868b` checks the deferred mHC chain bitwise at D = 4096 and
`0a5f591` fixes a Prism probe test's type-check. The deferred mHC decode split
(`c8b1eca`, `b1d8da6`, `8d0d1ed`) is reverted, so decode is `.19`'s. No Swift,
core or C pin changes.

As of 2026-11-02 the LM row is `3.32.3-macprovider.19`: one GPT-OSS sink-attention commit (#2200) on `3.32.3-macprovider.18`, six model-scoped
commits on `.12` (#2201): `b649619` gives Qwen2-VL the token-only text forward
(the `LanguageModel` default trapped on it), `421b003` applies the M-RoPE
delta an image prefill recorded for that cache in that forward, `cc14b18`
refuses a non-empty cache with unknown position state, `d757a37` drops the
recorded delta when the cache is trimmed into its image span, `c1ef060`
makes that refusal an error or NaN logits instead of a process stop, and `6f5e64b` keeps the
Nemotron-H Mamba gated norm in the model dtype (a float32 identity weight made
the residual stream float32 and cut native decode to 0.37x of mlx-lm). No
other model source and no Swift, core or C pin changes.

As of 2026-10-31, `Package.resolved` and SPEC-048 R003 select the tuple above.
It applies the LFM-only reference-prefill opt-in on the prior pinned LM
`3.32.3-macprovider.10.15.1` (`36d24585…`), Swift `0.32.3-macprovider.9`
(`29d3b933…`), core `v0.32.4-macprovider.4` (`2f512e39…`) and C `ebc88f10…`.
The previous LM already carries the expert-order correction; it is not
reapplied. Default-false Swift/C/core routing and single-token decode preserve
the existing arithmetic for GLM, Qwen and DeepSeek projections. LFM MoE alone
opts its model-owned linear projections into vendor prefill reduction order.
The Python binding retains its existing nine-argument API and passes false
for the new option; it does not change the Python reference route.
The detailed stacks below are historical context. GLM/Qwen exact-output
engine-matrix checks remain required on the designated Studio; local LFM
evidence and default-route unit checks do not substitute for those cells.

### Patch inventory

Every rebase replays these stacks and drops any patch upstream now carries
(record which, and why it is equivalent).

mlx-swift-lm (`3.32.3..abb56e45`, tag `3.32.3-macprovider.10.16.7`, branch
`codex/2151-fidelity-resume`): tag `3.32.3-macprovider.10.5` (`c8be0f61`)
plus main’s GLM packed projections, Prism/Bonsai loader and LFM expert-order
correction from `3.32.3-macprovider.10.15.1`, together with DeepSeek-V4 fidelity to DeepSeek's reference and embedded DSpark with
exact packed-prefix verification. The current successor also corrects
reference norm, rotary, hyper-connection, router and indexer arithmetic; it
retains shared MXFP8 projection tiles across two to eight DeepSeek vectors.
Throughput qualification remains separate. 10.5 is tag
`3.32.3-macprovider.10.4` (`676a62a4`) plus
shared attention/compressor/indexer work, per-row rotary offsets, keys-only
windows and geometric pool storage. 10.4 is `3.32.3-macprovider.10.3` (`baec1724`,
`dsv4/2111-port`) plus row-owned DeepSeek-V4 batched decode and incomplete
pool continuation safety. The prior tag adds DeepSeek-V4 to
`3.32.3-macprovider.10.1` (`87dc5159`, `glm53/tuple-0324`) on the
`3.32.3-macprovider.10` stack. `3.32.3-macprovider.10.2` remains an unrelated
GLM candidate outside the tuple. CPU fixture parity is separate from the
pending real-weight native four-row throughput gate and campaign freeze audit.

| Patch | Commits | What it carries |
| --- | --- | --- |
| MTP cache transactions | `87cefcd` | Public row-mapped `MTPKVCacheTransaction` stage/commit/discard/rewind. |
| Packed MTP verification | `d7404cf`, `5c8811c`, `2c36a18`, `5402834`, `47835cf`, `038edb7`, `53e32e9`, `edeee8a` | `verifyMTPPackedTargets`, exact state across rounds, row state outside drafters, serialized drafter access, standalone Qwen MTP for packed hybrid schedulers, padded zero-proposal Mamba fix, host offset mirrors, deferred Mamba commit evaluation. |
| Packed drafter | `49aa6af` | `advanceAndProposePacked`: every native row's drafter advances and proposes in one forward. |
| GDN verify checkpoint | `9500c78` | `gatedDeltaUpdateCheckpointed`, one recurrent pass, bit-identical to the split recurrence. |
| SSM mask skip | `d9897e6` | No all-true SSM mask when no packed verify row is padded. |
| Fused A3B MoE | `e787537`, `965f78e` | `MLX_LM_QWEN35_FUSED_MOE` decode/verify-width kernels; eligible only for the exact stock module types and exact quantized layout, stock path otherwise. |
| Compiled MTP verify | `1007bc6` | Qwen 3.5 verify step compiled like single-token decode (`MLX_LM_QWEN35_COMPILED_VERIFY`). |
| Compile-state ownership | `7be182c` (upstream #631, `-x`), `905170f` | The fused GDN projection and every array a verify trace reads are declared compile state. |
| Core pin | `37f0d7c`, `5203b73`, `45ffd95`, `b07d662`, `dbe8bcb` | Resolves the mlx-swift fork. |
| Tests | `8941054`, `72c4ab0` | Prepared fused-GDN compiled-verify fixture and in-place reload regression. |
| Exact prefix rewinds (upstream #622) | `b4077dc` | `RotatingKVCache` exact prefix rewinds and `KVCache.maxTrimCount` (`canTrimPromptCache(_:numTokens:)` gates per layer). |
| GLM-5-Next (epic #2029) | `414f315` .. `15d9c57` | `GLM5Next.swift`, `GLM5NextDecodeKernels.swift`, `GLM5NextAttentionCache.swift` (latent cache with exact `trim`, `GLM5NextLatentCache` / `GLM5NextBatchedLatentCache` / `GLM5NextLatentCacheBatch` for batched rows), the per-channel gated delta update, the two-input `SwitchGLU` activation, model registration, `00d8019` core pin. Batched rows equal serial bit for bit up to 8 flattened tokens per forward. |
| GLM-5-Next MTP-1 (epic #2029) | `b9ecf9b`, `6c837df`, `dcbf933`, `fa72942`, `e46cd52`, `7d8dbf5`, `5a2b4ee`, `2abf8e5`, `b25ef44`, `423aa6c`, `3d95241`, `bbdabc4`, `18ca526` | In-place verification with a one-token rewind (`mtpCacheCheckpointIndexKey` runs every column as a one-token decode step; sparse layers trim exactly, KDA restores its checkpoint; `SpeculativeCacheRewindModel` depth 1; `maxTrimCount` reports the latent cache's exact rewind depth for #622's per-layer gate), and packed verification inside continuous batching (`GLM5NextLatentCacheBatch` as an `MTPPackedVerificationCache` with per-row `GLM5NextLatentRowTransaction`, right-padded columns that attend nothing and write no cache, KDA padded columns that keep the row's state), the multi-vector projection `glm5NextQMVBatch` for 2...8-token forwards (bitwise equal to the one-vector qmv), the one-dispatch KDA verify step `glm5NextKDAVerifyStep`, and a single-sync greedy round in the shared `MTPSpeculativeTokenIterator` (same tokens; unused by the provider), the pre-final-norm hidden state and shared latent for the head (`validLatent`), and the parameterless `GLM5NextMTPDraftModel` (`GLM5NextMTP.swift`, MTP-1 drafter, block size 2, packed advance) with its registration; depth-D drafting and verification up to 7 with in-place rollback (`MambaCache` per-prefix states; the depth-1 checkpoint path unchanged) and serving at depth 1 by default (`maximumDepth`), the optional `MTPAdaptiveDepth` controller in the shared iterator (unused by the provider), verify-path kernel work (deferred hyper-connection kernels in verify, indexer inputs projected once, each weight read once per verify) and a staged-eval lab knob. |
| GLM-5-Next config validation (epic #2029) | `87dc515` | `GLM5NextConfiguration.validateModelConfiguration` rejects `index_topk` outside `index_kpool...65536` or not a whole number of pools, `index_kpool` outside `1...1024`, unknown `mlp_layer_types` / `indexer_types` values, and sparse MLP layers without `1 <= num_experts_per_tok <= n_routed_experts`. No decode-path line. |
| Qwen2-VL per-image vision attention (#2035) | `5eb60da`, `918ecc2`, `3545cb0`, `8ee6305` | MLXVLM `Qwen2VL.swift` vision blocks attend within each image (and each video frame group) instead of across all of a request's images (it used `frames[0].t`); equal-length images batch; the rotary batch axis is dropped before per-image attention. |
| DeepSeek-V4 (#2111) | `fe28d00`, `baec172` | `DeepseekV4.swift` (text model, compressed pools, HISA indexer, reference prefill plan in `prepare`), `DeepseekV4PoolCache.swift`, the `deepseek_v4` `LLMModelFactory` registration, and the tiny test fixture. `GLM5Next.swift` refactor only: `makeLimitedSwiGLU` loses `private`, `GLM5NextHyperConnection` gains a memberwise init behind the identical convenience init. |
| DeepSeek-V4 CB (#2111) | `362659f`, `676a62a` | `DeepseekV4Model.decodeBatch(_:rowCaches:)`: 1...8 ragged decode rows share projections/MoE and keep independent window/pool/indexer caches; per-row 2048+final-token prefill unchanged. Correct incomplete multi-token pool continuation; CPU tiny exactness, join/leave/reordering and boundary regressions. No native-MTP adapter or signed policy activation. |

| DeepSeek-V4 CB performance (#2111) | `c8be0f6` | Shared compressor/indexer projections and rotary offsets; one batched attention body for homogeneous rows, two for mixed dense/sparse rows to preserve exact arithmetic; keys-only windows and geometric row-owned pool storage. CPU exact 1/2/4/8-row fixtures pass; GPU parity and throughput remain pending. |
| DeepSeek-V4 reference fidelity (#2111) | `a4fd218`, `a985f94`, `7285658`, `28db1cf`, `9b5108b`, `012a2c6`, `72f8345`, `19b2c2b`, `790b4fd`, `c14b360`, `c9baca4` | `deepseek_v4` follows DeepSeek's `inference/model.py`/`kernel.py`: ratio-4 overlap state carried in `DeepseekV4PoolCache` (state, metaState, `copy()`), exact indexer top-k by default (HISA only by explicit config; prefill scores tiled under a 512 MiB workspace), float32 router (gate weight widened in sanitize), attention over each query's reference-ordered key list (window in temporal order, then the ratio-128 entries or the indexer's top-k by descending score) in the kernel's 64-key blocks with a running max and bf16 weights before the value product (query tiles for long chunks; explicit-config HISA does not batch: `batchesExactly`), compressor, expert SwiGLU/combine and head logits (`deepseekV4LinearF32`, a bf16-weight float32 GEMV kernel for up to 8 GPU rows). Tiny-fixture oracle regenerated from a port of the reference (`make_oracle.py`), within 7.6e-4 log-probability on the CPU; fixture `tid2eid` made duplicate-free. Full-model parity and throughput pending a Studio window. |
| DeepSeek-V4 CB/DSpark (#2111) | `cddd1e2`, `7c361cb`, `48fdc4b`, `098c339`, `0c0e58f` | Retains the three embedded draft stages, batches target verification projections/MoE across at most eight ragged positions, ranks cumulative confidence deterministically, and commits exact cache prefixes including ratio-4 overlap. Tests cover every rollback prefix and independent/packed rows. Swift test execution, token parity, throughput, acceptance, TTFT and peak memory remain pending hardware. |
| DeepSeek-V4 prefill feed (#2305) | `8b08f28`, `b53b302`, `e7a2560`, `e7a2560` | Prefill tiles (indexer top-k, sparse-attention scores, attention parts) are evaluated one ahead, so at most two tiles are live and the tile workspace peaks at 2x the 512 MiB budget. On `applegpu_g15d` the MoE prefill (`quantizedPrefill`) orders experts by routed row count and makes one grouped wide-kernel launch per row-count group, and serves gathered plain and split-K runs with sorted `gather_qmm_rhs` (`deepseekV4PrefillGroupedGatherQMM`, on); single-row experts and declined gathers stay per expert. Experts are processed in ascending-id batches of at most 49,152 routed rows; the per-token float32 sum keeps ascending expert order across batches. Other GPUs run the per-expert loop (`quantizedPrefillReference`). Bit-identical to the per-expert loop on the M3 Ultra at 9, 64, 1K, 8K and 32K tokens; the gather rule copies MLX's `gather_qmm_rhs` dispatch condition (`quantized.cpp`), so re-check it on every core bump. |

`784f021` (Swift 6.1 tools version) is reverted by `e81dd7c`; drop both on the
next rebase.

mlx-swift (`0.32.3..0.32.3-macprovider.9`, branch `macprovider/0.32.3`):
`d073a644`, `ca2f61d2`, `cb3559bc`, `1931b6f9`, `647bdffa`, `29d3b933` move the
`Source/Cmlx/mlx` submodule to the core fork; `0c9854fc` expects NaN for
E4M3FN `0x7F`/`0xFF` in the fp8 decode test (core v0.32.4 behavior). No API
change. The #2028 tuple used `0.32.3-macprovider.8` (`745f5e48`, branch
`macprovider/0.32.3-core0.32.2`).

MLX core (`v0.32.4..v0.32.4-macprovider.4`; the #2028 tuple carried the same
patches on `v0.32.2..v0.32.2-macprovider.5`):

| Patch | Commit | What it carries |
| --- | --- | --- |
| Batch-invariant small-M quantized matmul | `4f2d384ce` (`ff1b94832` on v0.32.2) | No `qmv_wide` (every small-M product stays on `qmv`) and no `qmm_splitk` (`qmm` reduces K in one order for every M), so a continuously batched row matches its serial result. |
| Every-thread compiled-function erase | `1e6dc0f6d` (`c9196eb71` on v0.32.2) | Freeing a compiled function erases it from every thread's compile cache, so a later function at the same address never replays a dead trace. |
| `gather_qmm` signature for mlx-c | `1b1948045` | Keeps the pre-0.32.3 `gather_qmm` signature mlx-c 0.32.3 binds. |
| Internal ops on the caller's stream | `8a9975f82`, `77cd76b31`, `2f512e399` (`91a45ed47`, `b3397bfc9`, `49d94e9fe` on v0.32.2) | Every internal call inside a stream-taking op passes the caller's stream: the `quantized_matmul` casts of `x`/`scales`/`biases`, `indices_or_default`, `gather`, `scatter`, `affine_quantize`, the bool-mask SDPA fallback, the implicit random key split (`KeySequence::next`, reached by temperature sampling), `categorical`, `layer_norm` and its VJP, `linalg` `l2_norm`/`cross`, the `fft` zero-pad, `number_of_elements`, `imag`, and nine transformation rules (vjp/jvp) that now use the primitive's `stream()`. mlx-swift runs every op on its own pooled stream, so a stream-less internal op ran on the thread's default stream: a second Metal queue, a cross-queue event wait and a separate submit per op. gpt-oss-20b decode (8-bit affine projections over float32 activations) paid 140 per token, 30% slower than 3.31.4 (#2028). Upstream v0.32.4 already passes the stream in `indices_or_default` and the SDPA fallback; the v0.32.4 rebase carries the rest (`8a9975f82`, `77cd76b31`, `2f512e399`). |

`MLXCoreStreamPropagationTests` (CI, `swift test`) enforces this on the
resolved core by running `scripts/check_mlx_core_streams.py`. The script reads
every top-level core header and source (`mlx/*.h`, `mlx/*.cpp`), takes the op
names declared with a `StreamOrDevice` parameter and the array operator
overloads the headers declare, and inspects every body with a caller stream: a
`StreamOrDevice` or `Stream` parameter (by value or reference), or a primitive
rule (`Class::vjp`/`jvp`/`vmap`, or any body using `stream()`). In those bodies
it fails on a call to one of those ops (plain or `mlx::core::`-qualified; a
local lambda that shadows an op name is not the op) whose stream argument is
not the caller's stream or an alias of it (a device such as `Device::gpu` is
not). The stream argument is normally last; `quantized_matmul` preserves its
existing stream slot before the optional `reference_prefill` argument. It also
fails on any operator overload applied to an array value, read per statement so
an expression split across lines is still one expression. It fails closed on
missing files or an empty scan. It is a lexical check, not a C++ parser: code
that hides an op behind a macro or a template the scan does not expand is out
of its reach, which the Studio per-stream accounting above still covers.
The test also checks the resolved mlx-swift's `Source/Cmlx/mlx`
gitlink and the checked-out core HEAD equal `SPEC048_MLX_CORE_REVISION`
(`scripts/read_swiftpm_pins.py`). A rebase that introduces a stream-less
internal op fails CI until that op passes the stream; run the script against
the rebased core before tagging.

### Bounded routing exceptions

Within each route, `QuantizedMatmul` is batch invariant: a row's result
does not depend on how many rows share the call. These routes still depend on
the call's shape:

- `QuantizedMatmul` (`mlx/backend/metal/quantized.cpp` ~1798) flattens
  `[rows, chunk]` to `M = rows x chunk` and takes `qmv` (`qmv_quad` at K
  64/128) below `vector_limit`, `qmm` at or above it.
  `vector_limit = get_qmv_batch_limit(K, N, device)` for transposed weights
  (4 otherwise); across every architecture generation, device class and shape
  its largest value is 33 (M3 Ultra: 32 for K, N <= 2048, 18 up to 4096, 12
  above; M5-class: 33/25/13). **Prefill is enforced by the CB grouping
  rule** below: a chunk co-batches only at 33 tokens or more, where it
  already takes `qmm` alone. Before that bound, on the Studio every
  Qwen3.6-27B projection has limit 12, so a 6-11-token chunk took `qmv` alone
  and `qmm` beside a second row. Keyed hybrid rows prefill their generation
  prompt (about 5 tokens after the last `<|im_start|>` checkpoint) as their own
  final chunk, so equal-length keyed rows grouped it: on build `af3144ee9`
  12 of 126 grouped 27B rows differed from their lone greedy runs, and 0 of
  126 on the fix (`audits/2026-10-10-mlx-swift-lm-332/ROUND3_FIXES.md`). Decode carries one token per row, so `M` is
  the decode row count. **Decode is enforced by
  `ContinuousBatchDecodeRouteBound`** (`ContinuousBatchScheduler.swift`, a
  port of `get_qmv_batch_limit`): a decode forward carries at most the
  device's smallest vector limit minus one rows (Ultra 11, M1/M2 non-Ultra
  5, M3-or-later non-Ultra 12; the K or N above 4096 branch, which every
  served output head reaches), and more active rows decode in consecutive
  forwards. The serve log prints
  `event=continuous_batch_decode_row_bound max_decode_rows_per_forward=N`.
  Packed native-MTP verification multiplies `M` by the verify width:
  `PagedKVSharedForwardBackend.verifyNativeMTPPackedRound` verifies a round
  in consecutive packed forwards of at most the same bound in target tokens
  (rows x the group's widest row; one row wider than the bound verifies
  alone). Studio, A3B, width 2: 8 rows in one forward (16 tokens) were not
  bit-identical to their lone verification, 5 and 2 rows were. Without the
  decode bound, 16 rows of unequal length in one forward flipped 30-38
  greedy tokens out of 256 against their lone runs (A3B fused on/off, 27B);
  with it, 0.
- `GatherQMM` (`mlx/backend/metal/quantized.cpp` ~1901) takes
  `gather_qmm_rhs` for sorted gathers when `M == 1`, `B >= 16` and
  `B / E >= 4`, otherwise `gather_qmv`. MoE expert projections sort once a
  call carries 64 or more expert selections (`SwitchGLU`), with `B` =
  tokens x top-k; Qwen3.5 then also takes the direct weighted reduction.
  Decode stays below the `gather_qmm_rhs` switch: A3B (256 experts, top-8) at
  8 rows is `B / E = 0.25`, and decode/verify widths of at most seven tokens
  per row take the fused path when it is on. With `MLX_LM_QWEN35_FUSED_MOE=0`,
  8 decode rows reach 64 selections and switch to the sorted gather and the
  direct reduction (still `gather_qmv`); the 2026-10-10 grouped-prefill probe
  (`audits/2026-10-10-mlx-swift-lm-332/ROUND1_FIXES.md`) found 14/14 rows
  token-identical to their lone runs at 8 rows.
  **Prefill is enforced by the CB grouping rule.** Continuous batching groups
  up to four prefill rows with one chunk length into one forward (at one
  cursor, or at different cursors under ragged shared prefill), and a group
  carries every row's selections. Before the rule, a
  32-127-token A3B chunk took `gather_qmv` alone and `gather_qmm_rhs` when
  grouped, and greedy outputs depended on the neighbours (Studio, build
  `38aff2880`: 69 of 108 grouped rows differed from their lone runs, exactly
  in the groups whose combined selections reach 1024). Now
  `ContinuousBatchPrefillGroupingRule` (`ContinuousBatchScheduler.swift`,
  SPEC-038 FR-CB2 v0.3.12-v0.3.14) co-batches a chunk only when it is at
  least 33 tokens (the `QuantizedMatmul` bound above) and, on MoE models,
  `chunk x top-k >= max(16, 64, 4 x experts)`, read from the loaded model's
  `config.json` (A3B: 128 tokens; Qwen3.6-27B: 33). Shorter chunks prefill
  alone; an MoE configuration without both counts, or a configuration that
  declares no quantization or excludes a layer from it, prefills every chunk
  alone. The serve log prints
  `event=continuous_batch_prefill_grouping min_grouped_chunk_tokens=N` at
  scheduler build. At the default 512-token chunk the scheduler balances
  the chunks of an uncached prompt of 128 or more tokens to at least 128
  tokens each, so long prompts still group (R015: 1536/4096 tokens in
  512-token chunks).
  Every grouped row prefills its own balanced chunk, so grouping never
  changes a row's chunk partition.
  The rule's constants are the fork's routing bounds: a rebase that changes
  `get_qmv_batch_limit`, the `GatherQMM` condition or the `SwitchGLU` sort
  threshold updates them.
- Unquantized matmuls (steel GEMM) take `gemv_wide` for 2-15 rows and pick
  split-K partitions and tiles from M. The served Qwen3.6 text paths have no
  unquantized matmul (the only unquantized text weights are the depthwise
  `conv1d` of the linear-attention layers, a per-row kernel; the unquantized
  vision tower does not run for text). The grouping rule never groups a model
  whose configuration declares no quantization or excludes a layer.
- Attention picks its kernel from the query length, key length, head
  dimensions and mask, never from the batch. Equal-offset grouped rows share
  chunk length and key length, so they take the same attention route as each
  row alone. With head dimension 256 and more than 8 query tokens the unfused
  path runs batched GEMMs whose tile size follows `rows x heads x L x keys`;
  tiles change the blocking, not each element's K accumulation order.
  Rows of different lengths share one KV buffer padded to the longest row,
  and attention routes follow the padded length. The unfused prompt path
  (query length over 8, head dims 192/256) blocks its GEMMs by it (Studio,
  bfloat16: up to 2.4e-4 apart), so every padded prompt row attends in its
  own call over exactly its own keys with the causal mask. The vector
  decode/verify kernels (query length at most 8) pick one or two passes
  (1024 keys on Max/Ultra, 4096 with GQA elsewhere), the two-pass partition
  count (Ultra with 6 or more simdgroups: 128 / 512 / 1024 at 16384 and
  65536 keys) and the no-mask `_gqa` first pass from it; both kernels deal
  key `i` to partition `i mod P` and skip masked keys, so a padded row keeps
  its lone bits exactly when its own key length selects the padded call's
  route. `PagedKVBatchLayerCache.updateAndAttend` keeps one padded call for
  those rows and gives every other padded row its own call over exactly its
  own keys and query columns, with the mask its lone call takes (none for
  decode, its slice of the packed mask for verification); an unknown route
  always splits. `PagedKVVectorAttentionRoute` ports the dispatch (core
  `scaled_dot_product_attention.cpp` lines 754-763, 772-812, 1508, 1577 at
  `v0.32.4-macprovider.4`; the file is unchanged since `.1`); `testVectorAttentionRouteMatchesTheCoreDispatchBoundaries`
  pins every boundary, and `testSharedDecodeAndVerifyAttentionMatchLoneBitsAtServedHeadDims`,
  `testSharedDecodeWindowAttentionMatchesLoneBitsEveryStep` and
  `testRaggedPrefillAttentionMatchesLoneCausalAttentionBitwise` check every
  row bit for bit through the batch caches (Metal hosts only; run them on the
  Studio at each rebase). The table tests pin the ports, not core: a core
  change is caught by `testCoreRoutingSourcesMatchThePortedDispatch`, which
  hashes the resolved core's `get_qmv_batch_limit`, the `sdpa_vector_2pass`
  partition choice, the one/two-pass choice and `kernels/sdpa_vector.h`;
  when it fails, re-derive the ports and both tables before updating the
  digests. Split rows take their lone call's mask only under plain masks the
  batch cache built (padding and causality, no window); under any other
  array mask each split row attends with its own slice of that mask.
  Sliding-window decode rows attend over their presented suffix. A padded
  call the cache cannot isolate (stored keys not matching a row's extent,
  an unmasked multi-token call) is treated like a model calling SDPA
  itself. The FR-CB10 self-check result is keyed by this isolation policy
  and the device's forward bounds (`ModelRuntime.continuousBatchingSelfCheckRuntimeBuild`). Before the fix (Studio, head dim 256, 16/2 heads)
  rows of 600-1023 keys padded past 1024 and a 4095-key row padded to 16400
  differed by up to 2e-3. A model that calls SDPA itself bypasses this;
  any padded update that reaches the batch cache outside `updateAndAttend`
  (prefill, decode or verification) fails that forward's rows before
  sampling, and from then on the backend forms no ragged groups and decodes
  and verifies one row per forward
  (`event=continuous_batch_ragged_prefill_disabled reason=attention_outside_cache phase=...`).

  Why provider-side and not a core-fork change: the batch cache owns each
  row's real key extent, so it can make exactly the lone row's call. A core
  change (fixed key partitioning in the vector kernels) would still leave the
  pass-count, GQA-variant and unfused prompt-path differences, change every
  serial request's numerics, and need three new fork tags and a SPEC-048 R003
  tuple revision. The cost is the dispatch port above, re-derived at each
  core rebase.
- Non-transposed small-M products keep `qvm` / `qvm_split_k`. The served
  quantized linears are transposed, so serve shapes do not use them.
- `QQMatmul` always takes the vector route. It is independent of `M`, so it
  cannot split a row's result by batch size.

A new model, expert count, top-k, or batch/prefill shape re-runs the startup
isolation probe and re-derives these bounds before it serves.

### Pin sites

Moving a tag changes these together. The checks that catch a disagreement:

- `phase3-binary/Package.swift` against `phase3-binary/Package.resolved`: the
  CI `swift-package-lock` job resolves with
  `-onlyUsePackageVersionsFromResolvedFile`.
- `Package.resolved` against `KVBuildIdentity.mlxSwiftLMRevision`
  (`KVConversationColdTierAdapter.swift`): `KVBuildIdentityDriftTests`.
- `Package.resolved` against `scripts/read_swiftpm_pins.py`, which holds the
  reviewed fork tuple (fork revisions and upstream bases): the reader fails
  closed on an unreviewed fork revision, and
  `scripts/tests/test_upstream_watch.py` reads the checked-in file.
- `read_swiftpm_pins.py` against the SPEC-048 R003 fork table:
  `ReviewedForkTupleSourceTests` in `test_upstream_watch.py`.
- `scripts/check-upstream-throughput-blockers.sh` imports the tuple from
  `read_swiftpm_pins.py` and carries no revision of its own; the same test
  class fails if it hardcodes one or binds a different value.

The native-MTP bench (`NativeMTPHardwareE2ERunner.upstreamRevision`) reads
`KVBuildIdentity`, and `scripts/native_mtp_rehearsal_release.py` reads
`Package.resolved` through `read_swiftpm_pins.py`.

### Per-rebase acceptance gate

Mandatory for every new fork tuple, in addition to the matrices below. Record
results in the evidence header.

| Row | Required proof |
| --- | --- |
| Patch replay | Each inventory patch applies or is dropped with a recorded upstream equivalent; the fork tests for every touched surface pass. |
| Startup batched-isolation (fused MoE on) | On the Studio A3B tuple: `established=true`, `proven=true`, `crossRowDivergences=0`, `paged_kv_decision=attached`, with the fused path active. |
| Startup batched-isolation (fused MoE off) | The same with `MLX_LM_QWEN35_FUSED_MOE=0`. |
| CB enable gate | The rows of `docs/runbooks/continuous-batching-enable-gate.md` that run on the Studio pass on the new build; an open row that also fails on the previous build is recorded, not hidden. |
| Native-MTP R015 | Required when a decode-path line changed since the last R015 evidence (AGENTS rule 2): name the line, or record that none changed. |
| Cross-thread model reload | A reload loop that frees and rebuilds models across threads shows zero stale trace replays (every replay bit-exact to a fresh trace). |
| Compile-state ownership | Every compiled trace declares every model array it reads; the compiled verify/decode steps stay bit-identical to the general path on a `prepare()`d model, including after weights are reloaded in place. |
| Fused-layout eligibility and fallback | The stock A3B layout is fusable; mismatched layouts, rotated `SwitchGLU`, and adapter-backed projections fall back to the stock path. |
| Weight-file discovery | Every `.safetensors` file the rebased mlx-swift-lm loader can consume (`safetensorWeightURLs`, index and additional files included) is inside the native-MTP observer's recursive scan (SPEC-048 MTP-2). |
| Routing bounds | The core routing patches still apply, and the bounded exceptions above are re-derived for the new upstream, including the constants in `ContinuousBatchPrefillGroupingRule` and the `get_qmv_batch_limit` port in `ContinuousBatchDecodeRouteBound` and the `sdpa_vector` dispatch port in `PagedKVVectorAttentionRoute` (their table tests and the Metal-host bitwise attention tests pass on the Studio). |
| Grouped short prefill | On the A3B tuple with CB on, 32-127-token prompts sent concurrently in pairs and quads behind a decoding row produce exactly their lone greedy outputs, fused MoE on and off. The same on the dense 27B tuple with keyed (`conv:`) prompts, whose generation-prompt tail chunk is below the 33-token bound. |
| DeepSeek-V4 grouped prefill | On the Studio (`applegpu_g15d`): `swift test --filter DeepseekV4GroupedPrefillTests` in the fork reports 0 mismatches for every case, including the gather-vs-per-expert `quantizedMM` rows; a core or Swift pin move that changes MLX's `gather_qmm_rhs` dispatch rule must update `deepseekV4GatherTakesRHS` first. |

## Package and toolchain preflight

| Gate | Required result |
| --- | --- |
| Fork tags | Every fork in the tuple has a new immutable tag on the rebased stack, pushed before the pin moves; each link pins the next by full revision (see [Fork model](#fork-model)). |
| Deterministic resolution | A clean `Package.resolved` regeneration resolves the reviewed exact graph; no branch dependencies or unexplained transitive drift. |
| Protected toolchain | Debug and release manifests/builds pass on the protected Xcode/Swift pair. A newer pair requires its own migration and release-runner proof. |
| API inventory | Compile errors and deprecations from `GenerateParameters`, cache creation/configuration, model factories, loading and generation are explicitly adapted and reviewed. |
| Core provenance | The core MLX revision carried by `mlx-swift` is recorded; a newer standalone core release is not claimed unless it is actually bundled. |

Pin bumps that change tokenizer cleanup rules must re-run the table-driven incremental cleanup oracle in `StreamingEmitterCleanupRewriteTests`.

## Serving-family snapshot — 2026-10-29

This snapshot reads main at `7c55c5ed2`; it is not a new qualification result.
Every runtime cell marked **T** uses the exact common production fork tuple in
[Fork model](#fork-model): mlx-swift-lm **3.32.3-macprovider.10.15.1**
(`36d24585f9373c2661f61f5e5b485c8d66c43a2b`), mlx-swift
**0.32.3-macprovider.9** (`29d3b93375cc56cd2649b40e4310a8bc445e9874`),
and MLX core **v0.32.4-macprovider.4**
(`2f512e3997349c8648f5d7c5113eb2c825aa242d`). MLXLLM and MLXVLM below are
modules from that same mlx-swift-lm fork, not separate engines or pins.

CB support means the exact identity may attempt attach and the runtime
parity/isolation/self-check gates; it does not assert a live slot grant for
all machines. Signed CB grants are tuple-specific. Prefix retention means
keyed KV/snapshot reuse under SPEC-024 and the memory budget, not guaranteed
residency or a guaranteed hit. **Unknown** explicitly marks unestablished
family-specific live acceptance. The catalog's `recommendable` status alone
does not establish current deployment.

| Serving family / catalog keys | Runtime engine and fork pin | CB status | Native MTP and profile | Prefix retention |
| --- | --- | --- | --- | --- |
| GLM-5.3-Flash — `zai-org/glm-5.3-flash` | MLXLLM `glm5_next`, T | Exact KDA/DSA hybrid admitted; signed four-slot grant with `cached_turns_accepted=true`. | Greedy live: `glm5_next_mtp_v1`, `native_mtp_greedy_text_v1`, depth one, one native row. Sampled qualification pending #2144. | Whole-stride serial prompt snapshots; role-marker CB snapshots under the signed cached-turn grant (SPEC-024-R005). Agent snapshots obey headroom bounds. |
| Qwen3.6 — `qwen/qwen3.6-27b`, `qwen/qwen3.6-35b-a3b` | MLXLLM Qwen3.5 dense/MoE implementations, T | Exact hybrid identities admitted. Signed policy entries cover 35B-A3B; their cached-turn grant is false. Current live slots otherwise unknown. | Signed 35B-A3B entry: `qwen3_5_mtp_v1`, `native_mtp_sampled_text_v1`, depth one, one native row. No 27B entry; current live use unknown. | Keyed recurrent checkpoints/prompt snapshots; CB cached-turn admission remains independently gated. Family-wide live retention unknown. |
| gpt-oss — `openai/gpt-oss-20b`, `openai/gpt-oss-120b` | MLXLLM `gpt_oss` / Harmony handling, T | Only exact 120B mixed sliding/full-attention identity admitted. 20B is excluded from this paged-CB exception; live slots unknown. | No signed admission/profile. | Keyed hot-cache eligibility follows runtime trim/checkpoint support; ordinary contiguous disk seed is unsupported for mixed caches. Family-specific live retention unknown. |
| Llama — `meta-llama/llama-3.1-8b-instruct`, `meta-llama/llama-3.2-3b-instruct` | MLXLLM Llama, T | Base contiguous fp16 KV route eligible; no signed family grant in current CB policy. Live slots unknown. | No signed admission/profile. | Standard keyed contiguous-KV reuse; persistence only for supported unquantized cache classes. Current live retention unknown. |
| LFM2.5 — `LiquidAI/LFM2.5-24B-A2B-MLX-4bit` (prepared, absent from current candidate catalog) | MLXLLM `LFM2MoE`, T | Exact 40-layer one-slot short-convolution hybrid provisionally admitted for ordinary-CB evaluation. Qualification/activation unknown; catalog quality gate remains pending. | Ordinary-only exception; no signed native-MTP admission/profile. | Fixed reference-plan prompt snapshots for serial serving. Live acceptance unknown. |
| Qwen3.8 — `qwen/qwen3.8-27b` | MLXLLM Qwen3.5 dense implementation with Qwen3.8 template/identity handling, T | Exact hybrid identity admitted; no signed CB policy entry. Live slots unknown. | No signed admission/profile. | Keyed checkpoint reuse subject to actual cache support; family-specific live retention unknown. |
| Bonsai — `prism-ml/ternary-bonsai-2-2b-mlx-2bit` (`candidate`) | MLXVLM `PrismHadamardQwen35` schema-2 loader, T | Exact 24-layer hybrid, ordinary-only provisional exception; three-row lab parity recorded. Production attach/self-check pending. | No head in the admitted config; no native-MTP admission/profile. | Owned artifact/cache snapshots and bounded keyed retention; production retention unknown. |
| DeepSeek V4 — `deepseek/deepseek-v4-flash` | MLXLLM `deepseek_v4`, row-owned pools, T | Catalog advertises serial serving. Row-pool CB implementation exists; production enablement pending #2151. | No registered provider adapter or signed admission/profile. | Fixed 2048-token reference-plan snapshots; ordinary CB row snapshots implemented. Live CB retention unknown. |
| Qwen3.5 — `qwen/qwen3.5-27b`, `qwen/qwen3.5-35b-a3b` | MLXLLM Qwen3.5 dense/MoE, T | Exact hybrid identities admitted; no signed CB policy entry. Live slots unknown. | Adapter code does not grant these identities admission; no signed profile. | Keyed checkpoints; 27B serial snapshots preserve whole prefill strides. FP32 keyed paths remain serial. Current live retention unknown. |
| Qwen3 dense — `qwen3-8b`, `qwen3-32b` | MLXLLM Qwen3, T | Contiguous fp16 KV eligible; signed four-slot entry for `qwen3-8b` has cached turns false. 32B live slots unknown. | No signed admission/profile. | Standard keyed contiguous-KV reuse; CB cached-turn grant remains separate. Current live retention unknown. |
| Qwen3 MoE/Coder — `qwen/qwen3-30b-a3b-instruct-2507`, `qwen3-coder-30b-a3b-instruct` | MLXLLM Qwen3 MoE, T | Base Qwen route requires measured MoE isolation and exact attach/self-check; no signed policy entry. Live slots unknown. | No signed admission/profile. | Standard keyed reuse where cache trim/ownership permits; family-specific live retention unknown. |
| Qwen2.5 Coder — `qwen2.5-coder-32b-instruct` | MLXLLM Qwen2, T | Base contiguous fp16 Qwen route eligible; no signed policy entry. Live slots unknown. | No signed admission/profile. | Standard keyed contiguous-KV reuse; current live retention unknown. |
| Qwen2-VL — `mlx-community/qwen2-vl-2b-instruct-4bit` | MLXVLM Qwen2-VL, `qwen2vl-inline-v1`, T | Family recognition alone is not a qualified vision-CB tuple; current CB acceptance unknown. | No signed admission/profile. | Vision profile identity remains part of reuse eligibility; current family-specific retention unknown. |
| Gemma 4 — `google-gemma-4-26b-a4b-it` | MLXLLM Gemma 4, T | `gemma4` outside recognized paged-CB families; serial fallback. | No signed admission/profile. | Mixed runtime caches cannot use the ordinary contiguous disk seed; hot retention/live acceptance unknown. |
| GLM-4.5-Air — `z-ai/glm-4.5-air` | MLXLLM `glm4_moe`, T | Outside recognized paged-CB families; serial fallback. | No signed admission/profile. | Family-specific retention unknown. |
| Nemotron — `nvidia/nemotron-3-nano-30b-a3b` | MLXLLM `nemotron_h`, T | Outside recognized paged-CB families; serial fallback. | No signed admission/profile. | Recurrent cache eligibility is runtime-gated; ordinary contiguous disk seed unsupported. Live retention unknown. |

Catalog coverage: all 21 keys in
[`autotune-candidates.json`](../../phase3-binary/catalog/autotune/autotune-candidates.json)
are covered above, including the candidate Bonsai row; LFM2.5 is an additional
prepared-family row, not an asserted catalog activation. The current
`not-buyer-serving.json` exclusion list is empty.

Factual authorities:

- [SPEC-039](../../specs/SPEC-039-paged-kv-attention-engine.md), FR-PKV12, and
  [`PagedKVAttachGate`](../../phase3-binary/Sources/MacProviderCore/PagedKVEngine.swift)
  define family/cache admission; `ModelRuntime.pagedKVModelCapabilities` defines
  exact hybrid identities, and `ModelRuntime` selects the LLM/VLM loader.
- [CB policy](../../phase3-binary/catalog/autotune/continuous-batching-policy.json)
  and [native admission](../../phase3-binary/catalog/autotune/native-mtp-admission.json)
  establish checked-in signed grants, not independent proof of live use.
- [SPEC-024](../../specs/SPEC-024-prefix-cache-billing.md), FR-CI2/FR-CI2a and R005,
  and `ModelRuntime` snapshot policies define retention. `ConversationCache.swift`
  enforces ownership and budget; `5c730ebf8` / `8d5c45109` refine reachable-capacity
  budgeting and its regression coverage. `7c55c5ed2` adds counters, not a retention
  guarantee.
- [SPEC-048 R003](../../specs/SPEC-048-native-mtp-serving.md) and
  [`Package.resolved`](../../phase3-binary/Package.resolved) bind T. See the
  [release narrative](../releases/provider-cli-1.8.277-notes.md) for promotion,
  the current GLM profile boundary, and next-cut identity rebinding.

## Token-exact model and protocol matrix

Run temperature 0 with identical fixtures and parameters. Unless a row explicitly documents an intended upstream correction, baseline and candidate token IDs, EOS/stop reason, tool-call payload, and accounting must match exactly.

| Row | Required proof |
| --- | --- |
| Dense control | Existing Llama-family and Qwen dense models load and generate exact baseline output. |
| Gemma 4 MoE | Reviewed Gemma 4 26B-A4B artifact loads, generates, stops, and reports usage without loader/shape mismatch. |
| GPT-OSS plain text | Harmony plain-text response has no channel/control-token leakage. |
| GPT-OSS reasoning | Analysis/final channel extraction and hidden/reported token accounting match the current contract. |
| GPT-OSS tools | Tool rendering, recipient/channel parsing, argument bytes, and terminal handling match; upstream parser adoption does not double-parse Macprovider's implementation. |
| Qwen tools | Qwen XML/JSON grammar covers hyphenated names, declared-tool allowlisting, null/default schemas, and streaming fragments. |
| Nemotron tools | Nemotron template, tool grammar, EOS, and accounting remain exact. |
| Stop handling | EOS IDs, explicit stop strings, multi-token stops, cancellation, and max-token termination have exact output and completion-token counts. |
| Safetensors indexes | Single-file and sharded/indexed artifacts resolve the intended tensors and reject ambiguous/missing files. |
| Null/default schemas | Absent, null, empty and default-valued tool schemas remain deterministic and fail closed where required. |

## Cache, prefill, compile, and speculative matrix

| Row | Required proof |
| --- | --- |
| Reusable fp16 KV | Two-turn and multi-turn hot reuse recover late prior-turn facts; cache offsets equal the committed canonical token ledger. |
| Quantized reusable KV | #965 real-model ownership/aliasing/mutation tests pass before `kvBits` is re-enabled for any `conversation_key`. Until then Macprovider must fail closed to fp16 reuse. |
| Cold-tier ABI | Persist/promote/reuse passes with exact identity; old dependency-version cache state is invalidated or explicitly migrated, never silently read. |
| Paged KV | Default-off behavior, descriptor admission, bridge capability and metallib/kernel parity remain intact; no unsupported tuple becomes routable. |
| `.remainder` prefill | Legacy/current prefill boundary produces exact tokens and accounting across below/equal/above-step prompts. Every generation path that chunks through mlx-swift-lm `PrefillParameters` (the serial paths) keeps legacy `.remainder` chunking until a reviewed balanced-prefill migration passes the next row. Continuous batching does not use `PrefillParameters`: `ContinuousBatchScheduler.prefillEnd` balances its own chunks, qualified separately under SPEC-038 FR-CB2 (serial/shared-forward parity on the same partition) and constrained by the prefill grouping rule above. |
| Balanced/adaptive prefill | Evaluate only after `.remainder` parity is green, as its own reviewed migration: exact output and accounting against `.remainder`, memory bounds, and cancellation behavior must all pass before any path leaves `.remainder`. |
| Compiled decode (generic) | The generic `GenerateParameters` compile path stays off until #964/upstream #406 is released and stateful KV offsets, retrace and failure recovery pass. This row does not cover the model-specific compiled traces below. |
| Compiled decode/verify (Qwen 3.5, fork) | The fork's model-specific compiled single-token decode segments and compiled MTP verify step (`MLX_LM_QWEN35_COMPILED_VERIFY`) stay on only while the per-rebase compile-state rows pass: bit-identical to the general path, every array a trace reads declared as compile state, zero stale trace replays across model reload. They are not the generic compile path and do not satisfy or reopen #964. |
| Speculative pre-wrap | Exact target-only output parity with accepted/rejected draft paths in streaming and non-streaming modes. |
| Speculative cache wrap | #377 crosses the rotating-window boundary and proves exact rollback. While upstream #424 is unresolved, classic production speculation remains disabled by default; the global-context boundary check is defense in depth, not enable authority. |
| Speculative failure | Draft load/generation/cancellation failure falls back before mixed output and leaves no conversation lease or stale cache state. |
| Concurrency | Concurrent model requests, load/swap, cancellation, heartbeat and coordinator control traffic remain responsive and isolated. |

## Artifact and release parity

This matrix is subordinate to
`docs/runbooks/provider-cli-release-verification.md`. A GREEN engine matrix does
not authorize publication unless the complete provider release contract also
passes, including previous-stable updater behavior, nested-signing posture,
immutable downloaded-asset verification, live authority/recommendation checks,
and failed-publication recovery.

- Build with `phase3-binary/dist/package.sh` or the release workflow, not only `swift run`.
- Verify the installed executable and every packaged metallib against immutable SHA-256 values.
- Prove the metallib was built for the same resolved MLX graph as the executable.
- Run model load/generation from the installed release candidate with the worktree absent from `PATH`.
- Verify standalone CLI and Malibu-packaged CLI byte identity where both ship.
- Reject benchmark records whose dependency metadata differs from `Package.resolved`.
- Run cold start, warm start, model swap, cancellation, restart/reboot, and failure recovery.

## Performance evaluation (only after all correctness rows are green)

Measure TTFT, decode tok/s, peak RSS, Metal memory, energy/thermal state, and concurrency responsiveness against identical artifacts and fixtures. Report regressions as well as improvements. Existing catalog and regression budgets remain release gates; an unexplained failure outside those budgets is RED. oMLX may be used as a benchmark/reference implementation, never as proof that the Swift runtime is correct.

## Decision

- **GREEN:** every applicable correctness, artifact, and performance-budget row passes; no unexplained token/accounting delta; package and toolchain gates pass.
- **RED:** any correctness, ownership, rollback, accounting, tool parsing, cold-cache ABI, artifact-parity, or unexplained performance-budget failure. Revert the pin candidate.
- **BLOCKED:** required upstream release/package/toolchain condition is absent. Keep production pins unchanged.

Current campaign tuple (2026-10-23, epic #2029 and #2111): fork `mlx-swift-lm 3.32.3-macprovider.10.3` (`baec1724…`, `3.32.3-macprovider.10.1` (`87dc5159…`, on `3.32.3-macprovider.10`) plus DeepSeek-V4, upstream `3.32.3`), fork `mlx-swift 0.32.3-macprovider.9` (`29d3b933…`, upstream `0.32.3`), and fork MLX core `v0.32.4-macprovider.4` (`2f512e39…`, upstream `v0.32.4`). Protected baseline (2026-10-17, #2041): fork `mlx-swift-lm 3.32.3-macprovider.9.4` (`ce3bb523…`, upstream `3.32.3`; `.9` (`dbe8bcb3…`) plus the Qwen2-VL per-image vision attention fix only), fork `mlx-swift 0.32.3-macprovider.8` (`745f5e48…`, upstream `0.32.3`), and fork MLX core `v0.32.2-macprovider.5` (`49d94e9f…`, upstream `v0.32.2`), built on Xcode 26.6 / Swift 6.3.3 / macOS SDK 26.5; `swift-transformers` and `swift-jinja` exactly as pinned in `phase3-binary/Package.resolved`. Previous baseline (2026-09-04): `mlx-swift-lm 3.31.4`, `mlx-swift 0.31.4`, `swift-transformers 1.3.4`, `swift-jinja 2.4.2` on Xcode 16.4 / Swift 6.1.

`swift-transformers` was moved `1.0.0 → 1.3.3` by Dependabot #1336 without the
#966 token-exact gate, then to `1.3.4` under that gate (2026-09-04). The gate is
recorded in `audits/2026-09-04-swift-transformers-134/GATE.md`: token-exact for
all byte-level/BPE catalog families (Qwen, Llama, GPT-OSS); Gemma carries five
intended Unicode corrections (invalidate Gemma Unicode-heavy KV caches);
Nemotron is newly loadable. `mlx-swift-lm` / `mlx-swift` were frozen throughout.

`swift-transformers` moved `1.3.5 → 1.4.0` with the LFM3 fork pin (#2231,
2026-11-11), because LFM3 needs BPE `ignore_merges` and code-point regex
splits. The #966 gate ran over all 26 served tokenizers (552 corpus rows):
1.4.0 matches HF `tokenizers` on every row. Token IDs that changed from 1.3.5
all moved onto the reference: DeepSeek-V4-Flash code and special-token rows,
one Gemma 4 half-width kana row, and the LFM2.5 and LFM3 code rows. Decode
cleanup now round-trips exactly for Llama, Gemma 4 and LFM3. On Swift 6.1+
toolchains the 1.4.0 manifest pins yyjson `0.13.0` (was `0.12.0`).
