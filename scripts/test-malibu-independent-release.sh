#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
workflow="$root/.github/workflows/malibu-release.yml"
work="$(mktemp -d "${TMPDIR:-/tmp}/malibu-independent-release.XXXXXX")"
trap 'rm -rf "$work"' EXIT

python3 - "$workflow" <<'PY'
import pathlib
import re
import sys

text = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")

required = (
    "workflow_dispatch:",
    "operation:",
    "physical_acceptance_confirmed:",
    "environment: production-release",
    "app_tag=\"app-v${APP_VERSION}\"",
    "scripts/malibu-app-version.sh",
    "scripts/sign-malibu-sparkle-framework.sh",
    "codesign --verify --strict --verbose=2",
    "scripts/notarytool-submit-with-retry.sh",
    "xcrun stapler staple",
    "xcrun stapler validate",
    "scripts/verify-malibu-release-artifacts.sh",
    'actions/runs/$CANDIDATE_RUN_ID',
    '"workflow_id": workflow["id"]',
    '"path": ".github/workflows/malibu-release.yml"',
    '"event": "workflow_dispatch"',
    '"head_branch": "main"',
    '"conclusion": "success"',
    '"candidate_run_attempt": int(run_attempt)',
    "run-id: ${{ inputs.candidate_run_id }}",
    "test \"$PHYSICAL_ACCEPTANCE_CONFIRMED\" = true",
    "test \"$actual_sha\" = \"$EXPECTED_DMG_SHA256\"",
    '"sparkle_enabled": True',
    "Print :CFBundleIdentifier",
    "Print :CFBundleVersion",
    "Print :SUFeedURL",
    'git merge-base --is-ancestor "$SOURCE_COMMIT" refs/remotes/origin/main',
    'final-draft-cli.json',
    'immutable-release-by-id.json',
    'immutable-release-by-tag.json',
    'release.get("immutable") is not True',
    'asset.get("digest") != expected_digests',
    "--latest=false",
    "-F draft=false -F prerelease=false -f make_latest=false",
)
for item in required:
    if item not in text:
        raise SystemExit(f"independent Malibu release workflow is missing: {item}")

dispatch_inputs = text.split("\n    inputs:\n", 1)[1].split("\npermissions:\n", 1)[0]
for forbidden_input in ("cli_tag", "cli_version", "cli_sha256", "cli_archive_sha256"):
    if re.search(rf"^\s+{re.escape(forbidden_input)}:", dispatch_inputs, flags=re.MULTILINE):
        raise SystemExit(f"standalone Malibu release workflow must not couple {forbidden_input}")

build = text.split("\n  build_candidate:\n", 1)[1].split("\n  sign_candidate:\n", 1)[0]
sign = text.split("\n  sign_candidate:\n", 1)[1].split("\n  publish:\n", 1)[0]
publish = text.split("\n  publish:\n", 1)[1]

if "secrets." in build or "contents: write" in build:
    raise SystemExit("unprotected Malibu build job has secrets or write permission")
if "contents: write" in sign:
    raise SystemExit("candidate signer must not have release publication permission")
if (
    "    runs-on: macos-26\n" not in build
    or "sudo xcode-select -s /Applications/Xcode_26.6.app/Contents/Developer" not in build
    or "Xcode_16.4" in build
):
    raise SystemExit("Malibu candidate build must run the pinned Swift 6.3 Xcode 26.6 toolchain")
if "contents: write" not in publish:
    raise SystemExit("publication job lacks explicit release permission")
for forbidden in (
    "swift build",
    "package.sh",
    "codesign --force --deep",
    "git push",
    "release-staged-version-policy.sh",
    "validate-malibu-release-cli-inputs.sh",
):
    if forbidden in text:
        raise SystemExit(f"independent Malibu workflow contains forbidden operation: {forbidden}")
for forbidden in ("xcodebuild", "codesign --force", "notarytool-submit-with-retry"):
    if forbidden in publish:
        raise SystemExit(f"publication must reuse candidate bytes, not run: {forbidden}")
# Malibu.app embeds the App Attest profile and signs with the derived
# entitlements after signing Sparkle.framework inside-out.
sparkle_sign = sign.find("scripts/sign-malibu-sparkle-framework.sh")
attest_prepare = sign.find("prepare-malibu-app-attest-signing.py prepare")
attest_codesign = sign.find('--entitlements "$malibu_entitlements"')
attest_verify = sign.find("prepare-malibu-app-attest-signing.py verify")
if min(sparkle_sign, attest_prepare, attest_codesign, attest_verify) < 0 or not (
    sparkle_sign < attest_prepare < attest_codesign < attest_verify
):
    raise SystemExit("candidate signer must sign Sparkle inside-out and embed/verify the App Attest profile around outer codesign")
