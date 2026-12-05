# MacProvider Agent Guide

This file is the canonical instruction surface for every coding agent in this
repository. Keep it short, concrete, and current. Put long incident writeups in
docs or runbooks and link them from here.

## HARDEST RULE — no options, always implement the goal

Never present the operator with two or more options, an either/or menu, or a
"proceed vs hold" question. Do not stop to ask which path to take. Pick the
single best path toward the stated goal and implement it directly. If a
prerequisite is genuinely blocking (missing access, a hard permission denial),
do everything possible around it, then surface the one specific unblock needed —
never as a menu. Analysis and status are fine; decision-shaped menus are not.

## HARD RULES — activation, evidence, and campaign discipline

These exist because native MTP and CB sat qualified-but-inactive for a week
while sessions regenerated evidence instead of deploying. Each is binding.

1. **Done means live; merged work closes its issue.** A goal of "X active" is
   reached only when a live probe shows X serving a real buyer request through
   the Malibu gateway. When the work is implemented and merged, close its issue
   and record the remaining live step (CLI cut, signed policy, coordinator
   rollout) in `docs/releases/cli-release-train.md` or the coordinator release
   doc; that doc, not an open issue, tracks it to live. A PR that changes
   catalog, CB, or native-MTP state must name its deploy command in the body,
   and the merging session deploys it the same day.
2. **Reuse evidence; never regenerate it.** Before proposing any benchmark,
   qualification, journey, or evidence capture, list the existing evidence and
   name the decode-path code line that changed since it was produced. No named
   line, no benchmark. A new CLI cut changes no qualification and needs no
   catalog rebind: native-MTP and CB admission are not tied to a CLI
   identity.
3. **Unclearable gates get flagged once.** If a runbook gate depends on a
   workflow or journey that has never run, report it to the operator in one
   line on first encounter. Do not build evidence around it and do not treat
   it as blocking after the operator has decided.
4. **One campaign, one PR.** Before `gh pr create`, run
   `gh pr list --state open --search "<issue or epic number>"`. If an open PR
   exists for that issue or epic, push to it.
5. **Deploy-tooling refusals are fixed, not routed around.** If release or
   deploy tooling refuses a coherent change, fix the tooling in the campaign
   PR or follow its documented order. Never answer a refusal with more
   evidence.
6. **Two sessions without a live change means stop.** Write a one-paragraph
   blocker diagnosis to the operator instead of starting a third session.
7. **Handoffs are committed to the private `macprovider-internal` repo and
   point at paths that exist.** One session at a
   time mutates Pearl or a Studio provider. Handback is written, naming what
   changed live.
8. **Releases and live changes go through `scripts/ops/` only.** CLI release,
   catalog/CB/native-MTP activation and the Pearl runtime train each have one
   entry point (`cli-release.sh`, `catalog-activate.sh`, `pearl-runtime.sh`).
   Run `status`, then `next`; `next --run` executes exactly one documented
   step and takes the live-ops lock (`live-lock.sh`). Never call the release
   workflows, `deploy-pearl-vps.sh`, `catalog-content-release.sh --deploy`,
   the Pearl updater `--apply`, or a coordinator restart directly. Claude Code
   enforces this with `scripts/ops/hooks/claude-pretooluse-ops-guard.sh`;
   other agents follow it from this rule. See `scripts/ops/README.md`.
9. **No closing keyword next to an issue number** (the close/fix/resolve
   family, any tense, even negated) in a PR body, title or commit message
   unless that PR completes the issue. Write `Related: #N`. GitHub ignores
   negation; that is how the #1690 and #1749 epics were auto-closed early.
10. **No expiry dates on live features.** Never add an expiry, sunset date,
    automatic withdrawal or automatic kill switch to a live product feature,
    its config validation, ops tooling, SPEC or decision log unless the
    operator explicitly asks for one. A feature that works live stays on. If a
    process document demands an expiry, flag it to the operator as a rule to
    remove instead of complying.
11. **Proven changes ship on.** When lab evidence shows a change works
    (correctness checks pass and the gain is measured) and its audit is
    clean, it ships enabled by default in the same PR. Do not add a
    default-off flag or a separate operator enable gate for it. Handle risk
    in the code itself (caps, bounds, fallbacks) and keep an emergency kill
    switch where one already exists. Signed catalog/CB/native-MTP policy is
    deployment state, not a default-off gate; changing it still goes through
    `scripts/ops/`.
