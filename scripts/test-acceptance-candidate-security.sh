#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
workflow="$root/.github/workflows/acceptance-candidate.yml"
metadata="$root/scripts/acceptance-candidate-metadata.py"
signer="$root/scripts/sign-acceptance-candidate.sh"
keychain_helper="$root/scripts/acceptance-signing-keychain.sh"
source_guard="$root/scripts/verify-acceptance-candidate-source.sh"
remote_guard="$root/scripts/verify-acceptance-remote-state.sh"
provisioner="$root/scripts/provision-acceptance-signing-key.sh"
release_discovery="$root/scripts/build-release-discovery-head.py"
work="$(mktemp -d "${TMPDIR:-/tmp}/acceptance-security.XXXXXX")"
trap 'rm -rf "$work"' EXIT

fail() {
  printf '[test-acceptance-candidate-security] ERROR: %s\n' "$*" >&2
  exit 1
}

python3 - "$workflow" "$metadata" "$signer" "$keychain_helper" "$provisioner" "$root/schemas/acceptance-candidate-v1.schema.json" "$release_discovery" <<'PY'
import ast
import pathlib
import re
import sys

workflow = pathlib.Path(sys.argv[1]).read_text(encoding="utf-8")
metadata = pathlib.Path(sys.argv[2]).read_text(encoding="utf-8")
signer = pathlib.Path(sys.argv[3]).read_text(encoding="utf-8")
keychain_helper = pathlib.Path(sys.argv[4]).read_text(encoding="utf-8")
provisioner = pathlib.Path(sys.argv[5]).read_text(encoding="utf-8")
schema = __import__("json").loads(pathlib.Path(sys.argv[6]).read_text(encoding="utf-8"))
release_discovery = pathlib.Path(sys.argv[7])

if "\n  workflow_dispatch:\n" not in workflow or "\n  push:" in workflow:
    raise SystemExit("acceptance workflow must be manual dispatch only")
build = workflow.split("\n  build_candidate:\n", 1)[1].split("\n  sign_acceptance:\n", 1)[0]
protected = workflow.split("\n  sign_acceptance:\n", 1)[1]
# Both jobs run the Swift 6.3 build toolchain: the signer re-derives the
# toolchain record and cmp's it against the captured build record.
for job_name, job in (("candidate build", build), ("protected signer", protected)):
    if "    runs-on: macos-26\n" not in job:
        raise SystemExit(f"{job_name} must run on the macos-26 image")
    if "sudo xcode-select -s /Applications/Xcode_26.6.app/Contents/Developer" not in job:
        raise SystemExit(f"{job_name} must pin the reviewed Xcode 26.6 path")
    if "Xcode_16.4" in job or "/Applications/Xcode.app" in job:
        raise SystemExit(f"{job_name} must not select a retired or floating Xcode")
if "secrets." in build or "contents: write" in build or "environment:" in build:
    raise SystemExit("unprivileged candidate build gained a secret, write permission, or environment")
if "\n  build_pearl_linux:\n" in workflow:
    raise SystemExit("pure-Swift acceptance workflow must not define build_pearl_linux")
if "acceptance-candidate-metadata-${{ needs.build_candidate.outputs.candidate_commit }}" not in protected:
    raise SystemExit("protected signer must upload the lightweight acceptance-candidate-metadata artifact")
if "MACPROVIDER_PACKAGE_INCREMENTAL_BUILD=" not in build or "acceptance-spm-release-" not in build:
    raise SystemExit("build_candidate must cache SwiftPM Release build artifacts keyed on Package.resolved")
if build.count("steps.source.outputs.candidate_ref == 'refs/heads/main' && steps.source.outputs.candidate_commit == steps.source.outputs.control_commit") < 6:
    raise SystemExit("all build_candidate cache restore/save steps must be gated on main-reviewed commits to prevent cross-candidate cache poisoning")
if "go-version: '1.26.11'" not in build or "go-version-file:" in workflow:
    raise SystemExit("candidate build must pin Go 1.26.11 explicitly for the Tier-2 verifier")
for value in (
    "Seal the Tier-2 verifier toolchain",
    'source_root="$(go env GOROOT)"',
    "sudo test ! -e /private/var/macprovider-go-verifier",
    "sudo install -d -o root -g wheel -m 0755 /private/var/macprovider-go-verifier",
    'sudo cp -a "$source_root/." /private/var/macprovider-go-verifier/',
    "sudo chown -R root:wheel /private/var/macprovider-go-verifier",
    "sudo chmod -R go-w /private/var/macprovider-go-verifier",
    "sudo test -x /private/var/macprovider-go-verifier/bin/go",
    "CATALOG_RELEASE_REQUIRE_SEALED_GO_VERIFIER=1",
):
    if value not in build:
        raise SystemExit(f"candidate build does not seal the Tier-2 Go verifier: {value}")
if build.find("Seal the Tier-2 verifier toolchain") > build.find("Build candidate CLI compatibility set"):
    raise SystemExit("Tier-2 Go verifier is sealed after package.sh needs it")
if 'bash control/scripts/verify-app-build-inputs.sh "$CANDIDATE_COMMIT" candidate' not in build:
    raise SystemExit("candidate dependency pins must be checked by the main-owned verifier")
if re.search(r'(^|[\s"\'/])candidate/scripts/verify-', workflow, re.M):
    raise SystemExit("acceptance workflow executes a candidate-owned verifier as a guard")
if "environment: production-release" not in protected:
    raise SystemExit("protected signer lacks the production-release environment gate")
permissions = protected.split("    steps:\n", 1)[0]
if "contents: read" not in permissions or "actions: read" not in permissions or "contents: write" in permissions:
    raise SystemExit("protected signer permissions are not read-only")
for forbidden in ("gh release", "git push", "contents: write", "checksums.txt.sig", "/releases/", "releases/tags"):
    if forbidden in protected or forbidden in signer:
        raise SystemExit(f"acceptance signer contains a publication capability: {forbidden}")
if "ref: ${{ github.sha }}" not in protected:
    raise SystemExit("protected signer is not pinned to the main workflow commit")
if "Checkout candidate as untrusted build data" in protected or "bash candidate/" in protected:
    raise SystemExit("candidate code is checked out or executed in the protected signer")
for value in (
    "Setup Go for protected Tier-2 verifier",
    "go-version: '1.26.11'",
    "Seal the protected Tier-2 verifier toolchain",
    'source_root="$(go env GOROOT)"',
    "sudo test ! -e /private/var/macprovider-go-verifier",
    "sudo install -d -o root -g wheel -m 0755 /private/var/macprovider-go-verifier",
    'sudo cp -a "$source_root/." /private/var/macprovider-go-verifier/',
    "sudo chown -R root:wheel /private/var/macprovider-go-verifier",
    "sudo chmod -R go-w /private/var/macprovider-go-verifier",
    "sudo test -x /private/var/macprovider-go-verifier/bin/go",
):
    if value not in protected:
        raise SystemExit(f"protected signer does not seal the Tier-2 Go verifier: {value}")
if protected.find("Seal the protected Tier-2 verifier toolchain") > protected.find("Sign, notarize, and bind"):
    raise SystemExit("protected Tier-2 Go verifier is sealed after signer script execution")
if protected.find("verify-acceptance-remote-state.sh") > protected.find("Sign, notarize, and bind"):
    raise SystemExit("candidate ref/tag drift gate is late")
if protected.count("verify-acceptance-remote-state.sh") != 2:
    raise SystemExit("candidate ref/tag must be checked both before secrets and before export")
if "scripts/verify-github-release-posture.sh" not in protected:
    raise SystemExit("protected signer does not fail closed on environment-policy drift")
if protected.find("verify-acceptance-remote-state.sh") > protected.find("RELEASE_POSTURE_TOKEN"):
    raise SystemExit("a protected token is imported before the post-approval candidate drift gate")
if 'MACPROVIDER_PROVIDER_ADMISSION_POLICY="$PROVIDER_ADMISSION_POLICY"' not in build:
    raise SystemExit("candidate package does not receive the exact admission policy input")
