#!/usr/bin/env bash
#
# CI path-gate detector.
#
# Emits ten booleans that gate jobs and dist-tooling shards in
# .github/workflows/ci.yml:
#   swift           -> true when either cli_swift or app_swift is true
#   cli_swift       -> SwiftPM CLI test shards, BYOM journeys, locked SwiftPM resolve
#   app_swift       -> Malibu.app XcodeGen tests and macOS recovery checks
#   release_compile -> 16-minute macOS Release CLI compile & qualification isolation
#   code            -> spec-index and the Swift settlement steps
#   dist            -> dist-tooling python1/python2/release/deploy shards
#   catalog         -> dist-tooling catalog shard
#   ops             -> dist-tooling ops shard (scripts/ops test suites)
#   version_only    -> fast-path for version-only staging PRs
#   catalog_only    -> fast-path for catalog-only release PRs
#
# Usage: ci-detect-changed-paths.sh <base_sha> <head_sha>
# Prints "name=<bool>" lines to stdout, appends the same to $GITHUB_OUTPUT
# when set, and writes a human summary to $GITHUB_STEP_SUMMARY when set.
#
# SAFETY — this gate must never skip a job a real change depends on:
#   * FAIL OPEN: any inability to resolve the diff (missing/zero/unknown SHA,
#     git error) leaves EVERY boolean true so every gated job still runs.
#   * RENAME SAFE: `--no-renames` surfaces a move as delete+add so the
#     pre-image path (e.g. a Swift file renamed out of phase3-binary) is never
#     hidden behind an exempt destination.
#   * NUL SAFE: `-z` disables git's C-quoting of unusual/Unicode paths, which
#     would otherwise defeat the phase3-binary/* glob; parsed via read -d ''.
#   * The Swift suites load shared cross-language fixtures that live OUTSIDE
#     phase3-binary (kept in sync with the parity tests below); those specific
#     fixture directories are part of the swift gate.
#   * dist, catalog and ops are deny-lists: a path skips a shard only when it
#     is in an area that shard is known not to read. Any other path, including
#     a new top-level directory, runs it. test-ci-detect-changed-paths.sh scans
#     the shard sources for repo paths they read and fails if one is exempt.
#   * A deleted path (a rename is a delete plus an add) never skips a dist,
#     catalog or ops shard: a test may require the file to exist.
set -euo pipefail

base="${1:-}"
head="${2:-}"

swift=true
cli_swift=true
app_swift=true
release_compile=true
code=true
dist=true
catalog=true
ops=true
version_only=false
catalog_only=false
zero="0000000000000000000000000000000000000000"
matched_swift=0
matched_cli_swift=0
matched_app_swift=0
matched_release_compile=0
matched_code=0
matched_dist=0
matched_catalog=0
matched_ops=0
total=0

# The macOS runners use a case-INSENSITIVE filesystem, so a path added on
# case-sensitive Linux as `Phase3-binary/...swift` folds into the real
# `phase3-binary` tree on checkout and is built by swift-tests. Match paths
# ASCII-case-insensitively so such a change still trips the Swift gate. This is
# fail-safe for the docs gate too: a case variant of a doc path stays a skip.
shopt -s nocasematch

