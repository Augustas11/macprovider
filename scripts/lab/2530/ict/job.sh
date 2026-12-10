#!/bin/bash
# Studio window for campaign/inkling-cached-turns (#2530): ships a depth-1 clone of the campaign
# branch HEAD + job files to <server-host>:~/lab-inkling-cached-turns/src-<sha12>, takes the GPU lock,
# starts job/remote.sh detached in its own process group with memguard (10% floor), watches it
# (stall watcher only; 3 failed ssh probes = BLOCKER STUDIO_SSH_LOST), pulls results, releases the
# lock. Never pauses or restores live; the block does.
# usage: OUT=<dir outside the tree> [WT=<worktree>] [POC=<canonical checkout>] job.sh [LOG]
# Job files come from this directory of the staged commit; logs and results go to OUT.
set -u
JOBDIR=$(cd "$(dirname "$0")" && pwd)
WT=${WT:-$(cd "$JOBDIR/../../../.." && pwd)}
POC=${POC:-$(dirname "$WT")/macprovider-poc}
OUT=${OUT:?OUT unset: a directory outside the worktree for logs and results}
RUN_ID=$(date -u +%Y%m%dT%H%M%SZ)
LOG=${1:-$OUT/window-$RUN_ID.log}
RES_LOCAL=$OUT/results/$RUN_ID
LOCKSH=$POC/scratchpad/studio-lock.sh
OWNER=inkling-cached-turns
STALL_MIN=30
RLAB='~/lab-inkling-cached-turns'
PROGRESS='^[0-9:]+ (BLOCKER|JOB_|DISK|BUILD_|IDENTITY|LAB_RELEASE|SERVE_|SELF_CHECK|CB_STATUS|LEG_|TTFT_|CONV_|NATIVE_|UNIT_|ICT_|AC26_)|^(AC26_|ICT_|CB_EVENT|NAT_TRACE|UNIT_CASE|BLOCKER:)'
STUDIO_SSH=${STUDIO_SSH:-}  # ssh host of the lab Studio; required before the first remote call
SSH=(ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=6 -o ConnectTimeout=20 "$STUDIO_SSH")
mkdir -p "$OUT" "$(dirname "$LOG")"
say() { echo "$(date '+%H:%M:%S') $*" | tee -a "$LOG"; }
[ -n "$STUDIO_SSH" ] || { say "BLOCKER: STUDIO_SSH is unset; set it to the lab Studio ssh host"; exit 2; }
say "WINDOW_INKLING_CACHED_TURNS run=$RUN_ID log=$LOG"
for f in remote.sh ac26probe.py ictprobe.py feeds2531.py memguard.sh; do
  [ -f "$JOBDIR/$f" ] || { say "BLOCKER: no $JOBDIR/$f"; exit 2; }
done
bash -n "$JOBDIR/remote.sh" || { say "BLOCKER: remote.sh does not parse"; exit 2; }
[ -z "$(git -C "$WT" status --porcelain)" ] || { say "BLOCKER: uncommitted changes in $WT"; exit 2; }
COMMIT=$(git -C "$WT" rev-parse HEAD)
DIGEST=$(sed -nE 's/.*macprovider\.decode-path-digest\.v1:([0-9a-f]{64}).*/\1/p' "$WT/phase3-binary/Sources/macprovider-cli/DecodePathIdentity.generated.swift" | head -n 1)
SHORT=${COMMIT:0:12}
STAGE=$(mktemp -d "$OUT/ict-stage.XXXXXX")
git init -q "$STAGE/src" \
  && git -C "$STAGE/src" fetch -q --no-tags --depth 1 "file://$WT" "+refs/heads/campaign/inkling-cached-turns:refs/heads/lab" \
  && git -C "$STAGE/src" -c advice.detachedHead=false checkout -q --detach lab \
  || { say "BLOCKER: depth-1 clone failed"; exit 2; }
[ "$(git -C "$STAGE/src" rev-parse HEAD)" = "$COMMIT" ] || { say "BLOCKER: staged HEAD is not $COMMIT"; exit 2; }
mkdir -p "$STAGE/src/job" && cp "$STAGE/src/scripts/lab/2530/ict"/{remote.sh,ac26probe.py,ictprobe.py,feeds2531.py,memguard.sh} "$STAGE/src/job/" \
  || { say "BLOCKER: the staged commit has no scripts/lab/2530/ict job files"; exit 2; }
say "STAGED $COMMIT digest=$DIGEST $(du -sh "$STAGE/src" | cut -f1) JOB_FILES $(cd "$STAGE/src/job" && shasum -a 256 -- * | awk '{print $2 "=" substr($1,1,12)}' | tr '\n' ' ')"
JOB_ENV=()
for n in PORT FEED_PORT MIN_FREE_GB MIN_FREE_MEM_GB STALL_S TURNS MAX_TOKENS ROWS TTFT_CONVS MTP_CONVS; do
  [ -z "${!n:-}" ] || JOB_ENV+=("$(printf '%q' "$n=${!n}")")
done

