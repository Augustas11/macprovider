# shellcheck shell=bash
# Shared plumbing for the scripts/ops entry points. Sourced, never executed.
#
# Every entry point gathers live state into "facts" and "steps", decides the
# single next documented step, and either prints it (`status`, `next`) or runs
# exactly that step (`next --run`). Hosts and targets come from the
# environment or from an untracked local file (default
# ~/.config/macprovider/ops.env); nothing host-specific is committed.
#
# bash 3.2 compatible: no associative arrays, no mapfile, guard empty arrays.

OPS_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
OPS_DIR="$(cd "$OPS_LIB_DIR/.." && pwd)"
REPO_ROOT="$(cd "$OPS_DIR/../.." && pwd)"

OPS_ENV_FILE="${MACPROVIDER_OPS_ENV:-$HOME/.config/macprovider/ops.env}"
if [ -f "$OPS_ENV_FILE" ]; then
  # Exported so the step commands run by `next --run` see the same targets.
  set -a
  # shellcheck disable=SC1090
  . "$OPS_ENV_FILE"
  set +a
fi

OPS_STATE_DIR="${MACPROVIDER_OPS_STATE_DIR:-$HOME/.config/macprovider/ops-state}"
OPS_CURL_TIMEOUT="${OPS_CURL_TIMEOUT:-15}"

OPS_FACTS="$(mktemp -t macprovider-ops-facts.XXXXXX)"
OPS_STEPS="$(mktemp -t macprovider-ops-steps.XXXXXX)"
OPS_TMP_DIR="$(mktemp -d -t macprovider-ops.XXXXXX)"
# Live-ops lock taken by run_next. Held only while the step runs: released on
# every exit (success, failure, refusal, signal).
OPS_LOCK_OWNER=""
release_live_lock() {
  [ -n "$OPS_LOCK_OWNER" ] || return 0
  local owner="$OPS_LOCK_OWNER"
  OPS_LOCK_OWNER=""
  "$OPS_DIR/live-lock.sh" release "$owner" >&2 || true
}
cleanup_ops() {
  release_live_lock
  rm -rf "$OPS_FACTS" "$OPS_STEPS" "$OPS_TMP_DIR"
}
trap cleanup_ops EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# The single next step. Kinds:
#   done      nothing left in this train
#   blocked   a precondition fails; NEXT_REASON says which
#   manual    operator-owned (approval click, Pearl YAML edit, provider restart);
#             `next --run` refuses and prints the documented command
#   read      read-only verification the script can run
#   mutate    changes GitHub or a live host; needs the live-ops lock
NEXT_ID=""
NEXT_TITLE=""
NEXT_KIND=""
NEXT_CMD=""
NEXT_REASON=""
NEXT_DOWNTIME=""   # non-empty => Pearl-mutating; printed before anything runs
NEXT_RUNBOOK=""
NEXT_MARK=""       # step id to record as done when the command exits 0

log() { printf '[%s] %s\n' "$OPS_NAME" "$*" >&2; }
die() { printf '[%s] ERROR: %s\n' "$OPS_NAME" "$*" >&2; exit 1; }
refuse() { printf '[%s] REFUSED: %s\n' "$OPS_NAME" "$*" >&2; exit 3; }

fact() { printf '%s\t%s\n' "$1" "${2-}" >> "$OPS_FACTS"; }
step() { printf '%s\t%s\t%s\n' "$1" "$2" "${3-}" >> "$OPS_STEPS"; }

# set_next ID KIND TITLE CMD [REASON]
set_next() {
  [ -z "$NEXT_ID" ] || return 0
  NEXT_ID="$1"; NEXT_KIND="$2"; NEXT_TITLE="$3"; NEXT_CMD="${4-}"; NEXT_REASON="${5-}"
}

is_semver() { [[ "${1-}" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; }
is_sha40() { [[ "${1-}" =~ ^[0-9a-f]{40}$ ]]; }

# semver_cmp A B -> prints -1, 0 or 1
semver_cmp() {
  python3 - "$1" "$2" <<'PY'
import sys
a, b = (tuple(int(x) for x in v.split(".")) for v in sys.argv[1:3])
print((a > b) - (a < b))
PY
}

gh_repo() {
  if [ -n "${MACPROVIDER_GH_REPO:-}" ]; then printf '%s\n' "$MACPROVIDER_GH_REPO"; return; fi
  local repo
  repo="$(git -C "$REPO_ROOT" remote get-url origin 2>/dev/null |
    sed -E 's#^(git@[^:]+:|https?://[^/]+/)##; s#\.git$##')"
  case "$repo" in
    Augustas11/macprovider) repo="MalibuAI/malibu-apple" ;;
  esac
  printf '%s\n' "$repo"
}

