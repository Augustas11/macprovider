#!/usr/bin/env bash
#
# Regression coverage for scripts/ci-detect-changed-paths.sh.
#
# Guards the load-bearing money-path CI gate against silent regressions:
# rename hiding, NUL/quoted-path bypass, external shared-fixture coverage,
# docs-only skipping, the dist/catalog/ops shard deny-lists, and fail-open
# behaviour. Runs on ubuntu in the `changes`
# job itself, so a broken detector fails that job and blocks merge.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
DETECT="$SCRIPT_DIR/ci-detect-changed-paths.sh"
fail=0

cleanup_repo() {
  local repo="$1" trash
  [ -n "$repo" ] || return 0
  [ -e "$repo" ] || return 0
  trash="${repo}.delete.$$"
  chmod -R u+w "$repo" 2>/dev/null || true
  if mv "$repo" "$trash" 2>/dev/null; then
    repo="$trash"
  fi
  for _attempt in 1 2 3; do
    if rm -rf "$repo" 2>/dev/null; then
      return 0
    fi
    sleep 0.1
  done
  printf 'WARN | could not remove temporary repo %s\n' "$repo" >&2
}

# Run the detector against a base..head pair inside a throwaway repo built by
# the caller-supplied setup function, and assert on its swift=/code= output.
# An optional fifth argument lists further expected lines, for example
# "dist=false catalog=false ops=false".
assert_detect() {
  local desc="$1" setup="$2" want_swift="$3" want_code="$4" want_more="${5:-}"
  local repo base head out got_swift got_code kv extra_ok=1
  repo="$(mktemp -d)"
  (
    cd "$repo"
    git init -q
    git config user.email t@example.com
    git config user.name t
    git config commit.gpgsign false
  )
  base="$(cd "$repo" && "$setup")"
  head="$(cd "$repo" && git rev-parse HEAD)"
  out="$(cd "$repo" && GITHUB_OUTPUT="" GITHUB_STEP_SUMMARY="" bash "$DETECT" "$base" "$head")"
  got_swift="$(printf '%s\n' "$out" | sed -n 's/^swift=//p')"
  got_code="$(printf '%s\n' "$out" | sed -n 's/^code=//p')"
  for kv in $want_more; do
    printf '%s\n' "$out" | grep -qxF "$kv" || extra_ok=0
  done
  if [ "$got_swift" = "$want_swift" ] && [ "$got_code" = "$want_code" ] && [ "$extra_ok" = 1 ]; then
    printf 'PASS | %-42s swift=%s code=%s %s\n' "$desc" "$got_swift" "$got_code" "$want_more"
  else
    printf 'FAIL | %-42s got %s want swift=%s code=%s %s\n' \
      "$desc" "$(printf '%s' "$out" | tr '\n' ' ')" "$want_swift" "$want_code" "$want_more"
    fail=1
  fi
  cleanup_repo "$repo"
}

commit_all() { git add -A && git commit -q -m "$1"; }

# --- scenarios -------------------------------------------------------------

setup_swift_only() {
  mkdir -p phase3-binary/Sources; echo x >phase3-binary/Sources/a.swift
  commit_all base >/dev/null; git rev-parse HEAD
  echo y >phase3-binary/Sources/a.swift; commit_all change >/dev/null
}
assert_detect "Swift-only PR (cli_swift only, skip app & ops & release)" setup_swift_only true true \
  "cli_swift=true app_swift=false release_compile=false dist=true catalog=true ops=false"

setup_docs_only() {
  mkdir -p docs; echo a >CHANGES.md; echo b >docs/guide.md
  commit_all base >/dev/null; git rev-parse HEAD
  echo a2 >CHANGES.md; echo b2 >docs/guide.md; commit_all change >/dev/null
}
assert_detect "docs-only PR (skip all)" setup_docs_only false false \
  "cli_swift=false app_swift=false release_compile=false dist=false catalog=false ops=false"

# HIGH: rename detection must not hide the Swift pre-image behind docs/.
setup_rename_swift_to_docs() {
  mkdir -p phase3-binary docs; echo x >phase3-binary/a.swift
  commit_all base >/dev/null; git rev-parse HEAD
  git mv phase3-binary/a.swift docs/a.swift; commit_all rename >/dev/null
}
assert_detect "rename phase3->docs (must run swift)" setup_rename_swift_to_docs true true

