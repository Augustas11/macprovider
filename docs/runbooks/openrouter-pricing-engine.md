# OpenRouter pricing proposal engine

## Safety boundary

This is a non-money-path operator tool. It writes only snapshots and proposals
to the `--output-dir` selected by the operator. It cannot apply a proposal and
does not modify `phase3-binary/catalog/autotune/rate-card.json`. Component 3
owns rate-card guardrails, review, and applying any accepted proposal.

## Commands

```bash
python3 scripts/openrouter_pricing_engine.py fetch \
  --output-dir /var/tmp/openrouter-pricing \
  --top-n 50 --demand-window-days 30 --retries 3 \
  --timeout-seconds 20 --generation-timeout-seconds 900

python3 scripts/openrouter_pricing_engine.py compute \
  --snapshot /var/tmp/openrouter-pricing/openrouter-pricing-snapshot-<timestamp>.json \
  --policy scripts/openrouter_pricing_policy.json \
  --rate-card phase3-binary/catalog/autotune/rate-card.json \
  --output-dir /var/tmp/openrouter-pricing
```

The commands are noninteractive and have useful exit codes, so an operator can
schedule `fetch` and then `compute` externally. Do not schedule an apply step:
there is intentionally no apply mode in this tool.

`propose` is the yield-first catalog selector. It also never applies:

```bash
python3 scripts/openrouter_pricing_engine.py propose \
  --policy scripts/openrouter_pricing_policy.json \
  --candidates scripts/openrouter_catalog_seed_candidates.json \
  --output-dir /var/tmp/openrouter-pricing \
  --max-candidates 32
```

The artifact is `openrouter-catalog-proposal-*.json` with
`status: "proposal_only_never_applied"`. Every recommendable promotion still
requires an explicit SPEC-023 §16 operator decision. Do not pipe this file into
`catalog-release generate`.

## Scheduled health and propose (CI)

Set the GitHub Actions secret (once; never print the value):

```bash
gh secret set OPENROUTER_API_KEY
```

- `.github/workflows/openrouter-fetch-health-alarm.yml` — every 6 hours, probes
  `https://openrouter.ai/api/v1/key` and validates the retained
  `openrouter-catalog-proposal` Actions artifact from the latest successful
  `main` proposer run. It fails on HTTP 401/403, missing/empty/invalid output,
  an obsolete policy version, or output older than 48 hours
  (`scripts/check-openrouter-fetch-health.py`). An unmerged review PR does not
  make a successful scan stale; a feature-branch scan does not clear the alarm.
- `.github/workflows/openrouter-catalog-propose.yml` — daily 17:00 UTC, runs
  `propose` over the seed candidate list and opens a docs-only review PR under
  `docs/research/openrouter-snapshots/` when the proposal digest is new. The
  job aborts if any catalog/billing path is dirty.

Pearl does not run this engine and must not receive the key.

## Refresh and archive operations

Run the workflow once per day after the UTC ranking window closes. Archive
successful outputs under `docs/research/openrouter-snapshots/`; its README
defines the durable artifact contract. Retain timestamped snapshots and
proposals such as `openrouter-pricing-snapshot-YYYY-MM-DDTHH-MM-SSZ-<digest16>.json`
and `openrouter-rate-card-proposal-YYYY-MM-DDTHH-MM-SSZ-<digest16>.json`. Preserve
each artifact's content digest and review notes; never hand-edit an artifact.

Treat artifacts older than 48 hours as stale for a pricing decision. A stale
artifact may be used for historical research, but must not be promoted or used
as the current market basis without a successful refresh. An unattended job may
run `fetch` and, only after a successful validated snapshot, `compute`; persist
stdout, stderr, and exit status separately. A failed-closed fetch stops the
chain, emits no snapshot, and must not be followed by compute against raw,
partial, or manually repaired data. There is no unattended apply step.

## Sources and normalization

The fetcher uses documented OpenRouter API endpoints:

- demand: `https://openrouter.ai/api/v1/datasets/rankings-daily`;
- catalog/schema cross-check: `https://openrouter.ai/api/v1/models`;
- per-provider endpoint prices and 30-minute activity:
  `https://openrouter.ai/api/v1/models/{model-id}/endpoints`.

