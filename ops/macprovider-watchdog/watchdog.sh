#!/usr/bin/env bash
# macprovider-watchdog: local provider liveness monitor.
#
# Health verdict: the exact launchd service PID must own the configured local
# listener and its /v1/health endpoint must answer. /v1/health returns non-2xx
# for degraded/draining/unavailable states, so a provider stuck reporting
# unavailable after the watchdog is armed is restartable unless operator
# pause or an active local image creation phase intentionally holds buyers.
# Coordinator TCP
# reachability is advisory logging only; a missing ESTABLISHED coordinator
# connection no longer causes a kick by itself. Update and rollback
# transactions are resolved by their installer/CLI owner, not by this watchdog.

set -euo pipefail

LABEL="${MACPROVIDER_WATCHDOG_LABEL:-live.malibu.provider}"
CONFIG_PATH="${MACPROVIDER_CONFIG_PATH:-$HOME/.config/macprovider/config.yaml}"
BINARY_PATH="${MACPROVIDER_BINARY_PATH:-$HOME/macprovider/macprovider-cli}"
LIFECYCLE_LEASE_PATH="${MACPROVIDER_LIFECYCLE_LEASE_PATH:-$HOME/Library/Application Support/macprovider/lifecycle/lease.json}"
LIFECYCLE_LEASE_OWNER_UID="${MACPROVIDER_LIFECYCLE_LEASE_OWNER_UID:-$(id -u)}"
OPERATOR_RESUME_LEASE_PATH="${MACPROVIDER_OPERATOR_RESUME_LEASE_PATH:-$(dirname "$LIFECYCLE_LEASE_PATH")/operator-resume-lease.json}"
# SPEC-020 R-4.14: the durable operator-pause fence the serve process persists
# beside its leases. Read without the HTTP surface so a lost or unprovable
# listener can never turn a paused provider into a wedge restart.
LIFECYCLE_STATE_PATH="${MACPROVIDER_LIFECYCLE_STATE_PATH:-$(dirname "$LIFECYCLE_LEASE_PATH")/state-v1.json}"
COORDINATOR_HOST="${MACPROVIDER_COORDINATOR_HOST:-coordinator.malibu.tech}"
COORDINATOR_PORT="${MACPROVIDER_COORDINATOR_PORT:-443}"
LOG_DIR="${MACPROVIDER_LOG_DIR:-$HOME/Library/Logs/macprovider}"
LOG_PATH="$LOG_DIR/watchdog.log"
# Issue #191 R1 architect HIGH: arming + grace state. Without
# these, a first-time install can spin in a restart loop — the
# Swift CLI loads the model BEFORE connecting to the coordinator
# (cold-cache model load is 10-20 minutes), and a watchdog that
# kicks on "no ESTABLISHED connection" would Darwin.exit the
# process every 60s before it ever opens its socket.
#
# Arming rule: the watchdog stays disarmed (no kicks) until it
# observes at least ONE successful local health response IN THE
# CURRENT BOOT. The armed marker stores the boot id so a reboot —
# which restarts the provider into a fresh cold-cache model load —
# re-disarms the watchdog and prevents stale-arming restart loops.
#
# Grace rule: after we observe a restart-worthy failure, we wait at least KICK_GRACE_SECONDS
# before logging another restart request. This covers the post-restart model-reload
# window without re-triggering on the gap between launchd respawn
# and re-establishing the coordinator socket.
STATE_DIR="${MACPROVIDER_WATCHDOG_STATE_DIR:-$HOME/.local/share/macprovider-watchdog/state}"
ARMED_FILE="$STATE_DIR/armed"
LAST_KICK_FILE="$STATE_DIR/last_kick"
# Three consecutive unanswered status probes from the same armed process are
# a wedge, even if that process still owns its listener (for example SIGSTOP).
STATUS_NO_ANSWER_TICK_LIMIT=3
STATUS_NO_ANSWER_FILE="$STATE_DIR/status_no_answer"
# #2530: a provider LaunchAgent that is not loaded in launchd (a failed
# `launchctl bootstrap` after an autotune stop) cannot be restarted by
# KeepAlive. Past this many seconds unloaded, with its plist installed and no
# intentional stop recorded, the watchdog bootstraps it, at most once per
# cooldown.
UNLOADED_SINCE_FILE="$STATE_DIR/provider_unloaded_since"
LAST_BOOTSTRAP_FILE="$STATE_DIR/last_bootstrap"
UNLOADED_BOOTSTRAP_SECONDS="${MACPROVIDER_WATCHDOG_UNLOADED_BOOTSTRAP_SECONDS:-600}"
BOOTSTRAP_COOLDOWN_SECONDS="${MACPROVIDER_WATCHDOG_BOOTSTRAP_COOLDOWN_SECONDS:-300}"
PROVIDER_PLIST_PATH="${MACPROVIDER_PROVIDER_PLIST_PATH:-$HOME/Library/LaunchAgents/$LABEL.plist}"
# SPEC-025 §5.4 / RFC-001 F5 supervisor-telemetry beacon. The beacon file is the
# single overwrite-OK artifact the CLI reads (hardened) and projects onto its
# heartbeat as last_supervisor_event; observability-only, no restart/update
# authority rides it. seq/counters/sticky detail persist across ticks in the
# adjacent state files, scoped to boot_id (reset on reboot); the beacon JSON is
# regenerated on every write rather than JSON-parsed back (robust in POSIX sh).
BEACON_FILE="$STATE_DIR/supervisor-beacon.json"
BEACON_BOOT_FILE="$STATE_DIR/beacon_boot"
BEACON_SEQ_FILE="$STATE_DIR/beacon_seq"
BEACON_RESTARTS_FILE="$STATE_DIR/beacon_restarts"
BEACON_DEFERRALS_FILE="$STATE_DIR/beacon_deferrals"
BEACON_LAST_RESTART_FILE="$STATE_DIR/beacon_last_restart"
BEACON_LAST_DEFERRAL_FILE="$STATE_DIR/beacon_last_deferral"
KICK_GRACE_SECONDS="${MACPROVIDER_WATCHDOG_KICK_GRACE_SECONDS:-300}"
case "$KICK_GRACE_SECONDS" in
  ''|*[!0-9]*) KICK_GRACE_SECONDS=300 ;;
esac
# Listener probe bounds (SPEC-020 R-4.14): a hung or failing lsof is
# indeterminate, never "listener lost"; a clean not-owned answer must repeat
# after the retry delay before it can recommend a restart.
LISTENER_PROBE_TIMEOUT_SECONDS="${MACPROVIDER_WATCHDOG_LISTENER_PROBE_TIMEOUT_SECONDS:-10}"
case "$LISTENER_PROBE_TIMEOUT_SECONDS" in
  [1-9]|[1-5][0-9]|60) : ;;
  *) LISTENER_PROBE_TIMEOUT_SECONDS=10 ;;
esac
LISTENER_RETRY_DELAY_SECONDS="${MACPROVIDER_WATCHDOG_LISTENER_RETRY_DELAY_SECONDS:-2}"
case "$LISTENER_RETRY_DELAY_SECONDS" in
  [0-9]|10) : ;;
  *) LISTENER_RETRY_DELAY_SECONDS=2 ;;
esac
# Restart gate (SPEC-020 R-4.14): the final pause/lease vetoes and the
# kickstart request run while the watchdog holds the lifecycle stores' own
# flocks, so no pause, resume or lease transition can interleave. Acquiring
# is bounded and all-or-nothing; a busy store defers the restart a tick.
RESTART_GATE_SECONDS="${MACPROVIDER_WATCHDOG_RESTART_GATE_SECONDS:-5}"
case "$RESTART_GATE_SECONDS" in
  [1-9]|[12][0-9]|30) : ;;
  *) RESTART_GATE_SECONDS=5 ;;
esac
RESTART_GATE_FDS=""
# #2772: one tick at a time. A tick holds a non-blocking flock on this file
# for its whole run, so a slow tick under memory pressure can never stack
# overlapping watchdog processes; a tick that finds it held exits at once.
TICK_LOCK_PATH="$STATE_DIR/tick.lock"
# #2772: the provider PID whose operator pause was last logged, so a pause is
# logged once per transition instead of on every tick.
OPERATOR_PAUSE_LOGGED_FILE="$STATE_DIR/operator_pause_logged"
if [ "$KICK_GRACE_SECONDS" -lt 60 ] || [ "$KICK_GRACE_SECONDS" -gt 3600 ]; then
  KICK_GRACE_SECONDS=300
