# Release `published-2026-11-30-openrouter-reprice`: market-peg inputs

Catalog release `published-2026-11-30-openrouter-reprice` was cut with
`scripts/catalog-release.py generate --market-pegged`, with v298
(`published-2026-11-30-inkling2-native-mtp-v298`) as the previous release, from
the receipted run `2026-11-30T15-17-37Z` in the parent directory:

- snapshot `openrouter-pricing-snapshot-2026-11-30T15-17-37Z-2b7ac883d7e4917b.json`
  (schema 7, content digest `sha256:0837526a…9d57`, ranking window ending
  2026-11-29; `source.fetch_metadata.mapped_models_not_listed` names
  `qwen/qwen2.5-coder-32b-instruct` and `qwen/qwen3-8b`);
- rate-card proposal `openrouter-rate-card-proposal-2026-11-30T15-17-38Z-d12967ca6a23f045.json`;
- demand-rank proposal `openrouter-demand-rank-proposal-2026-11-30T15-17-38Z-f9c089539e8a3f19.json`;
- receipts `openrouter-pricing-fetch-success-2026-11-30T15-16-25Z.json` and
  `openrouter-pricing-compute-success-2026-11-30T15-17-38Z.json`.

Outcome: 15 mapped keys priced and 8 held at their v298 rates. Held: no active
priced endpoint (Llama 3.2 3B, Nemotron 3 Nano); not listed on OpenRouter
(Qwen2.5-Coder, Qwen3-8B); outside the demand cohort with 2 liquid providers
(Qwen3-30B-2507, Qwen3-Coder, GLM-4.5-Air); the pinned row's advisory hold
(Qwen3.6-35B-A3B). A key outside the demand cohort is repriced only with at
least 3 distinct liquid providers (SPEC-023 rule 4). Every held or derived key
has rank `null` and a demand weight of min(its v298 weight, the weight of the
lowest-ranked cohort key).

Files here:

- `v298-compute-inputs/`: the v298 rate card, candidate catalog and demand feed
  that the receipted compute read. Their SHA-256 values equal the `inputs`
  block of the compute receipt.
- `openrouter-rate-card-proposal.json`, `openrouter-demand-rank-proposal.json`,
  `openrouter-pricing-snapshot.json`, `openrouter_pricing_policy.json`: the
  inputs `generate --market-pegged` read. The two proposals are the same engine
  and policy run against this release's own (expanded) rate card and demand
  feed, which is what `validate_market_peg` replays. The rate-card proposal
  prices every key exactly as the receipted one does and has no `changed` or
  `added` entries; the demand proposal has the same JSON content as the
  receipted one. The snapshot and policy are byte copies of the receipted run's.
- `market-peg-bind.json`: the bind sidecar `generate` read. It pins the engine
  bytes (`engine_sha256` `bbcd60f97216…`). It is evidence only and is never
  committed in the signed catalog directory.

Replaying the market peg:

```bash
python3 scripts/catalog-release.py verify \
  --previous-release-dir <directory holding the signed v298 release> \
  --market-peg-dir docs/research/openrouter-snapshots/published-2026-11-30-openrouter-reprice
```

This replay has two limits. It runs only while
`scripts/openrouter_pricing_engine.py` is byte-identical to the bind's
`engine_sha256`, and only against this release's catalog directory. So it
works at the merge commit of this release (and at any later commit that has
not changed the engine and still holds this release as the catalog), not at an
arbitrary later commit.

Replaying the receipted compute (same engine-bytes limit):

```bash
python3 scripts/openrouter_pricing_engine.py compute \
  --snapshot docs/research/openrouter-snapshots/openrouter-pricing-snapshot-2026-11-30T15-17-37Z-2b7ac883d7e4917b.json \
  --policy scripts/openrouter_pricing_policy.json \
  --rate-card docs/research/openrouter-snapshots/published-2026-11-30-openrouter-reprice/v298-compute-inputs/rate-card.json \
  --candidate-catalog docs/research/openrouter-snapshots/published-2026-11-30-openrouter-reprice/v298-compute-inputs/autotune-candidates.json \
  --min-provider-targets docs/research/openrouter-snapshots/published-2026-11-30-openrouter-reprice/v298-compute-inputs/demand-rank.json \
  --output-dir "$(mktemp -d)"
```

The replayed proposals equal the receipted ones in every field except
`generated_at`. `openrouter_pricing_receipt.py validate` checks the receipts on
the branch, where their `engine_commit` is an ancestor of `HEAD`. A squash merge
leaves that commit unreachable from `main`. After the merge, the lasting proof
is the committed receipts (which record the input and output file hashes) plus
the merge commit, at which the `verify --market-peg-dir` command above runs.
