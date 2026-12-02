#!/bin/bash
# #2548 (every Mac serves its best earning output). Runs ON THE STUDIO, started detached by
# studio-2548.sh inside a window whose owner already paused live. This job never pauses,
# restores or restarts anything and refuses to start while a server still runs.
#
# Steps (STEPS, default "provider tests msb selfcheck longrows"):
#   provider  lab-harness release build (-DMACPROVIDER_LAB_HARNESS) of the campaign commit; the
#             release metallib beside it;
#   tests     debug test build, then the suites the campaign changed (TEST_FILTER);
#   msb       item 1 reference: msb-throughput --engine scheduler --scenario throughput,
#             1536-token prompts, 256 timed decode tokens, 3 runs, rows 2 and 4, for
#             Llama-3.1-8B-Instruct-4bit and gpt-oss-20b-MXFP4-Q8 (the cells of
#             docs/evidence/gptoss20b-cb-m5-32gb-2026-11-06, same flags);
#   selfcheck item 1 proof: the campaign build's `serve --no-join` on loopback, owner pin 4, for
#             the same two models; waits for `event=cb_self_check action=applied source=measured`
#             and prints every `action=measured` line (gain per width) beside the msb ratio;
#   longrows  item 9: 4 concurrent ~8K-token prompts (128 output tokens) on Llama-3.1-8B through
#             `serve --no-join`, BEFORE on the installed release binary and AFTER on the campaign
#             build: wall time, per-row TTFT, pool-capacity rejections, /v1/status batching state.
# One model is resident at a time; free memory is checked before every load. Every failure
# prints `BLOCKER:`; the last line is T2548 rc=<n> PASS|FAIL.
set -u
export PATH=/usr/sbin:/opt/homebrew/bin:/usr/bin:/bin
export DEVELOPER_DIR=${DEVELOPER_DIR:-$HOME/Applications/Xcode.app/Contents/Developer}
RUN_ID=${RUN_ID:?RUN_ID unset}
SRC=${SRC:?SRC unset}
COMMIT=${COMMIT:?COMMIT unset}
STEPS=${STEPS:-provider tests msb selfcheck longrows}
L=$HOME/lab-2548
PKG=$SRC/phase3-binary
HERE=$SRC/scripts/lab/2548
OUT=$L/results/$RUN_ID
STORE="$HOME/Library/Application Support/macprovider/models"
BUILD=.build-lab-2548
BIN=${BIN:-$PKG/$BUILD/release}
RELEASE_BIN=${RELEASE_BIN:-/Applications/Malibu.app/Contents/MacOS/macprovider-cli}
METALLIB=${METALLIB:-/Applications/Malibu.app/Contents/MacOS/mlx.metallib}
PORT=${PORT:-18548}
MIN_FREE_GB=${MIN_FREE_GB:-40}
MIN_FREE_MEM_PCT=${MIN_FREE_MEM_PCT:-50}
STALL_S=${STALL_S:-1800}
TEST_FILTER=${TEST_FILTER:-ContinuousBatchingSelfCheckTests|AutoServedSlotsTests|AutotuneRecommendTests|AutotuneModelUpgradeTests|DeepseekV4ContinuousBatchTests|NativeMTPLabCBInputsTests|GLM5NextPagedKVWiringTests|ModelRuntimeSwapTests|SmallMRouteTests|ModelsSubcommandTests}
CAND=$PKG/catalog/autotune/autotune-candidates.json
FAILED=0
SERVE_PID=""
mkdir -p "$OUT"
say() { echo "$(date '+%H:%M:%S') $*"; }
done_rc() { say "T2548 rc=$1 $([ "$1" = 0 ] && echo PASS || echo FAIL)"; exit "$1"; }
die() { say "BLOCKER: $1"; done_rc "${2:-90}"; }
blocker() { say "BLOCKER: $*"; FAILED=1; }
has() { case " $STEPS " in *" $1 "*) return 0 ;; esac; return 1; }
listening() { lsof -nP -iTCP:"$1" -sTCP:LISTEN -t >/dev/null 2>&1; }
free_mem_pct() { memory_pressure 2>/dev/null | awk '/free percentage/ {gsub("%", "", $NF); print $NF}'; }
mem_ok() {  # mem_ok LABEL: free memory at or above MIN_FREE_MEM_PCT before a model load
  local f; f=$(free_mem_pct)
  say "MEM $1 free_pct=${f:-?} floor=$MIN_FREE_MEM_PCT"
  [ "${f:-0}" -ge "$MIN_FREE_MEM_PCT" ] || { blocker "$1: only ${f:-?}% memory free before the load (need $MIN_FREE_MEM_PCT)"; return 1; }
}
stop_serve() {
  [ -n "$SERVE_PID" ] || return 0
  if kill -0 "$SERVE_PID" 2>/dev/null; then
    kill -TERM "$SERVE_PID" 2>/dev/null
    for _ in $(seq 1 120); do kill -0 "$SERVE_PID" 2>/dev/null || break; sleep 0.5; done
    kill -KILL "$SERVE_PID" 2>/dev/null
  fi
  wait "$SERVE_PID" 2>/dev/null; SERVE_PID=""
}
trap stop_serve EXIT