fi

mkdir -p "$LOG_DIR" "$STATE_DIR"
# Consumer topology (watchdog == provider uid): tighten the beacon state dir to
# 0700 so only the owner can write/read it (SPEC-025 §5.4 / SPEC-020 R-4.9). In
# headless the root watchdog writes a beacon the HEADLESS_USER provider must
# still traverse to, so the installer owns that dir's (root, world-traversable,
# not-others-writable) perms — do not clamp it to 0700 here.
if [ -z "${MACPROVIDER_HEADLESS_USER:-}" ]; then
  chmod 700 "$STATE_DIR" 2>/dev/null || true
fi

# Boot id: per-boot identifier sourced from kern.bootsessionuuid.
# Apple-provided UUID is immutable for the lifetime of a single
# boot (verified against XNU sysctl: read-only). Unlike
# kern.boottime, this value is NOT affected by NTP / manual
# wall-clock time correction (R3 architect MEDIUM #1), so a
# clock-set event during a wedge cannot silently re-disarm the
# watchdog and let the wedge persist.
current_boot_id() {
  sysctl -n kern.bootsessionuuid 2>/dev/null
}

# Acceptable formats in config.yaml are: `provider_id: ID` (yaml
# key) or `provider-id: ID` (alternate hyphenated form some operator
# tools have written historically). Either matches and surfaces the
# value with surrounding whitespace stripped.
read_provider_id() {
  if [ ! -f "$CONFIG_PATH" ]; then
    return 1
  fi
  awk '
    /^[[:space:]]*provider[_-]id[[:space:]]*:/ {
      sub(/^[^:]*:[[:space:]]*/, "")
      sub(/[[:space:]]*#.*$/, "")
      sub(/[[:space:]]+$/, "")
      gsub(/^["'\'']|["'\'']$/, "")
      print
      exit
    }
  ' "$CONFIG_PATH"
}

read_config_port() {
  if [ ! -f "$CONFIG_PATH" ]; then
    return 1
  fi
  awk '
    /^[[:space:]]*port[[:space:]]*:/ {
      sub(/^[^:]*:[[:space:]]*/, "")
      sub(/[[:space:]]*#.*$/, "")
      sub(/[[:space:]]+$/, "")
      print
      exit
    }
  ' "$CONFIG_PATH"
}

ts() { date -u +"%Y-%m-%dT%H:%M:%SZ"; }
log() { printf "[%s] %s\n" "$(ts)" "$*" >> "$LOG_PATH"; }

resolve_coordinator_ip() {
  # First try dscacheutil (no network call if already cached);
  # fall back to host(1) which most macs have via bind-utils.
  ip="$(dscacheutil -q host -a name "$COORDINATOR_HOST" 2>/dev/null \
        | awk '/^ip_address:/ { print $2; exit }')"
  if [ -z "$ip" ] && command -v host >/dev/null 2>&1; then
    ip="$(host -t A "$COORDINATOR_HOST" 2>/dev/null \
          | awk '/has address/ { print $4; exit }')"
  fi
  printf "%s" "${ip:-}"
}

has_established_conn() {
  ip="$1"
  if [ -z "$ip" ]; then
    return 1
  fi
  # BSD netstat on macOS: print ESTABLISHED TCP rows; awk matches
  # the foreign-address column against our coordinator IP:port.
  # Format: Proto Recv-Q Send-Q Local-Address Foreign-Address (state)
  netstat -an -p tcp 2>/dev/null \
    | awk -v target="${ip}.${COORDINATOR_PORT}" '
        $0 ~ /ESTABLISHED/ && $5 == target { found = 1; exit }
        END { exit found ? 0 : 1 }
      '
}

provider_process_pid() {
  launchctl_bin="${MACPROVIDER_LAUNCHCTL:-launchctl}"
  service_target="gui/$(id -u)/$LABEL"
  if ! service_output="$("$launchctl_bin" print "$service_target" 2>/dev/null)"; then
    return 1
  fi
  candidates="$(printf "%s\n" "$service_output" | awk 'NF == 3 && $1 == "pid" && $2 == "=" && $3 ~ /^[0-9]+$/ { print $3 }')"
  [ "$(printf "%s\n" "$candidates" | awk 'NF { count++ } END { print count + 0 }')" -eq 1 ] || return 1
  candidate="$candidates"
  expected="$BINARY_PATH"
  if command -v realpath >/dev/null 2>&1 && [ -e "$expected" ]; then
    expected="$(realpath "$expected" 2>/dev/null || printf "%s" "$expected")"
  fi
  command -v lsof >/dev/null 2>&1 || return 1
  executable_output="$(lsof -a -p "$candidate" -d txt -Fn 2>/dev/null)" || return 1
  command_paths="$(printf "%s\n" "$executable_output" | awk 'substr($0, 1, 1) == "n" && length($0) > 1 { print substr($0, 2) }')"
  found_expected=""
  while IFS= read -r command_path; do
    [ -n "$command_path" ] || continue
    if command -v realpath >/dev/null 2>&1 && [ -e "$command_path" ]; then
      command_path="$(realpath "$command_path" 2>/dev/null || printf "%s" "$command_path")"
    fi
    if [ "$command_path" = "$expected" ]; then
      found_expected=1
      break
    fi
  done <<EOF
$command_paths
EOF
  [ "$found_expected" = 1 ] || return 1
  printf "%s" "$candidate"
}

# Returns 0 when the provider PID owns the listener, 1 when lsof answered
# cleanly that it does not (no listener, or only other PIDs), and 2 when the
# probe is indeterminate (lsof missing, failed, timed out, or printed noise).
local_health_listener_probe() {
  probe_pid="$1"
  probe_port="$2"
  command -v lsof >/dev/null 2>&1 || return 2
  probe_rc=0
  probe_out="$("${MACPROVIDER_PYTHON3:-python3}" -c '
import os, select, subprocess, sys, time
limit = 65536
deadline = time.monotonic() + int(sys.argv[1])
try:
    child = subprocess.Popen(sys.argv[2:], stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
except OSError:
    sys.exit(127)
data = b""
while True:
    remaining = deadline - time.monotonic()
    ready = select.select([child.stdout], [], [], max(remaining, 0))[0] if remaining > 0 else []
    if not ready:
        child.kill()
        try:
            child.wait(timeout=1)
        except subprocess.TimeoutExpired:
            pass
        sys.exit(124)
    chunk = os.read(child.stdout.fileno(), limit + 1 - len(data))
    if not chunk:
        break
    data += chunk
    if len(data) > limit:
        child.kill()
        try:
            child.wait(timeout=1)
        except subprocess.TimeoutExpired:
            pass
        sys.exit(125)
try:
    code = child.wait(timeout=max(deadline - time.monotonic(), 0.1))
except subprocess.TimeoutExpired:
    child.kill()
    try:
        child.wait(timeout=1)
    except subprocess.TimeoutExpired:
        pass
    sys.exit(124)
sys.stdout.buffer.write(data)
sys.exit(code if 0 <= code <= 1 else 125)
' "$LISTENER_PROBE_TIMEOUT_SECONDS" lsof -nP -iTCP:"$probe_port" -sTCP:LISTEN -t)" || probe_rc=$?
  case "$probe_rc" in
    0|1) : ;;
    *) return 2 ;;
  esac
  printf "%s\n" "$probe_out" | awk -v pid="$probe_pid" '
    NF == 0 { next }
    $0 !~ /^[0-9]+$/ { noise = 1; next }
    $1 == pid { found = 1 }
    END { if (noise) exit 2; if (found) exit 0; exit 1 }
  '
}

local_health_listener_owned_by_provider() {
  local_health_listener_probe "$1" "$2"
}

# Exit 0 only when the persisted lifecycle record carries the operator-pause
# fence (operator_paused true). The record must pass the file and schema
# invariants the Swift
# store enforces (regular, not a symlink, one link, owner UID, 0600, 1..64 KiB,
# version 1, authority macprovider_cli). Missing or invalid records are "not
# paused" so unpaused wedge recovery remains.
operator_pause_recorded() {
  "${MACPROVIDER_PYTHON3:-python3}" - "$LIFECYCLE_STATE_PATH" "$LIFECYCLE_LEASE_OWNER_UID" <<'PY' 2>/dev/null
import json
import os
import stat
import sys

path, owner_uid = sys.argv[1], sys.argv[2]
try:
    owner_uid = int(owner_uid)
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
except (OSError, ValueError):
    sys.exit(1)
try:
    limit = 64 * 1024
    info = os.fstat(fd)
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_uid != owner_uid
        or info.st_nlink != 1
        or stat.S_IMODE(info.st_mode) != 0o600
        or not 1 <= info.st_size <= limit
    ):
        sys.exit(1)
    data = b""
    while len(data) <= limit:
        chunk = os.read(fd, limit + 1 - len(data))
        if not chunk:
            break
        data += chunk
finally:
    os.close(fd)
if len(data) > limit:
    sys.exit(1)
try:
    record = json.loads(data)
except Exception:
    sys.exit(1)
if (
    type(record) is not dict
    or type(record.get("version")) is not int
    or record["version"] != 1
    or record.get("authority") != "macprovider_cli"
    or type(record.get("state")) is not str
    or type(record.get("writer")) is not str
    or type(record.get("reason_code")) is not str
    or type(record.get("transition_id")) is not str
    or type(record.get("transition_at")) is not str
    or type(record.get("sequence")) is not int
    or record["sequence"] <= 0
    or not ("operator_paused" not in record or type(record["operator_paused"]) is bool)
):
    sys.exit(1)
# operator_paused is the durable fence the serve process itself honors at
# startup (ProviderLifecycleStateRecord.operatorPauseRequested).
sys.exit(0 if record.get("operator_paused") is True else 1)
PY
}