HAVE_LOCK=0 PID=""
finish() {
  local rc=$?
  if [ -n "$PID" ] && "${SSH[@]}" "kill -0 $PID 2>/dev/null"; then
    say "remote job still running at exit; stopping its own process group $PID"
    "${SSH[@]}" "kill -TERM -- -$PID 2>/dev/null; sleep 15; kill -KILL -- -$PID 2>/dev/null; true"
  fi
  [ "$HAVE_LOCK" = 1 ] && STUDIO_LANE=gpu bash "$LOCKSH" release "$OWNER" >> "$LOG" 2>&1 && say "LOCK_RELEASED $OWNER"
  rm -rf "$STAGE"
  say "WINDOW_END rc=$rc"
}
trap finish EXIT
trap 'exit 130' INT TERM HUP
STUDIO_LANE=gpu bash "$LOCKSH" acquire "$OWNER" >> "$LOG" 2>&1 || { say "BLOCKER: gpu lock acquire failed"; exit 3; }
HAVE_LOCK=1; say "LOCK_ACQUIRED $OWNER"
SRC_R="lab-inkling-cached-turns/src-$SHORT"
"${SSH[@]}" "mkdir -p $RLAB/logs $RLAB/results && rm -rf ~/$SRC_R" || { say "BLOCKER: Studio lab dir setup failed"; exit 2; }
tar -C "$STAGE" -czf - src | "${SSH[@]}" "mkdir -p ~/$SRC_R.tmp && tar -xzf - -C ~/$SRC_R.tmp && mv ~/$SRC_R.tmp/src ~/$SRC_R && rmdir ~/$SRC_R.tmp" \
  || { say "BLOCKER: source copy to the Studio failed"; exit 2; }
say "SHIPPED $STUDIO_SSH:~/$SRC_R"
PID=$("${SSH[@]}" "bash -s -- $RUN_ID 10 $SRC_R $COMMIT $DIGEST ${JOB_ENV[*]:-}" <<'REMOTE'
set -m
run=$1 floor=$2 src=$HOME/$3 commit=$4 digest=$5
shift 5
lab=$HOME/lab-inkling-cached-turns
mkdir -p "$lab/logs" "$lab/results/$run"
env LAB="$lab" RUN_ID="$run" SRC="$src" COMMIT="$commit" DIGEST="$digest" "$@" \
  nohup bash "$src/job/remote.sh" > "$lab/logs/job-$run.log" 2>&1 < /dev/null &
jp=$!
nohup bash "$src/job/memguard.sh" "$jp" "$floor" "$lab/results/$run/memguard.log" > /dev/null 2>&1 < /dev/null &
echo "$jp"
REMOTE
)
case "$PID" in ''|*[!0-9]*) say "BLOCKER: remote job did not start (pid='$PID')"; PID=""; exit 4 ;; esac
say "JOB_STARTED pgid=$PID log=$STUDIO_SSH:$RLAB/logs/job-$RUN_ID.log"
seen=0 stalled=0 sshfail=0
while :; do
  sleep 60
  alive=$("${SSH[@]}" "kill -0 $PID 2>/dev/null && echo yes || echo no") || alive=unknown
  if [ "$alive" = unknown ]; then
    sshfail=$((sshfail + 1)); say "ssh probe failed ($sshfail), retrying"
    [ "$sshfail" -ge 3 ] && { say "BLOCKER: STUDIO_SSH_LOST no ssh to the Studio for 3 probes"; PID=""; exit 6; }
    continue
  fi
  sshfail=0
  new=$("${SSH[@]}" "grep -E '$PROGRESS' $RLAB/logs/job-$RUN_ID.log 2>/dev/null")
  n=$(printf '%s\n' "$new" | grep -c .)
  [ "$n" -gt "$seen" ] && { printf '%s\n' "$new" | tail -n +$((seen + 1)) | tee -a "$LOG"; seen=$n; }
  [ "$alive" = no ] && break
  "${SSH[@]}" "grep -q MEMGUARD_KILL $RLAB/results/$RUN_ID/memguard.log 2>/dev/null" && say "BLOCKER: the memory guard stopped the job"
  fresh=$("${SSH[@]}" "find $RLAB/results/$RUN_ID $RLAB/logs ~/$SRC_R/phase3-binary/.build-lab ~/$SRC_R/phase3-binary/.build-test -type f -mmin -$STALL_MIN 2>/dev/null | head -n 1")
  if [ -z "$fresh" ]; then
    stalled=$((stalled + 1))
    [ $((stalled % STALL_MIN)) = 1 ] && say "BLOCKER: no file progress for ${STALL_MIN}+ minutes"
  else stalled=0; fi
done
say "remote job exited"; PID=""
mkdir -p "$RES_LOCAL"
rsync -a --exclude 'metallib/' "$STUDIO_SSH:lab-inkling-cached-turns/results/$RUN_ID/" "$RES_LOCAL/" >> "$LOG" 2>&1 || say "BLOCKER: results pull failed"
rsync -a "$STUDIO_SSH:lab-inkling-cached-turns/logs/job-$RUN_ID.log" "$RES_LOCAL/" >> "$LOG" 2>&1
say "RESULTS $RES_LOCAL"
if grep -q 'JOB_PASS' "$RES_LOCAL/job-$RUN_ID.log" 2>/dev/null; then say "JOB_PASS"; else say "JOB_FAIL"; exit 1; fi