if re.search(r'^\s*strings\s+.*\|\s*grep\s+.*-q', build, re.MULTILINE):
    raise SystemExit("candidate binary version checks can fail under pipefail when grep exits early")
for value in (
    'provider_version="$("$payload/macprovider-cli" --version)"',
    '--expected-provider-cli-version "$provider_version"',
    '--expected-malibu-app-version "$malibu_version"',
):
    if value not in build:
        raise SystemExit(f"candidate binary version check is incomplete: {value}")
for value in (
    'bash ../../../control/scripts/resolve-app-packages.sh "$PWD" "$RUNNER_TEMP/MalibuSourcePackages"',
    '-onlyUsePackageVersionsFromResolvedFile -disableAutomaticPackageResolution',
    '-clonedSourcePackagesDirPath "$RUNNER_TEMP/MalibuSourcePackages"',
):
    if value not in build:
        raise SystemExit(f"candidate Malibu dependency handling is incomplete: {value}")
if 'if [ -f Package.resolved ]; then' in build:
    raise SystemExit("candidate Malibu may not treat its reviewed lockfile as optional")
if "retention-days: 1" not in protected or "actions/upload-artifact@cf430e03" not in protected:
    raise SystemExit("private acceptance artifact is not short-lived and action-pinned")
for secret in (
    "MACPROVIDER_ACCEPTANCE_SIGNING_KEY_PEM",
    "MACPROVIDER_RELEASE_SIGNING_KEY_PEM",
    "APPLE_DEVELOPER_ID_CERT_P12_BASE64",
    "APPLE_NOTARY_PASSWORD",
):
    if secret not in protected:
        raise SystemExit(f"protected signer secret contract is incomplete: {secret}")
if "--private-key \"$release_private_key\"" not in signer or "--public-key \"$release_public_key\"" not in signer:
    raise SystemExit("inner compatibility manifest is not main-owned and production-key verified")
for value in (
    "CATALOG_RELEASE_REQUIRE_SEALED_GO_VERIFIER=1",
    'python3 "$root/scripts/catalog-release.py" verify-directory',
    '--directory "$catalog_verify_dir"',
    'install -m 0644 "$cb_policy_unsigned" "$catalog_verify_dir/continuous-batching-policy.json"',
    'install -m 0644 "$cb_policy_sig_unsigned" "$catalog_verify_dir/continuous-batching-policy.json.sig"',
):
    if value not in signer:
        raise SystemExit(f"protected signer does not reverify Tier-2 catalog release: {value}")
if signer.find("validate-provider-payload --directory") > signer.find("catalog-release.py"):
    raise SystemExit("protected Tier-2 verification must run after provider payload extraction/shape validation")
if signer.find("catalog-release.py") > signer.find('python3 "$compatibility" sign'):
    raise SystemExit("protected Tier-2 verification must run before compatibility signing")
for value in (
    'candidate/phase3-binary/dist/static/continuous-batching-policy.json',
    '--asset "continuous-batching-policy.json=$destination/continuous-batching-policy.json"',
    '--asset "continuous-batching-policy.json.sig=$destination/continuous-batching-policy.json.sig"',
):
    if value not in build:
        raise SystemExit(f"candidate CB policy does not cross the unsigned release boundary: {value}")
if (
    "pearl-release.json.sig" not in signer
    or 'pearl_signing_key="$private_key"' not in signer
    or 'pearl_signing_key="$release_private_key"' not in signer
    or 'pearl_verification_key="$derived_public_key"' not in signer
    or 'pearl_verification_key="$release_public_key"' not in signer
):
    raise SystemExit("Pearl metadata does not select the acceptance or production trust anchor explicitly")
if (
    '"$promotion_ready" == true' not in signer
    or "pearl_channel=production" not in signer
    or "release_prerelease=false" not in signer
):
    raise SystemExit("promotion-ready acceptance does not bind stable release provenance")
if '--compatibility-manifest "$output_dir/compatibility-set.json"' not in signer:
    raise SystemExit("acceptance-only Pearl metadata is not bound to the signed compatibility manifest")
for value in (
    'release_discovery="$root/scripts/build-release-discovery-head.py"',
    '"$release_discovery"',
    '--attempt "$run_attempt"',
    '--target-artifact-index "$output_dir/compatibility-artifact-index.json"',
    '--private-key "$release_private_key"',
    '--public-key "$release_public_key"',
    '--output "$output_dir/macprovider-release-discovery.json"',
    '--signature "$output_dir/macprovider-release-discovery.json.sig"',
):
    if value not in signer:
        raise SystemExit(f"acceptance signer release-discovery contract is incomplete: {value}")
if not release_discovery.is_file() or release_discovery.is_symlink():
    raise SystemExit("main-owned release-discovery builder is absent or unsafe")
release_asset_block = signer.split("release_assets=(", 1)[1].split("\n)", 1)[0]
for value in (
    '"$output_dir/macprovider-release-discovery.json"',
    '"$output_dir/macprovider-release-discovery.json.sig"',
    '"$output_dir/tier2-catalog.json"',
):
    if value not in release_asset_block:
        raise SystemExit(f"indexed acceptance asset is omitted from the signed checksum selector: {value}")
if 'tar -czf "$provider_asset" -C "$cli_work" .' in signer:
    raise SystemExit("acceptance signer can emit an ambiguous provider archive root")
for value in (
    "provider_archive_members=(",
    'tar -czf "$provider_asset" -C "$cli_work" "${provider_archive_members[@]}"',
    'validate-archive --input "$provider_asset" --forbid-links',
):
    if value not in signer:
        raise SystemExit(f"acceptance signer final provider archive validation is incomplete: {value}")
# Issue #1842: the signed code identity is derived from the final provider
# tarball bytes and bound into Pearl metadata before that metadata is signed.
code_identity_position = signer.find('python3 "$code_identity" \\\n  --tarball "$provider_asset"')
for value in (
    'code_identity="$root/scripts/provider-code-identity.py"',
    '--expect-sha256 "$(shasum -a 256 "$cli_work/macprovider-cli" | awk \'{print $1}\')"',
    '--provider-code-identity "$provider_code_identity"',
):
    if value not in signer:
        raise SystemExit(f"acceptance signer provider code identity contract is incomplete: {value}")
if (
    code_identity_position < signer.find('tar -czf "$provider_asset" -C "$cli_work" "${provider_archive_members[@]}"')
    or signer.find('--provider-code-identity "$provider_code_identity"') < code_identity_position
    or signer.find('-out "$output_dir/pearl-release.json.sig"') < signer.find('--provider-code-identity "$provider_code_identity"')
):
    raise SystemExit("acceptance signer must derive the code identity from the final tarball before signing Pearl metadata")
if '"$code_identity" "$keychain_helper"' not in signer:
    raise SystemExit("acceptance signer must treat the code identity producer as a trusted signer input")
if '"$output_dir/release-assets.txt"' not in signer:
    raise SystemExit("acceptance signer does not export the verifier asset selector")
if signer.find('release_assets+=("$output_dir/release-provenance.json")') > signer.find('"$output_dir/release-assets.txt"'):
    raise SystemExit("acceptance asset selector is emitted before the provenance asset is included")
if signer.find('"$output_dir/release-assets.txt"') > signer.find('build-checksums'):
    raise SystemExit("acceptance asset selector is emitted after signed checksum construction")
if re.search(r'\$cli_work/macprovider-cli["}]?\s+--', signer):
    raise SystemExit("protected signer executes the candidate CLI")
if "codesign --force --deep" in signer:
    raise SystemExit("acceptance signer must preserve the already-signed embedded CLI bytes")
if "--entitlements phase3-binary/dist/macprovider-cli.entitlements" in signer:
    raise SystemExit("acceptance signer must not attach CLI keychain-access-groups entitlements")
if "require-cli-se-entitlements.sh" not in signer:
    raise SystemExit("acceptance signer must prove the signed CLI has no restricted entitlements")