# docs/ paths that a dist, catalog or ops test (or a script one runs) reads.
# A change under these runs the Linux dist shards even though `code` treats
# docs/ as documentation. The detector self-test scans the repo for docs/
# references and fails when one is missing here.
docs_read() {
  case "$1" in
    docs/adrs/*|docs/agent-onboarding/*|docs/decision-log.md|docs/design/*|docs/evidence/*|\
    docs/legacy/*|docs/notes/*|docs/provider-economics.md|docs/releases/*|\
    docs/reports/*|docs/research/*|docs/runbooks/*|\
    docs/spec-governance-foundation.md|docs/spec-history/*|docs/testing/*|\
    docs/using-macprovider-with-openai-sdk.md) return 0 ;;
  esac
  return 1
}

# Root Markdown files whose contents or presence a non-doc test reads
# (tests use AGENTS.md as the repo-root marker). README.md existence is
# checked by verify-agent-onboarding-skill.py, never its contents, and
# any deletion/rename already forces dist/catalog/ops=true via deleted=1.
root_md_read() {
  case "$1" in
    AGENTS.md|CLAUDE.md|SECURITY.md) return 0 ;;
  esac
  return 1
}

# Files under phase3-binary/app/ that a Linux dist or ops shard reads
# (entitlements, build inputs, capabilities manifest, payout-signer, Qwen
# system prompt). Ordinary Malibu Swift sources and XCTest files are not
# read by any Linux dist/catalog/ops shard.
app_dist_read() {
  case "$1" in
    phase3-binary/app/project.yml|\
    phase3-binary/app/Package.resolved|\
    phase3-binary/app/Malibu.entitlements|\
    phase3-binary/app/MalibuLocal.entitlements|\
    phase3-binary/app/Sources/Malibu/Info.plist|\
    phase3-binary/app/Sources/Malibu/Resources/malibu-qwen-system.mjs|\
    phase3-binary/app/Sources/Malibu/Resources/MalibuModelCapabilities.json|\
    phase3-binary/app/Sources/Malibu/Resources/payout-signer/*|\
    phase3-binary/app/*.test.mjs|\
    phase3-binary/app/*/test_*.mjs|\
    phase3-binary/app/*/test-*.mjs|\
    phase3-binary/app/test_*.mjs|\
    phase3-binary/app/test-*.mjs)
      return 0 ;;
  esac
  return 1
}

# True when the path cannot change a Linux dist shard: ordinary Malibu.app
# Swift/test files, root Markdown no test reads (including in-place README.md
# edits), and the docs/ pages no test reads.
dist_exempt() {
  case "$1" in
    phase3-binary/app/*) app_dist_read "$1" && return 1; return 0 ;;
    docs/*) docs_read "$1" && return 1; return 0 ;;
    */*) return 1 ;;
    *.md) root_md_read "$1" && return 1; return 0 ;;
  esac
  return 1
}

