# SPEC-037 — KV survival across provider restarts (encrypted provider-local disk tier)

Version: v0.2.9
Status: draft (v0.2 fleet/recurrent implementation and acceptance in progress)
Owner: provider runtime / prefix-cache persistence
Decision source: `docs/research/RESEARCH_233_KV_SURVIVAL_RESTART_MEMO.md` (landed decision memo, commit `d6881b14`)
Audit history: R1+R2+R3 five-lane audits (codex code/security/architect + adversarial verificator + product critic) reconciled in this text. R2 forced: positive synthetic-key sub-namespace (the shipped `conv:` validator makes prefix-exclusion gating unsatisfiable), per-entry Keychain DEKs as the rollback-proof revocation anchor, purge-generation stamping at lease acquisition, rotation-intent journal, byte-level format grammar, write-side staging caps, and `allow_buyer_keys` rejected in v0.1. R3 forced: non-circular AAD projection (blob hash out of AAD), single-key purge lease fencing, lock inode outside the deletable tree, incoming-vs-served model identity split, DEK lifecycle on eviction, and control-plane state bounds. v0.1.2: Keychain mode for the shipped naked Developer ID CLI is the process-default / login keychain (same store as provider credentials); Data Protection Keychain is used only when a named access group is set on a profiled bundle. v0.1.3: RESEARCH_233 Q6 on the live Qwen3-Coder-30B-A3B 4-bit tuple is unquantized `KVCacheSimple` (`kv_bits=null`, ~98 KiB/token; KVS-01a evidence). Q7 q4 KV is not the active representation. FR-KVP9 promotion hard ceiling rises to 1 GiB so the memo's 8k FP16 class is configurable; the default stays 256 MiB. Codec stays `kvsurv-codec-v1`. KVS-01b evidence is not claimed here. v0.1.4: hybrid entries (any recurrent `ArraysCache`/`MambaCache` layer, with SPEC-024 v0.2.5 recurrent-state checkpoints) are hot-tier only and never persisted or promoted. v0.1.5: decode-path exclusion is explicit for both `classic_draft_spec` and `native_mtp`; neither path may enter persistent or hot conversation-cache lifecycle. v0.2.1 (#2015): a batched hybrid first turn's serial cache carries the terminal checkpoint state in its recurrent layers, so codec-v2 capture sees complete canonical state instead of an empty placeholder; both staging ceilings default to 1 GiB on hosts with at least 64 GiB of memory (256 MiB below), because a Qwen3.6-35B-A3B entry needs ~61 MiB per recurrent checkpoint plus 20 KiB/token and its promotion staging is twice its decoded size. v0.2.2 (#2015): the tier is on by default (AGENTS.md rule 11). Basis: KVS-01a and KVS-01b restart-survival evidence (`docs/runbooks/kv-survival-kvs01a-enable-gate-evidence-2026-09-20.md`, `docs/runbooks/kv-survival-kvs01b-8k-gate-evidence-2026-09-21.md`) and the R016 Studio acceptance on the #2032 build (14/14; median repeat-prefix TTFT 750 ms with the tier on against 3,523 ms off). KVS-02 (same-family model switch misses) and KVS-03 (same model id, different artifact SHA misses) passed as Studio smoke runs (`docs/research/RESEARCH_ROADMAP.md`, RESEARCH_233 row), and the AC-2 per-envelope-field mutation and wrong-epoch fixtures cover the remaining variants. Caps, staging defaults, the fleet-grant gate and fail-closed activation are unchanged. Privacy-class requests bypass the tier per request (SPEC-049 v0.6.0, SPEC-049-R010), so an enabled tier no longer removes a provider from the privacy class.

## Amendment v0.2.9 — 12-hour retention

Related: #2552.

`retention_minutes` defaults to 720 and the hot-tier TTL to 43200 s, matching
SPEC-024 v0.2.20. Configured values are unchanged.

## Amendment v0.2.8 — per-request route class in both cache tiers

Related: #2462.

SPEC-038 FR-CB9 v0.3.61 adds the `mixed` process mode: the process route is
`stock_order`, and each native-admitted request runs on `row_invariant`,
fixed at admission for its whole life. One process can therefore write KV on
two routes, so the v0.2.5 statement that in-memory caches never cross routes
because a process keeps one route holds only outside `mixed`. Every cache
entry MUST carry the route class of the request that wrote it, not the
process route:

- the in-memory conversation cache (FR-KVP2) stores the writing request's
  route class with each entry, and a `begin()` lookup by a request of a
  different route class is a miss, before the LCP predicate runs; it never
  serves the entry and never leaves the key busy;
- the disk tier writes the writing request's class into the decode path
  class (FR-KVP4 item 10): `ordinary` for a `row_invariant` request,
  `ordinary+stock_order_small_m` for a `stock_order` request. A promotion
  checks the class against the requesting request's route, and a different
  class is a `disk_miss_envelope` (outcome table row 12).

The class strings, and the behaviour of a process on one route, are
unchanged: in a `row_invariant`, `stock_order` or `serial_only` process every
request's route is the process route.

## Amendment v0.2.7 — stock order small-row route in the decode-path class

Related: #2389.

SPEC-038 FR-CB9 v0.3.56 adds a third small-row route, `stock_order`. A
`serve` process on it writes and expects `decode_path =
ordinary+stock_order_small_m`. It does not share `ordinary+serial_small_m`:
a lone stock order row runs the same one-row kernel as the serial-only
route, but a stock order process also writes KV from rows decoded in
forwards of three or more rows (the batch kernel), which a serial-only
process never produces; its lone-row KV is not the row-invariant route's
either. KV and prompt snapshots written on any one route are a clean
`disk_miss_envelope` on each other route, so a provider whose route changes
between starts misses its earlier entries once.

## Amendment v0.2.6 — small-row route decided from resolved state

Related: #2335.

SPEC-038 FR-CB9 now also takes the serial small-row route for a `serve`
process whose native MTP is `auto` and inactive for the loaded model (no
admission set, or a verified set with no entry for this model and artifact
digest) and whose stored self-check verdict serves one row. The decode-path class rule of v0.2.5 is
unchanged: such a process writes and expects `ordinary+serial_small_m`, so a
provider whose route changes between starts misses its earlier entries once.

## Amendment v0.2.5 — small-row route in the decode-path class

Related: #2335.

FR-KVP4 item 10 names the MLX small-row route as well as ordinary decode. A
process on the row-invariant route (the default) writes and expects
`decode_path = ordinary`, so existing entries stay valid. A `serve` process on
the fork's pre-window serial-only small-row route (SPEC-038 FR-CB9, SPEC-048-R003) writes
and expects `ordinary+serial_small_m`. KV and prompt snapshots written on one
route are therefore a clean `disk_miss_envelope` on the other. In-memory caches
never cross routes because a process keeps one route for its whole life.

## Amendment v0.2.3 — lossless prompt-snapshot retention

Related: #2153. Related: #2143.

This amendment supersedes prompt-snapshot/native-MTP persistence exclusions
below only for the allowlisted complete prompt-snapshot representation:

- **FR-KVP2 / FR-KVP4:** extend-only SPEC-024 FR-CI2a/R005 prompt snapshots
  may persist under a distinct versioned codec/ABI. Target cache classes and
  constructor parameters, every tensor's original dtype/shape/raw bytes and
  cache metadata, `promptSnapshot` and `resumeBoundaryPlan`, and any native-MTP
  head caches plus `nextPosition`/`foldedNextToken` MUST round-trip together.
  No numeric conversion, quantization, pending proposal or partial-head fallback
  is permitted. Non-snapshot classic draft state stays excluded. Restore uses
  the existing hot predicate and all model/tokenizer/template/ABI identity fences.
- **Archive contract:** `codec_id=kvsurv-codec-v3`, ABI epoch 3,
  `cache_class=KVPromptSnapshot`. The closed manifest adds `snapshot_bytes`,
  exactly equal to `decoded_length` and the sum of authenticated frame plaintext
  lengths. Target layer records have layout version 3 and dtype `i32` as a
  constructor descriptor (not tensor storage): `GLM5NextAttentionCache` uses
  `[kpool,maxTrim,step]`; `MambaCache` uses `[]`. The bounded little-endian `KVC3`
  archive contains canonical tokens, target/head counts, boundary-plan flag,
  next position/folded token, then ordered class/constructor/metadata/offset and
  dtype/shape/raw-byte tensor records. Target layers are complete; a head is
  absent or one matching GLM attention layer at the same token offset. GLM
  attention has six state slots; Mamba has its complete two-slot recurrent
  state. Invalid dimensions, counts, byte lengths, offsets, tokens, class or
  paired-head metadata MUST reject the entire archive before MLX restoration.
  DeepSeek V4's recursive window/pool `CacheList` is not in this allowlist;
  its snapshots retain the enlarged hot tier and skip disk safely.
- **FR-KVP3 / FR-KVP9:** validate the archive's class allowlist, ordered layer
  coverage, metadata, tensor dimensions/lengths and total decoded byte bound
  before allocating MLX arrays. Unsupported, corrupt or incompatible state
  misses safely. Existing per-entry, aggregate write-live and single-promotion
  staging bounds remain, with the measured defaults in FR-KVP9; v3 charges twice decoded
  length for promotion (archive parsing or tensor materialization); write admission accounts
  for the complete codec/crypto footprint before copying. Available system
  memory additionally reserves full CB capacity, native verify windows and the
  10% free floor. Failure to reserve skips the cache operation, not serving.
- **FR-KVP10 / FR-KVP11:** retention cleanup defaults to 4,320 minutes and
  eligibility follows the hot tier's 259,200-second default, measured from the
  original commit instant. Promotion does not renew either deadline. The
  16 GiB disk byte budget, 64-entry quota, 8 GiB disk free-space floor,
  access-based eviction and encrypted store remain unchanged. Purge generation,
  key epoch, per-key leases, identity checks and privacy/provenance gates apply
  unchanged to snapshot records.

Reference designs: oMLX raw-byte boundary snapshots and bounded SSD writer;
vLLM fixed-capacity offload with protected active state; SGLang access-based
radix eviction and host-cache reserve. oMLX keeps MTP sidecars in memory; this
versioned complete-state contract is required by our exact R005 restore rule.

## 1. Purpose and scope

Give the provider's shipped in-RAM prefix cache (`ConversationCache`) a cold
tier on local disk so a reusable conversation prefix survives provider process
loss — deploy, crash, supervisor relaunch, and (within eligibility bounds,
see FR-KVP10) host reboot — and cuts the restart-driven re-prefill
contribution to the buyer-TTFT tail measured in RESEARCH_234 (p95 16.8 s,
p99 51.4 s, 4.2% of requests over 20 s). In v0.1 this benefit is
measured on synthetic operator traffic only (FR-KVP11 synthetic-key gate);
production buyer-key persistence is gated on future coordinator purge
propagation.

The tier changes only cache **residency** — which turns can still hit after
the hot tier has lost the entry (process loss, or intra-process LRU/token-cap
eviction). It introduces no new wire, receipt, or billing field and changes
no existing field's computation rule (FR-KVP1). It is expected and correct
that a tier-enabled provider reports a positive, provider-earned
`cached_prompt_tokens` on turns where a tier-disabled provider would report 0
— after a restart **or** after an intra-epoch hot-tier eviction; that
availability difference is the feature. Cache **eligibility** rules — the
reuse predicate and the TTL eligibility bound — are unchanged (FR-KVP2,
FR-KVP10).

In scope for v0.1:

- An encrypted, provider-namespaced disk tier behind the existing
  `ConversationCache` actor (RESEARCH_233 **Approach A**), using the format
  of §5a: versioned opaque per-conversation serialization, immutable
  generation blobs, atomic manifests.
- The strict exact-match safety envelope, fully bound into AEAD
  authentication, that gates any disk hit.
- Per-provider namespace, quota, and eviction model with a single-writer
  lock.
- A provider-side conversation-key **purge primitive** whose revocation
  authority is per-entry key destruction (rollback-proof), with
  tombstone-first ordering and purge-generation fencing (ship-blocker: the
  disk tier MUST NOT be enabled without it).
- Bounded, chunk-authenticated streaming promotion into the current RAM
  cache, and bounded write-side snapshotting.
- An operator inspection surface (status + counters + promotion timing).
- The KVS-01 benchmark gate, its production fence, and the explicit stop
  condition for Approach A.

Out of scope (recorded, not silently dropped):

- Any change to LOCKED SPEC-015 v0.4.2 receipts. Buyer-facing cache
  provenance, if ever needed, is a named future SPEC-015 v0.5 question.
- Any change to SPEC-024 `cached_prompt_tokens` wire/mirror semantics, the
  reuse predicate, the `conv:` key-validation rules, or the TTL eligibility
  bound; any change to SPEC-005 billing arithmetic/eligibility. Extending
  the eligibility window beyond the shipped hot-tier TTL would be a
  cache-eligibility change and requires a SPEC-024 amendment — this spec
  deliberately does not make it.
- A shared paged-KV allocator, copy-on-write prefix sharing, or any
  batch-aware layout (RESEARCH_232 / SPEC-038 territory; see §8).
- Cross-conversation or cross-provider block sharing and global
  content-addressed dedup (rejected — see §9 no-go list).
- External sidecar processes; oMLX as inference engine (rejected).
- Speculative-decoding cache state (excluded from the format and the path).
- Coordinator-propagated purge (`DELETE /v1/sticky` → provider push). v0.1
  ships the provider-local primitive it would invoke; the propagation
  channel is future work and MUST NOT be presented as shipped buyer purge.
  Because it does not exist, **persistence of buyer conversation keys is
  disabled and unenableable in v0.1** (FR-KVP11).
- Long-context restore beyond the promotion ceiling. Under the v1
  allowlist (unquantized `KVCacheSimple`, ~96 KiB/token for the live Qwen
  shape) the 256 MiB ceiling (the default below 64 GiB of host memory)
  still services the **~2.5k-token prefix class** (KVS-01a). Q6 on that
  tuple is FP16 `KVCacheSimple`, not q4, so the memo's 8k class needs the
  v0.1.3 1 GiB hard ceiling (operator-raised, or the v0.2.1 default on
  hosts with at least 64 GiB). The 32k–64k
  class still exceeds 1 GiB (~3–6 GiB FP16) and stays deferred to
  KVS-04-class evidence under a future format milestone.
- Defense against a hostile process running under the **same macOS user
  (euid)** as the provider, and against host-privileged actions (root, full
  system restore including the user Keychain, kernel/clock control beyond
  the FR-KVP10 dormancy check). Such actors can already reach the provider's
  Keychain-accessible secrets. The isolation guarantees here hold against
  other-UID processes, other provider namespaces, offline disk access
  (FileVault + AEAD), and **data-volume snapshot/backup rollback of the
  cache directory** (closed by per-entry Keychain DEKs, FR-KVP8). The
  memo's separate-UID deployment control (RESEARCH_233 §5.2) remains the
  recommendation for multi-provider hosts.
- Real buyer traffic on the direct-HTTP ingest path. The v0.1 synthetic
  gate (FR-KVP11) treats direct-ingest traffic in the reserved sub-namespace
  as operator-owned; a deployment that fronts real buyers over direct HTTP
  must not enable the tier.

## 2. Dependencies and authority

- **SPEC-024 v0.2.1 §11–§16** — provider-local cache isolation baseline
  (FR-CI1..FR-CI10a), including the shipped `conv:` key-validation rules
  this spec's gate builds on. Preserved, not re-owned.
- **SPEC-005 v0.6** — billing arithmetic/eligibility authority. Untouched.
- **SPEC-010** — model catalog identity; the canonical `model_sha256`
  (canonical artifact hash) semantics this spec's envelope consumes.
- **SPEC-015 v0.4.2** — LOCKED receipts. Untouched.
- **SPEC-032** — OPoI probes are observability-only and bypass this tier.
- **SPEC-001** — provider binary surface (config, control socket, serve loop).

SPEC-037 owns the new authority domain `kv-cache-persistence`: the on-disk
format, its validation/invalidation rules, namespace/quota/purge lifecycle,
and the persistence benchmark gates. SPEC-038 (continuous batching), when it
lands, registers as a consumer of this domain (§8).

## 3. Terms

| Term | Meaning |
|---|---|
| Hot tier | The shipped in-RAM `ConversationCache` entries (`[KVCache]` layers). |
| Cold tier | The on-disk store this spec defines. |
| Canonical key bytes | UTF-8 encoding of the NFC-normalized, whitespace-trimmed `conversation_key` (FR-KVP6). |
| Synthetic key | A key in the reserved `conv:kvs-synth:` sub-namespace (FR-KVP11). |
| Entry | All persisted state for one canonical key in one namespace. |
| Generation | One immutable committed serialization of an entry (`gen-<N>`). |
| Commit sequence | Monotonic per-index counter allocated under the hot lease, ordering generations. |
| Manifest | The atomically-replaced per-entry metadata document (§5a) naming the committed generation. |
| Envelope | The authenticated manifest metadata a hit must match per FR-KVP4. |
| Namespace | The per-provider-identity subtree holding entries, quota, metadata, and journals. |
| Namespace metadata | The fsync-protected control document holding key epoch, purge high-watermarks, clock high-water, rotation journal. |
| Key epoch | Integer version of the namespace's key material; rotating it crypto-shreds all prior ciphertext. |
| Entry DEK | Per-entry random data-encryption key stored as its own Keychain item; its destruction is the purge revocation authority. |
| Purge generation | Monotonic per-index counter fencing pre-purge state from post-purge writes; high-watermark lives in namespace metadata. |
| Tombstone | Durable per-(epoch, index) purge record used for crash recovery and write fencing. |
| Promotion | Streaming a validated cold entry into hot-tier `[KVCache]` layers. |
| Residency epoch | The lifetime of one provider process between starts. |
| Tier activation | The instant the process acquires the namespace lock and completes recovery (FR-KVP7). |

## 4. Normative requirements

Requirement IDs `SPEC-037-R001`..`R013` are the conformance units; FR labels
below are the prose anchors.

### FR-KVP1 — residency only, no observable-contract change (SPEC-037-R001)

The cold tier MUST NOT add any wire, receipt, or billing field and MUST NOT
change the **computation rule** of any existing field: a promoted hit reports
`cached_prompt_tokens` by exactly the same LCP rule as a RAM hit (SPEC-024
FR-CI3 — the provider reports actual reuse performed); `prompt_tokens`
remains the full incoming prompt length; SPEC-005 billing arithmetic and
eligibility gates, SPEC-015 v0.4.2 receipts, and SPEC-004 routing are
untouched. Hit **availability** legitimately differs wherever the cold tier
retains residency the hot tier has lost — across a restart, and within one
residency epoch after hot-tier LRU/token-cap eviction. Response and receipt
**schemas, field sets, and computation rules** MUST be identical with the
tier enabled or disabled (AC-7); suppressing or inflating a reuse report to
mimic the other configuration is forbidden (it would violate SPEC-024
FR-CI3).

### FR-KVP2 — hot-tier semantics preserved exactly (SPEC-037-R002)

The shipped reuse mechanism is unchanged and remains the only reuse
mechanism:

1. the trimmed `conversation_key` selects exactly one candidate (FR-CI1);
   key validity remains the shipped `validConversationKey` rule (`conv:`
   prefix et al.) — this spec narrows which valid keys may *persist*
   (FR-KVP11), never which keys may be cached in RAM;
2. reuse is the exact token-level LCP, `LCP >= 32` and `LCP <` incoming
   prompt length (FR-CI2);
3. every KV layer must be trimmable and every trim must remove exactly the
   requested count — any shortfall is a miss;
4. the incoming request still reports its full prompt length; and
5. every non-ordinary decode path stays entirely outside this cache path.
   Normatively, this includes both SPEC-028 `classic_draft_spec` and SPEC-048
   `native_mtp`:
   on **both** the streaming and non-streaming endpoints,
   decode-path routing MUST be determined **before** any
   conversation-cache `begin()`, promotion, or commit; a request routed to
   either non-ordinary path MUST NOT acquire a cache lease, trigger promotion, or
   commit cache state, and MUST NOT leave a key busy (fixture: AC-8).

Promotion MUST materialize a cold entry into the same in-memory
representation the hot tier commits today, then let the existing `begin()`
predicate decide hit/miss under the same per-key serialization (FR-CI4a).
The cold tier MUST NOT implement a second, divergent reuse predicate. The
three inherited traps from commit `84e50c92` (tokenizer non-canonicity →
token-LCP only; full-prompt accounting; `cache_offset` priming) are
persistence-format test fixtures (§7).

### FR-KVP3 — snapshot, write ordering, durability events (SPEC-037-R003)

- **Snapshot at commit.** The hot tier mutates committed layer objects in
  place on subsequent trims, so the disk writer MUST serialize from an
  immutable snapshot captured synchronously at hot-tier `commit()` **while
  the per-key lease is still held**. The snapshot MUST include, atomically
  at that instant: (a) the layer state and canonical token sequence
  (`prompt_token_ids ‖ generated_token_ids` as committed); (b) the
  **complete envelope identity** — served model ID and `model_sha256`,
  catalog revision, tokenizer/template identities, geometry, `kvBits`
  tuple, decode path class, key epoch, sampled purge generation (see
  FR-KVP8 stamping rule), and an allocated **commit sequence** (monotonic
  per index). A warm-swap or config change after commit MUST NOT alter what
  the snapshot records (fixture: AC-9).
- **Write-side budget (RAM-DoS bound).** Before copying, the writer MUST
  estimate snapshot bytes from validated cache geometry; if the estimate
  exceeds the effective write ceiling (measured default per FR-KVP9, or an explicit
  `write_staging_max_bytes` ceiling), the
  per-entry byte cap, **or the FR-KVP9 promotion staging ceiling** (an
  entry that could never be promoted MUST NOT be written — detail
  `exceeds_promotion_ceiling`), the write is skipped
  (`disk_write_skipped`) without copying. At most **one** pending snapshot
  may exist per index (a newer commit replaces an unstarted older one).
  A single atomic **write-live budget** (`write_staging_max_bytes`) covers
  all write-side memory from snapshot capture through release — pending
  snapshots, the active serializer, and codec/encryption buffers — and is
  reserved before copying; commits that cannot reserve skip persistence.
  The hot commit itself is never blocked or failed by any of this; the
  synchronous copy cost is bounded by the same budget and is measured by
  the KVS harness (§6 write-path overhead).
- **Write ordering (per index, single writer — FR-KVP7):** writes for one
  index are serialized in commit-sequence order; the writer MUST drop any
  snapshot whose commit sequence is ≤ the last published one. Blob and
  manifest temp files use per-write unique names created with `O_EXCL` in
  the **same directory** as their destination. Generation numbers and
  commit sequences are recovered at tier activation as (max committed
  manifest value + 1); `O_EXCL` creation makes any residual collision an
  explicit error (fixture: AC-3). Commit protocol: when the entry
  directory is newly created, `mkdir` → `fsync(namespace parent
  directory)` first; then write
  `gen-<N>.blob` → `fsync(blob fd)` → `fsync(entry directory)` → write
  manifest to unique temp → `fsync(temp fd)` → enter the per-index
  **mutation lane** (the same critical section purge uses, FR-KVP8) and
  atomically re-verify: key epoch current, sampled purge generation ≥ the
  live high-watermark, commit sequence still newest → atomic `rename(2)`
  over `manifest.json` → `fsync(entry directory)` → leave the lane → emit
  `disk_write_committed` (with index hash, generation, commit sequence).
  Because the re-check and rename happen inside the mutation lane, no purge
  can interleave between them.
- After a crash, recovery (at tier activation, FR-KVP7) observes either the
  previous committed generation, the complete new generation, or no
  committed generation — never a partially-visible one; orphan temp/blob
  files are swept and their bytes reclaimed.
- **Shutdown drain.** On graceful shutdown (deploy path), the writer drains
  pending snapshots for up to `shutdown_drain_seconds` (default 5), then
  abandons the rest; crash survival is only promised for generations whose
  `disk_write_committed` was emitted, and the KVS harness uses that event
  as its persist-before-kill barrier (§6).
- Writes occur only after a successful request commit. Any write failure is
  logged (`disk_write_skipped`) and dropped; the hot tier is unaffected.

### FR-KVP4 — envelope: strict validation, fully authenticated (SPEC-037-R004)

Every manifest records the envelope (encoded per §5a). On load, validation
completes **before any payload byte is deserialized**, in four categories:

**(a) Exact-match identity fields** — items 1–10 MUST equal the current
runtime value byte-for-byte:

1. manifest schema ID and payload codec ID (`kvsurv-manifest-v1` /
   `kvsurv-codec-v1`);
2. provider namespace ID and key epoch;
3. HMAC index of the canonical key bytes (recomputed and compared);
4. the **incoming cache-predicate model string** (the request `model`
   value the hot tier stores and compares — aliases stay distinct exactly
   as in the shipped predicate), and separately the **served canonical
   identity**: served model ID, exact `model_sha256` (SPEC-010 canonical
   artifact hash), and catalog revision;
5. tokenizer identity, tokenizer configuration hash, and chat-template
   hash;
6. serialization compatibility identity: the source-controlled
   **serialization ABI epoch** plus the exact pinned `mlx-swift-lm`
   revision and MLX version strings recorded at build time. The ABI epoch
   MUST be bumped by explicit code change whenever cache-class state
   layout, the serializer, or tensor ABI changes incompatibly; the pinned
   revision strings additionally hard-miss across any dependency bump
   (cache invalidation on upgrade is accepted — this tier is an
   optimization);
7. cache implementation class and layer count (v1 allowlist: §5a);
8. per-layer tensor shapes, dtypes, and layout version;
9. `kvBits`, quantization group size, quantization mode, and cache
   quantization policy;
10. decode path class (ordinary decode only; speculative state MUST NOT be
    written; the small-row route is part of the class, v0.2.5; it is the
    writing request's route, v0.2.8).

**(a′) Fence field:** 11. purge generation — NOT byte-equality: it MUST be
≥ the live purge-generation high-watermark for the index (FR-KVP8).

**(b) Temporal checks:** `creation_time ≤ now`, `now ≤
eligibility_deadline` (FR-KVP10), evaluated against the clock-rollback
guard of FR-KVP10.

**(c) Structural consistency:** token count, generation number, commit
sequence, chunk table (count, per-chunk lengths, contiguous ordinals
`0..count-1`, no gaps or duplicates), total payload length, declared
tensor shapes, the declared blob SHA-256 (recomputed over the blob file —
a structural fast-fail, not AAD-bound; see §5a), and frame-vs-manifest
nonce equality MUST all be internally consistent and within the §5a
parsing bounds **before any allocation is sized from them and before any
AEAD open**.

**(d) Cryptographic verification:** every payload chunk's AEAD tag
verifies with the entry DEK under the §5a AAD projection (which binds the
whole manifest except post-encryption fields, so rewriting any envelope
field invalidates every chunk).

**Live identity completeness.** If any live-identity input (e.g. the
canonical model hash) is unavailable in the current process, the tier MUST
NOT write (`disk_write_skipped`, reason detail `identity_unavailable`) and
MUST NOT promote (`disk_miss_identity_unavailable`). Deserialization
success is NOT reuse eligibility. Model *family*, filename, or
catalog-alias similarity is never sufficient — a warm-swap to a same-family
model is a miss unless every identity above matches. Mutation of each
individual envelope field is a required fixture (AC-2).

### FR-KVP5 — fail safe to miss (SPEC-037-R005)

Any of the following resolves to a **miss with correct fresh output**,
never a partial or best-effort reuse, never a crash of the serve loop, and
never an escalation into drift/fraud/sanction signals: any FR-KVP4
category failure; expiry; checksum/AEAD failure; truncated, oversized, or
malformed blob or manifest; incomplete commit; unsupported or
allowlist-removed cache class; non-exact trim after promotion; I/O error or
promotion deadline; read-side disk errors; oversized or malicious
length/shape metadata; wrong or unavailable key epoch; Keychain material
unavailable (pre-unlock, missing entitlement, or destroyed DEK); tombstoned
or fenced index; staging or concurrency budget exhaustion; clock-rollback
dormancy; quarantined store. §5 maps each condition to exactly one
FR-KVP12 reason code, split by phase (read/promotion vs write vs
control-plane). Corrupt artifacts are quarantined/deleted asynchronously;
corrupt or unreadable **control-plane** state (namespace metadata, rotation
journal, tombstones) MUST quarantine the namespace or index into dormancy
(`disk_store_quarantined`) — it is never interpreted as "no fence".

**Bounded miss cost.** The cold tier adds bounded work to a miss, not zero
work: manifest reads are bounded by §5a parsing limits (`fstat` before
read); promotion work is bounded by the staging ceiling and
`promotion_max_seconds` (default 5 s; on expiry the promotion is abandoned
and the request proceeds as a miss — worst-case added latency for that
request ≈ the promotion budget on top of a normal fresh prefill, stated so
operators can reason about the regression). A cold-tier failure MUST NOT
block, fail, or corrupt the request being served.

### FR-KVP6 — encryption, index hiding, key lifecycle (SPEC-037-R006)

- **Canonical key bytes.** One function everywhere (lookup, write, purge,
  tombstone): trim whitespace per the shipped FR-CI1 handling, apply
  Unicode NFC normalization, encode UTF-8. This matches Swift's
  canonical-equivalence string keying in the hot tier so one logical key
  maps to one index (positive equivalence fixture: AC-1).
- **Index hiding.** Entry directory names are
  `base16(HMAC-SHA256(index_key_epochN, canonical_key_bytes))`. The raw key
  never appears in any path, log, or manifest field. Index computation
  happens only inside the owning provider process.
- **Key hierarchy.**
  - Per key epoch, an **epoch master key** (random 32 bytes) is stored as
    its own Keychain item. The per-epoch **index key** is derived
    HKDF-SHA256(epoch master, salt = "macprovider-kv-v1", info =
    "index/<epoch>", L = 32). A conformance vector for the derivation is a
    required fixture.
  - Per entry, a random 32-byte **entry DEK** is stored as its own Keychain
    item (service embeds namespace + epoch, account = entry index) and is
    the AES-256-GCM key for that entry's chunks (all generations of the
    entry). **DEK destruction is the purge revocation authority**
    (FR-KVP8): ciphertext restored from any directory backup/snapshot is
    undecryptable once the DEK is gone. DEK lifecycle is complete and
    transactional: creation is verified before first use (a failed create
    aborts the write, `disk_write_skipped`); re-creating an index after
    eviction or purge deletes any residual item then adds fresh
    (`errSecDuplicateItem` ⇒ delete-then-add); a write that aborts after
    creating a provisional DEK deletes it in its abort path, and cleanup
    is **ownership-checked**: every DEK item records its creating write's
    incarnation identifier, and an abort path deletes only an item it
    created (in the per-index mutation lane) — so a delayed abort can
    never delete a fresh DEK re-created after a purge or eviction
    (fixture: AC-4); activation reconcile is the backstop, not the
    primary cleanup; **whole-entry
    quota/retention eviction destroys the entry's DEK** along with its
    files (crypto-shredding evicted entries) — whereas compaction of a
    **superseded generation retains the shared DEK** while any live
    generation remains (the DEK is destroyed only when the last one
    goes; telemetry distinguishes the two). Whole-entry eviction runs in
    the per-index mutation lane, cancels in-flight writers for the index,
    and verifies DEK deletion before reclaiming quota bytes. Orphaned
    items are reconciled
    (enumerated by service prefix and deleted when no live entry matches)
    at tier activation; and the Keychain item count is bounded by live
    entries plus in-flight churn and is reported on the FR-KVP12
    inspection surface.
- **Keychain mode (normative).** Items are generic passwords, labeled
  `MacProvider KV disk-cache`, non-synchronizable, and looked up
  non-interactively (authentication UI forbidden; failure ⇒ dormant).
  Two modes:
  1. **Process-default / login keychain (default).** The shipped naked
     Developer ID CLI has no `keychain-access-groups` entitlement (AMFI
     SIGKILL if that entitlement is attached). This path MUST omit
     `kSecUseDataProtectionKeychain`. It is the same store
     `ProviderCredentialStore` uses. Enumeration MUST match the
     MacProvider label and then filter by service prefix in-process; it
     MUST NOT dump unlabeled login-keychain items. macOS does not honor
     `kSecAttrAccessible` on this path, so do not claim
     `AfterFirstUnlockThisDeviceOnly` here.
  2. **Data Protection Keychain (named access group only).** When
     `MACPROVIDER_KEYCHAIN_ACCESS_GROUP` is set (profiled bundle with
     `keychain-access-groups`), items use
     `kSecUseDataProtectionKeychain = true`, that access group, and
     `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`. Missing
     entitlement ⇒ dormant.
  The default path MUST NOT stay dormant solely because Data Protection
  Keychain is unavailable. Dormancy remains for locked / no-login /
  interaction-required conditions.
- **AEAD framing.** Chunked AES-256-GCM per §5a: every chunk uses a fresh
  CSPRNG 96-bit nonce (never derived from counters that can roll back);
  AAD binds the whole manifest (hence the full envelope, chunk table
  included) plus the chunk ordinal. The chunk count is the authenticated
  `chunks[]` table's length (not a separate field), and the reader MUST
  verify decrypted chunks cover ordinals `0..count-1` exactly.
- **Epoch rotation (purge-all), crash-safe ordering:** (0) durably record a
  rotation-intent journal entry `{from: N, to: N+1, phase}` in namespace
  metadata (fsync) **before any key operation**; (1) create + verify the
  epoch-(N+1) master Keychain item; (2) durably commit epoch N+1 in
  namespace metadata (fsync + atomic rename); (3) delete epoch-N Keychain
  items (master + all entry DEKs) and verify absence; (4) delete old-epoch
  files best-effort; (5) clear the journal entry and report success. At
  tier activation, an open journal entry blocks all reads until recovery
  drives the rotation forward through the remaining phases; the namespace
  MUST never fall back to an older epoch.
- **Pre-unlock behavior.** If Keychain material is unavailable, the tier is
  dormant: reads miss (`disk_miss_io`, detail `keychain_unavailable`),
  writes skip, and the tier retries opportunistically. Dormancy telemetry
  MUST be rate-limited/aggregated (no per-request log storms). Never fail
  the serve loop for key unavailability.
- Directory/file discipline: namespace directories `0700`, files `0600`,
  `O_NOFOLLOW` on open, owner/euid verified — the control-socket hardening
  pattern; violations quarantine the namespace (`disk_store_quarantined`).
- Encryption is a necessary control, not a secrecy claim: it does not
  protect against a compromised live provider process or host-privileged
  restore of the Keychain itself (§1 exclusions), and no physical-erasure
  claim is made at TTL (FR-KVP10).

### FR-KVP7 — namespace, single writer, quota (SPEC-037-R007)

- The cold tier root contains one namespace per provider identity, keyed by
  a digest of the stable provider ID; namespace metadata records provider
  ID, key epoch, format IDs, purge high-watermarks, clock high-water, and
  the rotation journal. A provider process MUST only open its own
  namespace.
- **Single writer with retry.** A process MUST hold an exclusive advisory
  lock (`flock`) on a namespace lockfile while the tier is active. The
  lockfile lives in a stable, owner-verified directory **outside** every
  deletable namespace/product path (so `purge --all --forget` never
  unlinks a held lock inode) and is never deleted by cleanup; `--forget`
  retains the lock through directory and Keychain verification. If the
  lock is unavailable (supervisor-relaunch overlap, duplicate instance),
  the tier is **transiently** dormant and MUST retry acquisition with
  bounded backoff, warning if contention persists; it activates on
  acquisition. **All recovery** (orphan sweep, tombstone/purge completion,
  rotation-journal resolution, usage-journal recovery) runs at
  **tier activation** — not merely process start — and no disk read is
  served before it completes. Every mutating purge/cleanup operation
  requires the lock **regardless of the `enabled` flag** (a disabled tier
  still purges). Execution model: while a provider process holds the lock,
  purge/status (CLI or socket) are executed **by that lock-holding
  process** via the control socket, without re-acquisition; the
  bounded-wait path (`purge_failed` on timeout) applies to a
  standalone/offline purge acquiring a free lock. Never silent.
- Cross-namespace reads, writes, eviction, or key derivation are forbidden.
  A raw entry copied between namespace directories MUST fail closed (the
  namespace ID is bound into the HMAC index, the DEK item identity, and
  the authenticated envelope).
- **Quota accounting covers every namespace artifact**: blobs, manifests,
  temp files, tombstones, journals, quarantine, and metadata. Bytes are
  reserved before a write begins; orphaned bytes are swept at activation.
  A small **non-evictable metadata reserve** (default 4 MiB) is held back
  from the data budget so tombstones, journals, and namespace metadata can
  always be written — purge MUST NOT become impossible at full quota, and
  purge MAY evict unrelated blobs to fund itself. Control-plane state is
  hard-bounded: namespace metadata ≤ 256 KiB, usage/rotation journals
  compacted at ≤ 1 MiB, tombstones compacted once subsumed by the
  high-watermark map, and the purge high-watermark map capped at **4096
  indices** — reaching the cap forces an epoch rotation (which resets it
  while preserving revocation via crypto-shred) before further purges;
  a purge of an index with no artifacts and no in-flight work no-ops the
  map (checked in the mutation lane) so absent-key purges cannot grow it.
  All control artifacts are parsed with checked bounds (`fstat` first);
  activation work is bounded by these caps. Quota-evicted and
  retention-evicted entries have their DEK destroyed (FR-KVP6).
- Caps (operational defaults, not protocol values): total bytes 16 GiB,
  entry count 64, per-entry bytes 2 GiB. The per-entry cap is calibrated to
  the memo's q4-KV estimate; if the active KV representation is FP16,
  long-context entries may exceed it and be skipped
  (`disk_write_skipped`) — the active-`kvBits` question is memo Q6/Q7.
- **Free-space floor.** Writes are refused (`disk_write_skipped`) when host
  free space would drop below `min_free_bytes` (default 8 GiB; MUST be
  ≥ 1 GiB — a zero floor is invalid config). At enable time the tier logs
  free space vs configured caps and warns when headroom is insufficient.
- Eviction on quota pressure is LRU by last-eligible-use within the
  namespace only (`disk_evict_quota`). **LRU metadata** is advisory: a
  namespace-level append-only usage journal (compacted periodically,
  crash-tolerant; recovery falls back to manifest creation times).
  It is not authenticated — tampering can reorder eviction within the
  namespace (same-euid excluded per §1) but can never affect eligibility.
- Capacity-channel scope (SPEC-024 FR-CI8 extension): per-namespace quotas
  plus the single-writer lock **bound** each namespace's disk usage and
  prevent cross-namespace eviction; they do not close joint volume
  exhaustion (two namespaces can together approach the shared volume's
  floor). The mandatory nonzero free-space floor mitigates that residual;
  hosts running multiple providers MUST provision `max_bytes` sums within
  the volume budget (operator guidance, logged at enable time). Global
  content-addressed dedup across keys, accounts, or namespaces is
  forbidden.

### FR-KVP8 — purge primitive: DEK destruction + fencing — ship-blocker (SPEC-037-R008)

- The provider binary MUST expose a local purge primitive **before** the
  disk tier can be enabled, with these canonical spellings: single-key
  `malibu-cli kv-cache purge --key <conversation_key>` (also
  `--key-stdin`, preferred, to keep raw keys out of argv/shell history),
  whole-namespace `malibu-cli kv-cache purge --all`, uninstall
  `malibu-cli kv-cache purge --all --forget`, and inspection
  `malibu-cli kv-cache status` (FR-KVP12) — each backed by a
  matching control-socket command. Single-key purge is addressed by raw
  key, canonicalized and HMAC-indexed inside the provider process;
  whole-namespace purge is key-epoch rotation (FR-KVP6).
- **Revocation authority is DEK destruction.** Single-key purge ordering:
  (1) create + `fsync` an **incomplete** tombstone for the (epoch, index)
  carrying the incremented purge generation, `fsync` its directory, and
  only then advance + `fsync` the high-watermark in namespace metadata —
  in that order, so a crash between the two always leaves an incomplete
  tombstone for recovery to resume from; recovery of an incomplete
  tombstone FIRST re-advances and durably persists the high-watermark to
  the tombstone's generation if namespace metadata is behind, THEN runs
  steps 2–4 and writes the completion mark (asserted in AC-4); (2) delete
  the entry's DEK
  Keychain item and verify absence — from
  this instant the entry is unrecoverable even if every file is restored
  from a snapshot or backup of the cache directory; (3) remove the matching
  hot-tier entry and cancel any in-flight promotion or pending/queued
  snapshot for the index whose sampled purge generation predates the new
  high-watermark; (4) delete the entry's generations and manifest; (5)
  report success with counts (entries removed, bytes freed), never raw
  keys. Step 4's unlinks are followed by an entry-directory `fsync`
  before the completion mark is written. Tombstones are **phase-aware**:
  on completion of steps 2–4 the tombstone is durably marked complete
  (fsync + directory fsync) — new writes for the index
  are admitted only after that mark, and recovery re-runs the destructive
  steps only for an incomplete tombstone, so a crash after a post-purge
  re-cache can never delete the fresh entry or its DEK; AC-4 injects a
  kill at every sub-boundary of this ordering (fixture: AC-4).
  Steps run inside the per-key hot-cache serialization lane (FR-CI4a):
  every hot lease carries the purge generation sampled at its `begin()`,
  and a hot `commit()` whose stamped generation is below the live
  high-watermark MUST NOT reinsert the entry (the lease is released
  without commit) — so a pre-purge lease can repopulate neither RAM nor
  disk after `purge_ok`. In-flight **writers are cancelled** (never
  joined — they would fail the publication fence, and a purge waiting on
  a writer that is waiting for the mutation lane would deadlock);
  in-flight **promotions** are cancelled or joined; any in-memory DEK
  copy is discarded with them. Re-caching after a purge creates a
  **fresh DEK** (FR-KVP6). The index MUST be ineligible at every intermediate crash point;
  recovery at tier activation completes interrupted purges (tombstone
  present ⇒ finish steps 2–4) before any read is served. A purge failing
  partway (Keychain deletion error, I/O error, lock timeout) reports
  `purge_failed` and leaves the tombstone in place (fail closed).
- **Stamping rule (fence semantics).** The purge generation a writer stamps
  into a manifest is the high-watermark **sampled at hot-lease acquisition
  (`begin()`)**, carried immutably through the snapshot, and re-verified
  `≥` the live high-watermark inside the FR-KVP3 mutation lane at
  publication. A manifest whose stamped generation is below the live
  high-watermark is ineligible and deleted on sight — including one
  reintroduced by backup/snapshot rollback (already undecryptable per step
  2) or published by a racing writer. New commits after the purge sample
  the incremented high-watermark and are eligible, so a continuing
  conversation re-caches normally. The high-watermark map lives in
  namespace metadata, is retained until epoch destruction (it survives
  tombstone compaction), and is bounded (FR-KVP7).
- **Purge-all (epoch rotation)** MUST, before reporting success: fence the
  namespace (no new writes/promotions), cancel or join all in-flight
  promotions and pending snapshots, **remove every hot-tier entry and
  invalidate every outstanding hot lease's pending commit**, then run the
  FR-KVP6 rotation journal through old-key destruction. Success is
  reported only after the old epoch's Keychain material is verified
  absent.
- Purge, status, and fence enforcement MUST remain fully functional while
  `enabled=false` (a disabled tier still has purgeable residue) — under
  the namespace lock per FR-KVP7.
- An uninstall/cleanup mode (`purge --all --forget`) MUST rotate the
  epoch, delete the namespace directory, and delete all of the
  namespace's Keychain items — enumerated by service prefix, so orphaned
  DEK items from evicted entries and abandoned namespaces are found
  without relying on metadata; the provider uninstall path invokes it so
  no orphaned ciphertext or key material outlives the product. The
  namespace lock (held from outside the deleted tree, FR-KVP7) is
  retained until deletions are verified.
- Motivation (SPEC-024 FR-CI10a): `DELETE /v1/sticky` purges only
  coordinator state; without this primitive a restart-durable provider
  entry would be buyer-unpurgeable. v0.1 ships the primitive; wiring
  coordinator deletion to invoke it remotely is future work (§1) and a
  precondition for ever enabling buyer-key persistence (FR-KVP11).

### FR-KVP9 — bounded streaming promotion (SPEC-037-R009)

- Promotion is lazy and on-demand only: triggered by a hot-tier miss for a
  key with a valid cold entry, during request admission for that key, under
  the same per-key serialization as `begin()` (FR-CI4a). Eager whole-store
  restoration at startup is forbidden.
- With no explicit override, each disk direction uses measured staging
  admission rather than a fixed 1 GiB ceiling. Reserve conservative geometry for
  full configured serving-row capacity (including native verify/head state),
  5% serving slack, 10% of physical RAM as the system
  floor, and the full hot allowance (`min(8 GiB, physical RAM / 32)`). Split the
  remaining measured available memory equally between the single promotion and
  the aggregate writer. Each share MUST additionally be capped at physical RAM
  / 32 and 4 GiB on hosts with at least 64 GiB RAM, or 256 MiB below that tier.
  Unknown serving geometry, unavailable memory measurements, arithmetic overflow,
  or exhausted reserve MUST decline staging. Sample before capture, aggregate
  write reservation, persistence, and decrypt; never infer available RAM from
  physical capacity alone. Explicit `staging_max_bytes` and
  `write_staging_max_bytes` values retain their ≤1 GiB configuration bound and
  may only LOWER the measured share. Each direction's absent override is
  resolved independently.
  Reads are chunked per §5a and verified before materialization. Codecs v2/v3
  hold decoded bytes and a parsed archive or materialized tensors simultaneously,
  so their admission is `2 × decoded_length`; codec v1 is charged once. Both
  pre-copy admission and pre-decrypt read MUST enforce the same effective
  promotion ceiling. Runtime decoding additionally checks actual peak staging.
  The single promotion slot spans decode and MLX materialization. Write-live
  admission includes the immutable snapshot and the streaming seal footprint;
  all pending writes share one atomic reservation through persist completion.
- Promoted entries count against the existing hot-tier budgets (2M
  tokens, entry cap); promotion MUST NOT raise any RAM ceiling. At most one
  promotion runs at a time namespace-wide (back-pressure; concurrent
  candidates fall back to miss, `disk_miss_busy`, rather than queueing).
- Each promotion is bounded by `promotion_max_seconds` and the staging
  ceiling (FR-KVP5); exceeding either abandons the promotion as a miss
  (`disk_miss_io` for the deadline, `disk_miss_budget` for the ceiling)
  and is never retried within the same request.
- An entry whose promoted layers subsequently fail the FR-KVP2 predicate is
  logged `disk_promote_rejected` together with the shipped hot-tier
  reason, and the request proceeds as a normal miss.

### FR-KVP10 — lifecycle: eligibility preserved, retention bounded (SPEC-037-R010)

- **Eligibility is the hot tier's own bound, persisted.** Each generation
  records the eligibility deadline its hot entry carried (commit time +
  the shipped `ConversationCache` TTL as configured, default 900 s). A
  cold entry is eligible only until that deadline; the disk tier grants
  **no eligibility extension**. (Extending it is a SPEC-024 eligibility
  change, out of scope — §1.) Restart survival therefore covers process
  loss and recovery within the TTL window measured from the last turn's
  commit — deploys, crashes, supervisor relaunches, fast reboots. Reboot
  recovery additionally depends on Keychain availability after first
  unlock (FR-KVP6), so "host reboot" is a bounded capability, not
  unconditional — with the default 900 s eligibility window, practical
  reboot yield is expected to be near zero (resume + login + first unlock
  must all fit inside the window); deploys, crashes, and supervisor
  relaunches are the realistic beneficiaries.
- **Clock integrity.** Namespace metadata maintains a persisted,
  monotonically non-decreasing **wall-clock high-water mark**, durably
  advanced (fsync) to the evaluation timestamp **before any eligibility
  decision is acted upon**, at writes, and periodically. If current
  wall-clock < high-water, the tier is dormant (reads miss
  `disk_miss_io`, detail `clock_rollback`; writes skip) until the clock
  reaches the mark. Precise guarantee: a rollback below the mark causes
  dormancy, and an expiry once evaluated can never re-open (the mark was
  advanced first); an entry whose deadline lies in the `(high-water,
  deadline]` band after a kill-and-rollback could in principle re-open —
  accepted residual, because host-privileged clock control is out of
  scope (§1) and reuse remains same-conversation and envelope-validated.
  `creation_time > now` additionally hard-misses (FR-KVP4b).
- **Physical retention** is separately bounded: expired or superseded
  generations are deleted by compaction (opportunistic and periodic) and
  at latest `retention_minutes` (operational default 720) after creation
  (`disk_evict_retention`). Retention is a cleanup deadline that does
  **not** extend reuse eligibility — and must not be presented to
  operators as survival time (FR-KVP11 notice). TTL and retention are
  reuse-eligibility and cleanup deadlines, **not** physical-erasure
  guarantees; bounded best-effort deletion comes from compaction, quota
  eviction, quarantine unlink, DEK destruction, and key-epoch
  destruction.
- Disk eviction is independent of RAM promotion state; evicting a cold
  entry never touches a live hot entry, and hot-tier eviction never
  deletes a committed cold generation before its retention deadline.
- The cache directory default is a Caches-class location (FR-KVP11) and
  the namespace root MUST be marked excluded from Time Machine backup
  (backup-exclusion attribute). Snapshot/backup copies that evade this are
  covered by the DEK revocation anchor (FR-KVP8), not by retention.

### FR-KVP11 — configuration, default-on rollout, authenticated fleet gate (SPEC-037-R011)

Config follows the `idle_prewarm` triple-source pattern with precedence
YAML file → environment → CLI overrides. Exact surface (AC-9 fixtures):

| YAML `kv_disk_cache:` key | Env var | CLI flag | Default | Rule |
|---|---|---|---|---|
| `enabled` | `MACPROVIDER_KV_DISK_CACHE_ENABLED` | `--kv-disk-cache-enabled` | `true` (v0.2.2; `false` before) | bool; `false` or `--no-kv-disk-cache-enabled` is the operator opt-out; invalid ⇒ tier disabled, error logged |
| `allow_buyer_keys` | `MACPROVIDER_KV_DISK_CACHE_ALLOW_BUYER_KEYS` | `--kv-disk-cache-allow-buyer-keys` | `true` | Allows authenticated fleet grants under FR-KVP14; config alone never grants persistence authority. `false` disables buyer persistence without disabling purge |
| `directory` | `MACPROVIDER_KV_DISK_CACHE_DIR` | `--kv-disk-cache-dir` | `~/Library/Caches/macprovider/kv-cache` | leading `~` expanded to the user home, then MUST be absolute; created `0700` |
| `max_bytes` | `MACPROVIDER_KV_DISK_CACHE_MAX_BYTES` | `--kv-disk-cache-max-bytes` | 16 GiB | > 0; invalid ⇒ tier disabled |
| `max_entries` | `MACPROVIDER_KV_DISK_CACHE_MAX_ENTRIES` | `--kv-disk-cache-max-entries` | 64 | > 0; invalid ⇒ tier disabled |
| `max_entry_bytes` | `MACPROVIDER_KV_DISK_CACHE_MAX_ENTRY_BYTES` | `--kv-disk-cache-max-entry-bytes` | 2 GiB | > 0; invalid ⇒ tier disabled |
| `retention_minutes` | `MACPROVIDER_KV_DISK_CACHE_RETENTION_MINUTES` | `--kv-disk-cache-retention-minutes` | 720 | > 0; **cleanup deadline only — does NOT extend reuse eligibility, which is fixed at the hot-tier TTL (default 43200 s) and is not tunable here**; invalid ⇒ tier disabled |
| `staging_max_bytes` | `MACPROVIDER_KV_DISK_CACHE_STAGING_MAX_BYTES` | `--kv-disk-cache-staging-max-bytes` | Measured reserve share (FR-KVP9) | read/promotion side; explicit >0 and ≤1 GiB lowers the measured share; invalid ⇒ tier disabled |
| `write_staging_max_bytes` | `MACPROVIDER_KV_DISK_CACHE_WRITE_STAGING_MAX_BYTES` | `--kv-disk-cache-write-staging-max-bytes` | Measured reserve share (FR-KVP9) | aggregate write/snapshot side; explicit >0 and ≤1 GiB lowers the measured share; invalid ⇒ tier disabled |
| `min_free_bytes` | `MACPROVIDER_KV_DISK_CACHE_MIN_FREE_BYTES` | `--kv-disk-cache-min-free-bytes` | 8 GiB | ≥ 1 GiB; invalid ⇒ tier disabled |
| `promotion_max_seconds` | `MACPROVIDER_KV_DISK_CACHE_PROMOTION_MAX_S` | `--kv-disk-cache-promotion-max-s` | 5 | > 0; invalid ⇒ tier disabled |
| `shutdown_drain_seconds` | `MACPROVIDER_KV_DISK_CACHE_SHUTDOWN_DRAIN_S` | `--kv-disk-cache-shutdown-drain-s` | 5 | ≥ 0; invalid ⇒ tier disabled |

Rollout gates:

- **Default on (v0.2.2).** The tier is enabled unless the operator turns it
  off. Enabling with a missing/non-functional purge primitive MUST fail
  closed (tier stays off, error logged); lock or Keychain unavailability
  leaves it dormant without blocking the serve loop.
- **Privacy-class bypass (v0.2.2).** A privacy-class request (SPEC-049)
  MUST get no cold-tier context: no disk-tier gate evaluation, lookup,
  read, promotion, snapshot, write, or KV telemetry, whatever conversation
  key, key shape, or fleet grant it carries. The bypass is per request;
  an enabled tier keeps serving ordinary traffic in the same process.
- **Synthetic-key gate (legacy v0.1; extended by FR-KVP14).** Without an authenticated fleet grant, the tier persists and promotes
  **only** keys in the reserved synthetic sub-namespace: canonical key
  bytes with prefix `conv:kvs-synth:` **and** ingested via the direct-HTTP
  operator path. Both conditions are required: coordinator-derived buyer
  keys can never match the sub-namespace (their `conv:` suffix is base64url
  HMAC output, which cannot contain `:`), and relay/Tier-2 ingest never
  persists regardless of key shape (defense in depth against a buyer
  crafting the prefix on a non-gateway path). All other traffic uses the
  hot tier exactly as today. This satisfies the shipped
  `validConversationKey` rule (synthetic keys are valid `conv:` keys) and
  makes the §6 gates runnable under the default configuration. An
  ingest-provenance flag MUST be threaded from each ingest boundary
  (direct-HTTP header / relay field / Tier-2 envelope) to the persistence
  decision, parallel to how the key itself is threaded — the gate never
  infers provenance from key shape alone.
- **Enable-time notice.** On enable, log one plain-language INFO line:
  directory, caps, **reuse-eligibility TTL (the hot-tier value)**,
  retention (labeled cleanup-only), synthetic-gate state, and the purge
  command name; plus the FR-KVP7 free-space headroom check.
- Disabling stops reads and writes but does not delete entries;
  purge/status remain available (FR-KVP7/8), and the notice points to
  them.

### FR-KVP12 — telemetry, inspection, and probe boundary (SPEC-037-R012)

- **Closed reason-code enum (exhaustive, normative):**
  read/promotion phase — `disk_hit`, `disk_promote_rejected`,
  `disk_miss_absent`, `disk_miss_envelope`, `disk_miss_corrupt`,
  `disk_miss_expired`, `disk_miss_tombstoned`, `disk_miss_io`,
  `disk_miss_busy`, `disk_miss_budget`, `disk_miss_identity_unavailable`;
  write phase — `disk_write_committed`, `disk_write_skipped`;
  lifecycle — `disk_evict_quota`, `disk_evict_retention`;
  control plane — `disk_store_quarantined`, `purge_ok`, `purge_failed`.
  §5 maps every condition to exactly one code per phase. `disk_miss_absent`
  (no committed entry) is aggregated, not per-request logged.
- Events use the existing `conv_cache`-style structured stderr logging,
  keyed by the truncated key hash already used by the hot tier — never raw
  keys, raw index values, or token content. Dormancy and repeated
  `disk_miss_io` events MUST be rate-limited/aggregated (no
  `idle_prewarm_skipped`-class log storms).
- **Promotion instrumentation (stop-condition decidability):** every
  `disk_hit` records restore bytes read, decrypt+materialize wall-time
  (ms), and peak staging bytes; every `disk_write_committed` records
  serialized bytes and write wall-time, so the §6 gates (including
  write-path overhead) are evaluable from shipped telemetry.
- **Inspection surface:** a read-only control-socket command and
  `macprovider-cli` subcommand report, per namespace: current bytes and
  entry count vs caps, free-space headroom, key epoch, tombstone count,
  Keychain item count, the reuse-eligibility TTL, and cumulative counters
  per reason code (canonical spelling: `malibu-cli kv-cache status`,
  FR-KVP8). No raw keys.
- Telemetry is provider-local observability only: it MUST NOT feed
  billing, routing, settlement, or sanctions, and MUST NOT create a new
  cross-account prefix oracle (SPEC-024 FR-CI9/FR-CI10 hold unchanged).
- SPEC-032 OPoI probes bypass the cold tier entirely in v0.1. A cache
  restore failure is cache-health telemetry, never model-drift or fraud
  evidence.

### FR-KVP13 — KVS gates, production fence, stop condition (SPEC-037-R013)

The §6 gates, their production fence, and the Approach-A stop condition are
normative conformance obligations: the tier MUST NOT graduate past
synthetic-key experiments (FR-KVP11 gate) unless KVS-01..03 pass as
specified, and the stop condition MUST be executed as written when it
trips.

## 5. Outcome tables

Read/promotion phase — every row resolves to miss (fresh prefill, correct
output, `cached_prompt_tokens` per shipped rules — 0 unless the hot tier
independently hits), with exactly one reason code:

| # | Condition | Reason code |
|---|---|---|
| 1 | No committed entry for the index | `disk_miss_absent` |
| 2 | `model_sha256` differs (same model ID/alias/family) | `disk_miss_envelope` |
| 3 | Model ID or catalog revision differs | `disk_miss_envelope` |
| 4 | Tokenizer identity, tokenizer configuration hash, or chat-template hash differs | `disk_miss_envelope` |
| 5 | `kvBits`, group size, quantization mode, or cache quantization policy differs | `disk_miss_envelope` |
| 6 | Cache class or layer count/shape/dtype/layout version differs from current runtime | `disk_miss_envelope` |
| 7 | Persisted cache class since removed from the serialization allowlist | `disk_miss_envelope` |
| 8 | Serialization ABI epoch, pinned `mlx-swift-lm` revision, or MLX version differs | `disk_miss_envelope` |
| 9 | Manifest schema ID or payload codec ID unknown | `disk_miss_envelope` |
| 10 | Namespace or key-epoch mismatch (incl. file copied across namespaces/epochs) | `disk_miss_envelope` |
| 11 | HMAC index does not recompute from the presented canonical key bytes | `disk_miss_envelope` |
| 12 | Decode path class is not ordinary decode, or names another small-row route than the requesting request's (v0.2.5, v0.2.7, v0.2.8) | `disk_miss_envelope` |
| 13 | Artifact internally inconsistent: token count / generation / commit sequence / chunk table / `decoded_length` / any declared length fails recomputation or coherence, or a required field is missing / an unknown field present | `disk_miss_corrupt` |
| 14 | `creation_time` in the future | `disk_miss_envelope` |
| 15 | Eligibility deadline passed | `disk_miss_expired` |
| 16 | AEAD tag, blob SHA-256, or length mismatch; truncated/oversized/reordered/duplicated chunk | `disk_miss_corrupt` |
| 17 | *(reserved — orphan sweep)* Orphan artifacts without a committed manifest are an activation-recovery event covered by AC-3, not a request-path outcome; after recovery the request path observes row 1. This row is intentionally not reason-coded and is exempt from AC-2 | *(AC-3)* |
| 18 | Malicious/oversized shape or length metadata (§5a bounds, pre-allocation) | `disk_miss_corrupt` |
| 19 | Stamped purge generation below live high-watermark (incl. backup/snapshot reintroduction, racing writer) | `disk_miss_tombstoned` |
| 20 | Entry DEK absent/destroyed | `disk_miss_tombstoned` |
| 21 | Read-side I/O error; promotion deadline exceeded; Keychain unavailable (pre-unlock/entitlement); clock-rollback dormancy | `disk_miss_io` |
| 22 | Concurrent promotion in flight | `disk_miss_busy` |
| 23 | Declared decoded size exceeds the promotion staging ceiling | `disk_miss_budget` |
| 24 | Live identity input unavailable in current process | `disk_miss_identity_unavailable` |
| 25 | Promoted layers fail hot-tier predicate (LCP < 32, nothing-new, non-exact trim) | `disk_promote_rejected` + shipped reason |

Partition rule: rows 2–12 and 14 are **envelope** mismatches against the
live runtime (`disk_miss_envelope`); row 15 is lifecycle expiry
(`disk_miss_expired`); rows 13, 16, and 18 are **artifact integrity**
failures (`disk_miss_corrupt`); row 17 is an AC-3 activation-recovery
event outside the request path; rows 19–25 are the fence, I/O, capacity,
identity-availability, and predicate outcomes named in their own code
column. The sets are mutually exclusive by construction: a manifest is
first checked for internal coherence (integrity), then for lifecycle,
then compared against the runtime (envelope).

Write phase: successful durable publication → `disk_write_committed`; any
write-side failure or refusal (identity unavailable, allowlist, geometry
over budget, quota/floor, I/O, disk-full, read-only FS, fence lost at
publication, snapshot displaced) → `disk_write_skipped` with a detail
reason. Control plane: malformed namespace metadata / rotation journal /
tombstones, or unsafe ownership/permissions → `disk_store_quarantined`
(namespace or index dormant, fail closed); purge outcomes → `purge_ok` /
`purge_failed`.

## 5a. Format v1 normative encoding

- **Manifest** (`manifest.json`): UTF-8 JSON, canonicalized per RFC 8785
  (JCS) for hashing/AAD; maximum 64 KiB (`fstat` before read); duplicate
  keys and unknown fields rejected; parsed with §5a bounds before any
  dependent allocation. Fields (types): schema/codec IDs (strings);
  namespace ID (string); key epoch, generation, commit sequence, purge
  generation, token count (non-negative integers within JSON-safe range;
  the chunk count is NOT a serialized field — it is derived as
  `chunks[].length` and used only as a bound/check); creation time and
  eligibility deadline (integer Unix **milliseconds** UTC, converted from
  the hot tier's `Date` by flooring `timeIntervalSince1970 × 1000`; the
  same floored-millisecond values are used in deadline comparisons);
  model/tokenizer/catalog identities (strings ≤ 1 KiB);
  hashes (lowercase base16); layer records — `layers[]` objects with the
  closed key set `{layer_index, class_id, layout_version, ndim, dims[],
  dtype}` (layout_version is per-layer, authenticated, exact-matched per
  FR-KVP4(a)8, with an AC-2 mutation fixture); chunk table — `chunks[]`
  objects with the closed key set `{ordinal, ct_length, nonce}` (96-bit
  nonce as base16); blob total length; blob SHA-256. The
  closed required-field list is: `schema_id`, `codec_id`, `namespace_id`,
  `key_epoch`, `index_hmac`, `generation`, `commit_sequence`,
  `purge_generation`, `request_model`, `served_model_id`, `model_sha256`,
  `catalog_revision`, `tokenizer_id`, `tokenizer_config_sha256`,
  `chat_template_sha256`, `abi_epoch`, `mlx_swift_lm_revision`,
  `mlx_version`, `cache_class`, `layer_count`, `layers[]`, `kv_bits`,
  `kv_group_size`, `kv_quant_mode`, `kv_quant_policy`, `decode_path`,
  `token_count`, `created_at`, `eligible_until`, `decoded_length`,
  `chunks[]`, `blob_length`, `blob_sha256`. Missing or unknown fields
  (at any nesting level) reject the manifest. Unquantized caches encode
  `kv_bits`, `kv_group_size`, `kv_quant_mode`, and `kv_quant_policy` as
  canonical JSON `null` (matching the shipped `kvBits == nil` predicate
  value); `null` vs any number is an exact-match mismatch. `created_at`
  and `eligible_until` are integer Unix **milliseconds** UTC, preserving
  the hot tier's sub-second deadline (boundary fixtures at
  just-before/at/just-after the deadline). `decoded_length` is the total
  decoded payload size computed by one exact, overflow-checked equation:
  `4 + 4·token_count` (token-count word + i32 token array) `+
  Σ over layers[] of (4 + 2 + |class_id bytes| + 1 + 8·ndim + 1 + 8` (the
  per-layer framing: layer_index, class-ID length prefix and bytes, ndim,
  dims, dtype, cache_offset) `+ 2·(8 + Π(dims) · dtype_size))` — where
  `dims[]` is the exact serialized tensor shape **including the sequence
  axis sized to `token_count`**, `dtype_size` follows the dtype enum, and
  the factor 2 counts the K and V tensors, each with its own u64 length
  prefix. The identical equation is the FR-KVP3 write-side estimate and
  the FR-KVP9 `disk_miss_budget` trigger; a declared value that does not
  equal the recomputation is `disk_miss_corrupt` (FR-KVP4c). Golden
  JCS/AAD byte fixtures for a reference manifest, plus numeric
  `decoded_length` golden vectors, are required test artifacts.