# http_get URL OUTFILE -> prints HTTP status (000 on transport failure)
http_get() {
  local url="$1" out="$2" code attempt=0 max_retries="${OPS_HTTP_429_RETRIES:-3}" base_sleep="${OPS_HTTP_429_SLEEP:-1}"
  while true; do
    code="$(curl -sS -m "$OPS_CURL_TIMEOUT" -o "$out" -w '%{http_code}' "$url" 2>/dev/null || printf '000')"
    if [ "$code" != "429" ] || [ "$attempt" -ge "$max_retries" ]; then
      printf '%s' "$code"
      return 0
    fi
    attempt=$((attempt + 1))
    sleep $((base_sleep * attempt))
  done
}

# json_field FILE PY_EXPR  (expression over `d`; prints "" on any failure)
json_field() {
  python3 - "$1" "$2" <<'PY' 2>/dev/null || true
import json, sys
try:
    d = json.load(open(sys.argv[1]))
    v = eval(sys.argv[2], {"d": d})
except Exception:
    sys.exit(0)
if v is None:
    sys.exit(0)
print(json.dumps(v) if isinstance(v, (dict, list, bool)) else v)
PY
}

coordinator_url() { printf '%s' "${COORDINATOR_URL:-}"; }
gateway_url() { printf '%s' "${GATEWAY_URL:-}"; }

# Fetch the live coordinator /healthz into $OPS_TMP_DIR/healthz.json.
fetch_coordinator_health() {
  local base
  base="$(coordinator_url)"
  if [ -z "$base" ]; then
    fact coordinator_healthz "unset: COORDINATOR_URL"
    return 1
  fi
  local code
  code="$(http_get "$base/healthz" "$OPS_TMP_DIR/healthz.json")"
  fact coordinator_healthz_http "$code"
  [ "$code" = "200" ]
}

