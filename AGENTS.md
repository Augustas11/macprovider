# MacProvider Agent Guide

Start here. Follow this path from change to merge. Every rule a machine can
check is enforced in code (`scripts/check_spec_governance.py` and
`.github/workflows/ci.yml`; golden-path proofs run locally, see below); this file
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
3. **Run the golden proofs for the seams you touch.** Before pushing,
   `make golden-affected` passes. It runs malibu-core's proofs for the golden
   paths this diff feeds; it does not build or test the Swift change itself.
4. **Done means live.** Merge only after the required checks `ci-required`
   and `pr-reviewer` succeed and the private 4-lane audit is 0 C/H/M (see the
   merge gate under Operational Discipline), record any remaining live
   rollout step in `docs/releases/`, deploy through `scripts/ops/` only, and
   delete merged worktrees/branches the same day.
5. **Never publish internal information on GitHub** (keys, IPs, private hosts,
   machine names, home paths, supplier/margin/customer/audit details).
6. **Live user-facing web, docs, and Console sync.** Every buyer- or
   node-operator-facing `Malibu.app` or CLI change is not complete until live
   post-merge/post-release verification confirms that public web
   (`malibu.tech`, `/host/`), Console (`/console/*` deep links), and docs
   (`malibu.tech/docs`) in `MalibuAI/malibu` match the shipped app/CLI flows,
   flags, model names, and UI before declaring done or announcing it.

## Golden Paths and Core Laws

The golden path registry, formal specs, drift lock and ADR-001..004 live in
[`MalibuAI/malibu-core`](https://github.com/MalibuAI/malibu-core)
(`golden/registry.json`, `docs/adrs/`). Each golden path lists the files in
this repo that feed it under `external_owner_files["malibu-apple"]`.
`make golden-affected` maps your diff through that list and runs only the
affected Go proofs in a malibu-core checkout (`MALIBU_CORE_DIR`, default
`../malibu-core`). A change that maps to no golden path fast-skips.

## Commands to Run

```bash
# Golden-path proofs for this diff (runs in a malibu-core checkout)
make golden-affected                       # MALIBU_CORE_DIR=../malibu-core by default

# Builds, tests, and static checks
make test                                  # dist test shards
make pr-fast                               # fast pre-push checks
cd phase3-binary && swift test             # Swift CLI & runtime tests

# Live releases & ops (ONLY through scripts/ops/)
scripts/ops/cli-release.sh status          # CLI release train
scripts/ops/catalog-activate.sh status     # catalog / CB / native-MTP policy
```

## Repo Layout

- `phase3-binary/` — Swift `macprovider-cli`, Malibu.app, and provider runtime.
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
     Browserless first-key bootstrap (`POST /v1/signup/instant`) is part of
     this 1-click onboarding; key management and budgets stay in the Console.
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
- **Every PR needs a 4-lane audit** (code, security, architecture, adversarial verifier; 0 CRITICAL/HIGH/MEDIUM) before merge; give the provider's coordinator, relay, attestation, privacy and receipt code (`phase3-binary/Sources/macprovider-cli/`) the closest scrutiny. This repo is public: store audit write-ups only in the private internal repo and never post audit summaries or findings on GitHub.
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
