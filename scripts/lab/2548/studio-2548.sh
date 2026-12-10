#!/bin/bash
# #2548 lab cells on the Studio, launched from the dev Mac inside a Studio window whose owner
# already paused live and the runner's Studio target. This script never pauses or restores
# anything and refuses to start if the Studio is not paused.
#
# Part 1: ships the committed campaign HEAD (git archive of phase3-binary and scripts/lab/2548)
# to ~/lab-2548/src-<sha12>, takes the Studio GPU lock, starts job.sh detached in its own
# process group with memguard.sh (10% free floor), watches it (stall watcher only, no wall-clock
# cut; three failed ssh probes print STUDIO_SSH_LOST), stops that process group if it still
# runs, pulls ~/lab-2548/results/<run> to $POC/scratchpad/2548/results/<run>, releases the lock.
# Part 2 (ITEM5=1, default): item 5, the formal SPEC-048 R015 matrix for Qwen3.6-35B-A3B at a
# signed prompt cap of 8192, through the existing scripts/lab/ablit-perf/studio-ablit-perf.sh
# (JOB_SCRIPT=job-qwen-mtp-cap.sh QMTP_FORMAL=1 QMTP_CAP=8192 QMTP_MODELS=qwen36-35b), which
# takes and releases the GPU lock itself and keeps the same never-pause rules.
# Last line: T2548 rc=<n> PASS|FAIL (rc of part 1, or of part 2 when part 1 passed).
#
# Usage: studio-2548.sh [--dry-run]   env: STEPS (job default "provider tests msb selfcheck
#   longrows"), BIN (Studio path of an earlier lab-harness release directory), ITEM5 (1|0).
# Estimated length (estimate, not measured): release build ~12 min; debug test build and the
# changed suites ~25 min; msb cells 2 models x rows 2,4 x 3 runs ~15 min; self-check serves
# (owner pin 4, 257-token passes) ~25 min; long rows before/after ~15 min; part 2 formal
# matrix (prompts 1536/4096/8192, outputs 128/512, 10 blocks, gated cells, 1800 s sustained)
# ~100 min. About 3 h 10 min. RAM: one model at a time, peak about 30 GB (Qwen3.6-35B-A3B
# with MTP head); part 1 peak about 16 GB (gpt-oss-20b at 4 rows).
set -u
DRY=0
for a in "$@"; do case "$a" in --dry-run) DRY=1 ;; *) echo "unknown argument $a"; exit 2 ;; esac; done
HERE="$(cd "$(dirname "$0")" && pwd)"
REPO="$(cd "$HERE/../../.." && pwd)"
POC=${POC:-$HOME/macprovider-poc}
SCR=$POC/scratchpad/2548; RES=$SCR/results
RUN_ID=$(date -u +%Y%m%dT%H%M%SZ)
LOG=$SCR/studio-2548-$RUN_ID.log
LOCKSH=$POC/scratchpad/studio-lock.sh
OWNER=t2548
STALL_MIN=30
STUDIO_SSH=${STUDIO_SSH:-}  # ssh host of the lab Studio; required before the first remote call
SSH=(ssh -o ServerAliveInterval=30 -o ServerAliveCountMax=6 "$STUDIO_SSH")
SHIP=(phase3-binary scripts/lab/2548 docs/evidence/glm53-flash-t4-2026-10-17)
RC=99
mkdir -p "$SCR" "$RES"; : > "$LOG"
say() { echo "$(date '+%H:%M:%S') $*" | tee -a "$LOG"; }
blocker() { say "BLOCKER: $*"; }
final() { say "T2548 rc=$RC $([ "$RC" = 0 ] && echo PASS || echo FAIL)"; }

for f in "$HERE/job.sh" "$HERE/memguard.sh" "$0"; do
  bash -n "$f" || { blocker "$f does not parse"; final; exit 2; }
