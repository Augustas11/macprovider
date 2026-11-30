# Inkling 2 Mini: continuous batching and native MTP (`inkling2_dspark_v1`)

Studio lab e2e run `20261129T100134Z` (M3 Ultra, 256 GB) on the lab build of
PR 2531's final head `8439fb9a2158362769f32c81b3af628f16a504b6`, merged as
`a4a9e2c2f` and released in CLI 1.8.301 (`41597f20143932dedad31de799fb0268a6d54c7a`).
Checks C1, C2 and C3 passed (`summary.txt`). Related: #2530.

The signed inputs bind the released 1.8.301 identity, read on the Studio with
`macprovider-cli models native-mtp-identity --skip-artifact-hash --json`
(`identity-1.8.301.json`): `metallib_sha256` `72a2a2d7…`, `decode_path_digest`
`c0679667…`. The lab harness build had the same decode-path digest and a
different `mlx.metallib` build (`fbc2f1e0…`, `identity-lab-harness.json`).

## Files and the digests that bind them

| File | What | Bound as |
| --- | --- | --- |
| `summary.txt` | C1/C2/C3 PASS lines: native vs ordinary tok/s, TTFT, token parity (exact in every cell), CB at 2 slots, swap | correctness, quality, state rollback, batch, performance |
| `request-specs.json` | the request specs each cell ran | benchmark policy |
| `fit.txt` | memory during the run: provider peak RSS 16,094,448 KB, minimum free 90% | fit |
| `self-check.txt` | on-device native-MTP self-check points (a 4,146-token point refused at 0.95x, so the gate set a 205-token prompt ceiling), its record, and the CB self-check (gain 1.22 at 2 slots) | security negative (the gate refusing a slower point) |
| `identity-1.8.301.json` | released CLI identity | provenance |
| `identity-lab-harness.json` | lab harness identity | provenance |

The self-test bank entry `native-mtp-selftest-inkling2-mini-0001` carries the
`native_mtp_self_check_record` from `self-check.txt` (the same record in all
five serve runs of the job).

Not tested: a formal R015 matrix, and any run on a 32 GB Mac.

## Production inputs (`production-inputs/`)

The five files are the merged signing inputs for
`phase3-binary/catalog/autotune/`, built against that directory at
`92bb00789` with:

```bash
python3 -m scripts.native_mtp_rehearsal_release --profile inkling2 \
  --mode production-inputs \
  --facts <facts.json without cb_hardware_class, then production-inputs/facts.json> \
  --identity-json docs/evidence/inkling2-mtp-cb-2026-11-29/identity-1.8.301.json \
  --decode-path-digest c0679667e6e1177ef24dcc8f37407dee62793f539d68f422cea33b9f336849fd \
  --key-id streamvc-autotune-static-v4 \
  --release-id published-2026-11-26-sage-s21-flash-listed-v296 --work <out>
python3 scripts/catalog-release.py native-mtp-variants
```

Run it twice: first for the Studio CB entry, then with the first run's output
in the catalog directory and `cb_hardware_class` set to the M5 class, which
keeps the Studio entry and adds the M5 one. The native-MTP tuple is the
Studio's in both runs; admission is model-keyed (SPEC-048-R013), so it admits
the M5, and the on-device self-check qualifies it there.

They are staged here, not in the catalog directory, because every committed
catalog input must match its signed feed: `catalog-release.py verify` (and so
`scripts/test-catalog-release.sh` in CI) fails with `generated drift` until
the release is signed.