# The candidate Malibu.app carries the App Attest profile.
attest_prepare = signer.find("prepare-malibu-app-attest-signing.py\" prepare")
attest_codesign = signer.find('--entitlements "$malibu_entitlements"')
attest_verify = signer.find("prepare-malibu-app-attest-signing.py\" verify")
if min(attest_prepare, attest_codesign, attest_verify) < 0 or not (attest_prepare < attest_codesign < attest_verify):
    raise SystemExit("acceptance signer must embed and verify the App Attest profile around the outer codesign")
if "--entitlements \"$root/phase3-binary/app/Malibu.entitlements\"" in signer:
    raise SystemExit("acceptance Malibu codesign must use the profile-derived entitlements")
if "MALIBU_APP_ATTEST_PROFILE_BASE64" not in signer or "MALIBU_APP_ATTEST_PROFILE_BASE64: ${{ secrets.MALIBU_APP_ATTEST_PROFILE_BASE64 }}" not in protected:
    raise SystemExit("acceptance signer must require the App Attest profile secret")
if signer.count('shasum -a 256 "$app/Contents/MacOS/macprovider-cli"') != 2:
    raise SystemExit("acceptance signer must prove embedded CLI bytes before and after outer app signing")
for value in (
    'cp -R "$cli_work/compatibility-set-local" "$app/Contents/Resources/compatibility-set-local"',
    'cp -R "$cli_work/catalog-release" "$app/Contents/Resources/catalog-release"',
):
    if value not in signer:
        raise SystemExit(f"acceptance Malibu.app omits bundled repair payload: {value}")
# The bundled CLI loads MLX Metal kernels and SwiftPM resources from files
# adjacent to it in Contents/MacOS; the app must ship them like the tarball or
# app-installed providers cannot run Metal inference (regression that shipped a
# metallib-less Malibu.app in v1.8.120).
for value in (
    'install -m 0644 "$cli_work/mlx.metallib" "$app/Contents/MacOS/mlx.metallib"',
    'cp -R "$cli_work/$provider_bundle" "$app/Contents/MacOS/$provider_bundle"',
):
    if value not in signer:
        raise SystemExit(f"acceptance Malibu.app omits adjacent MLX Metal resource: {value}")
# The nested MLX Metal library and SwiftPM resource bundles must be signed with
# the Developer ID identity BEFORE the non-deep outer app sign, or
# `codesign --verify --strict --deep` and Apple notarization reject the app
# (the copied payloads are otherwise unsigned nested bundles). mlx.metallib
# appears three times once signed: install, codesign, post-staple assertion.
if signer.count('"$app/Contents/MacOS/mlx.metallib"') < 3:
    raise SystemExit("acceptance signer must codesign the copied mlx.metallib before the outer app sign")
if 'find "$app/Contents/MacOS" -mindepth 1 -maxdepth 1 -type d -name \'*.bundle\' -print0' not in signer:
    raise SystemExit("acceptance signer must codesign every nested SwiftPM resource bundle before the outer app sign")
if 'die "signed Malibu.app lacks adjacent mlx.metallib' not in signer:
    raise SystemExit("acceptance signer must fail closed when the signed app lacks the adjacent MLX Metal library")
for value in (
    'keychain="acceptance-signing-${run_id}-${run_attempt}-${keychain_nonce}.keychain"',
    'acceptance_keychain_capture_default || die',
    'acceptance_keychain_create_and_select "$keychain" "$keychain_password"',
    'acceptance_keychain_cleanup "$keychain"',
):
    if value not in signer:
        raise SystemExit(f"acceptance signer keychain contract is incomplete: {value}")
if "$signing_tmp/acceptance-signing.keychain-db" in signer:
    raise SystemExit("acceptance signer places its codesigning keychain outside the user keychain directory")
for value in (
    'acceptance_keychain_restore_required=1',
    'security default-keychain -d user -s "$keychain"',
    'security default-keychain -d user -s "$acceptance_previous_default_keychain"',
    'if [[ "$acceptance_keychain_created" == 1 ]]',
    'security delete-keychain "$keychain"',
):
    if value not in keychain_helper:
        raise SystemExit(f"acceptance keychain helper contract is incomplete: {value}")
if keychain_helper.find('acceptance_keychain_restore_required=1') > keychain_helper.find('security default-keychain -d user -s "$keychain"'):
    raise SystemExit("acceptance keychain restore flag is set after default-keychain mutation")
if keychain_helper.find('security default-keychain -d user -s "$acceptance_previous_default_keychain"') > keychain_helper.find('security delete-keychain "$keychain"'):
    raise SystemExit("acceptance signer deletes the active keychain before restoring the prior default")
for value in (
    'SIGNING_DOMAIN = b"macprovider.acceptance-candidate.v1\\n"',
    '"candidate_ref"',
    '"control_commit"',
    '"run_attempt"',
    '"name": "checksums.txt"',
    'KEY_ID = "macprovider-acceptance-p256-v1"',
):
    if value not in metadata:
        raise SystemExit(f"acceptance metadata contract is missing: {value}")
if "gh secret set MACPROVIDER_ACCEPTANCE_SIGNING_KEY_PEM" not in provisioner:
    raise SystemExit("provisioner does not target the dedicated environment secret")
if "< \"$private_key\"" not in provisioner or "cat \"$private_key\"" in provisioner:
    raise SystemExit("provisioner does not pipe private bytes directly to gh")
if "printf" in "\n".join(line for line in provisioner.splitlines() if "private_key" in line and "printf" in line):
    raise SystemExit("provisioner prints private key material")
if set(schema["required"]) != {
    "candidate_commit", "candidate_ref", "channel", "checksums", "compatibility_set_id",
    "control_commit", "expires_at", "issued_at", "repository", "run_attempt", "run_id",
    "schema_version", "signing", "tag",
}:
    raise SystemExit("acceptance schema fields differ from the canonical metadata contract")

tree = ast.parse(metadata)
if not tree.body:
    raise SystemExit("metadata module did not parse")

lines = workflow.splitlines()
for index, line in enumerate(lines):
    match = re.match(r"^(\s*)run:\s*\|", line)
    if not match:
        continue
    indent = len(match.group(1))
    block = []
    for candidate in lines[index + 1 :]:
        if candidate.strip() and len(candidate) - len(candidate.lstrip()) <= indent:
            break
        block.append(candidate)
    if any("${{" in row for row in block):
        raise SystemExit("GitHub expression is interpolated directly into a shell block")
PY

mkdir -p "$work/bin"
cat > "$work/bin/security" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "$SECURITY_LOG"
case "$1" in
  default-keychain)
    if [[ "$*" == "default-keychain -d user" ]]; then
      [[ "$SECURITY_SCENARIO" != query_failure ]] || exit 71
      printf '    "/Users/fixture/Library/Keychains/login.keychain-db"\n'
    fi
    ;;
  create-keychain)
    [[ "$SECURITY_SCENARIO" != create_failure ]] || exit 72
    ;;
esac
SH
chmod 0755 "$work/bin/security"

query_failure_log="$work/query-failure.log"
if PATH="$work/bin:$PATH" SECURITY_LOG="$query_failure_log" SECURITY_SCENARIO=query_failure \
  bash -c 'source "$1"; acceptance_keychain_capture_default' _ "$keychain_helper"; then
  fail "keychain lifecycle accepted an unreadable prior default"
fi
printf '%s\n' 'default-keychain -d user' > "$work/query-failure.expected"
cmp "$work/query-failure.expected" "$query_failure_log"

create_failure_log="$work/create-failure.log"
PATH="$work/bin:$PATH" SECURITY_LOG="$create_failure_log" SECURITY_SCENARIO=create_failure \
  bash -c '
    source "$1"
    acceptance_keychain_capture_default
    if acceptance_keychain_create_and_select collision.keychain fixture; then
      exit 73
    fi
    acceptance_keychain_cleanup collision.keychain
  ' _ "$keychain_helper"
printf '%s\n' \
  'default-keychain -d user' \
  'create-keychain -p fixture collision.keychain' \
  > "$work/create-failure.expected"
cmp "$work/create-failure.expected" "$create_failure_log"

