#!/usr/bin/env bash
# Pearl coordinator/gateway runtime release entry point.
#
# Usage:
#   scripts/ops/pearl-runtime.sh status            read-only; one JSON object on stdout,
#                                                  human summary on stderr
#   scripts/ops/pearl-runtime.sh next              print the next documented step
#   scripts/ops/pearl-runtime.sh next --run        run exactly that one step
#   scripts/ops/pearl-runtime.sh advance           run consecutive automated steps until a
#                                                  manual gate, block, or completion
#                                                  (alias: next --until-manual)
#   scripts/ops/pearl-runtime.sh next --done STEP --evidence TEXT
#
# The target tag comes from PEARL_RUNTIME_VERSION (vX.Y.Z). Read the "Consumed
# identities" row of docs/releases/cli-release-train.md before choosing it:
# CLI candidates and Pearl runtime tags share the 1.8.x namespace.
#
# Order (docs/runbooks/pearl-coordinator-rollout.md "Hard rules", "Preflight",
# "Runtime apply"; docs/releases/cli-release-train.md Session protocol):
#   1 code_changed      coordinator/gateway code differs from the live tag (rule 2:
#                       never cut a runtime release to ship tooling only)
#   2 signed_tag        signed annotated tag on origin/main HEAD; blocked while an
#                       open non-draft PR touches phase4-coordinator/, phase5-gateway/
#                       or catalog rate-card/alias files (merge it first, or
#                       PEARL_RUNTIME_ALLOW_OPEN_PRS=1 plus
#                       PEARL_RUNTIME_ALLOW_OPEN_PRS_REASON)
#   3 dispatch          pearl-runtime-release.yml on main (one in flight at most)
#   4 env_approval      production-release approval (owner account)
#   4a app_attest_recorder  one-time: app_attest_recorder login and
#                       ONBOARDING_APP_ATTEST_RECORD_DSN in the Pearl coordinator env
#                       (SPEC-033 §2.7). No restart and no downtime of its own: the
#                       apply's coordinator restart loads it; a full deploy refuses
#                       without it.
#   stats_migrate       pending stats/rewards Postgres migrations of the coordinator
#                       binary installed on Pearl (`stats-migrate --check` lists
#                       them; no downtime). The signed updater never applies
#                       them. Read before 5 while no apply has run (migrations an
#                       earlier release shipped and nobody applied; 5 applies
#                       them first) and applied by 6 once the new binary is live
#                       (the new release's own migrations). A live release with
#                       migrations still pending offers this step on its own.
#   release_buyer_hold  offered first whenever the gateway /healthz reports
#                       buyer_hold true and no updater unit is active on Pearl
#                       (an interrupted rollout left buyers held): runs the
#                       updater's --reconcile, which finishes or rolls back the
#                       interrupted transaction, removes the start-held drop-in
#                       and releases the hold, then requires /healthz to report
#                       no hold
#   5 apply             Pearl preflight, disk check for the database snapshot,
#                       pending stats migrations, then systemd-run updater
#                       --apply. The updater validates the release and takes
#                       its own locks. Stated downtime: about 1-2 min when the
#                       candidate's database schema fingerprint equals the
#                       installed release's (read-only: the release's
#                       pearl-release.json and Pearl's current-release.json);
#                       otherwise or when unknown, buyers held with 503:
#                       typically about 1-2 minutes (last measured: v1.8.286
#                       80 s; v1.8.288 94 s apply, 116 s buyer hold); buyers
#                       stay held until the serving gates pass
#   6 health            bounded wait for the updater unit, coordinator and
#                       gateway /healthz report the tag with no buyer hold, the
#                       new binary's stats migrations, then the measured apply
#                       downtime (gateway stop to start) and buyer-visible
#                       downtime (buyer hold to release) as a line for
#                       docs/releases/coordinator-release-train.md
#
# One-time task (PEARL_RUNTIME_TASK=retention-vacuum-conversion), outside the
# release train: convert the coordinator database files to
# auto_vacuum=INCREMENTAL with a full VACUUM
# (ops/runbooks/settlement-evidence-retention.md section 4):
#   1 vacuum_mode       read-only: PRAGMA auto_vacuum of the coordinator,
#                       route-snapshot journal, and audit database files
#   2 drain_gate        read-only: the last completed retention lap selected no
#                       overdue request, so retention is caught up
#                       (backlog_drained)
#   3 convert           under the live-ops lock and the three Pearl locks:
#                       stop the coordinator, quick_check (refuse on failure),
#                       take a fresh VACUUM INTO backup of each file, VACUUM
#                       with auto_vacuum=INCREMENTAL, quick_check again, start
#                       it (downtime stated first)
#   Env: PEARL_COORDINATOR_DB (absolute path of the coordinator database on
#   Pearl, required), PEARL_SQLITE3, PEARL_COORDINATOR_UNIT,
#   PEARL_UPDATER_LOCK, PEARL_DEPLOY_LOCK, PEARL_DEPLOY_OPERATION_LOCK,
#   PEARL_COORDINATOR_HEALTHZ_URL.
#   The drain gate reads the database itself. The marker of the last
#   retention-run (below) is a cross-check: a database whose last lap is older
#   than the lap that run reported is not the live coordinator's.
#
# One-time task (PEARL_RUNTIME_TASK=retention-run), outside the release train:
# one on-demand settlement-evidence retention run
# (ops/runbooks/settlement-evidence-retention.md section 3), no restart:
#   1 window            read-only: not in the ten minutes before the nightly run
#   2 run               under the live-ops lock: POST the operator route
#                       /admin/ledger/settlement-evidence-retention/run on
#                       Pearl's loopback with the operator key (read on Pearl
#                       from the running coordinator, never printed), refuse
#                       when it reports a run in progress (nightly retention or
#                       ledger rollup), wait for this run's report, print
#                       status, deleted_requests, backlog_drained,
#                       last_lap_overdue_requests and stop_reason, and record
#                       them (marker retention-run/run). The route runs
#                       retention only; the ledger rollup stays nightly.
#   Done while the recorded run is under 36 hours old and reports
#   backlog_drained. A lap it completes updates the same database state the
#   conversion's drain gate reads, exactly like a nightly lap.
#   Env: PEARL_COORDINATOR_ADMIN_URL (default http://127.0.0.1:8444),
#   PEARL_COORDINATOR_CONFIG, PEARL_COORDINATOR_OVERLAY, PEARL_COORDINATOR_UNIT,
#   PEARL_PROC_ROOT, RETENTION_RUN_WAIT_MAX_S (default 15300: the 240-minute
#   run budget ceiling plus slack), RETENTION_RUN_POLL_S (default 30).
#
# One-time task (PEARL_RUNTIME_TASK=compute-integrity-enable): give SPEC-036
# cross-provider scoring its private prompt corpus
# (docs/runbooks/compute-integrity-private-corpus.md):
#   1 corpus            read-only, local: COMPUTE_INTEGRITY_CORPUS (a file
#                       outside the repo, mode 0600) passes the coordinator's
#                       corpus rules (scripts/compute-integrity-corpus.py
#                       builds one)
#   2 pearl_state       read-only: Pearl's overlay, installed corpus and what
#                       the running coordinator logged about scoring
#   3 enable            under the live-ops lock and both Pearl locks: stage the
#                       corpus, install it at PEARL_COMPUTE_INTEGRITY_CORPUS_PATH
#                       (root-owned, coordinator group, 0640), add
#                       compute_integrity.scoring.corpus_path to the overlay
#                       (backup first), validate, one coordinator restart
#                       (downtime stated first), then require the new process
#                       to log the corpus loaded and scheduling enabled;
#                       otherwise restore both and restart again
#   4 scheduled         read-only: the running coordinator logged
#                       compute_integrity_scoring_started enabled=true with
#                       this corpus
#   Env: COMPUTE_INTEGRITY_CORPUS, PEARL_COMPUTE_INTEGRITY_CORPUS_PATH (default
#   /etc/macprovider/compute-integrity-corpus.json), and the Pearl layout of
#   cli-release.sh _pearl-config: PEARL_COORDINATOR_CONFIG,
#   PEARL_COORDINATOR_OVERLAY, PEARL_COORDINATOR_UNIT, PEARL_INSTALL_ROOT,
#   PEARL_CONFIG_GUARD, PEARL_UPDATER_LOCK, PEARL_BACKUP_ROOT,
#   PEARL_COORDINATOR_HEALTHZ_URL, PEARL_PROC_ROOT.
#
# One-time task (PEARL_RUNTIME_TASK=vision-qualification): install the
# operator-reviewed native-vision qualification record (#2016;
# docs/runbooks/native-vision-acceptance.md "Qualification deployment record"):
#   1 record            read-only, local: VISION_QUALIFICATION_FILE (JSON or
#                       YAML outside the repo, mode 0600: exactly the 15
#                       routing.vision_qualifications fields) passes the
#                       coordinator's rules; only its entry sha256 is printed
#   2 pearl_state       read-only: the overlay's routing.vision_qualifications
#                       (digests only) and whether the running coordinator
#                       booted with the files on disk
#   3 vision_qualification  under the live-ops lock and both Pearl locks: stage
#                       the canonical record, set routing.vision_qualifications
#                       to exactly [record] in the overlay (backup first;
#                       refuses a different existing list; keeps other routing
#                       keys), validate, one coordinator restart (downtime
#                       stated first; SIGHUP also applies the list, but the
#                       restart's boot record is the proof it is live), then
#                       require the new process to log the on-disk files as its
#                       boot config; on any install or restart failure restore
#                       the original overlay bytes, check them, and restart
#                       again (one bounded recovery restart, the same checks,
#                       also when the overlay was already right; an unproven
#                       restore or recovery is reported as such). Done when
#                       the overlay holds exactly this entry, valid under the
#                       record rules, and the coordinator booted with it; an
#                       overlay entry the rules reject is blocked.
#   Env: VISION_QUALIFICATION_FILE and the Pearl layout above.
#
# One-time task (PEARL_RUNTIME_TASK=compute-integrity-reference-operators):
# set the SPEC-036 FR-26 Malibu-operated reference scorers
# (docs/runbooks/compute-integrity-private-corpus.md):
#   1 operators         read-only, local: COMPUTE_INTEGRITY_REFERENCE_OPERATORS
#                       (comma-separated github:<user id> / provider:<provider
#                       id> keys) passes the coordinator's reference_operators
#                       rules; only the count and sha256 are printed
#   2 pearl_state       read-only: the overlay's list (count and digest),
#                       whether the running coordinator booted with the files
#                       on disk and how many reference operators it logged
#   3 reference_operators  under the live-ops lock and both Pearl locks: set
#                       compute_integrity.scoring.reference_operators to
#                       exactly the list in the overlay (backup first; keeps
#                       every other key; replaces a different list), validate,
#                       one coordinator restart (downtime stated first), then
#                       require the new process to log that many reference
#                       operators; otherwise restore the overlay and restart
#                       again. Done when the overlay holds the list, the
#                       coordinator booted with it and logged its count.
#   Env: COMPUTE_INTEGRITY_REFERENCE_OPERATORS and the Pearl layout above.
#
# One-time task (PEARL_RUNTIME_TASK=updater-bundle): install the Pearl updater
# bundle (docs/runbooks/catalog-release-decision-tree.md "Enabling rollout
# (once)" step 1; ops/runbooks/pearl-release-updater.md) from the RUNNING tag,
# so the guard-bearing writers the pricing preflight hashes
# (scripts/pricing-lane-installed-writers.txt) are that tag's bytes:
#   1 bundle_source     read-only, local: the tag /healthz reports is origin's
#                       annotated tag (fetched exactly), signed by an approved
#                       release signer (as cli-release.sh release_tag), its
#                       commit is on origin/main, and its macprovider-pearl-update,
#                       macprovider-tier2-enforcement-watchdog and
#                       coordinator_config_guard.py equal origin/main's (the
#                       commit the pricing preflight hashes against)
#   2 pearl_state       read-only: sha256 of those three installed files
#   3 updater_bundle    under the live-ops lock: `git archive` of the tag
#                       (ops/pearl-updater, the catalog verifier bundle, the
#                       config guard) into a fresh root-only staging dir on
#                       Pearl, check the staged writers are the tag's bytes,
#                       take the updater lock and the coordinator-deploy lock
#                       (refuse when busy), run
#                       ops/pearl-updater/install-pearl-updater.sh from the
#                       staged tree, check the installed writers, remove the
#                       staging dir. No restart: the installer only runs
#                       systemctl daemon-reload and enables the reconcile units
#   Done when the three installed files are the tag's bytes and this
#   checkout recorded a completed install of the tag (every installer-managed
#   file verified against the staged bytes).
#   Env: PEARL_UPDATER_BIN, PEARL_TIER2_WATCHDOG_BIN, PEARL_CONFIG_GUARD,
#   PEARL_UPDATER_LOCK, PEARL_DEPLOY_LOCK (installed paths on Pearl).
#
# One-time task (PEARL_RUNTIME_TASK=stream-ceiling): raise the streaming walls
# Pearl preserves live to the tracked values (SPEC-002 FR-P11a C2, SPEC-006
# §17.7.1; docs/runbooks/pearl-coordinator-rollout.md "Streaming walls"):
#   1 pearl_state       read-only: effective coordinator routing.request_timeout_s
#                       and provider_http.timeout_s (base or overlay), gateway
#                       timeouts.stream_ceiling_max_seconds,
#                       non_stream_request_seconds and
#                       coordinator_header_timeout_seconds, the planned raise,
#                       the deploy gate's C2 relations, and whether both services
#                       booted with the files on disk
#   2 stream_ceiling    under the live-ops lock and both Pearl locks: raise (never
#                       lower) the coordinator walls to 3600 in the file that sets
#                       each, the gateway ceiling to 3600, its non-streaming wall
#                       to 3660 and its header timeout to cover it, and set
#                       limits.model_max_output_tokens zai-org/glm-5.3-flash
#                       to 65536 (add or raise only); refuse a
#                       result that fails C2; back the three files up; validate
#                       the coordinator files with the running coordinator;
#                       restart the coordinator, then the gateway (downtime
#                       stated first), and prove both booted with the new bytes;
#                       on failure restore the files and restart both again
#   Done when the walls are at their targets, C2 holds and both services booted
#   with the files on disk.
#   Env: PEARL_GATEWAY_CONFIG (default /opt/macprovider/gateway.yaml),
#   PEARL_GATEWAY_UNIT (default macprovider-gateway), PEARL_GATEWAY_HEALTHZ_URL
#   (default http://127.0.0.1:9443/healthz) and the Pearl layout above.
#
# One-time task (PEARL_RUNTIME_TASK=router-backend): install or update the
# gateway router_backend block from a private config file outside git (#2688):
#   1 config            read-only: private ROUTER_BACKEND_CONFIG_FILE (JSON or
#                       YAML, mode 0600, api_key as env:VAR_NAME) validated by
#                       lib/pearl-cli-config.py validate-router-backend; prints
#                       only enabled, model_count, and config sha256
#   2 pearl_state       read-only: gateway.yaml router_backend hash, model count,
#                       and whether the running gateway booted with on-disk bytes
#   3 router_backend    under the live-ops lock and both Pearl locks: stage the
#                       canonical config root-only next to gateway.yaml, update
#                       the router_backend block (0600 backup), restart the
#                       gateway once, and prove /healthz + boot; restore on error
#   Done when gateway.yaml matches the config sha256 and the running gateway
#   booted with those bytes.
#   Env: ROUTER_BACKEND_CONFIG_FILE (private file outside any git worktree,
#   mode 0600), PEARL_GATEWAY_CONFIG, PEARL_GATEWAY_UNIT,
#   PEARL_GATEWAY_HEALTHZ_URL and the Pearl layout above.
#
# Env (or ~/.config/macprovider/ops.env): COORDINATOR_URL, GATEWAY_URL,
# PEARL_SSH, PEARL_RUNTIME_VERSION, UPDATER_WAIT_MAX_S (default 2700),
# PEARL_COORDINATOR_ENV (default /etc/macprovider/coordinator.env),
# PEARL_COORDINATOR_BIN (default /opt/macprovider/coordinator),
# PEARL_UPDATER_STATE_ROOT (default /var/lib/macprovider-pearl-updater),
# PEARL_UPDATER_BIN, MACPROVIDER_OPS_OWNER (for --run).
set -euo pipefail
# shellcheck source-path=SCRIPTDIR disable=SC2034  # OPS_NAME/NEXT_* are read by lib/common.sh

OPS_NAME=pearl-runtime
# Every runnable step here touches Pearl.
OPS_REQUIRE_CLEAN_FOR_ALL=1
# shellcheck source=lib/common.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() { sed -n '2,/^set -euo pipefail$/p' "${BASH_SOURCE[0]}" | sed -e '$d' -e 's/^# \{0,1\}//'; }

