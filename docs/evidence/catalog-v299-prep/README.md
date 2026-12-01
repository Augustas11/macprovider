# Catalog v299: GLM sampled native MTP and no GLM slot ceiling

**What ships (signed `published-2026-11-30-glm53-sampled-uncapped-v299`, on top of
`published-2026-11-30-openrouter-reprice`).** GLM-5.3-Flash and its uncensored
variant are back on `native_mtp_sampled_text_v1` (section 1). Both GLM CB entries
lose their signed `max_served_slots` 4. The Studio self-check on CLI 1.8.304 had
measured gain 1.70 at 4 slots, 1.75 at 6 and 1.66 at 8, and granted 8
(`../inkling2-ac26-1.8.304-2026-12-01/self-check-glm.txt`). The rate card, demand
weights, held entries and the `coordinator.yaml` rate block are byte-identical
to the reprice; only the release stamp moves. Signed with
`fill-and-sign.sh --glm-only`.

**What waits for the AC-26 fix.** The two Inkling CB entries with
`cached_turns_accepted: true` (section 2) are not in this release. AC-26 leg (a)
failed on CLI 1.8.304: the warm turn hits the conversation cache, then fails CB
admission with `503 continuous_batching_admission_failed`
(`../inkling2-ac26-1.8.304-2026-12-01/`). No Inkling CB entry existed to uncap,
so none changes. Inkling CB still runs on the granted on-device self-check (6
slots, gain 1.82 on the Studio). After a provider fix and a new CLI, rerun AC-26
and sign the entries with `fill-and-sign.sh <ac26-id> <metallib>`.

**No native-MTP tuples for the 1.8.304 decode path.** The digest is
provenance only (SPEC-048 0.1.81). A 1.8.304 provider admits by model, logs
`decode_path=provenance_differs` and runs the MTP-16 self-check. The live GLM
on the Studio does exactly that. A second entry per model that differs only in
digest fails the sidecar's uniqueness rule.

## Original prep notes

### Inputs: GLM sampled native MTP and Inkling CB with cached turns

Prepared for the signed catalog release after
`published-2026-11-30-inkling2-native-mtp-v298`. Nothing here is signed.
Related: #2530 (items 2.5 and Inkling CB), #2144.

**Re-cut on top of the 2026-11-30 reprice.** The operator-approved OpenRouter
market reprice, catalog release `published-2026-11-30-openrouter-reprice`
(branch `ops/openrouter-pricing-refresh`, cut on v298), activates before this
release. v299 must therefore be re-cut on top of it, with that release as the
previous release: rebase onto the merged reprice and keep its
`rate-card-source.json`, rate rows, demand weights, held entries and
`coordinator.yaml` rate block unchanged. Run `generate` and
`scripts/resign-autotune-static.sh` with `--previous-release-dir` /
`AUTOTUNE_PREVIOUS_RELEASE_DIR` pointing at the signed reprice release, not
v298. A v299 signed against v298 would silently revert every repriced row.

## 1. GLM-5.3-Flash back to `native_mtp_sampled_text_v1`