# Open the existing lock files of the lifecycle state, startup/maintenance
# lease and operator-resume lease stores read-only on fds 7-9 (never
# creating them) and flock all of them, bounded by RESTART_GATE_SECONDS. A
# flock lives on the open file description, so it stays held by this shell
# after the python helper exits, until restart_gate_release closes the fds.
restart_gate_acquire() {
  RESTART_GATE_FDS=""
  gate_fd=7
  set --
  for gate_store in "$LIFECYCLE_STATE_PATH" "$LIFECYCLE_LEASE_PATH" "$OPERATOR_RESUME_LEASE_PATH"; do
    gate_lock="$(dirname "$gate_store")/.$(basename "$gate_store").lock"
    if [ -f "$gate_lock" ] && [ ! -L "$gate_lock" ] && [ -r "$gate_lock" ]; then
      if ! eval "exec ${gate_fd}<\"\$gate_lock\""; then
        restart_gate_release
        return 1
      fi
      RESTART_GATE_FDS="$RESTART_GATE_FDS $gate_fd"
      set -- "$@" "$gate_fd" "$gate_lock"
    elif [ -e "$gate_store" ] || [ -L "$gate_store" ] || [ -e "$gate_lock" ] || [ -L "$gate_lock" ]; then
      # The store exists, so Swift created its lock first; a missing,
      # unreadable or non-regular lock cannot be synchronized with.
      restart_gate_release
      return 1
    fi
    gate_fd=$((gate_fd + 1))
  done
  [ -n "$RESTART_GATE_FDS" ] || return 0
  if ! "${MACPROVIDER_PYTHON3:-python3}" - "$RESTART_GATE_SECONDS" "$LIFECYCLE_LEASE_OWNER_UID" "$@" <<'PY'; then
import fcntl
import os
import stat
import sys
import time

deadline = time.monotonic() + int(sys.argv[1])
owner_uid = int(sys.argv[2])
pairs = sys.argv[3:]
fds = []
for index in range(0, len(pairs), 2):
    fd, path = int(pairs[index]), pairs[index + 1]
    opened = os.fstat(fd)
    try:
        named = os.lstat(path)
    except OSError:
        sys.exit(1)
    if (
        not stat.S_ISREG(opened.st_mode)
        or opened.st_uid != owner_uid
        or (opened.st_dev, opened.st_ino) != (named.st_dev, named.st_ino)
    ):
        sys.exit(1)
    fds.append(fd)
while True:
    held = []
    try:
        for fd in fds:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            held.append(fd)
        sys.exit(0)
    except OSError as error:
        for fd in held:
            fcntl.flock(fd, fcntl.LOCK_UN)
        if not isinstance(error, BlockingIOError) or time.monotonic() >= deadline:
            sys.exit(1)
        time.sleep(0.05)
PY
    restart_gate_release
    return 1
  fi
  return 0
}

restart_gate_release() {
  for gate_fd in $RESTART_GATE_FDS; do
    eval "exec ${gate_fd}<&-"
  done
  RESTART_GATE_FDS=""
}

note_operator_pause() {
  paused_pid="$1"
  logged_pid="$(cat "$OPERATOR_PAUSE_LOGGED_FILE" 2>/dev/null || true)"
  [ "$logged_pid" = "$paused_pid" ] && return 0
  log "provider process $paused_pid is operator-paused per the persisted lifecycle record; watchdog never restarts a paused provider (health probes skipped until resume)"
  printf "%s" "$paused_pid" > "$OPERATOR_PAUSE_LOGGED_FILE" 2>/dev/null || true
}

note_operator_pause_cleared() {
  [ -f "$OPERATOR_PAUSE_LOGGED_FILE" ] || return 0
  rm -f "$OPERATOR_PAUSE_LOGGED_FILE"
  log "operator pause no longer recorded; watchdog resumes health probes"
}

# #2772: take the tick lock without waiting. fd 6 stays open in this shell, so
# the flock lives exactly as long as the tick (released even on a crash).
# Returns 0 when held, 1 when another tick holds it, 2 when it cannot be taken
# (the tick then runs unlocked rather than lose wedge recovery). The lock file
# is owner-only: in headless mode the state dir is world-traversable, and a
# readable lock would let any local user hold it and stop the root watchdog.
tick_lock_acquire() {
  tick_lock_umask="$(umask)"
  umask 077
  tick_lock_open=0
  { exec 6>>"$TICK_LOCK_PATH"; } 2>/dev/null || tick_lock_open=1
  umask "$tick_lock_umask"
  [ "$tick_lock_open" -eq 0 ] || return 2
  tick_lock_status=0
  "${MACPROVIDER_PYTHON3:-python3}" - <<'PY' 2>/dev/null || tick_lock_status=$?
import fcntl
import os
import stat
import sys

try:
    info = os.fstat(6)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.geteuid() or info.st_nlink != 1:
        sys.exit(2)
    if stat.S_IMODE(info.st_mode) & 0o077:
        os.fchmod(6, 0o600)
    fcntl.flock(6, fcntl.LOCK_EX | fcntl.LOCK_NB)
except BlockingIOError:
    sys.exit(1)
except OSError:
    sys.exit(2)
PY
  case "$tick_lock_status" in
    0) return 0 ;;
    1) exec 6>&-; return 1 ;;
    *) exec 6>&-; return 2 ;;
  esac
}

local_provider_health_ok() {
  provider_pid="$1"
  port="$(read_config_port || true)"
  case "$port" in
    ''|*[!0-9]*) return 1 ;;
  esac
  local_health_listener_owned_by_provider "$provider_pid" "$port" || return 1
  curl_bin="${MACPROVIDER_CURL:-/usr/bin/curl}"
  "$curl_bin" -fsS --max-time 2 "http://127.0.0.1:${port}/v1/health" >/dev/null 2>&1
}

local_status_restart_recommended() {
  provider_pid="$1"
  port="$(read_config_port || true)"
  case "$port" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if operator_pause_recorded; then
    rm -f "$STATUS_NO_ANSWER_FILE"
    log "provider process $provider_pid is operator-paused per the persisted lifecycle record; watchdog never restarts a paused provider"
    return 1
  fi
  listener_rc=0
  local_health_listener_probe "$provider_pid" "$port" || listener_rc=$?
  if [ "$listener_rc" -eq 1 ]; then
    sleep "$LISTENER_RETRY_DELAY_SECONDS"
    listener_rc=0
    local_health_listener_probe "$provider_pid" "$port" || listener_rc=$?
  fi
  case "$listener_rc" in
    0) : ;;
    1) rm -f "$STATUS_NO_ANSWER_FILE"; return 0 ;;
    *)
      rm -f "$STATUS_NO_ANSWER_FILE"
      log "provider process $provider_pid listener ownership on port $port is indeterminate (probe failed or timed out); not treating it as lost"
      return 1
      ;;
  esac
  curl_bin="${MACPROVIDER_CURL:-/usr/bin/curl}"
  if ! status_body="$("$curl_bin" -fsS --max-time 2 "http://127.0.0.1:${port}/v1/status" 2>/dev/null)"; then
    no_answer_boot="$(current_boot_id || true)"
    [ -n "$no_answer_boot" ] || return 1
    no_answer_count=0
    no_answer_identity=""
    if [ -f "$STATUS_NO_ANSWER_FILE" ]; then
      read -r no_answer_identity no_answer_count < "$STATUS_NO_ANSWER_FILE" || true
    fi
    if [ "$no_answer_identity" != "$no_answer_boot:$provider_pid" ]; then
      no_answer_count=0
    fi
    case "$no_answer_count" in
      0|1|2|3) : ;;
      *) no_answer_count=0 ;;
    esac
    if [ "$no_answer_count" -lt "$STATUS_NO_ANSWER_TICK_LIMIT" ]; then
      no_answer_count=$((no_answer_count + 1))
    fi
    printf '%s %s\n' "$no_answer_boot:$provider_pid" "$no_answer_count" > "$STATUS_NO_ANSWER_FILE"
    log "provider process $provider_pid owns listener but status gave no answer ($no_answer_count/$STATUS_NO_ANSWER_TICK_LIMIT consecutive ticks)"
    [ "$no_answer_count" -ge "$STATUS_NO_ANSWER_TICK_LIMIT" ]
    return $?
  fi
  # Any successful answer breaks the no-answer streak, including a creative
  # hold or a malformed body, neither of which proves an unresponsive process.
  rm -f "$STATUS_NO_ANSWER_FILE"
  STATUS_BODY="$status_body" "${MACPROVIDER_PYTHON3:-python3}" <<'PY'