- **Bounds:** ≤ 512 layers; ndim ≤ 8; each dim ≤ 2^32; chunk count ≤ 4096;
  per-chunk ciphertext ≤ 64 MiB; strings ≤ 1 KiB; `token_count` ≤ the
  hot-tier token cap (200k); `blob_length` ≤ the per-entry byte cap.
  Violations → `disk_miss_corrupt` before allocation.
- **AAD (non-circular projection):** each chunk's AEAD associated data is
  the JCS canonical bytes of the manifest object **with the
  `blob_sha256` field omitted** (it is derived from the AEAD output —
  including it would make the format uncomputable), plus the 4-byte
  big-endian chunk ordinal appended. Everything else in the manifest —
  identities, lifecycle, chunk table with nonces and lengths — is
  AAD-bound, so any mutation of those fields invalidates every chunk tag.
  `blob_sha256` itself is a structural fast-fail field validated in
  FR-KVP4(c) before any AEAD open; a forged value is caught structurally
  and cannot make a tampered chunk verify. The manifest chunk-table nonce
  is authoritative; the blob frame's nonce MUST equal it, and a mismatch
  is `disk_miss_corrupt` before AEAD open.
- **Blob** (`gen-<N>.blob`): concatenated chunk frames, each
  `"KVS1"(4B) ‖ u32-LE ordinal ‖ u32-LE ciphertext-length ‖ nonce(12B) ‖
  ciphertext ‖ GCM tag(16B)`; ordinals contiguous from 0 and matching the
  manifest chunk table exactly; blob SHA-256 in the manifest covers the
  whole file.
