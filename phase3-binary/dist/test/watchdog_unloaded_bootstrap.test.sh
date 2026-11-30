#!/usr/bin/env bash
# #2530: a provider LaunchAgent that launchd no longer has loaded (a failed
# bootstrap after an autotune stop) is bootstrapped by the watchdog once it has
# been unloaded past the threshold, unless the stop was intentional.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WATCHDOG="$REPO_ROOT/ops/macprovider-watchdog/watchdog.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

reset() {
  rm -rf "$TMP/bin" "$TMP/home" "$TMP/logs" "$TMP/launchctl.log" "$TMP/loaded"
  mkdir -p "$TMP/bin" "$TMP/home/.config/macprovider" "$TMP/home/Library/LaunchAgents" "$TMP/logs"
  printf 'provider_id: provider-test\nport: 18080\n' > "$TMP/home/.config/macprovider/config.yaml"
  printf '<plist/>\n' > "$TMP/home/Library/LaunchAgents/live.malibu.provider.plist"
  : > "$TMP/launchctl.log"
  cat > "$TMP/bin/launchctl" <<'EOF'
#!/usr/bin/env bash
echo "$*" >> "$WATCHDOG_TEST_LAUNCHCTL_LOG"
case "$1" in
  print-disabled)
    printf '%b' "${WATCHDOG_TEST_DISABLED_OUTPUT:-}"
    exit 0
    ;;
  print)
    [ -f "$WATCHDOG_TEST_LOADED_FLAG" ] && exit 0
    exit 113
    ;;
  bootstrap)
    status="${WATCHDOG_TEST_BOOTSTRAP_STATUS:-0}"
    [ "$status" -eq 0 ] && : > "$WATCHDOG_TEST_LOADED_FLAG"
    exit "$status"
    ;;
  kickstart)
    exit 0
    ;;
esac
EOF
  printf '#!/usr/bin/env bash\necho boot-a\n' > "$TMP/bin/sysctl"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/bin/pgrep"
  chmod +x "$TMP/bin/"*
}

run_watchdog() {
  HOME="$TMP/home" \
  PATH="$TMP/bin:/usr/bin:/bin:/usr/sbin:/sbin" \
  MACPROVIDER_LOG_DIR="$TMP/logs" \
  MACPROVIDER_BINARY_PATH="$TMP/home/macprovider/macprovider-cli" \
  MACPROVIDER_LIFECYCLE_LEASE_PATH="$TMP/home/Library/Application Support/macprovider/lifecycle/lease.json" \
  MACPROVIDER_LIFECYCLE_LEASE_OWNER_UID="$(id -u)" \
  MACPROVIDER_WATCHDOG_UNLOADED_BOOTSTRAP_SECONDS="${UNLOADED_SECONDS:-0}" \
  MACPROVIDER_WATCHDOG_BOOTSTRAP_COOLDOWN_SECONDS="${COOLDOWN_SECONDS:-0}" \
  WATCHDOG_TEST_LAUNCHCTL_LOG="$TMP/launchctl.log" \
  WATCHDOG_TEST_LOADED_FLAG="$TMP/loaded" \
  WATCHDOG_TEST_DISABLED_OUTPUT="${DISABLED_OUTPUT:-}" \
  WATCHDOG_TEST_BOOTSTRAP_STATUS="${BOOTSTRAP_STATUS:-0}" \
  bash "$WATCHDOG"
}

fail() { echo "FAIL: $*" >&2; exit 1; }
bootstraps() { grep -c '^bootstrap ' "$TMP/launchctl.log" || true; }

# 1. Unloaded past the threshold with the plist installed: bootstrapped, and
#    a loaded service is left to KeepAlive on the next tick.
reset
run_watchdog
[ "$(bootstraps)" = 1 ] || fail "an unloaded provider must be bootstrapped once"
grep -F "bootstrap gui/$(id -u) $TMP/home/Library/LaunchAgents/live.malibu.provider.plist" "$TMP/launchctl.log" >/dev/null \
  || fail "bootstrap must target the GUI domain and the installed plist"