import json
import os
import sys

try:
    body = json.loads(os.environ.get("STATUS_BODY", ""))
except Exception:
    sys.exit(1)

lifecycle = body.get("lifecycle")
if not isinstance(lifecycle, dict):
    sys.exit(1)

operator_paused = lifecycle.get("operator_paused")
if not isinstance(operator_paused, bool):
    sys.exit(1)

if operator_paused or lifecycle.get("state") == "paused_by_operator":
    sys.exit(1)

# A creative hold deliberately unloads the language model while keeping the
# provider process alive. Recovery-required is deliberately excluded: failed
# restoration must remain eligible for the ordinary health restart path.
creative = body.get("local_image_generation")
if isinstance(creative, dict) and creative.get("state") in (
    "holding_customers", "downloading", "generating", "warm", "restoring",
):
    sys.exit(1)

sys.exit(0 if body.get("status") == "unavailable" else 1)
PY
}

valid_lifecycle_lease() {
  provider_pid="$1"
  if valid_lifecycle_lease_record startup "$provider_pid"; then
    return 0
  fi
  valid_lifecycle_lease_record maintenance ""
}

valid_lifecycle_lease_record() {
  expected_kind="$1"
  expected_pid="${2:-}"
  lease_path="${3:-$LIFECYCLE_LEASE_PATH}"
  maximum_override_ms="${4:-0}"
  boot_id="$(current_boot_id || true)"
  [ -n "$boot_id" ] || return 1
  "${MACPROVIDER_PYTHON3:-python3}" - \
    "$lease_path" \
    "$LIFECYCLE_LEASE_OWNER_UID" \
    "$boot_id" \
    "$expected_kind" \
    "$expected_pid" \
    "$BINARY_PATH" \
    "$maximum_override_ms" <<'PY'
import ctypes
import json
import os
import stat
import sys
import time

def current_monotonic_ns():
    if hasattr(time, "clock_gettime_ns") and hasattr(time, "CLOCK_MONOTONIC_RAW"):
        return time.clock_gettime_ns(time.CLOCK_MONOTONIC_RAW)
    sys.exit(1)

class ProcBsdInfo(ctypes.Structure):
    _fields_ = [
        ("pbi_flags", ctypes.c_uint32),
        ("pbi_status", ctypes.c_uint32),
        ("pbi_xstatus", ctypes.c_uint32),
        ("pbi_pid", ctypes.c_uint32),
        ("pbi_ppid", ctypes.c_uint32),
        ("pbi_uid", ctypes.c_uint32),
        ("pbi_gid", ctypes.c_uint32),
        ("pbi_ruid", ctypes.c_uint32),
        ("pbi_rgid", ctypes.c_uint32),
        ("pbi_svuid", ctypes.c_uint32),
        ("pbi_svgid", ctypes.c_uint32),
        ("rfu_1", ctypes.c_uint32),
        ("pbi_comm", ctypes.c_char * 16),
        ("pbi_name", ctypes.c_char * 32),
        ("pbi_nfiles", ctypes.c_uint32),
        ("pbi_pgid", ctypes.c_uint32),
        ("pbi_pjobc", ctypes.c_uint32),
        ("pbi_e_tdev", ctypes.c_uint32),
        ("pbi_e_tpgid", ctypes.c_uint32),
        ("pbi_nice", ctypes.c_int32),
        ("pbi_start_tvsec", ctypes.c_uint64),
        ("pbi_start_tvusec", ctypes.c_uint64),
    ]

def live_process_identity(pid):
    try:
        libproc = ctypes.CDLL("/usr/lib/libproc.dylib")
        proc_pidinfo = libproc.proc_pidinfo
        proc_pidinfo.argtypes = [
            ctypes.c_int,
            ctypes.c_int,
            ctypes.c_uint64,
            ctypes.c_void_p,
            ctypes.c_int,
        ]
        proc_pidinfo.restype = ctypes.c_int
        info = ProcBsdInfo()
        count = proc_pidinfo(pid, 3, 0, ctypes.byref(info), ctypes.sizeof(info))
        path_buffer = ctypes.create_string_buffer(4096)
        proc_pidpath = libproc.proc_pidpath
        proc_pidpath.argtypes = [ctypes.c_int, ctypes.c_void_p, ctypes.c_uint32]
        proc_pidpath.restype = ctypes.c_int
        path_count = proc_pidpath(pid, path_buffer, ctypes.sizeof(path_buffer))
    except Exception:
        return None
    if count != ctypes.sizeof(info) or path_count <= 0:
        return None
    start = int(info.pbi_start_tvsec) * 1_000_000 + int(info.pbi_start_tvusec)
    if start <= 0:
        return None
    executable_path = path_buffer.value.decode("utf-8", "surrogateescape")
    if not executable_path.startswith("/"):
        return None
    return {
        "start_us": start,
        "uid": int(info.pbi_uid),
        "ruid": int(info.pbi_ruid),
        "executable_path": os.path.realpath(executable_path),
    }

path, owner_uid_text, boot_id, expected_kind, expected_pid_text, binary_path, maximum_override_text = sys.argv[1:]
try:
    owner_uid = int(owner_uid_text)
    maximum_override_ms = int(maximum_override_text)
except ValueError:
    sys.exit(1)
try:
    expected_pid = int(expected_pid_text) if expected_pid_text else None
except ValueError:
    sys.exit(1)

try:
    st = os.lstat(path)
    if (
        not stat.S_ISREG(st.st_mode)
        or stat.S_ISLNK(st.st_mode)
        or st.st_uid != owner_uid
        or st.st_nlink != 1
        or stat.S_IMODE(st.st_mode) != 0o600
        or st.st_size <= 0
        or st.st_size > 16 * 1024
    ):
        sys.exit(1)
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0)
    fd = os.open(path, flags)
except OSError:
    sys.exit(1)

try:
    opened = os.fstat(fd)
    if (
        not stat.S_ISREG(opened.st_mode)
        or opened.st_uid != owner_uid
        or opened.st_nlink != 1
        or stat.S_IMODE(opened.st_mode) != 0o600
        or (opened.st_dev, opened.st_ino) != (st.st_dev, st.st_ino)
        or opened.st_size != st.st_size
    ):
        sys.exit(1)
    data = os.read(fd, 16 * 1024 + 1)
finally:
    os.close(fd)

if len(data) != st.st_size or len(data) > 16 * 1024:
    sys.exit(1)
try:
    record = json.loads(data.decode("utf-8"))
except Exception:
    sys.exit(1)
if not isinstance(record, dict):
    sys.exit(1)

kind = record.get("kind")
if kind != expected_kind or kind not in {"startup", "maintenance"}:
    sys.exit(1)
owner = record.get("owner")
if not isinstance(owner, dict):
    sys.exit(1)
owner_pid = owner.get("pid")
owner_start = owner.get("process_start_us")
owner_boot = owner.get("boot_session")
if (
    record.get("version") != 1
    or not isinstance(owner_pid, int)
    or isinstance(owner_pid, bool)
    or owner_pid <= 0
    or not isinstance(owner_start, int)
    or isinstance(owner_start, bool)
    or owner_start <= 0
    or not isinstance(owner_boot, str)
    or not owner_boot
    or len(owner_boot.encode("utf-8")) > 256
    or owner_boot != boot_id
):
    sys.exit(1)