downstream_failure_log="$work/downstream-failure.log"
PATH="$work/bin:$PATH" SECURITY_LOG="$downstream_failure_log" SECURITY_SCENARIO=downstream_failure \
  bash -c '
    source "$1"
    acceptance_keychain_capture_default
    acceptance_keychain_create_and_select owned.keychain fixture
    acceptance_keychain_cleanup owned.keychain
  ' _ "$keychain_helper"
printf '%s\n' \
  'default-keychain -d user' \
  'create-keychain -p fixture owned.keychain' \
  'default-keychain -d user -s owned.keychain' \
  'unlock-keychain -p fixture owned.keychain' \
  'set-keychain-settings -lut 3600 owned.keychain' \
  'default-keychain -d user -s /Users/fixture/Library/Keychains/login.keychain-db' \
  'delete-keychain owned.keychain' \
  > "$work/downstream-failure.expected"
cmp "$work/downstream-failure.expected" "$downstream_failure_log"

# macOS runners still invoke Bash 3.2, where expanding an initialized empty
# array under `set -u` fails as an unbound variable. Keep the workflow's array
# non-empty in both dependency-free and resolved-package modes.
bash -u -c 'args=(archive); printf "%s\n" "${args[@]}"' > "$work/malibu-args-without-lockfile"
grep -Fxq archive "$work/malibu-args-without-lockfile"
bash -u -c 'args=(archive); args+=(-onlyUsePackageVersionsFromResolvedFile); printf "%s\n" "${args[@]}"' \
  > "$work/malibu-args-with-lockfile"
printf '%s\n' archive -onlyUsePackageVersionsFromResolvedFile > "$work/expected-malibu-args"
cmp -s "$work/expected-malibu-args" "$work/malibu-args-with-lockfile"

mkdir "$work/assets"
tag=v1.8.33
candidate_commit=1111111111111111111111111111111111111111
control_commit=2222222222222222222222222222222222222222
candidate_ref=refs/heads/fix/585-provider-lifecycle-option2
cat > "$work/pure-swift-compat.json" <<JSON
{"schema_version":"macprovider.compatibility-set-envelope.v1","signatures":[{"algorithm":"fixture"}],"signed":{"compatibility_set_id":"Augustas11/macprovider:${tag}@${candidate_commit}","components":{"provider_cli":{"version":"1.8.33"}},"release":{"commit":"${candidate_commit}","repository":"Augustas11/macprovider","tag":"${tag}","version":"1.8.33"}}}
JSON
cat > "$work/pure-swift-code-id.json" <<'JSON'
{"asset":"macprovider-cli-v1.8.33-darwin-arm64.tar.gz","binary_sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","binary_version":"1.8.33","member":"macprovider-cli","signing_identifier":"live.malibu.provider.cli","slices":[{"arch":"arm64","code_cdhash":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}],"team_id":"ABCDE12345"}
JSON
mkdir -p "$work/pure-swift-catalog"
find "$root/phase3-binary/catalog/autotune" "$root/phase3-binary/dist/static" -maxdepth 1 -type f -exec cp {} "$work/pure-swift-catalog/" \;
python3 "$metadata" build-pearl \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --commit "$candidate_commit" \
  --compatibility-manifest "$work/pure-swift-compat.json" \
  --provider-admission-policy strict_post_migration \
  --catalog-directory "$work/pure-swift-catalog" \
  --provider-code-identity "$work/pure-swift-code-id.json" \
  --output "$work/pure-swift-pearl-release.json"
python3 - "$work/pure-swift-pearl-release.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding="utf-8"))
assert doc["architecture"] == "darwin-arm64", doc
assert doc["components"] == {}, doc
assert doc["operator_artifacts"] == {}, doc
assert doc["repository"] == "Augustas11/macprovider", doc
assert doc["provider_advertised_version"] == "1.8.33", doc
assert doc["provider_code_identity"]["binary_version"] == "1.8.33", doc
PY
for name in \
  "phase3-binary-m4-${tag}.tar.gz" \
  Malibu.app.tar.gz \
  release-toolchain.json \
  coordinator-linux-amd64 \
  coordinator-cli-linux-amd64 \
  gateway-linux-amd64; do
  printf 'fixture:%s\n' "$name" > "$work/assets/$name"
done
unsigned_arguments=(
  --asset "phase3-binary-m4-${tag}.tar.gz=$work/assets/phase3-binary-m4-${tag}.tar.gz"
  --asset "Malibu.app.tar.gz=$work/assets/Malibu.app.tar.gz"
  --asset "release-toolchain.json=$work/assets/release-toolchain.json"
  --asset "coordinator-linux-amd64=$work/assets/coordinator-linux-amd64"
  --asset "coordinator-cli-linux-amd64=$work/assets/coordinator-cli-linux-amd64"
  --asset "gateway-linux-amd64=$work/assets/gateway-linux-amd64"
)
# SPEC-023 §3.7.8 Stage A: an artifact-bound provider payload (its archived
# catalog-release/release.json binds the feed) must be accompanied by the
# artifact feed and its sidecar as unsigned inputs, exactly, and a
# rate-card-bound payload must not be.
mkdir -p "$work/bound"
printf 'artifact-feed\n' > "$work/assets/autotune-artifacts.json"
printf 'artifact-feed-sig\n' > "$work/assets/autotune-artifacts.json.sig"
printf 'cb-policy-feed\n' > "$work/assets/continuous-batching-policy.json"
printf 'cb-policy-feed-sig\n' > "$work/assets/continuous-batching-policy.json.sig"
python3 - "$work/bound/phase3-binary-m4-${tag}.tar.gz" \
  "$work/assets/autotune-artifacts.json" "$work/assets/continuous-batching-policy.json" <<'PY'
import hashlib, io, json, pathlib, sys, tarfile
feed = pathlib.Path(sys.argv[2]).read_bytes()
policy = pathlib.Path(sys.argv[3]).read_bytes()
feeds = {name: {} for name in ("autotune-candidates.json", "demand-rank.json", "rate-card.json", "tier2-catalog.json")}
feeds["autotune-artifacts.json"] = {"sha256": hashlib.sha256(feed).hexdigest(), "bytes": len(feed)}
feeds["continuous-batching-policy.json"] = {"sha256": hashlib.sha256(policy).hexdigest(), "bytes": len(policy)}
manifest = (json.dumps({"feeds": feeds}) + "\n").encode()
with tarfile.open(sys.argv[1], "w:gz") as archive:
    info = tarfile.TarInfo("./catalog-release/release.json"); info.size = len(manifest)
    archive.addfile(info, io.BytesIO(manifest))
PY
bound_unsigned_arguments=(
  --asset "phase3-binary-m4-${tag}.tar.gz=$work/bound/phase3-binary-m4-${tag}.tar.gz"
  --asset "Malibu.app.tar.gz=$work/assets/Malibu.app.tar.gz"
  --asset "release-toolchain.json=$work/assets/release-toolchain.json"
  --asset "coordinator-linux-amd64=$work/assets/coordinator-linux-amd64"
  --asset "coordinator-cli-linux-amd64=$work/assets/coordinator-cli-linux-amd64"
  --asset "gateway-linux-amd64=$work/assets/gateway-linux-amd64"
)
if python3 "$metadata" build-unsigned \
  --repository Augustas11/macprovider --tag "$tag" --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" --control-commit "$control_commit" \
  --provider-admission-policy strict_post_migration --output "$work/bound-unsigned.json" \
  "${bound_unsigned_arguments[@]}" >"$work/bound-missing.out" 2>&1; then
  echo "unsigned manifest accepted an artifact-bound payload without the artifact feed inputs" >&2
  exit 1
fi
grep -q 'differ from the exact build boundary' "$work/bound-missing.out"
bound_unsigned_arguments+=(
  --asset "autotune-artifacts.json=$work/assets/autotune-artifacts.json"
  --asset "autotune-artifacts.json.sig=$work/assets/autotune-artifacts.json.sig"
  --asset "continuous-batching-policy.json=$work/assets/continuous-batching-policy.json"
  --asset "continuous-batching-policy.json.sig=$work/assets/continuous-batching-policy.json.sig"
)
python3 "$metadata" build-unsigned \
  --repository Augustas11/macprovider --tag "$tag" --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" --control-commit "$control_commit" \
  --provider-admission-policy strict_post_migration --output "$work/bound-unsigned.json" \
  "${bound_unsigned_arguments[@]}"
