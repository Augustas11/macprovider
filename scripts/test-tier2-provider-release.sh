#!/usr/bin/env bash
# Hermetic checks for scripts/verify-tier2-provider-release.sh.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
VERIFIER="$REPO_ROOT/scripts/verify-tier2-provider-release.sh"

die() { printf '[tier2-provider-release-test] ERROR: %s\n' "$*" >&2; exit 1; }
log() { printf '[tier2-provider-release-test] %s\n' "$*" >&2; }

sha256_file() {
  local path="$1"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$path" | awk '{print $1}'
    return
  fi
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$path" | awk '{print $1}'
    return
  fi
  die "missing shasum or sha256sum"
}

assert_contains() {
  local path="$1"
  local needle="$2"
  grep -q -- "$needle" "$path" || {
    printf '%s\n' "--- $path ---" >&2
    cat "$path" >&2 || true
    die "expected $path to contain: $needle"
  }
}

TMP_BASE="${TMPDIR:-/tmp}"
WORKDIR="$(mktemp -d "$TMP_BASE/tier2-provider-release-test.XXXXXX")"
cleanup() {
  case "$WORKDIR" in
    "$TMP_BASE"/tier2-provider-release-test.*) rm -rf "$WORKDIR" ;;
    *) die "refusing to remove unexpected workdir: $WORKDIR" ;;
  esac
}
trap cleanup EXIT

make_fake_binary() {
  local dir="$1"
  local version="$2"
  local include_surfaces="$3"
  mkdir -p "$dir"
  cat >"$dir/macprovider-cli" <<EOF
#!/usr/bin/env bash
if [ -n "\${EXECUTION_MARKER:-}" ]; then
  printf 'executed\n' >"\$EXECUTION_MARKER"
fi
if [ "\${1:-}" = "--version" ]; then
  printf '%s\n' "$version"
  exit 0
fi
exit 0
EOF
  printf '%s\n' 'fixture metal library' >"$dir/mlx.metallib"
  if [ "$include_surfaces" = "1" ]; then
    cat >>"$dir/macprovider-cli" <<'EOF'
# provider_ecdh_public_key
# tier2_capabilities
# selected_aead_suite
# attestation_token
# certificate_signing_request
# MACPROVIDER_TIER2_MDA_ARTIFACT_PATH
# A256GCM
# inference_response_chunk
EOF
  fi
  chmod +x "$dir/macprovider-cli"
}

make_release_fixture() {
  local fixture_dir="$1"
  local version="$2"
  local include_surfaces="$3"
  local package_mode="${4:-none}"
  local app_mode="${5:-none}"
  mkdir -p "$fixture_dir"
  local binary_dir="$fixture_dir/bin"
  local asset="$fixture_dir/macprovider-cli-v$version-darwin-arm64.tar.gz"
  local pkg_asset="$fixture_dir/macprovider-cli-v$version-darwin-arm64.pkg"
  local app_asset="$fixture_dir/Malibu-v$version.dmg"
  make_fake_binary "$binary_dir" "$version" "$include_surfaces"
  tar -czf "$asset" -C "$binary_dir" macprovider-cli mlx.metallib
  sha256_file "$asset" | awk -v asset="$(basename "$asset")" '{ print $1 "  " asset }' >"$fixture_dir/checksums.txt"
  case "$package_mode" in
    none)
      ;;
    good|bad-extra)
      local pkg_root="$fixture_dir/pkg-root"
      mkdir -p "$pkg_root/Payload/example.bundle"
      cp "$binary_dir/macprovider-cli" "$pkg_root/Payload/macprovider-cli"
      if [ -f "$binary_dir/mlx.metallib" ]; then
        cp "$binary_dir/mlx.metallib" "$pkg_root/Payload/mlx.metallib"
      fi
      printf '%s\n' 'fixture notice' >"$pkg_root/Payload/THIRD-PARTY-NOTICES.txt"
      printf '%s\n' 'fixture bundle' >"$pkg_root/Payload/example.bundle/info.txt"
      if [ "$package_mode" = "bad-extra" ]; then
        printf '%s\n' 'unexpected' >"$pkg_root/Payload/unexpected.txt"
      fi
      tar -czf "$pkg_asset" -C "$pkg_root" Payload
      sha256_file "$pkg_asset" | awk -v asset="$(basename "$pkg_asset")" '{ print $1 "  " asset }' >>"$fixture_dir/checksums.txt"
      ;;
    *)
      die "unknown package fixture mode: $package_mode"
      ;;
  esac
  case "$app_mode" in
    none)
      ;;
    good|bad-cli|bad-version|bad-build)
      local app_root="$fixture_dir/app-root"
      mkdir -p "$app_root/Malibu.app/Contents/MacOS"
      local app_plist_version app_plist_build
      read -r app_plist_version app_plist_build <<<"$(bash "$REPO_ROOT/scripts/malibu-app-version.sh" "v$version")"
      case "$app_mode" in
        bad-version) app_plist_version="1.8.224" ;;
        bad-build) app_plist_build="224" ;;
      esac
      python3 -c '
