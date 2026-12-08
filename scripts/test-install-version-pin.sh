#!/usr/bin/env bash
# Hermetic regression guard for install.sh's MACPROVIDER_VERSION pinning
# and prerelease-aware latest-release selection.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
INSTALL_SH="$REPO_ROOT/phase3-binary/dist/install.sh"

fatal() {
  printf '[install-version-pin-test] ERROR: %s\n' "$*" >&2
  exit 1
}

[ -f "$INSTALL_SH" ] || fatal "missing installer: $INSTALL_SH"

lib="$(mktemp "${TMPDIR:-/tmp}/macprovider-install-version-lib.XXXXXX")"
workdir="$(mktemp -d "${TMPDIR:-/tmp}/macprovider-install-version.XXXXXX")"
workdir="$(cd "$workdir" && pwd -P)"
trap 'rm -f "$lib"; rm -rf "$workdir"' EXIT

awk '
  /^latest_release_tag\(\)/ { emit = 1 }
  /^download_release\(\)/ { emit = 0 }
  emit { print }
' "$INSTALL_SH" > "$lib"

awk '
  /^download_release\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^release_redirect_allowed\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^capped_download\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^write_checksum_public_key\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^checksum_for_asset\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^verify_sha256\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^validate_staged_entries\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^disable_staged_autoupdate\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^verify_emergency_config_activation\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^config_without_provider_token_sha256\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^preserve_failed_bootstrap_identity\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^validate_emergency_target\(\)/ { emit = 1 }
  /^disable_staged_autoupdate\(\)/ { emit = 0 }
  emit { print }
' "$INSTALL_SH" >> "$lib"

awk '
  /^headless_acceptance_repair_mode\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

awk '
  /^installed_provider_binary_path\(\)/ { emit = 1 }
  /^validate_non_emergency_pinned_target\(\)/ { emit = 0 }
  emit { print }
' "$INSTALL_SH" >> "$lib"

awk '
  /^validate_non_emergency_pinned_target\(\)/ { emit = 1 }
  emit { print }
  emit && /^\}$/ { exit }
' "$INSTALL_SH" >> "$lib"

for symbol in latest_release_tag signed_discovery_latest_release_tag write_checksum_public_key release_redirect_allowed capped_download fetch_release_asset validate_macprovider_version_tag resolve_release_tag validated_acceptance_asset_dir download_release verify_sha256 validate_staged_entries headless_acceptance_repair_mode installed_provider_binary_path validate_acceptance_upgrade_target validate_acceptance_provider_component_target validate_staged_acceptance_provider_component validate_non_emergency_pinned_target validate_emergency_target verify_emergency_coordinator_advertisement validate_emergency_config_backup stage_emergency_config_backup disable_staged_autoupdate verify_emergency_config_activation config_without_provider_token_sha256 preserve_failed_bootstrap_identity; do
  grep -q "^${symbol}()" "$lib" || fatal "could not extract $symbol from $INSTALL_SH"
done

MACPROVIDER_MIN_SUPPORTED_VERSION="v1.7.11"
MACPROVIDER_MIN_EMERGENCY_VERSION="v1.8.30"
GITHUB_REPO="MalibuAI/malibu-apple"
RELEASE_MIRROR_BASE="https://download.malibu.tech/releases"
RELEASE_MIRROR_REPO="MalibuAI/malibu-apple"
RELEASE_MIRROR_FIRST=0
RELEASE_GITHUB_UNREACHABLE=0
# The installer's caps, read from install.sh so the test tracks them.
RELEASE_ASSET_MAX_BYTES="$(sed -n 's/^RELEASE_ASSET_MAX_BYTES=\([0-9][0-9]*\)$/\1/p' "$INSTALL_SH")"
RELEASE_METADATA_MAX_BYTES="$(sed -n 's/^RELEASE_METADATA_MAX_BYTES=\([0-9][0-9]*\)$/\1/p' "$INSTALL_SH")"
RELEASE_DISCOVERY_MAX_BYTES="$(sed -n 's/^RELEASE_DISCOVERY_MAX_BYTES=\([0-9][0-9]*\)$/\1/p' "$INSTALL_SH")"
[ -n "$RELEASE_ASSET_MAX_BYTES" ] && [ -n "$RELEASE_METADATA_MAX_BYTES" ] \
  || fatal "could not read the download caps from $INSTALL_SH"
INSTALLER_ASSET_MAX_BYTES="$RELEASE_ASSET_MAX_BYTES"
INSTALLER_METADATA_MAX_BYTES="$RELEASE_METADATA_MAX_BYTES"
STREAM_LOG="$workdir/stream.log"
FETCH_LOG="$workdir/fetches.log"
TMPDIR_PATH=""
asset_path=""
asset_kind=""
checksums_path=""
checksums_sig_path=""
ACCEPTANCE_METADATA_PATH=""
ACCEPTANCE_METADATA_SIGNATURE_PATH=""
DOWNLOAD_LOG="$workdir/downloads.log"
RELEASE_PAGE_LOG="$workdir/release-pages.log"
LOG_FILE="$workdir/log.out"
BINARY_PATH="$workdir/installed-macprovider-cli"
INSTALL_DIR="$workdir"

log() { printf '%s\n' "$*" >> "$LOG_FILE"; }
die() {
  code="$1"
  shift
  printf 'die[%s] %s\n' "$code" "$*" >> "$LOG_FILE"
  exit "$code"
}
verify_checksum_signature() {
  if [ "${MOCK_SIGNATURE_FAIL:-0}" = "1" ]; then
    die 4 "checksum signature verification failed"
  fi
  log "signature checked"
}
validate_release_payload() {
  VALIDATE_CALLED=$((VALIDATE_CALLED + 1))
  log "payload validated"
}
shasum() {
  if [ "${MOCK_REAL_SHA:-0}" = "1" ]; then
    command shasum "$@"
    return
  fi
  printf '%s  %s\n' "${MOCK_SHA:-goodhash}" "$2"
}
# Response bodies go to -o when the installer names a file, else to stdout.
emit() {
  if [ -n "$out" ]; then printf '%s' "$1" > "$out"; else printf '%s' "$1"; fi
}
curl() {
  local out="" url="" arg headers_out="" write_fmt=""
  while [ "$#" -gt 0 ]; do
    arg="$1"
    shift
    case "$arg" in
      -o)
        out="$1"
        shift
        ;;
      -D)
        headers_out="$1"
        shift
        ;;
      -w)
        write_fmt="$1"
        shift
        ;;
      http*)
        url="$arg"
        ;;
    esac
  done

  printf '%s\n' "$url" >> "$FETCH_LOG"
  # Issue #2036: a 302 from URLs matching MOCK_REDIRECT_FROM to MOCK_REDIRECT_TO;
  # the installer follows it itself (curl -w %{redirect_url}, no -L).
  if [ -n "${MOCK_REDIRECT_FROM:-}" ] && [ -n "$write_fmt" ]; then
    case "$url" in
      $MOCK_REDIRECT_FROM)
        [ -n "$out" ] && printf 'moved' > "$out"
        printf '%s' "$MOCK_REDIRECT_TO"
        return 0
        ;;
    esac
  fi
  # Issue #2036: a host streams MOCK_OVERSIZE_BYTES for URLs matching
  # MOCK_OVERSIZE_URL, with no Content-Length (curl's --max-filesize cannot
  # refuse it up front). head is a separate process, so it inherits the
  # installer's file-size limit; STREAM_LOG records how many bytes it wrote.
  if [ -n "${MOCK_OVERSIZE_URL:-}" ] && [ -n "$out" ]; then
    case "$url" in
      $MOCK_OVERSIZE_URL)
        local stream_rc=0
        head -c "$MOCK_OVERSIZE_BYTES" /dev/zero > "$out" || stream_rc=$?
        printf '%s %s %s\n' "$url" "$stream_rc" "$(wc -c < "$out" | tr -d ' ')" >> "$STREAM_LOG"
        return "$stream_rc"
        ;;
    esac
  fi
  # Issue #1737: simulate a network where GitHub (and/or the mirror) is
  # unreachable. curl exit 7 is "failed to connect".
  case "$url" in
    https://github.com/*|https://api.github.com/*)
      [ "${MOCK_GITHUB_DOWN:-0}" = "1" ] && return 7
      ;;
    https://download.malibu.tech/*)
      [ "${MOCK_MIRROR_DOWN:-0}" = "1" ] && return 7
      ;;
    https://coordinator.malibu.tech/*)
      [ "${MOCK_COORDINATOR_DOWN:-0}" = "1" ] && return 7
      ;;
  esac
  # Issue #2036: the anonymous api.github.com budget is spent. curl -f exits 22
  # and -D still records the response headers.
  case "$url" in
    https://api.github.com/*)
      if [ -n "${MOCK_GITHUB_API_STATUS:-}" ]; then
        if [ -n "$headers_out" ]; then
          printf 'HTTP/2 %s\r\nx-ratelimit-limit: 60\r\nX-RateLimit-Remaining: %s \r\nx-ratelimit-reset: 1790000000\t\r\n\r\n' \
            "$MOCK_GITHUB_API_STATUS" "${MOCK_GITHUB_API_REMAINING:-0}" > "$headers_out"
        fi
        return 22
      fi
      ;;
  esac

  case "$url" in
    "https://download.malibu.tech/releases/latest.json")
      [ -n "${MOCK_MIRROR_LATEST_JSON:-}" ] || return 22
      emit "$MOCK_MIRROR_LATEST_JSON"
      ;;
    *"/releases?per_page=100&page="*)
      # Page-aware release mock. install.sh paginates newest-first; each fetched
      # page is logged so tests can assert early-stop on an empty page. Page N is
      # served from MOCK_RELEASES_PAGE_N when set; page 1 otherwise falls back to
      # the single-blob MOCK_RELEASES_JSON (keeps pre-pagination cases working)
      # and later pages default to an empty array (end of the release list).
      page="${url##*page=}"
      printf '%s\n' "$page" >> "$RELEASE_PAGE_LOG"
      var="MOCK_RELEASES_PAGE_${page}"
      body="${!var:-}"
      if [ -z "$body" ]; then
        if [ "$page" = "1" ]; then
          body="$MOCK_RELEASES_JSON"
        else
          body="[]"
        fi
      fi
      emit "$body"
      ;;
    *"/healthz")
      emit "$MOCK_HEALTH_JSON"
      ;;
    *"/v99.0.0/"*)
      return 22
      ;;
    *"/checksums.txt.sig")
      printf 'sig' > "$out"
      ;;
    *"/checksums.txt")
      printf '%s\n' "$MOCK_CHECKSUMS" > "$out"
      ;;
    *"/macprovider-release-discovery.json.sig")
      [ -n "${MOCK_DISCOVERY_SIG_FILE:-}" ] && [ -f "$MOCK_DISCOVERY_SIG_FILE" ] || return 22
      cp "$MOCK_DISCOVERY_SIG_FILE" "$out"
      ;;
    *"/macprovider-release-discovery.json")
      [ -n "${MOCK_DISCOVERY_HEAD_FILE:-}" ] && [ -f "$MOCK_DISCOVERY_HEAD_FILE" ] || return 22
      cp "$MOCK_DISCOVERY_HEAD_FILE" "$out"
      ;;
    *".pkg")
      printf '%s\n' "$url" >> "$DOWNLOAD_LOG"
      printf 'pkg' > "$out"
      ;;
    *".tar.gz")
      printf '%s\n' "$url" >> "$DOWNLOAD_LOG"
      printf 'tar' > "$out"
      ;;
    *)
      printf 'unexpected curl URL: %s\n' "$url" >&2
      return 2
      ;;
  esac
}