done
# The job ships `git archive` of the committed HEAD; nothing needs to be pushed.
COMMIT=$(git -C "$REPO" rev-parse HEAD)
[ -z "$(git -C "$REPO" status --porcelain -- "${SHIP[@]}")" ] || { blocker "uncommitted changes under ${SHIP[*]}; commit and push first"; final; exit 2; }
STEPS=${STEPS:-provider tests msb selfcheck longrows}
ITEM5=${ITEM5:-1}
# BIN: an earlier run's lab-harness release directory on the Studio (steps without a rebuild).
BIN_ENV=""; [ -n "${BIN:-}" ] && BIN_ENV=" BIN=$BIN"
SRC_REMOTE=lab-2548/src-${COMMIT:0:12}
say "T2548_START run=$RUN_ID commit=${COMMIT:0:12} steps=\"$STEPS\" dry_run=$DRY log=$LOG"
if [ "$DRY" = 1 ]; then
  say "DRY git archive $COMMIT ${SHIP[*]} | ssh $STUDIO_SSH tar -x -C $SRC_REMOTE"
  say "DRY studio$ RUN_ID=$RUN_ID SRC=~/$SRC_REMOTE COMMIT=$COMMIT STEPS=\"$STEPS\" nohup bash job.sh (own pgid) + memguard 10%"
  RC=0; final; exit 0
fi

