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
4. **Done means live.** Merge only after the required checks `ci-required`
   and `pr-reviewer` succeed and the private 4-lane audit is 0 C/H/M (see the
   merge gate under Operational Discipline), record any remaining live
   rollout step in `docs/releases/`, deploy through `scripts/ops/` only, and
   delete merged worktrees/branches the same day.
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

## 2-Surface Product Boundary

Malibu has exactly two user surfaces. Put each feature on one of them.

- **`malibu.tech/console` (`MalibuAI/malibu`) is the single source of truth
  for all Buyer & API UX:** billing and credits (USDC/USDT, Malibu Plans), API
  keys and budgets, activity and spend debugging, the full model catalog,
  agent snippets and migration pills, and cloud chat and image studio.
- **`Malibu.app` (`MalibuAI/malibu-apple`) owns only native macOS features:**
  1. Menu bar and local Mac node / MLX daemon control: pause/resume,
     thermal and RAM fit, earnings and node status, Sparkle updates.
  2. 1-click local Connected Apps setup in `ConnectedApps/`: config writing
     in `ConnectedAppConfiguration.swift` (Codex, OpenCode, Goose, Crush;
     Cursor is configured by hand) and local API harness setup in
     `LocalAPIHarnessCatalog.swift` (Claude Code, Codex, OpenCode, Pi,
     Hermes, Cursor).
  3. Local offline MLX chat.
- **Never rebuild Console buyer screens in SwiftUI.** Deep-link to
  `https://malibu.tech/console/<tab>` instead through `MalibuConsoleLink`
  (`phase3-binary/app/Sources/Malibu/Shell/MalibuConsoleLink.swift`):
  `balance`, `keys`, `activity`, `models`, and `chat(model:)` for
  `/console/?model=<id>`. Those routes are a contract guarded on both sides
  (`MalibuConsoleLinkTests` here, `test/console-deep-links.test.mjs` in
  `MalibuAI/malibu`). Existing buyer views such as the Usage screen's network
  tab are frozen: fix bugs, but add new buyer features in the Console.

## Operational Discipline (Human-Judged)

- **One CI run at a time.** Only the next-to-merge PR runs CI (macOS runner pool is fixed). Cancel out-of-turn `CI` workflow runs (`gh run cancel <id>`); never cancel `PR Review Request` or `PR Reviewer` runs.
- **Every change goes through a PR.** `main` is protected (required checks, no direct pushes, admins included), so docs-only changes also land by PR.
- **One campaign, one PR.** Check `gh pr list --state open --search "<issue>"` before opening a new PR; freeze green campaign PRs.
- **Every PR needs a 4-lane audit** (code, security, architecture, adversarial verifier; 0 CRITICAL/HIGH/MEDIUM) before merge; give sensitive paths the closest scrutiny: `phase4-coordinator/internal/{billing,buyer,auth,payout,requestlog}/` and `phase5-gateway/internal/{router,auth,settlement}/`. This repo is public: store audit write-ups only in private `macprovider-internal` and never post audit summaries or findings on GitHub.
- **Merge gate:** both required checks, `ci-required` and `pr-reviewer`, must be `SUCCESS`, the ruleset's approval and code-owner review must pass, and `gh pr view <num> --comments` must show no unaddressed bot findings. The `pr-reviewer` commit status is the gate; the `reviewer: ready` label is informational. Every new head (including "Update branch", which the strict `ci-required` rule forces) gets a fresh review; a new finding on an unchanged diff follows the wrong-`failure` rule below.
  `pr-reviewer` is required by classic branch protection on `main` (with `ci-required`, both pinned to the GitHub Actions app); the ruleset separately requires `ci-required`, the approval, and code-owner review. Keep `pr-reviewer` out of the ruleset: the ruleset has no bypass, so break-glass below could not remove it.
  - **No status, `error`, or a `pending` older than 35 minutes:** first check that no review is still running
    (`gh run list --workflow pr-reviewer.yml --status in_progress` and `--status queued`). Then read the head commit
    and run `gh workflow run pr-reviewer.yml -f pr=<num> -f sha=<full head sha>` (add `-f force=true` for a stale
    `pending`; that does not count as the forced re-review below). The review runs only if `sha` is still the head.
    PRs from forks, bots (Dependabot, automation, PRs opened with `GITHUB_TOKEN`), or authors without write access
    are never reviewed automatically and always need this dispatch; drafts are skipped until ready. A head shared
    with another open PR needs the other PR closed first. Editing the description does not re-run the review.
    Two "review did not finish" or "did not confirm its verdict" `error` results in a row on the same head count as
    a reviewer outage (break-glass); so does downtime of the model API the reviewer uses. Write invisible or
    bidirectional characters in code and fixtures as escapes (`\u200b`), never as literal characters: added literal
    ones fail the review. Never use "Re-run jobs" on these workflows (re-runs are refused); dispatch.
    If someone without write access opens a PR from your branch (before or after you), close it, then dispatch.
  - **A `failure` you believe is wrong:** fix it in a new commit, or add public-safe evidence to the description and
    dispatch once with `-f force=true`. At most one forced re-review per head; if the finding comes back or you
    still disagree, it goes to break-glass with a hand review. Never re-roll the reviewer until it passes. A finding
    counts as addressed only when a later head fixes it or the forced re-review no longer reports it.
  - **Evidence for the bot** goes in the PR description (it does not read comments) and must be public-safe facts
    only: test commands and results, spec references. Never paste audit content, security analysis, or internal
    details; if a rebuttal needs those, use break-glass. For PRs from forks, bots, or authors without write access
    the bot never sees the description, so their false positives go to break-glass.
  - **Break-glass** (admin only; reviewer outage, diff too large or refused, unreviewable binary file,
    hidden-Unicode false alarm, or a false positive that survives a forced re-review): review the head commit by
    hand, disable auto-merge on every other open PR (`gh pr list --json number,autoMergeRequest`, then
    `gh pr merge <n> --disable-auto`), remove the check, merge with
    `gh pr merge <num> --squash --match-head-commit <reviewed sha>`, and restore the check immediately even if the
    merge fails; record the event privately. Fixes for live vulnerabilities also use this path rather than waiting
    for a public bot review.
    `gh api -X PATCH repos/MalibuAI/malibu-apple/branches/main/protection/required_status_checks --input - <<< '{"strict":false,"checks":[{"context":"ci-required","app_id":15368}]}'`
    then after the merge
    `gh api -X PATCH repos/MalibuAI/malibu-apple/branches/main/protection/required_status_checks --input - <<< '{"strict":false,"checks":[{"context":"ci-required","app_id":15368},{"context":"pr-reviewer","app_id":15368}]}'`
    and confirm with `gh api repos/MalibuAI/malibu-apple/branches/main/protection/required_status_checks`.
- **Hardware / Studio campaigns:** Measure the end-to-end goal metric first; hold a paused Studio window through quick fixes instead of restore-fix-re-pause; speed (>=95% of reference) is part of done for every model port (`docs/runbooks/lab-campaign-loop.md`).
- **No expiry dates on live features** and **proven changes ship enabled by default**.