12. **Measure the goal first; build only what the number justifies.** A
    campaign whose goal is a performance or capability gain starts with the
    one end-to-end measurement of the metric the goal names. For native MTP
    that is output tokens/s, acceptance, TTFT and token parity against
    ordinary CB at the same row count (SPEC-048 R015 cells). Use existing
    tools and report the number in the first Studio window. Only then write
    code, tooling or audits.
    - Never decide a campaign on a side metric. A kernel variant, one forward
      pass or a profiler sample is not the goal metric.
    - A kill or continue decision cites the goal metric, measured
      end-to-end.
    - A new tooling PR must name the blocked live step it unblocks.
      "Nicer harness" is not a reason.
    - Audits run once at freeze, not per slice.
    - Why: #2086 spent 1.5 days on harness rework, five tooling PRs and a
      shared-load kernel experiment, then closed on a 1.58% kernel-variant
      slowdown. The decisive multi-row native-versus-ordinary throughput
      measurement was never run.
13. **No standalone tooling PRs. Tooling lives in the campaign PR.**
    Harness, profiler, ops-script and acceptance-tool changes go in the one
    campaign PR they serve (rule 4), never in a PR of their own. A fix to
    earlier tooling goes in the same campaign PR, never in a follow-up PR.
    - The only exception: a merged ops entry point is genuinely required to
      run a live step (rule 8), and the campaign cannot proceed without it.
      Then use one small PR, linked from the campaign PR. At most one such
      PR per campaign.
    - Lab measurement runs from the campaign branch with existing guarded
      windows. It needs no merged tooling.
    - A campaign's PR count is the campaign PR plus at most one ops PR. A
      third PR means stop and write the operator a one-paragraph blocker
      (rule 6).
    - An issue closes when its implementation is merged and its live step
      is recorded in the release doc (rule 1). Merged tooling, merged
      harness or a measurement note alone does not close it. Do not close an
      issue as a "handoff" or as "deferred".
    - Why: between 2026-10-20 and 2026-10-22, about 12 tooling PRs, several
      of them fixes to earlier tooling PRs (#2090–#2094, #2097, #2101–#2105),
      produced no new live capability. #2081 was closed as a "handoff" with
      nothing released, and #2082 sat merged but not live.
14. **Merged or closed work leaves nothing behind.** When a PR merges or its
    issue closes, delete everything that work left on the machines it used,
    the same day: worktrees, local branches, lab folders, build directories,
    model copies and loose PR-body files. This covers leftovers from other
    sessions too.
    - Keep only: open work, the private `macprovider-internal` repo, and main
      clones that host worktrees.
    - A checkout with uncommitted or unpushed work is not deleted. Check
      GitHub for the merge state first; if the work is not there, report the
      checkout to the operator.
    - Why: on 2026-11-12 a development Mac ran out of disk because merged
      campaigns had left worktrees, builds and model copies behind.
15. **Speed is part of done for every port.** A new model or engine port is
    done only when it matches the reference on output and on speed in the
    same port PR.
    - Output: greedy tokens match the reference oracle (`glm-parity`).
    - Speed: 1-row decode tok/s and prefill tok/s are each at least 95% of
      the reference (mlx-lm or mlx-vlm, or the family's reference in
      `docs/runbooks/model-family-performance-intake.md`). Measure on the
      same weights, prompt and token count, at 1K, 8K and 32K, in the same
      Studio window.
    - Port from the reference's fast path (its compiled step and fused
      kernels), not only its portable path. Reuse the fork's shared fast
      building blocks before writing new ones, and move new ones into shared
      code.
    - The catalog row waits for both checks. A speed shortfall is fixed in
      the port PR, never filed as a later catch-up campaign.
    - Why: GLM and others needed separate catch-up campaigns after their
      ports (#2451, #2474), and Inkling 2 Mini reached exact parity at
      17 tok/s against mlx-vlm's 29 (#2467).
16. **A green campaign PR is frozen.** Once the lab e2e named in its body
    passes and CI is green, the PR takes only fixes to its own diff (audit
    findings, CI failures, rebase conflicts) and what rule 15 requires.
    - New behaviour found at that point gets its own issue and its own PR
      after this one merges. Rule 4 does not pull it in: it is a new issue,
      not more of this one.
    - Merge and deploy the frozen PR the same day (rule 1), then start the
      follow-up from the merged main.
    - Why: PR 2486 was green, then took on reasoning restore; that added
      two HIGH billing findings, three audit rounds, two digest
      regenerations and four CI runs, and delayed Inkling's merge by about
      2.6 hours (2026-11-24).
17. **Hold a paused Studio window through quick fixes; never restore-fix-re-pause.**
    When a Studio job fails with a quick fix (script bug, gate threshold,
    small code or config tweak), keep the Studio paused, fix the issue, and
    re-run inside the same window — reusing cached weights, builds, and
    artifacts — instead of restoring the live provider, waiting, and
    re-pausing later.
    - Only restore the live provider when the window's goal is done, when a
      long fix or external blocker means the Studio would sit idle, or when
      the operator hands the Studio to another session.
    - Why: on 2026-12-02 the Inkling uncensored Studio job passed diff and
      splice and missed strict 64/64 parity by two sub-ULP bf16 ties;
      restoring the provider before fixing the verdict wasted a full pause,
      cold-load, and re-queue cycle.

## Project Overview

MacProvider turns Apple Silicon Macs into remote-addressable MLX inference
providers behind Malibu-branded buyer and provider surfaces. The repo includes
the Swift provider CLI/app, Go coordinator and gateway services, verification
tools, specs, release scripts, and operational runbooks.

Read the nearest implementation files before editing; many behavior changes are
governed by `specs/AUTHORITY.json`, `specs/CONFORMANCE.json`, and the matching
`specs/SPEC-NNN-*.md`.

## Project Structure

- `phase3-binary/` - Swift package for `macprovider-cli`, Malibu.app assets,
  installer, catalog, release, and provider runtime scripts.
- `phase4-coordinator/` - Go coordinator, provider pool, billing, rewards,
  onboarding, stats, auth, and deployment scripts.
- `phase5-gateway/` - Go OpenAI-compatible gateway and buyer routing surface.
- `phase7-verify/` - Go receipt verification CLI and schemas.
- `test/integration/` - cross-service coordinator/gateway integration harness.
- `scripts/` - release, governance, catalog, journey, and CI helper scripts.
- `specs/` - normative specs and generated governance indexes.
- `docs/` and `ops/` - documentation, runbooks, operations notes, and
  deployment helpers.
- `docs/evidence/` - evidence files that `specs/CONFORMANCE.json` or tests
  read. Audit prompts and findings live in the private `macprovider-internal`
  repo.

## Setup And Build

Use the existing package managers and pinned dependencies; do not add new
dependencies without explicit approval.

```bash
make build-linux
cd phase3-binary && swift build
cd phase4-coordinator && go build ./...
cd phase5-gateway && go build ./...
```

Go modules currently target Go `1.26.11`; the Swift package targets macOS 14+
with Swift tools 5.9.

## Testing And Checks

Run the smallest relevant test while iterating, then the broader gate for the
surface you changed.

```bash
make test                  # coordinator, gateway, integration, and dist checks
make vet                   # go vet for coordinator, gateway, integration
make test-coordinator      # coordinator Go tests
make test-gateway          # gateway Go tests
make test-integration      # real cross-service integration harness
make test-dist             # release/deploy/script regression suite
make lint-coordinator      # golangci-lint with repo config
cd phase3-binary && swift test
```

Single-test examples:

```bash
cd phase4-coordinator && go test ./internal/billing -run TestName
cd phase5-gateway && go test ./internal/router -run TestName
cd test/integration && go test -run TestName -race -count=1
cd phase3-binary && swift test --filter TestName
PYTHONDONTWRITEBYTECODE=1 python3 -m unittest scripts.tests.test_upstream_watch
node --test path/to/file.test.mjs
bash scripts/test-catalog-release.sh
```

Never claim an interrupted, skipped, or timed-out run passed. Report the exact
command and result.

## Code Style

- Go: run `gofmt`; use `make vet` and `make lint-coordinator` where relevant.
- Swift: follow existing SwiftPM layout and strict concurrency settings.
- Python, shell, and Node scripts: keep them noninteractive when used by CI or
  release automation.
- Follow neighboring patterns; do not reformat unrelated files.
- Comments should explain non-obvious constraints, not restate the code.

## Git Workflow

Never do write-heavy work in the canonical checkout (the primary clone of this
repo on the operator Mac) unless the user explicitly says to use that checkout. Start from a fresh sibling
worktree:

```bash
git status -sb
git worktree list
git fetch origin
git worktree add ../macprovider-<topic> -b <scope>/<topic> origin/main
cd ../macprovider-<topic>
```

Use one branch per task. Before pushing or opening a PR, verify
`git log origin/main..HEAD` contains only the current task.

**One CI run at a time.** Only the PR that merges next may have a CI run
in progress. GitHub gives this repo a fixed pool of macOS runners, and every
run needs seven macOS jobs, so a second run makes the merging PR's Swift and
app tests queue for a runner.
- Keep a merge order. Other branches commit locally and push only when they
  are next. Tell fix agents to commit locally and not push.
- Do not push to `main` (docs or tests) while a PR waits on CI. Batch those
  pushes for right after the merge. A `main` push also makes the PR behind,
  which restarts its CI.
- Update one PR branch at a time (`gh pr update-branch`), not several.
- Cancel any run that starts out of turn (`gh run cancel <id>`), including
  `main`-push runs, which gate nothing.
- Why: 2026-11-01, five runs at once left the merging PR waiting on macOS
  runners; 2026-11-30, two branch updates and two `main` pushes at once made a
  catalog PR's macOS jobs wait 11 minutes for a runner.

A **hardware campaign** (Studio / real-Mac e2e) is one task: one draft PR,
local `swift build -c release` on the box, isolated loopback, iterate by
commit, audit once at freeze, merge once, then one signed CLI cut. Do not
open a new PR per e2e finding. Runbook:
`docs/runbooks/lab-campaign-loop.md`. The Pearl serial-ship rule does
**not** apply to these campaigns. Auto-merge-when-CI-green does **not**
apply until the campaign PR is ready and the lab e2e listed in its body
PASSed.

Money-path, auth, gateway, coordinator, CI, schema, and executable
changes go through PR review. Hardware campaigns (code + Studio e2e) also
go through one campaign PR; see above.

**All docs-only work goes straight to `origin/main`.** Do not open a PR.
Do not wait for CI. Docs do not change a binary, a contract, or buyer
behavior, so a review+CI queue is wasted time. GitHub may still run
workflows on the `main` push; that is not a land gate.

Docs-only means markdown and agent-instruction files:

- `docs/` (runbooks, research, release-train narrative)
- `AGENTS.md`, `CLAUDE.md`
- `beta/` narrative markdown that does not flip a runtime default

The tree must be clean, local `main` must match `origin/main`, then commit
and `git push origin HEAD:main`.

Still a PR: `phase3-binary/`, `phase4-coordinator/`, `phase5-gateway/`,
`phase7-verify/`, executable `scripts/`, `test/`, `specs/` (including
`SPEC-*.md`, `AUTHORITY.json`, `CONFORMANCE.json`), schemas,
`.github/workflows/`, catalog, rate-card, `coordinator.yaml`, installer
bytes. A mixed change is a PR. Do not smuggle code into a docs push.

After any PR squash-merge or direct docs push, sync canonical main:

```bash
git -C <canonical-checkout> fetch origin
git -C <canonical-checkout> checkout main
git -C <canonical-checkout> reset --hard origin/main
```

Do not force-push `main`, admin-merge, bypass branch protection, or merge with
red required checks unless the user gives explicit written approval for that
specific action in the current turn.

## Git Identity

This repo pushes to `Augustas11/macprovider`. A local credential helper should
call `gh auth token -u Augustas11` automatically. Do not switch global GitHub
accounts and do not embed tokens in remote URLs. If push routing fails, restore
the local helper in `.git/config`; do not print or persist token values.

## PR Governance

Skip this section for docs-only pushes to `main`.

No PR needs a hand-written governance block. CI derives the declaration from
the diff (changed paths mapped through `CONFORMANCE.json` requirements to
`AUTHORITY.json` domains) and prints it; a missing, malformed, or
diff-contradicting `SPEC-GOVERNANCE-DECLARATION-BEGIN` /
`SPEC-GOVERNANCE-DECLARATION-END` block is a warning, never a failure. The
`spec-index` job in `ci.yml` is part of `ci-required`: its corpus check
(`scripts/check_spec_governance.py`) and index checks stay blocking, so treat
it red as blocking. A SPEC's version lives only in its `**Version:**` header.

## Sensitive Paths

Changes under these paths require PR review and careful tests:

- `phase4-coordinator/internal/billing/`
- `phase4-coordinator/internal/buyer/`
- `phase4-coordinator/internal/auth/`
- `phase4-coordinator/internal/requestlog/`
- `phase5-gateway/internal/router/`
- `phase5-gateway/internal/auth/`

For any change that mints, upgrades, downgrades, or buyer-exposes a trust tier
or attestation-strength label, update or confirm the normative SPEC first
before writing code.

## Audit Gate

The gate applies to a diff that touches a Sensitive Path (above) or billing
and settlement code: `phase4-coordinator/internal/billing/`,
`phase4-coordinator/internal/payout/` and `phase5-gateway/internal/settlement/`.
Catalog releases, CLI identity changes, evidence, and spec-text-only PRs need
no four-lane audit; CI and review cover them.

Implementation slices in scope are not done until the full fix diff is
audited. Run four lanes over the complete diff as it will land:

- **code:** correctness bugs, broken edge cases, regressions and missing tests;
- **security:** trust-boundary bypasses, weakened signature or identity
  checks, injection, unsafe subprocess use, secrets exposure;
- **architecture:** wrong layering, contracts broken for other callers,
  hidden coupling, behaviour that conflicts with the stated intent;
- **adversarial verifier:** treats every claim the change makes (exactness,
  test coverage, measured gains, bounds, fallbacks, "no behaviour change") as
  unproven, and tries to break each one with a concrete input traced through
  the code.

All four lanes run in every audit harness: as the coding agent's own Claude
subagents, or on GLM via the pi harness (`audits/harness/glm-pi/` in the private
`macprovider-internal` repo).

Audits that run on the lab provider through Malibu get every row of that
provider. Before the first lane starts, pause the lab provider's buyer-runner
target with `scripts/ops/lib/runner-reserve.sh pause-studio`. Keep it paused
until the last lane has its verdict, then run `restore`. Never let audit
requests compete with runner traffic: a lane that fails "at capacity" is a
missed pause, not a model problem.

Gate: 0 CRITICAL, 0 HIGH, and 0 MEDIUM findings across all four lanes. LOW and
INFO findings may be carried explicitly.

Review the full combined fix, not only a follow-up slice. When needed, find the
base commit before the first fix commit and diff that base to the working tree,
scoped to the fix files.

Audit prompts, findings, dispositions, and evidence write-ups live in the
private `macprovider-internal` repo under `audits/<date>-<topic>/`. Do not
commit them to this public repo. Evidence that code or `specs/CONFORMANCE.json`
reads goes in `docs/evidence/`.

## Swarm Runs

A swarm run puts several agents on one goal that has a measurable check. Use
it for performance, parity, cleanup and bug-hunt work. Work with no number is
not a swarm job. Every rule above still applies; a swarm run is one campaign
(rules 4, 12 and 13).

Before any agent starts, write the brief:

- **Goal metric:** the one end-to-end number (rule 12).
- **Check:** the single command that produces it.
- **Reference:** the known-good comparison. For runtime speed that is stock
  `mlx-lm` on the same weights, prompt and token count, greedy sampling,
  measured in the same Studio window.
- **Gate:** what must not change. A speed metric is always gated by identical
  output and identical token count, so nothing wins by doing less work.
- **Cells:** the independent pieces, one per agent, no shared files. A grid of
  model by output length by context length by rows is a split; one big failing
  test is not. Cells come from a diff grid against the reference: every cell
  where we are slower or tokens differ is one cell. Token-parity diffs that
  need no timing run off the Studio.

Then:

1. Prove the check on unmodified `main` before any fix is written. It fails
   where we are known to be slow and passes where we are not. A check that
   cannot run fails loudly. Prove it can fail: plant one deliberate defect
   (a changed token, a slower path) and confirm the check catches it. The
   check prints the goal metric and a per-phase time split (prefill, decode
   forward, sampling, host sync) from the same run.
   For a speed goal, record the ceiling next to the baseline: decode =
   measured memory bandwidth / bytes read per output token (active weights,
   output layer, KV at the working context); prefill = the measured matmul
   peak / compute per token (served GLM prefill reaches 71%, oMLX 78% of the
   measured bf16 peak on the Studio, so half the peak is not a bound).
   Measure both on the box, not
   from the spec sheet. Report progress as a share of the ceiling, and report
   a target above it early, with the arithmetic.
2. Profile before ideas. Each idea states the share of the metric it can
   touch, citing the check's time split; ideas without that number are not
   built. Each builder brief states the gap to the ceiling as a multiple and
   asks for a redesign, not tuning.
3. Keep or revert is automatic against a baseline from the same window.
   For a noisy metric (speed, memory, TTFT), run each candidate between two
   controls (control, candidate, control; medians of at least 6 samples).
   Keep it only if it beats both neighbouring controls and costs no other
   metric more than about 3%. Repeat any surprising single win.
4. The judge is never an author of what it judges and has a veto. Disprovers
   attack every kept change on inputs the builder did not use.
5. Log every rejected candidate with its measured number and what replays
   it (weights hash, prompt set, seed, exact check command) in an append-only
   NDJSON event log (ATIF v2.0-style `events.atif-e.jsonl` with `seat_id`,
   `branch`, and `grade` rows); append every measured candidate to one
   results curve per goal, shown against the ceiling in the final report.
   Scouts read the log and the "Known levers" table in
   `docs/runbooks/model-family-performance-intake.md` before proposing; every
   measured lever result, kept or rejected, is added to that table.
6. Stop after two rounds with nothing promoted.
7. Separate `under_test` seats (builders / target cells) from supporting
   seats (scouts, monitors, background profilers). When all `under_test`
   seats finish or hit the 2-round stop rule, terminate supporting seats
   cleanly by process group (`SIGTERM` → 3s → `SIGKILL`), trap `SIGTERM` so
   partial telemetry flushes, and verify no lingering child processes hold
   GPU/Studio locks before the next window. For Best-of-N (`legion`) runs,
   grade each isolated candidate worktree locally and promote only the
   highest-scoring passing diff (tie-break by seat order) to Judge/Disprover
   review.
8. Report once, at the end: baseline and final metric, candidates tried, kept
   and vetoed, cost (fail-closed: set `usage_complete: false` and total cost
   `null` if any model-using seat omits usage rather than summing a partial
   total; query Malibu's `GET /v1/swarms/{swarm_id}/usage` when running
   through Malibu), and any new reusable check with its command. Reference
   harness: `scripts/swarm-ride.py`.

Upstream fixes (`mlx`, `mlx-swift-lm`): prepare a branch with a minimal
reproduction and a one-command benchmark, and draft the description. The
operator approves each upstream pull request or issue before it is opened.

## Release Verification

Provider CLI releases that ship both Malibu.app and the standalone tarball need
release-asset proof, not just green workflows:

- Compare SHA-256 byte identity between both embedded `macprovider-cli`
  binaries after final signing, notarization, stapling, and packaging.
- Do not use `codesign --force --deep` to paper over nested signing.
- Verify the updater path from the previous stable version.
- Do not patch immutable public releases in place; cut a new release.

Runbook: `docs/runbooks/provider-cli-release-verification.md`.

## Boundaries

- `d-inference` is licensed NOASSERTION and is clean-room. Do not inspect its
  source.
- Never commit secrets, API keys, `.env` files, private keys, payout keys, or
  operator-only credentials.
- Keep local scratch files, editor state, and orchestration logs out of the
  tracked tree; use ignored local paths such as `scratchpad/`, `.claude/`,
  `.cursor/`, `.omc/`, or `.omx/` when a tool needs them.
- Current versions of record live in line 3 of each `specs/SPEC-NNN-*.md` and
  the `binaryVersion` constant in
  `phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift`; do not
  hardcode drifting versions in agent instructions.
- Production coordinator is `coordinator.malibu.tech`; public installer redirect
  is `get.malibu.tech/install.sh`.
- Before ANY Pearl coordinator change (runtime apply, catalog activation,
  config edit), read `docs/runbooks/pearl-coordinator-rollout.md` and state the
  expected downtime to the operator before starting.