# GitHub Actions outages can leave a failed rerun-request in top-level
# status="queued" while its latest run_attempt is already "completed" and
# attempt+1 does not exist (404), refusing cancel/force-cancel/rerun/delete.
# Prints the completed attempt's conclusion (or "-") and returns 0 only when
# that exact orphaned state is confirmed; fails closed (returns 1) otherwise.
orphaned_queued_rerun_conclusion() {
  local run_id="$1" repo attempt attempt_info a_status a_concl
  repo="$(gh_repo)"
  attempt="$(gh api "repos/$repo/actions/runs/$run_id" --jq '.run_attempt // empty' 2>/dev/null || true)"
  [[ "$attempt" =~ ^[1-9][0-9]*$ ]] || return 1
  attempt_info="$(gh api "repos/$repo/actions/runs/$run_id/attempts/$attempt" \
    --jq '"\(.status)\t\(.conclusion // "" | if . == "" then "-" else . end)"' 2>/dev/null || true)"
  IFS=$'\t' read -r a_status a_concl <<< "$attempt_info"
  [ "$a_status" = "completed" ] || return 1
  if gh api "repos/$repo/actions/runs/$run_id/attempts/$((attempt + 1))" >/dev/null 2>&1; then
    return 1
  fi
  printf '%s\n' "${a_concl:--}"
  return 0
}

# GitHub workflow runs that hold or wait on the production-release
# concurrency group. Prints "id<TAB>workflow<TAB>status" per active run.
# Optional arguments restrict the list of workflows to query (used by
# cli-release.sh to avoid re-querying workflows it already fetched).
production_release_active_runs() {
  local wf idx=0 pdir repo
  local pids=() wfs=()
  repo="$(gh_repo)"
  if [ "$#" -gt 0 ]; then
    wfs=("$@")
  else
    wfs=(acceptance-candidate.yml promote-acceptance-candidate.yml release.yml
      pearl-runtime-release.yml verify-live-coordinator-release-rollout.yml
      renew-release-discovery-head.yml)
  fi
  pdir="$(mktemp -d "${OPS_TMP_DIR:-${TMPDIR:-/tmp}}/prod-active.XXXXXX")"
  for wf in "${wfs[@]}"; do
    idx=$((idx + 1))
    (
      local id status
      while IFS=$'\t' read -r id status; do
        [ -n "$id" ] || continue
        if [ "$status" = "queued" ] && orphaned_queued_rerun_conclusion "$id" >/dev/null; then
          continue
        fi
        printf '%s\t%s\t%s\n' "$id" "$wf" "$status"
      done <<EOF
$(gh run list -R "$repo" -w "$wf" -L 10 \
  --json databaseId,status \
  --jq '.[] | select(.status != "completed") | "\(.databaseId)\t\(.status)"' 2>/dev/null || true)
EOF
    ) > "$pdir/$idx" &
    pids+=("$!")
  done
  local pid
  for pid in "${pids[@]}"; do
    wait "$pid" || true
  done
  local i=1
  while [ "$i" -le "$idx" ]; do
    [ -s "$pdir/$i" ] && cat "$pdir/$i"
    i=$((i + 1))
  done
  rm -rf "$pdir"
}

# Runs of WORKFLOW as JSON lines: id, status, conclusion, headSha, createdAt.
# An in-flight run has no conclusion; print "-" so `read` with IFS=$'\t' (tab is
# IFS whitespace, so empty fields collapse) keeps headSha in its own field.
workflow_runs() {
  local id status concl sha created orphan_concl
  while IFS=$'\t' read -r id status concl sha created; do
    [ -n "$id" ] || continue
    if [ "$status" = "queued" ] && orphan_concl="$(orphaned_queued_rerun_conclusion "$id")"; then
      status="completed"
      concl="$orphan_concl"
    fi
    printf '%s\t%s\t%s\t%s\t%s\n' "$id" "$status" "$concl" "$sha" "$created"
  done <<EOF
$(gh run list -R "$(gh_repo)" -w "$1" -L "${2:-20}" \
  --json databaseId,status,conclusion,headSha,createdAt,updatedAt \
  --jq '.[] | "\(.databaseId)\t\(.status)\t\(.conclusion // "" | if . == "" then "-" else . end)\t\(.headSha)\t\(.createdAt)"' 2>/dev/null || true)
EOF
}

origin_main_sha() {
  git -C "$REPO_ROOT" fetch -q origin main 2>/dev/null || true
  git -C "$REPO_ROOT" rev-parse origin/main 2>/dev/null || true
}

# remote_main_sha: origin's main exactly as origin serves it now (ls-remote),
# fetched into origin/main and checked; prints nothing on any failure. Gates
# that authorize a live mutation use it, never the best-effort tracking ref.
remote_main_sha() {
  local sha
  sha="$(git -C "$REPO_ROOT" ls-remote origin refs/heads/main 2>/dev/null | awk '$2 == "refs/heads/main" {print $1}')"
  is_sha40 "$sha" || return 0
  git -C "$REPO_ROOT" fetch -q origin "+refs/heads/main:refs/remotes/origin/main" 2>/dev/null || return 0
  [ "$(git -C "$REPO_ROOT" rev-parse -q --verify refs/remotes/origin/main 2>/dev/null)" = "$sha" ] || return 0
  printf '%s\n' "$sha"
}

# binary_version_at REV -> CLI binaryVersion in that commit ("" if unreadable)
binary_version_at() {
  git -C "$REPO_ROOT" show "$1:phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift" 2>/dev/null |
    sed -nE 's/^[[:space:]]*static let binaryVersion[[:space:]]*=[[:space:]]*"([^"]+)".*$/\1/p' | head -n1
}

remote_tag_exists() {
  [ -n "$(git -C "$REPO_ROOT" ls-remote --tags origin "refs/tags/$1" 2>/dev/null)" ]
}

# verify_tag_signer OBJECT: the tag object is signed by an explicitly approved
# signer. SSH signatures verify only against MACPROVIDER_RELEASE_TAG_ALLOWED_SIGNERS
# (default ~/.config/macprovider/release-tag-allowed-signers), never the user's
# git config; OpenPGP signatures need a VALIDSIG fingerprint listed in
# MACPROVIDER_RELEASE_TAG_GPG_FINGERPRINTS. Anything else is untrusted.
verify_tag_signer() {
  local obj="$1" body raw f
  local allowed="${MACPROVIDER_RELEASE_TAG_ALLOWED_SIGNERS:-$HOME/.config/macprovider/release-tag-allowed-signers}"
  body="$(git -C "$REPO_ROOT" cat-file tag "$obj" 2>/dev/null)" || return 1
  case "$body" in
    *"-----BEGIN SSH SIGNATURE-----"*)
      [ -s "$allowed" ] || return 1
      git -C "$REPO_ROOT" -c gpg.format=ssh -c "gpg.ssh.allowedSignersFile=$allowed" \
        verify-tag "$obj" >/dev/null 2>&1 ;;
    *"-----BEGIN PGP SIGNATURE-----"*)
      [ -n "${MACPROVIDER_RELEASE_TAG_GPG_FINGERPRINTS:-}" ] || return 1
      raw="$(git -C "$REPO_ROOT" verify-tag --raw "$obj" 2>&1)" || return 1
      for f in $MACPROVIDER_RELEASE_TAG_GPG_FINGERPRINTS; do
        [[ "$f" =~ ^[0-9A-Fa-f]{40}$ ]] || continue
        printf '%s\n' "$raw" | grep -E '^\[GNUPG:\] VALIDSIG ' | tr ' ' '\n' | grep -qix "$f" && return 0
      done
      return 1 ;;
    *) return 1 ;;
  esac
}