The documented daily dataset contains each day's top 50 public models by total
token usage plus an aggregated `other` row. The fetcher requests a bounded
UTC window (30 days by default), discards `other`, aggregates `total_tokens` by
`model_permaslug`, and selects the requested cohort of up to 50 observed
models. It does not claim to construct a global top-100 ranking, nor does it
infer demand from catalog/pricing data. A changed schema, unavailable response,
or insufficient daily-ranking cohort fails closed and emits no snapshot.

## Authentication

Set `OPENROUTER_API_KEY` in the environment before running `fetch` to send the
documented `Authorization: Bearer <token>` header to OpenRouter. An environment
variable keeps the credential out of shell history, command-line process
arguments, snapshots, proposals, and error output. It is required: the
documented rankings, models, and endpoints APIs require bearer authentication.
A missing key or failed request publishes nothing.

Daily ranking records are aggregated by `model_permaslug`, sorted by total-token
volume, and reduced to the requested number of distinct models. Each selected
model must appear in the catalog and have a complete endpoints response. The
normalizer drops endpoints of the policy's `excluded_provider_names` (our own
listings), keeps active (`status == 0`) paid endpoints with at least
`min_endpoint_request_count_30m` 30-minute text requests, collapses them to one
quote per provider, and records the UNWEIGHTED lower median of prompt and of
completion (SPEC-023 §3.3.2 rule 4). The cheapest listing is never a price;
it only feeds the rule 5a advisory hold below.

Every policy-mapped model the cohort does not contain is fetched too
(SPEC-023 §3.3.2 rule 3, v0.22.55) when the `/models` catalog lists it, and is
normalised the same way. Its row has `identity_resolution:
"policy_mapped_outside_cohort"`, demand rank `null` and token volume `"0"`.
A mapped model with no liquid paid market is held by `compute` in `held` at
its exact current rate; every other model is priced. A mapped model outside the
cohort needs at least 3 distinct liquid providers to be repriced, whatever the
policy quorum; with fewer it is held (v0.22.57). A mapped model the
`/models` catalog does not list is recorded in
`source.fetch_metadata.mapped_models_not_listed` and held the same way (v0.22.56). A
snapshot that neither carries a mapped model as a row nor names it there fails
validation, so a model cannot drop out by being removed from the snapshot.

Decimal strings—not binary
floats—are used for stored money and all calculations, and money strings with
extreme exponents or more than 64 characters are rejected before arithmetic.

The current snapshot schema is version `7`. It is the version `5` shape below
plus `fetch_metadata.mapped_models_not_listed` (required, sorted, unique),
`fetch_metadata.skipped_free_ranked_models`, `pricing.liquidity_filter`
(the retained liquid cohort and median provenance), and
`pricing.listing_evidence` (every retained active non-own listing, liquid or
not, used only by the rule 5a advisory check). Version `5`:

```json
{
  "schema_version": 5,
  "snapshot_type": "openrouter-pricing",
  "fetched_at": "2026-08-05T12:00:00Z",
  "content_digest": "sha256:<normalized-content-hash>",
  "source": {
    "rankings_url": "...",
    "pricing_url_or_urls": ["..."],
    "observed_schema_version_or_fingerprint": "...",
    "generator_version": "openrouter-pricing-engine-v1",
    "fetch_metadata": {
      "successful_source_count": 52,
      "observed_model_count": 50,
      "requested_top_n": 50,
      "demand_window_days": 30,
      "ranking_window_start_date": "2026-07-06",
      "ranking_window_end_date": "2026-08-04",
      "demand_metric": "aggregated_daily_total_tokens"
    }
  },
  "rows": [
    {
      "source_model_id": "provider/model",
      "canonical_model_id": "macprovider-model-key-or-source-id",
      "mapping_status": "exact|alias|unmapped",
      "demand": {
        "source_model_id": "provider/model",
        "rank": 1,
        "total_token_volume": "123",
        "ranking_date": "...",
        "ranking_model_permaslug": "provider/model"
      },
      "pricing": {
        "input_per_token": "0.00000003",
        "completion_per_token": "0.00000013",
        "input_per_mtok": "0.03",
        "completion_per_mtok": "0.13",
        "currency": "USD",
        "benchmark_provider": "CoreWeave"
      },
      "pricing_status": "active_priced",
      "source_metadata": {
        "ranking_model_permaslug": "provider/model",
        "catalog_canonical_slug": "provider/model",
        "catalog_name": "Provider: Model",
        "identity_resolution": "catalog|catalog_paid_variant|endpoint_alias_fallback|endpoint_confirmed_catalog_candidate",
        "endpoint_set_confirmation": "not_required|confirmed_empty_second_fetch|recovered_nonempty_on_confirmation"
      }
    }
  ]
}
```

