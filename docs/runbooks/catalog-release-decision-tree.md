# Catalog release decision tree (moved to malibu-core)

This runbook now lives in MalibuAI/malibu-core:
[docs/runbooks/catalog-release-decision-tree.md](https://github.com/MalibuAI/malibu-core/blob/main/docs/runbooks/catalog-release-decision-tree.md).
Its sections (Run, Preflight and the price table, Evidence after activation,
Rollback failed, Lease lost, Pricing txn and the rest) keep their names there.

MalibuAI/malibu-core is the single owner of the signed autotune catalog: it
cuts, signs, renews and ships every catalog release. This repo only carries a
copy of the catalog for the CLI release (`phase3-binary/catalog/autotune` and
`phase3-binary/dist/static`). CI job `catalog matches malibu-core`
(`scripts/check-catalog-matches-malibu-core.py`) requires that copy to be
byte-identical to the malibu-core commit named in
`phase3-binary/catalog/malibu-core-source.txt`. To update it, land the
release in malibu-core first, then copy both trees and that commit's sha here
in one PR.

`scripts/catalog-content-release.sh`, `scripts/renew-autotune-static-feed.sh`,
`scripts/resign-autotune-static.sh` and
`scripts/publish-native-mtp-revocations.sh` are frozen here and refuse to run.
`scripts/ops/catalog-activate.sh` keeps only its read-only `status` and `next`
(and the `_gateway-proof` that `scripts/ops/cli-release.sh` runs); activate
with malibu-core's `scripts/ops/catalog-activate.sh`.