- **Payload codec** (`kvsurv-codec-v1`, the decrypted concatenated
  plaintext; fully self-delimiting with checked size arithmetic — the sum
  of all section lengths MUST equal the declared decoded size): `u32 LE
  token_count` (MUST equal the manifest field) ‖ token array (i32 LE) ‖
  per-layer records in layer order, each
  `{u32 LE layer_index, u16 LE class-ID length ‖ UTF-8 class ID, u8 ndim,
  ndim × u64 LE dims, u8 dtype enum (f16=1, bf16=2, f32=3, i32=4, u32=5),
  u64 LE cache_offset, K tensor then V tensor, each prefixed by u64 LE
  byte length and containing row-major contiguous LE bytes}`. All length
  arithmetic MUST use overflow-checked operations.
- **Serialization allowlist (v1):** exactly `KVCacheSimple` (the pinned
  `mlx-swift-lm` standard **unquantized** cache class). If the live model
  runs a quantized KV cache (`QuantizedKVCache`), every write is skipped
  (`disk_write_skipped` / `unsupported_cache_class`). Q6 on the live Qwen
  tuple is `KVCacheSimple`, so the KVS-01b 8k gate uses this allowlist
  under the v0.1.3 1 GiB promotion ceiling rather than a codec v2
  extension. **(v0.1.4)** A hybrid entry (any recurrent `ArraysCache` /
  `MambaCache` layer) is outside the `kvsurv-codec-v1` allowlist: it MUST
  NOT be persisted under codec-v1 (`disk_write_skipped` /
  `unsupported_cache_class`). **(v0.2)** §10 (SPEC-037-R015) supersedes the
  hot-tier-only rule: complete hybrid entries persist and promote only as
  `kvsurv-codec-v2`. **Codec evolution rule (aligned with §8):** any payload-semantic
  change, allowlist extension, or incompatible class/layout change
  requires a **new codec ID and an ABI-epoch bump**, with fixtures;
  existing codec IDs are immutable and never reinterpreted.