# --- ssh -----------------------------------------------------------------

ssh_opts_for() {
  # $1 identity path (may be empty), $2 known_hosts path (may be empty)
  SSH_OPTS=(-o ConnectTimeout=15 -o BatchMode=yes)
  if [ -n "${1-}" ]; then
    SSH_OPTS+=(-i "$1" -o IdentitiesOnly=yes)
  fi
  if [ -n "${2-}" ]; then
    SSH_OPTS+=(-o "UserKnownHostsFile=$2" -o StrictHostKeyChecking=yes)
  fi
}

require_pearl_ssh() {
  [ -n "${PEARL_SSH:-}" ] ||
    refuse "PEARL_SSH is unset; set it in the environment or in $OPS_ENV_FILE (see scripts/ops/README.md)"
}

require_studio_ssh() {
  [ -n "${STUDIO_SSH:-}" ] ||
    refuse "STUDIO_SSH is unset; set STUDIO_SSH (and STUDIO_SSH_KEY if needed) in the environment or in $OPS_ENV_FILE"
}

pearl_ssh() {
  require_pearl_ssh
  ssh_opts_for "${PEARL_SSH_IDENTITY:-}" "${PEARL_SSH_KNOWN_HOSTS:-}"
  # shellcheck disable=SC2029  # callers pass one remote command string on purpose
  ssh "${SSH_OPTS[@]}" "$PEARL_SSH" "$@"
}

studio_ssh() {
  require_studio_ssh
  # STUDIO_SSH=local: the canary provider runs on the operator Mac itself, so
  # run the command here instead of over ssh (no loopback sshd needed).
  if [ "$STUDIO_SSH" = local ]; then
    bash -c "$*"
    return
  fi
  ssh_opts_for "${STUDIO_SSH_KEY:-}" ""
  # shellcheck disable=SC2029
  ssh "${SSH_OPTS[@]}" "$STUDIO_SSH" "$@"
}

# --- completion markers for steps that leave no live trace ----------------

marker_path() { printf '%s/%s/%s.json' "$OPS_STATE_DIR" "$1" "$2"; }

marker_done() { [ -f "$(marker_path "$1" "$2")" ]; }

# mark_done SCOPE STEP EVIDENCE [EXTRA_JSON_OBJECT]
mark_done() {
  local path extra="${4:-}"
  [ -n "$extra" ] || extra='{}'
  path="$(marker_path "$1" "$2")"
  mkdir -p "$(dirname "$path")"
  python3 - "$path" "$2" "$3" "$extra" <<'PY'
import datetime, json, os, sys
path, step_id, evidence, extra = sys.argv[1:5]
record = {
    "step": step_id,
    "evidence": evidence,
    "recorded_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "owner": os.environ.get("MACPROVIDER_OPS_OWNER", ""),
}
record.update(json.loads(extra))
tmp = path + ".tmp"
with open(tmp, "w") as f:
    json.dump(record, f, indent=2, sort_keys=True)
    f.write("\n")
os.replace(tmp, path)
PY
}

marker_field() { json_field "$(marker_path "$1" "$2")" "$3"; }

# --- output ---------------------------------------------------------------