- **CB entries:** `apple-silicon:Apple M3 Ultra:ram-256gb` and
  `apple-silicon:Apple M5:ram-32gb`, both metallib `72a2a2d7…`, kernel
  `macprovider_paged_kv_gather_v1`, `max_served_slots` 2 (the tool's default
  for the 32 GB tier), rollout `canary`, `cached_turns_accepted` false. The M5
  entry's hardware class, metallib and weights come from
  `identity-1.8.301-m5-32gb.json`, read on a 32 GB M5 serving the same
  artifact (`75509c7f…`; tokenizer, chat template, MTP manifest and
  quantization manifest equal the Studio's). Its CB evidence is the Studio
  run: no CB run on a 32 GB Mac was made, and the on-device self-check
  decides there.
- **Native-MTP tuple:** `inkling2_dspark_v1`, `apple-m3-ultra`, 256 GB,
  `qualified_slots` 1, `max_native_active_rows` 1, `max_prompt_tokens` 32768,
  greedy profile, decode-path digest `c0679667…`, metallib `72a2a2d7…`.
- **Bound build:** the release input binds CLI 1.8.301 (`41597f201`, binary
  `c89c876f…`, CDHash `16dc2d1b…`). `catalog-release.py verify` requires every
  tuple's `runtime_revision` to be the bound build's mlx-swift-lm pin, so the
  six existing tuples move from `6c27b743…` (1.8.283) to `e9146798…`. Each
  model still has one entry, so the provider selects the same entry as before.

Apply at the signing cut: copy `production-inputs/*.json` (not `facts.json`)
into `phase3-binary/catalog/autotune/`, run
`catalog-release.py native-mtp-variants` (no change expected), then sign.
Two tests read the committed state and need updating in that commit:
`test_native_mtp_admission_sidecar.test_committed_projection_is_the_v2_bytes_of_its_models`
(model list) and
`test_native_mtp_rehearsal_release.test_inkling_production_inputs_share_builder_and_build_valid_multi_entry_sidecar`
(it counts Inkling CB entries across hardware classes).

CLI 1.8.300 and older parse `qualified_slots` only in 2..8, so they refuse a
sidecar that holds this tuple (`qualified_slots` 1) as a whole.

## Signed cut `published-2026-11-29-inkling2-native-mtp-v297`

The signed release carries the `inkling2_dspark_v1` tuple, the self-test bank
record and the 1.8.301 bound build, and **no Inkling CB entry** on either
hardware class. The CB entries above wait for the AC-26 leg (a) proof that
`cached_turns_accepted: true` requires (no AC-26 evidence for the
`inkling2_loop` family exists yet). Inputs were regenerated with
`--omit-cb-entry`, which drops every Inkling entry from the CB source, then
copied in, expanded with `native-mtp-variants`, restamped, and signed with
`streamvc-autotune-static-v4` through `scripts/resign-autotune-static.sh`
against the live previous release. The release adds no listed row and
promotes none, so `intake-decision.json` is removed (null intake digest,
checked with `verify --previous-release-dir`).

## Signed cut `published-2026-11-30-inkling2-native-mtp-v298`

v297 was activated and rolled back by the canary feed-cache race that PR 2543
and PR 2544 fixed; its release directory stays on Pearl, so the same release
cannot be activated again. v298 carries v297's content unchanged under a new
release ID: `restamp`, `native-mtp-variants` (no tuple change), then
`scripts/resign-autotune-static.sh` with `streamvc-autotune-static-v4` against
v297 as the previous release (`verify --previous-release-dir` passes).

`generated_at` is `2026-11-29T17:00:00Z`: after v297's `16:00`, and before
the `20:00` fixture in `testServeStartFetchesTheCatalogPastTheCacheAndResolvesCBLive`.
That test needs its fetched catalogs to be newer than the baked one, because a
provider never takes a fetched catalog older than its baked catalog.

The Inkling tuple keeps its 1.8.301/1.8.302 decode-path binding `c0679667`.
A second entry bound to main's digest `22a98d4c` (1.8.303 and later) cannot be
added: the SPEC-023 §12.5 sort key (model, artifact, hardware, RAM, slots,
depth, quantization) excludes the digest, so two entries that differ only in
digest fail `must be unique and sorted` in `native_mtp_admission_sidecar.py`
and in every CLI's parser, which would refuse the whole sidecar. The digest is
provenance (SPEC-048 0.1.81): a 1.8.303+ provider takes the entry through the
`decode_path=provenance_differs` path and runs the MTP-16 self-check, as the
six other tuples (bound `940e2541`) already do on 1.8.301.

The digest moved from `c0679667` to `22a98d4c` in PR 2538 only
(`ConversationCache.swift` retention cap, `ModelRuntime.swift` and
`NativeMTP.swift` speed-only self-check re-measure); PR 2544 touched no
decode-path file. Neither changes how a tuple drafts, verifies or commits
tokens, so the qualification evidence in this directory still applies.