**What reverted it.** `published-2026-10-29-glm53-sampled-native-mtp-v277`
(CLI 1.8.277) was published through the native-binding assembly exception
(`scripts/native_mtp_binding_bundle.py`, phase `expanded_glm_sampled`). That
path derives the sidecar inside the bundle and never commits it: the committed
`native-mtp-admission-tuple.json` kept `native_mtp_greedy_text_v1` for GLM in
every commit (`git log -S native_mtp_sampled_text_v1` on the admission files
never touches a GLM row). Only the ledger row reached main (1389dfb88, #2204).
The next committed release, `published-2026-11-01-glm53-flash-abliterated-cb-mtp-v277`
(36dcf5a5a, #2206), was signed from the committed greedy tuple, and every
release since carried greedy. Nobody decided it; it was not restored after the
bundle path.

**Decode-path lines changed since the v277 sampled source** (`11c41077`,
mlx-swift-lm `36d24585` to `e9146798`), sampled path only:

- mlx-swift-lm `MTPSpeculativeTokenIterator.swift`: the per-position
  target-sample loop moved into the non-argmax branch, with log-probability
  recording (`ec4c966` #724, `6e3fe5d` #774). Same order of operations: sample
  target, `didSample`, compare with the draft, correction on mismatch, bonus
  only when all drafts are accepted. Token output is unchanged.
- mlx-swift-lm `draftSampler` (`0de8927` #412): suppress-token masking on
  drafts only. Acceptance is still target-token equality.
- Provider `NativeMTP.swift`: `cappingPromptTokens` carries `supportsSampling`
  through (#2496). `ContinuousBatchRowSampler.swift` is unchanged.

None changes how a sampled row drafts, verifies or commits tokens. The same
iterator already serves the four sampled-signed Qwen/DaisyRose tuples on
these binaries. The v277 evidence in #2144 still applies: signed R015 1-row
+19.3–22.4%, acceptance 0.77–0.81, 0 parity mismatches, R005 200/200, and live
gateway probes on sampled, tool and history requests.

**Scope note.** v277 sampled was measured at `max_prompt_tokens` 4096. The
tuple is now 32768 (#2225, qualified greedy at 32K). Only the profile changes;
the 32K bound stays. Sampled verification is exact target-sample matching, so
long prompts cannot change output, and the on-device self-check (#2496) lowers
the prompt ceiling on any Mac where long prompts miss the speed bar. Dropping to
4096 would move greedy 4K–32K traffic off native MTP.

The uncensored row is a `native-mtp-variants` copy of `zai-org/glm-5.3-flash`.
The script edits both rows and re-expands the variants.

## 2. Inkling 2 Mini CB entries with cached turns

`inkling-cb-entries.template.json` holds the M3 Ultra 256 GB and M5 32 GB
entries from `../inkling2-mtp-cb-2026-11-29/production-inputs/`, changed to
`cached_turns_accepted: true` and `backend_family: inkling2_loop`, with
provider CLI 1.8.304 provenance. Placeholders:

- `FILL_AC26_EVIDENCE_ID`: the AC-26 leg (a) proof on CLI 1.8.304. It must
  contain an `ac26` token.
- `FILL_METALLIB_SHA256_CLI_1_8_304`: `metallib_sha256` from
  `macprovider-cli models native-mtp-identity --skip-artifact-hash --json` on
  1.8.304.
- `DERIVED_*`: filled by the script. Binary SHA-256 and CDHash come from the
  signed v1.8.304 `pearl-release.json`; `studio_campaign_sha256` is the
  SHA-256 of the evidence id.

The native-MTP release input stays bound to 1.8.301. Identity is provenance
only (SPEC-048 0.1.81).

## Fill and sign

After v298 is merged and live, 1.8.304 is published, and AC-26 has passed on
1.8.304, rebase this branch on `origin/main` and run:

```bash
docs/evidence/catalog-v299-prep/fill-and-sign.sh <ac26-evidence-id> <1.8.304-metallib-sha256>
```

The script does the following:

1. Checks both inputs.
2. Verifies `pearl-release.json` for 1.8.304.
3. Writes the two Inkling entries into `continuous-batching-policy-source.json`
   and sets the GLM profile in `native-mtp-admission-tuple.json`.
4. Runs `catalog-release.py native-mtp-variants` and `restamp`. The default
   release ID is `published-<date>-glm53-sampled-inkling-cb-v299`.
5. Runs `scripts/resign-autotune-static.sh` with `streamvc-autotune-static-v4`
   against the signed v298 release.
6. Runs `verify --previous-release-dir` and the two admission/rehearsal test
   modules.

Then commit, open the PR, and go live through `scripts/ops/catalog-activate.sh`
(`status`, `next`, `next --run`).

A dry run on this branch filled the template with dummy values and ran
`native-mtp-variants`, `restamp` and an unsigned `generate`. It passed: both
Inkling CB entries came out with `cached_turns_accepted: true`, and both GLM
sidecar entries came out sampled.

## Inkling slot ceiling (M3 Ultra)

The M3 Ultra Inkling entry carries no `max_served_slots`. The signed 2 came
only from the rows measured so far, not from a measured loss above 2. The
on-device CB self-check still decides the served count: it plans rows up to
the paged-KV memory fit and grants a count only after the exactness probe and
a net throughput gain at that width (`ContinuousBatchingSelfCheck`). The
1.8.304 canary's self-check result on the Studio is the measured row count and
gain; record it from `/v1/status` with the AC-26 evidence. The 32 GB M5 entry
keeps 2, which is its memory fit. The GLM-5.3-Flash and uncensored entries
lose their signed 4 the same way (`fill-and-sign.sh`).