ROLLOUT_DOC="docs/runbooks/pearl-coordinator-rollout.md"
RETENTION_DOC="ops/runbooks/settlement-evidence-retention.md"
VACUUM_DOWNTIME="coordinator stopped while SQLite rewrites the coordinator, route-snapshot journal, and audit (coordinator-audit.db) database files (full VACUUM): about as long as the updater's pre-apply backup of the same files (ops/runbooks/pearl-release-updater.md), in proportion to their size; buyer and provider traffic through the coordinator is down for that time"
STATS_MIGRATE_DOWNTIME="none (embedded stats/rewards Postgres migrations apply while the coordinator keeps serving; no restart)"
APPLY_DOWNTIME_SHORT="about 1-2 min of coordinator/gateway restart (the candidate keeps the installed database schema fingerprint, so buyers are released as soon as the new gateway is up; the updater's rollback-point verification afterwards runs with services up)"
APPLY_DOWNTIME_HELD="buyers held with 503, typically about 1-2 minutes (last measured: v1.8.286 80 s; v1.8.288 94 s apply, 116 s buyer hold); buyers stay held until the serving gates pass (the candidate changes the database schema fingerprint, or that is unknown: the updater keeps buyers held until the release commits so a rollback can restore the databases)"
APPLY_DOWNTIME="$APPLY_DOWNTIME_HELD"
PEARL_UPDATER_STATE_ROOT="${PEARL_UPDATER_STATE_ROOT:-/var/lib/macprovider-pearl-updater}"
PEARL_UPDATER_AUDIT="${PEARL_UPDATER_AUDIT:-$PEARL_UPDATER_STATE_ROOT/audit.jsonl}"

# last_apply_downtime: read-only. Prints "<tag>: <N> s" for the newest completed
# apply in the updater audit log, measured from the gateway stop to the gateway
# start (the coordinator stops after and starts before the gateway), then
# "; buyers <M> s": the buyer-visible window from the drain's buyer hold (or the
# gateway stop when the old gateway had no hold) to its release
# (released/released_by_restart), or to the gateway start when the new gateway
# did not start held, or to rollout completion. Prints nothing when the log is
# unreadable or holds no completed apply.
last_apply_downtime() {
  [ -n "${PEARL_SSH:-}" ] || return 0
  ssh "$PEARL_SSH" "sudo -n tail -n 5000 '$PEARL_UPDATER_AUDIT'" 2>/dev/null | python3 -c '
import calendar, json, sys, time
def ts(r):
    return calendar.timegm(time.strptime(r["ts"], "%Y-%m-%dT%H:%M:%SZ"))
tag = stop = start = held = released = None
started_held = False
last = None
for line in sys.stdin:
    try:
        r = json.loads(line)
    except ValueError:
        continue
    event, unit, outcome = r.get("event"), r.get("unit"), r.get("outcome")
    if event == "rollout_started":
        tag, stop, start, held, released, started_held = r.get("candidate"), None, None, None, None, False
    elif event == "gateway_buyer_hold" and outcome == "held" and r.get("stage") == "drain" and held is None:
        held = ts(r)
    elif event == "gateway_buyer_hold_dropin" and outcome == "installed":
        started_held = True
    elif event == "gateway_buyer_hold" and outcome in ("released", "released_by_restart") and start is not None and released is None:
        released = ts(r)
    elif event == "service_action" and outcome == "success" and unit == "macprovider-gateway.service":
        if r.get("action") == "stop" and stop is None:
            stop = ts(r)
        elif r.get("action") == "start" and stop is not None and start is None:
            start = ts(r)
    elif event == "rollout_completed" and stop is not None and start is not None:
        begin = held if held is not None else stop
        end = released if released is not None else (ts(r) if started_held else start)
        last = f"{tag}: {start - stop} s; buyers {end - begin} s"
if last:
    print(last)
' 2>/dev/null || true
}

# apply_schema_change TAG: read-only. "true" when the candidate's database
# schema fingerprint (the release's pearl-release.json) differs from the one
# Pearl's installed-release record carries: the updater then snapshots the
# databases and holds buyers until every serving gate passes. "false" when they
# are equal, "unknown" when either cannot be read.
apply_schema_change() {
  local t="$1" d cand live
  d="$OPS_TMP_DIR/schema-$t"
  rm -rf "$d"; mkdir -p "$d"
  gh release download "$t" -R "$(gh_repo)" -p pearl-release.json -D "$d" >/dev/null 2>&1 || { echo unknown; return 0; }
  cand="$(json_field "$d/pearl-release.json" 'd["database_schema_fingerprint"]')"
  ssh "$PEARL_SSH" "sudo -n cat '$PEARL_UPDATER_STATE_ROOT/current-release.json'" > "$d/current.json" 2>/dev/null || { echo unknown; return 0; }
  live="$(json_field "$d/current.json" 'd["database_schema_fingerprint"]')"
  if ! [[ "$cand" =~ ^[0-9a-f]{64}$ && "$live" =~ ^[0-9a-f]{64}$ ]]; then echo unknown
  elif [ "$cand" = "$live" ]; then echo false
  else echo true
  fi
}

# Disk check run before the apply: the updater snapshots every live database
# into its transactions directory, so the free space there must exceed the live
# databases with their WAL (paths from the installed-release record) plus a
# margin of max(10%, 5 GB). Without that record the largest snapshot it still
# keeps is the size estimate.
read -r -d '' APPLY_DISK_GATE <<'GATE' || true
ssh "$PEARL_SSH" 'sudo -n python3 -I - /var/lib/macprovider-pearl-updater' <<'DISK'
import json, os, shutil, sys
root = sys.argv[1]
tx = os.path.join(root, "transactions")
need, basis = 0, "live databases with WAL"
try:
    paths = sorted(json.load(open(os.path.join(root, "current-release.json")))["database_schemas"])
except (OSError, ValueError, KeyError, TypeError):
    paths = []
for path in paths:
    for name in (path, path + "-wal"):
        try:
            need += os.stat(name).st_size
        except FileNotFoundError:
            pass
if not paths:
    basis = "largest database snapshot"
    for entry in os.listdir(tx) if os.path.isdir(tx) else []:
        size = 0
        for top, _dirs, files in os.walk(os.path.join(tx, entry, "databases")):
            size += sum(os.lstat(os.path.join(top, f)).st_size for f in files)
        need = max(need, size)
margin = max(need // 10, 5 * 1024 ** 3)
avail = shutil.disk_usage(tx if os.path.isdir(tx) else root).free
print(f"disk: {avail} bytes free under {tx}; {basis} {need} bytes; margin {margin} bytes")
if avail < need + margin:
    sys.exit("not enough free disk for the database snapshot")
DISK
GATE

# _apply-downtime TAG: the measured downtime of the newest completed apply as one
# line to paste into docs/releases/coordinator-release-train.md. Read-only.
apply_downtime_internal() {
  local tag="${1:-}" measured
  [[ "$tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || refuse "_apply-downtime needs the runtime tag (vX.Y.Z)"
  measured="$(last_apply_downtime)"
  case "$measured" in
    "$tag: "*"; buyers "*)
      local rest="${measured#"$tag: "}"
      printf 'Release train line: Pearl runtime %s applied; measured apply downtime %s (gateway stop to gateway start), buyer-visible downtime %s (buyer hold to release), updater audit log.\n' \
        "$tag" "${rest%%; buyers *}" "${rest##*; buyers }" ;;
    *) printf 'Release train line: Pearl runtime %s applied; apply downtime not measured (the updater audit log has no completed apply of %s).\n' "$tag" "$tag" ;;
  esac
}

RETENTION_RUN_DOWNTIME="none (no restart): the coordinator keeps serving while the run archives and deletes settled evidence in short batches"
CI_DOC="docs/runbooks/compute-integrity-private-corpus.md"
# Pearl's journal: a plain coordinator restart stops (draining in-flight
# requests) in about 1-31 s and starts within a second.
CI_DOWNTIME="one coordinator restart, about 5-40 seconds (in-flight requests drain, then the coordinator starts); buyer and provider traffic through the coordinator is interrupted for that time. If the post-restart check fails, the overlay and corpus are restored and the coordinator restarts once more"
VQ_DOC="docs/runbooks/native-vision-acceptance.md"
UB_DOC="docs/runbooks/catalog-release-decision-tree.md"
UB_DOWNTIME="none: installs the updater, the Tier-2 enforcement watchdog, the config guard and their units, then systemctl daemon-reload; no coordinator, gateway or provider restart"
SC_DOC="docs/runbooks/pearl-coordinator-rollout.md#streaming-walls-one-time"
SC_DOWNTIME="one coordinator restart (about 5-40 seconds: in-flight requests drain, then it starts), then one gateway restart (up to 40 seconds of drain, then it starts); buyer and provider traffic is interrupted for each, and a stream still open when either stops is cut. If a restart or its check fails, the three files are restored and both services restart once more"
RB_DOC="docs/runbooks/pearl-coordinator-rollout.md#router-backend"
RB_DOWNTIME="one gateway restart (up to 40 seconds of drain, then it starts); buyer traffic through the gateway is interrupted for that time, and an open stream when it stops is cut. If the restart or /healthz check fails, gateway.yaml is restored and the gateway restarts once more"
VQ_DOWNTIME="one coordinator restart, about 5-40 seconds (in-flight requests drain, then the coordinator starts); buyer and provider traffic through the coordinator is interrupted for that time. If the post-restart check fails, the overlay is restored and the coordinator restarts once more"
RO_DOWNTIME="$VQ_DOWNTIME"

# Pearl layout for the coordinator config helper (defaults: production; the
# same as cli-release.sh _pearl-config).
PEARL_COORDINATOR_CONFIG="${PEARL_COORDINATOR_CONFIG:-/opt/macprovider/coordinator.yaml}"
PEARL_COORDINATOR_OVERLAY="${PEARL_COORDINATOR_OVERLAY:-/etc/macprovider/coordinator.pearl-overlays.yaml}"
PEARL_GATEWAY_CONFIG="${PEARL_GATEWAY_CONFIG:-/opt/macprovider/gateway.yaml}"
PEARL_INSTALL_ROOT="${PEARL_INSTALL_ROOT:-/opt/macprovider}"
PEARL_CONFIG_GUARD="${PEARL_CONFIG_GUARD:-/usr/local/share/macprovider/scripts/coordinator_config_guard.py}"
PEARL_BACKUP_ROOT="${PEARL_BACKUP_ROOT:-/root/macprovider-backups}"
PEARL_PROC_ROOT="${PEARL_PROC_ROOT:-/proc}"
PEARL_COMPUTE_INTEGRITY_CORPUS_PATH="${PEARL_COMPUTE_INTEGRITY_CORPUS_PATH:-/etc/macprovider/compute-integrity-corpus.json}"
PEARL_COORDINATOR_ADMIN_URL="${PEARL_COORDINATOR_ADMIN_URL:-http://127.0.0.1:8444}"
PEARL_UPDATER_BIN="${PEARL_UPDATER_BIN:-/usr/local/sbin/macprovider-pearl-update}"
PEARL_TIER2_WATCHDOG_BIN="${PEARL_TIER2_WATCHDOG_BIN:-/usr/local/sbin/macprovider-tier2-enforcement-watchdog}"
RETENTION_SCOPE="retention-run"


# Open non-draft PRs whose files ship in the runtime (coordinator, gateway) or
# feed its billing aliases (catalog rate cards). A tag cut while one is
# unmerged forces a second release and a second buyer hold (v1.8.297 was
# tagged while such a PR was mid-rebase; v1.8.298 followed). Prints "#N, #M"
# (empty when none); fails when gh cannot list.
open_runtime_prs() {
  gh pr list -R "$(gh_repo)" --state open --limit 200 --json number,isDraft,files \
    --jq '[.[] | select(.isDraft | not) | select(any(.files[]?.path;
      test("^(phase4-coordinator|phase5-gateway)/") or
      test("^phase3-binary/(catalog|dist/static)/.*(rate-card|alias)"))) | "#\(.number)"] | join(", ")'
}

max_remote_tag() {
  git -C "$REPO_ROOT" ls-remote --tags origin 'v*' 2>/dev/null |
    sed -nE 's#.*refs/tags/v([0-9]+\.[0-9]+\.[0-9]+)$#\1#p' |
    sort -t. -k1,1n -k2,2n -k3,3n | tail -n1
}

# Read one PRAGMA/SELECT from a Pearl database file without writing it. The
# statement must not contain single quotes; columns come back |-separated.
pearl_sqlite_read() {
  ssh "$PEARL_SSH" "'$1' -readonly '$2' '$3'" 2>/dev/null
}

# stats_migrate: pending stats migrations. The signed updater never runs stats-migrate
# (ops/runbooks/pearl-release-updater.md), and a migration is only known to the
# binary that embeds it. One probe, read at two points in gather:
#   - before the apply, while no apply has run for this tag: the installed
#     binary may carry migrations an earlier release shipped and nobody
#     applied; the apply step applies them before the updater starts;
#   - once the new binary is live: its own migrations, applied by the health
#     step (or offered on their own when the release is otherwise done).
# Reading it between the apply and the end of the updater unit would race the
# binary swap, so that window is skipped; the health step waits for the unit
# first. The probe reads live state, so it is idempotent and needs no marker.
STATS_RECORDED=0
STATS_PENDING=""
# Case-insensitive postgres(ql):// URLs and libpq password=... pairs.
read -r -d '' REDACT_SED <<'SED' || true
s#[Pp][Oo][Ss][Tt][Gg][Rr][Ee][Ss]([Qq][Ll])?://[^[:space:]]*#postgres://REDACTED#g;s#([Pp][Aa][Ss][Ss][Ww][Oo][Rr][Dd]|[Pp][Ww][Dd])[[:space:]]*=[[:space:]]*("[^"]*"|'[^']*'|[^[:space:]]+)#\1=REDACTED#g
SED
# Redacted, printable-only copy of remote output (no terminal control bytes).
safe_remote_output() { sed -E "$REDACT_SED" | LC_ALL=C tr -cd '\11\12\40-\176'; }

# The script run as root on Pearl (`bash -s -- ENV_FILE BIN check|apply`). It
# reads COORDINATOR_PARTNER_KEYS_ADMIN_DSN from the env file as data (never
# sourced, like deploy-pearl-vps.sh read_env_value), exports it for the
# coordinator to resolve (never argv), and redacts and strips control bytes
# from everything it prints.
stats_migrate_remote_script() {
  local head tail
  read -r -d '' head <<'REMOTE_HEAD' || true
set -euo pipefail
env="$1"; bin="$2"; mode="$3"
read -r -d '' py <<'PYCODE' || true
import os, shlex, sys
found = None
try:
    for raw in open(os.environ["ENV_FILE"], encoding="utf-8"):
        line = raw.rstrip("\n").strip()
        if not line or line.startswith("#") or "=" not in line:
            continue
        key, value = line.split("=", 1)
        if key.strip() != "COORDINATOR_PARTNER_KEYS_ADMIN_DSN":
            continue
        parts = shlex.split(value.strip(), comments=False, posix=True)
        if len(parts) != 1 or any(c in parts[0] for c in "\r\n\0"):
            sys.exit(2)
        found = parts[0]
except (OSError, ValueError):
    sys.exit(2)
if not found:
    sys.exit(1)
print(found, end="")
PYCODE
dsn="$(ENV_FILE="$env" python3 -I -c "$py")" || { echo "cannot read COORDINATOR_PARTNER_KEYS_ADMIN_DSN from the env file" >&2; exit 1; }
export COORDINATOR_PARTNER_KEYS_ADMIN_DSN="$dsn"
REMOTE_HEAD
  read -r -d '' tail <<'REMOTE_TAIL' || true
clean() { local t; t="$(cat)"; t="${t//"$dsn"/REDACTED}"; printf '%s\n' "$t" | sed -E "$sedx" | LC_ALL=C tr -cd '\11\12\40-\176'; }
case "$mode" in
  check) "$bin" stats-migrate --check 2>&1 </dev/null | clean ;;
  apply)
    "$bin" stats-migrate 2>&1 </dev/null | clean
    chk="$("$bin" stats-migrate --check 2>&1 </dev/null)" || { printf '%s\n' "$chk" | clean >&2; exit 1; }
    printf '%s\n' "$chk" | clean
    if printf '%s\n' "$chk" | grep -Eq '[[:space:]]pending$'; then
      echo "stats migrations still pending after the apply" >&2
      exit 1
    fi ;;
  *) echo "bad mode" >&2; exit 2 ;;
esac
REMOTE_TAIL
  printf '%s\nread -r -d %s sedx <<%s || true\n%s\nSED\n%s\n' "$head" "''" "'SED'" "$REDACT_SED" "$tail"
}

# The command that applies the stats migrations on Pearl and fails if any is
# still pending afterwards.
stats_migrate_apply_cmd() {
  local env="${PEARL_COORDINATOR_ENV:-/etc/macprovider/coordinator.env}" bin="${PEARL_COORDINATOR_BIN:-/opt/macprovider/coordinator}"
  [[ "$env" =~ ^/[A-Za-z0-9._/-]+$ ]] || refuse "PEARL_COORDINATOR_ENV must be an absolute path"
  [[ "$bin" =~ ^/[A-Za-z0-9._/-]+$ ]] || refuse "PEARL_COORDINATOR_BIN must be an absolute path"
  printf '%s\n' "ssh \"\$PEARL_SSH\" 'sudo bash -s -- $env $bin apply' <<'REMOTE'
$(stats_migrate_remote_script)
REMOTE"
}