if expected_pid is not None and owner_pid != expected_pid:
    sys.exit(1)
try:
    os.kill(owner_pid, 0)
except OSError:
    sys.exit(1)
identity = live_process_identity(owner_pid)
if (
    identity is None
    or identity.get("start_us") != owner_start
    or identity.get("uid") != owner_uid
    or identity.get("ruid") != owner_uid
    or identity.get("executable_path") != os.path.realpath(binary_path)
):
    sys.exit(1)

maximum_ms = 30 * 60 * 1000 if kind == "startup" else 20 * 60 * 1000
if maximum_override_ms > 0:
    maximum_ms = min(maximum_ms, maximum_override_ms)
fields = (
    "issued_wall_ms",
    "expires_wall_ms",
    "issued_monotonic_ns",
    "expires_monotonic_ns",
)
values = {}
for field in fields:
    value = record.get(field)
    if not isinstance(value, int) or isinstance(value, bool):
        sys.exit(1)
    values[field] = value
wall_duration = values["expires_wall_ms"] - values["issued_wall_ms"]
monotonic_duration = values["expires_monotonic_ns"] - values["issued_monotonic_ns"]
if (
    values["issued_wall_ms"] <= 0
    or values["issued_monotonic_ns"] < 0
    or wall_duration <= 0
    or wall_duration > maximum_ms
    or monotonic_duration != wall_duration * 1_000_000
):
    sys.exit(1)
now_wall_ms = int(time.time() * 1000)
now_monotonic_ns = current_monotonic_ns()
if (
    now_wall_ms < values["issued_wall_ms"]
    or now_monotonic_ns < values["issued_monotonic_ns"]
    or now_wall_ms >= values["expires_wall_ms"]
    or now_monotonic_ns >= values["expires_monotonic_ns"]
):
    sys.exit(1)
sys.exit(0)
PY
}

provider_restart_cooldown_active() {
  if [ ! -f "$LAST_KICK_FILE" ]; then
    return 1
  fi
  last_kick="$(cat "$LAST_KICK_FILE" 2>/dev/null || printf 0)"
  case "$last_kick" in
    ''|*[!0-9]*) return 1 ;;
  esac
  elapsed=$(( $(now_epoch) - last_kick ))
  [ "$elapsed" -lt "$KICK_GRACE_SECONDS" ]
}

kickstart_provider() {
  reason="$1"
  launchctl_bin="${MACPROVIDER_LAUNCHCTL:-launchctl}"
  service_target="gui/$(id -u)/$LABEL"
  if "$launchctl_bin" kickstart -k "$service_target" >/dev/null 2>&1; then
    if ! now_epoch > "$LAST_KICK_FILE"; then
      log "provider restart cooldown write failed for $LABEL reason=${reason}"
    fi
    log "provider restart requested for $LABEL via launchctl kickstart -k reason=${reason}"
    return 0
  else
    status="$?"
    log "provider restart request failed for $LABEL via launchctl kickstart -k reason=${reason} exit_status=${status}"
    return 1
  fi
}

now_epoch() { date -u +%s; }

# --- SPEC-025 §5.4 / RFC-001 F5 supervisor telemetry beacon --------------------
SUPERVISOR_EVENT_SCHEMA="macprovider.supervisor-event.v1"
# Captured just before a wedge restart, from /v1/status of the OLD instance, so
# the coordinator can correlate the restart with the new post-restart instance.
SUP_INSTANCE=""
SUP_TOKEN_AGE=""
SUP_ACTIVE_INF=""
SUP_ACTIVE_INF_AGE=""

# Map the launchd label to the SPEC-025 §5.4 public allowlist so the raw label
# (which can encode operator/host naming) never reaches the wire. Redaction is
# non-negotiable: unrecognized labels collapse to "unknown".
# $LABEL is the supervised provider service label (MACPROVIDER_WATCHDOG_LABEL):
# live.malibu.provider (current) or live.streamvc.macprovider (legacy). Map it to
# the SPEC-025 §5.4 public class so the raw label never reaches the wire and a
# stale legacy install is visible fleet-wide as "legacy-watchdog".
supervisor_label_class() {
  case "$LABEL" in
    live.malibu.provider|live.malibu.provider-watchdog) printf 'provider-watchdog' ;;
    live.streamvc.macprovider|live.streamvc.macprovider-watchdog) printf 'legacy-watchdog' ;;
    *) printf 'unknown' ;;
  esac
}

# Read a persisted unsigned counter, defaulting to 0 on absence/corruption.
# Output is canonical decimal (no leading zeros) so callers can use it directly
# in `$(( ... ))` without bash interpreting e.g. "08" as invalid octal (which
# would abort the tick under `set -e`). Over-long values fail safe to 0.
_beacon_uint() {
  _v="$(cat "$1" 2>/dev/null || printf 0)"
  case "$_v" in ''|*[!0-9]*) printf 0; return ;; esac
  if [ "${#_v}" -gt 18 ]; then printf 0; return; fi
  printf '%s' "$(( 10#$_v ))"
}

# Minimal JSON string escaping for bounded, watchdog-controlled values.
_beacon_json_escape() {
  printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\000-\037'
}

# Atomically replace a small beacon state file from stdin (temp+rename within
# STATE_DIR), so a partial/interrupted write can never leave a truncated sidecar
# that would poison later beacon JSON.
_beacon_atomic_write() {
  _bw_tmp="$(mktemp "${STATE_DIR}/.beacon-state.XXXXXX" 2>/dev/null)" || return 1
  if cat > "$_bw_tmp" 2>/dev/null; then
    mv -f "$_bw_tmp" "$1" 2>/dev/null || { rm -f "$_bw_tmp" 2>/dev/null; return 1; }
  else
    rm -f "$_bw_tmp" 2>/dev/null
    return 1
  fi
}

# Populate SUP_* from /v1/status of the provider about to be kicked. Best-effort:
# on any failure the fields stay empty and the restart beacon emits them as null
# (spec-conformant). Only service_instance is required for dwell correlation.
capture_supervisor_status_fields() {
  SUP_INSTANCE=""; SUP_TOKEN_AGE=""; SUP_ACTIVE_INF=""; SUP_ACTIVE_INF_AGE=""
  capture_pid="${1:-}"
  port="$(read_config_port || true)"
  case "$port" in ''|*[!0-9]*) return 0 ;; esac
  # Re-confirm the local listener is still owned by the validated provider PID
  # before trusting /v1/status: otherwise, if the provider lost the listener and
  # another same-host process answered on the port, we could copy a foreign
  # service_instance.instance_id into the beacon.
  if [ -n "$capture_pid" ] && ! local_health_listener_owned_by_provider "$capture_pid" "$port"; then
    return 0
  fi
  curl_bin="${MACPROVIDER_CURL:-/usr/bin/curl}"
  body="$("$curl_bin" -fsS --max-time 2 "http://127.0.0.1:${port}/v1/status" 2>/dev/null)" || return 0
  fields="$(STATUS_BODY="$body" "${MACPROVIDER_PYTHON3:-python3}" <<'PY' 2>/dev/null || true)
import json, os, re
try:
    b = json.loads(os.environ.get("STATUS_BODY", ""))
except Exception:
    raise SystemExit(0)
si = b.get("service_instance") or {}
ml = b.get("model_liveness") or {}
def s(v):
    return "" if v is None else str(v)
# instance_id must be a canonical UUID (RouterHandler.serviceInstanceID shape);
# anything else (a path, hostname, PII) is dropped so it never reaches the beacon.
_UUID = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
inst = si.get("instance_id")
if not (isinstance(inst, str) and _UUID.match(inst)):
    inst = None
tok = ml.get("token_age_ms")
act = ml.get("active_inference")
acta = ml.get("active_inference_age_ms")
act_s = "" if not isinstance(act, bool) else ("true" if act else "false")
tok_s = str(tok) if isinstance(tok, int) and not isinstance(tok, bool) else ""
acta_s = str(acta) if isinstance(acta, int) and not isinstance(acta, bool) else ""
# Join with ASCII Unit Separator (0x1f), NOT tab: tab is IFS-whitespace, so shell
# `read` would collapse consecutive tabs and drop empty middle fields, shifting
# columns (e.g. a null token_age_ms would push active_inference into the wrong
# slot). 0x1f is not IFS-whitespace, so empty fields are preserved.
print("\x1f".join([s(inst), tok_s, act_s, acta_s]))
PY
)"
  IFS="$(printf '\037')" read -r SUP_INSTANCE SUP_TOKEN_AGE SUP_ACTIVE_INF SUP_ACTIVE_INF_AGE \
    <<EOF2 || true
