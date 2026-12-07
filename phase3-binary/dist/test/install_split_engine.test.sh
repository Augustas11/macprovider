#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
INSTALL_SH="$REPO_ROOT/phase3-binary/dist/install.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

extract_function() {
  local name="$1"
  python3 - "$INSTALL_SH" "$name" <<'PY'
import pathlib, re, sys
src = pathlib.Path(sys.argv[1]).read_text()
name = sys.argv[2]
m = re.search(rf"(?m)^{re.escape(name)}\(\) \{{\n", src)
if not m:
    raise SystemExit(f"function not found: {name}")
lines = src[m.start():].splitlines(True)
out = []
in_heredoc = None
for line in lines:
    out.append(line)
    if in_heredoc:
        if line.strip() == in_heredoc:
            in_heredoc = None
        continue
    hm = re.search(r"<<-?\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?", line)
    if hm:
        in_heredoc = hm.group(1)
        continue
    if len(out) > 1 and line == "}\n":
        break
sys.stdout.write("".join(out))
PY
}

# 1. Verify structural / transaction / recovery contracts in install.sh for split-engine.
python3 - "$INSTALL_SH" <<'PY'
import pathlib, sys

source = pathlib.Path(sys.argv[1]).read_text()

for needle in [
    'ENGINE_LABEL="live.malibu.engine"',
    'SPLIT_ENGINE="$MACPROVIDER_SPLIT_ENGINE"',
    'elif [ "${HEADLESS:-0}" = "1" ]; then',
    'SPLIT_ENGINE=1',
    'INSTALL_TX_HAD_ENGINE_PLIST',
    'INSTALL_TX_ENGINE_WAS_ACTIVE',
    'INSTALL_TX_ENGINE_WAS_DISABLED',
    'REC_ENGINE_LABEL',
    'REC_ENGINE_PLIST_PATH',
    'REC_HAD_ENGINE_PLIST',
    'REC_ENGINE_WAS_ACTIVE',
    'REC_ENGINE_WAS_DISABLED',
    'MACPROVIDER_SPLIT_ENGINE=1 is not supported with MACPROVIDER_HEADLESS=1',
    'write_install_tx_marker "$INSTALL_TX_BACKUP/engine-service-created"',
]:
    if needle not in source:
        raise SystemExit(f"missing required split-engine contract needle in install.sh: {needle}")

tx = source[source.index("begin_install_transaction() {"):source.index("mark_install_cutover_started() {")]
if 'release_dangling_launchd_registration' not in tx or '"$ENGINE_LABEL" "$ENGINE_PLIST_PATH"' not in tx:
    raise SystemExit("begin_install_transaction must release dangling engine launchd registrations")
if 'INSTALL_TX_HAD_ENGINE_PLIST=1' not in tx or 'stage_install_tx_plist' not in tx:
    raise SystemExit("begin_install_transaction must stage and validate engine launchd plist before reclaim")

reclaim = source[source.index("reclaim_launchd_service() {"):source.index("reclaim_legacy_launchd_service() {")]
if '"$ENGINE_LABEL")' not in reclaim or 'expected_program="$INSTALL_DIR/malibu-engine"' not in reclaim:
    raise SystemExit("reclaim_launchd_service missing expected_program validation for ENGINE_LABEL")

launchd_install = source[source.index("install_plist() {"):source.index("render_engine_plist() {")]
idx_marker = launchd_install.index('engine-service-created')
idx_bootstrap_engine = launchd_install.index('launchctl_service bootstrap "$LAUNCHD_DOMAIN" "$ENGINE_PLIST_BOOTSTRAP_PATH"')
idx_bootstrap_provider = launchd_install.index('launchctl_service bootstrap "$LAUNCHD_DOMAIN" "$PLIST_BOOTSTRAP_PATH"')
if not (idx_marker < idx_bootstrap_engine < idx_bootstrap_provider):
    raise SystemExit("install_plist must record engine-service-created and bootstrap engine before provider")