# The catalog shard (decode-path digest, catalog/content release, static feed
# sync, pricing preflight, autotune gate matrix, Swift fixture keys) reads the
# catalog, Swift sources, scripts, ops keys, specs and policy.
# It does not read the Malibu app or the Swift tests, except the one test file
# whose fixture keys check-catalog-swift-fixtures.py compares to the catalog.
catalog_exempt() {
  case "$1" in
    phase3-binary/Tests/macprovider-cliTests/AutotuneRecommendTests.swift) return 1 ;;
    phase3-binary/app/*|phase3-binary/Tests/*) return 0 ;;
  esac
  dist_exempt "$1"
}

# The ops shard (scripts/ops/test-*) clones this repository and runs the ops
# entry points against it, so it reads scripts/, ops/, catalog/dist/Package
# files, specs, runbooks, and CoordinatorClient.swift (binaryVersion).
# Ordinary Swift sources and XCTest files are not read by scripts/ops/*.
ops_exempt() {
  case "$1" in
    phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift|\
    phase3-binary/Sources/macprovider-cli/AutotuneCatalog.generated.swift|\
    phase3-binary/Sources/macprovider-cli/DecodePathIdentity.generated.swift)
      return 1 ;;
    phase3-binary/Sources/*|phase3-binary/Tests/*)
      return 0 ;;
  esac
  dist_exempt "$1"
}

classify() {
  # Reads NUL-delimited `git diff --name-status -z` records (status, path)
  # on stdin; sets the gates and counters.
  local f status deleted hit_swift
  swift=false
  cli_swift=false
  app_swift=false
  release_compile=false
  code=false
  dist=false
  catalog=false
  ops=false
  while IFS= read -r -d '' status && IFS= read -r -d '' f; do
    [ -n "$f" ] || continue
    case "$status" in D*) deleted=1 ;; *) deleted=0 ;; esac
    total=$((total + 1))
    hit_swift=0
    case "$f" in
      # Catalog provenance pin is only read by check-catalog-matches-malibu-core.py
      # (Ubuntu catalog-provenance job) and Python tests — no Swift target reads it.
      phase3-binary/catalog/malibu-core-source.txt)
        ;;
      # Malibu.app-only paths: run malibu-app-tests, skip CLI SwiftPM shards,
      # BYOM journeys, and locked SwiftPM resolve (#2739).
      phase3-binary/app/*|scripts/install-pinned-xcodegen.sh|\
      scripts/resolve-app-packages.sh|scripts/verify-app-package-lock.py)
        app_swift=true
        matched_app_swift=$((matched_app_swift + 1))
        hit_swift=1 ;;
      # Shared sources imported by phase3-binary/app/project.yml, dist/install.sh
      # and recovery tests run in malibu-app-tests, shared cross-language fixtures
      # read by both CLI tests and MalibuTests (test/fixtures/*, testdata/*), plus
      # workflow, Makefile, .gitattributes, and this detector: run BOTH cli_swift
      # and app_swift. test-ci-detect-changed-paths.sh parses project.yml to verify
      # every ../Sources/* and ../dist/* import stays covered here.
      phase3-binary/Sources/MalibuIPCProtocol/*|\
      phase3-binary/Sources/macprovider-cli/WarmSetConfigText.swift|\
      phase3-binary/Sources/MacProviderCore/LocalUsageStore.swift|\
      phase3-binary/Sources/MacProviderCore/LocalAPIKeyStore.swift|\
      phase3-binary/Sources/MacProviderCore/EHBP/*|\
      phase3-binary/dist/*|test/fixtures/*|testdata/*|\
      Makefile|.gitattributes|.github/workflows/ci.yml|\
      scripts/ci-detect-changed-paths.sh)
        cli_swift=true
        app_swift=true
        matched_cli_swift=$((matched_cli_swift + 1))
        matched_app_swift=$((matched_app_swift + 1))
        hit_swift=1 ;;
      # Remaining phase3-binary paths (routine CLI sources, CLI tests, Package.swift,
      # Package.resolved, catalog): run cli_swift only; Malibu.app does not import them.
      phase3-binary/*)
        cli_swift=true
        matched_cli_swift=$((matched_cli_swift + 1))
        hit_swift=1 ;;
      # CLI-only Swift fixtures, harnesses, and scripts: run cli_swift jobs
      # (swift-test-shard, swift-journeys, swift-package-lock). Keep this list
      # in sync with phase3-binary/Tests; test-ci-detect-changed-paths.sh fails
      # if a Swift test reads a repo path this list does not cover.
      test/e2e/byom/*|\
      docs/research/spec048-r015/policy-template.json|\
      docs/research/spec048-r015/glm53-flash-r015-v2/policy.json|\
      docs/evidence/glm53-flash-t4-2026-10-17/README.md|\
      scripts/*.swift|scripts/fixtures/*|scripts/tests/fixtures/*|\
      scripts/lab/1690-m6/testdata/*|scripts/lab/dsv4/dsv4-dspark-requests.json|\
      scripts/lab/cb-studio/gemma4-12b-mtp/*|\
      scripts/lab/privacy-class-beta/extract-primary-evidence.py|\
      scripts/ci-swift-test-shard.py|scripts/ci-spm-mtime-cache.py|\
      scripts/test-malibu-sparkle-generator-integration.sh|\
      scripts/test-malibu-sparkle-validator-integration.sh|\
      scripts/generate-malibu-appcast.sh|\
      scripts/verify-swift-package-lock.sh|scripts/test-byom-discovery-journey.sh|\
      scripts/build-byom-discovery-journey-result.py|scripts/byom_journey_evidence.py|\
      scripts/capture-byom-journey-evidence.py|scripts/preflight-signed-journey-promotion.py|\
      scripts/sign-journey-result.py|scripts/validate-signed-journey-result.py|\
      scripts/promote-signed-journey-result.py|scripts/check_spec_governance.py|\
      scripts/build-local-consumer-endpoint-journey-result.py|\
      scripts/native_mtp_journey_evidence.py|scripts/pool_promotion_transition.py|\
      scripts/privacy_class_beta_journey_evidence.py|\
      scripts/check_mlx_core_streams.py|scripts/read_swiftpm_pins.py)
        cli_swift=true
        matched_cli_swift=$((matched_cli_swift + 1))
        hit_swift=1 ;;
    esac
    if [ "$hit_swift" = 1 ]; then
      swift=true
      matched_swift=$((matched_swift + 1))
    fi
    case "$f" in
      # Gate swift-package-lock's 18-minute macOS Release compile on PRs:
      # run on Package.swift / Package.resolved, CLI entry / LAB-isolation /
      # version-staging files, build/workflow/lock scripts, and unknown paths.
      # Routine CLI PRs run fast locked resolve (~1m) on PR and full `-c release`
      # compile on `push` to `main` (and release tags).
      phase3-binary/Package.swift|phase3-binary/Package.resolved|\
      phase3-binary/Sources/macprovider-cli/MacProviderCLI.swift|\
      phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift|\
      phase3-binary/Sources/*NativeMTP*|phase3-binary/Sources/*/*NativeMTP*|\
      phase3-binary/Sources/*Lab*|phase3-binary/Sources/*/*Lab*|\
      Makefile|.gitattributes|.github/workflows/ci.yml|\
      scripts/ci-detect-changed-paths.sh|scripts/verify-swift-package-lock.sh)
        release_compile=true
        matched_release_compile=$((matched_release_compile + 1)) ;;
      phase3-binary/*|docs/*|ops/*|specs/*|schemas/*|security/*|scripts/*|test/*|testdata/*|*.md) : ;;
      *)
        release_compile=true
        matched_release_compile=$((matched_release_compile + 1)) ;;
    esac
    case "$f" in
      # spec-015-acceptance is skipped only for documentation-only PRs: the
      # docs/ tree and root-level Markdown. ANY file nested in a directory —
      # including a nested *.md that could be a test fixture — is significant.
      docs/*) : ;;
      */*) code=true; matched_code=$((matched_code + 1)) ;;
      *.md) : ;;
      *) code=true; matched_code=$((matched_code + 1)) ;;
    esac
    if [ "$deleted" = 1 ] || ! dist_exempt "$f"; then dist=true; matched_dist=$((matched_dist + 1)); fi
    if [ "$deleted" = 1 ] || ! catalog_exempt "$f"; then catalog=true; matched_catalog=$((matched_catalog + 1)); fi
    if [ "$deleted" = 1 ] || ! ops_exempt "$f"; then ops=true; matched_ops=$((matched_ops + 1)); fi
  done
  # Fail closed on an empty diff (0 changed files): run every gated job.
  if [ "$total" -eq 0 ]; then
    swift=true
    cli_swift=true
    app_swift=true
    release_compile=true
    code=true
    dist=true
    catalog=true
    ops=true
  fi
}