`content_digest` is the SHA-256 of canonical JSON for the normalized semantic
payload, excluding operational `fetched_at` and the digest field itself. It is
not a content-addressable storage requirement; it is provenance and replay
evidence. The source schema field is a SHA-256 fingerprint of the explicit
allowlists for the rankings, catalog, endpoint, and pricing objects.

If a dated ranking model is no longer present in the catalog, the engine may
use the endpoint response for that exact dated ID only when OpenRouter returns
a valid current model ID. The snapshot records this as
`endpoint_alias_fallback` and leaves catalog-only metadata `null`; it never
guesses an alias from the model name. If the dated permaslug instead maps to
multiple catalog candidates, the engine accepts the endpoint-returned ID only
when it exactly and uniquely identifies one of those candidates. The snapshot
records that case as `endpoint_confirmed_catalog_candidate`; an unmatched,
missing, or malformed identity fails closed.

A non-empty, schema-valid endpoint list with no active priced provider is
retained with `pricing_status: "no_active_priced_endpoint"` and a null pricing
value. A successful response with an exact resolved `data.id` and an explicitly
present empty `endpoints` array triggers one bounded confirmation request to
the same URL within the generation deadline. Two empty results are retained as
`pricing_status: "no_provider_endpoints"`, null pricing, and
`endpoint_set_confirmation: "confirmed_empty_second_fetch"`. If confirmation
returns providers, the second document is used and provenance records
`recovered_nonempty_on_confirmation`. Component 2 blocks the confirmed-empty
row and never derives a provider floor, undercut target, or proposed rate.

## Fail-closed behavior

The command emits no final snapshot if any required fetch, validation,
normalization, or coverage step fails. It rejects bounded-retry exhaustion for
429/5xx/transport errors, malformed JSON, changed required schemas, missing
keys, empty ranking/catalog results, unconfirmed or malformed endpoint sets,
blank or mismatched identities, invalid or negative pricing, duplicate
normalized identities, and missing endpoint data for a selected ranked model.
A fully prepared file is atomically renamed only after validation and digest
calculation.

The source envelopes and fields used by normalization have explicit allowlists.
An unexpected field, required-field change, or type change fails closed rather
than being ignored or guessed.

`--timeout-seconds` is a finite, 1-60 second socket and wall-clock deadline
for each request. `--generation-timeout-seconds` is a finite 1-3600 second
deadline for the full fetch, including endpoint calls and retry backoff. A
`Retry-After` value is parsed in either seconds or HTTP-date form and is never
shortened: if waiting would pass the generation deadline, the run fails closed.

## Policy and eligibility

`scripts/openrouter_pricing_policy.json` is explicit and reviewable. It holds
data that OpenRouter cannot safely establish: canonical mappings, verified
Apple-Silicon serving paths, license evidence, active parameter count, 4-bit
residency, and projected TPS. Unknown snapshot models remain visible as
`blocked`; they are never inferred into a Macprovider identity.

A recommendable key with no OpenRouter market goes in `class_priced_models`
(`{canonical_model_id, catalog_key, rate_class, reason}`) instead of `models`
(SPEC-023 §3.3.2 rule 3). Compute skips it; `catalog-release` requires its rate
row to equal its class rates. An entry may carry `operator_rates` (the three
credit rates): that operator-set price replaces the class rates. The uncensored
builds use it. To move one, change the entry and the `rate-card-source.json`
row together. A test requires every uncensored rate to be at least its base
model's, so a reprice that raises the base above it must raise it too.

A variant or exact alias of a mapped model with no market of its own goes in
`derived_rate_rows` (`{model_id, base_model_id, reason}`, SPEC-023 §3.3.2
rule 3, v0.22.56). It bills at its base's proposed rates: for example the
uncensored GLM and Sage S2.1 rows follow `zai-org/glm-5.3-flash`. A different
model in the same lane is not a variant: it stays mapped and is held while it
has no market (as `qwen/qwen3-8b` is). `catalog-release` requires the
published row to equal those rates. `models`, `class_priced_models` and the
recommendable `derived_rate_rows` must cover the recommendable catalog exactly,
with no key in two of them.