if 'rm -f "$ENGINE_PLIST_PATH"' not in launchd_install:
    raise SystemExit("install_plist must clean up ENGINE_PLIST_PATH when SPLIT_ENGINE=0")
if launchd_install.index('MACPROVIDER_SPLIT_ENGINE=1 is not supported with MACPROVIDER_HEADLESS=1') > launchd_install.index('reclaim_launchd_service'):
    raise SystemExit("install_plist must reject HEADLESS=1 + SPLIT_ENGINE=1 before reclaiming launchd jobs")

manifest_fn = source[source.index("write_install_manifest() {"):source.index("start_manual_service() {")]
if '"live.malibu.engine"' not in manifest_fn or '"$ENGINE_PLIST_PATH"' not in manifest_fn:
    raise SystemExit("write_install_manifest must record live.malibu.engine and ENGINE_PLIST_PATH when SPLIT_ENGINE=1")

backup_fn = source[source.index("def validate_release_backup("):source.index("def validate_active_marker(")]
if '"malibu-engine"' not in backup_fn:
    raise SystemExit("validate_release_backup must permit malibu-engine")
PY

# 2. Extract and run real installer functions for SPLIT_ENGINE=1 install and SPLIT_ENGINE=0 repair cleanup.
for fn in \
  xml_escape \
  json_escape \
  render_plist \
  render_engine_plist \
  reclaim_launchd_service \
  install_plist \
  install_binary \
  write_install_manifest \
  validate_staged_engine_manifest_parity; do
  extract_function "$fn" >> "$TMP/helpers.sh"
done

export HOME="$TMP/home"
export LOG_DIR="$HOME/Library/Logs/macprovider"
export INSTALL_DIR="$TMP/install"
export CONFIG_DIR="$HOME/.config/macprovider"
export CONFIG_PATH="$CONFIG_DIR/config.yaml"
export BINARY_PATH="$TMP/legacy/macprovider-cli"
export PLIST_PATH="$HOME/Library/LaunchAgents/live.malibu.provider.plist"
export PLIST_BOOTSTRAP_PATH="$PLIST_PATH"
export ENGINE_PLIST_PATH="$HOME/Library/LaunchAgents/live.malibu.engine.plist"
export ENGINE_PLIST_BOOTSTRAP_PATH="$ENGINE_PLIST_PATH"
export LEGACY_PROVIDER_LABEL="com.macprovider.provider"
export LEGACY_PLIST_BOOTSTRAP_PATH="$HOME/Library/LaunchAgents/$LEGACY_PROVIDER_LABEL.plist"
export WATCHDOG_LABEL="live.malibu.provider-watchdog"
export WATCHDOG_DIR="$HOME/.local/share/macprovider-watchdog"
export WATCHDOG_PATH="$WATCHDOG_DIR/macprovider-health-monitor"
export WATCHDOG_BOOTSTRAP_PATH="$WATCHDOG_PATH"
export WATCHDOG_PLIST_BOOTSTRAP_PATH="$HOME/Library/LaunchAgents/$WATCHDOG_LABEL.plist"
export PROVIDER_LABEL="live.malibu.provider"
export ENGINE_LABEL="live.malibu.engine"
export PORT=18080
export HEADLESS=0
export HEADLESS_USER=""
export DRY_RUN=0
export NO_LAUNCHD=0
export LAUNCHD_DOMAIN="gui/$UID"
export INSTALL_TX_ACTIVE=1
export INSTALL_TX_BACKUP="$TMP/backup"
export INSTALL_TX_HAD_PLIST=0
export INSTALL_TX_HAD_ENGINE_PLIST=0
export INSTALL_TX_HAD_WATCHDOG_PLIST=0
export SPLIT_ENGINE=1
export MACPROVIDER_SKIP_ENGINE_SOCKET_WAIT=1
export LAUNCHD_INSTALLED=1
export WATCHDOG_INSTALLED=1
export WATCHDOG_PLIST_PATH="$HOME/Library/LaunchAgents/$WATCHDOG_LABEL.plist"
export MANIFEST_DIR="$HOME/.local/share/macprovider"
export MANIFEST_PATH="$MANIFEST_DIR/install-manifest.json"