# HIGH: NUL/quoted Unicode path under phase3-binary must still match.
setup_unicode_swift() {
  mkdir -p phase3-binary; printf 'x\n' >"phase3-binary/café.swift"
  commit_all base >/dev/null; git rev-parse HEAD
  printf 'y\n' >"phase3-binary/café.swift"; commit_all change >/dev/null
}
assert_detect "unicode phase3 swift (must run swift)" setup_unicode_swift true true

# HIGH: shared cross-language fixtures the Swift suites read live outside
# phase3-binary; changing them must run swift-tests.
setup_external_fixture_testdata() {
  mkdir -p testdata/spec015; echo '{}' >testdata/spec015/v04_settlement_receipts.json
  commit_all base >/dev/null; git rev-parse HEAD
  echo '{"v":1}' >testdata/spec015/v04_settlement_receipts.json; commit_all change >/dev/null
}
assert_detect "root testdata fixture" setup_external_fixture_testdata true true

# The hermetic BYOM CLI onboarding harness is run by the Swift job via
# `make test-byom-e2e`; a harness-only edit must still gate the Swift job.
setup_byom_e2e_harness() {
  mkdir -p test/e2e/byom; echo x >test/e2e/byom/run-cli-onboarding-e2e.py
  commit_all base >/dev/null; git rev-parse HEAD
  echo y >test/e2e/byom/run-cli-onboarding-e2e.py; commit_all change >/dev/null
}
assert_detect "byom e2e harness (run swift)" setup_byom_e2e_harness true true

# The Swift test-shard runner decides which tests each shard runs; editing it
# must run the Swift jobs that execute it.
setup_swift_shard_runner() {
  mkdir -p scripts; echo x >scripts/ci-swift-test-shard.py
  commit_all base >/dev/null; git rev-parse HEAD
  echo y >scripts/ci-swift-test-shard.py; commit_all change >/dev/null
}
assert_detect "swift test-shard runner (run swift)" setup_swift_shard_runner true true

# Nested markdown (possible fixture) is significant -> runs code gate.
setup_nested_md() {
  mkdir -p specs/nested; echo a >specs/nested/fixture.md
  commit_all base >/dev/null; git rev-parse HEAD
  echo b >specs/nested/fixture.md; commit_all change >/dev/null
}
assert_detect "nested markdown fixture" setup_nested_md false true

# HIGH (r2): macOS is case-insensitive; a mixed-case phase3 path added on
# Linux folds into the real Swift tree on checkout and must run swift-tests.
setup_mixedcase_swift() {
  mkdir -p Phase3-binary/app; echo x >Phase3-binary/app/Bad.swift
  commit_all base >/dev/null; git rev-parse HEAD
  echo y >Phase3-binary/app/Bad.swift; commit_all change >/dev/null
}
assert_detect "mixed-case Phase3-binary (run swift)" setup_mixedcase_swift true true

# MEDIUM (r2): root .gitattributes can change how the Swift job's scripts are
# checked out (eol/filters); it must run swift-tests.
setup_gitattributes() {
  echo '* text=auto' >.gitattributes
  commit_all base >/dev/null; git rev-parse HEAD
  printf 'phase3-binary/dist/test/*.sh text eol=crlf\n' >>.gitattributes
  commit_all change >/dev/null
}
assert_detect "root .gitattributes (run swift)" setup_gitattributes true true

# #1920: scripts/ is matched file by file. A script the Swift job never reads
# skips swift; the ones it runs or imports still gate.
setup_script_only() {
  mkdir -p scripts; echo x >scripts/catalog-release.py
  commit_all base >/dev/null; git rev-parse HEAD
  echo y >scripts/catalog-release.py; commit_all change >/dev/null
}
assert_detect "script-only PR (skip swift)" setup_script_only false true

