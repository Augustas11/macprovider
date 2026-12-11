# Catalog monthly intake release runbook (SPEC-023 §16, BYOM v0.2 slice 5)

> **Release cutting moved to MalibuAI/malibu-core.** Steps 3 to 5 (writing
> `intake-decision.json` and cutting the release) now run in malibu-core,
> which owns the signed autotune catalog; start from its
> [catalog release decision tree](https://github.com/MalibuAI/malibu-core/blob/main/docs/runbooks/catalog-release-decision-tree.md).
> This repo only carries a byte-identical copy of a malibu-core catalog commit,
> enforced by CI job `catalog matches malibu-core`. The buyer-UX conformance
> section (2a) is kept here because `scripts/ops/catalog-activate.sh` links to it.

This is the §16.5 cadence runbook: once a month, evaluate the three intake
signals, decide which keys enter `listed` or go straight to
`recommendable` (and which `listed` keys are promoted), write the §16.8 `intake-decision.json`, and cut the release with
`scripts/catalog-release.py`. Nothing here ranks or promotes automatically:
every signal is a floor test, and the operator takes every decision.

Sources of truth: SPEC-023 v0.10.4 §16 (rule), SPEC-017 v0.2.1 §5.2b
(buyer demand + fleet RAM), SPEC-047 v0.1.6 (provider supply). Companion:
`docs/runbooks/catalog-artifact-feed-release.md` for the release mechanics
this runbook feeds into.

## Preconditions (check every month, before touching signals)

- The coordinator serves SPEC-017 v0.2.1 (`/v1/stats/intake` answers a
  listed partner key) and SPEC-047 v0.1.6 (`/admin/model-admission/intake`
  answers an operator credential). Both are on the coordinator's public
  and admin ports respectively; the stats mount is behind nginx on
  `stats.malibu.tech`.
- `stats.intake.policy_salt` is set (an operator secret, `env:NAME`; intake is
  enabled exactly when it is configured), `stats.intake.reader_partner_key_ids` lists
  the partner key you will read with (it is refused otherwise), and
  `stats.intake.excluded_accounts` lists EVERY keep-warm, canary,
  synthetic-load, and acceptance-harness buyer account. A missing exclusion
  makes internal traffic look like buyer demand; add it. **Intake
  reconfiguration is restart-only:** the coordinator reads
  `stats.intake.*` (the salt, the excluded set, the knobs, the reader
  allowlist) once at startup, so a change takes effect only on a restart,
  which closes the open aggregator window (`aggregator_stopped`) and opens
  a fresh one — plan an excluded-set or knob change for a maintenance
  restart, and expect the buyer-demand signal to need a full 30-day epoch
  afterward.
- `coordinator.require_gateway_context: true`. Only gateway-authenticated
  accounts feed the buyer-demand aggregator (SPEC-017 §5.2b.2); with the
  gateway context off the signal stays empty by construction.
- The buyer-demand signal needs ONE uninterrupted 30-day aggregator epoch
  with unchanged parameters and eligibility policy. A coordinator restart,
  a parameter change, or an excluded-account change closes the epoch
  incomplete, and an incomplete window is never evidence
  (`incomplete_window`). If the coordinator was restarted inside the last
  30 days, expect `unmatched_model_request_count` to be absent this month;
  the other two terms still admit.
- A private intake audit store exists outside the repository:
  `$MACPROVIDER_INTAKE_AUDIT_DIR` (default `~/.config/macprovider/intake-audit/`,
  mode `0700`). The responses you read below are retained there, never
  committed: both endpoints are private, and the repository is public.

## 1. Read the signals (retain, never commit)

```bash
export MACPROVIDER_INTAKE_AUDIT_DIR="${MACPROVIDER_INTAKE_AUDIT_DIR:-$HOME/.config/macprovider/intake-audit}"
RELEASE_ID=published-2026-10-01-intake-v1        # the release id you will cut
DIR="$MACPROVIDER_INTAKE_AUDIT_DIR/$RELEASE_ID"; mkdir -p "$DIR"; chmod 700 "$MACPROVIDER_INTAKE_AUDIT_DIR" "$DIR"

# Buyer demand + fleet RAM (SPEC-017 §5.2b): partner key listed in reader_partner_key_ids.
curl -sS -H "Authorization: Bearer $INTAKE_PARTNER_KEY" -H "Accept-Encoding: identity" \
  https://stats.malibu.tech/v1/stats/intake -o "$DIR/stats-intake.json"

# Provider supply (SPEC-047 v0.1.6): per-actor operator credential, admin port.
curl -sS -H "Authorization: Bearer $OPERATOR_ACTOR_KEY" -H "Accept-Encoding: identity" \
  http://127.0.0.1:8443/admin/model-admission/intake -o "$DIR/model-admission-intake.json"

# Pool-proven pairs (SPEC-047-R012), only when this release uses the pool_proven
# clause. Retain it no more than 24 hours before the intake decision's generated_at.
curl -sS -H "Authorization: Bearer $OPERATOR_ACTOR_KEY" -H "Accept-Encoding: identity" \
  http://127.0.0.1:8443/admin/model-admission/pool-proven -o "$DIR/model-admission-pool-proven.json"

sha256sum "$DIR"/*.json     # these digests go into intake-decision.json
chmod 0600 "$DIR"/*.json    # operator-private; the generator refuses a file readable by others
```

The `Accept-Encoding: identity` header is mandatory: the digest and the
retained file are the unmodified body octets, and a compressed response
would hash differently from what the generator re-parses. The store is
append-only — never edit or replace a retained file — and every file is
mode `0600` under a `0700` directory (SPEC-023 §16.8 rule 9). **Retention
lifecycle:** keep each release's files for at least 24 months after its
ledger row and for as long as a later release still lists the key it
admitted, and delete them no later than 36 months after the last release
that lists that key — the store holds private coordinator data and is not
kept indefinitely. Include the store in the operator's encrypted backup;
a lost file breaks reconstructibility for that release and MUST be
recorded in the next release's notes.

Retain only the files the decision cites: the generator refuses an uncited
retained file. A `503 pool_proven_unavailable` means the pool-proven clause
cannot be used this release.

A `503 stats_stale` or `503 intake_unavailable` means the source is not
usable this month: record that signal as `null` with
`*_absent_reason: "source_unavailable"` and a `null` digest, and do NOT
retry with an older copy.

The demand-rank source is the release-bound signed `demand-rank.json`
itself; its digest is `sha256(phase3-binary/catalog/autotune/demand-rank.json)`.

## 2. Evaluate the §16.3 rule per candidate key

For each key you consider admitting to `listed`:

1. **P1–P4** (§16.1): a `verified` artifact in `autotune-artifacts-source.json`
   with an immutable `source_ref`; the current CLI loads it through an
   allowed runtime source; licence recorded; the normalized key collides
   with nothing (the generator checks shadowing and global hash uniqueness).
2. **Demand or supply** — at least one, evaluated on the retained bytes:
   - `demand_rank`: `demand-rank.json` `rows.<key>.rank` non-null and
     `<= INTAKE_DEMAND_RANK_MAX` (100).
   - `provider_offer`: the `model-admission-intake.json` row for the key
     has `suppressed: false` and `distinct_provider_offer_count >= INTAKE_OFFER_FLOOR` (3).
     A `suppressed: true` row satisfies nothing, and in the public manifest
     it is recorded exactly like no row: `null`, `suppressed: false`,
     `no_observations` (the manifest never says "one or two providers").
   - `buyer_request`: in `stats-intake.json`, take the window with the
     LATEST `window_start` whose `window_end` is within 31 days of your
     `as_of` (every served window is a complete 30-day epoch; at most
     three are served). The key's bucket
     `lower_bound >= INTAKE_BUYER_REQUEST_FLOOR` (250). No qualifying window
     → `incomplete_window`; no bucket for the key → `no_observations`.
     `spec017_amendment_not_landed` is no longer a valid reason: the
     amendment is recorded in `CONFORMANCE.json` (SPEC-017 ≥ 0.2.1) and the
     generator refuses it — an unreadable endpoint is `source_unavailable`.
   - `pool_proven` (SPEC-023 §16.9, needs `macprovider.intake-decision.v2`
     and `thresholds.intake_pool_paid_request_floor`, default 100): the
     key's verified artifact pair has an unsuppressed row in
     `model-admission-pool-proven.json` with `paid_request_count` at or above
     that floor, `distinct_provider_count >= INTAKE_OFFER_FLOOR`, a non-null
     `license_id` you have reviewed, and a non-null `probe_evidence_digest`.
     Do not write the value by hand; print it and paste it as the decision's
     `pool_proven_evidence`:
     `python3 scripts/catalog-release.py intake-pool-proven-value --release-id "$RELEASE_ID" --model-key <key>`
     (add `--artifact-hash` when several verified artifacts of the key have
     rows). Every non-pool decision in a v2 file carries
     `"pool_proven_evidence": null`. Listing keeps the pool bindings; only a
     later promotion to `recommendable` moves the pair to catalog pricing.
   - `coldstart_slot`: at most `INTAKE_COLDSTART_SLOTS` (1) per release,
     only when `tier_target` is under-covered, and only with a fit term.
3. **Fit** — at least one:
   - `fleet_fit`: from `fleet_ram.classes`, sum `provider_count` over
     unsuppressed classes with `ram_gb_floor - 4 >= artifact.min_ram_gb`,
     divide by `provider_total`, take the max over the key's verified
     artifacts, record as `fleet_fit_fraction_ppm = floor(fraction × 1e6)`
     floored to the 50 000 ppm grid (5% steps: 583 333 → 550 000, so the
     public manifest never reproduces the exact fleet ratio); needs
     `>= INTAKE_FLEET_FIT_MIN_PCT` (25%) → `>= 250000` ppm. The histogram is
     frozen for a 30-day period (SPEC-017 §5.2b.6), so two reads inside one
     period return identical `fleet_ram` bytes.
   - `tier_target`: the key's best-fitting verified artifact satisfies
     `min_ram_gb + 4 <= <tier GB>`.

**New model: price, list and promote in one cut (default, SPEC-023
v0.22.61).** This applies to a key absent from the previous release or
`candidate` in it. A key `blocked` in the previous release is excluded: it
takes `admit_listed` first, and the generator refuses `admit_recommendable`
for it. A `listed` row cannot serve buyers (the provider refuses to
start a non-recommendable row), so listing a new model first and promoting
it a month later collects no evidence. For a new model, do all of it in one
release: add its rate row (price), add the candidate row as
`recommendable`, and write ONE `admit_recommendable` decision. That entry
carries everything an `admit_listed` entry carries (signals, clauses,
`coldstart_slot_used`, windows, `pool_proven_evidence` in v2,
`listed_since: null`) AND the `promotion` object below, with
`operator_decision: "promoted"`. The generator validates both halves;
missing either fails closed. Use `admit_listed` only when you want the key
discoverable but not yet sold.

For a promotion of a key that is already `listed` (`listed` →
`recommendable`): write a `promote_recommendable` entry with `listed_since`
(when it entered `listed`, not after `as_of`); there is no minimum listed
duration (SPEC-023 v0.22.25).

Every promotion (`promote_recommendable` or `admit_recommendable`) needs:
the key's `rate_class` exactly
as declared on its artifact-feed model entry, resolving to a published
rate row; `recommendable: true` in `demand-rank.json`;
bench provenance other than `omlx_seeded`; and your explicit admission
reference (release-notes anchor or ticket id, no identity).

### 2a. Buyer-UX conformance (every promotion, SPEC-023 v0.22.34 §16.11)

The suite runs through the gateway, so it needs the model served there. Which
case applies depends on whether the key already has a record. "Promotion"
here covers both `promote_recommendable` and the one-release
`admit_recommendable` entry:

- **The key has a record** (it was promoted before, or a provider already
  serves it through the gateway): re-run it before you write the
  `promote_recommendable` or `admit_recommendable` entry and commit the record with the release, as
  below. A record that fails blocks the promotion.
- **First promotion, no record yet** (a `listed` row cannot serve gateway
  traffic, so no gateway record can exist): promote with the record owed
  (§16.11 rule 4), then run the suite after the release is live. See
  "Conformance owed" below.

For a key that has a record, run the conformance suite against the model as
the gateway serves it, and commit the record with the release:

```bash
python3 scripts/buyer_ux_conformance.py run \
  --key-file ~/.config/macprovider/buyer-api-key \
  --model <served model id as /v1/models lists it> \
  --catalog-key <catalog key>
python3 scripts/buyer_ux_conformance.py check \
  --catalog-key <catalog key> --model-id <served model id>
```

`run` writes `phase3-binary/catalog/autotune/buyer-ux-conformance.json` and
exits non-zero if any check failed. Retryable gateway errors (429/502/503/504,
`error.retryable`) are retried (`--attempts`, `--retry-budget`); a check still
retryable is inconclusive and `run` exits 3 without writing. Model-behaviour
checks take `--samples` (default 3) requests and pass only if every sample
passes; each check records `samples`, `passed` and the distinct `failures`. The release generator refuses the
promotion unless the record passes for every capability the model advertises.
The coordinator reads the same file (`routing.buyer_ux_conformance_path`) and
stops publishing a capability that failed, so a partial pass still lists the
model, just without the failed capability. Re-run after a CLI release that
changes the model's serving path.

Once the record is on `origin/main`, put it in force on Pearl with the
catalog entry point. No re-signed release is needed for a record-only change:

```bash
scripts/ops/catalog-activate.sh status   # step buyer_ux_conformance
MACPROVIDER_OPS_OWNER=<session> scripts/ops/catalog-activate.sh next --run
```

The step installs the file at `/opt/macprovider/buyer-ux-conformance.json`,
adds `routing.buyer_ux_conformance_path` to `coordinator.yaml` in place under
both Pearl locks, and sends one SIGHUP. It is done when `/healthz`
`buyer_ux_conformance_sha256` equals the committed file's SHA-256. A
coordinator runtime that predates the SIGHUP reload gets one restart instead,
about 5-40 seconds of coordinator downtime, and `next` prints that downtime
first. On failure the step restores `coordinator.yaml` and the record file,
then applies them again the same way.

#### Conformance owed (first promotion, §16.11 rule 4)

1. In the `promote_recommendable` or `admit_recommendable` entry's
   `promotion` object, add
   `"conformance_owed": true`.
2. In `buyer-ux-conformance.json`, add a top-level `owed` entry for the key:

   ```json
   "owed": {"<catalog key>": {"model": "<served model id>", "release_id": "<the release you are cutting>"}}
   ```

   The generator refuses the promotion without it, refuses a `model` that is
   not the candidate row's served model id or a `release_id` that is not the
   release being cut, and refuses the marker when the key already has a
   record that fails.
3. Deploy in this order. The coordinator advertises the base capability set
   only for an owed model (no tools, `tool_choice`, reasoning or
   `response_format`), and only a runtime that has this rule applies it.
   `catalog-activate.sh` step `buyer_ux_conformance` blocks, and names
   `scripts/ops/pearl-runtime.sh status`, while the running coordinator
   ignores owed entries. So release the coordinator runtime first, then let
   `catalog-activate.sh next --run` install the record file (step
   `buyer_ux_conformance`) before it activates the release (step
   `catalog_activation`).
4. After the release is live, step `buyer_ux_conformance_owed` stays open.
   While a provider serves the model through the gateway, run the suite and
   check the owed state:

   ```bash
   python3 scripts/buyer_ux_conformance.py run \
     --key-file ~/.config/macprovider/buyer-api-key \
     --model <served model id> --catalog-key <catalog key>
   python3 scripts/buyer_ux_conformance.py owed-status   # state: settled
   ```

   For `deepseek/deepseek-v4-flash` the Studio is the only provider that
   fits it, so the step is a journaled Studio window instead
   (`qwen-opencode-e2e.sh _catalog-dsv4-conformance`, run by
   `catalog-activate.sh next --run` when `QWEN_E2E_*`, `DSV4_IMPORT_DIR` and
   `GATEWAY_URL` are set). The window switches the Studio from GLM-5.3-Flash
   to DeepSeek and back:
   - it imports the lab snapshot with `models import --from "$DSV4_IMPORT_DIR"`,
     so nothing is downloaded;
   - it adopts DeepSeek through `autotune --recommend --check-only
     --installed-only --candidate-models deepseek/deepseek-v4-flash` and
     `models adopt-recommendation`;
   - it pins one owner slot at 32768 context, with continuous batching and
     native MTP off;
   - it runs the suite into `$OPS_STATE_DIR/catalog-owed-conformance/`;
   - it sends one tagged buyer request for evidence (e) and prints the
     `next --done buyer_serving_e2e` command to record after you check its
     request log and settlement rows on Pearl;
   - if `DSV4_WINDOW_HOLD_FILE` (an absolute local path) exists at that point,
     it keeps DeepSeek serving until you remove the file, at most
     `DSV4_WINDOW_HOLD_MAX_MINUTES` (default 30, at most 60; the cap also holds if
     the clock steps back). The file must sit in a real (non-symlink) directory
     you or root own with no group or other write at every level, or no hold
     starts. While it holds,
     `$DSV4_WINDOW_HOLD_FILE.holding` exists, so a separate client can wait
     for it and send its own sequential prompts through the gateway without
     overlapping the suite;
   - it restores GLM with continuous batching on and native MTP eligible.

   An interrupted window is restored first by step `dsv4_restore`; a
   configured journal that cannot be read blocks every catalog step. GLM's
   journal is finished only once continuous batching and native MTP are back.
5. Commit the record file to `origin/main`. This is a records-only change
   with no re-signed release. The owed entry may stay; the record decides.
   Then `catalog-activate.sh next --run` installs it (step
   `buyer_ux_conformance`), and step `buyer_ux_conformance_owed` is done.

A record that fails cannot land while the promoting release's
`intake-decision.json` is current, because `catalog-release.py verify` re-runs
the gate. Fix the serving path and run the suite again, or cut a release that
moves the key back to `listed`. Until then the model keeps the base set.

### 2b. MiniMax M3.1-Flash post-cut checks (#2189)

Run these once the promoted CLI cut and the catalog activation list
`minimaxai/minimax-m3.1-flash` and a 256 GB provider serves it through the
gateway. #2189 closes when both checks pass. The served id is
`mlx-community/MiniMax-M3.1-Flash-oQ3e-mtp`. The gateway alias
`minimax/minimax-m3.1-flash` resolves to the same row, but conformance
records are indexed by the served id.

**Serving behaviour (SPEC-018 v0.3.18). Read it before running anything.**
The served template (byte-identical to `MiniMaxAI/MiniMax-M3.1-Flash`) uses
its own markers. Providers on the CLI cut that carries the #2189 parser fixes
handle them; an older provider does not, so check the provider's CLI version
first.

- Reasoning: the model thinks adaptively. A reply that opens with
  `<mm:think>` has the text up to `</mm:think>` split into
  `reasoning_content`, streamed or not. A reply that opens with
  `</mm:think>`, or has no tag, is all answer. The suite's leak check,
  `_leaks_reasoning` in `scripts/buyer_ux_conformance.py`, now fails a reply
  whose content carries `<mm:think>` or `</mm:think>`. The coordinator does
  not list MiniMax as a reasoning family, so `reasoning` is not advertised.
- Tools: the `minimax` grammar parses `]<]minimax[>[<tool_call>` wrappers of
  `<invoke name=…>` calls in the provider (`ToolCallGrammar.family`,
  `ToolCallParser`), the coordinator (`toolGrammarFamily`) and the suite. The
  coordinator advertises and routes tools only from a provider that declares
  the exact loaded model with `required` and `named` modes, as for LFM. A
  provider without the family declares only `auto` and `none`, and the
  coordinator answers tool requests for it with `tools_unsupported_for_model`.

While the release's conformance record is owed (§2a), the coordinator
advertises the base set only: no tools, `tool_choice`, reasoning or
`response_format`. Once the suite passes and the record is installed, the
expected set is tools with `tool_choice`, `response_format`, `messages` and
`responses`, without reasoning.

**Preflight (one request, before the suite).** It checks the id is listed,
the request is served and what the reply carries:

```bash
KEY=~/.config/macprovider/buyer-api-key
M=mlx-community/MiniMax-M3.1-Flash-oQ3e-mtp
curl -sS -K <(printf 'header = "Authorization: Bearer %s"\n' "$(cat $KEY)") \
  https://api.malibu.tech/v1/models | python3 -c 'import json,sys; print([m["id"] for m in json.load(sys.stdin)["data"] if "minimax" in m["id"].lower()])'
curl -sS -K <(printf 'header = "Authorization: Bearer %s"\n' "$(cat $KEY)") \
  -H 'Content-Type: application/json' https://api.malibu.tech/v1/chat/completions \
  -d "{\"model\":\"$M\",\"temperature\":1.0,\"top_p\":0.95,\"reasoning_effort\":\"high\",\"max_tokens\":2048,\"messages\":[{\"role\":\"user\",\"content\":\"What is 17*23? Answer with the number.\"}]}" \
  | python3 -c 'import json,sys; r=json.load(sys.stdin); m=r["choices"][0]["message"]; c=m.get("content") or ""; print({"model":r.get("model"),"finish":r["choices"][0]["finish_reason"],"mm_think_in_content":"mm:think>" in c,"reasoning_content_chars":len(m.get("reasoning_content") or ""),"usage":r.get("usage")})'
```

Pass: the id is listed; `finish` is `stop`; `mm_think_in_content` is false;
the answer is 391. If `mm_think_in_content` is true, the serving provider
predates the reasoning split above. Move it to the CLI cut that carries the
fix before the suite and the quality run. Neither can pass on leaking output.

**Check 1: #2107 buyer-API conformance.** This is the §2a suite against the
served id (`run` exits 0 = all checks pass, 1 = a check failed, 3 =
inconclusive, no record written):

```bash
python3 scripts/buyer_ux_conformance.py run \
  --key-file ~/.config/macprovider/buyer-api-key \
  --model mlx-community/MiniMax-M3.1-Flash-oQ3e-mtp \
  --catalog-key minimaxai/minimax-m3.1-flash
python3 scripts/buyer_ux_conformance.py check \
  --catalog-key minimaxai/minimax-m3.1-flash \
  --model-id mlx-community/MiniMax-M3.1-Flash-oQ3e-mtp
```

If the key was promoted with `conformance_owed`, also run
`python3 scripts/buyer_ux_conformance.py owed-status` (state `settled`). Commit
the record to `origin/main`, then follow §2a: `catalog-activate.sh status` and
`next --run` (step `buyer_ux_conformance`).

**Check 2: quality against MiniMax's published results.** The vendor table
covers the official weights only (the card says third-party quantizations may
differ). It gives the M3.1-Flash column below. Its recommended sampling is
`temperature=1.0`, `top_p=0.95`, and `reasoning_effort` takes `low`, `medium`,
`high`, `xhigh` or `max`. The card does not say which effort, token budget or
sample count produced each score.

| Benchmark | Vendor | Setting the card names | Runnable here |
|---|---|---|---|
| HLE (without tools) | 43.4 | text-only subset, 2,158 questions | candidate, see below |
| Terminal Bench 4.0 | 38.1 | Codex 0.149.1 | no: needs tools |
| DeepSWE v1.1 | 73.7 | mini-SWE-agent 2.4.5, 512K | no: tools, 512K context |
| BankerToolBench | 76.2 | OpenCode 1.17.18, MiniMax-M2.7 judge | no: tools, vendor judge |
| PostTrain / NL2Repo / SWE Refactor / CyberGym | 39.3 / 61.2 / 23.0 / 82.2 | Claude Code, 200K–1M | no: tools, context |
| Automation-Bench, LOCA-Bench 256K, Agents' Last Exam, OSWorld 2.0 | 62.8 / 60.3 / 29.6 / 61.7 | official harnesses | no: tools, context or computer use |
| BabyVision, CharXiv RQ, GDP.pdf AA | 91.0 / 82.5 / 20.8 | vision or third-party score | no: the row serves text only |

HLE text-only is the only published score that needs no tools, no vision and
no long context. Pass bar: **42.4** (43.4 minus 1.0 absolute point).
Tolerance source: no earlier catalog gate ran against vendor-published results
(GLM-5.3-Flash and DeepSeek-V4-Flash went live on parity and serving
gates; LFM2.5 used the repo's own coding workload). The only codified
task-score tolerance is SPEC-048's MXFP8 quality bound: a preregistered task
score may drop by at most one absolute percentage point. At n = 2,158 and
p ≈ 0.43, one standard error is about 1.07 points, so this bar sits inside
sampling noise for a single pass.

Run settings: the gateway path above, `temperature=1.0` and `top_p=0.95`,
no tools, and the served template unchanged (no system-prompt or prefill edits).
Use the same `reasoning_effort` on every question; the effort is unpublished,
so record the value used next to the score.

**Missing tooling for check 2.** The repo has no eval harness for any vendor
benchmark: `scripts/` has no HLE runner, dataset loader or judge client. The
only quality workload is `scripts/revenue_benchmark/coding_agent_workload_v1.json`
(not a vendor benchmark). Running HLE needs all three:

1. the gated `cais/hle` dataset, accepted on Hugging Face by the operator;
2. a runner that sends each text-only question through the gateway with the
   settings above and stores the raw replies;
3. a judge to score free-form answers. HLE's official scorer uses an OpenAI
   judge model, and the card does not name the judge MiniMax used.

None of these exist in the repo. Adding them means new dependencies or a new
tool, which needs the operator's approval (AGENTS.md "Setup And Build").
Until then, check 2 cannot run.

## 3. Write `intake-decision.json`

`phase3-binary/catalog/autotune/intake-decision.json`, schema
`macprovider.intake-decision.v1`, closed at every level (SPEC-023 §16.8).
One `decisions` entry per key admitted or promoted, none for any other key
(`admit_listed` absent → `listed`; `admit_recommendable` absent or
`candidate` → `recommendable`, the default for a new model; `promote_recommendable`
`listed` → `recommendable`);
`thresholds` carries every §16.4 knob at the value in force
(`INTAKE_K_ANONYMITY_MIN` is fixed at 3); per-signal windows and digests
exactly as read from the retained bytes; `observation_window_start/end` =
the envelope of the non-null signal windows (null when only `demand_rank`
and `tier_target` decided). The generator re-derives every recorded value
from the audit store and fails closed on any disagreement, so copy values,
never type them from memory.

## 4. Cut the release

```bash
python3 scripts/catalog-release.py generate \
  --previous-release-dir <previous artifact-bound release dir> \
  --intake-audit-dir "$MACPROVIDER_INTAKE_AUDIT_DIR"
```

The ledger row records `intake_decision_sha256`; the manifest is committed
with the release; the audit store stays private. Then follow
`docs/runbooks/catalog-artifact-feed-release.md` (sign every feed with the
same static-feed key, verify, tag, deploy). A release that admits or
promotes nothing needs no manifest and records `null`.

## 5. Out-of-band releases

Only `blocked` transitions may ship off-cadence (§16.5): withdrawing a row
needs no signal, no manifest entry, and no threshold. Never add, promote,
re-class, or re-price out of band. A reviewed correction of a wrong rate-card
row is not an intake re-price: it ships through the catalog-content lane's
pricing path (`catalog-release-decision-tree.md` §Pricing corrections,
SPEC-023-R019).

## Failure modes the generator refuses

- A manifest whose digest does not equal the retained file's SHA-256, a
  retained file the manifest does not cite, or a missing audit store when
  any coordinator signal was read.
- `INTAKE_K_ANONYMITY_MIN` other than 3, or a source whose `k_anonymity_min`
  differs from it; `thresholds` that differ from the selected window's
  `parameters`.
- A suppressed signal named as `admission_clause`; a `buyer_request` clause
  from an open, incomplete, or non-latest window; a signal window ending
  more than 31 days before `as_of`; an absent signal without its reason, or
  a reason on a present signal.
- More `coldstart_slot_used` entries than `INTAKE_COLDSTART_SLOTS`; an
  action that does not match the key's tier move (`promote_recommendable`
  for a new key, `admit_recommendable` for an already-listed key); an
  `admit_recommendable` entry missing its admission fields or its
  `promotion` object, or for a key `blocked` in the previous release; a promotion without a
  resolving rate row, or from an `omlx_seeded` row; a manifest still
  carrying the removed `INTAKE_MIN_LISTED_DAYS` or `listed_days_elapsed`.
- Any provider id, pseudonym, hardware fingerprint, buyer account, API key,
  IP, raw principal identifier, or principal token in any field.