mkdir -p "$HOME/Library/LaunchAgents" "$CONFIG_DIR" "$INSTALL_DIR" "$INSTALL_TX_BACKUP" "$TMP/state"
printf '#!/bin/sh\nexit 0\n' > "$INSTALL_DIR/macprovider-cli"
printf '#!/bin/sh\nexit 0\n' > "$INSTALL_DIR/malibu-engine"
chmod 755 "$INSTALL_DIR/macprovider-cli" "$INSTALL_DIR/malibu-engine"
touch "$CONFIG_PATH"

OPS_LOG="$TMP/state/ops.log"
: > "$OPS_LOG"

cat > "$TMP/harness.sh" <<'SH'
log() { printf '%s\n' "$*"; }
die() { local rc="$1"; shift; printf 'DIE(%s): %s\n' "$rc" "$*" >&2; exit "$rc"; }
run() { "$@"; }
plutil() {
  if [ "${1:-}" = "-lint" ] && [ -n "${2:-}" ]; then
    python3 -c 'import plistlib, sys; plistlib.load(open(sys.argv[1], "rb"))' "$2"
    return $?
  fi
  return 0
}
assert_install_lock_ownership() { return 0; }
headless_acceptance_repair_mode() { return 1; }
write_atomic_install_file() { cat > "$1"; }
write_install_tx_marker() { : > "$1"; }
reclaim_legacy_launchd_service() { return 0; }
publish_launchd_plist() {
  printf 'publish %s %s %s %s\n' "$1" "$2" "$3" "$4" >> "$OPS_LOG"
  return 0
}
launchctl_service() {
  local sub="$1"
  shift
  printf 'launchctl %s %s\n' "$sub" "$*" >> "$OPS_LOG"
  case "$sub" in
    print)
      local target="$1"
      if [ "$target" = "$LAUNCHD_DOMAIN/$ENGINE_LABEL" ] && [ -f "$TMP/state/engine_loaded" ]; then
        printf '\tprogram = %s/malibu-engine\n\tpath = %s\n' "$INSTALL_DIR" "$ENGINE_PLIST_PATH"
        return 0
      fi
      return 113
      ;;
    bootstrap)
      if [ "$2" = "$ENGINE_PLIST_BOOTSTRAP_PATH" ]; then
        [ -f "$INSTALL_TX_BACKUP/engine-service-created" ] || return 99
        touch "$TMP/state/engine_loaded"
      fi
      return 0
      ;;
    bootout)
      if [ "$1" = "$LAUNCHD_DOMAIN/$ENGINE_LABEL" ]; then
        rm -f "$TMP/state/engine_loaded"
      fi
      return 0
      ;;
    *)
      return 0
      ;;
  esac
}
SH

# shellcheck source=/dev/null
source "$TMP/harness.sh"
# shellcheck source=/dev/null
source "$TMP/helpers.sh"

# Case A: SPLIT_ENGINE=1 writes engine-service-created before bootstrapping engine, then provider.
install_plist "mlx-community/Test" "prov-1" "https://coordinator.test"
[ -f "$INSTALL_TX_BACKUP/engine-service-created" ] || { echo "missing engine-service-created marker" >&2; exit 1; }
[ -f "$ENGINE_PLIST_PATH" ] || { echo "missing rendered engine plist" >&2; exit 1; }
[ -f "$PLIST_PATH" ] || { echo "missing rendered provider plist" >&2; exit 1; }
grep -F '<string>--attach-engine</string>' "$PLIST_PATH" >/dev/null || { echo "provider plist missing --attach-engine" >&2; exit 1; }
grep -F "$INSTALL_DIR/malibu-engine" "$ENGINE_PLIST_PATH" >/dev/null || { echo "engine plist missing malibu-engine path" >&2; exit 1; }
[ -f "$TMP/state/engine_loaded" ] || { echo "engine service was not bootstrapped" >&2; exit 1; }