Candidates must be in a complete snapshot covering the mandatory documented
daily top-50 demand cohort (aggregated total tokens over the fetch window), have a
verified MLX/MLX-Swift/production GGUF-Metal path, and have a commercially
permitted license. Broad-fleet models require active parameters at or below
8B, 4-bit residency at or below 18 GB, and projected M-base TPS of at least 30. Coding-dense rows require a coding-specialist flag, residency at or below
45 GB, and projected M-Max TPS of at least 20.

The policy's target rules are from `RESEARCH_227_RATE_CARD_V3_PROMPT.md`:

- target = the rule-4 lower median of liquid OpenRouter prices (prompt and
  completion separately) less the configured 10–30% `undercut_fraction`
  (current snapshots; version `5` legacy snapshots used the cheapest active
  completion price);
- coding-dense target starts from the configured 10–30% premium over a
  general-purpose baseline, is capped to undercut market by at least 10%, and
  must produce at least $0.10/hour at its documented M-Max TPS.

A mapping with `openrouter_listed` (SPEC-023 §3.3.2 rule 5a) is priced at its
operator pin: the three credit rates plus an `evidence` note, set by hand after
reviewing the OpenRouter endpoints. Compute only checks the pin. If the pin is
not strictly below every active non-own listing on prompt or completion (liquid
or not, `$0` included), or exceeds the rule-4/5 mint, that row alone is held:
the proposal lists it under `held` at its exact current rate, naming the
listing or the mint, and every other row is proposed. The release ships with
the row at its current rate; the operator re-reviews and edits the pin (or
removes `openrouter_listed`) to move it. Compute never
lowers or raises a pin. When Malibu's OpenRouter provider name is assigned,
confirm it is in `openrouter_listing.excluded_provider_names` before the next
fetch.

The internal proposal rate is a completion-token rate in the existing
rate-card's integer `completion_rate_per_mtok` encoding. It is derived from
the reference row's `global_multiplier_ppm`, `provider_share_bps`, and the
rate-card `usd_per_million_credits` conversion; it is not hard-coded to a
one-to-one USD/credit assumption. Coding-dense's $0.10/hour floor uses the
resulting provider net payout after that row's share. The proposal records the
economics basis it used. It does not construct or write a live rate-card row;
Component 3 owns that conversion/review boundary.

### Nemotron-3

The policy records `nvidia/nemotron-3-nano-30b-a3b` as commercially permitted
under the **NVIDIA Nemotron Open Model License** identified by the
[pinned NVIDIA model card](https://huggingface.co/nvidia/NVIDIA-Nemotron-3-Nano-30B-A3B-BF16/blob/f303f4dd6fc8f7202071617038e9962b26a21c03/README.md).
The card describes the model as ready for commercial use subject to those
governing terms. This is a policy evidence record, not a replacement for legal
review. If the policy's verification is removed or changed to non-permitted,
the engine deterministically blocks the model (never drops it) and records the
reason.

## Proposal contract

The proposal schema is version `3` for a schema-7 snapshot (version `2` for a
legacy schema-5 snapshot) and contains:

- source snapshot digest, policy version, and rate-card reference digest;
- summary counts;
- `added`, `changed`, `dropped`, `retained`, `blocked`, `unchanged` and (v3)
  `held` arrays;
- per-row demand/market inputs (or explicit `null` values when market data is
  unavailable), eligibility reasons, policy-evidence availability and URLs,
  and a computed completion-rate proposal where eligible.

`retained` (new in schema v2) means "keep this currently-served rate-card row
unchanged": there is no demand signal to reprice it (it is absent from the
cohort, or observed but ineligible only on demand-rank/fleet-profile grounds)
and no fatal serving/license failure. It carries the current completion rate and
no proposed replacement. Component 3 takes no action on a `retained` row.

`dropped` is reserved for an explicit positive delisting determination that this
engine does not derive from demand data; it is empty in practice. A served model
is never placed in `dropped` merely for being absent from the OpenRouter demand
cohort (that was the schema-v1 defect this contract fixes).