python3 "$metadata" verify-unsigned --repository Augustas11/macprovider --tag "$tag" --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" --control-commit "$control_commit" \
  --provider-admission-policy strict_post_migration --input "$work/bound-unsigned.json" "${bound_unsigned_arguments[@]}"
if python3 "$metadata" verify-unsigned --repository Augustas11/macprovider --tag "$tag" --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" --control-commit "$control_commit" \
  --provider-admission-policy strict_post_migration --input "$work/bound-unsigned.json" "${unsigned_arguments[@]}" \
  --asset "autotune-artifacts.json=$work/assets/autotune-artifacts.json" \
  --asset "autotune-artifacts.json.sig=$work/assets/autotune-artifacts.json.sig" >"$work/unbound-extra.out" 2>&1; then
  echo "unsigned manifest accepted artifact feed inputs beside a rate-card-bound payload" >&2
  exit 1
fi
grep -q 'differ from the exact build boundary' "$work/unbound-extra.out"
# The artifact feed bytes must be the ones the archived release.json binds.
printf 'tampered\n' >> "$work/assets/autotune-artifacts.json"
if python3 "$metadata" verify-unsigned --repository Augustas11/macprovider --tag "$tag" --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" --control-commit "$control_commit" \
  --provider-admission-policy strict_post_migration --input "$work/bound-unsigned.json" \
  "${bound_unsigned_arguments[@]}" >"$work/bound-tampered.out" 2>&1; then
  echo "unsigned manifest accepted artifact feed bytes that differ from the archived release.json binding" >&2
  exit 1
fi
grep -q 'does not match its release.json binding' "$work/bound-tampered.out"
printf 'artifact-feed\n' > "$work/assets/autotune-artifacts.json"
printf 'tampered\n' >> "$work/assets/continuous-batching-policy.json"
if python3 "$metadata" verify-unsigned --repository Augustas11/macprovider --tag "$tag" --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" --control-commit "$control_commit" \
  --provider-admission-policy strict_post_migration --input "$work/bound-unsigned.json" \
  "${bound_unsigned_arguments[@]}" >"$work/bound-policy-tampered.out" 2>&1; then
  echo "unsigned manifest accepted CB policy bytes that differ from the archived release.json binding" >&2
  exit 1
fi
grep -q 'does not match its release.json binding' "$work/bound-policy-tampered.out"
printf 'cb-policy-feed\n' > "$work/assets/continuous-batching-policy.json"

# The Mac and Linux build jobs each write a manifest for their own inputs, and
# the signer verifies both. Each part must be exact and must not pass as another.
unsigned_identity=(
  --repository Augustas11/macprovider --tag "$tag" --candidate-ref "$candidate_ref"
  --candidate-commit "$candidate_commit" --control-commit "$control_commit"
  --provider-admission-policy strict_post_migration
)
pearl_part_arguments=(
  --asset "coordinator-linux-amd64=$work/assets/coordinator-linux-amd64"
  --asset "coordinator-cli-linux-amd64=$work/assets/coordinator-cli-linux-amd64"
  --asset "gateway-linux-amd64=$work/assets/gateway-linux-amd64"
)
macos_part_arguments=(
  --asset "phase3-binary-m4-${tag}.tar.gz=$work/bound/phase3-binary-m4-${tag}.tar.gz"
  --asset "Malibu.app.tar.gz=$work/assets/Malibu.app.tar.gz"
  --asset "release-toolchain.json=$work/assets/release-toolchain.json"
  --asset "autotune-artifacts.json=$work/assets/autotune-artifacts.json"
  --asset "autotune-artifacts.json.sig=$work/assets/autotune-artifacts.json.sig"
  --asset "continuous-batching-policy.json=$work/assets/continuous-batching-policy.json"
  --asset "continuous-batching-policy.json.sig=$work/assets/continuous-batching-policy.json.sig"
)
expect_part_rejected() {
  local label="$1"
  shift
  if python3 "$metadata" "$@" >"$work/part-rejected.out" 2>&1; then
    echo "unsigned manifest accepted $label" >&2
    exit 1
  fi
  grep -q 'differ from the exact build boundary' "$work/part-rejected.out"
}
for part in macos pearl; do
  part_array="${part}_part_arguments[@]"
  python3 "$metadata" build-unsigned "${unsigned_identity[@]}" --part "$part" \
    --output "$work/$part-unsigned.json" "${!part_array}"
  python3 "$metadata" verify-unsigned "${unsigned_identity[@]}" --part "$part" \
    --input "$work/$part-unsigned.json" "${!part_array}"
  expect_part_rejected "the $part part as the full set" verify-unsigned "${unsigned_identity[@]}" \
    --input "$work/$part-unsigned.json" "${!part_array}"
done
expect_part_rejected "a Linux part with a missing binary" build-unsigned "${unsigned_identity[@]}" \
  --part pearl --output "$work/rejected.json" "${pearl_part_arguments[@]:0:4}"
expect_part_rejected "a Linux part with a Mac input" build-unsigned "${unsigned_identity[@]}" \
  --part pearl --output "$work/rejected.json" "${pearl_part_arguments[@]}" "${macos_part_arguments[@]:2:2}"
expect_part_rejected "a Mac part without its bound feeds" build-unsigned "${unsigned_identity[@]}" \
  --part macos --output "$work/rejected.json" "${macos_part_arguments[@]:0:6}"
expect_part_rejected "a Mac part with a Linux binary" build-unsigned "${unsigned_identity[@]}" \
  --part macos --output "$work/rejected.json" "${macos_part_arguments[@]}" "${pearl_part_arguments[@]:0:2}"
# Every pure-Swift build and signer caller must name --part macos explicitly.
test "$(grep -c -- "--part macos" "$root/.github/workflows/acceptance-candidate.yml")" = 1
test "$(grep -c -- "--part macos" "$root/scripts/sign-acceptance-candidate.sh")" -ge 1

python3 "$metadata" build-unsigned \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" \
  --control-commit "$control_commit" \
  --provider-admission-policy strict_post_migration \
  --output "$work/unsigned.json" \
  "${unsigned_arguments[@]}"
python3 "$metadata" verify-unsigned \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" \
  --control-commit "$control_commit" \
  --provider-admission-policy strict_post_migration \
  --input "$work/unsigned.json" \
  "${unsigned_arguments[@]}"
printf 'tamper\n' >> "$work/assets/gateway-linux-amd64"
if python3 "$metadata" verify-unsigned \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" \
  --control-commit "$control_commit" \
  --provider-admission-policy strict_post_migration \
  --input "$work/unsigned.json" \
  "${unsigned_arguments[@]}" >"$work/tamper.out" 2>&1; then
  echo "unsigned manifest accepted tampered candidate bytes" >&2
  exit 1
fi
grep -q 'digest mismatch for gateway-linux-amd64' "$work/tamper.out"

mkdir -p "$work/provider/catalog-release" "$work/provider/compatibility-set-local"
for name in THIRD-PARTY-NOTICES.txt compatibility-set.json macprovider-cli mlx.metallib; do
  printf 'fixture:%s\n' "$name" > "$work/provider/$name"
done
chmod 755 "$work/provider/macprovider-cli"
for name in release.json trusted-keys.json tier2-catalog.json autotune-candidates.json autotune-candidates.json.sig demand-rank.json demand-rank.json.sig rate-card.json rate-card.json.sig; do
  printf 'fixture:%s\n' "$name" > "$work/provider/catalog-release/$name"
done
for name in install.sh provider-launch-agent.plist.template updater-rollback.json watchdog-launch-agent.plist.template watchdog.sh; do
  printf 'fixture:%s\n' "$name" > "$work/provider/compatibility-set-local/$name"
