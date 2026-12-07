#!/usr/bin/env bash
# Non-mutating SPEC-008 B6 GitHub Release verifier for the provider artifact.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

GITHUB_REPO="${GITHUB_REPO:-Augustas11/macprovider}"
RELEASE_TAG="${RELEASE_TAG:-v1.2.6}"
INSTALL_SH="${INSTALL_SH:-$REPO_ROOT/phase3-binary/dist/install.sh}"
CHECKER="${CHECKER:-$REPO_ROOT/scripts/check-tier2-provider-artifact.sh}"
CURL_BIN="${CURL_BIN:-curl}"
OPENSSL_BIN="${OPENSSL_BIN:-openssl}"
HDIUTIL_BIN="${HDIUTIL_BIN:-hdiutil}"
PROVIDER_VERSION_OVERRIDE="${PROVIDER_VERSION:-}"
KEEP_DOWNLOADS="${KEEP_DOWNLOADS:-0}"
DOWNLOAD_ATTEMPTS="${DOWNLOAD_ATTEMPTS:-1}"
DOWNLOAD_RETRY_SLEEP="${DOWNLOAD_RETRY_SLEEP:-5}"
NOTARY_ATTEMPTS="${NOTARY_ATTEMPTS:-4}"
PROVIDER_RUNTIME_MODE="${PROVIDER_RUNTIME_MODE:-execute}"
PROVIDER_EXPECTED_ARCHES="${PROVIDER_EXPECTED_ARCHES:-}"
PROVIDER_LIPO_BIN="${PROVIDER_LIPO_BIN:-}"
MLX_REQUIRED_KERNELS=""

log() { printf '[tier2-provider-release] %s\n' "$*" >&2; }
die() { printf '[tier2-provider-release] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'USAGE'
usage: scripts/verify-tier2-provider-release.sh [--tag v1.2.6]

Downloads a macprovider-cli GitHub Release asset set, verifies the signed
checksum manifest using the installer public key, verifies the release tarball
checksum, then runs scripts/check-tier2-provider-artifact.sh against the
downloaded tarball. When the release also contains Malibu.app, this verifies
the app DMG checksum, code signature, stapled ticket, Gatekeeper, and bundled
CLI byte identity against the standalone provider tarball.
assessment. This script is read-only against GitHub and does not mutate local
release state unless KEEP_DOWNLOADS=1 is set.

Environment:
  GITHUB_REPO                         default: Augustas11/macprovider
  RELEASE_TAG                         default: v1.2.6
  INSTALL_SH                          default: phase3-binary/dist/install.sh
  CHECKER                             default: scripts/check-tier2-provider-artifact.sh
  HDIUTIL_BIN                         default: hdiutil
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM optional public key override
  PROVIDER_VERSION                    default: RELEASE_TAG without leading v
  KEEP_DOWNLOADS=1                    keep downloaded artifacts and print path
  DOWNLOAD_ATTEMPTS                    default: 1
  DOWNLOAD_RETRY_SLEEP                 seconds between attempts; default: 5
  NOTARY_ATTEMPTS                      stapler validation attempts on a network
                                       error only (backoff doubles from
                                       DOWNLOAD_RETRY_SLEEP); default: 4
  PROVIDER_RUNTIME_MODE                execute (default) or structural
  PROVIDER_EXPECTED_ARCHES             required in structural mode
  PROVIDER_LIPO_BIN                    absolute lipo path when validating arches
USAGE
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --tag)
      [ "$#" -ge 2 ] || die "--tag requires a value"
      RELEASE_TAG="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      usage >&2
      exit 2
      ;;
  esac
done