emit_status() {
  python3 - "$OPS_NAME" "$OPS_FACTS" "$OPS_STEPS" <<'PY'
import datetime, json, os, sys
name, facts_path, steps_path = sys.argv[1:4]

def coerce(v):
    if v in ("true", "false"):
        return v == "true"
    if v == "":
        return None
    if v.lstrip("-").isdigit() and len(v) < 16:
        return int(v)
    return v

facts = {}
for line in open(facts_path):
    k, _, v = line.rstrip("\n").partition("\t")
    facts[k] = coerce(v)
steps = []
for line in open(steps_path):
    parts = line.rstrip("\n").split("\t")
    parts += [""] * (3 - len(parts))
    steps.append({"id": parts[0], "state": parts[1], "note": parts[2]})
env = os.environ
nxt = {
    "id": env.get("NEXT_ID", ""),
    "title": env.get("NEXT_TITLE", ""),
    "kind": env.get("NEXT_KIND", ""),
    "command": env.get("NEXT_CMD", ""),
    "reason": env.get("NEXT_REASON", ""),
    "pearl_mutating": bool(env.get("NEXT_DOWNTIME", "")),
    "expected_downtime": env.get("NEXT_DOWNTIME", "") or None,
    "runbook": env.get("NEXT_RUNBOOK", ""),
}
doc = {
    "train": name,
    "generated_at": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "facts": facts,
    "steps": steps,
    "next": nxt,
}
print(json.dumps(doc, sort_keys=True))
w = sys.stderr
w.write("\n== %s status ==\n" % name)
width = max([len(k) for k in facts] + [4])
for k in sorted(facts):
    v = facts[k]
    w.write("  %-*s  %s\n" % (width, k, "" if v is None else (json.dumps(v) if isinstance(v, bool) else v)))
w.write("\n  steps (runbook order):\n")
for s in steps:
    w.write("    [%-11s] %s%s\n" % (s["state"], s["id"], (" - " + s["note"]) if s["note"] else ""))
w.write("\n  NEXT: %s (%s) %s\n" % (nxt["id"] or "-", nxt["kind"] or "-", nxt["title"]))
if nxt["reason"]:
    w.write("    reason:   %s\n" % nxt["reason"])
if nxt["expected_downtime"]:
    w.write("    downtime: %s\n" % nxt["expected_downtime"])
if nxt["runbook"]:
    w.write("    runbook:  %s\n" % nxt["runbook"])
if nxt["command"]:
    w.write("    command:\n")
    for line in nxt["command"].splitlines():
        w.write("      %s\n" % line)
PY
}

export_next() {
  export NEXT_ID NEXT_TITLE NEXT_KIND NEXT_CMD NEXT_REASON NEXT_DOWNTIME NEXT_RUNBOOK
}

# --- next / next --run ----------------------------------------------------

# Controllers with a durable detached-operation lock may override this
# function after sourcing common.sh. The default remains PID-bound for every
# ordinary mutating step; there is no environment-controlled bypass.
acquire_live_lock_for_step() {
  "$OPS_DIR/live-lock.sh" acquire "$MACPROVIDER_OPS_OWNER" --purpose "$OPS_NAME:$NEXT_ID" --bind-pid >&2
}

print_next() {
  printf '# next: %s (%s) %s\n' "${NEXT_ID:--}" "${NEXT_KIND:--}" "$NEXT_TITLE"
  [ -z "$NEXT_REASON" ] || printf '# reason: %s\n' "$NEXT_REASON"
  [ -z "$NEXT_DOWNTIME" ] || printf '# EXPECTED DOWNTIME: %s\n' "$NEXT_DOWNTIME"
  [ -z "$NEXT_RUNBOOK" ] || printf '# runbook: %s\n' "$NEXT_RUNBOOK"
  [ -z "$NEXT_CMD" ] || printf '%s\n' "$NEXT_CMD"
}