$fields
EOF2
  return 0
}

# Render the model_liveness object (or null) from captured SUP_* fields.
_beacon_model_liveness_json() {
  if [ -z "$SUP_TOKEN_AGE" ] && [ -z "$SUP_ACTIVE_INF" ] && [ -z "$SUP_ACTIVE_INF_AGE" ]; then
    printf 'null'
    return 0
  fi
  tok='null'; case "$SUP_TOKEN_AGE" in ''|*[!0-9]*) : ;; *) tok="$SUP_TOKEN_AGE" ;; esac
  acta='null'; case "$SUP_ACTIVE_INF_AGE" in ''|*[!0-9]*) : ;; *) acta="$SUP_ACTIVE_INF_AGE" ;; esac
  act='false'; case "$SUP_ACTIVE_INF" in true) act='true' ;; esac
  printf '{"token_age_ms":%s,"active_inference":%s,"active_inference_age_ms":%s}' "$tok" "$act" "$acta"
}

# Emit the supervisor beacon for this tick. Usage:
#   emit_supervisor_beacon beacon
#   emit_supervisor_beacon deferral
#   emit_supervisor_beacon restart <cooldown_state>   (SUP_* captured beforehand)
# Best-effort: any failure is swallowed so telemetry never blocks the health
# path. seq/counters are boot-scoped; a boot change resets them.
emit_supervisor_beacon() {
  kind="$1"
  cooldown_state="${2:-armed}"

  cur_boot="$(current_boot_id)"
  [ -n "$cur_boot" ] || return 0

  stored_boot="$(cat "$BEACON_BOOT_FILE" 2>/dev/null || printf '')"
  if [ "$stored_boot" != "$cur_boot" ]; then
    # Reset counters/sidecars FIRST and commit the new boot marker LAST. If the
    # watchdog is interrupted mid-reset, the next tick still sees the old boot id
    # (marker not yet updated) and repeats the reset — so prior-boot seq/counters
    # can never be emitted under the new boot id (boot-scope fail-safe).
    printf '0' | _beacon_atomic_write "$BEACON_SEQ_FILE" || true
    printf '0' | _beacon_atomic_write "$BEACON_RESTARTS_FILE" || true
    printf '0' | _beacon_atomic_write "$BEACON_DEFERRALS_FILE" || true
    rm -f "$BEACON_LAST_RESTART_FILE" "$BEACON_LAST_DEFERRAL_FILE" 2>/dev/null || true
    printf '%s' "$cur_boot" | _beacon_atomic_write "$BEACON_BOOT_FILE" || return 0
  fi

  seq=$(( $(_beacon_uint "$BEACON_SEQ_FILE") + 1 ))
  restarts="$(_beacon_uint "$BEACON_RESTARTS_FILE")"
  deferrals="$(_beacon_uint "$BEACON_DEFERRALS_FILE")"
  now_ts="$(ts)"

  write_restart_sticky=0
  write_deferral_sticky=0
  case "$kind" in
    restart)
      restarts=$(( restarts + 1 ))
      case "$cooldown_state" in armed|cooldown_active) : ;; *) cooldown_state='armed' ;; esac
      write_restart_sticky=1
      ;;
    deferral)
      deferrals=$(( deferrals + 1 ))
      write_deferral_sticky=1
      ;;
    beacon) : ;;
    *) return 0 ;;
  esac

  # Persist seq + counters BEFORE the sticky sidecars. If interrupted between the
  # two writes the counters LEAD (never trail) the sticky action seq, so the
  # coordinator never sees an advanced last_restart.seq without an advanced
  # restarts_total (which it would drop). The beacon file itself is written last.
  printf '%s' "$seq" | _beacon_atomic_write "$BEACON_SEQ_FILE" || true
  printf '%s' "$restarts" | _beacon_atomic_write "$BEACON_RESTARTS_FILE" || true
  printf '%s' "$deferrals" | _beacon_atomic_write "$BEACON_DEFERRALS_FILE" || true
  # Sticky detail is 0x1f-delimited (NOT tab): tab is IFS-whitespace, so `read`
  # would collapse consecutive tabs and drop empty middle fields, shifting columns
  # (e.g. a null token_age_ms would misplace active_inference). 0x1f is not
  # IFS-whitespace, so empty fields are preserved exactly.
  if [ "$write_restart_sticky" = 1 ]; then
    printf '%s\037%s\037%s\037%s\037%s' \
      "$seq" "$now_ts" "$cooldown_state" "$SUP_INSTANCE" "$(_beacon_model_liveness_json)" \
      | _beacon_atomic_write "$BEACON_LAST_RESTART_FILE" || true
  fi
  if [ "$write_deferral_sticky" = 1 ]; then
    printf '%s\037%s' "$seq" "$now_ts" | _beacon_atomic_write "$BEACON_LAST_DEFERRAL_FILE" || true
  fi

  last_restart_json='null'
  if [ -f "$BEACON_LAST_RESTART_FILE" ]; then
    IFS="$(printf '\037')" read -r lr_seq lr_ts lr_cooldown lr_instance lr_ml \
      < "$BEACON_LAST_RESTART_FILE" 2>/dev/null || true
    case "${lr_seq:-}" in ''|*[!0-9]*) lr_seq='' ;; esac
    if [ -n "$lr_seq" ]; then
      case "${lr_cooldown:-}" in armed|cooldown_active) : ;; *) lr_cooldown='armed' ;; esac
      # Accept only a well-formed object or null; a truncated/garbled sidecar
      # (e.g. from a partial write on a pre-atomic-write file) falls back to null
      # so it can never make the whole beacon JSON malformed.
      case "${lr_ml:-}" in
        '{'*'}') : ;;
        *) lr_ml='null' ;;
      esac
      if [ -n "${lr_instance:-}" ]; then
        lr_instance_json="\"$(_beacon_json_escape "$lr_instance")\""
      else
        lr_instance_json='null'
      fi
      last_restart_json="{\"seq\":${lr_seq},\"ts\":\"$(_beacon_json_escape "${lr_ts:-}")\",\"reason\":\"wedge\",\"cooldown_state\":\"${lr_cooldown}\",\"service_instance\":${lr_instance_json},\"model_liveness\":${lr_ml}}"
    fi
  fi

  last_deferral_json='null'
  if [ -f "$BEACON_LAST_DEFERRAL_FILE" ]; then
    IFS="$(printf '\037')" read -r ld_seq ld_ts < "$BEACON_LAST_DEFERRAL_FILE" 2>/dev/null || true
    case "${ld_seq:-}" in ''|*[!0-9]*) ld_seq='' ;; esac
    if [ -n "$ld_seq" ]; then
      last_deferral_json="{\"seq\":${ld_seq},\"ts\":\"$(_beacon_json_escape "${ld_ts:-}")\",\"deferral_reason\":\"pending_autoupdate_marker\"}"
    fi
  fi

  label_class="$(supervisor_label_class)"
  version="$(_beacon_json_escape "${MACPROVIDER_WATCHDOG_VERSION:-1.0}")"

  beacon_json="{\"schema\":\"${SUPERVISOR_EVENT_SCHEMA}\",\"ts\":\"$(_beacon_json_escape "$now_ts")\",\"kind\":\"${kind}\",\"boot_id\":\"$(_beacon_json_escape "$cur_boot")\",\"seq\":${seq},\"supervisor_label\":\"${label_class}\",\"supervisor_version\":\"${version}\",\"restarts_total\":${restarts},\"deferrals_total\":${deferrals},\"last_restart\":${last_restart_json},\"last_deferral\":${last_deferral_json}}"

  tmp="$(mktemp "${STATE_DIR}/.supervisor-beacon.XXXXXX" 2>/dev/null)" || return 0
  if printf '%s\n' "$beacon_json" > "$tmp" 2>/dev/null; then
    chmod 600 "$tmp" 2>/dev/null || true
    # Headless installs run the watchdog as a root LaunchDaemon but the provider
    # (and its CLI reader) as MACPROVIDER_HEADLESS_USER. Keep the beacon
    # ROOT-OWNED (the watchdog stays the sole writer) but world-readable so the
    # non-root provider can read it — the beacon is non-sensitive (redacted /
    # allowlisted). Do NOT chown it to the provider: that would let a modified
    # provider forge its own beacon in place. In the consumer (GUI) topology
    # MACPROVIDER_HEADLESS_USER is unset and the beacon stays 0600
    # watchdog-uid-owned (== provider uid).
    if [ -n "${MACPROVIDER_HEADLESS_USER:-}" ]; then
      chmod 644 "$tmp" 2>/dev/null || true
    fi
    sync 2>/dev/null || true
    mv -f "$tmp" "$BEACON_FILE" 2>/dev/null || rm -f "$tmp" 2>/dev/null || true
  else
    rm -f "$tmp" 2>/dev/null || true
  fi
}