# stats_migrate_step [report]: with "report", pending migrations are recorded
# in STATS_PENDING for the step that applies them and not offered as a step of
# their own; an unreadable state still blocks.
stats_migrate_step() {
  [ "$STATS_RECORDED" = 0 ] || return 0
  STATS_RECORDED=1
  local mode="${1:-}"
  local env="${PEARL_COORDINATOR_ENV:-/etc/macprovider/coordinator.env}" bin="${PEARL_COORDINATOR_BIN:-/opt/macprovider/coordinator}"
  [[ "$env" =~ ^/[A-Za-z0-9._/-]+$ ]] || refuse "PEARL_COORDINATOR_ENV must be an absolute path"
  [[ "$bin" =~ ^/[A-Za-z0-9._/-]+$ ]] || refuse "PEARL_COORDINATOR_BIN must be an absolute path"
  if [ -z "${PEARL_SSH:-}" ]; then
    # Unknown is not "nothing pending": never let the train go on or finish.
    step stats_migrate blocked "PEARL_SSH is unset"
    set_next stats_migrate blocked "Check pending stats migrations on Pearl" "" "PEARL_SSH is unset"
    return
  fi
  local body out rc=0 pending
  body="$(stats_migrate_remote_script)"
  out="$(printf '%s\n' "$body" | ssh "$PEARL_SSH" "sudo bash -s -- $env $bin check" 2>&1)" || rc=$?
  out="$(printf '%s\n' "$out" | safe_remote_output)"
  if [ "$rc" != 0 ] || ! printf '%s\n' "$out" | grep -q '^stats-migrate check'; then
    step stats_migrate blocked "cannot read the stats migration state on Pearl (rc=$rc)"
    set_next stats_migrate blocked "Check pending stats migrations on Pearl" "" \
      "stats-migrate --check over ssh failed (rc=$rc): $(printf '%s' "$out" | tail -n 1 | cut -c1-200)"
    return
  fi
  pending="$(printf '%s\n' "$out" | sed -nE 's/^[[:space:]]*([^[:space:]]+)[[:space:]]+pending$/\1/p' | tr -cd 'A-Za-z0-9_\n' | tr '\n' ' ')"
  pending="${pending% }"
  fact stats_migrations_pending "$pending"
  if [ -z "$pending" ]; then
    step stats_migrate "done" "no pending stats migrations"
    return
  fi
  STATS_PENDING="$pending"
  if [ "$mode" = report ]; then
    step stats_migrate pending "pending: $pending (applied by the next apply or health step)"
    return
  fi
  step stats_migrate pending "pending: $pending"
  [ -z "$NEXT_ID" ] || return 0
  set_next stats_migrate mutate "Apply pending stats migrations on Pearl: $pending (no downtime)" \
    "$(stats_migrate_apply_cmd)" "the installed coordinator binary reports pending stats migrations; the signed updater does not apply them"
  next_meta stats_migrate "$ROLLOUT_DOC#stats-migrations" "$STATS_MIGRATE_DOWNTIME"
}