run_next() {
  case "$NEXT_KIND" in
    done) log "train complete; nothing to run"; return 0 ;;
    blocked) print_next; refuse "precondition failed: $NEXT_REASON" ;;
    manual)
      print_next
      refuse "step '$NEXT_ID' is operator-owned; run the command above after operator approval, then record it with: $0 next --done $NEXT_ID --evidence '<what proves it>'" ;;
    read|mutate) ;;
    *) die "internal: unknown next kind '$NEXT_KIND'" ;;
  esac
  [ -n "$NEXT_CMD" ] || die "internal: step $NEXT_ID has no command"
  if [ -n "$NEXT_DOWNTIME" ]; then
    # Downtime first, before the lock or any command (pearl-coordinator-rollout.md rule 1).
    printf '=== EXPECTED DOWNTIME for %s: %s ===\n' "$NEXT_ID" "$NEXT_DOWNTIME"
  fi
  if [ "$NEXT_KIND" = "mutate" ] || [ "${OPS_REQUIRE_CLEAN_FOR_ALL:-0}" = 1 ]; then
    require_clean_origin_main
  fi
  if [ "$NEXT_KIND" = "mutate" ]; then
    [ -n "${MACPROVIDER_OPS_OWNER:-}" ] ||
      refuse "MACPROVIDER_OPS_OWNER is unset; name the session that will hold the live-ops lock"
    # Ordinary steps bind the lock to this process; durable detached-operation
    # controllers may override the acquisition hook to retain recovery ownership.
    acquire_live_lock_for_step ||
      refuse "live-ops lock not acquired; see '$OPS_DIR/live-lock.sh status'"
    OPS_LOCK_OWNER="$MACPROVIDER_OPS_OWNER"
    # State may have moved while we waited for the lock: decide again and run
    # only if the same step with the same command is still next.
    local want_id="$NEXT_ID" want_cmd="$NEXT_CMD"
    reset_state
    gather
    if [ "$NEXT_ID" != "$want_id" ] || [ "$NEXT_CMD" != "$want_cmd" ]; then
      refuse "live state changed after taking the lock: next is now '$NEXT_ID' ($NEXT_KIND), not '$want_id'; run status again"
    fi
  fi
  print_next
  export MACPROVIDER_OPS_ENTRYPOINT=1
  local rc=0
  (cd "$REPO_ROOT" && bash -euo pipefail -c "$NEXT_CMD") || rc=$?
  if [ "$rc" -ne 0 ]; then
    log "step $NEXT_ID exited $rc; not recorded as done"
    return "$rc"
  fi
  if [ -n "$NEXT_MARK" ] && ! marker_done "$OPS_SCOPE" "$NEXT_MARK"; then
    mark_done "$OPS_SCOPE" "$NEXT_MARK" "ran: $NEXT_ID"
  fi
  log "step $NEXT_ID completed; re-run '$0 status' for the next step"
}

reset_state() {
  : > "$OPS_FACTS"
  : > "$OPS_STEPS"
  NEXT_ID=""; NEXT_TITLE=""; NEXT_KIND=""; NEXT_CMD=""; NEXT_REASON=""
  NEXT_DOWNTIME=""; NEXT_RUNBOOK=""; NEXT_MARK=""
}

# Mutating steps run only from a clean checkout of the exact origin/main tip,
# so the commands and runbook constants are the reviewed ones.
require_clean_origin_main() {
  local head main dirty
  main="$(remote_main_sha)"
  head="$(git -C "$REPO_ROOT" rev-parse HEAD 2>/dev/null || true)"
  [ -n "$main" ] && [ "$head" = "$main" ] ||
    refuse "checkout HEAD ${head:-?} is not origin/main ${main:-?} (as origin serves it now); run from a fresh worktree at origin/main"
  dirty="$(git -C "$REPO_ROOT" status --porcelain 2>/dev/null | head -n 5)"
  [ -z "$dirty" ] || refuse "working tree is not clean: $(printf '%s' "$dirty" | tr '\n' ' ')"
}

# run_advance: execute consecutive automated (read/mutate) steps until a manual
# gate, a blocked precondition, or train completion. Every mutating step still
# goes through run_next (live-ops lock, clean origin/main, downtime banner).
run_advance() {
  local max_steps="${OPS_ADVANCE_MAX_STEPS:-12}" steps_ran=0 prev_id="" prev_cmd=""
  case "$max_steps" in ''|*[!0-9]*|0) max_steps=12 ;; esac
  while true; do
    reset_state
    gather
    case "$NEXT_KIND" in
      done)
        log "advance complete after $steps_ran step(s): $NEXT_TITLE"
        return 0
        ;;
      manual)
        print_next
        log "advance paused at manual step '$NEXT_ID' after $steps_ran automated step(s)"
        return 0
        ;;
      blocked)
        print_next
        refuse "advance stopped at blocked step '$NEXT_ID' after $steps_ran step(s): $NEXT_REASON"
        ;;
      read|mutate)
        if [ -n "$NEXT_DOWNTIME" ]; then
          print_next
          log "advance paused before downtime-causing step '$NEXT_ID' after $steps_ran automated step(s); run '$0 next --run' explicitly after reviewing expected downtime"
          return 0
        fi
        if [ "$NEXT_ID" = "$prev_id" ] && [ "$NEXT_CMD" = "$prev_cmd" ]; then
          refuse "advance detected no state progress after '$NEXT_ID'; stopping to avoid a loop"
        fi
        if [ "$steps_ran" -ge "$max_steps" ]; then
          refuse "advance reached max step limit ($max_steps); run '$0 status' to inspect"
        fi
        prev_id="$NEXT_ID"
        prev_cmd="$NEXT_CMD"
        run_next
        release_live_lock
        steps_ran=$((steps_ran + 1))
        ;;
      *)
        die "internal: unknown next kind '$NEXT_KIND'"
        ;;
    esac
  done
}