- Temp files are created `O_EXCL` in the same directory as their
  destination (rename atomicity); tombstones, usage journal, rotation
  journal, and namespace metadata use the same fsync + atomic-rename
  discipline.

## 6. KVS gates, production fence, and the Approach-A stop condition

**Production fence (normative).** KVS-01/02/03 kill-and-relaunch cycles
MUST run on a non-production host or inside an announced maintenance
window; they MUST NOT be executed against the live single-provider
production pool (the 2026-07-10 outage class). All gate traffic uses
synthetic keys in the reserved `conv:kvs-synth:` sub-namespace over the
direct-HTTP ingest path (runnable under the default FR-KVP11 gate).

**Harness (normative).** Use the merged `test/e2e/coldwarm-ttft/` harness
(`run-coldwarm.sh --build-matrix`); do not build a parallel harness. The
harness uses `disk_write_committed` as its persist-before-kill barrier.
Every run records: regime label, prompt/input hashes, model ID/hash,
catalog revision, `kvBits`, format IDs, hit/miss reason, full prompt
tokens, cached prompt tokens, TTFT, total latency, disk bytes
read/written, peak staging RSS, commit-latency delta (write-path
overhead), and correctness outcome.

### KVS-01 — restart survival (primary gate, two stages)

**KVS-01a (correctness, runnable under v1 defaults):** the gate scenario
below at a **~2.5k-token prefix** — the largest class the v1 allowlist
(unquantized `KVCacheSimple`) fits under the **default** 256 MiB
promotion ceiling. All correctness gates apply; performance numbers are
recorded but the warm-relative thresholds are advisory at this size.