# shellcheck source=/dev/null
. "$lib"

pass=0
fail=0
report() {
  local name="$1" want="$2" got="$3"
  if [ "$want" = "$got" ]; then
    pass=$((pass + 1))
    printf 'PASS %s\n' "$name"
  else
    fail=$((fail + 1))
    printf 'FAIL %s: want=%q got=%q\n' "$name" "$want" "$got" >&2
  fi
}

reset_mocks() {
  : > "$DOWNLOAD_LOG"
  : > "$STREAM_LOG"
  MOCK_OVERSIZE_URL=""
  MOCK_OVERSIZE_BYTES=0
  MOCK_REDIRECT_FROM=""
  MOCK_REDIRECT_TO=""
  RELEASE_ASSET_MAX_BYTES="$INSTALLER_ASSET_MAX_BYTES"
  RELEASE_METADATA_MAX_BYTES="$INSTALLER_METADATA_MAX_BYTES"
  : > "$RELEASE_PAGE_LOG"
  : > "$FETCH_LOG"
  MOCK_GITHUB_DOWN=0
  MOCK_MIRROR_DOWN=0
  MOCK_COORDINATOR_DOWN=0
  MOCK_GITHUB_API_STATUS=""
  MOCK_GITHUB_API_REMAINING=0
  MOCK_MIRROR_LATEST_JSON=""
  MOCK_DISCOVERY_HEAD_FILE=""
  MOCK_DISCOVERY_SIG_FILE=""
  MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM=""
  RELEASE_MIRROR_FIRST=0
  RELEASE_GITHUB_UNREACHABLE=0
  GITHUB_REPO="MalibuAI/malibu-apple"
  coordinator_base=""
  : > "$LOG_FILE"
  # Clear any per-page release fixtures left by a previous case so pagination
  # tests start from a clean slate (page 1 falls back to MOCK_RELEASES_JSON).
  unset "${!MOCK_RELEASES_PAGE_@}" 2>/dev/null || true
  VALIDATE_CALLED=0
  MOCK_SHA="goodhash"
  MOCK_SIGNATURE_FAIL=0
  MOCK_REAL_SHA=0
  MOCK_CHECKSUMS="goodhash macprovider-cli-v1.7.11-darwin-arm64.pkg"
  MOCK_RELEASES_JSON='[{"tag_name":"v1.8.0","prerelease":true},{"tag_name":"verify-v1.0.0","prerelease":false},{"tag_name":"v1.7.11","prerelease":false}]'
  MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.33"}'
  unset MACPROVIDER_VERSION MACPROVIDER_ACCEPTANCE_ASSET_DIR MACPROVIDER_ACCEPTANCE_COMMIT
  unset MACPROVIDER_ACCEPTANCE_CONTROL_COMMIT MACPROVIDER_ACCEPTANCE_RUN_ID
  unset MACPROVIDER_ACCEPTANCE_RUN_ATTEMPT MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM
  EMERGENCY_ROLLBACK=0
}

run_release_chain() {
  local tag
  tag="$(resolve_release_tag)"
  download_release "$tag"
  verify_sha256
  validate_release_payload
}

################################################################
# Case 1 — pinned supported version uses the signed release path.
################################################################
reset_mocks
MACPROVIDER_VERSION="v1.7.11"
run_release_chain
report "case1-pinned-url" \
  "https://github.com/MalibuAI/malibu-apple/releases/download/v1.7.11/macprovider-cli-v1.7.11-darwin-arm64.pkg" \
  "$(cat "$DOWNLOAD_LOG")"
report "case1-validation-chain-called" 1 "$VALIDATE_CALLED"

################################################################
# Case 2 — unset pin skips prerelease v1.8.0 and chooses latest stable.
################################################################
reset_mocks
tag="$(resolve_release_tag)"
report "case2-latest-skips-prerelease" "v1.7.11" "$tag"

reset_mocks
MOCK_RELEASES_JSON='[{"prerelease":true,"tag_name":"v1.8.0"},{"prerelease":false,"tag_name":"v1.7.11"}]'
tag="$(resolve_release_tag)"
report "case2-prerelease-before-tag-skips-prerelease" "v1.7.11" "$tag"

################################################################
# Case 3 — nonexistent but valid-shape tag fails clearly, no latest fallback.
################################################################
reset_mocks
MACPROVIDER_VERSION="v99.0.0"
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "case3-nonexistent-tag-fails" 3 "$rc"
report "case3-no-latest-fallback" "" "$(cat "$DOWNLOAD_LOG")"