[ -n "$STUDIO_SSH" ] || { blocker "STUDIO_SSH is unset; set it to the lab Studio ssh host"; final; exit 2; }
pre=$("${SSH[@]}" 'u=$(id -u)
  lsof -nP -iTCP:8080 -sTCP:LISTEN -t >/dev/null 2>&1 && echo LISTEN_8080
  launchctl print gui/$u/live.malibu.provider >/dev/null 2>&1 && echo LIVE_LOADED
  pgrep -f "[m]acprovider-cli serve" >/dev/null 2>&1 && echo SERVE_RUNNING
  echo "FREE_GB $(df -g ~ | awk "NR==2{print \$4}")"
  echo done') || { blocker "ssh $STUDIO_SSH failed"; final; exit 2; }
busy=$(echo "$pre" | grep -vE '^(done|FREE_GB .*)$')
[ -z "$busy" ] || { blocker "refusing to start, the Studio is not paused: $(echo "$busy" | tr '\n' ' ')"; final; exit 3; }
free_gb=$(echo "$pre" | awk '/^FREE_GB/{print $2}')
[ "${free_gb:-0}" -ge 40 ] || { blocker "only ${free_gb:-?} GB free on the Studio (need 40)"; final; exit 3; }
say "preflight ok: Studio paused, ${free_gb} GB free"

STUDIO_LANE=gpu bash "$LOCKSH" acquire "$OWNER" >> "$LOG" 2>&1 || { blocker "Studio GPU lock busy"; final; exit 4; }
PID=""
PART1_DONE=0
finish() {
  if [ -n "$PID" ] && "${SSH[@]}" "kill -0 $PID 2>/dev/null"; then
    say "remote job still running at exit; stopping its process group $PID"
    "${SSH[@]}" "kill -TERM -- -$PID 2>/dev/null; sleep 10; kill -KILL -- -$PID 2>/dev/null; true"
  fi
  mkdir -p "$RES/$RUN_ID"
  rsync -a --exclude '*metallib' "$STUDIO_SSH:lab-2548/results/$RUN_ID/" "$RES/$RUN_ID/" >> "$LOG" 2>&1 || blocker "results pull failed"
  rsync -a "$STUDIO_SSH:lab-2548/logs/job-$RUN_ID.log" "$STUDIO_SSH:lab-2548/logs/memguard-$RUN_ID.log" "$RES/$RUN_ID/" >> "$LOG" 2>&1
  STUDIO_LANE=gpu bash "$LOCKSH" release "$OWNER" >> "$LOG" 2>&1; say "LOCK_RELEASED $OWNER"
  local jl=$RES/$RUN_ID/job-$RUN_ID.log line
  line=$(grep -h ' T2548 rc=' "$jl" 2>/dev/null | tail -1)
  if [ -n "$line" ]; then
    grep -hE 'BLOCKER:|CELL_DONE|BUILD_DONE|T2548_|SELFCHECK_EVENT|LONGROWS' "$jl" | tail -80 | tee -a "$LOG"
    RC=$(echo "$line" | sed -E 's/.*rc=([0-9]+).*/\1/')
  else
    blocker "the job printed no T2548 line; see $jl"
  fi
  say "Results: $RES/$RUN_ID"
  if [ "$RC" = 0 ] && [ "$ITEM5" = 1 ] && [ "$PART1_DONE" = 1 ]; then
    say "ITEM5_START formal R015 Qwen3.6-35B-A3B cap 8192 via studio-ablit-perf.sh"
    JOB_SCRIPT=job-qwen-mtp-cap.sh QMTP_FORMAL=1 QMTP_CAP=8192 QMTP_MODELS=qwen36-35b \
      bash "$REPO/scripts/lab/ablit-perf/studio-ablit-perf.sh" 2>&1 | tee -a "$LOG"
    RC=${PIPESTATUS[0]}
    say "ITEM5_DONE rc=$RC"
  fi
  final
  exit "$RC"
}
trap finish EXIT

"${SSH[@]}" "mkdir -p lab-2548/logs $SRC_REMOTE" || { blocker "remote mkdir failed"; exit 5; }
git -C "$REPO" archive --format=tar "$COMMIT" "${SHIP[@]}" | "${SSH[@]}" "tar -x -C $SRC_REMOTE" \
  || { blocker "shipping $COMMIT failed"; exit 5; }
PID=$("${SSH[@]}" "cd lab-2548 && RUN_ID=$RUN_ID SRC=\$HOME/$SRC_REMOTE COMMIT=$COMMIT STEPS='$STEPS'$BIN_ENV nohup /usr/bin/perl -e 'setpgrp(0,0); exec @ARGV' bash \$HOME/$SRC_REMOTE/scripts/lab/2548/job.sh > logs/job-$RUN_ID.log 2>&1 < /dev/null & jp=\$!; nohup bash \$HOME/$SRC_REMOTE/scripts/lab/2548/memguard.sh \$jp 10 logs/memguard-$RUN_ID.log > /dev/null 2>&1 < /dev/null & echo \$jp") \
  || { blocker "remote start failed"; exit 5; }
say "JOB_STARTED pid=$PID log=~/lab-2548/logs/job-$RUN_ID.log"

fails=0; last=""; still=0
while :; do
  sleep 60
  if out=$("${SSH[@]}" "kill -0 $PID 2>/dev/null && echo RUNNING; tail -n 1 lab-2548/logs/job-$RUN_ID.log; ls -lR lab-2548/results/$RUN_ID 2>/dev/null | md5; ls -l $SRC_REMOTE/phase3-binary/.build-lab-2548 $SRC_REMOTE/phase3-binary/.build-tests-2548 2>/dev/null | md5"); then
    fails=0
  else
    fails=$((fails + 1)); [ "$fails" -ge 3 ] && { blocker "STUDIO_SSH_LOST: 3 failed ssh probes"; exit 6; }; continue
  fi
  line=$(echo "$out" | sed -n 2p); case "$line" in *BLOCKER*|*CELL_DONE*|*CELL_START*|*BUILD_DONE*|*T2548_*) say "$line" ;; esac
  echo "$out" | grep -q '^RUNNING$' || break
  [ "$out" = "$last" ] && still=$((still + 1)) || still=0; last=$out
  [ "$still" -ge "$STALL_MIN" ] && { blocker "no progress for $STALL_MIN min"; exit 7; }
done
PID=""
PART1_DONE=1
exit 0