# Verify HEADLESS=1 + SPLIT_ENGINE=1 fails closed without any launchd mutations.
: > "$OPS_LOG"
set +e
(
  SPLIT_ENGINE=1
  HEADLESS=1
  install_plist "mlx-community/Test" "prov-1" "https://coordinator.test"
) >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 7 ] || { echo "expected exit code 7 for HEADLESS=1 + SPLIT_ENGINE=1, got $rc" >&2; exit 1; }
[ ! -s "$OPS_LOG" ] || { echo "HEADLESS=1 + SPLIT_ENGINE=1 ran launchctl/publish before failing" >&2; exit 1; }

# Case C: write_install_manifest includes live.malibu.engine and ENGINE_PLIST_PATH when SPLIT_ENGINE=1.
write_install_manifest "1.8.320"
python3 - "$MANIFEST_PATH" "$ENGINE_PLIST_PATH" <<'PY'
import json, pathlib, sys
manifest = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert "live.malibu.engine" in manifest["launchd_labels"], manifest
assert sys.argv[2] in manifest["launchd_plists"], manifest
PY

# Case B: SPLIT_ENGINE=0 repair with loaded incumbent engine boots out live.malibu.engine and removes engine plist.
SPLIT_ENGINE=0
INSTALL_TX_HAD_ENGINE_PLIST=1
: > "$OPS_LOG"
install_plist "mlx-community/Test" "prov-1" "https://coordinator.test"
[ ! -f "$TMP/state/engine_loaded" ] || { echo "SPLIT_ENGINE=0 repair left live.malibu.engine loaded" >&2; exit 1; }
[ ! -e "$ENGINE_PLIST_PATH" ] || { echo "SPLIT_ENGINE=0 repair left engine.plist behind" >&2; exit 1; }
grep -F "launchctl bootout $LAUNCHD_DOMAIN/$ENGINE_LABEL" "$OPS_LOG" >/dev/null || {
  echo "SPLIT_ENGINE=0 repair did not boot out live.malibu.engine" >&2
  exit 1
}

# Case D: validate_staged_engine_manifest_parity rejects Stage A payload carrying malibu-engine or template,
# and install_plist fails if socket wait times out while engine stays loaded.
stage_a_bad="$TMP/stage-a-smuggled"
mkdir -p "$stage_a_bad/compatibility-set-local"
printf '{"signed":{"components":{"provider_cli":{"version":"1.8.320"}}}}\n' > "$stage_a_bad/compatibility-set.json"
printf '#!/bin/sh\n' > "$stage_a_bad/malibu-engine"
set +e
( validate_staged_engine_manifest_parity "$stage_a_bad" ) >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 5 ] || { echo "expected exit 5 on Stage A smuggled malibu-engine, got $rc" >&2; exit 1; }

rm -f "$stage_a_bad/malibu-engine"
printf '<plist/>' > "$stage_a_bad/compatibility-set-local/engine-launch-agent.plist.template"
set +e
( validate_staged_engine_manifest_parity "$stage_a_bad" ) >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 5 ] || { echo "expected exit 5 on Stage A smuggled engine template, got $rc" >&2; exit 1; }

# Engine socket timeout while launchd keeps engine loaded must die 5 rather than proceeding.
set +e
(
  SPLIT_ENGINE=1
  MACPROVIDER_SKIP_ENGINE_SOCKET_WAIT=0
  MACPROVIDER_ENGINE_SOCKET="$TMP/never-created.sock"
  MACPROVIDER_ENGINE_READY_TIMEOUT_S=1
  install_plist "mlx-community/Test" "prov-1" "https://coordinator.test"
) >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 5 ] || { echo "expected exit 5 when engine socket never opens within timeout, got $rc" >&2; exit 1; }