if [[ ! "$RELEASE_TAG" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  die "RELEASE_TAG must look like v1.2.6: $RELEASE_TAG"
fi

if [ -n "$PROVIDER_VERSION_OVERRIDE" ]; then
  PROVIDER_VERSION="$PROVIDER_VERSION_OVERRIDE"
else
  PROVIDER_VERSION="${RELEASE_TAG#v}"
fi

require_command() {
  command -v "$1" >/dev/null 2>&1 || die "missing command: $1"
}

require_file() {
  local path="$1"
  [ -f "$path" ] || die "missing file: $path"
}

provider_version_requires_catalog() {
  local major minor patch
  if [[ ! "$PROVIDER_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
    die "PROVIDER_VERSION must be a stable semantic version: $PROVIDER_VERSION"
  fi
  major="${BASH_REMATCH[1]}"
  minor="${BASH_REMATCH[2]}"
  patch="${BASH_REMATCH[3]}"
  [ "$major" -gt 1 ] || \
    { [ "$major" -eq 1 ] && [ "$minor" -gt 8 ]; } || \
    { [ "$major" -eq 1 ] && [ "$minor" -eq 8 ] && [ "$patch" -ge 31 ]; }
}

# Provider CLI 1.8.254 is the first release on MLX core v0.32.4, whose
# library-loaded kernels (gather_mm_offsets, ...) the SwiftPM-bundled
# default.metallib lacks. From it on every shipped metallib must carry every
# kernel scripts/mlx-metallib-kernels.py derived from the pinned mlx-swift.
# Keyed on the release tag, not the PROVIDER_VERSION override.
provider_version_requires_mlx_kernel_gate() {
  [[ "${RELEASE_TAG#v}" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] || return 1
  [ "${BASH_REMATCH[1]}" -gt 1 ] || \
    { [ "${BASH_REMATCH[1]}" -eq 1 ] && [ "${BASH_REMATCH[2]}" -gt 8 ]; } || \
    { [ "${BASH_REMATCH[1]}" -eq 1 ] && [ "${BASH_REMATCH[2]}" -eq 8 ] && [ "${BASH_REMATCH[3]}" -ge 254 ]; }
}

# verify_mlx_kernels LABEL DIR: DIR holds mlx.metallib and optionally
# mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib.
# resolve_mlx_manifest: the required-kernel manifest of the commit the release
# was built from (the verified tarball's compatibility-set.json), so a later
# pin bump on this checkout never re-judges an immutable release.
resolve_mlx_manifest() {
  local commit path="phase3-binary/mlx-metallib-required-kernels.json" out="$tmpdir/mlx-required-kernels.json"
  [ -z "$MLX_REQUIRED_KERNELS" ] || return 0
  mkdir -p "$tmpdir/mlx-manifest-src"
  tar -xzf "$tarball_path" -C "$tmpdir/mlx-manifest-src" compatibility-set.json ||
    die "provider tarball lacks compatibility-set.json"
  commit="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["signed"]["release"]["commit"])' \
    "$tmpdir/mlx-manifest-src/compatibility-set.json")" || die "compatibility-set.json names no release commit"
  [[ "$commit" =~ ^[0-9a-f]{40}$ ]] || die "compatibility-set.json release commit is not a sha: $commit"
  if git -C "$REPO_ROOT" cat-file -e "$commit:$path" 2>/dev/null; then
    git -C "$REPO_ROOT" show "$commit:$path" >"$out"
  else
    "$CURL_BIN" -fsSL --proto '=https' --max-time 60 \
      "https://raw.githubusercontent.com/$GITHUB_REPO/$commit/$path" -o "$out" ||
      die "cannot read $path at release commit $commit"
  fi
  MLX_REQUIRED_KERNELS="$out"
}

verify_mlx_kernels() {
  local label="$1" dir="$2" libs=()
  provider_version_requires_mlx_kernel_gate || return 0
  resolve_mlx_manifest
  require_file "$MLX_REQUIRED_KERNELS"
  [ -f "$dir/mlx.metallib" ] || die "$label lacks mlx.metallib"
  libs+=("$dir/mlx.metallib")
  if [ -f "$dir/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" ]; then
    libs+=("$dir/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib")
  fi
  python3 "$SCRIPT_DIR/mlx-metallib-kernels.py" check --manifest "$MLX_REQUIRED_KERNELS" "${libs[@]}" ||
    die "$label ships a metallib missing kernels the pinned MLX core loads by name"
  log "$label MLX kernel coverage verified"
}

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

write_public_key() {
  if [ -n "${MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM:-}" ]; then
    printf '%s\n' "$MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM"
    return
  fi
  awk '
    /-----BEGIN PUBLIC KEY-----/ { printing = 1 }
    printing { print }
    /-----END PUBLIC KEY-----/ { exit }
  ' "$INSTALL_SH"
}

checksum_for_asset() {
  local checksums="$1"
  local asset="$2"
  awk -v asset="$asset" '$2 == asset { print $1 }' "$checksums" | head -1
}

validate_payload_entries() {
  local payload_dir="$1"
  local label="$2"
  local entries
  local entry normalized_entry has_binary=0
  local has_catalog_manifest=0
  local has_catalog_keyring=0
  local has_catalog_tier2=0
  local has_catalog_candidates=0
  local has_catalog_candidates_signature=0
  local has_catalog_demand=0
  local has_catalog_demand_signature=0
  local has_catalog_rate_card=0
  local has_catalog_rate_card_signature=0
  local has_compatibility_set=0
  local has_local_install_contract=0 has_local_provider_plist=0 has_local_updater_metadata=0
  local has_local_watchdog_plist=0 has_local_watchdog_script=0

  entries="$(cd "$payload_dir" && find . -mindepth 1 -print)" || die "failed to list $label"
  [ -n "$entries" ] || die "$label is empty"
  while IFS= read -r entry; do
    normalized_entry="$entry"
    while :; do
      case "$normalized_entry" in
        ./*) normalized_entry="${normalized_entry#./}" ;;
        *) break ;;
      esac
    done
    case "$normalized_entry" in
      ""|.) continue ;;
    esac
    case "$normalized_entry" in
      /*|*"/../"*|../*|*/..|..)
        die "unsafe $label path: $entry"
        ;;
      macprovider-cli)
        has_binary=1
        ;;
      malibu-engine)
        ;;
      mlx.metallib)
        ;;
      THIRD-PARTY-NOTICES.txt)
        ;;
      compatibility-set.json)
        has_compatibility_set=$((has_compatibility_set + 1))
        ;;
      compatibility-set-local)
        ;;
      compatibility-set-local/engine-launch-agent.plist.template)
        ;;
      compatibility-set-local/install.sh)
        has_local_install_contract=$((has_local_install_contract + 1))
        ;;
      compatibility-set-local/provider-launch-agent.plist.template)
        has_local_provider_plist=$((has_local_provider_plist + 1))
        ;;
      compatibility-set-local/updater-rollback.json)
        has_local_updater_metadata=$((has_local_updater_metadata + 1))
        ;;
      compatibility-set-local/watchdog-launch-agent.plist.template)
        has_local_watchdog_plist=$((has_local_watchdog_plist + 1))
        ;;
      compatibility-set-local/watchdog.sh)
        has_local_watchdog_script=$((has_local_watchdog_script + 1))
        ;;
      catalog-release)
        ;;
      catalog-release/release.json)
        has_catalog_manifest=$((has_catalog_manifest + 1))
        ;;
      catalog-release/trusted-keys.json)
        has_catalog_keyring=$((has_catalog_keyring + 1))
        ;;
      catalog-release/tier2-catalog.json)
        has_catalog_tier2=$((has_catalog_tier2 + 1))
        ;;
      catalog-release/autotune-candidates.json)
        has_catalog_candidates=$((has_catalog_candidates + 1))
        ;;
      catalog-release/autotune-candidates.json.sig)
        has_catalog_candidates_signature=$((has_catalog_candidates_signature + 1))
        ;;
      catalog-release/demand-rank.json)
        has_catalog_demand=$((has_catalog_demand + 1))
        ;;
      catalog-release/demand-rank.json.sig)
        has_catalog_demand_signature=$((has_catalog_demand_signature + 1))
        ;;
      catalog-release/rate-card.json)
        has_catalog_rate_card=$((has_catalog_rate_card + 1))
        ;;
      catalog-release/rate-card.json.sig)
        has_catalog_rate_card_signature=$((has_catalog_rate_card_signature + 1))
        ;;
      *.bundle|*.bundle/*)
        ;;
      *)
        die "unexpected $label member: $entry"
        ;;
    esac
  done <<EOF
$entries
EOF

  [ "$has_binary" -eq 1 ] || die "$label does not contain macprovider-cli"
  if provider_version_requires_catalog; then
    [ "$has_catalog_manifest" -eq 1 ] || die "$label must contain exactly one catalog-release/release.json"
    [ "$has_catalog_keyring" -eq 1 ] || die "$label must contain exactly one catalog-release/trusted-keys.json"
    [ "$has_catalog_tier2" -eq 1 ] || die "$label must contain exactly one catalog-release/tier2-catalog.json"
    [ "$has_catalog_candidates" -eq 1 ] || die "$label must contain exactly one catalog-release/autotune-candidates.json"
    [ "$has_catalog_candidates_signature" -eq 1 ] || die "$label must contain exactly one catalog-release/autotune-candidates.json.sig"
    [ "$has_catalog_demand" -eq 1 ] || die "$label must contain exactly one catalog-release/demand-rank.json"
    [ "$has_catalog_demand_signature" -eq 1 ] || die "$label must contain exactly one catalog-release/demand-rank.json.sig"
    [ "$has_catalog_rate_card" -eq 1 ] || die "$label must contain exactly one catalog-release/rate-card.json"
    [ "$has_catalog_rate_card_signature" -eq 1 ] || die "$label must contain exactly one catalog-release/rate-card.json.sig"
  fi
  if [[ "$PROVIDER_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]] && \
     { [ "${BASH_REMATCH[1]}" -gt 1 ] || \
       { [ "${BASH_REMATCH[1]}" -eq 1 ] && [ "${BASH_REMATCH[2]}" -gt 8 ]; } || \
       { [ "${BASH_REMATCH[1]}" -eq 1 ] && [ "${BASH_REMATCH[2]}" -eq 8 ] && [ "${BASH_REMATCH[3]}" -ge 33 ]; }; }; then
    [ "$has_compatibility_set" -eq 1 ] || die "$label must contain exactly one compatibility-set.json"
    [ "$has_local_install_contract" -eq 1 ] || die "$label must contain exactly one local install contract"
    [ "$has_local_provider_plist" -eq 1 ] || die "$label must contain exactly one provider launchd template"
    [ "$has_local_updater_metadata" -eq 1 ] || die "$label must contain exactly one updater rollback metadata file"
    [ "$has_local_watchdog_plist" -eq 1 ] || die "$label must contain exactly one watchdog launchd template"
    [ "$has_local_watchdog_script" -eq 1 ] || die "$label must contain exactly one watchdog script"
  fi
  if find "$payload_dir" \( -type l -o -type b -o -type c -o -type p \) -print -quit | grep -q .; then
    die "$label contains unsafe link or device members"
  fi
}

validate_malibu_app_zip() {
  local zip_path="$1"
  python3 - "$zip_path" <<'PY'
import stat
import sys
import zipfile

zip_path = sys.argv[1]
required = {
    "Malibu.app/Contents/MacOS/Malibu",
    "Malibu.app/Contents/MacOS/macprovider-cli",
}
has_metal = False
seen = set()

try:
    with zipfile.ZipFile(zip_path) as archive:
        infos = archive.infolist()
        if not infos:
            raise SystemExit("Malibu.app zip is empty")
        for info in infos:
            name = info.filename
            if name.startswith("/") or "/../" in name or name.startswith("../") or name.endswith("/..") or name == "..":
                raise SystemExit(f"unsafe Malibu.app zip path: {name}")
            if name != "Malibu.app/" and not name.startswith("Malibu.app/"):
                raise SystemExit(f"unexpected Malibu.app zip member: {name}")
            mode = (info.external_attr >> 16) & 0o170000
            if mode in (stat.S_IFLNK, stat.S_IFBLK, stat.S_IFCHR, stat.S_IFIFO):
                raise SystemExit(f"unsafe Malibu.app zip member type: {name}")
            seen.add(name.rstrip("/"))
            if name.rstrip("/") == "Malibu.app/Contents/MacOS/mlx.metallib":
                has_metal = True
            if name.rstrip("/") == "Malibu.app/Contents/MacOS/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib":
                has_metal = True
except zipfile.BadZipFile:
    raise SystemExit("Malibu.app asset is not a valid zip archive")

missing = sorted(required - seen)
if missing:
    raise SystemExit("Malibu.app zip missing required member: " + ", ".join(missing))
if not has_metal:
    raise SystemExit("Malibu.app zip lacks adjacent MLX Metal resources")
PY
}

tmpdir=""
temp_parent=""
app_mount_dir=""
cleanup() {
  if [ -n "$app_mount_dir" ] && [ -d "$app_mount_dir" ]; then
    "$HDIUTIL_BIN" detach "$app_mount_dir" -quiet >/dev/null 2>&1 || true
  fi
  if [ -n "$tmpdir" ] && [ "$KEEP_DOWNLOADS" != "1" ]; then
    case "$tmpdir" in
      "$temp_parent"/tier2-provider-release.*) rm -rf "$tmpdir" ;;
      *) die "refusing to remove unexpected temporary directory: $tmpdir" ;;
    esac
  fi
}
trap cleanup EXIT

require_command "$CURL_BIN"
require_command "$OPENSSL_BIN"
require_command awk
require_command find
require_command tar
require_file "$INSTALL_SH"
require_file "$CHECKER"

case "$DOWNLOAD_ATTEMPTS" in
  ''|*[!0-9]*) die "DOWNLOAD_ATTEMPTS must be a positive integer" ;;
esac
[ "$DOWNLOAD_ATTEMPTS" -ge 1 ] || die "DOWNLOAD_ATTEMPTS must be >= 1"
case "$DOWNLOAD_RETRY_SLEEP" in
  ''|*[!0-9]*) die "DOWNLOAD_RETRY_SLEEP must be a non-negative integer" ;;
esac
case "$NOTARY_ATTEMPTS" in
  ''|*[!0-9]*) die "NOTARY_ATTEMPTS must be a positive integer" ;;
esac
[ "$NOTARY_ATTEMPTS" -ge 1 ] || die "NOTARY_ATTEMPTS must be >= 1"
case "$PROVIDER_RUNTIME_MODE" in
  execute) ;;
  structural)
    [ -n "$PROVIDER_EXPECTED_ARCHES" ] || {
      die "structural mode requires PROVIDER_EXPECTED_ARCHES"
    }
    ;;
  *) die "PROVIDER_RUNTIME_MODE must be execute or structural" ;;
esac
if [ -n "$PROVIDER_EXPECTED_ARCHES" ]; then
  case "$PROVIDER_LIPO_BIN" in
    /*) ;;
    *) die "PROVIDER_LIPO_BIN must be an absolute path when architecture validation is required" ;;
  esac
  [ -f "$PROVIDER_LIPO_BIN" ] && [ -x "$PROVIDER_LIPO_BIN" ] && [ ! -L "$PROVIDER_LIPO_BIN" ] || {
    die "PROVIDER_LIPO_BIN must be a regular executable and not a symlink"
  }
fi

download_file() {
  local url="$1"
  local out="$2"
  local label="$3"
  local attempt=1
  while :; do
    if "$CURL_BIN" -fsSL "$url" -o "$out"; then
      return 0
    fi
    if [ "$attempt" -ge "$DOWNLOAD_ATTEMPTS" ]; then
      die "failed to download $label from $url after $attempt attempt(s)"
    fi
    log "download failed for $label, retrying in ${DOWNLOAD_RETRY_SLEEP}s (attempt $attempt/$DOWNLOAD_ATTEMPTS)"
    sleep "$DOWNLOAD_RETRY_SLEEP"
    attempt=$((attempt + 1))
  done
}

# stapler_validate PATH LABEL: `xcrun stapler validate`, retried with backoff
# only while Apple's ticket service is unreachable. That network error is not a
# result; any other failure (no ticket, invalid ticket) fails at once.
stapler_validate() {
  local path="$1" label="$2" attempt=1 delay="$DOWNLOAD_RETRY_SLEEP" out rc
  while :; do
    rc=0
    out="$(xcrun stapler validate "$path" 2>&1)" || rc=$?
    [ -z "$out" ] || printf '%s\n' "$out" >&2
    [ "$rc" -ne 0 ] || return 0
    if [ "$attempt" -lt "$NOTARY_ATTEMPTS" ] && printf '%s\n' "$out" | grep -Eqi \
      'NSURLErrorDomain|network connection was lost|request timed out|appears to be offline|could not connect to the server|hostname could not be found'; then
      log "$label stapler validation could not reach Apple, retrying in ${delay}s (attempt $attempt/$NOTARY_ATTEMPTS)"
      sleep "$delay"
      delay=$((delay * 2))
      attempt=$((attempt + 1))
      continue
    fi
    return 1
  done
}

asset="macprovider-cli-${RELEASE_TAG}-darwin-arm64.tar.gz"
pkg_asset="macprovider-cli-${RELEASE_TAG}-darwin-arm64.pkg"
app_asset="Malibu-${RELEASE_TAG}.dmg"
base="https://github.com/${GITHUB_REPO}/releases/download/${RELEASE_TAG}"

temp_parent="${TMPDIR:-/tmp}"
[ -d "$temp_parent" ] || die "temporary directory parent does not exist: $temp_parent"
temp_parent="$(cd "$temp_parent" && pwd -P)"
tmpdir="$(mktemp -d "$temp_parent/tier2-provider-release.XXXXXX")"

tarball_path="$tmpdir/$asset"
pkg_path="$tmpdir/$pkg_asset"
app_dmg_path="$tmpdir/$app_asset"
checksums_path="$tmpdir/checksums.txt"
checksums_sig_path="$tmpdir/checksums.txt.sig"
public_key_path="$tmpdir/release-signing-public.pem"

log "downloading release asset set for $GITHUB_REPO $RELEASE_TAG"
download_file "$base/$asset" "$tarball_path" "$asset"
download_file "$base/checksums.txt" "$checksums_path" "checksums.txt"
download_file "$base/checksums.txt.sig" "$checksums_sig_path" "checksums.txt.sig"

write_public_key >"$public_key_path"
if ! grep -q -- "-----BEGIN PUBLIC KEY-----" "$public_key_path"; then
  die "release signing public key was not found in $INSTALL_SH"
fi
if grep -q "REPLACE_WITH_MACPROVIDER" "$public_key_path"; then
  die "release signing public key is not configured in install.sh"
fi

"$OPENSSL_BIN" dgst -sha256 \
  -verify "$public_key_path" \
  -signature "$checksums_sig_path" \
  "$checksums_path" >/dev/null || die "checksums.txt signature verification failed"
log "checksums.txt signature verified"

expected_sha="$(checksum_for_asset "$checksums_path" "$asset")"
[ -n "$expected_sha" ] || die "checksums.txt has no entry for $asset"
actual_sha="$(sha256_file "$tarball_path")"
[ "$actual_sha" = "$expected_sha" ] || die "provider artifact sha256 mismatch: got $actual_sha want $expected_sha"
log "provider artifact sha256 verified: $actual_sha"

pkg_expected_sha="$(checksum_for_asset "$checksums_path" "$pkg_asset")"
if [ -n "$pkg_expected_sha" ]; then
  download_file "$base/$pkg_asset" "$pkg_path" "$pkg_asset"
  pkg_actual_sha="$(sha256_file "$pkg_path")"
  [ "$pkg_actual_sha" = "$pkg_expected_sha" ] || die "provider package sha256 mismatch: got $pkg_actual_sha want $pkg_expected_sha"
  log "provider package sha256 verified: $pkg_actual_sha"
  if command -v spctl >/dev/null 2>&1; then
    spctl -a -vv -t install "$pkg_path" || die "provider package failed Gatekeeper assessment"
    log "provider package Gatekeeper assessment passed"
  fi
  if command -v xcrun >/dev/null 2>&1; then
    stapler_validate "$pkg_path" "provider package" || die "provider package stapler validation failed"
    log "provider package stapler validation passed"
  fi

  require_command pkgutil
  tar_payload_dir="$tmpdir/tar-payload"
  pkg_expand_dir="$tmpdir/pkg-expanded"
  pkg_payload_tar="$tmpdir/pkg-payload.tar.gz"
  mkdir -p "$tar_payload_dir"
  tar -xzf "$tarball_path" -C "$tar_payload_dir" macprovider-cli
  pkgutil --expand-full "$pkg_path" "$pkg_expand_dir" || die "failed to expand provider package"
  [ -x "$pkg_expand_dir/Payload/macprovider-cli" ] || die "provider package payload lacks executable macprovider-cli"
  validate_payload_entries "$pkg_expand_dir/Payload" "provider package payload"
  verify_mlx_kernels "provider package payload" "$pkg_expand_dir/Payload"

  tar_binary_sha="$(sha256_file "$tar_payload_dir/macprovider-cli")"
  pkg_binary_sha="$(sha256_file "$pkg_expand_dir/Payload/macprovider-cli")"
  [ "$pkg_binary_sha" = "$tar_binary_sha" ] || die "package binary sha256 differs from tarball binary"
  log "provider package binary matches tarball binary: $pkg_binary_sha"

  if [ "$PROVIDER_RUNTIME_MODE" = execute ]; then
    pkg_version="$("$pkg_expand_dir/Payload/macprovider-cli" --version)"
    [ "$pkg_version" = "$PROVIDER_VERSION" ] || die "provider package version mismatch: got $pkg_version want $PROVIDER_VERSION"
    log "provider package version ok: $pkg_version"
    if [ -f "$pkg_expand_dir/Payload/malibu-engine" ]; then
      [ -x "$pkg_expand_dir/Payload/malibu-engine" ] || die "provider package payload lacks executable malibu-engine"
      pkg_engine_version="$("$pkg_expand_dir/Payload/malibu-engine" --version)"
      [ "$pkg_engine_version" = "$PROVIDER_VERSION" ] || die "provider package engine version mismatch: got $pkg_engine_version want $PROVIDER_VERSION"
    fi
  else
    pkg_arches="$("$PROVIDER_LIPO_BIN" -archs "$pkg_expand_dir/Payload/macprovider-cli")"
    [ "$pkg_arches" = "$PROVIDER_EXPECTED_ARCHES" ] || {
      die "provider package architecture mismatch: got $pkg_arches want $PROVIDER_EXPECTED_ARCHES"
    }
    if [ -f "$pkg_expand_dir/Payload/malibu-engine" ]; then
      [ -x "$pkg_expand_dir/Payload/malibu-engine" ] || die "provider package payload lacks executable malibu-engine"
      pkg_engine_arches="$("$PROVIDER_LIPO_BIN" -archs "$pkg_expand_dir/Payload/malibu-engine")"
      [ "$pkg_engine_arches" = "$PROVIDER_EXPECTED_ARCHES" ] || {
        die "provider package engine architecture mismatch: got $pkg_engine_arches want $PROVIDER_EXPECTED_ARCHES"
      }
    fi
    log "provider package architecture ok: $pkg_arches"
    log "provider package runtime execution deferred to an architecture-compatible verifier"
  fi

  tar czf "$pkg_payload_tar" -C "$pkg_expand_dir/Payload" .
  PROVIDER_ARTIFACT="$pkg_payload_tar" \
    PROVIDER_VERSION="$PROVIDER_VERSION" \
    PROVIDER_SHA256="" \
    PROVIDER_RUNTIME_MODE="$PROVIDER_RUNTIME_MODE" \
    PROVIDER_EXPECTED_ARCHES="$PROVIDER_EXPECTED_ARCHES" \
    PROVIDER_LIPO_BIN="$PROVIDER_LIPO_BIN" \
    "$CHECKER"
else
  log "no package entry in checksums.txt; tarball-only compatibility release"
fi

app_expected_sha="$(checksum_for_asset "$checksums_path" "$app_asset")"
if [ -n "$app_expected_sha" ]; then
  download_file "$base/$app_asset" "$app_dmg_path" "$app_asset"
  app_actual_sha="$(sha256_file "$app_dmg_path")"
  [ "$app_actual_sha" = "$app_expected_sha" ] || die "Malibu.app DMG sha256 mismatch: got $app_actual_sha want $app_expected_sha"
  log "Malibu.app DMG sha256 verified: $app_actual_sha"

  require_command "$HDIUTIL_BIN"
  require_command codesign
  require_command spctl
  require_command xcrun
  app_mount_dir="$tmpdir/malibu-dmg"
  mkdir -p "$app_mount_dir"
  "$HDIUTIL_BIN" attach -nobrowse -mountpoint "$app_mount_dir" "$app_dmg_path" >/dev/null ||
    die "failed to mount $app_asset"
  app_path="$app_mount_dir/Malibu.app"
  [ -d "$app_path" ] || die "$app_asset does not contain Malibu.app"
  [ -x "$app_path/Contents/MacOS/macprovider-cli" ] || die "Malibu.app lacks executable bundled macprovider-cli"
  # SPEC-025 §3.3: the shipped app is stamped from the release tag.
  [ ! -L "$app_path" ] && [ -d "$app_path/Contents" ] && [ ! -L "$app_path/Contents" ] ||
    die "Malibu.app bundle or Contents is a symlink"
  app_expected_stamp="$(bash "$SCRIPT_DIR/malibu-app-version.sh" "$RELEASE_TAG")" ||
    die "release tag $RELEASE_TAG has no Malibu.app version stamp"
  app_bundle_stamp="$(python3 -c '
import os, plistlib, stat, sys
path = sys.argv[1]
try:
    if not stat.S_ISREG(os.lstat(path).st_mode):
        raise SystemExit(1)
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW)
    with os.fdopen(fd, "rb") as handle:
        info = plistlib.load(handle)
except SystemExit:
    raise
except Exception:
    raise SystemExit(1)
if not isinstance(info, dict) or info.get("CFBundleIdentifier") != "tech.malibu.app":
    raise SystemExit(1)
version = info.get("CFBundleShortVersionString")
build = info.get("CFBundleVersion")
if not isinstance(version, str) or not isinstance(build, str) or " " in version or " " in build:
    raise SystemExit(1)
print(version + " " + build)
' "$app_path/Contents/Info.plist")" || die "Malibu.app Info.plist is not a regular tech.malibu.app plist with version and build"
  [ "$app_bundle_stamp" = "$app_expected_stamp" ] ||
    die "Malibu.app version/build $app_bundle_stamp does not match release tag $RELEASE_TAG ($app_expected_stamp)"
  log "Malibu.app version matches release tag: $app_bundle_stamp"
  app_tar_payload_dir="$tmpdir/app-tar-payload"
  mkdir -p "$app_tar_payload_dir"
  tar -xzf "$tarball_path" -C "$app_tar_payload_dir" macprovider-cli || die "provider tarball lacks macprovider-cli"
  app_tar_binary_sha="$(sha256_file "$app_tar_payload_dir/macprovider-cli")"
  app_binary_sha="$(sha256_file "$app_path/Contents/MacOS/macprovider-cli")"
  [ "$app_binary_sha" = "$app_tar_binary_sha" ] ||
    die "Malibu.app bundled binary sha256 differs from tarball binary"
  log "Malibu.app bundled binary matches tarball binary: $app_binary_sha"
  if tar -tzf "$tarball_path" | grep -qx 'malibu-engine' || [ -e "$app_path/Contents/MacOS/malibu-engine" ]; then
    tar -xzf "$tarball_path" -C "$app_tar_payload_dir" malibu-engine ||
      die "provider tarball lacks malibu-engine"
    [ -x "$app_tar_payload_dir/malibu-engine" ] ||
      die "provider tarball malibu-engine is not executable"
    [ -x "$app_path/Contents/MacOS/malibu-engine" ] ||
      die "Malibu.app lacks executable bundled malibu-engine"
    app_tar_engine_sha="$(sha256_file "$app_tar_payload_dir/malibu-engine")"
    app_engine_sha="$(sha256_file "$app_path/Contents/MacOS/malibu-engine")"
    [ "$app_engine_sha" = "$app_tar_engine_sha" ] ||
      die "Malibu.app bundled engine sha256 differs from tarball engine"
    log "Malibu.app bundled engine matches tarball engine: $app_engine_sha"
  fi
  if [ ! -f "$app_path/Contents/MacOS/mlx.metallib" ] && \
     [ ! -f "$app_path/Contents/MacOS/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib" ]; then
    die "Malibu.app lacks adjacent MLX Metal resources for bundled macprovider-cli"
  fi
  verify_mlx_kernels "Malibu.app" "$app_path/Contents/MacOS"
  codesign --verify --strict --deep --verbose=2 "$app_path" || die "Malibu.app code signature verification failed"
  log "Malibu.app code signature verified"
  stapler_validate "$app_dmg_path" "Malibu.app DMG" || die "Malibu.app DMG stapler validation failed"
  log "Malibu.app DMG stapler validation passed"
  spctl -a -vvv -t open "$app_dmg_path" || spctl -a -vvv -t exec "$app_path" || die "Malibu.app failed Gatekeeper assessment"
  log "Malibu.app Gatekeeper assessment passed"
  "$HDIUTIL_BIN" detach "$app_mount_dir" -quiet >/dev/null 2>&1 || true
  app_mount_dir=""
else
  log "no Malibu.app DMG entry in checksums.txt; app-track release absent"
fi

if provider_version_requires_mlx_kernel_gate; then
  kernel_payload_dir="$tmpdir/kernel-payload"
  mkdir -p "$kernel_payload_dir"
  tar -xzf "$tarball_path" -C "$kernel_payload_dir" mlx.metallib || die "provider tarball lacks mlx.metallib"
  if tar -tzf "$tarball_path" | grep -x 'mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib' >/dev/null; then
    tar -xzf "$tarball_path" -C "$kernel_payload_dir" mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib
  fi
  verify_mlx_kernels "provider tarball" "$kernel_payload_dir"
fi

PROVIDER_ARTIFACT="$tarball_path" \
  PROVIDER_VERSION="$PROVIDER_VERSION" \
  PROVIDER_SHA256="$expected_sha" \
  PROVIDER_RUNTIME_MODE="$PROVIDER_RUNTIME_MODE" \
  PROVIDER_EXPECTED_ARCHES="$PROVIDER_EXPECTED_ARCHES" \
  PROVIDER_LIPO_BIN="$PROVIDER_LIPO_BIN" \
  "$CHECKER"

if [ "$KEEP_DOWNLOADS" = "1" ]; then
  log "kept downloaded release assets at $tmpdir"
fi
log "SPEC-008 B6 provider GitHub Release verifier passed for $RELEASE_TAG"