# Every repo path outside phase3-binary that a CLI Swift test reads, plus the
# scripts the CLI Swift jobs run, must trip cli_swift=true.
cli_swift_read_paths() {
  local root
  root="$(cd "$SCRIPT_DIR/.." && pwd)"
  {
    grep -rhoE 'appendingPathComponent\("(scripts|docs|test|testdata|ops|specs|schemas)/[^"\\]+"' \
      "$root/phase3-binary/Tests" 2>/dev/null |
      sed -E 's/^appendingPathComponent\("//; s/"$//'
    grep -rhoE '"\.\./\.\./\.\./[a-z][^"\\]*' "$root/phase3-binary/Tests" 2>/dev/null |
      sed -E 's#^"\.\./\.\./\.\./##'
    echo scripts/test-byom-discovery-journey.sh
    echo scripts/check_spec_governance.py
    echo docs/research/spec048-r015/policy-template.json
  } | sed -E 's#/$#/fixture.json#' | sort -u
}
# Every repo path outside phase3-binary that a MalibuTests test reads, plus
# the scripts malibu-app-tests invokes, must trip app_swift=true.
app_swift_read_paths() {
  local root
  root="$(cd "$SCRIPT_DIR/.." && pwd)"
  {
    grep -rhoE 'appendingPathComponent\("(scripts|docs|test|testdata|ops|specs|schemas)/[^"\\]+"' \
      "$root/phase3-binary/app/Tests" 2>/dev/null |
      sed -E 's/^appendingPathComponent\("//; s/"$//'
    echo scripts/install-pinned-xcodegen.sh
    echo scripts/resolve-app-packages.sh
    echo scripts/verify-app-package-lock.py
  } | sed -E 's#/$#/fixture.json#' | sort -u
}
cli_swift_read_paths >"${TMPDIR:-/tmp}/cli-swift-read-paths.$$"
while IFS= read -r read_path; do
  [ -n "$read_path" ] || continue
  setup_swift_read_path() {
    mkdir -p "$(dirname "$read_path")"; echo x >"$read_path"
    commit_all base >/dev/null; git rev-parse HEAD
    echo y >"$read_path"; commit_all change >/dev/null
  }
  # docs/ paths legitimately skip spec-015-acceptance (code=false).
  case "$read_path" in docs/*) want_code=false ;; *) want_code=true ;; esac
  assert_detect "CLI Swift-read path $read_path" setup_swift_read_path true "$want_code" "cli_swift=true"
done <"${TMPDIR:-/tmp}/cli-swift-read-paths.$$"
rm -f "${TMPDIR:-/tmp}/cli-swift-read-paths.$$"

app_swift_read_paths >"${TMPDIR:-/tmp}/app-swift-read-paths.$$"
while IFS= read -r read_path; do
  [ -n "$read_path" ] || continue
  setup_app_read_path() {
    mkdir -p "$(dirname "$read_path")"; echo x >"$read_path"
    commit_all base >/dev/null; git rev-parse HEAD
    echo y >"$read_path"; commit_all change >/dev/null
  }
  case "$read_path" in docs/*) want_code=false ;; *) want_code=true ;; esac
  assert_detect "App Swift-read path $read_path" setup_app_read_path true "$want_code" "app_swift=true"
done <"${TMPDIR:-/tmp}/app-swift-read-paths.$$"
rm -f "${TMPDIR:-/tmp}/app-swift-read-paths.$$"

# Every ../Sources/* and ../dist/* path imported by phase3-binary/app/project.yml
# must trip BOTH cli_swift=true and app_swift=true so shared CLI/App files can
# never drift out of the app_swift gate.
app_shared_project_paths() {
  local root
  root="$(cd "$SCRIPT_DIR/.." && pwd)"
  grep -oE '\.\./(Sources|dist)/[A-Za-z0-9_./-]+' "$root/phase3-binary/app/project.yml" 2>/dev/null |
    sed -E 's#^\.\./#phase3-binary/#' | sort -u |
    while IFS= read -r p; do
      if [ -d "$root/$p" ]; then echo "$p/Fixture.swift"; else echo "$p"; fi
    done
}
app_shared_project_paths >"${TMPDIR:-/tmp}/app-shared-paths.$$"
[ -s "${TMPDIR:-/tmp}/app-shared-paths.$$" ] || { echo "FAIL | project.yml shared-path scan found nothing"; fail=1; }
while IFS= read -r shared_path; do
  [ -n "$shared_path" ] || continue
  setup_shared_path() {
    mkdir -p "$(dirname "$shared_path")"; echo x >"$shared_path"
    commit_all base >/dev/null; git rev-parse HEAD
    echo y >"$shared_path"; commit_all change >/dev/null
  }
  assert_detect "App-shared path $shared_path" setup_shared_path true true "cli_swift=true app_swift=true"
done <"${TMPDIR:-/tmp}/app-shared-paths.$$"
rm -f "${TMPDIR:-/tmp}/app-shared-paths.$$"

# --- dist / catalog / ops shard gates ---------------------------------------

# One changed path, asserted against every gate named in $3.
assert_one_path() {
  local desc="$1" path="$2" want_swift="$3" want_code="$4" want_more="$5"
  setup_one_path() {
    mkdir -p "$(dirname "$path")"; echo x >"$path"
    commit_all base >/dev/null; git rev-parse HEAD
    echo y >"$path"; commit_all change >/dev/null
  }
  assert_detect "$desc" setup_one_path "$want_swift" "$want_code" "$want_more"
}

# docs/ pages no test reads skip every Linux dist shard; the release train and
# runbooks are read by the ops and release suites, so they run them.
assert_one_path "unread docs page (skip dist shards)" docs/operations/x.md false false \
  "cli_swift=false app_swift=false release_compile=false dist=false catalog=false ops=false"
assert_one_path "unread root markdown (skip dist shards)" NOTES-UNREAD.md false false \
  "cli_swift=false app_swift=false release_compile=false dist=false catalog=false ops=false"
assert_one_path "root README modified (skip dist shards)" README.md false false \
  "cli_swift=false app_swift=false release_compile=false dist=false catalog=false ops=false"
assert_one_path "docs/adrs change (run dist shards)" docs/adrs/ADR-004-unbypassable-guards.md false false \
  "cli_swift=false app_swift=false dist=true catalog=true ops=true"

# A deletion or rename never skips a dist shard: tests may need the file.
setup_readme_deleted() {
  echo a >README.md; mkdir -p docs; echo b >docs/unread.md
  commit_all base >/dev/null; git rev-parse HEAD
  git rm -q README.md docs/unread.md; commit_all delete >/dev/null
}
assert_detect "README.md deleted (run dist shards)" setup_readme_deleted false false \
  "dist=true catalog=true ops=true"
setup_agents_renamed() {
  echo a >AGENTS.md
  commit_all base >/dev/null; git rev-parse HEAD
  git mv AGENTS.md AGENT-GUIDE.md; commit_all rename >/dev/null
}
assert_detect "AGENTS.md renamed (run dist shards)" setup_agents_renamed false false \
  "dist=true catalog=true ops=true"
setup_unread_docs_deleted() {
  mkdir -p docs/operations; echo a >docs/operations/x.md
  commit_all base >/dev/null; git rev-parse HEAD
  git rm -q docs/operations/x.md; commit_all delete >/dev/null
}
assert_detect "unread docs page deleted (run dist)" setup_unread_docs_deleted false false \
  "dist=true catalog=true ops=true"
assert_one_path "release train (run dist shards)" docs/releases/cli-release-train.md false false \
  "dist=true catalog=true ops=true"
assert_one_path "runbook (run dist shards)" docs/runbooks/x.md false false \
  "dist=true catalog=true ops=true"
# Policy, ops, scripts, specs and new top-level paths run everything.
assert_one_path "coordinator policy latest version" ops/coordinator-policy/latest-binary-version.txt false true \
  "dist=true catalog=true ops=true"
assert_one_path "runbook command lib" scripts/ops/lib/runbook-commands.sh false true \
  "dist=true catalog=true ops=true"
assert_one_path "catalog script" scripts/catalog-release.py false true \
  "dist=true catalog=true ops=true"
assert_one_path "catalog content" phase3-binary/catalog/autotune/release.json true true \
  "dist=true catalog=true ops=true"
assert_one_path "generated catalog Swift" phase3-binary/Sources/macprovider-cli/AutotuneCatalog.generated.swift true true \
  "dist=true catalog=true ops=true"
assert_one_path "spec text" specs/SPEC-023-autotune.md false true \
  "dist=true catalog=true ops=true"
assert_one_path "unknown top-level dir" newtree/x.txt false true \
  "release_compile=true dist=true catalog=true ops=true"
# Shared cross-language fixtures read by both CLI tests and MalibuTests run both gates.
assert_one_path "testdata fixture (both cli & app)" testdata/spec047/pool_scoped_status_v1.json true true \
  "cli_swift=true app_swift=true release_compile=false dist=true catalog=true ops=true"
assert_one_path "test/fixtures fixture (both cli & app)" test/fixtures/swarm-hosted-requests.json true true \
  "cli_swift=true app_swift=true release_compile=false dist=true catalog=true ops=true"
# Ordinary Malibu.app Swift sources run only app_swift (skip cli_swift,
# release_compile, and Linux dist/catalog/ops shards). App build/security
# inputs and JS tests read/checked by Linux dist/ops tests still trigger dist/ops.
assert_one_path "Malibu app Swift (app_swift only)" phase3-binary/app/Sources/Malibu/App.swift true true \
  "cli_swift=false app_swift=true release_compile=false dist=false catalog=false ops=false"
assert_one_path "Malibu app project.yml (app + dist/ops)" phase3-binary/app/project.yml true true \
  "cli_swift=false app_swift=true release_compile=false dist=true catalog=false ops=true"
assert_one_path "Malibu app entitlements (app + dist/ops)" phase3-binary/app/Malibu.entitlements true true \
  "cli_swift=false app_swift=true release_compile=false dist=true catalog=false ops=true"
assert_one_path "Malibu app *.test.mjs (app + dist)" phase3-binary/app/Tests/MalibuTests/new-feature.test.mjs true true \
  "cli_swift=false app_swift=true release_compile=false dist=true catalog=false ops=true"
assert_one_path "Malibu app test_*.mjs (app + dist)" phase3-binary/app/Tests/MalibuTests/test_widget.mjs true true \
  "cli_swift=false app_swift=true release_compile=false dist=true catalog=false ops=true"
assert_one_path "Malibu app test-*.mjs (app + dist)" phase3-binary/app/Tests/MalibuTests/test-widget.mjs true true \
  "cli_swift=false app_swift=true release_compile=false dist=true catalog=false ops=true"
assert_one_path "verify-app-package-lock.py (app + dist)" scripts/verify-app-package-lock.py true true \
  "cli_swift=false app_swift=true release_compile=false dist=true catalog=true ops=true"
# Routine CLI source changes run cli_swift only (skip app_swift, ops, and
# 18-minute Release compile on PR; main push runs Release compile).
assert_one_path "CLI routine source (cli only, skip app/ops/release)" phase3-binary/Sources/macprovider-cli/Routine.swift true true \
  "cli_swift=true app_swift=false release_compile=false dist=true catalog=true ops=false"
assert_one_path "CLI entry MacProviderCLI.swift (triggers release)" phase3-binary/Sources/macprovider-cli/MacProviderCLI.swift true true \
  "cli_swift=true app_swift=false release_compile=true dist=true catalog=true ops=false"
assert_one_path "CoordinatorClient.swift (triggers release & ops)" phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift true true \
  "cli_swift=true app_swift=false release_compile=true dist=true catalog=true ops=true"
assert_one_path "ci-spm-mtime-cache.py (triggers cli_swift)" scripts/ci-spm-mtime-cache.py true true \
  "cli_swift=true app_swift=false release_compile=false dist=true catalog=true ops=true"
assert_one_path "Package.resolved (triggers release_compile)" phase3-binary/Package.resolved true true \
  "cli_swift=true app_swift=false release_compile=true dist=true catalog=true ops=true"
assert_one_path "Package.swift (triggers release_compile)" phase3-binary/Package.swift true true \
  "cli_swift=true app_swift=false release_compile=true dist=true catalog=true ops=true"
assert_one_path "Swift test (skip app, ops, catalog & release)" phase3-binary/Tests/macprovider-cliTests/XTests.swift true true \
  "cli_swift=true app_swift=false release_compile=false dist=true catalog=false ops=false"
# check-catalog-swift-fixtures.py (catalog2) reads this test's fixture keys.
assert_one_path "Swift fixture test (run catalog, skip app/ops/release)" phase3-binary/Tests/macprovider-cliTests/AutotuneRecommendTests.swift true true \
  "cli_swift=true app_swift=false release_compile=false dist=true catalog=true ops=false"

# Every docs/ page a non-doc file refers to must run the dist shards. Joined
# path forms ("docs" / "runbooks") count as references too.
docs_read_paths() {
  local root
  root="$(cd "$SCRIPT_DIR/.." && pwd)"
  git -C "$root" grep -hoIE "docs/[A-Za-z0-9_.-]+|[\"']docs[\"'] *[,/)] *[\"'][A-Za-z0-9_.-]+" -- \
      ':!docs' ':!*.md' ':!scripts/ci-detect-changed-paths.sh' \
      ':!scripts/tests/test-ci-detect-changed-paths.sh' |
    sed -E "s#[\"']docs[\"'] *[,/)] *[\"']#docs/#" | sort -u |
    while IFS= read -r p; do
      if [ -d "$root/$p" ]; then echo "$p/fixture.md"; elif [ -f "$root/$p" ]; then echo "$p"; fi
    done
}

# Files a shard runs: the seeds plus every script they name (one hop).
# hotfix-push.sh and its test match path patterns against fixture diffs and
# read no service file, so their pattern tables are not reads.
shard_sources() {
  local shard="$1" root seeds
  root="$(cd "$SCRIPT_DIR/.." && pwd)"
  case "$shard" in
    ops) seeds="$(cd "$root" && find scripts/ops -type f ! -name test-hotfix-push.sh \
           ! -name hotfix-push.sh ! -path '*/__pycache__/*')" ;;
    catalog) seeds="$(sed -n '/^test-dist-catalog:/,/^$/p' "$root/Makefile" |
           grep -oE '[A-Za-z0-9_./-]+\.(sh|py)' | sort -u)" ;;
  esac
  {
    printf '%s\n' $seeds
    (cd "$root" && grep -hoE 'scripts/[A-Za-z0-9_./-]+\.(sh|py|go)' $seeds 2>/dev/null)
  } | sort -u | while IFS= read -r p; do [ -f "$root/$p" ] && echo "$p"; done
}

# Paths in the exempt Swift trees (app and Swift tests)
# that a shard's non-comment source lines name.
shard_read_paths() {
  local root
  root="$(cd "$SCRIPT_DIR/.." && pwd)"
  shard_sources "$1" | while IFS= read -r f; do grep -vE '^[[:space:]]*#' "$root/$f" || true; done |
    grep -oE '(phase3-binary/app|phase3-binary/Tests)/[A-Za-z0-9_.-]+(/[A-Za-z0-9_.-]+)*' |
    sort -u | while IFS= read -r p; do
      if [ -d "$root/$p" ]; then echo "$p/fixture.json"; elif [ -f "$root/$p" ]; then echo "$p"; fi
    done
}

# Every root Markdown file a non-doc file names (not as the tail of a longer
# path such as phase7-verify/README.md) must run the dist shards, except
# README.md whose existence (never contents) is checked by
# verify-agent-onboarding-skill.py and guarded by the deletion rule above.
root_md_read_paths() {
  local root f
  root="$(cd "$SCRIPT_DIR/.." && pwd)"
  for f in "$root"/*.md; do
    f="$(basename "$f")"
    [ "$f" = "README.md" ] && continue
    if git -C "$root" grep -qIE "(^|[^A-Za-z0-9_./-])${f%.md}[.]md" -- \
        ':!docs' ':!*.md' ':!scripts/ci-detect-changed-paths.sh' \
        ':!scripts/tests/test-ci-detect-changed-paths.sh'; then
      echo "$f"
    fi
  done
}

scan_list="${TMPDIR:-/tmp}/dist-read-paths.$$"
root_md_read_paths >"$scan_list"
grep -qx AGENTS.md "$scan_list" || { echo "FAIL | root markdown scan did not find AGENTS.md"; fail=1; }
while IFS= read -r read_path; do
  [ -n "$read_path" ] || continue
  assert_one_path "root markdown read $read_path" "$read_path" false false \
    "dist=true catalog=true ops=true"
done <"$scan_list"
docs_read_paths >"$scan_list"
[ -s "$scan_list" ] || { echo "FAIL | docs reference scan found nothing"; fail=1; }
while IFS= read -r read_path; do
  [ -n "$read_path" ] || continue
  # The scan yields docs/<entry> only, never a Swift-read fixture below it.
  assert_one_path "docs read $read_path" "$read_path" false false \
    "dist=true catalog=true ops=true"
done <"$scan_list"
for shard in ops catalog; do
  shard_read_paths "$shard" >"$scan_list"
  [ -s "$scan_list" ] || { echo "FAIL | $shard read scan found nothing"; fail=1; }
  while IFS= read -r read_path; do
    [ -n "$read_path" ] || continue
    case "$read_path" in
      phase3-binary/*) want_swift=true ;;
      *) want_swift=false ;;
    esac
    assert_one_path "$shard read $read_path" "$read_path" "$want_swift" true "$shard=true"
  done <"$scan_list"
done
rm -f "$scan_list"

# --- version-only staging fast-path (#2594) ---------------------------------

setup_version_only_staging() {
  mkdir -p phase3-binary/Sources/macprovider-cli phase3-binary/app/Sources/Malibu ops/coordinator-policy
  printf 'enum CoordinatorClient {\n    static let binaryVersion = "1.8.307"\n}\n' \
    >phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift
  printf '1.8.306\n' >ops/coordinator-policy/latest-binary-version.txt
  printf '<dict>\n\t<string>1.8.307</string>\n</dict>\n' >phase3-binary/app/Sources/Malibu/Info.plist
  commit_all base >/dev/null; git rev-parse HEAD
  printf 'enum CoordinatorClient {\n    static let binaryVersion = "1.8.308"\n}\n' \
    >phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift
  printf '1.8.307\n' >ops/coordinator-policy/latest-binary-version.txt
  printf '<dict>\n\t<string>1.8.308</string>\n</dict>\n' >phase3-binary/app/Sources/Malibu/Info.plist
  commit_all stage >/dev/null
}
assert_detect "version-only staging PR" setup_version_only_staging true true "version_only=true"

setup_version_plus_swift_code() {
  mkdir -p phase3-binary/Sources/macprovider-cli
  printf 'enum CoordinatorClient {\n    static let binaryVersion = "1.8.307"\n    let x = 1\n}\n' \
    >phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift
  commit_all base >/dev/null; git rev-parse HEAD
  printf 'enum CoordinatorClient {\n    static let binaryVersion = "1.8.308"\n    let x = 2\n}\n' \
    >phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift
  commit_all sneak >/dev/null
}
assert_detect "binaryVersion + Swift code edit (fail open)" setup_version_plus_swift_code true true "version_only=false"

setup_version_plus_config_edit() {
  mkdir -p ops/coordinator-policy
  printf '1.8.306\n# note\n' >ops/coordinator-policy/latest-binary-version.txt
  commit_all base >/dev/null; git rev-parse HEAD
  printf '1.8.307\n# modified note\n' >ops/coordinator-policy/latest-binary-version.txt
  commit_all sneak >/dev/null
}
assert_detect "latest_binary_version + extra edit (fail open)" setup_version_plus_config_edit false true "version_only=false"

setup_version_plus_extra_file() {
  mkdir -p phase3-binary/Sources/macprovider-cli scripts
  printf 'static let binaryVersion = "1.8.307"\n' >phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift
  printf 'print(1)\n' >scripts/extra.py
  commit_all base >/dev/null; git rev-parse HEAD
  printf 'static let binaryVersion = "1.8.308"\n' >phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift
  printf 'print(2)\n' >scripts/extra.py
  commit_all extra >/dev/null
}
assert_detect "version edit + extra file (fail open)" setup_version_plus_extra_file true true "version_only=false catalog_only=false"

setup_catalog_only() {
  mkdir -p phase3-binary/catalog/autotune phase3-binary/dist/static phase3-binary/Sources/macprovider-cli
  echo '{}' >phase3-binary/catalog/autotune/release.json
  echo '{}' >phase3-binary/dist/static/rate-card.json
  echo '// gen' >phase3-binary/Sources/macprovider-cli/AutotuneCatalog.generated.swift
  commit_all base >/dev/null; git rev-parse HEAD
  echo '{"v":2}' >phase3-binary/catalog/autotune/release.json
  echo '{"v":2}' >phase3-binary/dist/static/rate-card.json
  echo '// gen 2' >phase3-binary/Sources/macprovider-cli/AutotuneCatalog.generated.swift
  commit_all catalog >/dev/null
}
assert_detect "catalog-only PR" setup_catalog_only true true "catalog_only=true version_only=false"

setup_catalog_plus_code() {
  mkdir -p phase3-binary/catalog/autotune scripts
  echo '{}' >phase3-binary/catalog/autotune/release.json
  echo 'print(1)' >scripts/helper.py
  commit_all base >/dev/null; git rev-parse HEAD
  echo '{"v":2}' >phase3-binary/catalog/autotune/release.json
  echo 'print(2)' >scripts/helper.py
  commit_all mixed >/dev/null
}
assert_detect "catalog + script edit (fail open)" setup_catalog_plus_code true true "catalog_only=false"

# A catalog sync from malibu-core bumps the source pin with the trees.
setup_catalog_sync_with_source_pin() {
  mkdir -p phase3-binary/catalog/autotune phase3-binary/dist/static
  echo '{}' >phase3-binary/catalog/autotune/release.json
  echo '{}' >phase3-binary/dist/static/rate-card.json
  printf '%040d\n' 1 >phase3-binary/catalog/malibu-core-source.txt
  commit_all base >/dev/null; git rev-parse HEAD
  echo '{"v":2}' >phase3-binary/catalog/autotune/release.json
  echo '{"v":2}' >phase3-binary/dist/static/rate-card.json
  printf '%040d\n' 2 >phase3-binary/catalog/malibu-core-source.txt
  commit_all sync >/dev/null
}
assert_detect "catalog sync + malibu-core source pin" setup_catalog_sync_with_source_pin true true "catalog_only=true version_only=false"

# The pin alone is not a catalog release (no catalog file changed) and does not
# trigger Swift builds (only catalog-provenance and Python tests read it).
setup_source_pin_only() {
  mkdir -p phase3-binary/catalog
  printf '%040d\n' 1 >phase3-binary/catalog/malibu-core-source.txt
  commit_all base >/dev/null; git rev-parse HEAD
  printf '%040d\n' 2 >phase3-binary/catalog/malibu-core-source.txt
  commit_all pin >/dev/null
}
assert_detect "malibu-core source pin alone (skip swift)" setup_source_pin_only false true \
  "cli_swift=false app_swift=false release_compile=false catalog_only=false"

# FAIL OPEN: an unresolvable base leaves every gate true (and version_only=false).
setup_fail_open() {
  mkdir -p scripts; echo x >scripts/a.sh
  commit_all base >/dev/null; git rev-parse HEAD
  echo y >scripts/a.sh; commit_all change >/dev/null
}
# Deliberately pass a bogus base SHA to force the fail-open branch.
_repo="$(mktemp -d)"
(
  cd "$_repo"; git init -q; git config user.email t@e; git config user.name t
  git config commit.gpgsign false
  mkdir -p scripts; echo x >scripts/a.sh
  git add -A && git commit -qm base
)
_head="$(cd "$_repo" && git rev-parse HEAD)"
_rc=0
_out="$(cd "$_repo" && GITHUB_OUTPUT="" GITHUB_STEP_SUMMARY="" bash "$DETECT" "deadbeefdeadbeefdeadbeefdeadbeefdeadbeef" "$_head")" || _rc=$?
if [ "$_rc" -eq 0 ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^swift=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^cli_swift=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^app_swift=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^release_compile=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^code=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^dist=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^catalog=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^ops=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^version_only=//p')" = "false" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^catalog_only=//p')" = "false" ]; then
  echo "PASS | fail-closed on unknown base              all gates true, fast-paths false"
else
  echo "FAIL | fail-closed on unknown base rc=$_rc -> $_out"; fail=1
fi
# FAIL CLOSED: an empty diff (base == head, 0 changed files) must also run everything.
_rc=0
_out="$(cd "$_repo" && GITHUB_OUTPUT="" GITHUB_STEP_SUMMARY="" bash "$DETECT" "$_head" "$_head")" || _rc=$?
if [ "$_rc" -eq 0 ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^swift=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^cli_swift=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^app_swift=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^release_compile=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^code=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^dist=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^catalog=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^ops=//p')" = "true" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^version_only=//p')" = "false" ] && \
   [ "$(printf '%s' "$_out" | sed -n 's/^catalog_only=//p')" = "false" ]; then
  echo "PASS | fail-closed on empty diff                all gates true, fast-paths false"
else
  echo "FAIL | fail-closed on empty diff rc=$_rc -> $_out"; fail=1
fi
cleanup_repo "$_repo"

if [ "$fail" -ne 0 ]; then
  echo "ci-detect-changed-paths regression: FAILURES present" >&2
  exit 1
fi
echo "ci-detect-changed-paths regression: all scenarios passed"
