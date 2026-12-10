# MacProvider Agent Guide

Start here. Follow this path from change to merge. Every rule a machine can
check is enforced in code (`scripts/golden/`, `phase4-coordinator/.golangci.yml`,
`scripts/check_spec_governance.py`, and `.github/workflows/ci.yml`); this file
states the workflow, the golden path registry, the commands to run, and where
the laws live.

## What Done Looks Like

1. **Implement the goal directly.** Pick the single best path and build it.
   Never present an option menu or "proceed vs hold" question.
2. **Work in a fresh sibling worktree.** Never do write-heavy work in the
   canonical checkout:
   ```bash
   git fetch origin
   git worktree add ../macprovider-<topic> -b <scope>/<topic> origin/main
   ```
3. **Every touched golden path is proven.** Before pushing, `make golden-affected`
   (or `make golden-check` for core changes) passes with zero lint violations,
   all formal specs + broken-config checks green, drift lock synced, DB-trace
   conformance green, boundary fuzz seeds green, and seeded-DB E2E green.
4. **Done means live.** Merge only after `ci-required` and `pr-reviewer` are
   green and the 4-lane audit is 0 C/H/M (see the `pr-reviewer` gate under
   Operational Discipline), record any remaining live rollout step in
   `docs/releases/`, deploy through `scripts/ops/` only, and delete merged
   worktrees/branches the same day.
5. **Never publish internal information on GitHub** (keys, IPs, private hosts,
   machine names, home paths, supplier/margin/customer/audit details).

## Golden Path Registry

Canonical machine-readable registry: [`golden/registry.json`](golden/registry.json)  
Drift lock: [`golden/drift-lock.json`](golden/drift-lock.json)

| Path ID | Flow | Formal Spec & Broken Proof | Seeded-DB E2E (`test/integration`) |
|---|---|---|---|
| `buyer-auth` | OAuth/handoff, demo, API keys, wallet sessions | `golden/specs/buyer-auth.{spec,broken}.json` | `TestGoldenPath_BuyerAuth_SeededDB` |
| `provider-onboarding` | Register, App Attest, MDM enroll, WS admission | `golden/specs/provider-onboarding.{spec,broken}.json` | `TestGoldenPath_ProviderOnboarding_SeededDB` |
| `inference-loop` | `/v1/models`, `/v1/chat/completions`, WS dispatch, SSE | `golden/specs/inference-loop.{spec,broken}.json` | `TestGoldenPath_InferenceLoop_SeededDB` |
| `billing-settlement` | Prepaid balance, routed billing, allowance, ledger | `golden/specs/billing-settlement.{spec,broken}.json` | `TestGoldenPath_BillingSettlement_SeededDB` |
| `provider-payouts` | EIP-712 wallet, payout attempts, ledger claim, rewards | `golden/specs/provider-payouts.{spec,broken}.json` | `TestGoldenPath_ProviderPayouts_SeededDB` |
| `receipt-verification` | `phase7-verify` CLI, JCS/Ed25519, settlement verdicts | `golden/specs/receipt-verification.{spec,broken}.json` | `TestGoldenPath_ReceiptVerification_SeededDB` |
| `trust-pools` | Trust pool lifecycle, creator proxy, relay-blind privacy | `golden/specs/trust-pools.{spec,broken}.json` | `TestGoldenPath_TrustPools_SeededDB` |

## Core Laws (ADRs)

All architectural laws live in [`docs/adrs/`](docs/adrs/README.md) and are
enforced by CI:

- [`ADR-001`](docs/adrs/ADR-001-one-canonical-path.md) — One canonical path per golden flow.
- [`ADR-002`](docs/adrs/ADR-002-one-owner-per-concept.md) — One owner per shared concept.
- [`ADR-003`](docs/adrs/ADR-003-golden-paths-require-proof.md) — Golden paths change only with formal spec, drift lock, DB-trace, fuzz, and E2E proofs passing.
- [`ADR-004`](docs/adrs/ADR-004-unbypassable-guards.md) — Lint rules, golden tests, and CI guard files are unbypassable.

## Commands to Run

```bash
# Golden-path proofs (fast-skips unrelated changes; full run on core changes)
make golden-affected                       # selective proofs for current diff
make golden-check                          # full lint + specs + drift + all 7 paths
make golden-lint                           # ADR-001..004 lint + guard self-tests
make golden-specs                          # exhaustive BFS spec + broken-config check
python3 scripts/golden/check_drift_lock.py --update  # after reviewing/updating a spec

# Service builds, tests, and static checks
make test                                  # coordinator, gateway, integration, dist
make vet                                   # go vet across all Go modules
make lint-coordinator                      # golangci-lint (depguard + forbidigo)
make fmt-check                             # verify gofmt across Go modules
cd phase3-binary && swift test             # Swift CLI & runtime tests

# Live releases & ops (ONLY through scripts/ops/)
scripts/ops/cli-release.sh status          # CLI release train
scripts/ops/catalog-activate.sh status     # catalog / CB / native-MTP policy
scripts/ops/pearl-runtime.sh status        # Pearl runtime train
```

## Repo Layout

- `golden/` — Golden path registry (`registry.json`), formal specs & broken proofs (`specs/`), and drift lock (`drift-lock.json`).
- `docs/adrs/` — Core Architecture Decision Records (`ADR-001`..`ADR-004`).
- `phase3-binary/` — Swift `macprovider-cli`, Malibu.app, and provider runtime.
- `phase4-coordinator/` — Go coordinator (pool, billing, payouts, onboarding, trust pools, rewards, stats).
- `phase5-gateway/` — Go OpenAI-compatible gateway (buyer auth, routing, settlement journal).
- `phase7-verify/` — Standalone Go receipt verifier CLI.
- `test/integration/` — Cross-service coordinator/gateway E2E harness (seeded SQLite DBs).
- `specs/` — Normative protocol specs (`SPEC-NNN-*.md`, `AUTHORITY.json`, `CONFORMANCE.json`).

## Operational Discipline (Human-Judged)

- **One CI run at a time.** Only the next-to-merge PR runs CI (macOS runner pool is fixed). Cancel out-of-turn runs (`gh run cancel <id>`).
- **Docs-only changes go straight to `origin/main`** (`docs/` excluding `docs/adrs/`, `AGENTS.md`, `CLAUDE.md`). Code, specs, schemas, workflows, `docs/adrs/`, and `golden/` go through PR review.
- **One campaign, one PR.** Check `gh pr list --state open --search "<issue>"` before opening a new PR; freeze green campaign PRs.
- **Sensitive paths require a 4-lane audit** (code, security, architecture, adversarial verifier; 0 CRITICAL/HIGH/MEDIUM) before merge: `phase4-coordinator/internal/{billing,buyer,auth,payout,requestlog}/` and `phase5-gateway/internal/{router,auth,settlement}/`. Store audit write-ups in private `macprovider-internal`.
- **Automated `pr-reviewer` bot & audit gate:** Post the 4-lane audit summary (Code, Security, Architect, Adversarial = 0 C/H/M) in the PR description or comment, wait for BOTH required CI checks and `pr-reviewer` (`SUCCESS` / `reviewer: ready` label), and check `gh pr view <num> --comments` for any bot findings before merging.
- **Hardware / Studio campaigns:** Measure the end-to-end goal metric first; hold a paused Studio window through quick fixes instead of restore-fix-re-pause; speed (>=95% of reference) is part of done for every model port (`docs/runbooks/lab-campaign-loop.md`).
- **No expiry dates on live features** and **proven changes ship enabled by default**.