done
python3 "$metadata" validate-provider-payload --directory "$work/provider"
printf 'unexpected\n' > "$work/provider/unreviewed-hook.sh"
if python3 "$metadata" validate-provider-payload --directory "$work/provider" >"$work/extra-provider.out" 2>&1; then
  echo "provider payload validator accepted an unexpected executable" >&2
  exit 1
fi
grep -q 'unexpected top-level members' "$work/extra-provider.out"
rm "$work/provider/unreviewed-hook.sh"

# SPEC-023 §3.7.8 Stage A (BYOM v0.2 slice 2b-ii): the artifact feed is a
# release asset, never a provider-payload member — the deployed updater and
# installer enforce the exact nine catalog-release names.
printf 'fixture:%s\n' autotune-artifacts.json > "$work/provider/catalog-release/autotune-artifacts.json"
if python3 "$metadata" validate-provider-payload --directory "$work/provider" >"$work/payload-artifact.out" 2>&1; then
  echo "provider payload validator accepted the artifact feed as a payload member" >&2
  exit 1
fi
grep -q 'is not a provider-payload member at Stage A' "$work/payload-artifact.out"
rm "$work/provider/catalog-release/autotune-artifacts.json"
printf 'fixture:%s\n' continuous-batching-policy.json > "$work/provider/catalog-release/continuous-batching-policy.json"
if python3 "$metadata" validate-provider-payload --directory "$work/provider" >"$work/payload-policy.out" 2>&1; then
  echo "provider payload validator accepted the CB policy feed as a payload member" >&2
  exit 1
fi
grep -q 'continuous-batching-policy.json is not a provider-payload member' "$work/payload-policy.out"
rm "$work/provider/catalog-release/continuous-batching-policy.json"
python3 "$metadata" validate-provider-payload --directory "$work/provider"

# Catalog release manifests have their own deterministic pretty-JSON contract.
# The acceptance signer must preserve and parse those exact bytes rather than
# imposing the compact acceptance-envelope format on them.
mkdir "$work/pearl-catalog"
# Verify the committed publication with its publication-time runtime identity.
# Candidate source generation still requires the current SwiftPM pin.
mkdir "$work/published-repository"
GIT_NO_REPLACE_OBJECTS=1 git -C "$root" archive --format=tar HEAD \
  | tar -xf - -C "$work/published-repository"
catalog_commit="$(GIT_NO_REPLACE_OBJECTS=1 git -C "$root" log -1 --format=%H HEAD -- phase3-binary/catalog/autotune/release.json)"
GIT_NO_REPLACE_OBJECTS=1 git -C "$root" show "$catalog_commit:phase3-binary/Package.resolved" \
  > "$work/published-repository/phase3-binary/Package.resolved"
GIT_DIR="$(git -C "$root" rev-parse --absolute-git-dir)" GIT_NO_REPLACE_OBJECTS=1 \
  python3 "$work/published-repository/scripts/catalog-release.py" verify
cp "$root/phase3-binary/catalog/autotune/release.json" \
  "$root/phase3-binary/catalog/autotune/trusted-keys.json" \
  "$root/phase3-binary/catalog/autotune/tier2-catalog.json" \
  "$root/phase3-binary/dist/static/autotune-candidates.json" \
  "$root/phase3-binary/dist/static/autotune-candidates.json.sig" \
  "$root/phase3-binary/dist/static/demand-rank.json" \
  "$root/phase3-binary/dist/static/demand-rank.json.sig" \
  "$root/phase3-binary/dist/static/rate-card.json" \
  "$root/phase3-binary/dist/static/rate-card.json.sig" \
  "$root/phase3-binary/dist/static/continuous-batching-policy.json" \
  "$root/phase3-binary/dist/static/continuous-batching-policy.json.sig" \
  "$root/phase3-binary/dist/static/autotune-artifacts.json" \
  "$root/phase3-binary/dist/static/autotune-artifacts.json.sig" \
  "$work/pearl-catalog/"
if python3 -c 'import json,sys; sys.exit(0 if "native-mtp-admission.json" in json.load(open(sys.argv[1]))["feeds"] else 1)' "$work/pearl-catalog/release.json"; then
  for name in native-mtp-admission.json native-mtp-admission.json.sig native-mtp-artifact-manifest.json \
    native-mtp-selftest-bank.json native-mtp-selftest-bank.json.sig; do
    cp "$root/phase3-binary/dist/static/$name" "$work/pearl-catalog/"
  done
fi
# This fixture is the already-published signed catalog, not a release of the
# candidate source tree. Its runtime pin may precede Package.resolved; verify
# its exact directory bindings without claiming admission for the new build.
cp "$root/security/tier2-catalog-public.key" "$work/tier2-catalog.pub"
[ -s "$work/tier2-catalog.pub" ] || fail "missing Tier-2 catalog trust root"
python3 "$root/scripts/catalog-release.py" verify-directory \
  --directory "$work/pearl-catalog" --tier2-public-key-file "$work/tier2-catalog.pub"
cat > "$work/pearl-compatibility.json.tmp" <<EOF
{"schema_version":"macprovider.compatibility-set-envelope.v1","signatures":[{"algorithm":"fixture"}],"signed":{"compatibility_set_id":"Augustas11/macprovider:${tag}@${candidate_commit}","components":{"provider_cli":{"version":"1.8.31"}},"release":{"commit":"${candidate_commit}","repository":"Augustas11/macprovider","tag":"${tag}","version":"1.8.33"}}}
EOF
python3 - "$work/pearl-compatibility.json.tmp" "$work/pearl-compatibility.json" <<'PY'
import json
import pathlib
import sys

