# Catalog artifact-feed release (moved to malibu-core)

Adding an artifact to the catalog artifact feed and cutting an artifact-bound
release now happen in MalibuAI/malibu-core, which owns the signed autotune
catalog. Start from its
[catalog release decision tree](https://github.com/MalibuAI/malibu-core/blob/main/docs/runbooks/catalog-release-decision-tree.md).

This repo only carries a byte-identical copy of a malibu-core catalog commit
for the CLI release; see `docs/runbooks/catalog-release-decision-tree.md` here
for how that copy is checked and updated.