################################################################
# Case 4 — invalid tag shapes fail before download.
################################################################
for invalid in main verify-v1.0.0 ../v1.7.11 $'v1.7.11\nbad' $'v2.0.0\nbad'; do
  reset_mocks
  MACPROVIDER_VERSION="$invalid"
  rc=0
  ( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
  report "case4-invalid-${invalid//$'\n'/newline}" 7 "$rc"
done

################################################################
# Case 5 — below rollback floor fails closed.
################################################################
reset_mocks
MACPROVIDER_VERSION="v1.7.10"
rc=0
( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
report "case5-below-floor-fails" 7 "$rc"

################################################################
# Case 6 — pinned checksum mismatch aborts without latest fallback.
################################################################
reset_mocks
MACPROVIDER_VERSION="v1.7.11"
MOCK_SHA="badhash"
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "case6-checksum-mismatch-fails" 4 "$rc"
report "case6-pinned-only-download" \
  "https://github.com/MalibuAI/malibu-apple/releases/download/v1.7.11/macprovider-cli-v1.7.11-darwin-arm64.pkg" \
  "$(cat "$DOWNLOAD_LOG")"

################################################################
# Case 7 — pinned signature mismatch aborts without latest fallback.
################################################################
reset_mocks
MACPROVIDER_VERSION="v1.7.11"
MOCK_SIGNATURE_FAIL=1
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "case7-signature-mismatch-fails" 4 "$rc"
report "case7-no-asset-download-after-signature-fail" "" "$(cat "$DOWNLOAD_LOG")"

################################################################
# Case 8 — documented curl-pipe-bash env placement reaches bash.
################################################################
if printf 'test "$MACPROVIDER_VERSION" = "v1.7.11"\n' | MACPROVIDER_VERSION=v1.7.11 bash; then
  report "case8-pipe-side-env" ok ok
else
  report "case8-pipe-side-env" ok fail
fi

################################################################
# Case 9 — explicit pin can opt into prerelease tag.
################################################################
reset_mocks
MACPROVIDER_VERSION="v1.8.0"
tag="$(resolve_release_tag)"
report "case9-explicit-prerelease-pin" "v1.8.0" "$tag"

################################################################
# Case 10 — emergency rollback is never an implicit latest install.
################################################################
reset_mocks
EMERGENCY_ROLLBACK=1
rc=0
( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
report "case10-emergency-requires-pin" 7 "$rc"

reset_mocks
EMERGENCY_ROLLBACK=1
MACPROVIDER_VERSION="v1.7.11"
rc=0
( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
report "case10-emergency-rejects-incompatible-floor" 7 "$rc"

################################################################
# Case 11 — only explicit emergency rollback accepts a signed legacy
# payload shape; path allowlisting remains unchanged.
################################################################
legacy_entries=$'macprovider-cli\nmlx-swift_Cmlx.bundle\nmlx-swift_Cmlx.bundle/Contents\nmlx-swift_Cmlx.bundle/Contents/Resources\nmlx-swift_Cmlx.bundle/Contents/Resources/default.metallib'
reset_mocks
rc=0
( validate_staged_entries "$legacy_entries" "legacy fixture" ) >/dev/null 2>&1 || rc=$?
report "case11-normal-rejects-legacy-payload" 5 "$rc"

reset_mocks
EMERGENCY_ROLLBACK=1
rc=0
( validate_staged_entries "$legacy_entries" "legacy fixture" ) >/dev/null 2>&1 || rc=$?
report "case11-emergency-accepts-legacy-payload" 0 "$rc"

rc=0
( validate_staged_entries "$legacy_entries"$'\n../escape' "legacy fixture" ) >/dev/null 2>&1 || rc=$?
report "case11-emergency-keeps-path-allowlist" 5 "$rc"

################################################################
# Case 12 — emergency rollback adds the v1.8.30-compatible top-level
# opt-out without rewriting any valid nested YAML representation.
################################################################
STAGED_CONFIG_PATH="$workdir/emergency-config.yaml"
cat > "$STAGED_CONFIG_PATH" <<'YAML'
provider_id: test-provider
autoupdate:
    enabled: true
    interval_s: 3600
auto_update_enabled: true
YAML
disable_staged_autoupdate
report "case12-legacy-autoupdate-disabled" 1 \
  "$(grep -c '^auto_update_enabled: false$' "$STAGED_CONFIG_PATH")"
report "case12-old-legacy-value-removed" 0 \
  "$(grep -c '^auto_update_enabled: true$' "$STAGED_CONFIG_PATH" || true)"
report "case12-four-space-nested-config-preserved" 1 \
  "$(grep -c '^    enabled: true$' "$STAGED_CONFIG_PATH")"

STAGED_CONFIG_PATH="$workdir/emergency-config-flow.yaml"
printf 'provider_id: test-provider\nautoupdate: {enabled: true, interval_s: 3600}\n' > "$STAGED_CONFIG_PATH"
disable_staged_autoupdate
report "case12-flow-nested-config-preserved" 1 \
  "$(grep -c '^autoupdate: {enabled: true, interval_s: 3600}$' "$STAGED_CONFIG_PATH")"
report "case12-flow-legacy-opt-out-added" 1 \
  "$(grep -c '^auto_update_enabled: false$' "$STAGED_CONFIG_PATH")"

################################################################
# Case 13 — emergency rollback is older-only and requires the
# coordinator to advertise the exact compatible rollback target.
################################################################
cat > "$BINARY_PATH" <<'SH'
#!/usr/bin/env bash
printf '1.8.34\n'
SH
chmod +x "$BINARY_PATH"
reset_mocks
rc=0
( validate_emergency_target v1.8.30 ) >/dev/null 2>&1 || rc=$?
report "case13-older-target-accepted" 0 "$rc"
rc=0
( validate_emergency_target v1.8.34 ) >/dev/null 2>&1 || rc=$?
report "case13-equal-target-rejected" 7 "$rc"
rc=0
( validate_emergency_target v1.8.35 ) >/dev/null 2>&1 || rc=$?
report "case13-newer-target-rejected" 7 "$rc"

rc=0
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.30"}'
( verify_emergency_coordinator_advertisement https://coordinator.example v1.8.30 ) >/dev/null 2>&1 || rc=$?
report "case13-exact-advertisement-accepted" 0 "$rc"
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.29"}'
rc=0
( verify_emergency_coordinator_advertisement https://coordinator.example v1.8.30 ) >/dev/null 2>&1 || rc=$?
report "case13-mismatched-advertisement-rejected" 7 "$rc"

reset_mocks
EMERGENCY_ROLLBACK=1
MACPROVIDER_VERSION="v1.8.29"
rc=0
( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
report "case13-pre-contract-target-rejected" 7 "$rc"
reset_mocks
EMERGENCY_ROLLBACK=1
MACPROVIDER_VERSION="v1.8.30"
rc=0
observed_tag="$(resolve_release_tag)" || rc=$?
report "case13-contract-floor-target-accepted" 0 "$rc"
report "case13-contract-floor-target-preserved" "v1.8.30" "$observed_tag"

################################################################
# Case 14 — emergency rollback consumes the exact inventoried
# pre-upgrade config bytes and rejects mismatched provenance.
################################################################
LIVE_CONFIG_PATH="$workdir/live-config.yaml"
printf 'model: current-model\n' > "$LIVE_CONFIG_PATH"
EMERGENCY_CONFIG_BACKUP="$workdir/prior-config.yaml"
printf 'model: prior-model\nautoupdate: {enabled: true}\n' > "$EMERGENCY_CONFIG_BACKUP"
chmod 600 "$EMERGENCY_CONFIG_BACKUP"
EMERGENCY_CONFIG_SHA256="$(python3 - "$EMERGENCY_CONFIG_BACKUP" <<'PY'
import hashlib
import sys
print(hashlib.sha256(open(sys.argv[1], "rb").read()).hexdigest())
PY
)"
rc=0
( validate_emergency_config_backup ) >/dev/null 2>&1 || rc=$?
report "case14-owned-backup-accepted" 0 "$rc"

STAGED_CONFIG_PATH="$workdir/staged-emergency-config.yaml"
printf 'model: current-model\n' > "$STAGED_CONFIG_PATH"
stage_emergency_config_backup
report "case14-exact-backup-staged" 0 \
  "$(cmp -s "$EMERGENCY_CONFIG_BACKUP" "$STAGED_CONFIG_PATH"; printf '%s' "$?")"
disable_staged_autoupdate
report "case14-prior-model-restored" 1 \
  "$(grep -c '^model: prior-model$' "$STAGED_CONFIG_PATH")"
report "case14-restored-config-opted-out" 1 \
  "$(grep -c '^auto_update_enabled: false$' "$STAGED_CONFIG_PATH")"

EMERGENCY_CONFIG_SHA256="$(printf '0%.0s' {1..64})"
rc=0
( validate_emergency_config_backup ) >/dev/null 2>&1 || rc=$?
report "case14-mismatched-backup-hash-rejected" 7 "$rc"

################################################################
# Case 15 — a v1.8.34 emergency activation may remove only the
# provider_token after admission; all other byte drift is rejected.
################################################################
STAGED_CONFIG_PATH="$workdir/staged-with-token.yaml"
LIVE_CONFIG_PATH="$workdir/live-emergency-config.yaml"
printf 'provider_id: mp-test\nprovider_token: secret-token\nmodel: prior-model\nauto_update_enabled: false\n' > "$STAGED_CONFIG_PATH"
cp "$STAGED_CONFIG_PATH" "$LIVE_CONFIG_PATH"
MOCK_REAL_SHA=1
EMERGENCY_STAGED_CONFIG_SHA256="$(command shasum -a 256 "$STAGED_CONFIG_PATH" | awk '{print $1}')"
EMERGENCY_STAGED_CONFIG_TOKENLESS_SHA256="$(config_without_provider_token_sha256 "$STAGED_CONFIG_PATH")"
EMERGENCY_MODEL="prior-model"
read_config_model() { sed -n 's/^model:[[:space:]]*//p' "$LIVE_CONFIG_PATH" | tail -n 1; }
rc=0
( verify_emergency_config_activation ) >/dev/null 2>&1 || rc=$?
report "case15-exact-activation-accepted" 0 "$rc"
grep -v '^provider_token:' "$STAGED_CONFIG_PATH" > "$LIVE_CONFIG_PATH"
rc=0
( verify_emergency_config_activation ) >/dev/null 2>&1 || rc=$?
report "case15-tokenless-activation-accepted" 0 "$rc"
printf 'provider_id: mp-test\nmodel: changed-model\nauto_update_enabled: false\n' > "$LIVE_CONFIG_PATH"
rc=0
( verify_emergency_config_activation ) >/dev/null 2>&1 || rc=$?
report "case15-noncredential-drift-rejected" 7 "$rc"

################################################################
# Case 16 — failed tokenless v1.8.34 bootstrap identity recovery
# preserves the transaction-restored legacy bearer for an old binary.
################################################################
failed_config="$workdir/failed-tokenless.yaml"
restored_config="$workdir/restored-token-bearing.yaml"
restored_provider_id="$workdir/restored-provider-id"
provider_id="mp-0123456789abcdef0123456789abcdef"
legacy_token="$(printf 'a%.0s' {1..64})"
printf 'provider_id: %s\nmodel: new-model\nenable_receipts: true\n' "$provider_id" > "$failed_config"
printf 'provider_id: old-provider\nprovider_token: %s\nmodel: old-model\nenable_receipts: false\ncustom_setting: keep-restored\n' "$legacy_token" > "$restored_config"
preserve_failed_bootstrap_identity "$failed_config" "$restored_config" "$restored_provider_id"
report "case16-tokenless-failure-preserves-restored-bearer" 1 \
  "$(grep -c "^provider_token: $legacy_token$" "$restored_config")"
report "case16-tokenless-failure-preserves-new-provider-id" 1 \
  "$(grep -c "^provider_id: \"$provider_id\"$" "$restored_config")"
report "case16-tokenless-failure-preserves-fresh-referral-receipts" 1 \
  "$(grep -c '^enable_receipts: true$' "$restored_config")"
report "case16-tokenless-failure-preserves-unrelated-restored-config" 1 \
  "$(grep -c '^custom_setting: keep-restored$' "$restored_config")"

for failed_receipt_value in false malformed; do
  printf 'provider_id: %s\nmodel: new-model\nenable_receipts: %s\n' \
    "$provider_id" "$failed_receipt_value" > "$failed_config"
  printf 'provider_id: %s\nmodel: restored-model\nenable_receipts: false\ncustom_setting: keep-restored\n' \
    "$provider_id" > "$restored_config"
  preserve_failed_bootstrap_identity "$failed_config" "$restored_config" "$restored_provider_id"
  report "case16-${failed_receipt_value}-receipt-not-promoted" 1 \
    "$(grep -c '^enable_receipts: false$' "$restored_config")"
  report "case16-${failed_receipt_value}-preserves-unrelated-config" 1 \
    "$(grep -c '^custom_setting: keep-restored$' "$restored_config")"
done

################################################################
# Case 17 — protected acceptance assets require an exact version
# and use only locally staged, signed payloads.
################################################################
acceptance_dir="$workdir/acceptance-v1.8.33"
mkdir -m 700 "$acceptance_dir"
printf 'goodhash macprovider-cli-v1.8.33-darwin-arm64.pkg\n' > "$acceptance_dir/checksums.txt"
printf '{}\n' > "$acceptance_dir/acceptance-candidate.json"
printf 'signature\n' > "$acceptance_dir/acceptance-candidate.json.sig"
printf 'candidate-package\n' > "$acceptance_dir/macprovider-cli-v1.8.33-darwin-arm64.pkg"
chmod 600 "$acceptance_dir"/*

reset_mocks
MACPROVIDER_ACCEPTANCE_ASSET_DIR="$acceptance_dir"
rc=0
( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
report "case17-acceptance-assets-require-version" 7 "$rc"

reset_mocks
MACPROVIDER_VERSION="v1.8.33"
MACPROVIDER_ACCEPTANCE_ASSET_DIR="$acceptance_dir"
MACPROVIDER_ACCEPTANCE_COMMIT="$(printf 'a%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_CONTROL_COMMIT="$(printf 'b%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_RUN_ID="123456789"
MACPROVIDER_ACCEPTANCE_RUN_ATTEMPT="2"
run_release_chain
report "case17-local-candidate-skips-release-download" "" "$(cat "$DOWNLOAD_LOG")"
report "case17-local-candidate-payload-staged" "candidate-package" \
  "$(tr -d '\n' < "$asset_path")"
report "case17-local-candidate-validation-chain-called" 1 "$VALIDATE_CALLED"

################################################################
# Case 18 — unsafe acceptance paths and signing-key substitution
# fail closed before a candidate payload is staged.
################################################################
acceptance_link="$workdir/acceptance-link"
ln -s "$acceptance_dir" "$acceptance_link"
reset_mocks
MACPROVIDER_VERSION="v1.8.33"
MACPROVIDER_ACCEPTANCE_ASSET_DIR="$acceptance_link"
MACPROVIDER_ACCEPTANCE_COMMIT="$(printf 'a%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_CONTROL_COMMIT="$(printf 'b%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_RUN_ID="123456789"
MACPROVIDER_ACCEPTANCE_RUN_ATTEMPT="2"
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "case18-symlinked-acceptance-dir-rejected" 7 "$rc"

unsafe_acceptance_dir="$workdir/acceptance-world-writable"
cp -R "$acceptance_dir" "$unsafe_acceptance_dir"
chmod 700 "$unsafe_acceptance_dir"
chmod 666 "$unsafe_acceptance_dir/checksums.txt"
reset_mocks
MACPROVIDER_VERSION="v1.8.33"
MACPROVIDER_ACCEPTANCE_ASSET_DIR="$unsafe_acceptance_dir"
MACPROVIDER_ACCEPTANCE_COMMIT="$(printf 'a%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_CONTROL_COMMIT="$(printf 'b%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_RUN_ID="123456789"
MACPROVIDER_ACCEPTANCE_RUN_ATTEMPT="2"
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "case18-world-writable-acceptance-asset-rejected" 7 "$rc"

reset_mocks
MACPROVIDER_VERSION="v1.8.33"
MACPROVIDER_ACCEPTANCE_ASSET_DIR="$acceptance_dir"
MACPROVIDER_ACCEPTANCE_COMMIT="$(printf 'a%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_CONTROL_COMMIT="$(printf 'b%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_RUN_ID="123456789"
MACPROVIDER_ACCEPTANCE_RUN_ATTEMPT="2"
MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="untrusted replacement key"
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "case18-acceptance-signing-key-override-rejected" 7 "$rc"

################################################################
# Case 19 — acceptance candidates retain the domain-separated metadata
# signature and checksum hash fail-closed chain.
################################################################
reset_mocks
MACPROVIDER_VERSION="v1.8.33"
MACPROVIDER_ACCEPTANCE_ASSET_DIR="$acceptance_dir"
MACPROVIDER_ACCEPTANCE_COMMIT="$(printf 'a%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_CONTROL_COMMIT="$(printf 'b%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_RUN_ID="123456789"
MACPROVIDER_ACCEPTANCE_RUN_ATTEMPT="2"
MOCK_SIGNATURE_FAIL=1
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "case19-acceptance-signature-mismatch-fails" 4 "$rc"
report "case19-signature-failure-stages-no-payload" "" "$(cat "$DOWNLOAD_LOG")"

reset_mocks
MACPROVIDER_VERSION="v1.8.33"
MACPROVIDER_ACCEPTANCE_ASSET_DIR="$acceptance_dir"
MACPROVIDER_ACCEPTANCE_COMMIT="$(printf 'a%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_CONTROL_COMMIT="$(printf 'b%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_RUN_ID="123456789"
MACPROVIDER_ACCEPTANCE_RUN_ATTEMPT="2"
MOCK_SHA="badhash"
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "case19-acceptance-checksum-mismatch-fails" 4 "$rc"

################################################################
# Case 20 — acceptance install is upgrade-only; downgrade remains
# available only to the complete emergency rollback flow.
################################################################
printf '#!/usr/bin/env bash\nprintf "1.8.34\\n"\n' > "$BINARY_PATH"
chmod +x "$BINARY_PATH"
reset_mocks
MACPROVIDER_VERSION="v1.8.34"
MACPROVIDER_ACCEPTANCE_ASSET_DIR="$acceptance_dir"
rc=0
( validate_acceptance_upgrade_target v1.8.34 ) >/dev/null 2>&1 || rc=$?
report "case20-acceptance-equal-version-rejected" 7 "$rc"
rc=0
( validate_acceptance_upgrade_target v1.8.33 ) >/dev/null 2>&1 || rc=$?
report "case20-acceptance-downgrade-rejected" 7 "$rc"
EMERGENCY_ROLLBACK=1
rc=0
( validate_acceptance_upgrade_target v1.8.33 && validate_emergency_target v1.8.33 ) >/dev/null 2>&1 || rc=$?
report "case20-emergency-downgrade-reaches-existing-gate" 0 "$rc"
rm -f "$BINARY_PATH" "$INSTALL_DIR/macprovider-cli" "$INSTALL_DIR/compatibility-set.json"
HEADLESS_REPAIR_INCUMBENT_DIR="$workdir/headless-acceptance-smoke"
mkdir -p "$HEADLESS_REPAIR_INCUMBENT_DIR"
HEADLESS_REPAIR_INCUMBENT_BINARY="$HEADLESS_REPAIR_INCUMBENT_DIR/macprovider-cli"
printf '#!/usr/bin/env bash\nprintf "v1.8.109\\n"\n' > "$HEADLESS_REPAIR_INCUMBENT_BINARY"
chmod +x "$HEADLESS_REPAIR_INCUMBENT_BINARY"
REPAIR_EXISTING_INSTALL=1
HEADLESS=1
LAUNCHD_DOMAIN=system
BUNDLED_APP=""
MACPROVIDER_MIN_HEADLESS_VERSION=v1.8.108
MACPROVIDER_ACCEPTANCE_ASSET_DIR="$acceptance_dir"
EMERGENCY_ROLLBACK=0
rc=0
( validate_acceptance_upgrade_target v1.8.108 ) >/dev/null 2>&1 || rc=$?
report "case20-headless-repair-downgrade-rejected" 7 "$rc"
rc=0
( validate_acceptance_provider_component_target 1.8.108 ) >/dev/null 2>&1 || rc=$?
report "case20-headless-repair-component-downgrade-rejected" 7 "$rc"
unset REPAIR_EXISTING_INSTALL HEADLESS LAUNCHD_DOMAIN BUNDLED_APP MACPROVIDER_MIN_HEADLESS_VERSION HEADLESS_REPAIR_INCUMBENT_BINARY

################################################################
# Case 21 — validating the installed version must not overwrite
# the acceptance target selected by the installer transaction.
################################################################
printf '#!/usr/bin/env bash\nprintf "1.8.30\\n"\n' > "$BINARY_PATH"
chmod +x "$BINARY_PATH"
reset_mocks
MACPROVIDER_VERSION="v1.8.33"
MACPROVIDER_ACCEPTANCE_ASSET_DIR="$acceptance_dir"
MACPROVIDER_ACCEPTANCE_COMMIT="$(printf 'a%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_CONTROL_COMMIT="$(printf 'b%.0s' {1..40})"
MACPROVIDER_ACCEPTANCE_RUN_ID="123456789"
MACPROVIDER_ACCEPTANCE_RUN_ATTEMPT="2"
rc=0
observed_tag="$(
  tag="$(resolve_release_tag)"
  validate_acceptance_upgrade_target "$tag"
  printf '%s' "$tag"
)" || rc=$?
report "case21-older-install-accepts-newer-candidate" 0 "$rc"
report "case21-installed-version-does-not-rewrite-target" "v1.8.33" "$observed_tag"

################################################################
# Case 21b — the installed compatibility preflight follows the normal
# ~/.local/bin symlink to the real support-directory provider binary.
################################################################
REAL_INSTALLED_BINARY="$INSTALL_DIR/macprovider-cli"
cat > "$REAL_INSTALLED_BINARY" <<'SCRIPT'
#!/usr/bin/env bash
case "${1:-}" in
  --version)
    printf '1.8.40\n'
    ;;
  release-payload-preflight)
    printf '{"compatibility_set_id":"Augustas11/macprovider:v1.8.41@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","status":"valid","version":"1.8.41"}\n'
    ;;
  *)
    exit 2
    ;;
esac
SCRIPT
chmod +x "$REAL_INSTALLED_BINARY"
rm -f "$BINARY_PATH"
ln -s "$REAL_INSTALLED_BINARY" "$BINARY_PATH"
printf '{}\n' > "$INSTALL_DIR/compatibility-set.json"
reset_mocks
MACPROVIDER_ACCEPTANCE_ASSET_DIR="$acceptance_dir"
rc=0
( validate_acceptance_upgrade_target v1.8.42 ) >/dev/null 2>&1 || rc=$?
report "case21b-newer-set-release-accepted" 0 "$rc"
rc=0
( validate_acceptance_upgrade_target v1.8.41 ) >/dev/null 2>&1 || rc=$?
report "case21b-equal-set-release-rejected" 7 "$rc"

cat > "$REAL_INSTALLED_BINARY" <<'SCRIPT'
#!/usr/bin/env bash
case "${1:-}" in
  --version)
    printf '1.8.40\n'
    ;;
  release-payload-preflight)
    printf '{"status":"valid","version":"1.8.40"}\n'
    ;;
  *)
    exit 2
    ;;
esac
SCRIPT
chmod +x "$REAL_INSTALLED_BINARY"
rc=0
( validate_acceptance_upgrade_target v1.8.108 ) >/dev/null 2>&1 || rc=$?
report "case21b-malformed-successful-preflight-rejected" 7 "$rc"

cat > "$REAL_INSTALLED_BINARY" <<'SCRIPT'
#!/usr/bin/env bash
case "${1:-}" in
  --version)
    printf '1.8.40\n'
    ;;
  release-payload-preflight)
    printf '%s\n' "$MOCK_SUCCESSFUL_PREFLIGHT_JSON"
    ;;
  *)
    exit 2
    ;;
esac
SCRIPT
chmod +x "$REAL_INSTALLED_BINARY"
MOCK_SUCCESSFUL_PREFLIGHT_JSON='{"compatibility_set_id":null,"status":"valid","version":"1.8.40"}'
export MOCK_SUCCESSFUL_PREFLIGHT_JSON
rc=0
( validate_acceptance_upgrade_target v1.8.108 ) >/dev/null 2>&1 || rc=$?
report "case21b-null-preflight-identity-rejected" 7 "$rc"
MOCK_SUCCESSFUL_PREFLIGHT_JSON='{"compatibility_set_id":"Augustas11/macprovider:v1.8.40@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","status":"invalid","status":"valid","version":"1.8.40"}'
rc=0
( validate_acceptance_upgrade_target v1.8.108 ) >/dev/null 2>&1 || rc=$?
report "case21b-duplicate-preflight-key-rejected" 7 "$rc"
MOCK_SUCCESSFUL_PREFLIGHT_JSON='{"compatibility_set_id":"Augustas11/macprovider:v1.8.39@aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa","status":"valid","version":"1.8.40"}'
rc=0
( validate_acceptance_upgrade_target v1.8.108 ) >/dev/null 2>&1 || rc=$?
report "case21b-mismatched-preflight-identity-version-rejected" 7 "$rc"
unset MOCK_SUCCESSFUL_PREFLIGHT_JSON

################################################################
# Case 21b2 — incumbent compatibility preflight failure is
# fail-closed. There is no version-fallback upgrade path, including
# the retired v1.8.105 headless smoke hop.
################################################################
cat > "$REAL_INSTALLED_BINARY" <<'SCRIPT'
#!/usr/bin/env bash
case "${1:-}" in
  --version)
    printf '1.8.105\n'
    ;;
  release-payload-preflight)
    printf "Error: Unknown option '--config'\n" >&2
    printf 'Usage: macprovider-cli credentials <subcommand>\n' >&2
    printf "  See 'macprovider-cli credentials --help' for more information.\n" >&2
    exit 2
    ;;
  *)
    exit 2
    ;;
esac
SCRIPT
chmod +x "$REAL_INSTALLED_BINARY"
HEADLESS=1
rc=0
( validate_acceptance_upgrade_target v1.8.108 ) >/dev/null 2>&1 || rc=$?
report "case21b2-failed-preflight-rejected" 7 "$rc"
unset HEADLESS
rm -f "$INSTALL_DIR/compatibility-set.json"
cat > "$REAL_INSTALLED_BINARY" <<'SCRIPT'
#!/usr/bin/env bash
case "${1:-}" in
  --version)
    printf '1.8.40\n'
    ;;
  *)
    exit 2
    ;;
esac
SCRIPT
chmod +x "$REAL_INSTALLED_BINARY"

################################################################
# Case 21c — an independent provider component may stay equal or advance,
# but cannot downgrade outside the separately gated emergency rollback path.
################################################################
EMERGENCY_ROLLBACK=0
rc=0
( validate_acceptance_provider_component_target 1.8.40 ) >/dev/null 2>&1 || rc=$?
report "case21c-equal-provider-component-accepted" 0 "$rc"
rc=0
( validate_acceptance_provider_component_target 1.8.41 ) >/dev/null 2>&1 || rc=$?
report "case21c-newer-provider-component-accepted" 0 "$rc"
rc=0
( validate_acceptance_provider_component_target 1.8.39 ) >/dev/null 2>&1 || rc=$?
report "case21c-provider-component-downgrade-rejected" 7 "$rc"
# Headless SSH support follows the signed provider CLI component, not only the
# compatibility-set release tag, because private sets may pin components.
HEADLESS=1
MACPROVIDER_MIN_HEADLESS_VERSION=v1.8.108
rc=0
( validate_acceptance_provider_component_target 1.8.107 ) >/dev/null 2>&1 || rc=$?
report "case21c-headless-provider-component-below-floor-rejected" 7 "$rc"
rc=0
( validate_acceptance_provider_component_target 1.8.108 ) >/dev/null 2>&1 || rc=$?
report "case21c-headless-provider-component-at-floor-accepted" 0 "$rc"
unset HEADLESS MACPROVIDER_MIN_HEADLESS_VERSION
cat > "$REAL_INSTALLED_BINARY" <<'SCRIPT'
#!/usr/bin/env bash
case "${1:-}" in
  --version)
    printf '1.8.4\n0\n'
    ;;
  *)
    exit 2
    ;;
esac
SCRIPT
chmod +x "$REAL_INSTALLED_BINARY"
rc=0
( validate_acceptance_provider_component_target 1.8.41 ) >/dev/null 2>&1 || rc=$?
report "case21c-installed-component-multiline-version-rejected" 7 "$rc"
cat > "$REAL_INSTALLED_BINARY" <<'SCRIPT'
#!/usr/bin/env bash
case "${1:-}" in
  --version)
    printf '1.8.40\n'
    ;;
  *)
    exit 2
    ;;
esac
SCRIPT
chmod +x "$REAL_INSTALLED_BINARY"
EMERGENCY_ROLLBACK=1
rc=0
( validate_acceptance_provider_component_target 1.8.39 ) >/dev/null 2>&1 || rc=$?
report "case21c-emergency-provider-downgrade-reaches-existing-gates" 0 "$rc"
rm -f "$BINARY_PATH" "$REAL_INSTALLED_BINARY"

################################################################
# Case 21d — the staged executable must report the exact provider component
# version extracted from the verified signed compatibility manifest.
################################################################
staging_dir="$workdir/staging"
mkdir -p "$staging_dir"
cat > "$staging_dir/macprovider-cli" <<'SCRIPT'
#!/usr/bin/env bash
printf '1.8.40\n'
SCRIPT
chmod +x "$staging_dir/macprovider-cli"
rc=0
( validate_staged_acceptance_provider_component 1.8.40 ) >/dev/null 2>&1 || rc=$?
report "case21d-staged-provider-matches-signed-component" 0 "$rc"
rc=0
( validate_staged_acceptance_provider_component 1.8.41 ) >/dev/null 2>&1 || rc=$?
report "case21d-staged-provider-mismatch-rejected" 5 "$rc"
cat > "$staging_dir/macprovider-cli" <<'SCRIPT'
#!/usr/bin/env bash
printf '1.8.4\n0\n'
SCRIPT
chmod +x "$staging_dir/macprovider-cli"
rc=0
( validate_staged_acceptance_provider_component 1.8.40 ) >/dev/null 2>&1 || rc=$?
report "case21d-staged-provider-multiline-version-rejected" 5 "$rc"
rm -rf "$staging_dir"

################################################################
# Case 22 — the locked transaction rejects stale-snapshot pinned
# downgrades while allowing same-version repair and normal upgrade.
# main() acquires the install lock before this check, so the tested
# decision is made against the binary present at mutation time.
################################################################
write_installed_version() {
  printf '#!/usr/bin/env bash\nprintf "%s\\n"\n' "$1" > "$BINARY_PATH"
  chmod +x "$BINARY_PATH"
}

reset_mocks
MACPROVIDER_VERSION="v1.8.39"
write_installed_version "1.8.40"
rc=0
( validate_non_emergency_pinned_target v1.8.39 ) >/dev/null 2>&1 || rc=$?
report "case22-newer-installed-version-rejects-pinned-downgrade" 7 "$rc"

write_installed_version "1.8.39"
rc=0
( validate_non_emergency_pinned_target v1.8.39 ) >/dev/null 2>&1 || rc=$?
report "case22-equal-installed-version-allows-repair" 0 "$rc"

write_installed_version "1.8.38"
rc=0
( validate_non_emergency_pinned_target v1.8.39 ) >/dev/null 2>&1 || rc=$?
report "case22-older-installed-version-allows-upgrade" 0 "$rc"

EMERGENCY_ROLLBACK=1
write_installed_version "1.8.40"
rc=0
( validate_non_emergency_pinned_target v1.8.39 ) >/dev/null 2>&1 || rc=$?
report "case22-emergency-downgrade-reaches-existing-gates" 0 "$rc"

reset_mocks
MACPROVIDER_VERSION="v01.8.39"
rc=0
( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
report "case22-leading-zero-version-rejected" 7 "$rc"

reset_mocks
MACPROVIDER_VERSION="v9999999999.8.39"
rc=0
( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
report "case22-oversized-version-component-rejected" 7 "$rc"

################################################################
# Case 23 — latest-release resolution paginates past a long run of
# consecutive prereleases (issue #1574). A full page of candidate
# prereleases precedes the newest stable, which lands on page 2.
################################################################
build_prerelease_page() {
  # 100 consecutive candidate prereleases, newest-first, no stable tag.
  local i out="["
  for i in $(seq 224 -1 125); do
    out="${out}{\"tag_name\":\"v1.8.${i}\",\"prerelease\":true},"
  done
  out="${out%,}]"
  printf '%s' "$out"
}
reset_mocks
MOCK_RELEASES_PAGE_1="$(build_prerelease_page)"
MOCK_RELEASES_PAGE_2='[{"tag_name":"v1.8.124","prerelease":true},{"tag_name":"v1.8.123","prerelease":false},{"tag_name":"verify-v1.0.0","prerelease":false},{"tag_name":"v1.7.11","prerelease":false}]'
tag="$(latest_release_tag)"
report "case23-pagination-finds-stable-past-first-page" "v1.8.123" "$tag"
report "case23-walked-exactly-two-pages" 2 "$(wc -l < "$RELEASE_PAGE_LOG" | tr -d ' ')"

# Resolve-release-tag (the unpinned production path) uses the paginated latest.
reset_mocks
MOCK_RELEASES_PAGE_1="$(build_prerelease_page)"
MOCK_RELEASES_PAGE_2='[{"tag_name":"v1.8.123","prerelease":false}]'
tag="$(resolve_release_tag)"
report "case23-resolve-release-tag-uses-pagination" "v1.8.123" "$tag"

################################################################
# Case 24 — a newer stable on an earlier page always wins over an
# older stable on a later page (ordering assumption in the fix).
################################################################
reset_mocks
MOCK_RELEASES_PAGE_1='[{"tag_name":"v1.8.9","prerelease":true},{"tag_name":"v1.8.123","prerelease":false}]'
MOCK_RELEASES_PAGE_2='[{"tag_name":"v1.7.11","prerelease":false}]'
tag="$(latest_release_tag)"
report "case24-newest-stable-earlier-page-wins" "v1.8.123" "$tag"
report "case24-stops-on-first-matching-page" 1 "$(wc -l < "$RELEASE_PAGE_LOG" | tr -d ' ')"

# Within a single page the first (newest) stable is chosen.
reset_mocks
MOCK_RELEASES_PAGE_1='[{"tag_name":"v1.8.123","prerelease":false},{"tag_name":"v1.7.11","prerelease":false}]'
tag="$(latest_release_tag)"
report "case24-newest-stable-within-page-first" "v1.8.123" "$tag"

################################################################
# Case 25 — no stable release within the page budget fails clearly
# (exit 3), and an empty page ends the walk early instead of
# spending the full 10-page budget.
################################################################
reset_mocks
MOCK_RELEASES_PAGE_1='[{"tag_name":"v1.8.124","prerelease":true}]'
MOCK_RELEASES_PAGE_2='[]'
rc=0
( latest_release_tag ) >/dev/null 2>&1 || rc=$?
report "case25-no-stable-within-budget-fails" 3 "$rc"
report "case25-empty-page-stops-early" 2 "$(wc -l < "$RELEASE_PAGE_LOG" | tr -d ' ')"

################################################################
# Case 26 — hijack-safety: a release body (free text) that embeds fake
# "tag_name"/"prerelease" fields, braces, and brackets must never be
# parsed as structure. The parser is string-aware, so the newer poisoned
# prerelease is skipped and the real stable is selected.
################################################################
reset_mocks
MOCK_RELEASES_PAGE_1='[{"tag_name":"v9.9.9","prerelease":true,"body":"pwn \"tag_name\": \"v8.8.8\", \"prerelease\": false } {[("},{"tag_name":"v1.8.123","prerelease":false}]'
tag="$(latest_release_tag)"
report "case26-body-injection-cannot-hijack" "v1.8.123" "$tag"

# A newer stable whose prerelease flag is nested inside its own assets array
# (not a top-level field) must still be treated by its real top-level flag.
reset_mocks
MOCK_RELEASES_PAGE_1='[{"tag_name":"v1.8.123","assets":[{"name":"macprovider-cli.pkg","prerelease":true}],"prerelease":false},{"tag_name":"v1.7.11","prerelease":false}]'
tag="$(latest_release_tag)"
report "case26-nested-prerelease-flag-ignored" "v1.8.123" "$tag"

################################################################
# Case 27 — scale / O(n) guard. GitHub returns each release with its full
# asset list, so a per_page=100 page is multiple MB of pretty-printed JSON.
# Parse a realistic large page (99 prereleases with big bodies + asset
# arrays, then the newest stable) and assert the correct tag. A parser that
# regressed to the previous O(n^2) character scan would exceed this suite's
# time budget rather than return, so this doubles as a performance guard.
big_page="$(python3 - <<'PY'
import json
releases = []
for i in range(223, 124, -1):  # 99 newest-first candidate prereleases
    releases.append({
        "tag_name": f"v1.8.{i}",
        "name": f"Candidate v1.8.{i}",
        "prerelease": True,
        "draft": False,
        "body": ("release notes " * 400) + 'embedded "tag_name": "v0.0.1" and "prerelease": false and braces {[(}])]',
        "author": {"login": "ci-bot", "id": 1},
        "assets": [
            {"name": f"macprovider-cli-v1.8.{i}-darwin-arm64.pkg", "size": 1234,
             "browser_download_url": f"https://example/v1.8.{i}/cli.pkg"},
            {"name": "checksums.txt", "size": 99,
             "browser_download_url": f"https://example/v1.8.{i}/checksums.txt"},
        ],
    })
releases.append({
    "tag_name": "v1.8.123", "name": "Stable v1.8.123", "prerelease": False, "draft": False,
    "body": "stable", "author": {"login": "ci-bot", "id": 1},
    "assets": [{"name": "checksums.txt", "size": 99,
                "browser_download_url": "https://example/v1.8.123/checksums.txt"}],
})
print(json.dumps(releases, indent=2))
PY
)"
reset_mocks
MOCK_RELEASES_PAGE_1="$big_page"
tag="$(latest_release_tag)"
report "case27-large-realistic-page-finds-stable" "v1.8.123" "$tag"
report "case27-large-page-single-request" 1 "$(wc -l < "$RELEASE_PAGE_LOG" | tr -d ' ')"

################################################################
# Case 28 — early-match SIGPIPE guard. When the newest stable is at the
# START of a large multi-MB page, the parser matches almost immediately.
# If it exited then, the "printf %s $json | awk" producer would take
# SIGPIPE and, under set -euo pipefail, the pipeline would return 141 and
# abort the installer even though the correct tag was found. The parser
# must instead drain to EOF and return the tag with exit status 0.
early_big_page="$(python3 - <<'PY'
import json
releases = []
releases.append({
    "tag_name": "v1.8.223", "name": "Stable v1.8.223", "prerelease": False, "draft": False,
    "body": "stable", "author": {"login": "ci-bot", "id": 1},
    "assets": [{"name": "checksums.txt", "size": 99,
                "browser_download_url": "https://example/v1.8.223/checksums.txt"}],
})
for i in range(222, 122, -1):  # 100 large prerelease objects AFTER the stable
    releases.append({
        "tag_name": f"v1.8.{i}", "name": f"Candidate v1.8.{i}",
        "prerelease": True, "draft": False,
        "body": ("release notes " * 800) + 'embedded "tag_name": "v0.0.1" {[(}])]',
        "author": {"login": "ci-bot", "id": 1},
        "assets": [{"name": f"macprovider-cli-v1.8.{i}-darwin-arm64.pkg", "size": 1234,
                    "browser_download_url": f"https://example/v1.8.{i}/cli.pkg"}],
    })
print(json.dumps(releases, indent=2))
PY
)"
reset_mocks
MOCK_RELEASES_PAGE_1="$early_big_page"
rc=0
tag="$(latest_release_tag)" || rc=$?
report "case28-early-match-large-page-no-sigpipe" 0 "$rc"
report "case28-early-match-large-page-tag" "v1.8.223" "$tag"

################################################################
# Issue #1737 — GitHub blocked (mainland China). Release discovery and every
# asset fall back to the byte-identical download.malibu.tech mirror, and the
# signature/checksum chain is applied identically to mirror bytes.
################################################################
MIRROR="https://download.malibu.tech/releases"

# M1 — pinned tag, GitHub down: all assets come from the mirror, checksums and
# the payload validation chain still run.
reset_mocks
MOCK_GITHUB_DOWN=1
MACPROVIDER_VERSION="v1.7.11"
run_release_chain
report "m1-github-down-pkg-from-mirror" \
  "$MIRROR/v1.7.11/macprovider-cli-v1.7.11-darwin-arm64.pkg" \
  "$(cat "$DOWNLOAD_LOG")"
report "m1-signature-still-checked" 1 "$(grep -c 'signature checked' "$LOG_FILE" | tr -d ' ')"
report "m1-validation-chain-called" 1 "$VALIDATE_CALLED"
# Only the first asset pays the GitHub timeout; later assets go mirror-first.
report "m1-github-tried-once" 1 "$(grep -c '^https://github.com/' "$FETCH_LOG" | tr -d ' ')"

# M2 — mirror-served checksum mismatch fails closed exactly like GitHub bytes.
reset_mocks
MOCK_GITHUB_DOWN=1
MACPROVIDER_VERSION="v1.7.11"
MOCK_SHA="badhash"
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "m2-mirror-checksum-mismatch-fails" 4 "$rc"

# M3 — mirror-served checksums.txt with a bad signature fails closed and no
# release asset is downloaded.
reset_mocks
MOCK_GITHUB_DOWN=1
MACPROVIDER_VERSION="v1.7.11"
MOCK_SIGNATURE_FAIL=1
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "m3-mirror-signature-mismatch-fails" 4 "$rc"
report "m3-no-asset-after-mirror-signature-fail" "" "$(cat "$DOWNLOAD_LOG")"

# M4 — MACPROVIDER_RELEASE_MIRROR=1 goes mirror-first and never touches GitHub
# when the mirror serves the release.
reset_mocks
RELEASE_MIRROR_FIRST=1
MACPROVIDER_VERSION="v1.7.11"
run_release_chain
report "m4-mirror-first-pkg" \
  "$MIRROR/v1.7.11/macprovider-cli-v1.7.11-darwin-arm64.pkg" \
  "$(cat "$DOWNLOAD_LOG")"
report "m4-mirror-first-no-github" 0 "$(grep -c 'github.com' "$FETCH_LOG" | tr -d ' ')"

# M5 — mirror-first falls back to GitHub when the mirror is down.
reset_mocks
RELEASE_MIRROR_FIRST=1
MOCK_MIRROR_DOWN=1
MACPROVIDER_VERSION="v1.7.11"
run_release_chain
report "m5-mirror-down-falls-back-to-github" \
  "https://github.com/MalibuAI/malibu-apple/releases/download/v1.7.11/macprovider-cli-v1.7.11-darwin-arm64.pkg" \
  "$(cat "$DOWNLOAD_LOG")"

# M6 — both hosts down fails with the download exit code.
reset_mocks
MOCK_GITHUB_DOWN=1
MOCK_MIRROR_DOWN=1
MACPROVIDER_VERSION="v1.7.11"
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "m6-both-down-fails" 3 "$rc"

# M7 — a MACPROVIDER_GITHUB_REPO fork never falls back to the Malibu mirror.
reset_mocks
GITHUB_REPO="someone/fork"
MOCK_GITHUB_DOWN=1
MACPROVIDER_VERSION="v1.7.11"
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "m7-fork-no-mirror-fails" 3 "$rc"
report "m7-fork-never-contacts-mirror" 0 "$(grep -c 'download.malibu.tech' "$FETCH_LOG" | tr -d ' ')"

# M8 — unpinned discovery with the GitHub API down installs exactly the
# coordinator-advertised release (#1737 security audit MEDIUM-1).
reset_mocks
MOCK_GITHUB_DOWN=1
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.123"}'
tag="$(resolve_release_tag 2>/dev/null)"
report "m8-discovery-from-coordinator" "v1.8.123" "$tag"

# M9 — a mirror latest.json never chooses the tag: an older one cannot roll a
# fresh install back ...
reset_mocks
MOCK_GITHUB_DOWN=1
MOCK_MIRROR_LATEST_JSON='{"tag_name":"v1.7.11"}'
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.123"}'
tag="$(resolve_release_tag 2>/dev/null)"
report "m9-mirror-cannot-roll-back" "v1.8.123" "$tag"

# M10 — ... and a newer one (an unpromoted canary) cannot push ahead of it.
reset_mocks
MOCK_GITHUB_DOWN=1
MOCK_MIRROR_LATEST_JSON='{"tag_name":"v1.8.200"}'
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.123"}'
tag="$(resolve_release_tag 2>/dev/null)"
report "m10-mirror-cannot-push-canary" "v1.8.123" "$tag"
report "m10-latest-json-not-read" 0 "$(grep -c 'latest.json' "$FETCH_LOG" | tr -d ' ')"

# M11 — no coordinator advertisement: fail closed even when latest.json exists.
reset_mocks
MOCK_GITHUB_DOWN=1
MOCK_MIRROR_LATEST_JSON='{"tag_name":"v1.8.123"}'
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"status":"ok"}'
rc=0
( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
report "m11-no-advertisement-fails-closed" 3 "$rc"

# M12 — an invalid or below-floor advertisement is rejected, never installed.
for bad in '{"recommended_binary_version":"1.7.10"}' '{"recommended_binary_version":"main"}' '{"recommended_binary_version":"1.8.123\nx"}' '["1.8.123"]' 'not json'; do
  reset_mocks
  MOCK_GITHUB_DOWN=1
  coordinator_base="https://coordinator.malibu.tech"
  MOCK_HEALTH_JSON="$bad"
  rc=0
  ( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
  report "m12-rejects-${bad//[^A-Za-z0-9]/_}" 3 "$rc"
done

# M13 — no coordinator configured: discovery uses GitHub and never contacts
# the mirror.
reset_mocks
MOCK_MIRROR_LATEST_JSON='{"tag_name":"v1.8.999"}'
tag="$(resolve_release_tag 2>/dev/null)"
report "m13-github-first" "v1.7.11" "$tag"
report "m13-no-mirror-contact" 0 "$(grep -c 'download.malibu.tech' "$FETCH_LOG" | tr -d ' ')"

# M14 — mirror-first discovery skips the GitHub API entirely.
reset_mocks
RELEASE_MIRROR_FIRST=1
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.123"}'
tag="$(resolve_release_tag 2>/dev/null)"
report "m14-mirror-first-discovery" "v1.8.123" "$tag"
report "m14-no-github-api" 0 "$(grep -c 'api.github.com' "$FETCH_LOG" | tr -d ' ')"

# M16 — a rerun with GitHub down never downgrades: an advertisement older
# than the installed binary is refused, while repair of the same release and
# an upgrade still resolve (#1737 freeze audit SEC MEDIUM-1).
reset_mocks
MOCK_GITHUB_DOWN=1
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.123"}'
write_installed_version "1.8.124"
rc=0
( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
report "m16-advertised-downgrade-refused" 3 "$rc"
reset_mocks
MOCK_GITHUB_DOWN=1
RELEASE_MIRROR_FIRST=1
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.123"}'
write_installed_version "1.8.124"
tag="$(resolve_release_tag 2>/dev/null)" || tag=""
report "m16-mirror-first-downgrade-refused" "" "$tag"
reset_mocks
MOCK_GITHUB_DOWN=1
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.123"}'
write_installed_version "1.8.123"
tag="$(resolve_release_tag 2>/dev/null)"
report "m16-same-release-repair" "v1.8.123" "$tag"
write_installed_version "1.8.100"
tag="$(resolve_release_tag 2>/dev/null)"
report "m16-upgrade-allowed" "v1.8.123" "$tag"
rm -f "$BINARY_PATH"

# M15 — MACPROVIDER_RELEASE_MIRROR accepts only 0/1 and only for the
# mirrored repository.
reset_mocks
RELEASE_MIRROR_FIRST=yes
rc=0
( validate_release_mirror_mode ) >/dev/null 2>&1 || rc=$?
report "m15-invalid-mode" 7 "$rc"
reset_mocks
RELEASE_MIRROR_FIRST=1
GITHUB_REPO="someone/fork"
rc=0
( validate_release_mirror_mode ) >/dev/null 2>&1 || rc=$?
report "m15-fork-mirror-first-refused" 7 "$rc"

################################################################
# Issue #2036 — unpinned discovery resolves the coordinator-advertised release
# without api.github.com (60 anonymous requests per hour per source IP, shared
# by every Mac behind one NAT). The GitHub Releases API is only the fallback,
# is never retried, and a spent budget is reported as deferred until reset.
################################################################

# R1 — default discovery with GitHub reachable takes the coordinator-advertised
# release and never touches the GitHub API; the whole signed chain still runs.
reset_mocks
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.123"}'
MOCK_CHECKSUMS="goodhash macprovider-cli-v1.8.123-darwin-arm64.pkg"
run_release_chain
report "r1-advertised-release-installed" \
  "https://github.com/MalibuAI/malibu-apple/releases/download/v1.8.123/macprovider-cli-v1.8.123-darwin-arm64.pkg" \
  "$(cat "$DOWNLOAD_LOG")"
report "r1-no-github-api" 0 "$(grep -c 'api.github.com' "$FETCH_LOG" | tr -d ' ')"
report "r1-signature-checked" 1 "$(grep -c 'signature checked' "$LOG_FILE" | tr -d ' ')"
report "r1-validation-chain-called" 1 "$VALIDATE_CALLED"

# R2 — a bad checksums.txt.sig on the advertised release fails closed: no
# GitHub fallback picks another tag and no release asset is downloaded.
reset_mocks
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.123"}'
MOCK_CHECKSUMS="goodhash macprovider-cli-v1.8.123-darwin-arm64.pkg"
MOCK_SIGNATURE_FAIL=1
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "r2-bad-signature-fails-closed" 4 "$rc"
report "r2-no-asset-after-bad-signature" "" "$(cat "$DOWNLOAD_LOG")"
report "r2-no-github-api" 0 "$(grep -c 'api.github.com' "$FETCH_LOG" | tr -d ' ')"

# R3 — coordinator unreachable: discovery falls back to the GitHub Releases API.
reset_mocks
coordinator_base="https://coordinator.malibu.tech"
MOCK_COORDINATOR_DOWN=1
tag="$(resolve_release_tag 2>/dev/null)"
report "r3-coordinator-down-github-fallback" "v1.7.11" "$tag"
report "r3-github-api-used-once" 1 "$(grep -c 'api.github.com' "$FETCH_LOG" | tr -d ' ')"

# R4 — coordinator advertises nothing: same GitHub fallback.
reset_mocks
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"status":"ok"}'
tag="$(resolve_release_tag 2>/dev/null)"
report "r4-no-advertisement-github-fallback" "v1.7.11" "$tag"

# R5 — GitHub fallback rate-limited (403, x-ratelimit-remaining: 0): one API
# request, no retry, and the failure says when discovery can resume.
reset_mocks
coordinator_base="https://coordinator.malibu.tech"
MOCK_COORDINATOR_DOWN=1
MOCK_GITHUB_API_STATUS=403
rc=0
( resolve_release_tag ) >/dev/null 2>&1 || rc=$?
report "r5-rate-limited-fails" 3 "$rc"
report "r5-single-api-request" 1 "$(grep -c 'api.github.com' "$FETCH_LOG" | tr -d ' ')"
report "r5-deferred-until-reset" 1 \
  "$(grep -c 'release discovery deferred until 2026-09-21T14:13:20Z' "$LOG_FILE" | tr -d ' ')"

# R6 — 429 with the budget spent is the same rate limit.
reset_mocks
MOCK_GITHUB_API_STATUS=429
rc=0
( latest_release_tag ) >/dev/null 2>&1 || rc=$?
report "r6-429-rate-limited-fails" 3 "$rc"
report "r6-429-deferred" 1 "$(grep -c 'deferred until' "$LOG_FILE" | tr -d ' ')"

# R7 — a 403 that is not the rate limit (budget left) keeps the plain error.
reset_mocks
MOCK_GITHUB_API_STATUS=403
MOCK_GITHUB_API_REMAINING=59
rc=0
( latest_release_tag ) >/dev/null 2>&1 || rc=$?
report "r7-plain-403-fails" 3 "$rc"
report "r7-plain-403-not-deferred" 0 "$(grep -c 'deferred until' "$LOG_FILE" | tr -d ' ')"
report "r7-plain-403-message" 1 "$(grep -c 'failed to query GitHub Releases API' "$LOG_FILE" | tr -d ' ')"

# R8 — a fork never uses the coordinator advertisement or the mirror.
reset_mocks
GITHUB_REPO="someone/fork"
coordinator_base="https://coordinator.malibu.tech"
MOCK_HEALTH_JSON='{"recommended_binary_version":"1.8.123"}'
tag="$(resolve_release_tag 2>/dev/null)"
report "r8-fork-github-only" "v1.7.11" "$tag"
report "r8-fork-no-coordinator-or-mirror" 0 \
  "$(grep -cE 'coordinator.malibu.tech|download.malibu.tech' "$FETCH_LOG" | tr -d ' ')"

################################################################
# Case S — #2036 streaming size caps on every release download.
################################################################
# S1 — the shipped caps bound the largest current asset (a ~45 MB DMG) with
# margin and keep the signed metadata small.
report "s1-asset-cap" 268435456 "$INSTALLER_ASSET_MAX_BYTES"
report "s1-metadata-cap" 1048576 "$INSTALLER_METADATA_MAX_BYTES"

# S2 — GitHub streams an oversized package with no Content-Length. The write is
# cut off at the cap while it streams, the partial file is deleted, and the
# byte-identical mirror serves the package instead.
reset_mocks
RELEASE_ASSET_MAX_BYTES=65536
MOCK_OVERSIZE_URL='https://github.com/*.pkg'
MOCK_OVERSIZE_BYTES=4194304
MACPROVIDER_VERSION="v1.7.11"
run_release_chain >/dev/null 2>&1
read -r _ s2_rc s2_bytes < "$STREAM_LOG"
report "s2-stream-cut-at-cap" 65536 "$s2_bytes"
report "s2-writer-stopped" 1 "$([ "$s2_rc" -ne 0 ] && echo 1 || echo 0)"
report "s2-cap-logged" 1 "$(grep -c 'exceeded the 65536-byte cap' "$LOG_FILE" | tr -d ' ')"
report "s2-mirror-served" "pkg" "$(cat "$asset_path")"
report "s2-mirror-url" \
  "https://download.malibu.tech/releases/v1.7.11/macprovider-cli-v1.7.11-darwin-arm64.pkg" \
  "$(cat "$DOWNLOAD_LOG")"
rm -rf "$TMPDIR_PATH"

# S3 — every host oversized: the download fails and no partial file remains.
reset_mocks
RELEASE_ASSET_MAX_BYTES=65536
MOCK_OVERSIZE_URL='*.pkg'
MOCK_OVERSIZE_BYTES=4194304
tag="v1.7.11"
rc=0
fetch_release_asset macprovider-cli-v1.7.11-darwin-arm64.pkg "$workdir/s3.pkg" >/dev/null 2>&1 || rc=$?
report "s3-all-oversized-fails" 1 "$rc"
report "s3-no-partial-file" 0 "$([ -e "$workdir/s3.pkg" ] && echo 1 || echo 0)"
report "s3-both-hosts-cut" 2 "$(awk '$3 == 65536' "$STREAM_LOG" | wc -l | tr -d ' ')"

# S4 — checksums.txt gets the small metadata cap, not the asset cap.
reset_mocks
RELEASE_METADATA_MAX_BYTES=4096
MOCK_OVERSIZE_URL='*/checksums.txt'
MOCK_OVERSIZE_BYTES=65536
MACPROVIDER_VERSION="v1.7.11"
rc=0
( run_release_chain ) >/dev/null 2>&1 || rc=$?
report "s4-oversized-checksums-fails" 3 "$rc"
report "s4-checksums-cut-at-metadata-cap" "4096 4096" "$(awk '{print $3}' "$STREAM_LOG" | tr '\n' ' ' | sed 's/ $//')"
report "s4-no-asset-download" "" "$(cat "$DOWNLOAD_LOG")"

# S5 — a body exactly at the cap is accepted.
reset_mocks
RELEASE_ASSET_MAX_BYTES=65536
MOCK_OVERSIZE_URL='https://github.com/*.pkg'
MOCK_OVERSIZE_BYTES=65536
tag="v1.7.11"
rc=0
fetch_release_asset macprovider-cli-v1.7.11-darwin-arm64.pkg "$workdir/s5.pkg" >/dev/null 2>&1 || rc=$?
report "s5-at-cap-accepted" 0 "$rc"
report "s5-at-cap-bytes" 65536 "$(wc -c < "$workdir/s5.pkg" | tr -d ' ')"

# S6 — real curl refuses a declared oversize (file:// knows its length)
# before writing, and leaves no file.
reset_mocks
head -c 8192 /dev/zero > "$workdir/s6-source"
rc=0
( unset -f curl; capped_download 4096 "$workdir/s6.out" -fsS "file://$workdir/s6-source" ) >/dev/null 2>&1 || rc=$?
report "s6-real-curl-refuses" 1 "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
report "s6-real-curl-no-file" 0 "$([ -e "$workdir/s6.out" ] && echo 1 || echo 0)"
rc=0
( unset -f curl; capped_download 8192 "$workdir/s6.ok" -fsS "file://$workdir/s6-source" ) >/dev/null 2>&1 || rc=$?
report "s6-real-curl-within-cap" "0 8192" "$rc $(wc -c < "$workdir/s6.ok" | tr -d ' ')"

# S7 — a GitHub Releases API page that streams past the discovery cap is cut
# off while it streams and fails discovery; no body file is left behind.
reset_mocks
GITHUB_REPO="someone/fork"
RELEASE_DISCOVERY_MAX_BYTES=4096
MOCK_OVERSIZE_URL='https://api.github.com/*'
MOCK_OVERSIZE_BYTES=1048576
rc=0
( TMPDIR="$workdir/s7-tmp"; mkdir -p "$TMPDIR"; latest_release_tag; ) >/dev/null 2>&1 || rc=$?
report "s7-oversized-api-page-fails" 3 "$rc"
report "s7-api-page-cut-at-cap" 4096 "$(awk '{print $3}' "$STREAM_LOG")"
report "s7-no-body-file" "" "$(ls -A "$workdir/s7-tmp")"
RELEASE_DISCOVERY_MAX_BYTES="$(sed -n 's/^RELEASE_DISCOVERY_MAX_BYTES=\([0-9][0-9]*\)$/\1/p' "$INSTALL_SH")"

# S8 — an oversized coordinator /healthz is no advertisement (64 KiB cap):
# discovery falls back to the GitHub Releases API.
reset_mocks
coordinator_base="https://coordinator.malibu.tech"
MOCK_OVERSIZE_URL='https://coordinator.malibu.tech/healthz'
MOCK_OVERSIZE_BYTES=1048576
tag="$(resolve_release_tag 2>/dev/null)"
report "s8-oversized-healthz-falls-back" "v1.7.11" "$tag"
report "s8-healthz-cut-at-cap" 65536 "$(awk '{print $3}' "$STREAM_LOG")"

# S9 — an oversized emergency-rollback advertisement is no advertisement.
reset_mocks
MOCK_OVERSIZE_URL='https://coordinator.example/healthz'
MOCK_OVERSIZE_BYTES=1048576
rc=0
( verify_emergency_coordinator_advertisement https://coordinator.example v1.8.30 ) >/dev/null 2>&1 || rc=$?
report "s9-oversized-emergency-advertisement-fails" 7 "$rc"
report "s9-emergency-healthz-cut-at-cap" 65536 "$(awk '{print $3}' "$STREAM_LOG")"

# S10 — a GitHub download redirected to its asset CDN is followed; the CDN
# bytes are what lands.
reset_mocks
MOCK_REDIRECT_FROM='https://github.com/*.pkg'
MOCK_REDIRECT_TO='https://objects.githubusercontent.com/assets/macprovider-cli-v1.7.11-darwin-arm64.pkg'
tag="v1.7.11"
rc=0
fetch_release_asset macprovider-cli-v1.7.11-darwin-arm64.pkg "$workdir/s10.pkg" >/dev/null 2>&1 || rc=$?
report "s10-cdn-redirect-followed" "0 pkg" "$rc $(cat "$workdir/s10.pkg" 2>/dev/null)"
report "s10-cdn-fetched" 1 "$(grep -c '^https://objects.githubusercontent.com/assets/' "$FETCH_LOG" | tr -d ' ')"

# S11 — a redirect to any other host (or off HTTPS) is refused before it is
# requested; the byte-identical mirror serves the asset instead.
for target in 'https://internal.example/x.pkg' 'http://objects.githubusercontent.com/x.pkg' 'https://user@github.com.evil.example/x.pkg'; do
  reset_mocks
  MOCK_REDIRECT_FROM='https://github.com/*.pkg'
  MOCK_REDIRECT_TO="$target"
  tag="v1.7.11"
  rc=0
  fetch_release_asset macprovider-cli-v1.7.11-darwin-arm64.pkg "$workdir/s11.pkg" >/dev/null 2>&1 || rc=$?
  report "s11-redirect-refused-${target%%/x.pkg}" "0 pkg 0" \
    "$rc $(cat "$workdir/s11.pkg" 2>/dev/null) $(grep -cF "$target" "$FETCH_LOG" | tr -d ' ')"
  report "s11-mirror-served-${target%%/x.pkg}" 1 "$(grep -c '^https://download.malibu.tech/releases/v1.7.11/' "$FETCH_LOG" | tr -d ' ')"
done

# S12 — the redirect host policy itself.
for case in \
  "1 https://github.com/a https://objects.githubusercontent.com/b" \
  "1 https://github.com/a https://download.malibu.tech/releases/b" \
  "1 https://coordinator.example/healthz https://coordinator.example/healthz/" \
  "0 https://github.com/a https://githubusercontent.com.evil.example/b" \
  "0 https://github.com/a http://github.com/b" \
  "0 https://github.com/a https://169.254.169.254/latest"; do
  set -- $case
  got=0
  release_redirect_allowed "$2" "$3" && got=1
  report "s12-policy-$3" "$1" "$got"
done

# S13 — a fork never follows a redirect into the Malibu mirror.
reset_mocks
GITHUB_REPO="someone/fork"
got=0
release_redirect_allowed https://github.com/someone/fork/a https://download.malibu.tech/releases/b && got=1
report "s13-fork-no-mirror-redirect" 0 "$got"
GITHUB_REPO="MalibuAI/malibu-apple"

################################################################
# Case T — #2734 signed release discovery fallback when both
# coordinator /healthz and GitHub Releases API fail/rate-limit.
################################################################
make_signed_discovery_head() {
  local out_dir="$1" repo="$2" tag="$3" key_priv="$4" age_days="${5:-0}"
  mkdir -p "$out_dir"
  python3 - "$out_dir/macprovider-release-discovery.json" "$out_dir/signed.json" "$repo" "$tag" "$age_days" <<'PY'
import datetime as dt, json, pathlib, sys
head_path, signed_path, repo, tag, age_days = sys.argv[1:6]
now = dt.datetime.now(dt.timezone.utc).replace(microsecond=0)
issued = now - dt.timedelta(days=int(age_days))
expires = issued + dt.timedelta(days=7)
fmt = lambda t: t.strftime("%Y-%m-%dT%H:%M:%SZ")
signed = {
    "expires_at": fmt(expires),
    "issued_at": fmt(issued),
    "release_sequence": 123456789,
    "schema_version": "macprovider.release-discovery.v1",
    "signed_policy_minimum": None,
    "signed_policy_revoked": [],
    "target_artifact_index_sha256": "a" * 64,
    "target_compatibility_set_id": f"{repo}:{tag}@{'b' * 40}",
}
envelope = {
    "schema_version": "macprovider.release-discovery-envelope.v1",
    "signed": signed,
}
canonical = lambda v: (json.dumps(v, sort_keys=True, separators=(",", ":")) + "\n").encode("utf-8")
pathlib.Path(head_path).write_bytes(canonical(envelope))
pathlib.Path(signed_path).write_bytes(canonical(signed))
PY
  openssl dgst -sha256 -sign "$key_priv" \
    -out "$out_dir/macprovider-release-discovery.json.sig" "$out_dir/signed.json"
}

t_key_dir="$workdir/t-keys"
mkdir -p "$t_key_dir"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$t_key_dir/priv.pem" >/dev/null 2>&1
openssl pkey -in "$t_key_dir/priv.pem" -pubout -out "$t_key_dir/pub.pem" >/dev/null 2>&1
T_PUB_PEM="$(cat "$t_key_dir/pub.pem")"
make_signed_discovery_head "$workdir/t-valid" "MalibuAI/malibu-apple" "v1.8.330" "$t_key_dir/priv.pem"

# T1 — coordinator down + GitHub API rate-limited (403) -> falls back to
# GitHub /releases/latest/download/macprovider-release-discovery.json + .sig.
reset_mocks
coordinator_base="https://coordinator.malibu.tech"
MOCK_COORDINATOR_DOWN=1
MOCK_GITHUB_API_STATUS=403
MOCK_DISCOVERY_HEAD_FILE="$workdir/t-valid/macprovider-release-discovery.json"
MOCK_DISCOVERY_SIG_FILE="$workdir/t-valid/macprovider-release-discovery.json.sig"
MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$T_PUB_PEM"
tag="$(discover_latest_release_tag 2>/dev/null)"
report "t1-rate-limited-signed-discovery-github" "v1.8.330" "$tag"
report "t1-fetched-github-latest-download" 1 \
  "$(grep -c '^https://github.com/MalibuAI/malibu-apple/releases/latest/download/macprovider-release-discovery.json$' "$FETCH_LOG" | tr -d ' ')"

# T2 — coordinator down + GitHub unreachable -> falls back to top-level signed
# discovery head on the mirror (no unsigned latest.json per-tag indirection).
reset_mocks
coordinator_base="https://coordinator.malibu.tech"
MOCK_COORDINATOR_DOWN=1
MOCK_GITHUB_DOWN=1
MOCK_DISCOVERY_HEAD_FILE="$workdir/t-valid/macprovider-release-discovery.json"
MOCK_DISCOVERY_SIG_FILE="$workdir/t-valid/macprovider-release-discovery.json.sig"
MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$T_PUB_PEM"
tag="$(discover_latest_release_tag 2>/dev/null)"
report "t2-mirror-only-signed-discovery" "v1.8.330" "$tag"
report "t2-fetched-mirror-discovery" 1 \
  "$(grep -c '^https://download.malibu.tech/releases/macprovider-release-discovery.json$' "$FETCH_LOG" | tr -d ' ')"

# T3 — tampered discovery head fails P-256 signature verification (fail-closed).
reset_mocks
cp -R "$workdir/t-valid" "$workdir/t-tampered"
sed 's/v1\.8\.330/v1.8.331/' "$workdir/t-valid/macprovider-release-discovery.json" \
  > "$workdir/t-tampered/macprovider-release-discovery.json"
coordinator_base="https://coordinator.malibu.tech"
MOCK_COORDINATOR_DOWN=1
MOCK_GITHUB_API_STATUS=403
MOCK_DISCOVERY_HEAD_FILE="$workdir/t-tampered/macprovider-release-discovery.json"
MOCK_DISCOVERY_SIG_FILE="$workdir/t-tampered/macprovider-release-discovery.json.sig"
MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$T_PUB_PEM"
rc=0
( discover_latest_release_tag ) >/dev/null 2>&1 || rc=$?
report "t3-tampered-discovery-fails-closed" 3 "$rc"
report "t3-sig-failure-logged" 1 \
  "$(grep -q 'P-256 signature verification failed' "$LOG_FILE" && echo 1 || echo 0)"

# T4 — signed discovery head bound to another repo is rejected (fail-closed).
make_signed_discovery_head "$workdir/t-wrong-repo" "evil/fork" "v1.8.330" "$t_key_dir/priv.pem"
reset_mocks
coordinator_base="https://coordinator.malibu.tech"
MOCK_COORDINATOR_DOWN=1
MOCK_GITHUB_API_STATUS=403
MOCK_DISCOVERY_HEAD_FILE="$workdir/t-wrong-repo/macprovider-release-discovery.json"
MOCK_DISCOVERY_SIG_FILE="$workdir/t-wrong-repo/macprovider-release-discovery.json.sig"
MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$T_PUB_PEM"
rc=0
( discover_latest_release_tag ) >/dev/null 2>&1 || rc=$?
report "t4-wrong-repo-discovery-fails-closed" 3 "$rc"

# T5 — signed discovery head older than installed CLI refuses downgrade.
reset_mocks
cat > "$BINARY_PATH" <<'SH'
#!/usr/bin/env bash
printf '1.8.340\n'
SH
chmod +x "$BINARY_PATH"
coordinator_base="https://coordinator.malibu.tech"
MOCK_COORDINATOR_DOWN=1
MOCK_GITHUB_API_STATUS=403
MOCK_DISCOVERY_HEAD_FILE="$workdir/t-valid/macprovider-release-discovery.json"
MOCK_DISCOVERY_SIG_FILE="$workdir/t-valid/macprovider-release-discovery.json.sig"
MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$T_PUB_PEM"
rc=0
( discover_latest_release_tag ) >/dev/null 2>&1 || rc=$?
rm -f "$BINARY_PATH"
report "t5-downgrade-discovery-refused" 3 "$rc"
report "t5-downgrade-logged" 1 \
  "$(grep -q 'would downgrade installed v1.8.340' "$LOG_FILE" && echo 1 || echo 0)"

# T6 — expired signed discovery head fails closed.
make_signed_discovery_head "$workdir/t-expired" "MalibuAI/malibu-apple" "v1.8.330" "$t_key_dir/priv.pem" 10
reset_mocks
coordinator_base="https://coordinator.malibu.tech"
MOCK_COORDINATOR_DOWN=1
MOCK_GITHUB_API_STATUS=403
MOCK_DISCOVERY_HEAD_FILE="$workdir/t-expired/macprovider-release-discovery.json"
MOCK_DISCOVERY_SIG_FILE="$workdir/t-expired/macprovider-release-discovery.json.sig"
MACPROVIDER_CHECKSUM_PUBLIC_KEY_PEM="$T_PUB_PEM"
rc=0
( discover_latest_release_tag ) >/dev/null 2>&1 || rc=$?
report "t6-expired-discovery-fails-closed" 3 "$rc"

if [ "$fail" -ne 0 ]; then
  printf '[install-version-pin-test] %d failed, %d passed\n' "$fail" "$pass" >&2
  exit 1
fi

printf '[install-version-pin-test] all %d checks passed\n' "$pass"