value = json.loads(pathlib.Path(sys.argv[1]).read_text())
pathlib.Path(sys.argv[2]).write_text(json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n")
PY
# Issue #1842: the signer derives this with scripts/provider-code-identity.py
# from the exact provider tarball; build-pearl binds it into pearl-release.json.
write_code_identity() {
  local output="$1"
  local version="$2"
  local identifier="$3"
  python3 - "$output" "$tag" "$version" "$identifier" <<'PY'
import json
import pathlib
import sys

output, tag, version, identifier = sys.argv[1:]
value = {
    "asset": f"macprovider-cli-{tag}-darwin-arm64.tar.gz",
    "member": "macprovider-cli",
    "binary_version": version,
    "binary_sha256": "a" * 64,
    "team_id": "ABCDE12345",
    "signing_identifier": identifier,
    "slices": [{"arch": "arm64", "code_cdhash": "0123456789abcdef0123456789abcdef01234567"}],
}
pathlib.Path(output).write_text(json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n")
PY
}
write_code_identity "$work/provider-code-identity.json" 1.8.31 live.malibu.provider.cli
python3 "$metadata" build-pearl \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --commit "$candidate_commit" \
  --compatibility-manifest "$work/pearl-compatibility.json" \
  --provider-admission-policy strict_post_migration \
  --catalog-directory "$work/pearl-catalog" \
  --provider-code-identity "$work/provider-code-identity.json" \
  --coordinator "$work/assets/coordinator-linux-amd64" \
  --coordinator-cli "$work/assets/coordinator-cli-linux-amd64" \
  --gateway "$work/assets/gateway-linux-amd64" \
  --output "$work/pearl-release.json"
python3 - "$work/pearl-catalog/release.json" "$work/pearl-release.json" "$work/provider-code-identity.json" <<'PY'
import json
import pathlib
import sys

catalog = json.loads(pathlib.Path(sys.argv[1]).read_text())
pearl = json.loads(pathlib.Path(sys.argv[2]).read_text())
if pearl.get("provider_code_identity") != json.loads(pathlib.Path(sys.argv[3]).read_text()):
    raise SystemExit("Pearl metadata did not bind the exact provider code identity")
if pearl["catalog"]["release_id"] != catalog["release_id"]:
    raise SystemExit("Pearl metadata did not preserve the verified catalog release ID")
if pearl.get("channel") != "private_acceptance":
    raise SystemExit("Pearl metadata did not declare the private acceptance channel")
if pearl["provider_advertised_version"] != "1.8.31":
    raise SystemExit("Pearl metadata did not use the signed provider CLI component version")
PY
python3 "$metadata" build-pearl \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --commit "$candidate_commit" \
  --compatibility-manifest "$work/pearl-compatibility.json" \
  --provider-admission-policy strict_post_migration \
  --channel production \
  --catalog-directory "$work/pearl-catalog" \
  --provider-code-identity "$work/provider-code-identity.json" \
  --coordinator "$work/assets/coordinator-linux-amd64" \
  --coordinator-cli "$work/assets/coordinator-cli-linux-amd64" \
  --gateway "$work/assets/gateway-linux-amd64" \
  --output "$work/pearl-production.json"
python3 - "$work/pearl-production.json" <<'PY'
import json
import pathlib
import sys

pearl = json.loads(pathlib.Path(sys.argv[1]).read_text())
if pearl.get("channel") != "production":
    raise SystemExit("promotion-ready Pearl metadata did not declare the production channel")
PY
# A catalog-bound (CLI-shipping) build must carry a valid code identity.
if python3 "$metadata" build-pearl \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --commit "$candidate_commit" \
  --compatibility-manifest "$work/pearl-compatibility.json" \
  --provider-admission-policy strict_post_migration \
  --catalog-directory "$work/pearl-catalog" \
  --coordinator "$work/assets/coordinator-linux-amd64" \
  --coordinator-cli "$work/assets/coordinator-cli-linux-amd64" \
  --gateway "$work/assets/gateway-linux-amd64" \
  --output "$work/pearl-without-code-identity.json" >"$work/without-code-identity.out" 2>&1; then
  echo "Pearl metadata builder accepted a CLI release without provider code identity" >&2
  exit 1
fi
grep -q -- '--provider-code-identity is required for catalog-bound releases' "$work/without-code-identity.out"
for code_identity_case in version identifier; do
  if [[ "$code_identity_case" == version ]]; then
    write_code_identity "$work/bad-code-identity-$code_identity_case.json" 1.8.33 live.malibu.provider.cli
    expected_message='binary_version does not match the provider version'
  else
    write_code_identity "$work/bad-code-identity-$code_identity_case.json" 1.8.31 live.malibu.provider.other
    expected_message='signing_identifier is not live.malibu.provider.cli'
  fi
  if python3 "$metadata" build-pearl \
    --repository Augustas11/macprovider \
    --tag "$tag" \
    --commit "$candidate_commit" \
    --compatibility-manifest "$work/pearl-compatibility.json" \
    --provider-admission-policy strict_post_migration \
    --catalog-directory "$work/pearl-catalog" \
    --provider-code-identity "$work/bad-code-identity-$code_identity_case.json" \
    --coordinator "$work/assets/coordinator-linux-amd64" \
    --coordinator-cli "$work/assets/coordinator-cli-linux-amd64" \
    --gateway "$work/assets/gateway-linux-amd64" \
    --output "$work/pearl-bad-code-identity-$code_identity_case.json" >"$work/bad-code-identity-$code_identity_case.out" 2>&1; then
    echo "Pearl metadata builder accepted an invalid provider code identity ($code_identity_case)" >&2
    exit 1
  fi
  grep -q -- "$expected_message" "$work/bad-code-identity-$code_identity_case.out"
done
if python3 "$metadata" build-pearl \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --commit "$candidate_commit" \
  --provider-admission-policy strict_post_migration \
  --runtime-only \
  --provider-code-identity "$work/provider-code-identity.json" \
  --coordinator "$work/assets/coordinator-linux-amd64" \
  --coordinator-cli "$work/assets/coordinator-cli-linux-amd64" \
  --gateway "$work/assets/gateway-linux-amd64" \
  --output "$work/pearl-runtime-only-with-code-identity.json" >"$work/runtime-only-code-identity.out" 2>&1; then
  echo "Pearl metadata builder accepted runtime-only provider code identity" >&2
  exit 1
fi
grep -q -- '--runtime-only cannot bind --provider-code-identity' "$work/runtime-only-code-identity.out"
python3 "$metadata" build-pearl \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --commit "$candidate_commit" \
  --provider-admission-policy strict_post_migration \
  --runtime-only \
  --coordinator "$work/assets/coordinator-linux-amd64" \
  --coordinator-cli "$work/assets/coordinator-cli-linux-amd64" \
  --gateway "$work/assets/gateway-linux-amd64" \
  --output "$work/pearl-runtime-only.json"
python3 - "$work/pearl-runtime-only.json" "$tag" <<'PY'
import json
import pathlib
import sys

pearl = json.loads(pathlib.Path(sys.argv[1]).read_text())
tag = sys.argv[2]
if pearl.get("release_lane") != "pearl_runtime":
    raise SystemExit("runtime-only Pearl metadata did not declare the runtime lane")
if pearl.get("catalog") is not None:
    raise SystemExit("runtime-only Pearl metadata bound catalog state")
if "provider_advertised_version" in pearl:
    raise SystemExit("runtime-only Pearl metadata carried provider version authority")
if "provider_code_identity" in pearl:
    raise SystemExit("runtime-only Pearl metadata carried a provider code identity")
PY
if python3 "$metadata" build-pearl \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --commit "$candidate_commit" \
  --provider-admission-policy strict_post_migration \
  --provider-advertised-version 1.8.31 \
  --runtime-only \
  --coordinator "$work/assets/coordinator-linux-amd64" \
  --coordinator-cli "$work/assets/coordinator-cli-linux-amd64" \
  --gateway "$work/assets/gateway-linux-amd64" \
  --output "$work/pearl-runtime-only-with-provider-version.json" >"$work/runtime-only-provider-version.out" 2>&1; then
  echo "Pearl metadata builder accepted runtime-only provider version binding" >&2
  exit 1
fi
grep -q -- '--runtime-only cannot bind --provider-advertised-version' "$work/runtime-only-provider-version.out"
if python3 "$metadata" build-pearl \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --commit "$candidate_commit" \
  --provider-admission-policy bridge_required \
  --runtime-only \
  --coordinator "$work/assets/coordinator-linux-amd64" \
  --coordinator-cli "$work/assets/coordinator-cli-linux-amd64" \
  --gateway "$work/assets/gateway-linux-amd64" \
  --output "$work/pearl-runtime-only-with-bridge.json" >"$work/runtime-only-bridge.out" 2>&1; then
  echo "Pearl metadata builder accepted runtime-only provider bridge binding" >&2
  exit 1
fi
grep -q -- '--runtime-only cannot bind provider admission bridge policy' "$work/runtime-only-bridge.out"
if python3 "$metadata" build-pearl \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --commit "$candidate_commit" \
  --compatibility-manifest "$work/pearl-compatibility.json" \
  --provider-admission-policy bridge_required \
  --runtime-only \
  --coordinator "$work/assets/coordinator-linux-amd64" \
  --coordinator-cli "$work/assets/coordinator-cli-linux-amd64" \
  --gateway "$work/assets/gateway-linux-amd64" \
  --output "$work/pearl-runtime-only-with-compatibility.json" >"$work/runtime-only-compatibility.out" 2>&1; then
  echo "Pearl metadata builder accepted runtime-only compatibility binding" >&2
  exit 1
fi
grep -q -- '--runtime-only cannot bind --compatibility-manifest' "$work/runtime-only-compatibility.out"
python3 - "$work/pearl-catalog/release.json" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
path.write_text(json.dumps(json.loads(path.read_text()), sort_keys=True, separators=(",", ":")) + "\n")
PY
if python3 "$metadata" build-pearl \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --commit "$candidate_commit" \
  --compatibility-manifest "$work/pearl-compatibility.json" \
  --provider-admission-policy strict_post_migration \
  --catalog-directory "$work/pearl-catalog" \
  --provider-code-identity "$work/provider-code-identity.json" \
  --coordinator "$work/assets/coordinator-linux-amd64" \
  --coordinator-cli "$work/assets/coordinator-cli-linux-amd64" \
  --gateway "$work/assets/gateway-linux-amd64" \
  --output "$work/noncanonical-pearl-release.json" >"$work/noncanonical-catalog.out" 2>&1; then
  echo "Pearl metadata builder accepted a noncanonical catalog release" >&2
  exit 1
fi
grep -q 'catalog release: must be canonical' "$work/noncanonical-catalog.out"

cat > "$work/compatibility.json.tmp" <<EOF
{"schema_version":"macprovider.compatibility-set-envelope.v1","signatures":[],"signed":{"compatibility_set_id":"Augustas11/macprovider:${tag}@${candidate_commit}","release":{"commit":"${candidate_commit}","repository":"Augustas11/macprovider","tag":"${tag}","version":"1.8.33"}}}
EOF
python3 - "$work/compatibility.json.tmp" "$work/compatibility.json" <<'PY'
import json
import pathlib
import sys

value = json.loads(pathlib.Path(sys.argv[1]).read_text())
pathlib.Path(sys.argv[2]).write_text(json.dumps(value, sort_keys=True, separators=(",", ":")) + "\n")
PY
printf 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa  artifact\n' > "$work/checksums.txt"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$work/private.pem" >/dev/null 2>&1
openssl pkey -in "$work/private.pem" -pubout -out "$work/public.pem" >/dev/null 2>&1
python3 "$metadata" sign \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" \
  --control-commit "$control_commit" \
  --run-id 987654321 \
  --run-attempt 2 \
  --compatibility-manifest "$work/compatibility.json" \
  --checksums "$work/checksums.txt" \
  --issued-at 2026-07-14T12:00:00Z \
  --expires-at 2026-07-15T12:00:00Z \
  --private-key "$work/private.pem" \
  --output "$work/acceptance-candidate.json" \
  --signature "$work/acceptance-candidate.json.sig"
python3 "$metadata" verify \
  --input "$work/acceptance-candidate.json" \
  --signature "$work/acceptance-candidate.json.sig" \
  --public-key "$work/public.pem" \
  --checksums "$work/checksums.txt" \
  --repository Augustas11/macprovider \
  --tag "$tag" \
  --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" \
  --control-commit "$control_commit" \
  --run-id 987654321 \
  --run-attempt 2 \
  --now 2026-07-14T12:00:00Z
if python3 "$metadata" verify \
  --input "$work/acceptance-candidate.json" \
  --signature "$work/acceptance-candidate.json.sig" \
  --public-key "$work/public.pem" \
  --checksums "$work/checksums.txt" \
  --now 2026-07-15T12:00:01Z >"$work/expired.out" 2>&1; then
  echo "expired acceptance envelope was accepted" >&2
  exit 1
fi
grep -q 'candidate has expired' "$work/expired.out"

base64 -d < "$work/acceptance-candidate.json.sig" > "$work/raw-signature.der"
if python3 "$metadata" verify \
  --input "$work/acceptance-candidate.json" \
  --signature "$work/raw-signature.der" \
  --public-key "$work/public.pem" \
  --checksums "$work/checksums.txt" \
  --now 2026-07-14T12:00:00Z >"$work/raw-signature.out" 2>&1; then
  echo "metadata verifier accepted a non-base64 signature file" >&2
  exit 1
fi
grep -q 'invalid base64' "$work/raw-signature.out"

python3 - "$work/acceptance-candidate.json" "$work/noncanonical-acceptance.json" <<'PY'
import json
import pathlib
import sys

value = json.loads(pathlib.Path(sys.argv[1]).read_text())
pathlib.Path(sys.argv[2]).write_text(json.dumps(value, indent=2) + "\n")
PY
if python3 "$metadata" verify \
  --input "$work/noncanonical-acceptance.json" \
  --signature "$work/acceptance-candidate.json.sig" \
  --public-key "$work/public.pem" \
  --checksums "$work/checksums.txt" \
  --now 2026-07-14T12:00:00Z >"$work/noncanonical.out" 2>&1; then
  echo "metadata verifier accepted noncanonical JSON" >&2
  exit 1
fi
grep -q 'canonical sorted compact JSON' "$work/noncanonical.out"

base64 -d < "$work/acceptance-candidate.json.sig" > "$work/signature.der"
{
  printf 'macprovider.acceptance-candidate.v1\n'
  cat "$work/acceptance-candidate.json"
} > "$work/domain-message"
openssl dgst -sha256 -verify "$work/public.pem" -signature "$work/signature.der" "$work/domain-message" >/dev/null
if openssl dgst -sha256 -verify "$work/public.pem" -signature "$work/signature.der" \
  "$work/acceptance-candidate.json" >/dev/null 2>&1; then
  echo "acceptance signature verified without the domain prefix" >&2
  exit 1
fi

mkdir "$work/source" "$work/bare.git"
git -C "$work/bare.git" init --bare -q
git -C "$work/source" init -q
git -C "$work/source" config user.name acceptance-test
git -C "$work/source" config user.email acceptance-test@example.invalid
printf 'main\n' > "$work/source/value"
git -C "$work/source" add value
git -C "$work/source" commit -qm main
git -C "$work/source" branch -M main
git -C "$work/source" remote add origin "file://$work/bare.git"
git -C "$work/source" push -q -u origin main
printf 'candidate\n' >> "$work/source/value"
git -C "$work/source" checkout -qb candidate
git -C "$work/source" add value
git -C "$work/source" commit -qm candidate
candidate_sha="$(git -C "$work/source" rev-parse HEAD)"
git -C "$work/source" push -q -u origin candidate
git clone -q "file://$work/bare.git" "$work/candidate"
git -C "$work/candidate" checkout -q "$candidate_sha"
git clone -q "file://$work/bare.git" "$work/control"
git -C "$work/control" checkout -q main
control_sha="$(git -C "$work/control" rev-parse HEAD)"
GITHUB_EVENT_NAME=workflow_dispatch \
GITHUB_REF=refs/heads/main \
GITHUB_SHA="$control_sha" \
GITHUB_REPOSITORY=Augustas11/macprovider \
  bash "$source_guard" "$work/control" "$work/candidate" "file://$work/bare.git" \
    refs/heads/candidate "$candidate_sha" v9.9.9
test "$(git -C "$work/candidate" rev-parse refs/remotes/origin/main)" = "$control_sha"

(
  cd "$work/control"
  GITHUB_EVENT_NAME=workflow_dispatch \
  GITHUB_REF=refs/heads/main \
  GITHUB_SHA="$control_sha" \
    bash "$remote_guard" refs/heads/candidate "$candidate_sha" v9.9.9
)
git -C "$work/source" tag v9.9.9 "$candidate_sha"
git -C "$work/source" push -q origin v9.9.9
if GITHUB_EVENT_NAME=workflow_dispatch \
  GITHUB_REF=refs/heads/main \
  GITHUB_SHA="$control_sha" \
  GITHUB_REPOSITORY=Augustas11/macprovider \
    bash "$source_guard" "$work/control" "$work/candidate" "file://$work/bare.git" \
      refs/heads/candidate "$candidate_sha" v9.9.9 >"$work/existing-tag.out" 2>&1; then
  echo "source guard accepted an existing production tag" >&2
  exit 1
fi
grep -q 'candidate tag already exists' "$work/existing-tag.out"
git -C "$work/source" tag -d v9.9.9 >/dev/null
git -C "$work/source" push -q origin :refs/tags/v9.9.9

git -C "$work/source" checkout -q main
printf 'drift\n' >> "$work/source/value"
git -C "$work/source" add value
git -C "$work/source" commit -qm drift-main
git -C "$work/source" push -q origin main
if (
  cd "$work/control"
  GITHUB_EVENT_NAME=workflow_dispatch \
  GITHUB_REF=refs/heads/main \
  GITHUB_SHA="$control_sha" \
    bash "$remote_guard" refs/heads/candidate "$candidate_sha" v9.9.9
) >"$work/main-drift.out" 2>&1; then
  echo "protected remote guard accepted a drifted main control branch" >&2
  exit 1
fi
grep -q 'main control branch drifted after dispatch' "$work/main-drift.out"

bash -n "$signer" "$source_guard" "$remote_guard" "$provisioner"
printf '[test-acceptance-candidate-security] ok: read-only signer, exact source, expiry, domain separation, and no publication\n'