# Malformed compatibility-set.json must fail validate_staged_engine_manifest_parity when EMERGENCY_ROLLBACK=0.
malformed_stage="$TMP/stage-malformed"
mkdir -p "$malformed_stage"
printf '{}\n' > "$malformed_stage/compatibility-set.json"
set +e
( EMERGENCY_ROLLBACK=0 validate_staged_engine_manifest_parity "$malformed_stage" ) >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 5 ] || { echo "expected exit 5 on malformed non-emergency compatibility-set.json, got $rc" >&2; exit 1; }

# install_binary must refuse unplanned Stage B -> Stage A downgrade without overwriting macprovider-cli,
# and must refuse SPLIT_ENGINE=1 without malibu-engine before mutating macprovider-cli.
BIN_DIR="$TMP/bin"
mkdir -p "$BIN_DIR"
atomic_replace_provider_binary() { cp "$1" "$2" && chmod 755 "$2"; }
stage_a_payload="$TMP/stage-a-only"
mkdir -p "$stage_a_payload/compatibility-set-local"
printf '#!/bin/sh\necho new-cli\n' > "$stage_a_payload/macprovider-cli"
chmod 755 "$stage_a_payload/macprovider-cli"
printf 'new-mlx\n' > "$stage_a_payload/mlx.metallib"
printf '{"signed":{"components":{"provider_cli":{"version":"1.8.321"}}}}\n' > "$stage_a_payload/compatibility-set.json"
printf '#!/bin/sh\necho incumbent-cli\n' > "$INSTALL_DIR/macprovider-cli"
chmod 755 "$INSTALL_DIR/macprovider-cli"
: > "$ENGINE_PLIST_PATH"
set +e
(
  DRY_RUN=0
  SPLIT_ENGINE_EXPLICIT=0
  SPLIT_ENGINE=0
  EMERGENCY_ROLLBACK=0
  NO_LAUNCHD=1
  staging_dir="$stage_a_payload"
  install_binary
) >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 5 ] || { echo "expected exit 5 on unplanned Stage B -> Stage A downgrade, got $rc" >&2; exit 1; }
grep -F "incumbent-cli" "$INSTALL_DIR/macprovider-cli" >/dev/null || {
  echo "unplanned Stage B -> Stage A refusal mutated macprovider-cli" >&2
  exit 1
}

set +e
(
  DRY_RUN=0
  SPLIT_ENGINE_EXPLICIT=1
  SPLIT_ENGINE=1
  EMERGENCY_ROLLBACK=0
  NO_LAUNCHD=1
  staging_dir="$stage_a_payload"
  install_binary
) >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 5 ] || { echo "expected exit 5 when SPLIT_ENGINE=1 lacks malibu-engine, got $rc" >&2; exit 1; }
grep -F "incumbent-cli" "$INSTALL_DIR/macprovider-cli" >/dev/null || {
  echo "SPLIT_ENGINE=1 Stage A refusal mutated macprovider-cli before failing" >&2
  exit 1
}

# Empty MACPROVIDER_SPLIT_ENGINE="" must NOT count as explicit opt-out and must still refuse Stage B -> Stage A downgrade.
set +e
(
  MACPROVIDER_SPLIT_ENGINE=""
  SPLIT_ENGINE_EXPLICIT=0
  if [ -n "${MACPROVIDER_SPLIT_ENGINE:-}" ]; then
    SPLIT_ENGINE="$MACPROVIDER_SPLIT_ENGINE"
    SPLIT_ENGINE_EXPLICIT=1
  else
    SPLIT_ENGINE=1
  fi
  DRY_RUN=0
  EMERGENCY_ROLLBACK=0
  NO_LAUNCHD=1
  staging_dir="$stage_a_payload"
  install_binary
) >/dev/null 2>&1
rc=$?
set -e
[ "$rc" -eq 5 ] || { echo "expected exit 5 when MACPROVIDER_SPLIT_ENGINE='' on Stage B -> Stage A downgrade, got $rc" >&2; exit 1; }