listening 8080 && die "a server listens on :8080; the Studio is not paused" 3
listening "$PORT" && die "port $PORT is busy" 3
launchctl print "gui/$(id -u)/live.malibu.provider" >/dev/null 2>&1 && die "live.malibu.provider is loaded" 3
pgrep -f "[m]acprovider-cli serve" >/dev/null 2>&1 && die "a macprovider-cli serve process runs" 3
free_gb=$(df -g "$HOME" | awk 'NR==2{print $4}')
[ "${free_gb:-0}" -ge "$MIN_FREE_GB" ] || die "only ${free_gb:-?} GB disk free (need $MIN_FREE_GB)" 13
[ -d "$DEVELOPER_DIR" ] || die "no DEVELOPER_DIR at $DEVELOPER_DIR" 92
[ -f "$CAND" ] || die "no $CAND" 11

# model KEY -> tab-separated "dir\tsha\tmodel_id\trevision" from the signed candidates and the provider store.
model() {
  /usr/bin/python3 -I - "$CAND" "$1" "$STORE" <<'PY'
import json, os, sys
cand, key, store = sys.argv[1:4]
row = json.load(open(cand))["rows"][key]
sha = row.get("artifact_sha256") or row["model_sha256"]
base = os.path.join(store, row["model_id"].replace("/", "--"), row["model_revision"])
d = os.path.join(base, sha) if os.path.isfile(os.path.join(base, sha, "config.json")) else base
if not os.path.isfile(os.path.join(d, "config.json")):
    sys.exit(f"no snapshot at {os.path.join(base, sha)}")
print("\t".join([d, sha, row["model_id"], row["model_revision"]]))
PY
}
LLAMA_KEY=meta-llama/llama-3.1-8b-instruct
GPTOSS_KEY=openai/gpt-oss-20b
IFS=$'\t' read -r LLAMA_DIR LLAMA_SHA _ _ <<< "$(model $LLAMA_KEY)" || die "llama: $(model $LLAMA_KEY 2>&1)" 11
IFS=$'\t' read -r GPTOSS_DIR GPTOSS_SHA _ _ <<< "$(model $GPTOSS_KEY)" || die "gpt-oss: $(model $GPTOSS_KEY 2>&1)" 11
[ -n "$LLAMA_DIR" ] && [ -n "$GPTOSS_DIR" ] || die "model snapshots missing" 11
say "JOB_START run=$RUN_ID commit=$COMMIT steps=\"$STEPS\" disk_free=${free_gb}GB mem_free=$(free_mem_pct)% swift=$(swift --version 2>&1 | head -1)"
say "HOST $(sysctl -n machdep.cpu.brand_string) mem=$(($(sysctl -n hw.memsize) / 1073741824))GB os=$(sw_vers -productVersion)"
say "MODELS llama=$LLAMA_DIR gptoss=$GPTOSS_DIR"

if has provider; then
  say "PROVIDER_RELEASE_BUILD lab harness"
  (cd "$PKG" && nice -n 10 swift build -c release --product macprovider-cli --build-path "$BUILD" -Xswiftc -DMACPROVIDER_LAB_HARNESS) \
    > "$OUT/provider-release-build.log" 2>&1 \
    || { grep -E "error:" "$OUT/provider-release-build.log" | sort -u | head -40; die "release build failed" 14; }
  [ -f "$METALLIB" ] || die "no release metallib at $METALLIB" 94
  cp "$METALLIB" "$BIN/mlx.metallib" || die "metallib copy failed" 14
  shasum -a 256 "$BIN/macprovider-cli" "$BIN/mlx.metallib" > "$OUT/identity.sha256"
  say "BUILD_DONE $("$BIN/macprovider-cli" --version 2>&1 | head -1) $(tr '\n' ' ' < "$OUT/identity.sha256" | cut -c1-200)"