# Strict version-only staging check (#2594): true ONLY when every changed file
# is an in-place modification (status M) of one of the version-staging files
# touched by `scripts/ops/cli-release.sh _stage-version` (plus Malibu
# Info.plist) AND every single +/- diff line in each file is a version-string
# edit. Any other file, deletion, addition, rename, or non-version diff line
# fails open (version_only=false) so full CI runs.
check_version_only() {
  local base_sha="$1" head_sha="$2" diff_file="$3"
  local status f count=0 line pat bad=0
  local files=()
  while IFS= read -r -d '' status && IFS= read -r -d '' f; do
    [ -n "$f" ] || continue
    count=$((count + 1))
    [ "$status" = "M" ] || return 1
    case "$f" in
      phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift|\
      ops/coordinator-policy/latest-binary-version.txt|\
      phase3-binary/app/Sources/Malibu/Info.plist)
        files+=("$f") ;;
      *) return 1 ;;
    esac
  done <"$diff_file"
  [ "$count" -gt 0 ] || return 1
  for f in "${files[@]}"; do
    case "$f" in
      phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift)
        pat='^[+-][[:space:]]*static let binaryVersion[[:space:]]*=[[:space:]]*"[0-9]+\.[0-9]+\.[0-9]+"[[:space:]]*$' ;;
      ops/coordinator-policy/latest-binary-version.txt)
        pat='^[+-][0-9]+\.[0-9]+\.[0-9]+[[:space:]]*$' ;;
      phase3-binary/app/Sources/Malibu/Info.plist)
        pat='^[+-][[:space:]]*<string>[0-9]+(\.[0-9]+)*</string>[[:space:]]*$' ;;
      *) return 1 ;;
    esac
    local saw_change=0
    while IFS= read -r line; do
      case "$line" in
        '+++'*|'---'*) continue ;;
        '+'*|'-'*)
          saw_change=1
          if ! printf '%s\n' "$line" | grep -Eq "$pat"; then
            bad=1
            break
          fi ;;
      esac
    done < <(git diff --unified=0 --no-renames "$base_sha" "$head_sha" -- "$f" 2>/dev/null)
    [ "$bad" = 0 ] && [ "$saw_change" = 1 ] || return 1
  done
  return 0
}

