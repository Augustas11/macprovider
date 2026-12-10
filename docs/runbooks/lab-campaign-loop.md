# Lab campaign loop — Studio / real-hardware e2e

This is the default workflow for any change whose next fact comes from a real
Apple Silicon box (Mac Studio, Mini, or a provider Mac). It exists because the
merge → cut CLI → reinstall → retest loop wastes hours that a local
`swift build -c release` on the box does in minutes.

Canonical short form: `AGENTS.md` (Hardware campaign loop).

Performance cells for a new or changed model family follow `docs/runbooks/model-family-performance-intake.md`.

Pearl catalog activation still follows the ordered `scripts/ops/` entry
points. Do not use this runbook as permission to skip those ordered
production mutations.

## Two loops

### Loop A — lab campaign (iterate here)

Goal: one branch that contains every code, harness, and evidence change needed
for that e2e, proven on a locally built CLI before anyone waits on GitHub.

1. One worktree, one branch, one **draft** PR. The campaign is the task.
   Further e2e findings belong on this PR, not a new branch.
2. Sync sources to the Studio (or build there). Install identity is irrelevant.
   ```bash
   ssh macstudio 'cd /Users/a1/<worktree>/phase3-binary && \
     swift build -c release --product macprovider-cli'
   ```
3. Serve on an **isolated loopback** (`127.0.0.1`, a non-8080 port, `--no-join`
   / no Pearl unless the campaign is explicitly a live-canary confirmation).
   Do not touch `live.malibu.provider` / the buyer-serving 8080 process.
   For non-joining worktree probes, also pass `--autotune-candidate`: `--no-join`
   alone does not prevent canonical-install re-execution. For a local joined
   stack, use `--isolate-lifecycle` with `protected_file` credentials instead.
   Before sending acceptance requests, verify the running process's executable
   resolves to the intended worktree binary, not merely that the launch command
   named it. An installed-binary re-execution is not worktree acceptance.
4. Run the e2e against that binary. Record sanitized evidence on the same
   branch.
5. If it fails: change code, rebuild locally, re-run. Push commits to the
   draft PR. Do not merge. Do not cut a signed CLI. Do not Pearl-apply.
6. Four-lane audits (code, security, architecture, adversarial verifier; Claude subagents or GLM via pi, see `AGENTS.md` merge rules) run **once**, on the freeze diff, after
   the lab e2e PASSes and `pr-reviewer` passes on the freeze head (see the
   freeze order below). Not per commit. Not on an incomplete slice.
7. Mark the PR ready once the lab e2e PASSes (the reviewer skips drafts). It
   lands only when the campaign checklist in the PR body is green. CI green is
   not the merge gate.

### Loop B — production land (once)

Goal: the binary buyers (or a serving canary) will actually run is reviewed
`main`, signed, and confirmed — not rediscovered.

1. Squash-merge the campaign PR (antfleet-ops approve, Augustas11 merge,
   required checks green).
2. Cut **one** signed candidate that includes the whole campaign. Update
   `docs/releases/cli-release-train.md` in that cut, not after every CLI-row
   merge during Loop A.
3. If the gate needs packaged identity (compat-set, Sparkle, launchd install,
   KVS-01a PASS, CB enable-gate): install that candidate on the Studio and run
   the **confirmation** e2e. This is not a new discovery loop. A fail here
   reopens the same campaign PR (or a hotfix on a branch from that tag), it
   does not start a fresh “next slice” from `origin/main`.
4. Pearl coordinator/gateway: one cut of current `main` after the campaign
   lands, if the campaign needs live `api.malibu.tech`. Prefer Loop A against
   a local coordinator/gateway when the bug is CLI-side.
5. A change the lab proved (correctness checks pass, gain measured, audit
   clean) ships enabled by default (AGENTS.md rule 11). No default-off flag
   and no separate operator enable gate; bound the risk in code instead.

## When a packaged CLI is required