fi

if has tests; then
  say "TEST_BUILD debug"
  (cd "$PKG" && nice -n 10 swift build --build-tests --build-path .build-tests-2548) > "$OUT/test-build.log" 2>&1 \
    || { grep -E "error:" "$OUT/test-build.log" | sort -u | head -60; die "test build failed" 15; }
  say "CELL_START tests filter=$TEST_FILTER"
  (cd "$PKG" && swift test --skip-build --build-path .build-tests-2548 --filter "$TEST_FILTER") > "$OUT/tests.log" 2>&1
  rc=$?
  say "CELL_DONE tests rc=$rc $(grep -E 'Executed [0-9]+ tests' "$OUT/tests.log" | tail -1)"
  [ $rc = 0 ] || { grep -E "error:|failed \(" "$OUT/tests.log" | head -30; blocker "tests rc=$rc"; }
fi

if has msb || has selfcheck || has longrows; then
  [ -x "$BIN/macprovider-cli" ] || die "no lab-harness binary at $BIN (run the provider step)" 14
fi

msb() {  # msb LABEL DIR ROWS
  local label=$1 dir=$2 rows=$3
  mem_ok "$label" || return 1
  say "CELL_START $label rows=$rows"
  (cd "$BIN" && ./macprovider-cli msb-throughput --model "$dir" --engine scheduler --scenario throughput --no-compile \
     --prompt-tokens 1536 --decode-tokens 256 --runs 3 --mlx-cache-limit-mb 512 --rows "$rows" --output "$OUT/$label.json") \
    > "$OUT/$label.out" 2> "$OUT/$label.err"
  local rc=$?
  say "CELL_DONE $label rc=$rc $(grep -hoE '(serial_tps_p50|aggregate_tps_p50|aggregate_vs_serial)=[0-9.]+x?' "$OUT/$label.out" "$OUT/$label.err" | tr '\n' ' ')"
  [ $rc = 0 ] || blocker "$label rc=$rc: $(tail -n 3 "$OUT/$label.err" | tr '\n' ' ' | cut -c1-400)"
}
if has msb; then
  for r in 2 4; do msb "msb-llama8b-r$r" "$LLAMA_DIR" "$r"; done
  for r in 2 4; do msb "msb-gptoss20b-r$r" "$GPTOSS_DIR" "$r"; done
fi

serve_config() {  # serve_config KEY DIR SHA SDIR PIN
  /usr/bin/python3 -I - "$CAND" "$1" "$2" "$3" "$PORT" "$4" "$5" <<'PY'
import hashlib, json, sys
cand, key, path, sha, port, sdir, pin = sys.argv[1:8]
raw = open(cand, "rb").read()
doc = json.loads(raw)
row = doc["rows"][key]
q = json.dumps
lines = [f"model: {q(key)}", f"model_artifact_path: {q(path)}", f"model_artifact_sha256: {sha}",
         f"port: {port}", f"ctl_socket_path: {q(sdir + '/ctl.sock')}", "credential_store: protected_file",
         "native_mtp_mode: off", f"model_catalog_key: {q(key)}", f"model_catalog_model_id: {q(row['model_id'])}",
         f"model_catalog_revision: {q(row['model_revision'])}", f"model_catalog_sha256: {q(sha)}",
         f"model_catalog_version: {q(doc['version'])}", f"model_catalog_hash: {q(hashlib.sha256(raw).hexdigest())}"]
if pin != "0":
    lines.append(f"max_concurrency_override: {pin}")
print("\n".join(lines))
PY
}
status() { curl -s --max-time 5 "http://127.0.0.1:$PORT/v1/status"; }
model_loaded() { status | /usr/bin/python3 -I -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("model_loaded") is True else 1)' 2>/dev/null; }
wait_for() {  # wait_for FILE PREDICATE...: stall watcher on FILE's size, no wall-clock cut
  local f=$1; shift
  local last="" since now cur
  since=$(date +%s)
  until "$@"; do
    kill -0 "$SERVE_PID" 2>/dev/null || return 5
    cur=$(stat -f '%z' "$f" 2>/dev/null); now=$(date +%s)
    if [ "$cur" != "$last" ]; then last=$cur; since=$now; fi
    [ $((now - since)) -lt "$STALL_S" ] || return 4
    sleep 5
  done
}
start_serve() {  # start_serve LABEL BINARY KEY DIR SHA PIN
  local label=$1 binary=$2 s=$OUT/$1
  mkdir -p "$s/home" "$s/tmp"
  serve_config "$3" "$4" "$5" "$s" "$6" > "$s/config.yaml" || { blocker "$label: config generation failed"; return 1; }
  mem_ok "$label" || return 1
  say "SERVE_START $label binary=$binary"
  ( export CFFIXED_USER_HOME=$s/home TMPDIR=$s/tmp/ MACPROVIDER_LIFECYCLE_ROOT=$s/home/lifecycle \
      MACPROVIDER_CTL_SOCKET_PATH=$s/tmp/ctl.sock MACPROVIDER_SWITCH_STATE_PATH=$s/tmp/last-switch.ts \
      MACPROVIDER_WATCHDOG_STATE_DIR=$s/home/watchdog MACPROVIDER_AUTO_UPDATE_ENABLED=false
    cd "$(dirname "$binary")" && exec "$binary" serve --config "$s/config.yaml" --no-join > "$s/serve.out" 2> "$s/serve.err" < /dev/null ) &
  SERVE_PID=$!
  wait_for "$s/serve.err" model_loaded; local rc=$?
  [ $rc = 0 ] || { blocker "$label: serve not ready (rc=$rc: 5 exited, 4 stalled): $(tail -n 3 "$s/serve.err" | tr '\n' ' ' | cut -c1-300)"; stop_serve; return 1; }
  status > "$s/status-ready.json"
  say "SERVE_READY $label"
}