import plistlib, sys
with open(sys.argv[1], "wb") as handle:
    plistlib.dump({"CFBundleIdentifier": "tech.malibu.app", "CFBundleShortVersionString": sys.argv[2], "CFBundleVersion": sys.argv[3]}, handle)
' "$app_root/Malibu.app/Contents/Info.plist" "$app_plist_version" "$app_plist_build"
      printf '%s\n' '#!/usr/bin/env bash' 'exit 0' >"$app_root/Malibu.app/Contents/MacOS/Malibu"
      cp "$binary_dir/macprovider-cli" "$app_root/Malibu.app/Contents/MacOS/macprovider-cli"
      if [ "$app_mode" = "bad-cli" ]; then
        printf '%s\n' '# app signing mutated this copy' >>"$app_root/Malibu.app/Contents/MacOS/macprovider-cli"
      fi
      cp "$binary_dir/mlx.metallib" "$app_root/Malibu.app/Contents/MacOS/mlx.metallib"
      chmod +x "$app_root/Malibu.app/Contents/MacOS/Malibu" "$app_root/Malibu.app/Contents/MacOS/macprovider-cli"
      (cd "$app_root" && python3 - "$app_asset" <<'PY'
import os
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1], "w", zipfile.ZIP_DEFLATED) as archive:
    for root, dirs, files in os.walk("Malibu.app"):
        archive.write(root, root + "/")
        for file_name in files:
            path = os.path.join(root, file_name)
            archive.write(path, path)
PY
      )
      sha256_file "$app_asset" | awk -v asset="$(basename "$app_asset")" '{ print $1 "  " asset }' >>"$fixture_dir/checksums.txt"
      ;;
    *)
      die "unknown app fixture mode: $app_mode"
      ;;
  esac
  openssl dgst -sha256 -sign "$WORKDIR/private.pem" -out "$fixture_dir/checksums.txt.sig" "$fixture_dir/checksums.txt"
}

cat >"$WORKDIR/curl" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
out=""
url=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o)
      out="$2"
      shift 2
      ;;
    -*)
      shift
      ;;
    *)
      url="$1"
      shift
      ;;
  esac
done
[ -n "$out" ] || exit 2
[ -n "$url" ] || exit 2
name="${url##*/}"
case "$name" in
  macprovider-cli-*-darwin-arm64.tar.gz|macprovider-cli-*-darwin-arm64.pkg|Malibu-v*.dmg|checksums.txt|checksums.txt.sig)
    cp "$RELEASE_FIXTURE_DIR/$name" "$out"
    ;;
  *)
    exit 22
    ;;
esac
SH
chmod +x "$WORKDIR/curl"

cat >"$WORKDIR/pkgutil" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[ "${1:-}" = "--expand-full" ] || exit 2
pkg_path="$2"
expanded_dir="$3"
mkdir -p "$expanded_dir"
tar -xzf "$pkg_path" -C "$expanded_dir"
SH
chmod +x "$WORKDIR/pkgutil"

