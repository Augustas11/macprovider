#!/usr/bin/env bash
set -euo pipefail

die() {
  printf '[sign-acceptance-candidate] ERROR: %s\n' "$*" >&2
  exit 1
}

[[ "$#" == 11 ]] || die "usage: UNSIGNED_DIR OUTPUT_DIR REPOSITORY TAG CANDIDATE_REF CANDIDATE_COMMIT CONTROL_COMMIT RUN_ID RUN_ATTEMPT PROVIDER_ADMISSION_POLICY PROMOTION_READY"
unsigned_dir="$1"
output_dir="$2"
repository="$3"
tag="$4"
candidate_ref="$5"
candidate_commit="$6"
control_commit="$7"
run_id="$8"
run_attempt="$9"
provider_admission_policy="${10}"
promotion_ready="${11}"

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
metadata="$root/scripts/acceptance-candidate-metadata.py"
compatibility="$root/scripts/compatibility-set-manifest.py"
artifact_index="$root/scripts/compatibility-artifact-index.py"
release_discovery="$root/scripts/build-release-discovery-head.py"
code_identity="$root/scripts/provider-code-identity.py"
keychain_helper="$root/scripts/acceptance-signing-keychain.sh"
acceptance_public_key="$root/security/acceptance-candidate-signing-public.pem"
openssl_bin="${OPENSSL_BIN:-openssl}"