# Shared CLI: status | next [--run|--until-manual] | advance | next --done STEP --evidence TEXT
ops_main() {
  local cmd="${1:-status}"
  shift || true
  case "$cmd" in
    status)
      gather
      export_next
      emit_status
      ;;
    advance)
      [ "$#" -eq 0 ] || die "unknown advance option: $1"
      run_advance
      ;;
    next)
      local run=0 until_manual=0 done_step="" evidence=""
      DONE_PROBE=0
      while [ $# -gt 0 ]; do
        case "$1" in
          --run) run=1 ;;
          --until-manual) until_manual=1 ;;
          --done) done_step="${2:-}"; shift ;;
          --evidence) evidence="${2:-}"; shift ;;
          --probe) DONE_PROBE=1 ;;
          *) die "unknown next option: $1" ;;
        esac
        shift
      done
      if [ "$until_manual" -eq 1 ]; then
        [ -z "$done_step" ] && [ "$DONE_PROBE" = 0 ] || die "--until-manual cannot be combined with --done/--probe"
        run_advance
        return 0
      fi
      gather
      if [ -n "$done_step" ]; then
        [ "$done_step" = "$NEXT_ID" ] || refuse "can only record the current next step ($NEXT_ID), not $done_step"
        [ "$NEXT_KIND" = "manual" ] || refuse "only operator-owned (manual) steps are recorded by hand; $NEXT_ID is $NEXT_KIND"
        if [[ " ${STRUCTURED_STEPS:-} " == *" $done_step "* ]]; then
          [ -z "$evidence" ] || refuse "$done_step does not accept free-text --evidence; use --probe"
          structured_done "$done_step"
          return 0
        fi
        [ "$DONE_PROBE" = 0 ] ||
          refuse "--probe applies only to: ${STRUCTURED_STEPS:-none}"
        [ -n "$evidence" ] || refuse "--evidence is required"
        mark_done "$OPS_SCOPE" "$done_step" "$evidence"
        log "recorded $done_step as done in $(marker_path "$OPS_SCOPE" "$done_step")"
        return 0
      fi
      if [ "$run" -eq 1 ]; then
        run_next
      else
        print_next
      fi
      ;;
    -h|--help|help) usage ;;
    _*) internal "$cmd" "$@" ;;
    *) usage >&2; exit 2 ;;
  esac
}

# shellcheck source=lib/runbook-commands.sh
. "$OPS_LIB_DIR/runbook-commands.sh"

# render_runbook TEXT [VERSION]: fill the host placeholders of a runbook
# constant (lib/runbook-commands.sh) with the configured targets.
render_runbook() {
  local text="$1" ver="${2:-}" url="${COORDINATOR_URL:-}"
  if [[ "$text" == *"<coordinator-url>"* ]]; then
    [[ "$url" =~ ^https://[A-Za-z0-9.-]+(:[0-9]+)?$ ]] || die "COORDINATOR_URL must be https://host[:port] to render this runbook command"
    text="${text//<coordinator-url>/$url}"
  fi
  text="${text//<pearl-ssh>/\"\$PEARL_SSH\"}"
  if [ -n "$ver" ]; then
    is_semver "$ver" || die "render_runbook: bad version $ver"
    text="${text//<ver>/$ver}"
  fi
  printf '%s\n' "$text"
}

# next_meta ID RUNBOOK [DOWNTIME] [MARK]: attach metadata only when ID is the chosen next step.
next_meta() {
  [ "$NEXT_ID" = "$1" ] || return 0
  NEXT_RUNBOOK="$2"
  NEXT_DOWNTIME="${3-}"
  NEXT_MARK="${4-}"
}