**KVS-01b (performance, the memo's 8k target):** the same scenario at an
8k prefix. Q6 on the live Qwen tuple is FP16 `KVCacheSimple`, so v0.1.3
makes this class configurable by raising the FR-KVP9 hard ceiling to
1 GiB (operator must set `staging_max_bytes` and `write_staging_max_bytes`
up to that hard cap; v0.1.3 kept the default at 256 MiB, and v0.2.1
defaults both to 1 GiB on hosts with at least 64 GiB of memory). FR-KVP13 graduation past
synthetic-key experiments still requires KVS-01b evidence; this revision
does not claim that gate.

Scenario: persist (await `disk_write_committed`) → kill provider →
relaunch exact build/model → matching suffix request within the
eligibility window. Arms:
restored (disk hit), in-RAM warm repeat, clean cold restart
(disk-disabled), and disk-enabled-but-miss. **Protocol:** minimum 30 cycles
per arm, interleaved (paired warm control per restored cycle); percentiles
nearest-rank; no outlier exclusion; record host, build, and model metadata
per run. Correctness gates: multi-turn semantic fixture passes; exact
expected LCP reported in `cached_prompt_tokens`; `prompt_tokens` = full
incoming length; all layers trim exactly; a corrupted-block variant yields
miss with correct output. **Performance gates (acceptance hypotheses):**
restored p50 ≤ `max(1.25 × warm p50, warm p50 + 1 s)`; restored p95 ≤
`max(1.5 × warm p95, warm p95 + 2 s)`; once a usable cold control exists,
≥ 30% p95 TTFT reduction vs that control; and write-path overhead
(commit-latency delta with the tier enabled) p95 ≤ 250 ms at the stage's
gate prefix class (KVS-01a: ~2.5k; KVS-01b: 8k).
**Scope honesty:** v0.1.2 gates validated the ~2.5k class under the
default 256 MiB ceiling (KVS-01a). v0.1.3 records the Q6 answer (FP16
`KVCacheSimple`) and raises the hard ceiling to 1 GiB so KVS-01b at 8k
is runnable when the operator raises both staging knobs; the 8k evidence
itself is a later hardware run. The memo's highest-value 32k–64k
workloads still exceed 1 GiB and are explicitly deferred to KVS-04-class
evidence under a future format milestone (raising the FR-KVP9 ceiling
further is a spec-revision decision, not a configuration change) —
recorded in the gate's decision-log entry along with the
single-conversation-restore limitation (no thundering-herd measurement)
and the deferral of the memo's Approach-B token-replay control arm
(correctness is instead anchored by the AC-1/AC-8 fixtures; the replay
control may be added when a lab host exists).

### KVS-02 / KVS-03 — invalidation gates

Warm-swap same family → deterministic miss with explicit reason code;
exact-hash change under a tempting alias → zero old-generation hits,
fence/invalidation recorded, no stale payload read into model memory.
Repeat across tokenizer, `kvBits`, ABI-epoch/pinned-revision,
truncated-manifest, and per-envelope-field mutation variants.

### Stop condition (normative)

If KVS-01 cannot meet the warm-relative gate **without replacing the
current per-conversation KV layout with a shared paged allocator** — e.g.
tensor reconstruction dominates TTFT (decidable from FR-KVP12
instrumentation), the format forces full-copy materialization, RAM peaks
are unsafe, or `mlx-swift-lm` cannot restore the shipped cache classes
reliably — then Approach A PAUSES: no further persistence engineering;
record the finding and the Approach C / RESEARCH_232 paged-layout
sequencing decision as a `beta/DECISION_CRITERIA.md` entry naming the
failed gate, the measured numbers, and the chosen sequencing. The codec
boundary exists so a later paged layout is a **new codec version**, never
a reinterpretation of v1 blobs.

KVS-04 (24-hour budget soak) and KVS-05 (prewarm composition) are later
milestone gates (RESEARCH_233 §10), not v0.1 acceptance.

## 7. Acceptance criteria (fixtures)

All are required tests in `phase3-binary/Tests/macprovider-cliTests/`:

- **AC-1 round trip + key equivalence:** snapshot → serialize →
  deserialize → envelope-validate → promote → exact LCP/trim reuse
  produces identical layer state and identical `cached_prompt_tokens` /
  `prompt_tokens` accounting as a same-process hit at the same LCP;
  composed and decomposed Unicode forms of the same key canonicalize to
  one index (positive equivalence); HKDF derivation matches the
  conformance vector.
- **AC-2 outcome matrix:** every reason-coded §5 read-phase row exercised
  (row 17 is validated via AC-3 recovery plus a row-1 observation),
  including a
  mutation fixture for **each individual authenticated envelope field**,
  chunk reorder/truncation/duplication/splice variants, and wrong-epoch /
  cross-namespace copies; each yields exactly its mapped reason code and a
  fresh correct result; no partial reuse.
- **AC-3 crash consistency:** kill injected at each FR-KVP3 ordering
  boundary (including after new-entry `mkdir` before parent `fsync`) and
  each FR-KVP6 rotation-journal phase → recovery (at tier activation)
  sees old generation, complete new generation, or clean miss;
  commit → restart → next-commit allocates a strictly newer generation;
  never a partial generation; open rotation journal drives forward; orphan
  bytes swept and accounted; a writer paused after its mutation-lane check
  cannot be interleaved by purge (lane exclusivity fixture).
- **AC-4 purge/fence:** DEK-destruction ordering observed (index
  unrecoverable from restored files after step 2); kill between each purge
  step → recovery completes the purge before reads; **whole-namespace
  rollback fixture**: restore the entire cache directory from a pre-purge
  copy → entry ineligible (DEK gone, fence holds); purge → re-cache →
  tombstone compaction → eviction → second purge → backup restoration →
  still fenced (high-watermark survives); purge-all with live hot entries,
  in-flight leases, and queued snapshots → all invalidated before success;
  purge at full quota succeeds (metadata reserve); a pre-purge hot lease
  finishing after `purge_ok` reinserts nothing (stamped-generation commit
  rejection) and recreates no cold eligibility; quota/retention eviction
  destroys the entry DEK; high-watermark map at cap forces epoch
  rotation; `purge_failed` on induced Keychain error leaves the fence
  closed; purge works with `enabled=false`; success never reported before
  durability.
- **AC-5 namespace isolation and locking:** entry copied into another
  namespace fails closed; quota eviction in namespace A never touches
  namespace B; a second process contending the lock stays dormant, retries
  with backoff, and activates (with full recovery) once the first exits —
  no serve-loop impact meanwhile.
- **AC-6 budgets:** promotion staging ≤ ceiling on a large entry;
  promotion deadline abandons cleanly; concurrent promotion →
  `disk_miss_busy`; oversized decoded size → `disk_miss_budget`;
  write-side geometry check skips before copying; pending-snapshot
  displacement (newer commit supersedes unstarted older); quota
  reservation, metadata reserve, free-space floor, and per-entry cap each
  enforce.
- **AC-7 contract non-drift:** tier-enabled vs disabled produce identical
  response/receipt schemas, field sets, and computation rules in all
  cases. In a controlled sequence with no restart and no hot-tier
  eviction, under greedy (temperature-0) decoding, bodies are
  byte-identical. Where the cold tier legitimately retains residency the
  hot tier lost (restart, or intra-epoch LRU eviction), the only permitted
  difference is hit availability: positive `cached_prompt_tokens` (and
  derived fields such as `kvCacheBytesReused`) by the unchanged LCP rule.
  No new fields either way.
- **AC-8 inherited traps + spec-decode exclusion:** tokenizer
  non-canonicity, full-prompt accounting, and `cache_offset` priming
  fixtures pass against promoted (not just resident) cache state; a
  speculative-decode-routed request on each endpoint acquires no lease,
  triggers no promotion, commits nothing, and leaves no busy key.
- **AC-9 config and rollout gates:** default-on with operator opt-out from each source; a privacy-class request makes no cold-tier call even with a synthetic key or a valid fleet grant, while a granted relay request still persists and restores; enable without purge
  primitive fails closed; `allow_buyer_keys` defaults true but requires a
  valid matching fleet grant on relay/Tier-2, and false disables buyer
  persistence; the ungranted synthetic gate admits
  `conv:kvs-synth:` keys on direct ingest and refuses (a) non-synthetic
  `conv:` keys on any path and (b) synthetic-shaped keys arriving via
  relay/Tier-2 without an authenticated matching fleet grant; triple-source precedence including CLI flags; tilde
  expansion; each invalid-value rule; enable-time notice (with
  eligibility TTL) and headroom check; snapshot-at-commit identity
  (mutating the hot entry or warm-swapping after commit does not alter
  the persisted bytes or recorded identity).
- **AC-10 real-serve cache-class persistence (v0.1.1):** an eligible
  `conv:kvs-synth:` direct-HTTP request served through the ordinary
  (non-speculative) streaming and non-streaming paths MUST allocate a
  serializable `KVCacheSimple` — verified through the production serve
  cache-allocation helper against a default-`newCache` model family — and
  commit MUST yield a non-nil cold snapshot. A runtime whose model produces a
  non-`KVCacheSimple` cache (a `newCache`-overriding family such as gpt-oss /
  gemma-4 / nemotron, or KV-quantized layers) MUST fail safe to a **miss** with
  an **observable** `disk_write_skipped(unsupported_cache_class)` — never a
  silent no-op — and MUST log an unsupported-model notice once at tier attach.
  The headless serve-allocation helper and observable-skip fixtures are required
  CI tests; the full persist → restart → restore fixture is the **KVS-01a**
  harness (`test/e2e/coldwarm-ttft`), a hardware-capability run required before
  graduation past synthetic keys (FR-KVP13), not a CI test. *(This AC closes the
  gap where the ACs did not exercise the real serve cache-allocation path — the
  cause of the v0.1.0-era silent no-op fixed in the IMPL PR.)*

## 8. Sequencing with RESEARCH_232 / SPEC-038

SPEC-037's IMPL serializes the **current** contiguous per-conversation
layer state and lands **first**; SPEC-038 (continuous batching) rebases
onto it and registers as a consumer of `kv-cache-persistence` when it
lands. This spec MUST NOT introduce paged blocks, copy-on-write sharing,
or a new attention allocator. **Any** cache-class or layout change that
breaks v1 round-trip compatibility — paged or not — requires a new payload
codec ID plus an ABI-epoch bump, and re-running the KVS gates under the
new layout before it can persist; v1 blobs are invalidated by the epoch,
never migrated or reinterpreted. SPEC-038 MUST either retain v1 round-trip
support for unchanged layouts or keep its layout flag-isolated from
persistence.

## 9. No-go list (inherited from RESEARCH_233 §9.3)

oMLX as engine; d-inference inspection (clean-room absolute);
multi-provider sidecar; global dedup; plaintext token files as production
cache; reuse by family/alias without exact hash; best-effort partial-layer
reuse; counting startup rehydrate as eliminated prefill; raising RAM
budgets because disk exists; claiming physical erasure at TTL; shipping
without purge + tombstones; adding fields to LOCKED SPEC-015 v0.4.2;
treating oMLX marketing numbers as macprovider evidence.

## 10. Open questions carried (non-blocking for v0.1)

Coordinator purge-propagation design (precondition for ever activating
buyer-key persistence, FR-KVP11); per-SSD-class disk budgets; Q6 on the
live Qwen3-Coder-30B-A3B 4-bit tuple is answered (unquantized
`KVCacheSimple`, `kv_bits=null`) and Q7 q4 is not the active
representation — remaining kvBits work is other catalog entries plus the
32k–64k deferral; concurrent post-restart promotion policy beyond one-at-a-time;
copy-on-write snapshot handles to shrink the synchronous copy cost
(FR-KVP3 bounds it by budget in v0.1); buyer-facing provenance (deferred
to a future SPEC-015 v0.5 question). Tracked in RESEARCH_233 §11; none may
weaken a MUST above.


## 10. Authenticated fleet persistence and recurrent format (v0.2)

This section extends FR-KVP2/4/11 and supersedes the v0.1-only exclusions of
fleet provenance and complete recurrent checkpoints. It does not relax any
identity, privacy, retention, cryptographic, publication or memory bound.
Implementation alone is not hardware or released-provider acceptance.

### Fleet authority and purge (SPEC-037-R014)

Eligibility is an authenticated coordinator decision, never a caller-supplied
conversation string, body field, synthetic prefix or provider configuration.
The coordinator must bind each grant to the authenticated account, opaque
conversation identifier, selected provider, and durable revocation generation.
Only ordinary inference in that same account/conversation/provider scope may
reuse it. Cross-conversation/provider reuse and global deduplication remain
excluded. Direct-HTTP synthetic eligibility remains separate; relay, Tier-2,
unknown and privacy provenance cannot acquire synthetic eligibility by key shape.

Before issuing a grant the coordinator must durably register its provider and
scope. Account purge must durably revoke all registered scopes, including
cache-only auto-prefix conversations and providers no longer in sticky routing.
It must deliver authenticated purge commands, track provider acknowledgements,
and retry unacknowledged commands after coordinator/provider restart or
reconnection. Routing TTL eviction must not erase revocation obligations.
Provider acknowledgements mean hot state, pending snapshots, persistent entries
and pre-purge leases are fenced and revoked, not merely that a message arrived.
A disconnected provider cannot receive new eligibility before reconciliation.
A delayed pre-purge grant must remain revoked even if it reaches the provider
after purge acknowledgement. Storage or reconciliation failure denies reuse and
persistence, while ordinary fresh inference may continue.

Purge status must distinguish complete from pending provider acknowledgement;
an affinity-only deletion is not proof of persistent-cache purge. Purging one
account cannot affect another account's entries or disclose their counters.
No raw prompt, token sequence, caller key or account identifier is cache telemetry.
The published buyer retention disclosure must describe provider-local encrypted
persistence, its retention and reuse bounds, and pending/disconnected purge
semantics before ordinary buyer persistence is admitted.

### Complete recurrent representation (SPEC-037-R015)

The new `kvsurv-codec-v2` uses serialization ABI epoch 2. Existing
`kvsurv-codec-v1` entries retain their original ABI and byte grammar; a reader
must never reinterpret v1 bytes as recurrent state. Format selection is part of
the expected runtime identity and authenticated manifest. Supported v2 state is
ordered unquantized attention KV plus complete supported ArraysCache/MambaCache
state. Quantized reusable state remains excluded.

Each recurrent checkpoint binds an exact canonical token count and the complete
ordered state slots of every recurrent layer, including tensor dtype, rank,
dimensions, layout and bytes. The authenticated envelope binds model artifact,
request and served identities, tokenizer/config, chat template, pinned runtime
revisions, codec/ABI, layer layout and precision. Missing, duplicate, unknown or
incompatible layers/slots fail closed before MLX materialization. Checkpoint
positions must be strictly ordered, within the canonical token sequence and
consistent with attention offsets. Stop tokens and cancelled output must not
advance the canonical boundary without corresponding state.

Cold restoration reconstructs the existing hot-cache candidate and its recurrent
checkpoints; the existing token-prefix predicate chooses a compatible checkpoint
and trims attention to exactly that boundary. A divergent prefix without such a
checkpoint recomputes. Snapshot capture preserves immutable complete state while
the lease is held. A hot entry handed back from a batched (continuous-batching)
row carries, in each recurrent layer, the state of its checkpoint at exactly the
covered token count, so capture sees the same complete canonical layout as a
serial-path entry; capture never fills a missing or empty recurrent layer itself. Purge, cancellation and model replacement must fence both
capture and publication; restoration must recheck fences after suspension.

All existing quota, retention, key destruction, clock rollback, staging and
single-writer bounds apply to the sum of attention tensors, recurrent slots and
checkpoint metadata. Staging for a codec-v2 entry is charged at twice its decoded length
(FR-KVP9, v0.2.1). Bounds and overflow checks precede allocation/copy. Cleanup
must not refresh the original reuse deadline. Corruption or incompatibility is a
safe miss, never a partial restore or a request failure.

### Acceptance (SPEC-037-R016)

Required evidence includes cold-versus-fresh continuation and canonical offsets
for every supported format; cross-account identical-key isolation; spoofed
synthetic keys over relay, Tier-2, unknown and privacy paths; complete absence of
privacy cache lookup, entry, persistence and KV telemetry; stale identity and
incomplete-state rejection; purge races at capture/write/promotion; disconnected
and restarted participants; cancellation, stop-token and model replacement
boundaries; retention and key rotation. Privacy uses only request-local transient
inference state. Representative repeat-prefix latency and bounded storage cost
must be demonstrated on the designated Studio, using existing evidence wherever
the decode path is unchanged. Unrun hardware/released-provider gates remain
explicitly pending and must not be described as passed.


### Fleet protocol and codec-v2 grammar

Provider hello/auth advertises `fleet_cache_protocol: 1` only when the local
revocation authority and purge integration are available. Protocol support is
independent of disk enablement: a disabled/dormant tier must still accept purge
commands for data left by an earlier run. Eligibility requires a successful
coordinator durable registration and no pending purge for that account/provider;
disk use additionally requires an active configured tier. Existing providers
without this capability remain hot-only.

The inference envelope carries optional `fleet_cache`, exactly
`{conversation_key, generation}`. The key equals the envelope conversation key;
the generation is positive. Tier-2 carries it only inside AEAD plaintext.
Caller chat JSON cannot create it. Coordinator purge is exactly
`{type: "conversation_cache_purge", purge_id, conversation_key, generation}`;
ACK is the same tuple with `type: "conversation_cache_purge_ack"` and `purged`.
Purge generation N revokes grants ≤ N; subsequent eligible grants use N+1.
A matching positive ACK from the current provider session removes the durable
pending obligation. Negative ACKs, missing providers and send failures remain
pending and are retried. GET `/v1/sticky` reports account-scoped pending status
without starting another purge; DELETE initiates revocation and returns 202
while acknowledgements remain pending.

The v2 manifest uses the v1 closed field list plus required
`recurrent_checkpoints`; `codec_id` is `kvsurv-codec-v2`, `abi_epoch` is 2,
`cache_class` is `KVCacheMixedRecurrent`, and the quantization tuple is null.
Ordered `layers` add required `cache_offset` (null for attention and the exact
captured offset for recurrent layers). Recurrent layer records use
`layout_version=2`, `ndim=0`, `dims=[]`, and dtype f16 as a metadata sentinel;
actual slot precision appears in each checkpoint. `recurrent_checkpoints` is an
ascending array of at most eight closed `{token_count, layers}` records. Each
checkpoint covers every recurrent layer exactly once in order, as
`{layer_index, slots}`. Slots are exactly two ordered closed records
`{slot_index, ndim, dims, dtype, byte_count}`, rank at least two, batch dimension
one, floating precision, and byte count equal to shape product × element size.
Every checkpoint layout must match the actual seeded model layout. Only the
pinned canonical ArraysCache metadata `["2", "0,1"]` is supported; padded,
length-masked, incomplete or unknown metadata fails closed.

Payload integer encoding is little-endian. The grammar is:

```text
"KVC2" | u32 token_count | i32[token_count] tokens | u32 layer_count
for each ordered layer:
  u32 layer_index | u8 kind | u16 class_length | bytes class
  attention: u8 ndim | u64[ndim] dims | u8 dtype | u64 offset |
             u64 key_length | bytes key | u64 value_length | bytes value
  recurrent: u64 captured_offset
u32 checkpoint_count
for each checkpoint:
  u32 token_count | u32 recurrent_layer_count
  for each recurrent layer:
    u32 layer_index | u16 slot_count
    for each slot:
      u16 slot_index | u8 ndim | u64[ndim] dims | u8 dtype |
      u64 byte_length | bytes tensor
```

The canonical checkpoint token count is the recurrent boundary authority;
the cache object's offset is preserved, not substituted for that boundary.
The existing AAD projection (manifest minus blob SHA-256, then big-endian chunk
ordinal) authenticates all added metadata. Original eligibility timestamps
survive promotion and serial fallback. Write admission additionally caps decoded
plaintext snapshots per fixed 60-second process-local window: 1 GiB for an
explicit write ceiling, or the greater of 1 GiB and the current measured write
share for an adaptive default. The whole decoded entry is charged before copying
and not refunded after displacement/failure. This allows one long entry without
removing the churn bound. Existing aggregate
staging, quota and promotion ceilings remain independently enforced.