[[ "$repository" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || die "invalid repository"
[[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || die "invalid tag"
[[ "$candidate_ref" == refs/heads/* ]] || die "candidate ref must be a branch"
git check-ref-format --branch "${candidate_ref#refs/heads/}" >/dev/null 2>&1 || die "invalid candidate branch"
[[ "$candidate_commit" =~ ^[0-9a-f]{40}$ ]] || die "invalid candidate commit"
[[ "$control_commit" =~ ^[0-9a-f]{40}$ ]] || die "invalid control commit"
[[ "$(git -C "$root" rev-parse HEAD)" == "$control_commit" ]] || die "trusted signer checkout differs from control commit"
[[ "$run_id" =~ ^[1-9][0-9]*$ ]] || die "invalid run id"
[[ "$run_attempt" =~ ^[1-9][0-9]*$ ]] || die "invalid run attempt"
case "$provider_admission_policy" in
  bridge_required|strict_post_migration) ;;
  *) die "invalid provider admission policy" ;;
esac
case "$promotion_ready" in
  true|false) ;;
  *) die "invalid promotion-ready state" ;;
esac
pearl_channel=private_acceptance
release_prerelease=true
if [[ "$promotion_ready" == true ]]; then
  pearl_channel=production
  release_prerelease=false
fi

for command in python3 security codesign lipo xcrun ditto hdiutil tar shasum spctl base64 "$openssl_bin"; do
  command -v "$command" >/dev/null 2>&1 || die "required command is unavailable: $command"
done
for path in "$metadata" "$compatibility" "$artifact_index" "$release_discovery" "$code_identity" "$keychain_helper" "$acceptance_public_key"; do
  [[ -f "$path" && ! -L "$path" ]] || die "trusted signer input is absent or unsafe: $path"
done
[[ -d "$unsigned_dir" && ! -L "$unsigned_dir" ]] || die "unsigned input directory is absent or unsafe"
[[ ! -e "$output_dir" && ! -L "$output_dir" ]] || die "output directory must not exist"

for secret in \
  APPLE_DEVELOPER_ID_CERT_P12_BASE64 \
  APPLE_DEVELOPER_ID_CERT_PASSWORD \
  APPLE_NOTARY_APPLE_ID \
  APPLE_NOTARY_PASSWORD \
  APPLE_NOTARY_TEAM_ID \
  MACPROVIDER_RELEASE_SIGNING_KEY_PEM \
  MACPROVIDER_ACCEPTANCE_SIGNING_KEY_PEM \
  MALIBU_APP_ATTEST_PROFILE_BASE64; do
  [[ -n "${!secret:-}" ]] || die "protected secret is required: $secret"
done

cli_unsigned="$unsigned_dir/phase3-binary-m4-${tag}.tar.gz"
app_unsigned="$unsigned_dir/Malibu.app.tar.gz"
toolchain="$unsigned_dir/release-toolchain.json"
coordinator="$unsigned_dir/coordinator-linux-amd64"
coordinator_cli="$unsigned_dir/coordinator-cli-linux-amd64"
gateway="$unsigned_dir/gateway-linux-amd64"
unsigned_manifest="$unsigned_dir/unsigned-acceptance-manifest.json"
unsigned_pearl_manifest="$unsigned_dir/unsigned-pearl-manifest.json"
# SPEC-023 Stage A feeds remain outside the bridge-sensitive provider payload.
# Discover every external feed that the archived release binds so its body and
# signature cross the exact unsigned boundary as release assets.
read -r catalog_artifact_bound catalog_cb_policy_bound catalog_native_mtp_bound < <(python3 - "$cli_unsigned" <<'PY'
import json, pathlib, sys, tarfile
try:
    with tarfile.open(sys.argv[1], "r:gz") as archive:
        feeds = {}
        for member in archive.getmembers():
            parts = tuple(p for p in pathlib.PurePosixPath(member.name).parts if p not in ("", "."))
            if parts == ("catalog-release", "release.json") and member.isfile():
                feeds = json.loads(archive.extractfile(member).read(1 << 20)).get("feeds", {})
                break
except (OSError, tarfile.TarError, ValueError, AttributeError):
    feeds = {}
print(
    "bound" if "autotune-artifacts.json" in feeds else "unbound",
    "bound" if "continuous-batching-policy.json" in feeds else "unbound",
    "bound" if "native-mtp-admission.json" in feeds else "unbound",
)
PY
)
# SPEC-023 §12.5 Stage A: the native-MTP admission set crosses as external
# release assets beside the other release-bound feeds.
native_mtp_names=(native-mtp-admission.json native-mtp-admission.json.sig native-mtp-artifact-manifest.json native-mtp-selftest-bank.json native-mtp-selftest-bank.json.sig)
artifacts_unsigned="$unsigned_dir/autotune-artifacts.json"
artifacts_sig_unsigned="$unsigned_dir/autotune-artifacts.json.sig"
cb_policy_unsigned="$unsigned_dir/continuous-batching-policy.json"
cb_policy_sig_unsigned="$unsigned_dir/continuous-batching-policy.json.sig"
macos_unsigned_assets=(
  --asset "phase3-binary-m4-${tag}.tar.gz=$cli_unsigned"
  --asset "Malibu.app.tar.gz=$app_unsigned"
  --asset "release-toolchain.json=$toolchain"
)
pearl_unsigned_assets=(
  --asset "coordinator-linux-amd64=$coordinator"
  --asset "coordinator-cli-linux-amd64=$coordinator_cli"
  --asset "gateway-linux-amd64=$gateway"
)
has_pearl_binaries=0
if [[ -e "$coordinator" || -e "$coordinator_cli" || -e "$gateway" || -e "$unsigned_pearl_manifest" ]]; then
  if [[ ! -f "$coordinator" || -L "$coordinator" || ! -f "$coordinator_cli" || -L "$coordinator_cli" || ! -f "$gateway" || -L "$gateway" ]]; then
    die "incomplete Pearl Linux inputs in $unsigned_dir"
  fi
  has_pearl_binaries=1
fi
if [[ "$catalog_artifact_bound" == bound ]]; then
  macos_unsigned_assets+=(
    --asset "autotune-artifacts.json=$artifacts_unsigned"
    --asset "autotune-artifacts.json.sig=$artifacts_sig_unsigned"
  )
fi
if [[ "$catalog_cb_policy_bound" == bound ]]; then
  macos_unsigned_assets+=(
    --asset "continuous-batching-policy.json=$cb_policy_unsigned"
    --asset "continuous-batching-policy.json.sig=$cb_policy_sig_unsigned"
  )
fi
if [[ "$catalog_native_mtp_bound" == bound ]]; then
  for native_name in "${native_mtp_names[@]}"; do
    macos_unsigned_assets+=(--asset "$native_name=$unsigned_dir/$native_name")
  done
fi
if [[ "$has_pearl_binaries" == 0 ]]; then
  python3 "$metadata" verify-unsigned \
    --repository "$repository" \
    --tag "$tag" \
    --candidate-ref "$candidate_ref" \
    --candidate-commit "$candidate_commit" \
    --control-commit "$control_commit" \
    --provider-admission-policy "$provider_admission_policy" \
    --part macos \
    --input "$unsigned_manifest" \
    "${macos_unsigned_assets[@]}"
elif [[ -f "$unsigned_pearl_manifest" && ! -L "$unsigned_pearl_manifest" ]]; then
  python3 "$metadata" verify-unsigned \
    --repository "$repository" \
    --tag "$tag" \
    --candidate-ref "$candidate_ref" \
    --candidate-commit "$candidate_commit" \
    --control-commit "$control_commit" \
    --provider-admission-policy "$provider_admission_policy" \
    --part macos \
    --input "$unsigned_manifest" \
    "${macos_unsigned_assets[@]}"
  python3 "$metadata" verify-unsigned \
    --repository "$repository" \
    --tag "$tag" \
    --candidate-ref "$candidate_ref" \
    --candidate-commit "$candidate_commit" \
    --control-commit "$control_commit" \
    --provider-admission-policy "$provider_admission_policy" \
    --part pearl \
    --input "$unsigned_pearl_manifest" \
    "${pearl_unsigned_assets[@]}"
else
  unsigned_assets=("${macos_unsigned_assets[@]}" ${pearl_unsigned_assets[@]+"${pearl_unsigned_assets[@]}"})
  python3 "$metadata" verify-unsigned \
    --repository "$repository" \
    --tag "$tag" \
    --candidate-ref "$candidate_ref" \
    --candidate-commit "$candidate_commit" \
    --control-commit "$control_commit" \
    --provider-admission-policy "$provider_admission_policy" \
    --input "$unsigned_manifest" \
    "${unsigned_assets[@]}"
fi

signing_tmp="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/acceptance-signer.XXXXXX")"
# The trusted path is validated above before sourcing.
# shellcheck disable=SC1090,SC1091
source "$keychain_helper"
keychain_nonce="$("$openssl_bin" rand -hex 8)"
[[ "$keychain_nonce" =~ ^[0-9a-f]{16}$ ]] || die "could not generate a safe keychain nonce"
keychain="acceptance-signing-${run_id}-${run_attempt}-${keychain_nonce}.keychain"
cleanup() {
  local status=$?
  local cleanup_failed=0
  if ! acceptance_keychain_cleanup "$keychain"; then
    printf '[sign-acceptance-candidate] ERROR: could not restore and remove the signing keychain\n' >&2
    cleanup_failed=1
  fi
  rm -rf "$signing_tmp"
  if [[ "$status" == 0 && "$cleanup_failed" == 1 ]]; then
    status=1
  fi
  exit "$status"
}
trap cleanup EXIT
acceptance_keychain_capture_default || die "could not capture the existing user default keychain"

private_key="$signing_tmp/acceptance-private.pem"
derived_public_key="$signing_tmp/acceptance-public.pem"
release_private_key="$signing_tmp/release-private.pem"
release_public_key="$root/security/release-signing-public.pem"
printf '%s\n' "$MACPROVIDER_ACCEPTANCE_SIGNING_KEY_PEM" > "$private_key"
chmod 600 "$private_key"
"$openssl_bin" pkey -in "$private_key" -pubout -out "$derived_public_key"
cmp "$derived_public_key" "$acceptance_public_key" ||
  die "acceptance private key does not match the committed public key"
printf '%s\n' "$MACPROVIDER_RELEASE_SIGNING_KEY_PEM" > "$release_private_key"
chmod 600 "$release_private_key"
[[ -f "$release_public_key" && ! -L "$release_public_key" ]] || die "production compatibility public key is absent"
"$openssl_bin" pkey -in "$release_private_key" -pubout -out "$signing_tmp/release-public.pem"
cmp "$signing_tmp/release-public.pem" "$release_public_key" ||
  die "release private key does not match the committed compatibility public key"

python3 "$metadata" validate-archive --input "$cli_unsigned" --forbid-links
python3 "$metadata" validate-archive --input "$app_unsigned"
cli_work="$signing_tmp/cli"
app_work="$signing_tmp/app"
mkdir "$cli_work" "$app_work"
tar -xzf "$cli_unsigned" -C "$cli_work"
tar -xzf "$app_unsigned" -C "$app_work"
[[ -x "$cli_work/macprovider-cli" && ! -L "$cli_work/macprovider-cli" ]] || die "candidate CLI is absent or unsafe"
[[ -f "$cli_work/compatibility-set.json" && ! -L "$cli_work/compatibility-set.json" ]] ||
  die "PR589 compatibility-set manifest is absent"
[[ -d "$cli_work/compatibility-set-local" && ! -L "$cli_work/compatibility-set-local" ]] ||
  die "PR589 local compatibility set is absent"
app_root_count="$(find "$app_work" -mindepth 1 -maxdepth 1 -print | wc -l | tr -d ' ')"
[[ "$app_root_count" == 1 && -d "$app_work/Malibu.app" ]] ||
  die "Malibu archive must contain exactly one Malibu.app root"
app="$app_work/Malibu.app"
[[ -d "$app/Contents/MacOS" && -d "$app/Contents/Resources" ]] || die "Malibu.app structure is invalid"
# SPEC-025 §3.3: the protected signer independently binds the app stamp to
# the tag before any signature is produced.
app_info="$app/Contents/Info.plist"
[[ -f "$app_info" && ! -L "$app_info" ]] || die "Malibu.app Info.plist is absent or unsafe"
app_expected_stamp="$(bash "$root/scripts/malibu-app-version.sh" "$tag")" ||
  die "tag has no Malibu.app version stamp"
app_actual_stamp="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$app_info") $(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$app_info")" ||
  die "Malibu.app Info.plist lacks version or build"
[[ "$app_actual_stamp" == "$app_expected_stamp" ]] ||
  die "Malibu.app version/build $app_actual_stamp does not match $tag ($app_expected_stamp)"

python3 "$metadata" validate-provider-payload --directory "$cli_work"
# The provider payload stays at exactly nine catalog names. Reconstruct the
# release catalog in a separate directory with every release-bound external
# feed pair so catalog verification authenticates them before signing.
catalog_verify_dir="$signing_tmp/catalog-verify"
mkdir "$catalog_verify_dir"
for catalog_name in release.json trusted-keys.json tier2-catalog.json autotune-candidates.json autotune-candidates.json.sig demand-rank.json demand-rank.json.sig rate-card.json rate-card.json.sig; do
  install -m 0644 "$cli_work/catalog-release/$catalog_name" "$catalog_verify_dir/$catalog_name"
done
if [[ "$catalog_artifact_bound" == bound ]]; then
  install -m 0644 "$artifacts_unsigned" "$catalog_verify_dir/autotune-artifacts.json"
  install -m 0644 "$artifacts_sig_unsigned" "$catalog_verify_dir/autotune-artifacts.json.sig"
fi
if [[ "$catalog_cb_policy_bound" == bound ]]; then
  install -m 0644 "$cb_policy_unsigned" "$catalog_verify_dir/continuous-batching-policy.json"
  install -m 0644 "$cb_policy_sig_unsigned" "$catalog_verify_dir/continuous-batching-policy.json.sig"
fi
if [[ "$catalog_native_mtp_bound" == bound ]]; then
  for native_name in "${native_mtp_names[@]}"; do
    install -m 0644 "$unsigned_dir/$native_name" "$catalog_verify_dir/$native_name"
  done
fi
CATALOG_RELEASE_REQUIRE_SEALED_GO_VERIFIER=1 \
  python3 "$root/scripts/catalog-release.py" verify-directory \
    --directory "$catalog_verify_dir"
python3 "$compatibility" validate \
  --input "$cli_work/compatibility-set.json" \
  --payload-directory "$cli_work" \
  --expected-tag "$tag" \
  --expected-commit "$candidate_commit" \
  --expected-malibu-app-version "${app_expected_stamp%% *}" \
  --expected-provider-admission-policy "$provider_admission_policy"
python3 "$compatibility" sign \
  --input "$cli_work/compatibility-set.json" \
  --private-key "$release_private_key" \
  --openssl "$openssl_bin"
python3 "$compatibility" validate \
  --input "$cli_work/compatibility-set.json" \
  --payload-directory "$cli_work" \
  --require-signature \
  --public-key "$release_public_key" \
  --expected-tag "$tag" \
  --expected-commit "$candidate_commit" \
  --expected-malibu-app-version "${app_expected_stamp%% *}" \
  --expected-provider-admission-policy "$provider_admission_policy" \
  --openssl "$openssl_bin"

keychain_password="$("$openssl_bin" rand -hex 24)"
acceptance_keychain_create_and_select "$keychain" "$keychain_password" ||
  die "could not create and select the transient signing keychain"
printf '%s' "$APPLE_DEVELOPER_ID_CERT_P12_BASE64" | base64 -d > "$signing_tmp/developer-id.p12"
security import "$signing_tmp/developer-id.p12" \
  -k "$keychain" \
  -P "$APPLE_DEVELOPER_ID_CERT_PASSWORD" \
  -T /usr/bin/codesign \
  -T /usr/bin/security
security set-key-partition-list \
  -S apple-tool:,apple:,codesign: \
  -s -k "$keychain_password" "$keychain"
signing_identity="$(security find-identity -v -p codesigning "$keychain" | awk -F'"' '/Developer ID Application/ {print $2; exit}')"
[[ -n "$signing_identity" ]] || die "Developer ID Application identity is absent"

codesign --force \
  --options runtime \
  --timestamp \
  --identifier live.malibu.provider.cli \
  --keychain "$keychain" \
  --sign "$signing_identity" \
  "$cli_work/macprovider-cli"
codesign --verify --strict --verbose=2 "$cli_work/macprovider-cli"
"$root/scripts/require-cli-se-entitlements.sh" "$cli_work/macprovider-cli"
"$root/scripts/check-hardened-runtime.sh" "$cli_work/macprovider-cli"
cli_requirement="$(codesign -d -r- "$cli_work/macprovider-cli" 2>&1)"
grep -F 'identifier "live.malibu.provider.cli"' <<<"$cli_requirement" >/dev/null ||
  die "signed CLI lacks the stable designated requirement"

manifest_has_engine="$(
  python3 - "$cli_work/compatibility-set.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], "r", encoding="utf-8"))
comps = (doc.get("signed") or {}).get("components") or {}
print("1" if "malibu_engine" in comps else "0")
PY
)"
if [[ "$manifest_has_engine" == "1" ]]; then
  [[ -f "$cli_work/malibu-engine" && ! -L "$cli_work/malibu-engine" ]] ||
    die "Stage B compatibility-set declares malibu_engine but malibu-engine binary is missing"
  codesign --force \
    --options runtime \
    --timestamp \
    --identifier live.malibu.provider.engine \
    --keychain "$keychain" \
    --sign "$signing_identity" \
    "$cli_work/malibu-engine"
  codesign --verify --strict --verbose=2 "$cli_work/malibu-engine"
  "$root/scripts/check-hardened-runtime.sh" "$cli_work/malibu-engine"
  engine_requirement="$(codesign -d -r- "$cli_work/malibu-engine" 2>&1)"
  grep -F 'identifier "live.malibu.provider.engine"' <<<"$engine_requirement" >/dev/null ||
    die "signed engine lacks the stable designated requirement"
  codesign --verify --strict --verbose=2 \
    -R="identifier \"live.malibu.provider.engine\" and anchor apple generic and certificate leaf[subject.OU] = \"$APPLE_NOTARY_TEAM_ID\"" \
    "$cli_work/malibu-engine" ||
    die "signed engine designated requirement is not pinned to the release Team ID"
  signed_engine_arches="$(/usr/bin/lipo -archs "$cli_work/malibu-engine")"
  [[ "$signed_engine_arches" == "arm64" ]] ||
    die "signed engine binary is not exact arm64"
else
  [[ ! -e "$cli_work/malibu-engine" && ! -L "$cli_work/malibu-engine" ]] ||
    die "Stage A compatibility-set omits malibu_engine but malibu-engine is present in payload"
fi

cli_notary="$signing_tmp/macprovider-cli-notary.zip"
if [[ -f "$cli_work/malibu-engine" ]]; then
  cli_notary_stage="$signing_tmp/notary-stage"
  mkdir -p "$cli_notary_stage"
  cp -p "$cli_work/macprovider-cli" "$cli_notary_stage/macprovider-cli"
  cp -p "$cli_work/malibu-engine" "$cli_notary_stage/malibu-engine"
  /usr/bin/ditto -c -k "$cli_notary_stage" "$cli_notary"
  rm -rf "$cli_notary_stage"
else
  (cd "$cli_work" && /usr/bin/ditto -c -k --keepParent macprovider-cli "$cli_notary")
fi
"$root/scripts/notarytool-submit-with-retry.sh" "$cli_notary" \
  --apple-id "$APPLE_NOTARY_APPLE_ID" \
  --password "$APPLE_NOTARY_PASSWORD" \
  --team-id "$APPLE_NOTARY_TEAM_ID" \
  --wait
rm -f "$cli_notary"

# Embed the CLI runtime notices before the app bundle is signed.
test -s "$cli_work/THIRD-PARTY-NOTICES.txt"
install -m 0644 "$cli_work/THIRD-PARTY-NOTICES.txt" "$app/Contents/Resources/THIRD-PARTY-NOTICES.txt"
cmp "$cli_work/THIRD-PARTY-NOTICES.txt" "$app/Contents/Resources/THIRD-PARTY-NOTICES.txt"
install -m 0755 "$cli_work/macprovider-cli" "$app/Contents/MacOS/macprovider-cli"
if [[ -f "$cli_work/malibu-engine" ]]; then
  install -m 0755 "$cli_work/malibu-engine" "$app/Contents/MacOS/malibu-engine"
fi
install -m 0644 "$cli_work/compatibility-set.json" "$app/Contents/Resources/compatibility-set.json"
cmp "$cli_work/compatibility-set.json" "$app/Contents/Resources/compatibility-set.json"
[[ -d "$cli_work/catalog-release" && ! -L "$cli_work/catalog-release" ]] ||
  die "PR589 catalog-release is absent"
rm -rf "$app/Contents/Resources/compatibility-set-local" "$app/Contents/Resources/catalog-release"
cp -R "$cli_work/compatibility-set-local" "$app/Contents/Resources/compatibility-set-local"
cp -R "$cli_work/catalog-release" "$app/Contents/Resources/catalog-release"
# Malibu.app's bundled macprovider-cli loads MLX Metal kernels and SwiftPM
# resources from files adjacent to it in Contents/MacOS, exactly like the
# standalone tarball payload assembled below. Copy them in before the app is
# signed/notarized/stapled so they are sealed into the shipped bundle; without
# them the app-bundled CLI cannot run MLX Metal inference.
[[ -f "$cli_work/mlx.metallib" && ! -L "$cli_work/mlx.metallib" ]] ||
  die "provider payload lacks mlx.metallib for the Malibu.app bundle"
install -m 0644 "$cli_work/mlx.metallib" "$app/Contents/MacOS/mlx.metallib"
app_resource_bundle_count=0
for provider_bundle in mlx-swift_Cmlx.bundle swift-nio_NIOPosix.bundle; do
  if [[ -d "$cli_work/$provider_bundle" && ! -L "$cli_work/$provider_bundle" ]]; then
    rm -rf "$app/Contents/MacOS/$provider_bundle"
    cp -R "$cli_work/$provider_bundle" "$app/Contents/MacOS/$provider_bundle"
    app_resource_bundle_count=$((app_resource_bundle_count + 1))
  fi
done
[[ "$app_resource_bundle_count" -gt 0 ]] ||
  die "Malibu.app payload lacks a SwiftPM resource bundle"
# Sign the copied MLX Metal library and every nested SwiftPM resource bundle
# with the Developer ID identity BEFORE the outer app sign, matching release.yml.
# The outer app sign is non-deep (to preserve the already-signed embedded CLI
# bytes), so these nested payloads must carry their own signatures or
# `codesign --verify --strict --deep` and Apple notarization reject the app.
codesign --force \
  --timestamp \
  --keychain "$keychain" \
  --sign "$signing_identity" \
  "$app/Contents/MacOS/mlx.metallib"
while IFS= read -r -d '' nested_bundle; do
  codesign --force \
    --timestamp \
    --keychain "$keychain" \
    --sign "$signing_identity" \
    "$nested_bundle"
done < <(find "$app/Contents/MacOS" -mindepth 1 -maxdepth 1 -type d -name '*.bundle' -print0)
if [[ -d "$app/Contents/Frameworks/Sparkle.framework" ]]; then
  bash "$root/scripts/sign-malibu-sparkle-framework.sh" "$app" "$signing_identity" "$keychain"
fi
embedded_cli_sha256="$(shasum -a 256 "$app/Contents/MacOS/macprovider-cli" | awk '{print $1}')"
embedded_engine_sha256=""
if [[ -f "$app/Contents/MacOS/malibu-engine" ]]; then
  embedded_engine_sha256="$(shasum -a 256 "$app/Contents/MacOS/malibu-engine" | awk '{print $1}')"
fi
# Embed the App Attest profile and sign Malibu.app with the entitlements
# derived from it. The embedded CLI keeps no entitlements.
app_attest_profile="$signing_tmp/malibu-app-attest.provisionprofile"
malibu_entitlements="$signing_tmp/Malibu-release.entitlements"
( umask 077; printf '%s' "$MALIBU_APP_ATTEST_PROFILE_BASE64" | base64 -d > "$app_attest_profile" )
python3 "$root/scripts/prepare-malibu-app-attest-signing.py" prepare \
  --profile "$app_attest_profile" \
  --team "$APPLE_NOTARY_TEAM_ID" \
  --base "$root/phase3-binary/app/Malibu.entitlements" \
  --app "$app" \
  --out "$malibu_entitlements"
codesign --force \
  --options runtime \
  --timestamp \
  --entitlements "$malibu_entitlements" \
  --keychain "$keychain" \
  --sign "$signing_identity" \
  "$app"
python3 "$root/scripts/prepare-malibu-app-attest-signing.py" verify \
  --app "$app" \
  --team "$APPLE_NOTARY_TEAM_ID" \
  --entitlements "$malibu_entitlements" \
  --profile "$app_attest_profile"
[[ "$(shasum -a 256 "$app/Contents/MacOS/macprovider-cli" | awk '{print $1}')" == "$embedded_cli_sha256" ]] ||
  die "outer Malibu signing changed the already-signed embedded CLI"
if [[ -n "$embedded_engine_sha256" ]]; then
  [[ "$(shasum -a 256 "$app/Contents/MacOS/malibu-engine" | awk '{print $1}')" == "$embedded_engine_sha256" ]] ||
    die "outer Malibu signing changed the already-signed embedded engine"
  codesign --verify --strict --verbose=2 \
    -R="identifier \"live.malibu.provider.engine\" and anchor apple generic and certificate leaf[subject.OU] = \"$APPLE_NOTARY_TEAM_ID\"" \
    "$app/Contents/MacOS/malibu-engine" ||
    die "bundled engine designated requirement is not pinned to the release Team ID"
fi
"$root/scripts/require-cli-se-entitlements.sh" "$app/Contents/MacOS/macprovider-cli"
"$root/scripts/check-hardened-runtime.sh" "$app"
codesign --verify --strict --verbose=2 --deep "$app"
app_notary="$signing_tmp/Malibu-notary.zip"
/usr/bin/ditto -c -k --keepParent "$app" "$app_notary"
"$root/scripts/notarytool-submit-with-retry.sh" "$app_notary" \
  --apple-id "$APPLE_NOTARY_APPLE_ID" \
  --password "$APPLE_NOTARY_PASSWORD" \
  --team-id "$APPLE_NOTARY_TEAM_ID" \
  --wait
rm -f "$app_notary"
xcrun stapler staple "$app"
xcrun stapler validate "$app"
spctl -a -vvv -t exec "$app"
# Fail closed if the shipped app bundle is missing the adjacent MLX Metal
# library the bundled CLI needs (mirrors verify-tier2-provider-release.sh so a
# packaging regression can never reach a published DMG again).
[[ -f "$app/Contents/MacOS/mlx.metallib" ]] ||
  die "signed Malibu.app lacks adjacent mlx.metallib for the bundled macprovider-cli"
# Every metallib this candidate ships carries every kernel the pinned MLX core
# loads by name (CLI 1.8.254 shipped without gather_mm_offsets), judged by the
# candidate commit's own manifest.
mlx_manifest="$signing_tmp/mlx-metallib-required-kernels.json"
mlx_manifest_path="phase3-binary/mlx-metallib-required-kernels.json"
if git -C "$root" cat-file -e "$candidate_commit:$mlx_manifest_path" 2>/dev/null; then
  git -C "$root" show "$candidate_commit:$mlx_manifest_path" >"$mlx_manifest"
else
  curl -fsSL --proto '=https' --max-time 60 \
    "https://raw.githubusercontent.com/$repository/$candidate_commit/$mlx_manifest_path" -o "$mlx_manifest" ||
    die "cannot read $mlx_manifest_path at candidate commit $candidate_commit"
fi
mlx_shipped_metallibs=("$cli_work/mlx.metallib" "$app/Contents/MacOS/mlx.metallib")
for bundled_metallib in \
  "$cli_work/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" \
  "$app/Contents/MacOS/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"; do
  [[ -f "$bundled_metallib" ]] && mlx_shipped_metallibs+=("$bundled_metallib")
done
python3 "$root/scripts/mlx-metallib-kernels.py" check \
  --manifest "$mlx_manifest" "${mlx_shipped_metallibs[@]}" ||
  die "a shipped metallib lacks kernels the pinned MLX core loads by name"

mkdir "$output_dir"
provider_asset="$output_dir/macprovider-cli-${tag}-darwin-arm64.tar.gz"
malibu_asset="$output_dir/Malibu-${tag}.dmg"
provider_archive_members=(
  macprovider-cli
  mlx.metallib
  THIRD-PARTY-NOTICES.txt
  compatibility-set.json
  compatibility-set-local
  catalog-release
)
provider_bundle_count=0
for provider_bundle in mlx-swift_Cmlx.bundle swift-nio_NIOPosix.bundle; do
  if [[ -d "$cli_work/$provider_bundle" ]]; then
    provider_archive_members+=("$provider_bundle")
    provider_bundle_count=$((provider_bundle_count + 1))
  fi
done
[[ "$provider_bundle_count" -gt 0 ]] || die "signed provider payload lacks a SwiftPM resource bundle"
if [[ -f "$cli_work/malibu-engine" ]]; then
  provider_archive_members+=(malibu-engine)
fi
tar -czf "$provider_asset" -C "$cli_work" "${provider_archive_members[@]}"
python3 "$metadata" validate-archive --input "$provider_asset" --forbid-links
# Issue #1842: derive the signed CLI code identity from the exact provider
# tarball bytes; build-pearl binds it into the signed pearl-release.json.
provider_cli_version="$(python3 - "$cli_work/compatibility-set.json" <<'PY'
import json, sys
print(json.load(open(sys.argv[1], encoding="utf-8"))["signed"]["components"]["provider_cli"]["version"])
PY
)"
provider_code_identity="$signing_tmp/provider-code-identity.json"
python3 "$code_identity" \
  --tarball "$provider_asset" \
  --binary-version "$provider_cli_version" \
  --expect-sha256 "$(shasum -a 256 "$cli_work/macprovider-cli" | awk '{print $1}')" \
  --output "$provider_code_identity"
dmg_stage="$signing_tmp/dmg"
mkdir "$dmg_stage"
cp -R "$app" "$dmg_stage/Malibu.app"
ln -s /Applications "$dmg_stage/Applications"
hdiutil create -volname Malibu -srcfolder "$dmg_stage" -ov -format UDZO "$malibu_asset"
codesign --sign "$signing_identity" --keychain "$keychain" --timestamp "$malibu_asset"
"$root/scripts/notarytool-submit-with-retry.sh" "$malibu_asset" \
  --apple-id "$APPLE_NOTARY_APPLE_ID" \
  --password "$APPLE_NOTARY_PASSWORD" \
  --team-id "$APPLE_NOTARY_TEAM_ID" \
  --wait
xcrun stapler staple "$malibu_asset"
xcrun stapler validate "$malibu_asset"
# install.sh refuses any release asset above RELEASE_ASSET_MAX_BYTES.
release_asset_max_bytes="$(sed -n 's/^RELEASE_ASSET_MAX_BYTES=\([0-9][0-9]*\)$/\1/p' "$root/phase3-binary/dist/install.sh")"
[[ "$release_asset_max_bytes" =~ ^[0-9]+$ ]] || die "install.sh RELEASE_ASSET_MAX_BYTES not found"
for sized_asset in "$provider_asset" "$malibu_asset"; do
  sized_bytes="$(wc -c <"$sized_asset" | tr -d ' ')"
  (( sized_bytes < release_asset_max_bytes )) ||
    die "$(basename "$sized_asset") is $sized_bytes bytes; install.sh accepts at most $release_asset_max_bytes"
done

pearl_binary_args=()
pearl_artifact_args=()
pearl_signed_assets=()
if [[ "$has_pearl_binaries" == 1 ]]; then
  install -m 0755 "$coordinator" "$output_dir/coordinator-linux-amd64"
  install -m 0755 "$coordinator_cli" "$output_dir/coordinator-cli-linux-amd64"
  install -m 0755 "$gateway" "$output_dir/gateway-linux-amd64"
  pearl_binary_args=(
    --coordinator "$output_dir/coordinator-linux-amd64"
    --coordinator-cli "$output_dir/coordinator-cli-linux-amd64"
    --gateway "$output_dir/gateway-linux-amd64"
  )
  pearl_artifact_args=(
    --artifact "coordinator=$output_dir/coordinator-linux-amd64"
    --artifact "coordinator_cli=$output_dir/coordinator-cli-linux-amd64"
    --artifact "gateway=$output_dir/gateway-linux-amd64"
  )
  pearl_signed_assets=(
    "$output_dir/coordinator-linux-amd64"
    "$output_dir/coordinator-cli-linux-amd64"
    "$output_dir/gateway-linux-amd64"
  )
fi
install -m 0644 "$toolchain" "$output_dir/release-toolchain.json"
install -m 0644 "$cli_work/compatibility-set.json" "$output_dir/compatibility-set.json"
for catalog_name in release.json trusted-keys.json tier2-catalog.json autotune-candidates.json autotune-candidates.json.sig demand-rank.json demand-rank.json.sig rate-card.json rate-card.json.sig; do
  install -m 0644 "$cli_work/catalog-release/$catalog_name" "$output_dir/$catalog_name"
done
if [[ "$catalog_artifact_bound" == bound ]]; then
  # The pair comes from the verified unsigned inputs, not from the payload.
  install -m 0644 "$artifacts_unsigned" "$output_dir/autotune-artifacts.json"
  install -m 0644 "$artifacts_sig_unsigned" "$output_dir/autotune-artifacts.json.sig"
fi
if [[ "$catalog_cb_policy_bound" == bound ]]; then
  install -m 0644 "$cb_policy_unsigned" "$output_dir/continuous-batching-policy.json"
  install -m 0644 "$cb_policy_sig_unsigned" "$output_dir/continuous-batching-policy.json.sig"
fi
if [[ "$catalog_native_mtp_bound" == bound ]]; then
  for native_name in "${native_mtp_names[@]}"; do
    install -m 0644 "$unsigned_dir/$native_name" "$output_dir/$native_name"
  done
fi

python3 "$metadata" build-pearl \
  --repository "$repository" \
  --tag "$tag" \
  --commit "$candidate_commit" \
  --compatibility-manifest "$output_dir/compatibility-set.json" \
  --provider-admission-policy "$provider_admission_policy" \
  --channel "$pearl_channel" \
  --catalog-directory "$output_dir" \
  --provider-code-identity "$provider_code_identity" \
  ${pearl_binary_args[@]+"${pearl_binary_args[@]}"} \
  --output "$output_dir/pearl-release.json"
pearl_signing_key="$private_key"
pearl_verification_key="$derived_public_key"
if [[ "$promotion_ready" == true ]]; then
  pearl_signing_key="$release_private_key"
  pearl_verification_key="$release_public_key"
fi
"$openssl_bin" dgst -sha256 -sign "$pearl_signing_key" \
  -out "$output_dir/pearl-release.json.sig" "$output_dir/pearl-release.json"
"$openssl_bin" dgst -sha256 -verify "$pearl_verification_key" \
  -signature "$output_dir/pearl-release.json.sig" "$output_dir/pearl-release.json"

artifact_arguments=(
  --artifact "provider_cli=$provider_asset"
  --artifact "malibu_app=$malibu_asset"
  ${pearl_artifact_args[@]+"${pearl_artifact_args[@]}"}
  --artifact "compatibility_manifest=$output_dir/compatibility-set.json"
  --artifact "catalog_manifest=$output_dir/release.json"
  --artifact "catalog_tier2=$output_dir/tier2-catalog.json"
  --artifact "catalog_trusted_keys=$output_dir/trusted-keys.json"
  --artifact "catalog_candidates=$output_dir/autotune-candidates.json"
  --artifact "catalog_candidates_signature=$output_dir/autotune-candidates.json.sig"
  --artifact "catalog_demand=$output_dir/demand-rank.json"
  --artifact "catalog_demand_signature=$output_dir/demand-rank.json.sig"
  --artifact "catalog_rate_card=$output_dir/rate-card.json"
  --artifact "catalog_rate_card_signature=$output_dir/rate-card.json.sig"
  --artifact "pearl_metadata=$output_dir/pearl-release.json"
  --artifact "pearl_metadata_signature=$output_dir/pearl-release.json.sig"
)
python3 "$artifact_index" build \
  --output "$output_dir/compatibility-artifact-index.json" \
  --compatibility-manifest "$output_dir/compatibility-set.json" \
  --repository "$repository" \
  --tag "$tag" \
  --commit "$candidate_commit" \
  "${artifact_arguments[@]}"
python3 "$artifact_index" validate \
  --input "$output_dir/compatibility-artifact-index.json" \
  --compatibility-manifest "$output_dir/compatibility-set.json" \
  --repository "$repository" \
  --tag "$tag" \
  --commit "$candidate_commit" \
  "${artifact_arguments[@]}"
python3 "$release_discovery" \
  --sequence "$run_id" \
  --attempt "$run_attempt" \
  --compatibility-manifest "$output_dir/compatibility-set.json" \
  --target-artifact-index "$output_dir/compatibility-artifact-index.json" \
  --private-key "$release_private_key" \
  --public-key "$release_public_key" \
  --openssl "$openssl_bin" \
  --output "$output_dir/macprovider-release-discovery.json" \
  --signature "$output_dir/macprovider-release-discovery.json.sig"

release_assets=(
  "$provider_asset"
  "$malibu_asset"
  "$output_dir/release-toolchain.json"
  ${pearl_signed_assets[@]+"${pearl_signed_assets[@]}"}
  "$output_dir/compatibility-set.json"
  "$output_dir/release.json"
  "$output_dir/tier2-catalog.json"
  "$output_dir/trusted-keys.json"
  "$output_dir/autotune-candidates.json"
  "$output_dir/autotune-candidates.json.sig"
  "$output_dir/demand-rank.json"
  "$output_dir/demand-rank.json.sig"
  "$output_dir/rate-card.json"
  "$output_dir/rate-card.json.sig"
  "$output_dir/pearl-release.json"
  "$output_dir/pearl-release.json.sig"
  "$output_dir/compatibility-artifact-index.json"
  "$output_dir/macprovider-release-discovery.json"
  "$output_dir/macprovider-release-discovery.json.sig"
)
if [[ "$catalog_artifact_bound" == bound ]]; then
  release_assets+=(
    "$output_dir/autotune-artifacts.json"
    "$output_dir/autotune-artifacts.json.sig"
  )
fi
if [[ "$catalog_cb_policy_bound" == bound ]]; then
  release_assets+=(
    "$output_dir/continuous-batching-policy.json"
    "$output_dir/continuous-batching-policy.json.sig"
  )
fi
if [[ "$catalog_native_mtp_bound" == bound ]]; then
  for native_name in "${native_mtp_names[@]}"; do
    release_assets+=("$output_dir/$native_name")
  done
fi
python3 "$root/scripts/build-release-provenance.py" \
  "$tag" "$candidate_commit" "$repository" "$release_prerelease" \
  "$output_dir/release-toolchain.json" \
  "$output_dir/release-provenance.json" \
  "${release_assets[@]}"
release_assets+=("$output_dir/release-provenance.json")
python3 - "$output_dir" "$output_dir/release-assets.txt" "${release_assets[@]}" <<'PY'
import os
import pathlib
import re
import stat
import sys

root = pathlib.Path(sys.argv[1]).resolve()
output = pathlib.Path(sys.argv[2])
paths = [pathlib.Path(value) for value in sys.argv[3:]]
names = []
for path in paths:
    info = path.lstat()
    if path.parent.resolve() != root or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise SystemExit(f"unsafe acceptance release asset: {path}")
    if not re.fullmatch(r"[A-Za-z0-9._-]+", path.name) or path.name in names:
        raise SystemExit(f"invalid or duplicate acceptance release asset name: {path.name}")
    names.append(path.name)
descriptor = os.open(output, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
try:
    with os.fdopen(descriptor, "w", encoding="ascii") as handle:
        handle.write("".join(f"{name}\n" for name in sorted(names)))
        handle.flush()
        os.fsync(handle.fileno())
except Exception:
    output.unlink(missing_ok=True)
    raise
PY

checksum_arguments=()
for release_asset in "${release_assets[@]}"; do
  checksum_arguments+=(--asset "$(basename "$release_asset")=$release_asset")
done
python3 "$metadata" build-checksums \
  --output "$output_dir/checksums.txt" \
  "${checksum_arguments[@]}"

read -r issued_at expires_at < <(python3 - <<'PY'
import datetime as dt

issued = dt.datetime.now(dt.timezone.utc).replace(microsecond=0)
expires = issued + dt.timedelta(hours=24)
print(issued.strftime("%Y-%m-%dT%H:%M:%SZ"), expires.strftime("%Y-%m-%dT%H:%M:%SZ"))
PY
)
python3 "$metadata" sign \
  --repository "$repository" \
  --tag "$tag" \
  --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" \
  --control-commit "$control_commit" \
  --run-id "$run_id" \
  --run-attempt "$run_attempt" \
  --compatibility-manifest "$output_dir/compatibility-set.json" \
  --checksums "$output_dir/checksums.txt" \
  --issued-at "$issued_at" \
  --expires-at "$expires_at" \
  --private-key "$private_key" \
  --openssl "$openssl_bin" \
  --output "$output_dir/acceptance-candidate.json" \
  --signature "$output_dir/acceptance-candidate.json.sig"
python3 "$metadata" verify \
  --input "$output_dir/acceptance-candidate.json" \
  --signature "$output_dir/acceptance-candidate.json.sig" \
  --public-key "$acceptance_public_key" \
  --checksums "$output_dir/checksums.txt" \
  --repository "$repository" \
  --tag "$tag" \
  --candidate-ref "$candidate_ref" \
  --candidate-commit "$candidate_commit" \
  --control-commit "$control_commit" \
  --run-id "$run_id" \
  --run-attempt "$run_attempt" \
  --now "$issued_at" \
  --openssl "$openssl_bin"

if find "$output_dir" -mindepth 1 -type l -print -quit | grep -q .; then
  die "acceptance output contains a symlink"
fi
printf '[sign-acceptance-candidate] ok: %s at %s, expires %s\n' "$tag" "$candidate_commit" "$expires_at"
