# Autotune static feed renewal (moved to malibu-core)

This runbook now lives in MalibuAI/malibu-core:
[docs/runbooks/autotune-feed-renewal.md](https://github.com/MalibuAI/malibu-core/blob/main/docs/runbooks/autotune-feed-renewal.md).

Freshness restamps, native-MTP admission re-signs and revocation slots are
cut and published from malibu-core, which owns the signed autotune catalog.
`scripts/renew-autotune-static-feed.sh`, `scripts/resign-autotune-static.sh`
and `scripts/publish-native-mtp-revocations.sh` are frozen here and refuse to
run. Lane selection: the
[catalog release decision tree](https://github.com/MalibuAI/malibu-core/blob/main/docs/runbooks/catalog-release-decision-tree.md).