grep -F 'watchdog bootstrapped' "$TMP/logs/watchdog.log" >/dev/null || fail "the bootstrap must be logged"
run_watchdog
[ "$(bootstraps)" = 1 ] || fail "a loaded service must not be bootstrapped again"
echo "unloaded provider bootstrapped ok"

# 2. Below the threshold: only the unloaded time is recorded.
reset
UNLOADED_SECONDS=600 run_watchdog
[ "$(bootstraps)" = 0 ] || fail "no bootstrap before the threshold"
grep -F 'bootstraps it after 600s' "$TMP/logs/watchdog.log" >/dev/null || fail "the wait must be logged"
echo "threshold ok"

# 3. A failed bootstrap is retried only after the cooldown, and logged.
reset
BOOTSTRAP_STATUS=5 COOLDOWN_SECONDS=300 run_watchdog
BOOTSTRAP_STATUS=5 COOLDOWN_SECONDS=300 run_watchdog
[ "$(bootstraps)" = 1 ] || fail "a failed bootstrap must wait for the cooldown"
grep -F 'bootstrap by watchdog failed exit_status=5' "$TMP/logs/watchdog.log" >/dev/null || fail "the failure must be logged"
BOOTSTRAP_STATUS=5 COOLDOWN_SECONDS=0 run_watchdog
[ "$(bootstraps)" = 2 ] || fail "a failed bootstrap must be retried after the cooldown"
echo "bounded retry ok"

# 4. Intentional stops are left alone: no plist (uninstalled), a launchd
#    disable, a pending update, a running CLI transaction, an operator pause.
reset
rm -f "$TMP/home/Library/LaunchAgents/live.malibu.provider.plist"
run_watchdog
[ "$(bootstraps)" = 0 ] || fail "no plist: never bootstrap"
grep -F 'has no validated PID' "$TMP/logs/watchdog.log" >/dev/null || fail "no plist keeps the observe-only log"

reset
DISABLED_OUTPUT='disabled services = {\n\t"live.malibu.provider" => disabled\n}\n' run_watchdog
[ "$(bootstraps)" = 0 ] || fail "a launchd-disabled provider must not be bootstrapped"
grep -F 'not loaded on purpose (launchd_disabled)' "$TMP/logs/watchdog.log" >/dev/null || fail "disable reason logged"

reset
mkdir -p "$TMP/home/.local/share/macprovider/autoupdate"
: > "$TMP/home/.local/share/macprovider/autoupdate/pending.json"
run_watchdog
[ "$(bootstraps)" = 0 ] || fail "a pending update must not be bootstrapped over"

reset
printf '#!/usr/bin/env bash\necho 4242\n' > "$TMP/bin/pgrep"
chmod +x "$TMP/bin/pgrep"
run_watchdog
[ "$(bootstraps)" = 0 ] || fail "a running autotune/update must not be bootstrapped over"
grep -F 'not loaded on purpose (cli_transaction_running)' "$TMP/logs/watchdog.log" >/dev/null || fail "transaction reason logged"

reset
lifecycle="$TMP/home/Library/Application Support/macprovider/lifecycle"
mkdir -p "$lifecycle"
printf '{"version":1,"authority":"macprovider_cli","state":"paused_by_operator","writer":"t","reason_code":"r","transition_id":"x","transition_at":"t","sequence":1,"operator_paused":true}\n' > "$lifecycle/state-v1.json"
chmod 600 "$lifecycle/state-v1.json"
run_watchdog
[ "$(bootstraps)" = 0 ] || fail "an operator-paused provider must not be bootstrapped"
grep -F 'not loaded on purpose (operator_paused)' "$TMP/logs/watchdog.log" >/dev/null || fail "pause reason logged"
echo "intentional stops ok"

echo "watchdog unloaded bootstrap ok"