autoupdate_recovery_tick() {
  state_root="${MACPROVIDER_AUTOUPDATE_STATE_ROOT:-$HOME/.local/share/macprovider/autoupdate}"
  pending_path="$state_root/pending.json"
  if [ ! -e "$pending_path" ] && [ ! -L "$pending_path" ]; then
    return 0
  fi
  # The installed CLI remains the sole rollback owner. It validates both
  # deadlines, dead owner, provider identity and all marker/lease bindings;
  # refusal is a no-op. Never interpret authority or restart services here.
  if [ -x "$BINARY_PATH" ]; then
    if "$BINARY_PATH" recover-update --prepared-handoff-only >> "$LOG_PATH" 2>&1 6>&-; then
      log "autoupdate prepared-handoff recovery checked by CLI; exit-restart remains owned by launchd"
    fi
  fi
  log "autoupdate recovery deferred: pending marker exists; transaction owner must resolve update/rollback state; if provider startup remains blocked, run macprovider-cli recover-update; watchdog does not restart for update recovery"
  # Record the intended kind; main() emits exactly one beacon per tick (a restart
  # this tick, if any, takes priority over a deferral).
  TICK_DEFERRAL=1
}

autoupdate_recovery_supported() {
  [ "${MACPROVIDER_HEADLESS:-0}" != "1" ] || return 1
  [ "${MACPROVIDER_LAUNCHD_DOMAIN:-}" != "system" ] || return 1
  return 0
}

# #2530: exit 0 when the provider service is loaded in launchd at all
# (running or not); KeepAlive owns a loaded service.
provider_service_loaded() {
  launchctl_bin="${MACPROVIDER_LAUNCHCTL:-launchctl}"
  "$launchctl_bin" print "gui/$(id -u)/$LABEL" >/dev/null 2>&1
}

# #2530: an intentional stop the watchdog must leave alone, printed as a
# reason: the operator disabled the job in launchd, paused the provider, an
# update transaction is pending, or a CLI autotune/update/uninstall run (which
# stops and restores the provider itself) is in progress.
provider_unloaded_on_purpose() {
  launchctl_bin="${MACPROVIDER_LAUNCHCTL:-launchctl}"
  if "$launchctl_bin" print-disabled "gui/$(id -u)" 2>/dev/null \
      | grep -E "\"$LABEL\"[[:space:]]*=>[[:space:]]*(disabled|true)" >/dev/null 2>&1; then
    printf "launchd_disabled"
    return 0
  fi
  if operator_pause_recorded; then
    printf "operator_paused"
    return 0
  fi
  state_root="${MACPROVIDER_AUTOUPDATE_STATE_ROOT:-$HOME/.local/share/macprovider/autoupdate}"
  if [ -e "$state_root/pending.json" ] || [ -L "$state_root/pending.json" ]; then
    printf "autoupdate_pending"
    return 0
  fi
  if pgrep -f "macprovider-cli[^ ]* (autotune|update|self-update|recover-update|uninstall)( |$)" >/dev/null 2>&1; then
    printf "cli_transaction_running"
    return 0
  fi
  return 1
}

# #2530: bootstrap the provider LaunchAgent when launchd lost it. Returns 1
# when the service is loaded or not installed (KeepAlive owns it, or there is
# nothing to start), else 0 after logging what it did. Bounded:
# only after UNLOADED_BOOTSTRAP_SECONDS unloaded, at most once per
# BOOTSTRAP_COOLDOWN_SECONDS, each launchctl call capped at RESTART_GATE_SECONDS
# x 6, under the restart gate with the vetoes re-checked.
bootstrap_unloaded_provider() {
  if provider_service_loaded; then
    rm -f "$UNLOADED_SINCE_FILE"
    return 1
  fi
  if [ ! -f "$PROVIDER_PLIST_PATH" ]; then
    rm -f "$UNLOADED_SINCE_FILE"
    return 1
  fi
  if ! autoupdate_recovery_supported; then
    return 1
  fi
  if purpose="$(provider_unloaded_on_purpose)"; then
    rm -f "$UNLOADED_SINCE_FILE"
    log "provider service $LABEL is not loaded on purpose (${purpose}); watchdog does not bootstrap"
    return 0
  fi
  now="$(now_epoch)"
  since="$(cat "$UNLOADED_SINCE_FILE" 2>/dev/null || true)"
  case "$since" in
    ''|*[!0-9]*)
      printf "%s" "$now" > "$UNLOADED_SINCE_FILE" 2>/dev/null || true
      since="$now"
      ;;
  esac
  unloaded_for=$((now - since))
  if [ "$unloaded_for" -lt "$UNLOADED_BOOTSTRAP_SECONDS" ]; then
    log "provider service $LABEL is not loaded in launchd for ${unloaded_for}s; watchdog bootstraps it after ${UNLOADED_BOOTSTRAP_SECONDS}s"
    return 0
  fi
  last="$(cat "$LAST_BOOTSTRAP_FILE" 2>/dev/null || printf 0)"
  case "$last" in ''|*[!0-9]*) last=0 ;; esac
  if [ $((now - last)) -lt "$BOOTSTRAP_COOLDOWN_SECONDS" ]; then
    log "provider service $LABEL still not loaded after ${unloaded_for}s; next watchdog bootstrap after the ${BOOTSTRAP_COOLDOWN_SECONDS}s cooldown"
    return 0
  fi
  if ! restart_gate_acquire; then
    log "provider service $LABEL not loaded for ${unloaded_for}s; restart gate unavailable, watchdog defers the bootstrap"
    return 0
  fi
  if provider_service_loaded || purpose="$(provider_unloaded_on_purpose)"; then
    restart_gate_release
    rm -f "$UNLOADED_SINCE_FILE"
    return 0
  fi
  printf "%s" "$now" > "$LAST_BOOTSTRAP_FILE" 2>/dev/null || true
  launchctl_bin="${MACPROVIDER_LAUNCHCTL:-launchctl}"
  "$launchctl_bin" bootstrap "gui/$(id -u)" "$PROVIDER_PLIST_PATH" >/dev/null 2>&1 6>&- 7<&- 8<&- 9<&- &
  boot_pid=$!
  boot_wait=0
  boot_limit=$((RESTART_GATE_SECONDS * 60))
  while [ "$boot_wait" -lt "$boot_limit" ] && kill -0 "$boot_pid" 2>/dev/null; do
    sleep 0.1
    boot_wait=$((boot_wait + 1))
  done
  boot_status=0
  if kill -0 "$boot_pid" 2>/dev/null; then
    kill -KILL "$boot_pid" >/dev/null 2>&1 || true
    wait "$boot_pid" 2>/dev/null || true
    boot_status=124
  else
    wait "$boot_pid" || boot_status=$?
  fi
  restart_gate_release
  if [ "$boot_status" -eq 0 ] || provider_service_loaded; then
    rm -f "$UNLOADED_SINCE_FILE"
    log "provider service $LABEL was not loaded in launchd for ${unloaded_for}s; watchdog bootstrapped $PROVIDER_PLIST_PATH reason=service_not_loaded"
    TICK_RESTART=1
    TICK_COOLDOWN=cooldown_active
  else
    log "provider service $LABEL bootstrap by watchdog failed exit_status=${boot_status}; retry after ${BOOTSTRAP_COOLDOWN_SECONDS}s"
  fi
  return 0
}