cat >"$WORKDIR/spctl" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$WORKDIR/spctl"

cat >"$WORKDIR/codesign" <<'SH'
#!/usr/bin/env bash
exit 0
SH
chmod +x "$WORKDIR/codesign"

cat >"$WORKDIR/xcrun" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "stapler" ] && [ "${2:-}" = "validate" ]; then
  # STAPLER_FAILURES: a file holding how many calls fail with
  # STAPLER_MESSAGE before validation passes.
  if [ -n "${STAPLER_FAILURES:-}" ]; then
    left="$(cat "$STAPLER_FAILURES")"
    printf '%s\n' "$((left + 0))" >>"$STAPLER_FAILURES.calls"
    if [ "$left" -gt 0 ]; then
      printf '%s\n' "$((left - 1))" >"$STAPLER_FAILURES"
      printf '%s\n' "$STAPLER_MESSAGE" >&2
      exit 65
    fi
  fi
  exit 0
fi
exit 2
SH
chmod +x "$WORKDIR/xcrun"

cat >"$WORKDIR/hdiutil" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
if [ "${1:-}" = "attach" ]; then
  mount=""
  archive=""
  shift
  while [ "$#" -gt 0 ]; do
    case "$1" in
      -mountpoint)
        mount="$2"
        shift 2
        ;;
      -*)
        shift
        ;;
      *)
        archive="$1"
        shift
        ;;
    esac
  done
  [ -n "$mount" ] && [ -n "$archive" ] || exit 2
  mkdir -p "$mount"
  python3 - "$archive" "$mount" <<'PY'
import sys
import zipfile

with zipfile.ZipFile(sys.argv[1]) as archive:
    archive.extractall(sys.argv[2])
PY
  chmod +x "$mount/Malibu.app/Contents/MacOS/Malibu" "$mount/Malibu.app/Contents/MacOS/macprovider-cli"
  exit 0
fi
if [ "${1:-}" = "detach" ]; then
  exit 0
fi
exit 2
SH
chmod +x "$WORKDIR/hdiutil"

cat >"$WORKDIR/lipo" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
[ "${1:-}" = "-archs" ] || exit 2
[ -f "${2:-}" ] || exit 2
printf 'arm64\n'
SH
chmod +x "$WORKDIR/lipo"

openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$WORKDIR/private.pem" >/dev/null 2>&1
openssl pkey -in "$WORKDIR/private.pem" -pubout -out "$WORKDIR/public.pem" >/dev/null 2>&1
PUBLIC_KEY_PEM="$(cat "$WORKDIR/public.pem")"

good_fixture="$WORKDIR/good-release"
make_release_fixture "$good_fixture" "1.2.6" "1"

PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$good_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  "$VERIFIER" >"$WORKDIR/good.out" 2>"$WORKDIR/good.err"
assert_contains "$WORKDIR/good.err" "no Malibu.app DMG entry in checksums.txt; app-track release absent"
assert_contains "$WORKDIR/good.err" "SPEC-008 B6 provider GitHub Release verifier passed"

bad_sig_fixture="$WORKDIR/bad-signature"
cp -R "$good_fixture" "$bad_sig_fixture"
printf 'bad-signature' >"$bad_sig_fixture/checksums.txt.sig"
if PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$bad_sig_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  "$VERIFIER" >"$WORKDIR/bad-sig.out" 2>"$WORKDIR/bad-sig.err"; then
  die "bad signature unexpectedly passed"
fi
assert_contains "$WORKDIR/bad-sig.err" "checksums.txt signature verification failed"

bad_sha_fixture="$WORKDIR/bad-sha"
cp -R "$good_fixture" "$bad_sha_fixture"
bad_asset="$bad_sha_fixture/macprovider-cli-v1.2.6-darwin-arm64.tar.gz"
printf 'tampered' >>"$bad_asset"
if PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$bad_sha_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  "$VERIFIER" >"$WORKDIR/bad-sha.out" 2>"$WORKDIR/bad-sha.err"; then
  die "bad sha unexpectedly passed"