if has selfcheck; then
  for m in llama8b gptoss20b; do
    if [ $m = llama8b ]; then key=$LLAMA_KEY dir=$LLAMA_DIR sha=$LLAMA_SHA; else key=$GPTOSS_KEY dir=$GPTOSS_DIR sha=$GPTOSS_SHA; fi
    label=selfcheck-$m
    start_serve "$label" "$BIN/macprovider-cli" "$key" "$dir" "$sha" 4 || continue
    err=$OUT/$label/serve.err
    applied() { grep -q 'event=cb_self_check action=applied source=measured' "$err"; }
    wait_for "$err" applied; rc=$?
    grep -E 'event=cb_self_check action=(step|measured|applied|pass)' "$err" | cut -c1-400 | sed "s/^/SELFCHECK_EVENT $m /"
    status > "$OUT/$label/status.json"
    say "CELL_DONE $label rc=$rc $(grep 'action=applied' "$err" | tail -1 | cut -c1-240)"
    [ $rc = 0 ] || blocker "$label: no measured self-check decision (rc=$rc)"
    stop_serve
  done
fi

if has longrows; then
  for leg in before after; do
    if [ $leg = before ]; then binary=$RELEASE_BIN; else binary=$BIN/macprovider-cli; fi
    [ -x "$binary" ] || { blocker "longrows $leg: no binary at $binary"; continue; }
    label=longrows-$leg
    start_serve "$label" "$binary" "$LLAMA_KEY" "$LLAMA_DIR" "$LLAMA_SHA" 0 || continue
    /usr/bin/python3 -I "$HERE/longrows.py" --port "$PORT" --model "$LLAMA_KEY" --rows 4 --prompt-words 6000 \
      --max-tokens 128 --out "$OUT/$label/longrows.json" > "$OUT/$label/longrows.out" 2>&1
    rc=$?
    status > "$OUT/$label/status-after.json"
    say "CELL_DONE $label rc=$rc $(grep -E '^LONGROWS' "$OUT/$label/longrows.out" | tr '\n' ' ') pool_rejections=$(grep -c 'event=batching_pool_capacity_rejected' "$OUT/$label/serve.err") pool_line=\"$(grep -m1 -oE 'pool_tokens=[0-9]+|paged_pool_tokens=[0-9]+' "$OUT/$label/serve.err")\""
    [ $rc = 0 ] || blocker "$label rc=$rc: $(tail -n 3 "$OUT/$label/longrows.out" | tr '\n' ' ' | cut -c1-300)"
    stop_serve
  done
fi

[ "$FAILED" = 0 ] && done_rc 0
done_rc 1