if "MALIBU_APP_ATTEST_PROFILE_BASE64: ${{ secrets.MALIBU_APP_ATTEST_PROFILE_BASE64 }}" not in sign:
    raise SystemExit("candidate signer must receive the App Attest profile secret")
if "--entitlements phase3-binary/app/Malibu.entitlements" in text:
    raise SystemExit("Malibu outer codesign must use the profile-derived entitlements, not the bare base")
if publish.find("Reverify exact accepted bytes") > publish.find("Create and verify draft Malibu release"):
    raise SystemExit("candidate verification must precede draft creation")
if publish.find("Create and verify draft Malibu release") > publish.find("Publish only the revalidated draft"):
    raise SystemExit("draft verification must precede publication")
if 'test "$GITHUB_SHA" = "$SOURCE_COMMIT"' in publish:
    raise SystemExit("publication must not require main to remain frozen at the candidate commit")
if 'test "$(git rev-parse refs/remotes/origin/main)" = "$SOURCE_COMMIT"' in publish:
    raise SystemExit("publication must accept a tagged candidate still reachable from an advanced main")
if publish.count('cmp -s "$candidate/$asset"') != 2:
    raise SystemExit("draft and public sidecar bytes must match the accepted candidate")
make_public = publish.split("- name: Publish only the revalidated draft", 1)[1]
patch_position = make_public.find("gh api --method PATCH")
if patch_position < 0:
    raise SystemExit("verified Malibu draft must be made public by numeric-ID PATCH")
if 'releases/tags/$tag' in make_public[:patch_position]:
    raise SystemExit("REST tag lookup cannot discover the Malibu draft release")
if "actions/upload-artifact@v" in text or "actions/download-artifact@v" in text:
    raise SystemExit("artifact actions must remain commit-pinned")
if "Malibu/CLI marketing-version equality is required" in text:
    raise SystemExit("Malibu release workflow must not couple app and CLI marketing versions")

print("independent Malibu release workflow regression checks passed")
PY

validator="$root/scripts/validate-malibu-release-cli-inputs.sh"
valid_sha="$(printf 'a%.0s' {1..64})"
valid_archive_sha="$(printf 'b%.0s' {1..64})"
valid_cli_version="$(
  sed -nE 's/^[[:space:]]*static let binaryVersion = "([^"]+)".*$/\1/p' \
    "$root/phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift"
)"
valid_cli_tag="v$valid_cli_version"
policy_file="$work/release-policy.env"
bash "$root/scripts/release-staged-version-policy.sh" "$valid_cli_tag" > "$policy_file"
source "$policy_file"

run_validator() {
  if [[ "$MACPROVIDER_RELEASE_STAGED" == true ]]; then
    "$validator" "$@" \
      "--allow-previous-stable=$MACPROVIDER_RELEASE_PREVIOUS_STABLE_VERSION" \
      "--staged-candidate=$MACPROVIDER_RELEASE_CANDIDATE_VERSION"
  else
    "$validator" "$@"
  fi
}

run_validator "$valid_cli_tag" "$valid_cli_version" "$valid_sha" "$valid_archive_sha" >/dev/null

expect_failure() {
  if run_validator "$@" >/dev/null 2>&1; then
    echo "Malibu release CLI input validation unexpectedly succeeded: $*" >&2
    exit 1
  fi
}

expect_failure "$valid_cli_version" "$valid_cli_version" "$valid_sha" "$valid_archive_sha"
expect_failure v0.0.1 "$valid_cli_version" "$valid_sha" "$valid_archive_sha"
expect_failure "$valid_cli_tag" 0.0.1 "$valid_sha" "$valid_archive_sha"
expect_failure "$valid_cli_tag" "$valid_cli_version" "$(printf 'A%.0s' {1..64})" "$valid_archive_sha"
expect_failure "$valid_cli_tag" "$valid_cli_version" "${valid_sha%?}" "$valid_archive_sha"
expect_failure "$valid_cli_tag" "$valid_cli_version" "$valid_sha" "${valid_archive_sha}0"

echo "independent Malibu release CLI input validation checks passed"