fi
assert_contains "$WORKDIR/bad-sha.err" "provider artifact sha256 mismatch"

missing_surface_fixture="$WORKDIR/missing-surface"
make_release_fixture "$missing_surface_fixture" "1.2.6" "0"
if PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$missing_surface_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  "$VERIFIER" >"$WORKDIR/missing-surface.out" 2>"$WORKDIR/missing-surface.err"; then
  die "missing Tier-2 surface unexpectedly passed"
fi
assert_contains "$WORKDIR/missing-surface.err" "provider binary lacks Tier-2 surface string"

package_fixture="$WORKDIR/package-release"
make_release_fixture "$package_fixture" "1.2.6" "1" "good"
PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$package_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  "$VERIFIER" >"$WORKDIR/package.out" 2>"$WORKDIR/package.err"
assert_contains "$WORKDIR/package.err" "provider package sha256 verified"
assert_contains "$WORKDIR/package.err" "provider package binary matches tarball binary"
assert_contains "$WORKDIR/package.err" "provider package version ok"

structural_marker="$WORKDIR/structural-executed"
PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$package_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  PROVIDER_RUNTIME_MODE=structural \
  PROVIDER_EXPECTED_ARCHES=arm64 \
  PROVIDER_LIPO_BIN="$WORKDIR/lipo" \
  EXECUTION_MARKER="$structural_marker" \
  "$VERIFIER" >"$WORKDIR/structural.out" 2>"$WORKDIR/structural.err"
[ ! -e "$structural_marker" ] || die "structural verification executed the target provider binary"
assert_contains "$WORKDIR/structural.err" "provider package architecture ok: arm64"
assert_contains "$WORKDIR/structural.err" "provider package runtime execution deferred"
assert_contains "$WORKDIR/structural.err" "provider architecture ok: arm64"

if PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$good_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  PROVIDER_RUNTIME_MODE=structural \
  "$VERIFIER" >"$WORKDIR/missing-arches.out" 2>"$WORKDIR/missing-arches.err"; then
  die "structural mode without expected arches unexpectedly passed"
fi
assert_contains "$WORKDIR/missing-arches.err" "structural mode requires PROVIDER_EXPECTED_ARCHES"

app_fixture="$WORKDIR/app-release"
make_release_fixture "$app_fixture" "1.2.6" "1" "none" "good"
PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$app_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  "$VERIFIER" >"$WORKDIR/app.out" 2>"$WORKDIR/app.err"
assert_contains "$WORKDIR/app.err" "Malibu.app DMG sha256 verified"
assert_contains "$WORKDIR/app.err" "Malibu.app bundled binary matches tarball binary"
assert_contains "$WORKDIR/app.err" "Malibu.app code signature verified"
assert_contains "$WORKDIR/app.err" "Malibu.app DMG stapler validation passed"
assert_contains "$WORKDIR/app.err" "Malibu.app Gatekeeper assessment passed"

bad_app_fixture="$WORKDIR/bad-app-release"
make_release_fixture "$bad_app_fixture" "1.2.6" "1" "none" "bad-cli"
if PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$bad_app_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  "$VERIFIER" >"$WORKDIR/bad-app.out" 2>"$WORKDIR/bad-app.err"; then
  die "mismatched Malibu.app CLI unexpectedly passed"
fi
assert_contains "$WORKDIR/bad-app.err" "Malibu.app bundled binary sha256 differs from tarball binary"
assert_contains "$WORKDIR/app.err" "Malibu.app version matches release tag: 1.2.6 6"

stale_app_fixture="$WORKDIR/stale-app-release"
make_release_fixture "$stale_app_fixture" "1.2.6" "1" "none" "bad-version"
if PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$stale_app_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  "$VERIFIER" >"$WORKDIR/stale-app.out" 2>"$WORKDIR/stale-app.err"; then
  die "stale Malibu.app version stamp unexpectedly passed"