# Fresh Stage A payload (no incumbent split-engine install) with default unset falls back to SPLIT_ENGINE=0 cleanly.
rm -f "$ENGINE_PLIST_PATH"
ALIAS_BINARY_PATH="${ALIAS_BINARY_PATH:-$BIN_DIR/malibu-cli}"
mkdir -p "$stage_a_payload/catalog-release" "$(dirname "$BINARY_PATH")"
record_lifecycle_state() { return 0; }
(
  DRY_RUN=0
  SPLIT_ENGINE_EXPLICIT=0
  SPLIT_ENGINE=1
  HEADLESS=0
  EMERGENCY_ROLLBACK=0
  NO_LAUNCHD=1
  staging_dir="$stage_a_payload"
  install_binary
  [ "$SPLIT_ENGINE" = "0" ] || { echo "expected fresh Stage A fallback SPLIT_ENGINE=0, got $SPLIT_ENGINE" >&2; exit 1; }
) >/dev/null

# Headless default (SPLIT_ENGINE_EXPLICIT=0, HEADLESS=1) resolves to SPLIT_ENGINE=0 even when malibu-engine is present.
stage_b_payload="$TMP/stage-b-default"
mkdir -p "$stage_b_payload/compatibility-set-local" "$stage_b_payload/catalog-release"
printf '#!/bin/sh\necho cli-b\n' > "$stage_b_payload/macprovider-cli"
printf '#!/bin/sh\necho eng-b\n' > "$stage_b_payload/malibu-engine"
chmod 755 "$stage_b_payload/macprovider-cli" "$stage_b_payload/malibu-engine"
printf 'new-mlx\n' > "$stage_b_payload/mlx.metallib"
printf '{"signed":{"components":{"provider_cli":{"version":"1.8.327"},"malibu_engine":{"version":"1.8.327"}}}}\n' > "$stage_b_payload/compatibility-set.json"
printf '<plist/>' > "$stage_b_payload/compatibility-set-local/engine-launch-agent.plist.template"
(
  DRY_RUN=0
  SPLIT_ENGINE_EXPLICIT=0
  SPLIT_ENGINE=0
  HEADLESS=1
  NO_LAUNCHD=1
  staging_dir="$stage_b_payload"
  install_binary
  [ "$SPLIT_ENGINE" = "0" ] || { echo "expected HEADLESS=1 default SPLIT_ENGINE=0, got $SPLIT_ENGINE" >&2; exit 1; }
) >/dev/null
(
  DRY_RUN=0
  SPLIT_ENGINE_EXPLICIT=0
  SPLIT_ENGINE=1
  HEADLESS=0
  NO_LAUNCHD=1
  staging_dir="$stage_b_payload"
  install_binary
  [ "$SPLIT_ENGINE" = "1" ] || { echo "expected non-headless Stage B default SPLIT_ENGINE=1, got $SPLIT_ENGINE" >&2; exit 1; }
) >/dev/null

# H-1: Stage A "no start" install (LAUNCHD_INSTALLED=0, WATCHDOG_INSTALLED=0) keeps launchd_plists populated for #1289 repair.
(
  SPLIT_ENGINE=0
  LAUNCHD_INSTALLED=0
  WATCHDOG_INSTALLED=0
  write_install_manifest "1.8.320"
  python3 - "$MANIFEST_PATH" "$PLIST_PATH" "$WATCHDOG_PLIST_PATH" "$ENGINE_PLIST_PATH" <<'PY'
import json, pathlib, sys
manifest = json.loads(pathlib.Path(sys.argv[1]).read_text())
assert manifest["launchd_labels"] == [], manifest
assert sys.argv[2] in manifest["launchd_plists"], manifest
assert sys.argv[3] in manifest["launchd_plists"], manifest
assert sys.argv[4] not in manifest["launchd_plists"], manifest
PY
)

echo "install_split_engine.test.sh PASS"