Packaged / signed identity is required for Loop B confirmation and for any
enable gate that says so (KVS-01a, SPEC-038 canary, Sparkle updater, launchd
install). It is **not** required to learn whether a scheduler change scales,
whether a parser recovers Qwen markup, or whether a disk-tier smoke hits.

| Question | Binary |
|---|---|
| Does this code path work / scale / parse? | Local `swift build -c release` on the Studio, isolated port |
| May we enable / canary / promote? | Signed candidate whose SHA is in the evidence |

A worktree binary is valid lab evidence. It is not an enable path and not a
fleet path.

Off-train lab packages (`acceptance-candidate.yml` on the campaign branch)
are allowed when the confirmation gate needs a signature but `main` must not
move yet. Never promote those tags. Never swap live 8080 with them unless the
operator wrote that this campaign is a live canary.

## Campaign PR body

Open as draft. Title names the campaign, not the first slice
(`feat/spec038-studio-cb-scale`, not `docs/msb-harness-only`). Include:

```text
Campaign: <one sentence>
Lab binary: Studio local release build | off-train package <tag>
Lab target: isolated 127.0.0.1:<port> (live 8080 untouched: yes/no)
E2E command: <exact>
Lab result: PASS / FAIL / in progress
Freeze audit: not started | done (record kept privately, never in this public PR)
Ready to land: no until lab PASS + pr-reviewer SUCCESS + freeze audit
Buyer flags in this PR: unchanged / listed
```

Ready-for-review means lab PASS. Ready to land means lab PASS, `pr-reviewer`
`SUCCESS` on the freeze head, and the freeze audit. Never arm auto-merge on a
campaign PR.

Order at freeze: mark the PR ready, get `pr-reviewer` `SUCCESS` on the freeze
head (fix its findings first), then run the 4-lane audit on that exact SHA.
Any later commit with code changes needs a delta audit of those commits and a
fresh `pr-reviewer` result before merge (see `AGENTS.md`). A base-only
"Update branch" merge needs only the fresh `pr-reviewer` result and CI.

If the freeze diff is too large for the reviewer or carries binary evidence
(such as `.gz`), the bot cannot pass it: it lands by `AGENTS.md` break-glass
with a hand review. Keep `.gz` evidence out of the code PR where possible.

Evidence-only markdown after the code has already landed (runbook, decision
log) lands by its own small PR: `main` is protected and accepts no direct
pushes.

## What one campaign may include

Everything needed to close that e2e, even if it touches CLI + coordinator +
gateway + harness + evidence docs. Split only when a change is a different
campaign (unrelated OpenRouter catalog row, billing schema, fleet promote).

Do not stack PRs inside a campaign. Push more commits. Do not hold the
campaign behind an unrelated PR; rebase onto `origin/main` as needed.

## Studio ownership

One live campaign owns the box. Other sessions may use a different isolated
port only when they will not SIGKILL, reinstall, or steal the live 8080
lease. Check `live.malibu.provider` and the other session’s draft PR before
any `kill`.

## Forbidden (the wait loop)

- Identify next slice → PR → audit → merge → wait CI → cut CLI → install →
  e2e → new branch → new PR.
- Fresh worktree from `origin/main` after every Studio finding.
- Cutting a signed CLI because a CLI-row PR merged.
- Applying the Pearl serial-ship rule to hardware campaigns.
- Swapping `live.malibu.provider` with a worktree binary.
- Flipping buyer canary flags from a lab PASS.
- Claiming an enable gate green on an unpackaged binary.

## Still serial on purpose

- Pearl catalog T0 (#608 Llama → ledger → promote → dual-file → #609).
- Money-path billing, auth, receipts, buyer-exposed trust-tier labels.
- Fleet CLI promotion (`binaryVersion`, `latest_binary_version`, autoupdate).
- Buyer canary / slot raises.
- Red `spec-index` / `check`.
- Admin-merge / review bypass.