`held` (schema v3) is an explicit entry at the key's exact current rate:
`proposed_rates` equals its current rate-card row and `formula_reasons` says
why (no liquid market, not listed, or a rule 5a advisory hold). Its demand row,
and the demand row of every derived key, gets rank `null` and weight
`min(current weight, weight of the lowest-ranked cohort key)` (v0.22.57), so a
key with no demand signal never outweighs a ranked one. `compute` therefore
needs the current demand feed (`--min-provider-targets`) whenever it holds a
key. `catalog-release` accepts a held row only when the published row equals
that rate and, given `--previous-release-dir`, the previous release's row and
`min(previous weight, lowest cohort weight)`. Published non-null demand ranks
must be unique. Derived rows land in `changed` or
`unchanged` with `derived_from` naming the base.

`blocked` records missing policy evidence, an unresolved license, failed
eligibility, free-only market pricing, missing economics, an existing rate-card
row with no verified policy mapping, or an absent served row whose serving path
or commercial license is no longer verified (a fatal failure that must be
surfaced for review rather than retained).

Schema v1 proposals (five buckets, no `retained`) are not forward-compatible
with a v2 consumer; regenerate any archived v1 proposal evidence under v2.

## Cutting a market-pegged release

Rule 2 named ingest replays the proposals against the release's own rate card,
so the proposals passed to `generate` are computed against the post-apply
card. The 2026-11-30 cut shows the full flow, with its inputs archived under
`docs/research/openrouter-snapshots/published-2026-11-30-openrouter-reprice/`:

1. Copy the receipted proposal's rates into `rate-card-source.json` rows,
   held and derived rows included; set `default` to the rule-8 minimum.
2. `restamp`, then `native-mtp-variants`, then paste
   `emit-coordinator-rate-card --from-source` rows into `coordinator.yaml`
   with provenance comments.
3. Recompute the proposals against the expanded card and check they price
   every key as the receipted proposal did.
4. Archive the four market inputs (`openrouter-rate-card-proposal.json`,
   `openrouter-demand-rank-proposal.json`, `openrouter-pricing-snapshot.json`,
   `openrouter_pricing_policy.json`) and `market-peg-bind.json` under
   `docs/research/openrouter-snapshots/<release_id>/`. Copy the bind sidecar to
   `phase3-binary/catalog/autotune/market-peg-bind.json` for `generate` only,
   then delete it (it must never be committed there). `generate` refuses a
   market-pegged cut without `--previous-release-dir` once an artifact-bound
   release exists:

   ```bash
   python3 scripts/catalog-release.py generate --signer-key-id streamvc-autotune-static-v4 \
     --previous-release-dir <previous signed release> --market-pegged \
     --market-rate-proposal <rate proposal> --market-demand-proposal <demand proposal> \
     --market-snapshot <snapshot> --market-policy scripts/openrouter_pricing_policy.json
   ```

5. Sign in MalibuAI/malibu-core (the copy here refuses) with `AUTOTUNE_PREVIOUS_RELEASE_DIR=<previous> bash scripts/resign-autotune-static.sh`,
   then replay the peg against the previous release:

   ```bash
   python3 scripts/catalog-release.py verify --previous-release-dir <previous> \
     --market-peg-dir docs/research/openrouter-snapshots/<release_id>
   ```

   It prints `verified market peg for <release> against <previous>`. Without
   `--previous-release-dir` it prints a NOTICE that held rates and weights were
   not checked. This command is also the durable proof after a squash merge,
   when the receipt's `engine_commit` is no longer reachable from `main`.
6. Activate through MalibuAI/malibu-core's `scripts/ops/catalog-activate.sh status`, then `next --run` (see its [catalog release decision tree](https://github.com/MalibuAI/malibu-core/blob/main/docs/runbooks/catalog-release-decision-tree.md)).

## Offline verification

Fixtures under `scripts/tests/fixtures/openrouter_pricing/` are offline response
fixtures. `recorded-rankings-response-excerpt.json` is a provenance-labelled,
redacted documented-API response excerpt. The remaining small fixtures
are deterministic response-shape fixtures. None contains credentials or headers.

```bash
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest -v scripts/tests/test_openrouter_pricing_engine.py
```

The suite covers valid normalization/digest behavior, 429 retry and exhaustion,
transport failure, confirmed empty provider sets, transient-empty recovery,
malformed/schema-drifted input, partial endpoints, invalid pricing, duplicate
canonical mappings, snapshot tampering, proposal categories, unresolved
Nemotron licensing, atomic write failure, and rate-card-reference immutability.