# Strict catalog-only PR check: true ONLY when every changed file is a
# non-deleted addition/modification (status M or A) inside the catalog release
# surface (catalog/autotune, dist/static, generated Swift/Go catalog bindings,
# release/evidence docs, or the malibu-core source pin a catalog sync PR bumps
# with the trees) AND at least one catalog/static file changed.
# Any other path or deletion fails open (catalog_only=false).
check_catalog_only() {
  local diff_file="$1" status f count=0 saw_catalog=0
  while IFS= read -r -d '' status && IFS= read -r -d '' f; do
    [ -n "$f" ] || continue
    count=$((count + 1))
    case "$status" in
      M|A) ;;
      *) return 1 ;;
    esac
    case "$f" in
      phase3-binary/catalog/autotune/*|phase3-binary/dist/static/*)
        saw_catalog=1 ;;
      phase3-binary/Sources/macprovider-cli/AutotuneCatalog.generated.swift|\
      phase3-binary/catalog/malibu-core-source.txt|\
      docs/releases/*|docs/evidence/*) ;;
      *) return 1 ;;
    esac
  done <"$diff_file"
  [ "$count" -gt 0 ] && [ "$saw_catalog" = 1 ]
}

if [ -n "$base" ] && [ -n "$head" ] && [ "$base" != "$zero" ] \
   && git cat-file -e "${base}^{commit}" 2>/dev/null \
   && git cat-file -e "${head}^{commit}" 2>/dev/null; then
  tmp="$(mktemp)"
  # NUL-delimited output cannot be held in a shell variable; stream via file.
  if git diff --no-renames -z --name-status "$base" "$head" >"$tmp" 2>/dev/null; then
    classify <"$tmp"
    if check_version_only "$base" "$head" "$tmp"; then
      version_only=true
    elif check_catalog_only "$tmp"; then
      catalog_only=true
    fi
    resolved=yes
  else
    resolved=no
  fi
  rm -f "$tmp"
else
  resolved=no
fi

outputs="$(printf 'swift=%s\ncli_swift=%s\napp_swift=%s\nrelease_compile=%s\ncode=%s\ndist=%s\ncatalog=%s\nops=%s\nversion_only=%s\ncatalog_only=%s' \
  "$swift" "$cli_swift" "$app_swift" "$release_compile" "$code" "$dist" "$catalog" "$ops" "$version_only" "$catalog_only")"
printf '%s\n' "$outputs"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  printf '%s\n' "$outputs" >>"$GITHUB_OUTPUT"
fi
verdict() { [ "$1" = true ] && echo run || echo skip; }
if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### CI path-gate"
    echo ""
    echo "- diff resolved: ${resolved}"
    echo "- changed files: ${total}"
    echo "- version-only staging fast-path: **${version_only}**"
    echo "- catalog-only release fast-path: **${catalog_only}**"
    echo "- swift (any): **$(verdict "$swift")** (matched ${matched_swift})"
    echo "- cli_swift (SwiftPM shards, journeys, lock): **$(verdict "$cli_swift")** (matched ${matched_cli_swift})"
    echo "- app_swift (Malibu.app tests, recovery): **$(verdict "$app_swift")** (matched ${matched_app_swift})"
    echo "- release_compile (SwiftPM Release isolation): **$(verdict "$release_compile")** (matched ${matched_release_compile})"
    echo "- spec-index / Swift settlement: **$(verdict "$code")** (matched ${matched_code})"
    echo "- dist-tooling python, release, deploy: **$(verdict "$dist")** (matched ${matched_dist})"
    echo "- dist-tooling catalog: **$(verdict "$catalog")** (matched ${matched_catalog})"
    echo "- dist-tooling ops: **$(verdict "$ops")** (matched ${matched_ops})"
  } >>"$GITHUB_STEP_SUMMARY"
fi