run_tick() {
  if autoupdate_recovery_supported; then
    autoupdate_recovery_tick
  else
    log "autoupdate recovery skipped: unsupported_install_topology profile=headless_fleet"
  fi
  pid="$(read_provider_id || true)"
  if [ -z "$pid" ]; then
    # Provider not yet installed / configured. Stay silent; if the
    # operator installs later we'll start working on the next tick.
    return 0
  fi
  PROVIDER_ID_SEEN=1
  provider_pid="$(provider_process_pid || true)"
  if [ -z "$provider_pid" ]; then
    rm -f "$STATUS_NO_ANSWER_FILE"
    # No validated launchd PID: the provider service is not running. Per
    # SPEC-020 R-4.14 the launchd provider-service KeepAlive is the SINGLE
    # exit-restart owner; the watchdog no longer kickstarts here. This removes
    # the second, mutable exit-restart authority behind #1189. launchd restarts
    # a crashed/nonzero exit, and an unsolicited clean exit now exits nonzero
    # (SPEC-001 FR-12) so KeepAlive relaunches it — the watchdog only observes.
    if bootstrap_unloaded_provider; then
      return 0
    fi
    log "provider process not running: launchd service $LABEL has no validated PID at $BINARY_PATH; exit-restart owned by launchd KeepAlive (watchdog does not kick)"
    return 0
  fi
  rm -f "$UNLOADED_SINCE_FILE"
  # #2772: a paused provider answers /v1/health non-2xx by design and is never
  # restarted, so skip the listener, health and lease probes entirely.
  if operator_pause_recorded; then
    rm -f "$STATUS_NO_ANSWER_FILE"
    note_operator_pause "$provider_pid"
    return 0
  fi
  note_operator_pause_cleared
  boot_id="$(current_boot_id)"
  # Fail-closed: never proceed through the arming/restart gate with an empty
  # boot id (a failed sysctl). The arming check compares against boot_id, so an
  # empty value could spuriously satisfy it.
  [ -n "$boot_id" ] || return 0
  if ! local_provider_health_ok "$provider_pid"; then
    if valid_lifecycle_lease_record startup "$provider_pid" "$OPERATOR_RESUME_LEASE_PATH" 60000; then
      log "provider process $provider_pid is inside a validated operator-resume lease; watchdog grants bounded grace"
      return 0
    fi
    if valid_lifecycle_lease "$provider_pid"; then
      log "provider process $provider_pid is inside a validated startup/maintenance lease; watchdog grants bounded grace"
      return 0
    fi
    armed_boot=""
    if [ -f "$ARMED_FILE" ]; then
      armed_boot="$(cat "$ARMED_FILE" 2>/dev/null || true)"
    fi
    if [ "$armed_boot" != "$boot_id" ]; then
      log "provider process $provider_pid not locally healthy yet; watchdog remains disarmed for boot=${boot_id}"
      return 0
    fi
    if provider_restart_cooldown_active; then
      return 0
    fi
    if ! local_status_restart_recommended "$provider_pid"; then
      log "provider process $provider_pid failed local /v1/health after arming, but /v1/status does not recommend watchdog restart; leaving process untouched"
      return 0
    fi
    # Capture the OLD instance's /v1/status (service_instance + model_liveness)
    # BEFORE the kick so the coordinator can correlate the restart with the new
    # post-restart instance (SPEC-025 §5.4). Observability-only. It runs before
    # the final vetoes so nothing sits between them and the kickstart.
    capture_supervisor_status_fields "$provider_pid" || true
    # Re-check every veto after the restart verdict, under the restart gate,
    # as the last step before the kickstart (SPEC-020 R-4.14). Checking leases
    # only before /v1/status let a resume land in between and be kicked
    # (2026-10-17). While the gate is held no pause, resume or lease
    # transition can complete, so the vetoes and the kick are one decision.
    if ! restart_gate_acquire; then
      log "provider process $provider_pid restart deferred: lifecycle store busy (pause, resume or lease transition in progress)"
      return 0
    fi
    if operator_pause_recorded; then
      restart_gate_release
      log "provider process $provider_pid is operator-paused per the persisted lifecycle record; watchdog never restarts a paused provider"
      return 0
    fi
    if valid_lifecycle_lease_record startup "$provider_pid" "$OPERATOR_RESUME_LEASE_PATH" 60000; then
      restart_gate_release
      log "provider process $provider_pid gained a validated operator-resume lease during restart evaluation; watchdog grants bounded grace"
      return 0
    fi
    if valid_lifecycle_lease "$provider_pid"; then
      restart_gate_release
      log "provider process $provider_pid gained a validated startup/maintenance lease during restart evaluation; watchdog grants bounded grace"
      return 0
    fi
    log "provider process $provider_pid failed local /v1/health after arming; requesting launchd restart for $LABEL"
    # Hold the gate until launchctl returns, so the request is dispatched
    # with the vetoes still true. If it has not returned within the bound,
    # abort it while the gate is still held, then release: any kick still
    # happened under the gate, and the gate is never held across an
    # unbounded kickstart.
    kickstart_provider "local_health_failed_after_arming" 6>&- 7<&- 8<&- 9<&- &
    kick_pid=$!
    kick_wait=0
    kick_limit=$((RESTART_GATE_SECONDS * 10))
    while [ "$kick_wait" -lt "$kick_limit" ] && kill -0 "$kick_pid" 2>/dev/null; do
      sleep 0.1
      kick_wait=$((kick_wait + 1))
    done
    kick_status=0
    if kill -0 "$kick_pid" 2>/dev/null; then
      pkill -KILL -P "$kick_pid" >/dev/null 2>&1 || true
      kill -KILL "$kick_pid" >/dev/null 2>&1 || true
      log "provider restart request for $LABEL did not complete within ${RESTART_GATE_SECONDS}s; aborted under the restart gate"
      kick_status=1
    fi
    if [ "$kick_status" -eq 0 ]; then
      wait "$kick_pid" || kick_status=$?
    else
      wait "$kick_pid" 2>/dev/null || true
    fi
    restart_gate_release
    if [ "$kick_status" -eq 0 ]; then
      TICK_RESTART=1
      # The kick starts the restart cooldown, so the watchdog is now rate-limited.
      TICK_COOLDOWN=cooldown_active
    fi
    return 0
  fi
  rm -f "$STATUS_NO_ANSWER_FILE"
  armed_boot=""
  if [ -f "$ARMED_FILE" ]; then
    armed_boot="$(cat "$ARMED_FILE" 2>/dev/null || true)"
  fi
  if [ "$armed_boot" != "$boot_id" ]; then
    log "arming watchdog (boot=${boot_id}): first observed local provider health"
    printf "%s" "$boot_id" > "$ARMED_FILE"
  fi
  coord_ip="$(resolve_coordinator_ip)"
  if [ -z "$coord_ip" ]; then
    log "warning: DNS resolution for $COORDINATOR_HOST failed; provider process $provider_pid is locally healthy"
    return 0
  fi
  if has_established_conn "$coord_ip"; then
    # Healthy. Stay silent so the log file does not bloat.
    return 0
  fi
  log "warning: provider process $provider_pid is locally healthy, but no ESTABLISHED TCP to ${coord_ip}:${COORDINATOR_PORT}"
  # No ESTABLISHED connection. Coordinator TCP state is advisory only:
  # the health verdict is the installed provider process plus local
  # /v1/health. Do not kick solely because another process can or
  # cannot reach the coordinator.
  return 0
}

# SPEC-025 §5.4: emit EXACTLY ONE supervisor beacon per tick. run_tick records at
# most one intended action (restart > deferral); any tick that saw an installed
# provider otherwise writes a topology kind=beacon so seq/counters stay fresh.
# Emitted from an EXIT trap so it runs even if run_tick aborts under `set -e` (a
# failed health command must still keep the pre-F5 fail-closed behavior — calling
# run_tick in a `|| ...` list would silently disable errexit for its whole body).
# Telemetry is best-effort and never gates the tick.
emit_tick_beacon() {
  if [ "${TICK_RESTART:-0}" = 1 ]; then
    emit_supervisor_beacon restart "${TICK_COOLDOWN:-armed}" || true
  elif [ "${TICK_DEFERRAL:-0}" = 1 ] && [ "${PROVIDER_ID_SEEN:-0}" = 1 ]; then
    emit_supervisor_beacon deferral || true
  elif [ "${PROVIDER_ID_SEEN:-0}" = 1 ]; then
    emit_supervisor_beacon beacon || true
  fi
}

main() {
  PROVIDER_ID_SEEN=0
  TICK_RESTART=0
  TICK_DEFERRAL=0
  TICK_COOLDOWN=armed
  tick_lock_rc=0
  tick_lock_acquire || tick_lock_rc=$?
  if [ "$tick_lock_rc" -eq 1 ]; then
    log "watchdog tick skipped: the previous tick is still running"
    return 0
  fi
  trap 'emit_tick_beacon' EXIT
  run_tick
}

main "$@"