fi
assert_contains "$WORKDIR/stale-app.err" "Malibu.app version/build 1.8.224 6 does not match release tag v1.2.6"

stale_build_fixture="$WORKDIR/stale-build-release"
make_release_fixture "$stale_build_fixture" "1.2.6" "1" "none" "bad-build"
if PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$stale_build_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  "$VERIFIER" >"$WORKDIR/stale-build.out" 2>"$WORKDIR/stale-build.err"; then
  die "stale Malibu.app build stamp unexpectedly passed"
fi
assert_contains "$WORKDIR/stale-build.err" "Malibu.app version/build 1.2.6 224 does not match release tag v1.2.6"

bad_package_fixture="$WORKDIR/bad-package-release"
make_release_fixture "$bad_package_fixture" "1.2.6" "1" "bad-extra"
if PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$bad_package_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  "$VERIFIER" >"$WORKDIR/bad-package.out" 2>"$WORKDIR/bad-package.err"; then
  die "unexpected package payload member unexpectedly passed"
fi
assert_contains "$WORKDIR/bad-package.err" "unexpected provider package payload member"

if PATH="$WORKDIR:$PATH" \
  CURL_BIN="$WORKDIR/curl" \
  RELEASE_FIXTURE_DIR="$good_fixture" \
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
  RELEASE_TAG=v1.2.6 \
  DOWNLOAD_ATTEMPTS=abc \
  "$VERIFIER" >"$WORKDIR/bad-attempts.out" 2>"$WORKDIR/bad-attempts.err"; then
  die "invalid DOWNLOAD_ATTEMPTS unexpectedly passed"
fi
assert_contains "$WORKDIR/bad-attempts.err" "DOWNLOAD_ATTEMPTS must be a positive integer"

# Stapler validation: a network error is retried with backoff; a definitive
# result fails on the first answer.
run_stapler_case() { # NAME FAILURES MESSAGE [ENV...]
  local name="$1" failures="$2" message="$3"
  shift 3
  printf '%s\n' "$failures" >"$WORKDIR/$name.failures"
  rm -f "$WORKDIR/$name.failures.calls"
  env PATH="$WORKDIR:$PATH" \
    CURL_BIN="$WORKDIR/curl" \
    RELEASE_FIXTURE_DIR="$app_fixture" \
    MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$PUBLIC_KEY_PEM" \
    RELEASE_TAG=v1.2.6 \
    DOWNLOAD_RETRY_SLEEP=0 \
    STAPLER_FAILURES="$WORKDIR/$name.failures" \
    STAPLER_MESSAGE="$message" \
    "$@" \
    "$VERIFIER" >"$WORKDIR/$name.out" 2>"$WORKDIR/$name.err"
}
network_error="Could not validate ticket for x: Error Domain=NSURLErrorDomain Code=-1005 \"The network connection was lost.\""
run_stapler_case stapler-network 2 "$network_error" ||
  die "stapler validation did not recover from a transient network error"
assert_contains "$WORKDIR/stapler-network.err" "could not reach Apple, retrying"
assert_contains "$WORKDIR/stapler-network.err" "Malibu.app DMG stapler validation passed"
if run_stapler_case stapler-definitive 1 "x does not have a ticket stapled to it."; then
  die "a missing stapled ticket unexpectedly passed"
fi
[ "$(wc -l <"$WORKDIR/stapler-definitive.failures.calls" | tr -d ' ')" = 1 ] ||
  die "a definitive stapler failure was retried"
assert_contains "$WORKDIR/stapler-definitive.err" "stapler validation failed"
if run_stapler_case stapler-exhausted 9 "$network_error" NOTARY_ATTEMPTS=3; then
  die "stapler validation passed while Apple stayed unreachable"
fi
[ "$(wc -l <"$WORKDIR/stapler-exhausted.failures.calls" | tr -d ' ')" = 3 ] ||
  die "stapler network retries are not bounded by NOTARY_ATTEMPTS"

log "ok"