gather_retention_vacuum() {
  OPS_SCOPE="retention-vacuum-conversion"
  NEXT_RUNBOOK="$RETENTION_DOC"
  local db="${PEARL_COORDINATOR_DB:-}" sqlite="${PEARL_SQLITE3:-/opt/macprovider-tools/sqlite-3.53.2/bin/sqlite3}"
  local unit="${PEARL_COORDINATOR_UNIT:-macprovider-coordinator}"
  local ulock="${PEARL_UPDATER_LOCK:-/run/lock/macprovider-pearl-updater.lock}"
  local dlock="${PEARL_DEPLOY_LOCK:-/opt/macprovider/.coordinator-deploy.lock}"
  local olock="${PEARL_DEPLOY_OPERATION_LOCK:-/opt/macprovider/.coordinator-deploy-operation.lock}"
  local healthz="${PEARL_COORDINATOR_HEALTHZ_URL:-http://127.0.0.1:8444/healthz}"
  local p
  for p in "$sqlite" "$ulock" "$dlock" "$olock"; do
    [[ "$p" =~ ^/[A-Za-z0-9._/-]+$ ]] || refuse "Pearl paths must be absolute and plain: $p"
  done
  [[ "$unit" =~ ^[A-Za-z0-9][A-Za-z0-9@._-]*$ ]] || refuse "PEARL_COORDINATOR_UNIT must be a plain unit name"
  [[ "$healthz" =~ ^https?://[A-Za-z0-9.-]+(:[0-9]+)?/[A-Za-z0-9._/-]*$ ]] || refuse "PEARL_COORDINATOR_HEALTHZ_URL must be a plain http(s) URL"
  if [ -z "$db" ]; then
    step vacuum_mode pending "PEARL_COORDINATOR_DB is unset"
    set_next vacuum_mode blocked "Read the coordinator database auto_vacuum mode" "" "set PEARL_COORDINATOR_DB to the coordinator database path on Pearl"
    return
  fi
  [[ "$db" =~ ^/[A-Za-z0-9._/-]+$ ]] || refuse "PEARL_COORDINATOR_DB must be an absolute plain path"
  if [ -z "${PEARL_SSH:-}" ]; then
    step vacuum_mode pending "PEARL_SSH is unset"
    set_next vacuum_mode blocked "Read the coordinator database auto_vacuum mode" "" "PEARL_SSH is unset"
    return
  fi
  local main_mode journal_mode="absent" audit_mode="absent"
  # The settlement receipt audit database sits next to the coordinator
  # database (SPEC-002 R-7.10.2); its rotation frees pages the same way.
  local audit_db="${db%/*}/coordinator-audit.db"
  main_mode="$(pearl_sqlite_read "$sqlite" "$db" 'PRAGMA auto_vacuum;' || true)"
  if ssh "$PEARL_SSH" "test -f '$db.route-snapshots'" 2>/dev/null; then
    journal_mode="$(pearl_sqlite_read "$sqlite" "$db.route-snapshots" 'PRAGMA auto_vacuum;' || true)"
  fi
  if ssh "$PEARL_SSH" "test -f '$audit_db'" 2>/dev/null; then
    audit_mode="$(pearl_sqlite_read "$sqlite" "$audit_db" 'PRAGMA auto_vacuum;' || true)"
  fi
  fact coordinator_db_auto_vacuum "$main_mode"
  fact route_snapshot_journal_auto_vacuum "$journal_mode"
  fact audit_db_auto_vacuum "$audit_mode"
  if ! [[ "$main_mode" =~ ^[0-2]$ ]] || ! [[ "$journal_mode" =~ ^([0-2]|absent)$ ]] || ! [[ "$audit_mode" =~ ^([0-2]|absent)$ ]]; then
    step vacuum_mode blocked "cannot read PRAGMA auto_vacuum on Pearl"
    set_next vacuum_mode blocked "Read the coordinator database auto_vacuum mode" "" \
      "PRAGMA auto_vacuum over ssh failed (coordinator=$main_mode journal=$journal_mode audit=$audit_mode); check PEARL_COORDINATOR_DB and PEARL_SQLITE3"
    return
  fi
  if [ "$main_mode" = 2 ] && [[ "$journal_mode" =~ ^(2|absent)$ ]] && [[ "$audit_mode" =~ ^(2|absent)$ ]]; then
    local s
    for s in vacuum_mode drain_gate convert; do step "$s" "done" ""; done
    set_next "done" "done" "every database file is auto_vacuum=INCREMENTAL" ""
    return
  fi
  step vacuum_mode "done" "coordinator=$main_mode journal=$journal_mode audit=$audit_mode (2 = INCREMENTAL)"

  # The drain signal (backlog_drained): the last completed retention lap
  # selected no overdue request, one already eligible a nightly interval
  # before the finality point. Requests that became eligible since the
  # previous run do not count. A coordinator without the count fails the
  # read and stays blocked. The lap must be recent (within 36 hours: one
  # nightly interval plus slack), so a stopped or failing retention cannot
  # leave an old caught-up lap holding the gate open.
  local lap
  lap="$(pearl_sqlite_read "$sqlite" "$db" "SELECT laps_completed, last_lap_overdue_requests, last_lap_eligible_requests, last_lap_completed_at_utc FROM settlement_evidence_retention_state WHERE id = 1;" || true)"
  fact retention_last_lap "$lap"
  local laps="${lap%%|*}" rest="${lap#*|}"
  local overdue="${rest%%|*}"
  rest="${rest#*|}"
  local eligible="${rest%%|*}" completed="${rest#*|}" lap_age
  lap_age="$(python3 -I -c 'import sys,datetime as d
v=sys.argv[1].strip()
if not v.endswith("Z"): sys.exit(1)
t=d.datetime.strptime(v[:19],"%Y-%m-%dT%H:%M:%S").replace(tzinfo=d.timezone.utc)
print(int((d.datetime.now(d.timezone.utc)-t).total_seconds()))' "$completed" 2>/dev/null || echo unknown)"
  fact retention_last_lap_age_seconds "$lap_age"
  # An on-demand run (PEARL_RUNTIME_TASK=retention-run) recorded the lap the
  # live coordinator reported. The database must not be behind it: if it is,
  # PEARL_COORDINATOR_DB is not the file the live coordinator writes.
  local run_lap="" run_rel=""
  if marker_done "$RETENTION_SCOPE" run; then
    run_lap="$(marker_field "$RETENTION_SCOPE" run 'd.get("last_lap_completed_at_utc")')"
    fact retention_run_recorded_at "$(marker_field "$RETENTION_SCOPE" run 'd.get("recorded_at")')"
    fact retention_run_backlog_drained "$(marker_field "$RETENTION_SCOPE" run 'd.get("backlog_drained")')"
  fi
  if [ -n "$run_lap" ]; then
    run_rel="$(python3 -I -c 'import re,sys,datetime as d
def p(v):
    m=re.match(r"^(\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2})(?:\.(\d{1,9}))?Z$",v.strip())
    if not m: raise ValueError
    return (d.datetime.strptime(m.group(1),"%Y-%m-%dT%H:%M:%S"), int((m.group(2) or "0").ljust(9,"0")))
print("behind" if p(sys.argv[1]) < p(sys.argv[2]) else "ok")' "$completed" "$run_lap" 2>/dev/null || echo behind)"
  fi
  if [ "$run_rel" = behind ]; then
    step drain_gate blocked "PEARL_COORDINATOR_DB lags the live coordinator's own retention report"
    set_next drain_gate blocked "Check PEARL_COORDINATOR_DB" "" \
      "the last on-demand retention run reported a lap completed at $run_lap, but $db reports last_lap_completed_at_utc=${completed:-?}; PEARL_COORDINATOR_DB must be the live coordinator's database"
    return
  fi
  if [[ "$laps" =~ ^[0-9]+$ ]] && [ "$laps" -gt 0 ] && [ "$overdue" = 0 ] && [[ "$lap_age" =~ ^[0-9]+$ ]] && [ "$lap_age" -le 129600 ]; then
    step drain_gate "done" "last lap completed ${rest#*|} caught up: 0 overdue of ${eligible} eligible requests"
  else
    step drain_gate blocked "retention has not caught up (laps_completed=${laps:-?} last_lap_overdue_requests=${overdue:-?} last_lap_age_seconds=${lap_age:-?})"
    set_next drain_gate blocked "Wait for settlement-evidence retention to catch up" "" \
      "the conversion rewrites the whole file, so it waits until a retention lap completed within 36 hours selects no overdue request (backlog_drained=true in the nightly log, or after an on-demand run: PEARL_RUNTIME_TASK=retention-run); now laps_completed=${laps:-?} last_lap_overdue_requests=${overdue:-?} last_lap_eligible_requests=${eligible:-?} last_lap_age_seconds=${lap_age:-?}"
    return
  fi

  step convert pending ""
  set_next convert mutate "Convert the coordinator database files to auto_vacuum=INCREMENTAL (one-time)" \
"ssh \"\$PEARL_SSH\" 'bash -s -- $db $sqlite $unit $ulock $dlock $olock $healthz' <<'REMOTE'
set -euo pipefail
trap '' PIPE
umask 077
db=\"\$1\"; sqlite=\"\$2\"; unit=\"\$3\"; healthz=\"\$7\"
# The Pearl locks are 0600 regular files (the config guard refuses others).
for l in \"\$4\" \"\$5\" \"\$6\"; do
  if [ -L \"\$l\" ]; then echo \"refused: lock \$l is a symlink\" >&2; exit 1; fi
  [ -e \"\$l\" ] || : >> \"\$l\"
done
exec 7>>\"\$4\"; flock -n 7 || { echo \"lock busy: \$4\" >&2; exit 1; }
exec 8>>\"\$5\"; flock -n 8 || { echo \"lock busy: \$5\" >&2; exit 1; }
exec 9>>\"\$6\"; flock -n 9 || { echo \"lock busy: \$6\" >&2; exit 1; }
files=\"\$db\"; [ ! -e \"\$db.route-snapshots\" ] || files=\"\$files \$db.route-snapshots\"
audit=\"\$(dirname \"\$db\")/coordinator-audit.db\"; [ ! -e \"\$audit\" ] || files=\"\$files \$audit\"
need=0
for f in \$files; do
  [ -f \"\$f\" ] && [ ! -L \"\$f\" ] || { echo \"refused: \$f is not a regular file\" >&2; exit 1; }
  need=\$((need + \$(wc -c < \"\$f\")))
done
# A fresh backup copy, VACUUM's temporary copy (kept next to the files by
# SQLITE_TMPDIR), and the rewritten file's WAL, all on this filesystem.
export SQLITE_TMPDIR=\"\$(dirname \"\$db\")\"
want=\$((need * 3))
free=\$((\$(df -Pk \"\$(dirname \"\$db\")\" | awk 'NR == 2 { print \$4 }') * 1024))
[ \"\$free\" -gt \"\$want\" ] || { echo \"refused: the conversion needs about \$want free bytes, \$free free\" >&2; exit 1; }
stamp=\$(date -u +%Y%m%dT%H%M%SZ)
keep_stopped=0
trap '[ \"\$keep_stopped\" = 1 ] || systemctl start -- \"\$unit\"' EXIT
systemctl stop -- \"\$unit\"
for f in \$files; do
  if [ \"\$(\"\$sqlite\" \"\$f\" 'PRAGMA quick_check;')\" != ok ]; then
    echo \"refused: quick_check failed on \$f before the conversion; nothing was changed\" >&2
    exit 1
  fi
done
for f in \$files; do
  backup=\"\$f.pre-incremental-\$stamp\"
  \"\$sqlite\" \"\$f\" \"VACUUM INTO '\$backup';\"
  echo \"backup: \$backup\" >&2
  owner=\$(ls -ln \"\$f\" | awk '{ print \$3 \":\" \$4 }')
  \"\$sqlite\" \"\$f\" 'PRAGMA auto_vacuum = INCREMENTAL; VACUUM;'
  if [ \"\$(\"\$sqlite\" \"\$f\" 'PRAGMA quick_check;')\" != ok ]; then
    keep_stopped=1
    echo \"quick_check failed on \$f after VACUUM: the coordinator stays stopped; restore \$f from \$backup\" >&2
    exit 1
  fi
  [ \"\$(\"\$sqlite\" \"\$f\" 'PRAGMA auto_vacuum;')\" = 2 ] || { echo \"auto_vacuum is not INCREMENTAL on \$f (backup: \$backup)\" >&2; exit 1; }
  # WAL side files this shell created must stay the coordinator's; never
  # follow a link.
  for x in \"\$f-wal\" \"\$f-shm\"; do
    if [ -L \"\$x\" ]; then echo \"refused: \$x is a symlink\" >&2; exit 1; fi
    [ ! -e \"\$x\" ] || chown -h \"\$owner\" \"\$x\"
  done
done
trap - EXIT
systemctl start -- \"\$unit\"
for _ in \$(seq 90); do curl -sf \"\$healthz\" >/dev/null && exit 0; sleep 2; done
echo \"coordinator not healthy after the conversion\" >&2; exit 1
REMOTE"
  next_meta convert "$RETENTION_DOC" "$VACUUM_DOWNTIME" convert
}

# plain_args ARG...: refuse anything that is not a plain absolute path, URL
# or unit name before it reaches a remote command line.
plain_args() {
  local a
  for a in "$@"; do
    [[ "$a" =~ ^[A-Za-z0-9_./:@+=-]+$ ]] || refuse "unsafe Pearl argument: $a"
  done
}

retention_run_layout() {
  RR_UNIT="${PEARL_COORDINATOR_UNIT:-macprovider-coordinator}"
  RR_WAIT="${RETENTION_RUN_WAIT_MAX_S:-15300}"
  RR_POLL="${RETENTION_RUN_POLL_S:-30}"
  RR_NIGHTLY="${PEARL_RETENTION_NIGHTLY_UTC:-03:00}"
  plain_args "$PEARL_COORDINATOR_CONFIG" "$PEARL_COORDINATOR_OVERLAY" "$RR_UNIT" "$PEARL_PROC_ROOT"
  [[ "$PEARL_COORDINATOR_ADMIN_URL" =~ ^http://(127\.0\.0\.1|\[::1\]|localhost):[0-9]+$ ]] ||
    refuse "PEARL_COORDINATOR_ADMIN_URL must be http://127.0.0.1:PORT (Pearl's loopback admin listener)"
  [[ "$RR_WAIT" =~ ^[0-9]{1,6}$ ]] && [[ "$RR_POLL" =~ ^[0-9]{1,3}$ ]] && [ "$RR_POLL" -le 300 ] ||
    refuse "RETENTION_RUN_WAIT_MAX_S must be whole seconds and RETENTION_RUN_POLL_S at most 300"
  [[ "$RR_NIGHTLY" =~ ^([01][0-9]|2[0-3]):[0-5][0-9]$ ]] || refuse "PEARL_RETENTION_NIGHTLY_UTC must be HH:MM"
}

gather_retention_run() {
  OPS_SCOPE="$RETENTION_SCOPE"
  NEXT_RUNBOOK="$RETENTION_DOC"
  retention_run_layout
  local in_window
  # The coordinator's nightly job starts retention at 03:00 UTC (then the
  # ledger rollup); an on-demand run in the ten minutes before it would take
  # the shared lock from it.
  in_window="$(python3 -I -c 'import sys,datetime as d
n=d.datetime.now(d.timezone.utc); h,m=map(int,sys.argv[1].split(":"))
s=n.replace(hour=h,minute=m,second=0,microsecond=0)
s=s+d.timedelta(days=1) if s<n-d.timedelta(minutes=10) else s
print("yes" if s-d.timedelta(minutes=10)<=n<s else "no")' "$RR_NIGHTLY")"
  if marker_done "$RETENTION_SCOPE" run; then
    local f
    for f in recorded_at status deleted_requests backlog_drained last_lap_overdue_requests stop_reason last_lap_completed_at_utc; do
      fact "retention_run_$f" "$(marker_field "$RETENTION_SCOPE" run "d.get(\"$f\")")"
    done
  fi
  if [ -z "${PEARL_SSH:-}" ]; then
    step window pending "PEARL_SSH is unset"
    set_next window blocked "Start an on-demand retention run" "" "PEARL_SSH is unset"
    return
  fi
  if [ "$in_window" = yes ]; then
    step window blocked "within ten minutes of the nightly run ($RR_NIGHTLY UTC)"
    set_next window blocked "Start an on-demand retention run" "" \
      "the nightly retention run starts at $RR_NIGHTLY UTC; run this outside the ten minutes before it (a run in progress is refused by the coordinator itself)"
    return
  fi
  step window "done" "outside the nightly start window"
  # Done only for a run that completed without refusal or error and whose
  # reported lap is caught up and under 36 hours old: backlog_drained alone
  # is carried over from an older lap when a run stops before its own lap.
  local fresh=false
  if marker_done "$RETENTION_SCOPE" run &&
    python3 -I - "$(marker_path "$RETENTION_SCOPE" run)" <<'PY'
import datetime as d, json, sys
r = json.load(open(sys.argv[1]))
v = r.get("last_lap_completed_at_utc") or ""
try:
    t = d.datetime.strptime(v[:19], "%Y-%m-%dT%H:%M:%S").replace(tzinfo=d.timezone.utc)
except ValueError:
    sys.exit(1)
age = (d.datetime.now(d.timezone.utc) - t).total_seconds()
ok = (r.get("backlog_drained") is True and r.get("last_lap_overdue_requests") == 0 and not r.get("error")
      and not str(r.get("status", "")).startswith("refused") and v.endswith("Z") and 0 <= age <= 129600)
sys.exit(0 if ok else 1)
PY
  then
    fresh=true
  fi
  if [ "$fresh" = true ]; then
    step run "done" "the last on-demand run reports a caught-up lap under 36 hours old"
    set_next "done" "done" "retention is caught up; next: PEARL_RUNTIME_TASK=retention-vacuum-conversion" ""
    return
  fi
  step run pending ""
  set_next run mutate "Start one on-demand settlement-evidence retention run on Pearl and wait for its report" \
    "scripts/ops/pearl-runtime.sh _retention-run"
  next_meta run "$RETENTION_DOC" "$RETENTION_RUN_DOWNTIME"
}

# _retention-run: runs lib/pearl-retention-run.py on Pearl (next --run only),
# prints the report fields and records them in the retention-run/run marker.
retention_run_internal() {
  [ "${MACPROVIDER_OPS_ENTRYPOINT:-}" = 1 ] ||
    refuse "_retention-run runs only from 'PEARL_RUNTIME_TASK=retention-run $0 next --run' (live-ops lock)"
  require_pearl_ssh
  retention_run_layout
  local out rc=0
  out="$(pearl_ssh "python3 - run --config $PEARL_COORDINATOR_CONFIG --overlay $PEARL_COORDINATOR_OVERLAY \
--unit $RR_UNIT --proc $PEARL_PROC_ROOT --admin-url $PEARL_COORDINATOR_ADMIN_URL \
--wait-max-s $RR_WAIT --poll-s $RR_POLL --nightly-utc $RR_NIGHTLY" < "$OPS_LIB_DIR/pearl-retention-run.py")" || rc=$?
  [ "$rc" = 0 ] || return "$rc"
  local extra
  extra="$(python3 -I -c 'import json,sys
d=json.loads(sys.argv[1])
# An error report may lack the lap fields and stop_reason; status is always set.
bad=[] if isinstance(d.get("status"),str) and d["status"] else ["status"]
if bad: sys.exit("report lacks "+",".join(bad))
print(json.dumps(d,sort_keys=True))' "$out")" || die "the retention run report is malformed"
  python3 -I -c 'import json,sys
d=json.loads(sys.argv[1])
for k in ("status","deleted_requests","backlog_drained","last_lap_overdue_requests","stop_reason","laps_completed","last_lap_completed_at_utc","error"):
    if k in d: print("%s: %s" % (k, json.dumps(d[k]) if isinstance(d[k], bool) else d[k]))' "$extra"
  mark_done "$RETENTION_SCOPE" run "on-demand retention run" "$extra"
  log "recorded the run in $(marker_path "$RETENTION_SCOPE" run)"
  # A refusal or error is recorded (its lap fields are still the live state)
  # but the step failed; the task offers the run again.
  python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); sys.exit(1 if d.get("error") or d["status"].startswith("refused") else 0)' "$extra" ||
    die "the retention run ended with status $(json_field_str "$extra" 'd["status"]'); read its report above"
}

# pearl_config_layout: the Pearl layout flags of lib/pearl-cli-config.py
# (PEARL_LAYOUT), shared by the compute-integrity and vision-qualification tasks.
pearl_config_layout() {
  CI_UNIT="${PEARL_COORDINATOR_UNIT:-macprovider-coordinator}"
  CI_HEALTHZ="${PEARL_COORDINATOR_HEALTHZ_URL:-http://127.0.0.1:8444/healthz}"
  CI_UPDATER_LOCK="${PEARL_UPDATER_LOCK:-/run/lock/macprovider-pearl-updater.lock}"
  plain_args "$PEARL_COORDINATOR_CONFIG" "$PEARL_COORDINATOR_OVERLAY" "$CI_UNIT" "$PEARL_INSTALL_ROOT" \
    "$PEARL_CONFIG_GUARD" "$CI_UPDATER_LOCK" "$PEARL_BACKUP_ROOT" "$CI_HEALTHZ" "$PEARL_PROC_ROOT"
  # The root helper polls it during the restart: Pearl's loopback only.
  [[ "$CI_HEALTHZ" =~ ^http://(127\.0\.0\.1|\[::1\]|localhost):[0-9]+/[A-Za-z0-9._/-]*$ ]] ||
    refuse "PEARL_COORDINATOR_HEALTHZ_URL must be an http://127.0.0.1:PORT/ URL (Pearl's loopback)"
  PEARL_LAYOUT="--config $PEARL_COORDINATOR_CONFIG --overlay $PEARL_COORDINATOR_OVERLAY --unit $CI_UNIT \
--install-root $PEARL_INSTALL_ROOT --guard $PEARL_CONFIG_GUARD \
--guard-sha256 $(shasum -a 256 "$REPO_ROOT/scripts/lib/coordinator_config_guard.py" | awk '{print $1}') \
--updater-lock $CI_UPDATER_LOCK --backup-root $PEARL_BACKUP_ROOT --healthz $CI_HEALTHZ --proc $PEARL_PROC_ROOT"
}

ci_layout() {
  pearl_config_layout
  [[ "$PEARL_COMPUTE_INTEGRITY_CORPUS_PATH" =~ ^/[A-Za-z0-9._/-]+$ ]] ||
    refuse "PEARL_COMPUTE_INTEGRITY_CORPUS_PATH must be an absolute plain path"
  CI_LAYOUT="$PEARL_LAYOUT --ci-corpus $PEARL_COMPUTE_INTEGRITY_CORPUS_PATH"
}

# ci_local_corpus: validate COMPUTE_INTEGRITY_CORPUS into CI_SHA/CI_PROMPTS, or
# leave CI_ERR set. The file must stay out of the repository and private.
ci_local_corpus() {
  CI_SHA=""; CI_PROMPTS=""; CI_ERR=""
  local corpus="${COMPUTE_INTEGRITY_CORPUS:-}" real out
  if [ -z "$corpus" ]; then
    CI_ERR="COMPUTE_INTEGRITY_CORPUS is unset: set it to the private corpus file (build one with scripts/compute-integrity-corpus.py)"
    return
  fi
  real="$(python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$corpus")"
  # Inside this repository or any git work tree: one `git add` from public.
  if python3 -I -c 'import os,sys
d=os.path.dirname(sys.argv[1])
while True:
    if os.path.lexists(os.path.join(d,".git")): sys.exit(0)
    if os.path.dirname(d)==d: sys.exit(1)
    d=os.path.dirname(d)' "$real"; then
    CI_ERR="COMPUTE_INTEGRITY_CORPUS is inside the repository (or another git work tree); keep the private corpus outside it"
    return
  fi
  if ! out="$(python3 -I "$OPS_LIB_DIR/pearl-cli-config.py" validate-corpus "$real" 2>&1)"; then
    CI_ERR="the local corpus fails the coordinator's corpus rules: $(printf '%s' "$out" | tail -n 1 | cut -c1-200)"
    return
  fi
  if [ "$(json_field_str "$out" 'd["private"]')" != true ]; then
    CI_ERR="the local corpus is readable by group or others; chmod 600 it"
    return
  fi
  CI_SHA="$(json_field_str "$out" 'd["sha256"]')"
  CI_PROMPTS="$(json_field_str "$out" 'd["prompts"]')"
  CI_CORPUS_REAL="$real"
}

json_field_str() { printf '%s' "$1" > "$OPS_TMP_DIR/field.json"; json_field "$OPS_TMP_DIR/field.json" "$2"; }

gather_compute_integrity() {
  OPS_SCOPE="compute-integrity-enable"
  NEXT_RUNBOOK="$CI_DOC"
  ci_layout
  ci_local_corpus
  if [ -n "$CI_ERR" ]; then
    step corpus pending "$CI_ERR"
  else
    step corpus "done" "$CI_PROMPTS prompts, sha256 $CI_SHA"
    fact local_corpus_sha256 "$CI_SHA"
    fact local_corpus_prompts "$CI_PROMPTS"
  fi
  if [ -z "${PEARL_SSH:-}" ]; then
    step pearl_state blocked "PEARL_SSH is unset"
    set_next pearl_state blocked "Read compute-integrity state on Pearl" "" "PEARL_SSH is unset"
    return
  fi
  local facts
  if ! facts="$(pearl_ssh "python3 - ci-facts $CI_LAYOUT" < "$OPS_LIB_DIR/pearl-cli-config.py" 2>"$OPS_TMP_DIR/ci.err")" ||
    [ -z "$(json_field_str "$facts" 'd["kill_switch"]')" ]; then
    step pearl_state blocked "cannot read compute-integrity state on Pearl"
    set_next pearl_state blocked "Read compute-integrity state on Pearl" "" \
      "ci-facts over ssh failed: $(tail -n 1 "$OPS_TMP_DIR/ci.err" | safe_remote_output | cut -c1-200)"
    return
  fi
  local k installed kill path enabled loaded invalid
  for k in effective_corpus_path installed_sha256 installed_mode_ok loaded_matches_installed kill_switch scoring_enabled corpus_loaded_prompts corpus_invalid private_corpus_missing; do
    fact "pearl_ci_$k" "$(json_field_str "$facts" "d[\"$k\"]")"
  done
  installed="$(json_field_str "$facts" 'd["installed_sha256"]')"
  kill="$(json_field_str "$facts" 'd["kill_switch"]')"
  path="$(json_field_str "$facts" 'd["effective_corpus_path"]')"
  enabled="$(json_field_str "$facts" 'd["scoring_enabled"]')"
  loaded="$(json_field_str "$facts" 'd["corpus_loaded_prompts"]')"
  invalid="$(json_field_str "$facts" 'd["corpus_invalid"]')"
  step pearl_state "done" "corpus_path=${path:-unset} scoring_enabled=${enabled:-unknown}"
  if [ "$kill" = true ]; then
    set_next pearl_state blocked "Enable compute-integrity scoring" "" \
      "compute_integrity.scoring.enabled is false on Pearl (the kill switch); this task does not override it"
    return
  fi
  local scheduled=false
  # The overlay must own the setting: a base-only path is replaced by the
  # next coordinator.yaml release.
  if [ "$path" = "$PEARL_COMPUTE_INTEGRITY_CORPUS_PATH" ] &&
    [ "$(json_field_str "$facts" 'd["overlay_corpus_path"]')" = "$PEARL_COMPUTE_INTEGRITY_CORPUS_PATH" ] && [ -n "$installed" ] && [ "$enabled" = true ] &&
    [ "$invalid" = false ] && [[ "$loaded" =~ ^[0-9]+$ ]] && [ "$loaded" -gt 0 ] &&
    [ "$(json_field_str "$facts" 'd["loaded_matches_installed"]')" = true ] &&
    [ "$(json_field_str "$facts" 'd["installed_mode_ok"]')" = true ]; then
    scheduled=true
  fi
  # A local corpus that is set must be valid and be the installed one; unset
  # (another machine) reads Pearl's state alone.
  if [ "$scheduled" = true ] && { [ -z "${COMPUTE_INTEGRITY_CORPUS:-}" ] || [ "$installed" = "$CI_SHA" ]; }; then
    step enable "done" ""
    step scheduled "done" "scheduling enabled with $loaded private prompts (sha256 $installed)"
    set_next "done" "done" "compute-integrity scoring is scheduled with the private corpus" ""
    return
  fi
  step enable pending ""
  step scheduled pending "scoring_enabled=${enabled:-unknown} corpus_loaded_prompts=${loaded:-none}"
  if [ -n "$CI_ERR" ]; then
    set_next corpus blocked "Choose the private compute-integrity corpus" "" "$CI_ERR"
    return
  fi
  set_next enable mutate "Install the private corpus on Pearl, set compute_integrity.scoring.corpus_path in the overlay, restart once" \
    "scripts/ops/pearl-runtime.sh _compute-integrity-enable $CI_SHA"
  next_meta enable "$CI_DOC" "$CI_DOWNTIME"
}

# _compute-integrity-enable SHA256: stage the validated local corpus on Pearl
# (root-only, next to its target) and run lib/pearl-cli-config.py
# apply-compute-integrity under both Pearl locks (next --run only).
ci_enable_internal() {
  [ "${MACPROVIDER_OPS_ENTRYPOINT:-}" = 1 ] ||
    refuse "_compute-integrity-enable runs only from 'PEARL_RUNTIME_TASK=compute-integrity-enable $0 next --run' (live-ops lock, downtime banner)"
  require_pearl_ssh
  ci_layout
  ci_local_corpus
  [ -z "$CI_ERR" ] || refuse "$CI_ERR"
  [ "$CI_SHA" = "${1:-}" ] || refuse "the local corpus changed since status (sha256 $CI_SHA, expected ${1:-?}); run status again"
  local staged
  staged="$(dirname "$PEARL_COMPUTE_INTEGRITY_CORPUS_PATH")/.compute-integrity-corpus.staging"
  # noclobber after rm: the staged copy is a new root-only file, never a link target.
  local rc=0
  pearl_ssh "set -eu; umask 077; s=$staged; rm -f -- \"\$s\"; set -o noclobber; cat > \"\$s\"" < "$CI_CORPUS_REAL" || rc=$?
  if [ "$rc" = 0 ]; then
    pearl_ssh "python3 - apply-compute-integrity $CI_LAYOUT --ci-staged $staged --ci-sha256 $CI_SHA" \
      < "$OPS_LIB_DIR/pearl-cli-config.py" || rc=$?
  fi
  if [ "$rc" != 0 ]; then
    # The helper removes the staged copy itself; this covers a failure before
    # it ran (ssh, interpreter). Best effort: report the original failure.
    pearl_ssh "rm -f -- $staged" </dev/null || log "could not remove $staged on Pearl; remove it by hand"
    return "$rc"
  fi
}

# vq_local_record: validate VISION_QUALIFICATION_FILE into VQ_SHA and the
# canonical copy VQ_CANON, or leave VQ_ERR set. The record names a provider:
# it stays out of the repository (public) and private.
vq_local_record() {
  VQ_SHA=""; VQ_ERR=""; VQ_CANON="$OPS_TMP_DIR/vision-qualification.json"
  local file="${VISION_QUALIFICATION_FILE:-}" real out
  if [ -z "$file" ]; then
    VQ_ERR="VISION_QUALIFICATION_FILE is unset: set it to the private, operator-reviewed qualification record (JSON or YAML, the 15 routing.vision_qualifications fields)"
    return
  fi
  real="$(python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$file")"
  if python3 -I -c 'import os,sys
d=os.path.dirname(sys.argv[1])
while True:
    if os.path.lexists(os.path.join(d,".git")): sys.exit(0)
    if os.path.dirname(d)==d: sys.exit(1)
    d=os.path.dirname(d)' "$real"; then
    VQ_ERR="VISION_QUALIFICATION_FILE is inside the repository (or another git work tree); keep the private record outside it"
    return
  fi
  rm -f "$VQ_CANON"
  # The helper owns every file check (one descriptor: no symlink, one link,
  # this user's, mode 0600, private directory) and the record rules. It gets
  # the path as given: the resolved one above is for the repository check only.
  if ! out="$(python3 -I "$OPS_LIB_DIR/pearl-cli-config.py" validate-vision-qualification "$file" "$VQ_CANON" 2>&1)"; then
    VQ_ERR="the qualification record is refused (private file and routing.vision_qualifications rules): $(printf '%s' "$out" | tail -n 1 | cut -c1-300)"
    return
  fi
  VQ_SHA="$(json_field_str "$out" 'd["entry_sha256"]')"
}

gather_vision_qualification() {
  OPS_SCOPE="vision-qualification"
  NEXT_RUNBOOK="$VQ_DOC"
  pearl_config_layout
  vq_local_record
  if [ -n "$VQ_ERR" ]; then
    step record pending "$VQ_ERR"
  else
    step record "done" "15 fields, entry sha256 ${VQ_SHA:0:12}"
    fact local_entry_sha256 "$VQ_SHA"
  fi
  if [ -z "${PEARL_SSH:-}" ]; then
    step pearl_state blocked "PEARL_SSH is unset"
    set_next pearl_state blocked "Read the vision qualification state on Pearl" "" "PEARL_SSH is unset"
    return
  fi
  local facts
  if ! facts="$(pearl_ssh "python3 - vq-facts $PEARL_LAYOUT" < "$OPS_LIB_DIR/pearl-cli-config.py" 2>"$OPS_TMP_DIR/vq.err")" ||
    [ -z "$(json_field_str "$facts" 'd["applied"]')" ]; then
    step pearl_state blocked "cannot read the vision qualification state on Pearl"
    set_next pearl_state blocked "Read the vision qualification state on Pearl" "" \
      "vq-facts over ssh failed: $(tail -n 1 "$OPS_TMP_DIR/vq.err" | safe_remote_output | cut -c1-200)"
    return
  fi
  local entries applied valid
  entries="$(json_field_str "$facts" '" ".join(d["overlay_entries_sha256"]) if d["overlay_entries_sha256"] is not None else "absent"')"
  applied="$(json_field_str "$facts" 'd["applied"]')"
  valid="$(json_field_str "$facts" '"absent" if d["overlay_entries_valid"] is None else str(d["overlay_entries_valid"])')"
  fact pearl_vq_overlay_entries_sha256 "$entries"
  fact pearl_vq_overlay_entries_valid "$valid"
  fact pearl_vq_overlay_sets_routing "$(json_field_str "$facts" 'd["overlay_sets_routing"]')"
  fact pearl_vq_base_entries "$(json_field_str "$facts" 'd["base_entries"]')"
  fact pearl_vq_config_applied "$applied"
  step pearl_state "done" "overlay entries: ${entries:-none} applied=$applied"
  # A live entry the record rules reject is never done, whatever booted.
  if [ "$valid" != True ] && [ "$valid" != absent ]; then
    step vision_qualification blocked "the overlay's routing.vision_qualifications fails the record rules"
    set_next vision_qualification blocked "Reconcile the Pearl overlay's vision qualification" "" \
      "the Pearl overlay's routing.vision_qualifications entry fails the record rules ($(json_field_str "$facts" 'd["overlay_invalid_reason"]' | cut -c1-200)); reconcile it first"
    return
  fi
  # Done: the overlay holds exactly this one entry and the running coordinator
  # booted with the files on disk (the qualification list is read at boot
  # only). A local record that is set must be valid and be the installed one;
  # unset (another machine) reads Pearl's state alone.
  if [ "$applied" = true ] && [[ "$entries" =~ ^[0-9a-f]{64}$ ]] &&
    { [ -z "${VISION_QUALIFICATION_FILE:-}" ] || [ "$entries" = "$VQ_SHA" ]; }; then
    step vision_qualification "done" "entry sha256 ${entries:0:12} is live"
    set_next "done" "done" "the operator-reviewed vision qualification is in the overlay and loaded" ""
    return
  fi
  step vision_qualification pending ""
  if [ -n "$VQ_ERR" ]; then
    set_next record blocked "Choose the private vision qualification record" "" "$VQ_ERR"
    return
  fi
  if [ "$entries" != absent ] && [ "$entries" != "$VQ_SHA" ]; then
    set_next vision_qualification blocked "Install the vision qualification on Pearl" "" \
      "the Pearl overlay already sets a different routing.vision_qualifications (entries: ${entries:-none}); reconcile it first"
    return
  fi
  set_next vision_qualification mutate "Set routing.vision_qualifications in the Pearl overlay to the reviewed record (entry sha256 ${VQ_SHA:0:12}), restart once" \
    "scripts/ops/pearl-runtime.sh _vision-qualification $VQ_SHA"
  next_meta vision_qualification "$VQ_DOC" "$VQ_DOWNTIME"
}

# _vision-qualification SHA256: stage the validated canonical record on Pearl
# (root-only, next to the overlay) and run lib/pearl-cli-config.py
# apply-vision-qualification under both Pearl locks (next --run only).
vq_internal() {
  [ "${MACPROVIDER_OPS_ENTRYPOINT:-}" = 1 ] ||
    refuse "_vision-qualification runs only from 'PEARL_RUNTIME_TASK=vision-qualification $0 next --run' (live-ops lock, downtime banner)"
  require_pearl_ssh
  pearl_config_layout
  vq_local_record
  [ -z "$VQ_ERR" ] || refuse "$VQ_ERR"
  [ "$VQ_SHA" = "${1:-}" ] || refuse "the local record changed since status (entry sha256 ${VQ_SHA:0:12}, expected ${1:-?}); run status again"
  local staged rc=0
  staged="$(dirname "$PEARL_COORDINATOR_OVERLAY")/.vision-qualification.staging"
  pearl_ssh "set -eu; umask 077; s=$staged; rm -f -- \"\$s\"; set -o noclobber; cat > \"\$s\"" < "$VQ_CANON" || rc=$?
  if [ "$rc" = 0 ]; then
    pearl_ssh "python3 - apply-vision-qualification $PEARL_LAYOUT --vq-staged $staged --vq-sha256 $VQ_SHA" \
      < "$OPS_LIB_DIR/pearl-cli-config.py" || rc=$?
  fi
  if [ "$rc" != 0 ]; then
    pearl_ssh "rm -f -- $staged" </dev/null || log "could not remove $staged on Pearl; remove it by hand"
    return "$rc"
  fi
}

# ro_local: validate COMPUTE_INTEGRITY_REFERENCE_OPERATORS into RO_SHA,
# RO_HEX and RO_COUNT, or leave RO_ERR set. A key can name a provider: only
# the count and digest are ever printed. The value "none" removes the overlay
# key (RO_REMOVE=1, RO_SHA=none).
ro_local() {
  RO_SHA=""; RO_HEX=""; RO_COUNT=""; RO_ERR=""; RO_REMOVE=""
  local list="${COMPUTE_INTEGRITY_REFERENCE_OPERATORS:-}" out
  if [ -z "$list" ]; then
    RO_ERR="COMPUTE_INTEGRITY_REFERENCE_OPERATORS is unset: set it to the Malibu-operated scorer operator keys (github:<user id> or provider:<provider id>, comma-separated), or none to remove them"
    return
  fi
  if [ "$list" = none ]; then
    RO_REMOVE=1; RO_SHA=none; RO_COUNT=0
    return
  fi
  if ! out="$(python3 -I "$OPS_LIB_DIR/pearl-cli-config.py" validate-reference-operators "$list" 2>&1)"; then
    RO_ERR="the reference operator list fails the coordinator's rules: $(printf '%s' "$out" | tail -n 1 | cut -c1-200)"
    return
  fi
  RO_SHA="$(json_field_str "$out" 'd["sha256"]')"
  RO_HEX="$(json_field_str "$out" 'd["hex"]')"
  RO_COUNT="$(json_field_str "$out" 'd["count"]')"
}

gather_reference_operators() {
  OPS_SCOPE="compute-integrity-reference-operators"
  NEXT_RUNBOOK="$CI_DOC"
  pearl_config_layout
  ro_local
  if [ -n "$RO_ERR" ]; then
    step operators pending "$RO_ERR"
  elif [ -n "$RO_REMOVE" ]; then
    step operators "done" "none: remove the overlay key"
    fact local_reference_operators_sha256 none
    fact local_reference_operators_count 0
  else
    step operators "done" "$RO_COUNT keys, sha256 ${RO_SHA:0:12}"
    fact local_reference_operators_sha256 "$RO_SHA"
    fact local_reference_operators_count "$RO_COUNT"
  fi
  if [ -z "${PEARL_SSH:-}" ]; then
    step pearl_state blocked "PEARL_SSH is unset"
    set_next pearl_state blocked "Read the compute-integrity reference operators on Pearl" "" "PEARL_SSH is unset"
    return
  fi
  local facts
  if ! facts="$(pearl_ssh "python3 - ro-facts $PEARL_LAYOUT" < "$OPS_LIB_DIR/pearl-cli-config.py" 2>"$OPS_TMP_DIR/ro.err")" ||
    [ -z "$(json_field_str "$facts" 'd["applied"]')" ]; then
    step pearl_state blocked "cannot read the compute-integrity reference operators on Pearl"
    set_next pearl_state blocked "Read the compute-integrity reference operators on Pearl" "" \
      "ro-facts over ssh failed: $(tail -n 1 "$OPS_TMP_DIR/ro.err" | safe_remote_output | cut -c1-200)"
    return
  fi
  local sha count valid applied logged base predates
  sha="$(json_field_str "$facts" 'd["overlay_sha256"]')"
  count="$(json_field_str "$facts" 'd["overlay_count"]')"
  valid="$(json_field_str "$facts" '"absent" if d["overlay_valid"] is None else d["overlay_valid"]')"
  applied="$(json_field_str "$facts" 'd["applied"]')"
  logged="$(json_field_str "$facts" 'd["logged_count"]')"
  fact pearl_ro_overlay_sha256 "${sha:-none}"
  fact pearl_ro_overlay_count "${count:-absent}"
  base="$(json_field_str "$facts" 'd["base_count"]')"
  predates="$(json_field_str "$facts" 'd["predates_reference_operators"]')"
  fact pearl_ro_base_count "$base"
  fact pearl_ro_config_applied "$applied"
  fact pearl_ro_logged_count "${logged:-none}"
  step pearl_state "done" "overlay reference_operators=${count:-absent} logged=${logged:-none} applied=$applied"
  # A coordinator that logs no reference_operators count predates FR-26: an
  # overlay edit would cost a restart it cannot honour, then a rollback.
  if [ "$predates" = true ]; then
    step reference_operators blocked "the running coordinator predates SPEC-036 FR-26 (no reference_operators count logged)"
    set_next reference_operators blocked "Release the Pearl runtime first" "" \
      "the running coordinator predates SPEC-036 FR-26 and logs no reference_operators count; release the runtime first"
    return
  fi
  if [ -n "$RO_REMOVE" ]; then
    if [ "$valid" = absent ] && [ "$applied" = true ] && [ "$logged" = "$base" ]; then
      step reference_operators "done" "the overlay sets no reference operators; $base from the base config are live"
      set_next "done" "done" "the Pearl overlay sets no compute-integrity reference operators" ""
      return
    fi
    step reference_operators pending ""
    set_next reference_operators mutate "Remove compute_integrity.scoring.reference_operators from the Pearl overlay, restart once" \
      "scripts/ops/pearl-runtime.sh _compute-integrity-reference-operators none"
    next_meta reference_operators "$CI_DOC" "$RO_DOWNTIME"
    return
  fi
  if [ "$valid" = false ]; then
    step reference_operators blocked "the overlay's compute_integrity.scoring.reference_operators fails the coordinator's rules"
    set_next reference_operators blocked "Reconcile the Pearl overlay's reference operators" "" \
      "the Pearl overlay's compute_integrity.scoring.reference_operators fails the coordinator's rules; reconcile it first (or remove it with none)"
    return
  fi
  # Done: the overlay holds the list, the running coordinator booted with the
  # files on disk and logged that many reference operators. A local list that
  # is set must be the installed one; unset (another machine) reads Pearl's
  # state alone.
  if [ -n "$sha" ] && [ "$applied" = true ] && [ "$logged" = "$count" ] &&
    { [ -z "${COMPUTE_INTEGRITY_REFERENCE_OPERATORS:-}" ] || [ "$sha" = "$RO_SHA" ]; }; then
    step reference_operators "done" "$count reference operators are live (sha256 ${sha:0:12})"
    set_next "done" "done" "compute-integrity scoring uses $count reference operators" ""
    return
  fi
  step reference_operators pending ""
  if [ -n "$RO_ERR" ]; then
    set_next operators blocked "Choose the reference operator keys" "" "$RO_ERR"
    return
  fi
  set_next reference_operators mutate "Set compute_integrity.scoring.reference_operators in the Pearl overlay ($RO_COUNT keys, sha256 ${RO_SHA:0:12}), restart once" \
    "scripts/ops/pearl-runtime.sh _compute-integrity-reference-operators $RO_SHA"
  next_meta reference_operators "$CI_DOC" "$RO_DOWNTIME"
}

# _compute-integrity-reference-operators SHA256|none: run lib/pearl-cli-config.py
# apply-reference-operators under both Pearl locks (next --run only). The list
# travels hex-encoded, so no key reaches a remote shell as text; none removes
# the overlay key.
ro_internal() {
  [ "${MACPROVIDER_OPS_ENTRYPOINT:-}" = 1 ] ||
    refuse "_compute-integrity-reference-operators runs only from 'PEARL_RUNTIME_TASK=compute-integrity-reference-operators $0 next --run' (live-ops lock, downtime banner)"
  require_pearl_ssh
  pearl_config_layout
  ro_local
  [ -z "$RO_ERR" ] || refuse "$RO_ERR"
  [ "$RO_SHA" = "${1:-}" ] || refuse "the reference operator list changed since status (sha256 ${RO_SHA:0:12}, expected ${1:-?}); run status again"
  if [ -n "$RO_REMOVE" ]; then
    pearl_ssh "python3 - apply-reference-operators $PEARL_LAYOUT --ro-remove" \
      < "$OPS_LIB_DIR/pearl-cli-config.py"
    return
  fi
  pearl_ssh "python3 - apply-reference-operators $PEARL_LAYOUT --ro-hex $RO_HEX --ro-sha256 $RO_SHA" \
    < "$OPS_LIB_DIR/pearl-cli-config.py"
}

# stream_ceiling_layout: the Pearl layout of the stream-ceiling task (SC_LAYOUT).
stream_ceiling_layout() {
  pearl_config_layout
  SC_GATEWAY_UNIT="${PEARL_GATEWAY_UNIT:-macprovider-gateway}"
  SC_GATEWAY_HEALTHZ="${PEARL_GATEWAY_HEALTHZ_URL:-http://127.0.0.1:9443/healthz}"
  plain_args "$PEARL_GATEWAY_CONFIG" "$SC_GATEWAY_UNIT" "$SC_GATEWAY_HEALTHZ"
  [[ "$PEARL_GATEWAY_CONFIG" =~ ^/[A-Za-z0-9._/-]+$ ]] || refuse "PEARL_GATEWAY_CONFIG must be an absolute plain path"
  [[ "$SC_GATEWAY_HEALTHZ" =~ ^http://(127\.0\.0\.1|\[::1\]|localhost):[0-9]+/[A-Za-z0-9._/-]*$ ]] ||
    refuse "PEARL_GATEWAY_HEALTHZ_URL must be an http://127.0.0.1:PORT/ URL (Pearl's loopback)"
  SC_LAYOUT="$PEARL_LAYOUT --gateway-config $PEARL_GATEWAY_CONFIG --gateway-unit $SC_GATEWAY_UNIT --gateway-healthz $SC_GATEWAY_HEALTHZ"
}

gather_stream_ceiling() {
  OPS_SCOPE="stream-ceiling"
  NEXT_RUNBOOK="$SC_DOC"
  stream_ceiling_layout
  if [ -z "${PEARL_SSH:-}" ]; then
    step pearl_state blocked "PEARL_SSH is unset"
    set_next pearl_state blocked "Read the streaming walls on Pearl" "" "PEARL_SSH is unset"
    return
  fi
  local facts
  if ! facts="$(pearl_ssh "python3 - sc-facts $SC_LAYOUT" < "$OPS_LIB_DIR/pearl-cli-config.py" 2>"$OPS_TMP_DIR/sc.err")" ||
    [ -z "$(json_field_str "$facts" 'd["coordinator_applied"]')" ]; then
    step pearl_state blocked "cannot read the streaming walls on Pearl"
    set_next pearl_state blocked "Read the streaming walls on Pearl" "" \
      "sc-facts over ssh failed: $(tail -n 1 "$OPS_TMP_DIR/sc.err" | safe_remote_output | cut -c1-200)"
    return
  fi
  local rt pht ceiling non_stream header planned violation capplied gapplied
  rt="$(json_field_str "$facts" 'd["coordinator_request_timeout_s"]')"
  pht="$(json_field_str "$facts" 'd["coordinator_provider_http_timeout_s"]')"
  ceiling="$(json_field_str "$facts" 'd["gateway_stream_ceiling_max_seconds"]')"
  non_stream="$(json_field_str "$facts" 'd["gateway_non_stream_request_seconds"]')"
  header="$(json_field_str "$facts" 'd["gateway_coordinator_header_timeout_seconds"]')"
  planned="$(json_field_str "$facts" '"; ".join(d["planned_coordinator"] + d["planned_gateway"])')"
  violation="$(json_field_str "$facts" 'd["c2_violation"]')"
  capplied="$(json_field_str "$facts" 'd["coordinator_applied"]')"
  gapplied="$(json_field_str "$facts" 'd["gateway_applied"]')"
  fact pearl_coordinator_request_timeout_s "$rt ($(json_field_str "$facts" 'd["coordinator_request_timeout_s_file"]'))"
  fact pearl_coordinator_provider_http_timeout_s "$pht ($(json_field_str "$facts" 'd["coordinator_provider_http_timeout_s_file"]'))"
  fact pearl_gateway_stream_ceiling_max_seconds "$ceiling"
  fact pearl_gateway_non_stream_request_seconds "$non_stream"
  fact pearl_gateway_coordinator_header_timeout_seconds "$header"
  fact pearl_stream_ceiling_planned "${planned:-none}"
  fact pearl_c2_violation "${violation:-none}"
  fact pearl_coordinator_config_applied "$capplied"
  fact pearl_gateway_config_applied "$gapplied"
  step pearl_state "done" "coordinator walls $rt/$pht s, gateway ceiling $ceiling s, non-stream $non_stream s"
  if [ -z "$planned" ] && [ -z "$violation" ] && [ "$capplied" = true ] && [ "$gapplied" = true ]; then
    step stream_ceiling "done" "coordinator walls $rt/$pht s cover the gateway ceiling $ceiling s; both services booted with them"
    set_next "done" "done" "the streaming walls are live: gateway ceiling $ceiling s, coordinator walls $rt/$pht s" ""
    return
  fi
  step stream_ceiling pending "${planned:-on disk, not yet booted}"
  set_next stream_ceiling mutate "Raise the Pearl streaming walls (${planned:-restart onto the on-disk walls}); restart the coordinator, then the gateway" \
    "scripts/ops/pearl-runtime.sh _stream-ceiling"
  next_meta stream_ceiling "$SC_DOC" "$SC_DOWNTIME"
}

# _stream-ceiling: run lib/pearl-cli-config.py apply-stream-ceiling under both
# Pearl locks (next --run only).
sc_internal() {
  [ "${MACPROVIDER_OPS_ENTRYPOINT:-}" = 1 ] ||
    refuse "_stream-ceiling runs only from 'PEARL_RUNTIME_TASK=stream-ceiling $0 next --run' (live-ops lock, downtime banner)"
  require_pearl_ssh
  stream_ceiling_layout
  pearl_ssh "python3 - apply-stream-ceiling $SC_LAYOUT" < "$OPS_LIB_DIR/pearl-cli-config.py"
}

# rb_local_record: validate ROUTER_BACKEND_CONFIG_FILE into RB_SHA, RB_ENABLED,
# RB_COUNT and the canonical copy RB_CANON, or leave RB_ERR set. Never stores
# or prints upstream URLs or api_key references.
rb_local_record() {
  RB_SHA=""; RB_ENABLED=""; RB_COUNT=""; RB_ERR=""; RB_CANON="$OPS_TMP_DIR/router-backend.json"
  local file="${ROUTER_BACKEND_CONFIG_FILE:-}" real out
  if [ -z "$file" ]; then
    RB_ERR="ROUTER_BACKEND_CONFIG_FILE is unset: set it to the private router-backend config file (JSON or YAML, mode 0600, outside git)"
    return
  fi
  real="$(python3 -I -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$file")"
  if python3 -I -c 'import os,sys
d=os.path.dirname(sys.argv[1])
while True:
    if os.path.lexists(os.path.join(d,".git")): sys.exit(0)
    if os.path.dirname(d)==d: sys.exit(1)
    d=os.path.dirname(d)' "$real"; then
    RB_ERR="ROUTER_BACKEND_CONFIG_FILE is inside a git repository; keep private backend config outside it"
    return
  fi
  rm -f "$RB_CANON"
  if ! out="$(python3 -I "$OPS_LIB_DIR/pearl-cli-config.py" validate-router-backend "$file" "$RB_CANON" 2>&1)"; then
    RB_ERR="the router-backend config is refused: $(printf '%s' "$out" | tail -n 1 | cut -c1-300)"
    return
  fi
  RB_SHA="$(json_field_str "$out" 'd["config_sha256"]')"
  RB_ENABLED="$(json_field_str "$out" 'd["enabled"]')"
  RB_COUNT="$(json_field_str "$out" 'd["model_count"]')"
}

gather_router_backend() {
  OPS_SCOPE="router-backend"
  NEXT_RUNBOOK="$RB_DOC"
  stream_ceiling_layout
  rb_local_record
  if [ -n "$RB_ERR" ]; then
    step config pending "$RB_ERR"
  else
    step config "done" "enabled=$RB_ENABLED models=$RB_COUNT sha256 ${RB_SHA:0:12}"
    fact local_router_backend_sha256 "$RB_SHA"
    fact local_router_backend_model_count "$RB_COUNT"
  fi
  if [ -z "${PEARL_SSH:-}" ]; then
    step pearl_state blocked "PEARL_SSH is unset"
    set_next pearl_state blocked "Read the router-backend state on Pearl" "" "PEARL_SSH is unset"
    return
  fi
  local facts
  if ! facts="$(pearl_ssh "python3 - rb-facts $SC_LAYOUT" < "$OPS_LIB_DIR/pearl-cli-config.py" 2>"$OPS_TMP_DIR/rb.err")" ||
    [ -z "$(json_field_str "$facts" 'd["applied"]')" ]; then
    step pearl_state blocked "cannot read the router-backend state on Pearl"
    set_next pearl_state blocked "Read the router-backend state on Pearl" "" \
      "rb-facts over ssh failed: $(tail -n 1 "$OPS_TMP_DIR/rb.err" | safe_remote_output | cut -c1-200)"
    return
  fi
  local rsha rcount renabled rapplied rvalid
  rsha="$(json_field_str "$facts" 'd["config_sha256"]')"
  rcount="$(json_field_str "$facts" 'd["model_count"]')"
  renabled="$(json_field_str "$facts" 'd["enabled"]')"
  rapplied="$(json_field_str "$facts" 'd["applied"]')"
  rvalid="$(json_field_str "$facts" 'd["valid"]')"
  fact pearl_rb_config_sha256 "${rsha:-absent}"
  fact pearl_rb_model_count "$rcount"
  fact pearl_rb_enabled "$renabled"
  fact pearl_gateway_config_applied "$rapplied"
  step pearl_state "done" "gateway router_backend=${rsha:0:12} models=$rcount applied=$rapplied"
  if [ "$rvalid" != true ]; then
    step router_backend blocked "gateway.yaml router_backend fails validation"
    set_next router_backend blocked "Reconcile gateway.yaml router_backend on Pearl" "" \
      "gateway.yaml router_backend is invalid ($(json_field_str "$facts" 'd["invalid_reason"]' | cut -c1-200))"
    return
  fi
  if [ -n "$RB_ERR" ]; then
    step router_backend pending ""
    set_next config blocked "Provide the private router-backend config file" "" "$RB_ERR"
    return
  fi
  if [ "$rapplied" = true ] && [ "$rsha" = "$RB_SHA" ]; then
    step router_backend "done" "router_backend sha256 ${rsha:0:12} ($rcount models) is live"
    set_next "done" "done" "the router-backend config is in gateway.yaml and loaded" ""
    return
  fi
  step router_backend pending ""
  set_next router_backend mutate "Install router_backend (sha256 ${RB_SHA:0:12}, $RB_COUNT models) into Pearl gateway.yaml and restart the gateway" \
    "scripts/ops/pearl-runtime.sh _router-backend $RB_SHA"
  next_meta router_backend "$RB_DOC" "$RB_DOWNTIME"
}

rb_internal() {
  [ "${MACPROVIDER_OPS_ENTRYPOINT:-}" = 1 ] ||
    refuse "_router-backend runs only from 'PEARL_RUNTIME_TASK=router-backend $0 next --run' (live-ops lock, downtime banner)"
  require_pearl_ssh
  stream_ceiling_layout
  rb_local_record
  [ -z "$RB_ERR" ] || refuse "$RB_ERR"
  [ "$RB_SHA" = "${1:-}" ] || refuse "the local router-backend config changed since status (sha256 ${RB_SHA:0:12}, expected ${1:-?}); run status again"
  local staged staged_q rc=0
  staged="$(dirname "$PEARL_GATEWAY_CONFIG")/.router-backend.staging"
  staged_q="$(printf '%q' "$staged")"
  pearl_ssh "set -eu; umask 077; s=$staged_q; rm -f -- \"\$s\"; set -o noclobber; cat > \"\$s\"" < "$RB_CANON" || rc=$?
  if [ "$rc" = 0 ]; then
    pearl_ssh "python3 - apply-router-backend $SC_LAYOUT --rb-staged $staged_q --rb-sha256 $RB_SHA" \
      < "$OPS_LIB_DIR/pearl-cli-config.py" || rc=$?
  fi
  if [ "$rc" != 0 ]; then
    pearl_ssh "rm -f -- $staged_q" </dev/null || log "could not remove $staged on Pearl; remove it by hand"
    return "$rc"
  fi
}

# The guard-bearing writers the updater bundle installs: "installed repo-path"
# (a subset of scripts/pricing-lane-installed-writers.txt).
ub_writers() {
  printf '%s %s\n' "$PEARL_UPDATER_BIN" ops/pearl-updater/macprovider-pearl-update
  printf '%s %s\n' "$PEARL_TIER2_WATCHDOG_BIN" ops/pearl-updater/macprovider-tier2-enforcement-watchdog
  printf '%s %s\n' "$PEARL_CONFIG_GUARD" scripts/lib/coordinator_config_guard.py
}

# ub_source: the running tag and the expected bytes of the writers the bundle
# installs (UB_EXPECT lines "installed sha256 repo-path"), or UB_ERR. Root
# runs the whole archived tree, so the tag must be exactly origin's signed
# annotated tag, signed by an approved release signer, on origin/main; and its
# writers must equal origin/main's, which the pricing preflight hashes.
ub_source() {
  UB_TAG=""; UB_COMMIT=""; UB_ERR=""; UB_EXPECT=""
  local live="" main_sha inst repo a b rows obj peeled
  if fetch_coordinator_health; then
    live="$(json_field "$OPS_TMP_DIR/healthz.json" 'd["version"]')"
  fi
  if ! [[ "$live" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    UB_ERR="cannot read the running coordinator tag from /healthz (COORDINATOR_URL)"
    return
  fi
  if ! rows="$(git -C "$REPO_ROOT" ls-remote origin "refs/tags/$live" "refs/tags/$live^{}" 2>/dev/null)"; then
    UB_ERR="cannot read the running tag $live from origin"
    return
  fi
  obj="$(printf '%s\n' "$rows" | awk -v r="refs/tags/$live" '$2 == r {print $1}')"
  peeled="$(printf '%s\n' "$rows" | awk -v r="refs/tags/$live^{}" '$2 == r {print $1}')"
  if ! is_sha40 "$obj" || ! is_sha40 "$peeled"; then
    UB_ERR="the running tag $live is not an annotated tag on origin"
    return
  fi
  if ! git -C "$REPO_ROOT" fetch -q --no-tags origin "+refs/tags/$live:refs/tags/$live" 2>/dev/null ||
    [ "$(git -C "$REPO_ROOT" rev-parse -q --verify "refs/tags/$live" 2>/dev/null)" != "$obj" ]; then
    UB_ERR="cannot fetch the running tag $live exactly as origin serves it"
    return
  fi
  UB_COMMIT="$peeled"
  if ! verify_tag_signer "$obj"; then
    UB_ERR="the running tag $live is not signed by an approved release signer (MACPROVIDER_RELEASE_TAG_ALLOWED_SIGNERS or MACPROVIDER_RELEASE_TAG_GPG_FINGERPRINTS)"
    return
  fi
  # origin/main exactly as origin serves it now: a stale tracking ref after a
  # failed fetch could approve a tag that is no longer current.
  main_sha="$(remote_main_sha)"
  if ! is_sha40 "$main_sha"; then
    UB_ERR="cannot resolve origin/main exactly as origin serves it"
    return
  fi
  if ! git -C "$REPO_ROOT" merge-base --is-ancestor "$UB_COMMIT" "$main_sha" 2>/dev/null; then
    UB_ERR="the running tag $live ($UB_COMMIT) is not on origin/main"
    return
  fi
  while read -r inst repo; do
    if ! git -C "$REPO_ROOT" cat-file -e "$UB_COMMIT:$repo" 2>/dev/null; then
      UB_ERR="the running tag $live lacks $repo"
      return
    fi
    a="$(git -C "$REPO_ROOT" show "$UB_COMMIT:$repo" | shasum -a 256 | cut -d' ' -f1)"
    b="$(git -C "$REPO_ROOT" show "$main_sha:$repo" 2>/dev/null | shasum -a 256 | cut -d' ' -f1)"
    if [ "$a" != "$b" ]; then
      UB_ERR="origin/main changes $repo after the running tag $live; the pricing preflight hashes origin/main's bytes, so install from a runtime tag that carries them"
      return
    fi
    UB_EXPECT="$UB_EXPECT$inst $a $repo"$'\n'
  done < <(ub_writers)
  UB_TAG="$live"
}

ub_layout() {
  UB_ULOCK="${PEARL_UPDATER_LOCK:-/run/lock/macprovider-pearl-updater.lock}"
  UB_DLOCK="${PEARL_DEPLOY_LOCK:-/opt/macprovider/.coordinator-deploy.lock}"
  local p
  for p in "$PEARL_UPDATER_BIN" "$PEARL_TIER2_WATCHDOG_BIN" "$PEARL_CONFIG_GUARD" "$UB_ULOCK" "$UB_DLOCK"; do
    [[ "$p" =~ ^/[A-Za-z0-9._/-]+$ ]] || refuse "Pearl paths must be absolute and plain: $p"
  done
}

gather_updater_bundle() {
  OPS_SCOPE="updater-bundle"
  NEXT_RUNBOOK="$UB_DOC#enabling-rollout-once"
  ub_layout
  ub_source
  fact updater_bundle_tag "$UB_TAG"
  fact updater_bundle_commit "$UB_COMMIT"
  if [ -n "$UB_ERR" ]; then
    step bundle_source blocked "$UB_ERR"
    set_next bundle_source blocked "Choose the updater bundle source" "" "$UB_ERR"
    return
  fi
  step bundle_source "done" "running tag $UB_TAG ($UB_COMMIT): origin's tag, approved signer, on origin/main, updater writers equal origin/main's"
  if [ -z "${PEARL_SSH:-}" ]; then
    step pearl_state blocked "PEARL_SSH is unset"
    set_next pearl_state blocked "Read the installed updater writers on Pearl" "" "PEARL_SSH is unset"
    return
  fi
  local files out="" rc=0 inst want repo got mismatched=""
  files="$(printf '%s' "$UB_EXPECT" | awk '{printf "%s ", $1}')"
  out="$(pearl_ssh "for f in $files; do if [ -f \"\$f\" ]; then sha256sum \"\$f\"; else echo \"MISSING \$f\"; fi; done" 2>/dev/null)" || rc=$?
  if [ "$rc" != 0 ]; then
    step pearl_state blocked "cannot hash the installed updater writers on Pearl (rc=$rc)"
    set_next pearl_state blocked "Read the installed updater writers on Pearl" "" "sha256sum over ssh failed (rc=$rc)"
    return
  fi
  while read -r inst want repo; do
    [ -n "$inst" ] || continue
    got="$(printf '%s\n' "$out" | awk -v f="$inst" '$2 == f {print $1}' | head -n 1)"
    [ "$got" = "$want" ] || mismatched="$mismatched $inst=$(printf '%s' "${got:-MISSING}" | cut -c1-12)"
  done <<<"$UB_EXPECT"
  mismatched="${mismatched# }"
  fact updater_bundle_mismatched "$mismatched"
  # Done needs this tag's completed, fully verified install too: matching
  # writers alone can be a half-finished install.
  local installed_commit=""
  marker_done "$OPS_SCOPE" install && installed_commit="$(marker_field "$OPS_SCOPE" install 'd.get("commit")')"
  fact updater_bundle_installed_commit "$installed_commit"
  [ -n "$mismatched" ] || [ "$installed_commit" = "$UB_COMMIT" ] || mismatched="no verified install of $UB_TAG recorded"
  if [ -z "$mismatched" ]; then
    step pearl_state "done" "installed updater writers are $UB_TAG's bytes"
    step updater_bundle "done" ""
    set_next "done" "done" "the Pearl updater bundle is $UB_TAG's" ""
    return
  fi
  step pearl_state "done" "differs from $UB_TAG: $mismatched"
  step updater_bundle pending ""
  set_next updater_bundle mutate "Install the Pearl updater bundle from the running tag $UB_TAG" \
    "scripts/ops/pearl-runtime.sh _updater-bundle $UB_TAG $UB_COMMIT"
  next_meta updater_bundle "$UB_DOC#enabling-rollout-once" "$UB_DOWNTIME"
}

# The root script on Pearl: `bash -s -- STAGING ULOCK DLOCK [INSTALLED SHA REPO]...`.
# It removes the staging dir on every exit.
ub_remote_script() {
  cat <<'REMOTE'
set -euo pipefail
d="$1"; ulock="$2"; dlock="$3"; shift 3
case "$d" in /var/tmp/macprovider-updater-bundle.*) ;; *) echo "refused: unexpected staging dir $d" >&2; exit 1 ;; esac
trap 'rm -rf -- "$d"' EXIT
expect=""
while [ $# -ge 3 ]; do
  got="$(sha256sum "$d/$3" | cut -d' ' -f1)"
  [ "$got" = "$2" ] || { echo "refused: staged $3 is not the tag's bytes" >&2; exit 1; }
  expect="$expect$1 $2
"
  shift 3
done
[ -n "$expect" ] || { echo "refused: no expected writer digests" >&2; exit 1; }
# A first install may find no lock file yet: create it root-only (0600).
for l in "$ulock" "$dlock"; do
  if [ -L "$l" ]; then echo "refused: lock $l is a symlink" >&2; exit 1; fi
  [ -e "$l" ] || ( umask 077; : >> "$l" )
  if [ ! -f "$l" ]; then echo "refused: lock $l is not a regular file" >&2; exit 1; fi
done
exec 7>>"$ulock"; flock -n 7 || { echo "lock busy: $ulock (an updater run holds it)" >&2; exit 1; }
exec 8>>"$dlock"; flock -n 8 || { echo "lock busy: $dlock (a deploy holds it)" >&2; exit 1; }
bash "$d/ops/pearl-updater/install-pearl-updater.sh"
# Every file the installer copies must now be the staged bytes, not only the
# three guard-bearing writers (an installer that failed half way exits above).
root="${MACPROVIDER_UPDATER_INSTALL_ROOT:-}"
u="$d/ops/pearl-updater"
{
  for f in macprovider-pearl-update macprovider-tier2-enforcement-watchdog macprovider-pearl-update-gate macprovider-pearl-updater-alert; do
    echo "$u/$f $root/usr/local/sbin/$f"
  done
  echo "$u/release-signing-public.pem $root/usr/local/share/macprovider/release-signing-public.pem"
  echo "$u/catalog-canary-proof.py $root/usr/local/share/macprovider/catalog-canary-proof.py"
  echo "$d/scripts/lib/coordinator_config_guard.py $root/usr/local/share/macprovider/scripts/coordinator_config_guard.py"
  grep -v '^#' "$d/scripts/catalog-verifier-bundle.txt" | grep -v '^$' | while read -r b; do echo "$d/$b $root/usr/local/share/macprovider/$b"; done
  for f in macprovider-pearl-updater.service macprovider-pearl-updater.timer macprovider-pearl-updater-alert@.service macprovider-pearl-updater-reconcile.service macprovider-tier2-enforcement-reconcile.service; do
    echo "$u/$f $root/etc/systemd/system/$f"
  done
  for g in macprovider-coordinator.service macprovider-gateway.service canary-buyer.service macprovider-archive-rotate.service stats-billing-mirror.service; do
    echo "$u/macprovider-pearl-updater-transaction-gate.conf $root/etc/systemd/system/$g.d/50-pearl-updater-transaction-gate.conf"
  done
} | while read -r src dst; do
  cmp -s "$src" "$dst" || { echo "installed $dst is not the staged bytes after the install" >&2; exit 1; }
done
printf '%s' "$expect" | while read -r inst want; do
  [ -n "$inst" ] || continue
  got="$(sha256sum "$inst" | cut -d' ' -f1)"
  [ "$got" = "$want" ] || { echo "installed $inst is not the tag's bytes after the install" >&2; exit 1; }
  echo "installed $inst sha256 $want"
done
REMOTE
}

# _updater-bundle TAG COMMIT (next --run only): stage `git archive TAG` on
# Pearl and install the updater bundle from it under both Pearl locks.
ub_internal() {
  [ "${MACPROVIDER_OPS_ENTRYPOINT:-}" = 1 ] ||
    refuse "_updater-bundle runs only from 'PEARL_RUNTIME_TASK=updater-bundle $0 next --run' (live-ops lock, downtime banner)"
  require_pearl_ssh
  OPS_SCOPE="updater-bundle"
  ub_layout
  ub_source
  [ -z "$UB_ERR" ] || refuse "$UB_ERR"
  [ "$UB_TAG" = "${1:-}" ] && [ "$UB_COMMIT" = "${2:-}" ] ||
    refuse "the running tag is now $UB_TAG ($UB_COMMIT), not ${1:-?} (${2:-?}); run status again"
  local e bundle staged args
  local paths=(ops/pearl-updater scripts/catalog-verifier-bundle.txt scripts/lib/coordinator_config_guard.py)
  bundle="$(git -C "$REPO_ROOT" show "$UB_COMMIT:scripts/catalog-verifier-bundle.txt" | grep -v '^#' | grep -v '^$' || true)"
  for e in $bundle; do
    [[ "$e" =~ ^scripts/[A-Za-z0-9._-]+$ ]] || refuse "unsafe catalog verifier bundle entry at $UB_TAG: $e"
    paths+=("$e")
  done
  staged="$(git -C "$REPO_ROOT" archive --format=tar "$UB_COMMIT" "${paths[@]}" |
    pearl_ssh "sudo sh -c 'umask 077; d=\$(mktemp -d /var/tmp/macprovider-updater-bundle.XXXXXXXX) || exit 1; tar -xf - -C \"\$d\" || { rm -rf -- \"\$d\"; exit 1; }; printf %s \"\$d\"'")" ||
    die "cannot stage the $UB_TAG updater bundle on Pearl"
  [[ "$staged" =~ ^/var/tmp/macprovider-updater-bundle\.[A-Za-z0-9]+$ ]] || die "unexpected staging dir from Pearl: $staged"
  args="$(printf '%s' "$UB_EXPECT" | tr '\n' ' ')"
  log "installing the updater bundle of $UB_TAG ($UB_COMMIT) on Pearl"
  local rc=0
  ub_remote_script | pearl_ssh "sudo bash -s -- $staged $UB_ULOCK $UB_DLOCK $args" || rc=$?
  if [ "$rc" != 0 ]; then
    # The root script removes its staging dir itself; this covers an ssh
    # failure before it ran. Best effort: report the original failure.
    pearl_ssh "sudo rm -rf -- $staged" </dev/null || log "could not remove $staged on Pearl; remove it by hand"
    return "$rc"
  fi
  mark_done "$OPS_SCOPE" install "installed the $UB_TAG updater bundle" \
    "$(python3 -I -c 'import json,sys; print(json.dumps({"tag": sys.argv[1], "commit": sys.argv[2]}))' "$UB_TAG" "$UB_COMMIT")"
}

# set_health_next TAG [REASON]: step 6. Waits (bounded) for the updater unit,
# shows its result, requires both /healthz to report TAG and the gateway to hold
# no buyers, applies the live binary's stats migrations, and prints the measured
# apply downtime for the release train. Runs under the live-ops lock because the
# migrations write.
set_health_next() {
  local t="$1" why="${2:-}" unit="mp-update-${1#v}"
  if [ -z "${PEARL_SSH:-}" ] || [ -z "$(gateway_url)" ]; then
    set_next health blocked "Wait for the updater, check health and apply stats migrations for $t" "" \
      "${why:+$why; }PEARL_SSH and GATEWAY_URL are both needed"
    return
  fi
  set_next health mutate "Wait for the updater, check health and apply stats migrations for $t" \
"deadline=\$((\$(date +%s) + \${UPDATER_WAIT_MAX_S:-2700}))
while ssh \"\$PEARL_SSH\" 'systemctl is-active --quiet $unit'; do
  [ \"\$(date +%s)\" -lt \"\$deadline\" ] || { echo 'updater still running at the deadline; inspect, do not retry' >&2; exit 1; }
  sleep 30
done
ssh \"\$PEARL_SSH\" 'systemctl show $unit -p Result -p ExecMainStatus --no-pager || true; journalctl -u $unit -n 40 --no-pager || true'
curl -sf \"\$COORDINATOR_URL/healthz\"; echo
curl -sf \"\$GATEWAY_URL/healthz\"; echo
curl -sf \"\$COORDINATOR_URL/healthz\" | grep -q '\"version\":\"$t\"'
curl -sf \"\$GATEWAY_URL/healthz\" | grep -q '\"version\":\"$t\"'
if curl -s \"\$GATEWAY_URL/healthz\" | grep -Eq '\"buyer_hold\" *: *true'; then echo 'the gateway still holds buyers' >&2; exit 1; fi
$(stats_migrate_apply_cmd)
scripts/ops/pearl-runtime.sh _apply-downtime $t" "$why"
  next_meta health "$ROLLOUT_DOC#runtime-apply-signed-updater" "$STATS_MIGRATE_DOWNTIME"
}

# release_buyer_hold_step: the gateway reports buyer_hold true. A running
# updater unit owns the hold (its held window); with none active the hold was
# left by an interrupted rollout and the updater's --reconcile releases it.
release_buyer_hold_step() {
  local units rc=0
  if [ -z "${PEARL_SSH:-}" ]; then
    step release_buyer_hold blocked "the gateway holds buyers"
    set_next release_buyer_hold blocked "Release the gateway buyer hold" "" "the gateway holds buyers and PEARL_SSH is unset"
    return
  fi
  units="$(ssh "$PEARL_SSH" "systemctl list-units --state=active,activating --no-legend --plain 'mp-update-*' macprovider-pearl-updater.service macprovider-pearl-updater-reconcile.service" 2>/dev/null)" || rc=$?
  if [ "$rc" != 0 ]; then
    step release_buyer_hold blocked "the gateway holds buyers; updater units unreadable"
    set_next release_buyer_hold blocked "Release the gateway buyer hold" "" \
      "the gateway holds buyers and the updater units on Pearl cannot be listed (rc=$rc)"
    return
  fi
  if [ -n "$(printf '%s' "$units" | tr -d '[:space:]')" ]; then
    fact gateway_buyer_hold_owner "$(printf '%s' "$units" | awk '{print $1}' | tr '\n' ' ' | sed 's/ $//')"
    step release_buyer_hold "done" "the hold belongs to a running updater unit"
    return
  fi
  step release_buyer_hold pending "the gateway holds buyers and no updater unit is active"
  set_next release_buyer_hold mutate "Release the gateway buyer hold left by an interrupted rollout (updater --reconcile)" \
"ssh \"\$PEARL_SSH\" 'sudo $PEARL_UPDATER_BIN --reconcile'
if curl -s \"\$GATEWAY_URL/healthz\" | grep -Eq '\"buyer_hold\" *: *true'; then echo 'the gateway still holds buyers after --reconcile; read the updater audit log' >&2; exit 1; fi
curl -s \"\$GATEWAY_URL/healthz\"; echo"
  next_meta release_buyer_hold "$ROLLOUT_DOC#release-a-stuck-buyer-hold" \
    "none added: ends a buyer outage (buyers get 503 until it runs); a reconcile that rolls back an interrupted transaction restarts the coordinator and gateway on the previous release"
}

gather() {
  STATS_RECORDED=0
  STATS_PENDING=""
  if [ -n "${PEARL_RUNTIME_TASK:-}" ]; then
    case "$PEARL_RUNTIME_TASK" in
      retention-vacuum-conversion) gather_retention_vacuum; return ;;
      retention-run) gather_retention_run; return ;;
      compute-integrity-enable) gather_compute_integrity; return ;;
      vision-qualification) gather_vision_qualification; return ;;
      compute-integrity-reference-operators) gather_reference_operators; return ;;
      updater-bundle) gather_updater_bundle; return ;;
      stream-ceiling) gather_stream_ceiling; return ;;
      router-backend) gather_router_backend; return ;;
      *) refuse "unknown PEARL_RUNTIME_TASK: $PEARL_RUNTIME_TASK" ;;
    esac
  fi
  local main_sha live gw_live T
  main_sha="$(origin_main_sha)"
  is_sha40 "$main_sha" || die "cannot resolve origin/main"
  fact origin_main_sha "$main_sha"

  # Launch independent read-only probes concurrently (#2594).
  local pdir="$OPS_TMP_DIR/pr-probes" base gw_base
  local pids=()
  rm -rf "$pdir" "$OPS_TMP_DIR/healthz.json" "$OPS_TMP_DIR/gw.json"
  mkdir -p "$pdir"
  base="$(coordinator_url)"
  gw_base="$(gateway_url)"
  if [ -n "$base" ]; then
    ( http_get "$base/healthz" "$OPS_TMP_DIR/healthz.json" > "$pdir/healthz.code" ) &
    pids+=("$!")
  fi
  if [ -n "$gw_base" ]; then
    ( http_get "$gw_base/healthz" "$OPS_TMP_DIR/gw.json" > "$pdir/gw.code" ) &
    pids+=("$!")
  fi
  ( max_remote_tag > "$pdir/max_tag" ) &
  pids+=("$!")
  ( workflow_runs pearl-runtime-release.yml 5 > "$pdir/wf_pearl" ) &
  pids+=("$!")
  # Query only the other 5 production-release workflows; pearl-runtime-release
  # active runs are derived below from wf_pearl.
  ( production_release_active_runs acceptance-candidate.yml promote-acceptance-candidate.yml \
      release.yml verify-live-coordinator-release-rollout.yml \
      renew-release-discovery-head.yml > "$pdir/prod_active_other" ) &
  pids+=("$!")

  local p
  for p in "${pids[@]+"${pids[@]}"}"; do
    wait "$p" || true
  done

  live=""; gw_live=""
  if [ -z "$base" ]; then
    fact coordinator_healthz "unset: COORDINATOR_URL"
  else
    local hcode
    hcode="$(cat "$pdir/healthz.code" 2>/dev/null || printf '000')"
    fact coordinator_healthz_http "$hcode"
    if [ "$hcode" = "200" ]; then
      live="$(json_field "$OPS_TMP_DIR/healthz.json" 'd["version"]')"
    fi
  fi
  # Versions are validated before they reach a git refspec.
  if [ -n "$live" ] && ! [[ "$live" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    fact live_coordinator_version_invalid "$live"
    live=""
  fi
  if [ -n "$gw_base" ] && [ "$(cat "$pdir/gw.code" 2>/dev/null || printf '000')" = "200" ]; then
    gw_live="$(json_field "$OPS_TMP_DIR/gw.json" 'd["version"]')"
  fi
  fact live_coordinator_version "$live"
  fact live_gateway_version "$gw_live"
  # A held gateway answers /healthz with buyer_hold true (200 or 503).
  local gw_hold=""
  [ -z "$gw_base" ] || gw_hold="$(json_field "$OPS_TMP_DIR/gw.json" 'd.get("buyer_hold")')"
  fact gateway_buyer_hold "${gw_hold:-unknown}"
  local max_tag
  max_tag="$(cat "$pdir/max_tag" 2>/dev/null || true)"
  fact highest_remote_tag "v$max_tag"

  local id status concl active="" runs_note=""
  while IFS=$'\t' read -r id status concl _; do
    [ -n "$id" ] || continue
    [ "$status" != "completed" ] && [ -z "$active" ] && active="$id:$status"
    runs_note="$runs_note $id:$status/$concl"
  done < "$pdir/wf_pearl"
  fact pearl_runtime_release_runs "${runs_note# }"
  fact pearl_runtime_release_active "$active"
  local prod_active
  prod_active="$({
    cat "$pdir/prod_active_other" 2>/dev/null || true
    awk -F'\t' '$1 != "" && $2 != "completed" { print $1 "\tpearl-runtime-release.yml\t" $2 }' "$pdir/wf_pearl"
  } | tr '\t\n' ': ' | sed 's/ $//')"
  fact production_release_active_runs "$prod_active"

  T="${PEARL_RUNTIME_VERSION:-}"
  if [ -n "$T" ] && ! [[ "$T" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    refuse "PEARL_RUNTIME_VERSION must be vMAJOR.MINOR.PATCH"
  fi
  fact target_version "$T"
  NEXT_RUNBOOK="$ROLLOUT_DOC"

  # Buyers held with no updater running: an interrupted rollout. Releasing them
  # comes before every other step.
  if [ "$gw_hold" = true ]; then
    release_buyer_hold_step
    [ "$NEXT_ID" != release_buyer_hold ] || return 0
  fi

  if [ -z "$live" ]; then
    set_next live_state blocked "Read the live coordinator version" "" "COORDINATOR_URL is unset or /healthz is unreadable"
  fi

  # 1. rule 2: the release must change coordinator/gateway code.
  local ref="origin/main" changed=unknown unknown_why="live coordinator version unreadable"
  if [ -n "$T" ] && remote_tag_exists "$T"; then
    git -C "$REPO_ROOT" fetch -q origin "refs/tags/$T:refs/tags/$T" 2>/dev/null || true
    ref="$T"
  fi
  if [ -n "$live" ]; then
    git -C "$REPO_ROOT" fetch -q origin "refs/tags/$live:refs/tags/$live" 2>/dev/null || true
    if ! git -C "$REPO_ROOT" rev-parse -q --verify "$live^{commit}" >/dev/null; then
      unknown_why="live tag $live is not available locally (fetch failed or tag missing)"
    elif ! git -C "$REPO_ROOT" rev-parse -q --verify "$ref^{commit}" >/dev/null; then
      unknown_why="$ref is not available locally"
    else
      # Tests, fixtures, docs and dist/ deploy tooling do not change the shipped binaries.
      # relayblind is the protocol both binaries link, so a non-test edit there
      # is a shipped change. A tag that predates the directory still diffs cleanly.
      local diff_rc=0
      git -C "$REPO_ROOT" diff --quiet "$live" "$ref" -- phase4-coordinator phase5-gateway relayblind \
        ':(exclude)*_test.go' ':(exclude)*/testdata/*' ':(exclude)*.md' \
        ':(exclude)phase4-coordinator/dist/*' ':(exclude)phase5-gateway/dist/*' 2>/dev/null || diff_rc=$?
      case "$diff_rc" in
        0) changed=false ;;
        1) changed=true ;;
        *) unknown_why="git diff $live..$ref failed (rc=$diff_rc)" ;;
      esac
    fi
  fi
  fact code_changed_vs_live "$changed"
  if [ -n "$T" ] && [ "$T" = "$live" ] && [ "$gw_live" = "$T" ]; then
    local s
    for s in code_changed signed_tag dispatch env_approval apply; do step "$s" "done" ""; done
    step health "done" "coordinator and gateway report $T"
    # Live is not done while the live binary's own migrations are pending.
    stats_migrate_step
    set_next "done" "done" "$T is live" ""
    return
  fi
  # Coordinator already on the target but the gateway is not proven on it:
  # comparing the tag with itself would claim "code identical". Report the
  # gateway state and route to the health step.
  if [ -n "$T" ] && [ "$T" = "$live" ]; then
    local s gw_why
    if [ -z "$(gateway_url)" ]; then
      gw_why="gateway version unknown: GATEWAY_URL is unset"
    elif [ -z "$gw_live" ]; then
      gw_why="gateway unhealthy: $(gateway_url)/healthz did not answer 200 with a version"
    else
      gw_why="gateway reports $gw_live, not $T"
    fi
    fact gateway_state "$gw_why"
    for s in code_changed signed_tag dispatch env_approval apply; do step "$s" "done" "coordinator reports $T"; done
    stats_migrate_step report
    step health pending "$gw_why"
    set_health_next "$T" "$gw_why"
    return
  fi
  case "$changed" in
    true) step code_changed "done" "$ref changes shipped coordinator/gateway code vs live $live" ;;
    false)
      step code_changed blocked "$ref coordinator/gateway code == live $live"
      set_next code_changed blocked "Cut a runtime release" "" \
        "shipped coordinator/gateway code at $ref is identical to live $live (only tests/docs/dist tooling differ); a runtime apply buys nothing and costs a full outage (rollout rule 2). Fix the tooling instead." ;;
    *)
      step code_changed blocked "$unknown_why"
      set_next code_changed blocked "Compare shipped code with the live runtime" "" \
        "cannot tell whether $ref changes shipped coordinator/gateway code: $unknown_why; refusing to proceed (rollout rule 2)" ;;
  esac

  if [ -z "$T" ]; then
    local suggest
    suggest="v$(python3 -c 'import sys; a=sys.argv[1].split("."); a[2]=str(int(a[2])+1); print(".".join(a))' "${max_tag:-0.0.0}")"
    step signed_tag pending "no PEARL_RUNTIME_VERSION"
    set_next signed_tag blocked "Choose the runtime tag" "PEARL_RUNTIME_VERSION=$suggest $0 status" \
      "set PEARL_RUNTIME_VERSION; $suggest is the next unused tag on origin, confirm it against the Consumed identities row of docs/releases/cli-release-train.md"
    return
  fi
  OPS_SCOPE="pearl-runtime-$T"

  # 2. signed annotated tag on main HEAD.
  local open_prs=""
  if remote_tag_exists "$T"; then
    local ttype signed=false
    ttype="$(git -C "$REPO_ROOT" cat-file -t "$T" 2>/dev/null || true)"
    git -C "$REPO_ROOT" verify-tag "$T" >/dev/null 2>&1 && signed=true
    fact tag_object_type "$ttype"
    fact tag_signature_verified_locally "$signed"
    if [ "$ttype" = tag ]; then
      step signed_tag "done" "$T annotated (local signature check: $signed)"
    else
      step signed_tag blocked "$T is a lightweight tag"
      set_next signed_tag blocked "Signed annotated tag $T" "" "$T exists on origin but is not an annotated tag; tags are immutable, choose the next unused version"
    fi
  else
    step signed_tag pending ""
    if [ "$(semver_cmp "${T#v}" "${max_tag:-0.0.0}")" != "1" ]; then
      set_next signed_tag blocked "Signed annotated tag $T" "" "$T is not above the highest remote tag v$max_tag; consumed tags are never reused"
    elif ! open_prs="$(open_runtime_prs)"; then
      set_next signed_tag blocked "Signed annotated tag $T" "" \
        "cannot list open PRs with gh; a tag cut while a ready coordinator/gateway PR is unmerged forces a second release (v1.8.297 -> v1.8.298)"
    elif [ -n "$open_prs" ] && { [ "${PEARL_RUNTIME_ALLOW_OPEN_PRS:-}" != 1 ] || [ -z "${PEARL_RUNTIME_ALLOW_OPEN_PRS_REASON:-}" ]; }; then
      fact open_runtime_prs "$open_prs"
      set_next signed_tag blocked "Signed annotated tag $T" "" \
        "ready PR $open_prs touches coordinator/gateway; merge it first or set PEARL_RUNTIME_ALLOW_OPEN_PRS=1 with a reason (PEARL_RUNTIME_ALLOW_OPEN_PRS_REASON)"
    else
      [ -z "$open_prs" ] || fact open_runtime_prs_allowed "$open_prs: ${PEARL_RUNTIME_ALLOW_OPEN_PRS_REASON:-}"
      set_next signed_tag mutate "Push signed annotated tag $T on origin/main HEAD $main_sha" \
"git tag -s -a $T -m 'Pearl runtime $T' $main_sha
git push origin refs/tags/$T"
    fi
  fi

  # A recorded apply whose updater unit failed while the live version stayed
  # behind was rolled back by the updater: forget the marker so the apply is
  # offered again (step 5 resets the failed transient unit, which blocks
  # systemd-run). Done first so every later step sees the true apply state.
  local apply_rolled_back=false
  if [ "$live" != "$T" ] && [ -n "${PEARL_SSH:-}" ] &&
    ssh "$PEARL_SSH" "systemctl is-failed --quiet mp-update-${T#v}" 2>/dev/null; then
    apply_rolled_back=true
    rm -f "$(marker_path "$OPS_SCOPE" apply)"
  fi

  # 3-4. dispatch and approval.
  local rel_assets
  rel_assets="$(gh release view "$T" -R "$(gh_repo)" --json assets --jq '[.assets[].name] | join(" ")' 2>/dev/null || true)"
  local has_release=false
  [[ " $rel_assets " == *" pearl-release.json "* ]] && has_release=true
  fact release_assets_present "$has_release"
  case "$has_release" in
    true)
      step dispatch "done" "release $T carries pearl-release.json"
      step env_approval "done" "" ;;
    *)
      if [ -n "$active" ]; then
        step dispatch in_progress "run $active"
        case "$active" in
          *:waiting)
            step env_approval pending "run ${active%%:*} waits on production-release"
            set_next env_approval manual "Approve production-release for runtime run ${active%%:*} (owner account)" \
              "gh run view ${active%%:*} -R $(gh_repo)   # approve the pending deployment from the owner account" ;;
          *)
            set_next dispatch blocked "Wait for runtime run ${active%%:*}" "gh run watch ${active%%:*} -R $(gh_repo)" \
              "pearl-runtime-release run $active is in flight; refusing a second dispatch" ;;
        esac
      else
        step dispatch pending ""
        step env_approval pending ""
        if [ -n "$prod_active" ]; then
          set_next dispatch blocked "Dispatch pearl-runtime-release $T" "" \
            "production-release group busy (a waiting discovery-head renewal blocks it until approved): $prod_active"
        else
          set_next dispatch mutate "Dispatch pearl-runtime-release.yml for $T on main" \
            "gh workflow run pearl-runtime-release.yml -R $(gh_repo) --ref main -f version=$T -f prerelease=true"
        fi
      fi ;;
  esac

  # stats_migrate, pre-apply. Migrations already pending under the installed
  # binary; the apply step applies them before the updater starts.
  if [ "$live" != "$T" ] && ! marker_done "$OPS_SCOPE" apply; then
    stats_migrate_step report
  fi

  # 4a. one-time recorder provisioning (SPEC-033 §2.7). Read-only check on
  # Pearl: the provisioner's --check logs in with the DSN and applies the
  # least-privilege policy; only valid/absent/invalid comes back.
  local pearl_env="${PEARL_COORDINATOR_ENV:-/etc/macprovider/coordinator.env}" rec_rc=0
  local provisioner="phase4-coordinator/dist/provision-app-attest-recorder.py"
  [[ "$pearl_env" =~ ^/[A-Za-z0-9._/-]+$ ]] || refuse "PEARL_COORDINATOR_ENV must be an absolute path"
  if [ -z "${PEARL_SSH:-}" ]; then
    step app_attest_recorder pending "PEARL_SSH is unset"
  else
    ssh "$PEARL_SSH" "python3 -I - --check --env-file '$pearl_env'" < "$REPO_ROOT/$provisioner" >/dev/null 2>&1 || rec_rc=$?
    local rotate="" why=""
    case "$rec_rc" in
      0) step app_attest_recorder "done" "ONBOARDING_APP_ATTEST_RECORD_DSN logs in with least privilege on Pearl" ;;
      10|11)
        if [ "$rec_rc" = 11 ]; then
          rotate=" --rotate"; why="ONBOARDING_APP_ATTEST_RECORD_DSN is set on Pearl but fails the recorder login or least-privilege check"
        else
          why="ONBOARDING_APP_ATTEST_RECORD_DSN is not set on Pearl"
        fi
        step app_attest_recorder pending "$why"
        set_next app_attest_recorder mutate "Provision the app_attest_recorder login on Pearl (one-time)" \
"tar -C phase4-coordinator/dist -cf - app-attest-recorder-bootstrap.sql provision-app-attest-recorder.py |
  ssh \"\$PEARL_SSH\" 'set -e; d=\$(mktemp -d); trap \"rm -rf \$d\" EXIT; tar -C \$d -xf -; python3 -I \$d/provision-app-attest-recorder.py --env-file $pearl_env --sql \$d/app-attest-recorder-bootstrap.sql$rotate'" "$why"
        next_meta app_attest_recorder "$ROLLOUT_DOC#app-attest-recorder-one-time" "" ;;
      *)
        step app_attest_recorder blocked "cannot check the recorder DSN on Pearl (rc=$rec_rc)"
        set_next app_attest_recorder blocked "Check the app_attest_recorder DSN on Pearl" "" \
          "the recorder check over ssh failed (rc=$rec_rc); the apply needs a working ONBOARDING_APP_ATTEST_RECORD_DSN" ;;
    esac
  fi

  # 5. apply: preflight, disk check, pending stats migrations, then the signed
  # updater (it validates the release and takes its own locks). A rolled-back
  # apply was detected above, before the pre-apply stats check.
  if marker_done "$OPS_SCOPE" apply; then
    step apply "done" "$(marker_field "$OPS_SCOPE" apply 'd.get("recorded_at")')"
  else
    if [ "$apply_rolled_back" = true ]; then
      step apply pending "previous apply of $T failed and was rolled back; read its journal first (runbook rule 4)"
    else
      step apply pending ""
    fi
    if [ -z "${PEARL_SSH:-}" ]; then
      set_next apply blocked "Apply runtime $T with the signed updater" "" "PEARL_SSH is unset"
    elif [ -z "$NEXT_ID" ]; then
      # Rendered only when this is the next step; a render failure aborts gather.
      local apply_cmd preflight_cmd stats_cmd=""
      preflight_cmd="$(render_runbook "$RB_PEARL_PREFLIGHT")"
      apply_cmd="$(render_runbook "$RB_PEARL_APPLY" "${T#v}")"
      if [ "$apply_rolled_back" = true ]; then
        apply_cmd="ssh \"\$PEARL_SSH\" 'systemctl reset-failed mp-update-${T#v}'
$apply_cmd"
      fi
      [ -z "$STATS_PENDING" ] || stats_cmd="$(stats_migrate_apply_cmd)
"
      set_next apply mutate "Apply runtime $T with the signed updater${STATS_PENDING:+ (stats migrations first: $STATS_PENDING)}" \
"$preflight_cmd
$APPLY_DISK_GATE
$stats_cmd$apply_cmd"
    fi
    if [ "$NEXT_ID" = apply ]; then
      local measured schema_change
      schema_change="$(apply_schema_change "$T")"
      fact apply_schema_change "$schema_change"
      [ "$schema_change" != false ] || APPLY_DOWNTIME="$APPLY_DOWNTIME_SHORT"
      measured="$(last_apply_downtime)"
      [ -z "$measured" ] || APPLY_DOWNTIME="$APPLY_DOWNTIME; last measured apply $measured"
    fi
    next_meta apply "$ROLLOUT_DOC#runtime-apply-signed-updater" "$APPLY_DOWNTIME" apply
  fi

  # The new binary's stats migrations are read once it is live; the health
  # step waits for the updater unit and applies them.
  [ "$STATS_RECORDED" = 1 ] || step stats_migrate pending "applied by the health step once the new binary is live"

  # 6. health.
  step health pending "coordinator=$live gateway=$gw_live"
  set_health_next "$T"
}

internal() {
  case "$1" in
    _retention-run) retention_run_internal ;;
    _compute-integrity-enable) shift; ci_enable_internal "$@" ;;
    _vision-qualification) shift; vq_internal "$@" ;;
    _compute-integrity-reference-operators) shift; ro_internal "$@" ;;
    _updater-bundle) shift; ub_internal "$@" ;;
    _stream-ceiling) sc_internal ;;
    _router-backend) shift; rb_internal "$@" ;;
    _apply-downtime) shift; apply_downtime_internal "$@" ;;
    *) usage >&2; exit 2 ;;
  esac
}

ops_main "$@"
