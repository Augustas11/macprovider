#!/bin/zsh
# GLM-5.3-Flash prefill time-share window (lab only). Runs ON the Studio under
# nohup. Snapshots, pauses, drains and boots out the live provider, then for
# each build in BUILDS (default "main cand") starts an isolated no-join
# loopback lab serve of that build's release binary on the live artifact and
# drives glm53_prefill_share.py through CELLS, serially. The EXIT trap always
# restores the live provider and compares it with the snapshot; RESTORED or
# RESTORE_FAILED marks the window directory. No wall-clock ceiling: the
# operator-side watcher flags a stall. Pausing the Pearl buyer runner's Studio
# target is the operator side's job, before this starts and after it ends.
#
# Layout: $L/<build>/src (source copy), $L/<build>/src/phase3-binary/.build/
# release/{macprovider-cli,mlx.metallib} (build.sh). Window dir: $L/window-*.
# Env: L, SRC (the source copy whose lab scripts run, default $L/cand/src),
# BUILDS, CELLS, LAB_PORT (18094), LONG_TOKENS (128000), MIN_FREE_GB (200).
export PATH=/usr/sbin:/opt/homebrew/bin:/usr/bin:/bin
L=${L:-$HOME/lab-prefill-share}
W=${W:-$L/window-$(date -u +%Y%m%dT%H%M%SZ)}; mkdir -p $W
echo $W > $L/CURRENT_WINDOW
BUILDS=(${=BUILDS:-main cand})
CELLS=(${=CELLS:-idle-probe long-alone-16k long-alone-64k long-alone long-probes sustained-decode})
LAB_PORT=${LAB_PORT:-18094}
LONG_TOKENS=${LONG_TOKENS:-128000}
MIN_FREE_GB=${MIN_FREE_GB:-200}
SRC=${SRC:-$L/cand/src}
DRIVER=$SRC/scripts/lab/cb-studio/glm53_prefill_share.py
LIVE_CTL=$SRC/scripts/lab/cb-studio/live-ctl.py
LIVE_BINARY=$HOME/macprovider/macprovider-cli
LIVE_CONFIG=$HOME/.config/macprovider/config.yaml
LOCK=$HOME/.glm53-prefill-share-window.lock
MODEL_ID=zai-org/glm-5.3-flash-uncensored
uid=$(id -u)
worst=0
SERVE_PID=
DRIVER_PID=

log() { echo "$(date -u +%FT%TZ) $*" | tee -a $W/wrapper.log; }

st() { curl -s --max-time 3 http://127.0.0.1:8080/v1/status | /usr/bin/python3 -I -c 'import sys,json;d=json.load(sys.stdin);print(d.get("model_loaded"),(d.get("lifecycle") or {}).get("state"),d.get("requests_in_flight"))' 2>/dev/null; }

snapshot() {
  curl -s --max-time 5 http://127.0.0.1:8080/v1/status | /usr/bin/python3 -I -c '
import json,sys,hashlib
d=json.load(sys.stdin)
print(json.dumps({"binary_version": d.get("binary_version"), "model": d.get("model"),
  "state": (d.get("lifecycle") or {}).get("state"), "decode_path_digest": (d.get("build_identity") or {}).get("decode_path_digest"),
  "model_loaded": d.get("model_loaded"), "requests_in_flight": d.get("requests_in_flight"),
  "binary_sha256": hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest()}, sort_keys=True))' $LIVE_BINARY 2>/dev/null
}

stop_serve() {
  [[ -n $SERVE_PID ]] || return 0
  kill -TERM $SERVE_PID 2>/dev/null
  local i; for i in {1..24}; do kill -0 $SERVE_PID 2>/dev/null || break; sleep 5; done
  kill -KILL $SERVE_PID 2>/dev/null
  SERVE_PID=
}

restore() {
  log "restore begin"
  # Only the driver this window started; never a global pkill.
  [[ -n $DRIVER_PID ]] && kill -TERM $DRIVER_PID 2>/dev/null
  DRIVER_PID=
  stop_serve
  launchctl print gui/$uid/live.malibu.provider >/dev/null 2>&1 || launchctl bootstrap gui/$uid $HOME/Library/LaunchAgents/live.malibu.provider.plist
  local s= i
  for i in {1..180}; do s=$(st); [[ $s == True* ]] && break; sleep 10; done
  for i in 1 2 3 4 5; do /usr/bin/python3 -I $LIVE_CTL resume >> $W/wrapper.log 2>&1 && break; sleep 10; done
  for i in {1..60}; do s=$(st); [[ $s == *serving_buyers* ]] && break; sleep 5; done
  launchctl print gui/$uid/live.malibu.provider-watchdog >/dev/null 2>&1 || launchctl bootstrap gui/$uid $HOME/Library/LaunchAgents/live.malibu.provider-watchdog.plist
  snapshot > $W/live-after.json
  local result
  result=$(/usr/bin/python3 -I -c '
import json,sys
a=json.load(open(sys.argv[1])); b=json.load(open(sys.argv[2]))
bad=[k for k in ("binary_version","model","decode_path_digest","binary_sha256") if a.get(k)!=b.get(k)]
print("SNAPSHOT_OK" if not bad and b.get("state")=="serving_buyers" else "SNAPSHOT_MISMATCH "+" ".join(bad)+" state="+str(b.get("state")))' $W/live-before.json $W/live-after.json 2>&1) || result="SNAPSHOT_MISMATCH unreadable"
  log "$result"
  log "restore end"
  if [[ $result == SNAPSHOT_OK ]]; then
    touch $W/RESTORED
    rm -f $LOCK/pid; rmdir $LOCK 2>/dev/null
  else
    touch $W/RESTORE_FAILED
    log "BLOCKER: live restore did not verify; lock kept at $LOCK"
  fi
}

free_gb() {
  vm_stat | /usr/bin/python3 -I -c '
import re,sys
t=sys.stdin.read(); page=int(re.search(r"page size of (\d+)",t).group(1))
v=lambda k:int(re.search(k+r":\s+(\d+)",t).group(1))
print((v("Pages free")+v("Pages inactive")+v("Pages speculative")+v("Pages purgeable"))*page//2**30)'
}

# Lab serve config: the live serve's CB, paged-KV, context and slot settings
# on the live artifact, no coordinator, an accepted tuple for this runtime.
write_config() {
  local metallib_sha=$1 out=$2
  /usr/bin/python3 -I - $LIVE_CONFIG $LAB_PORT $W/ctl.sock $metallib_sha > $out <<'EOF'
import re,sys
live=open(sys.argv[1]).read()
def field(name):
    m=re.search(r"^"+name+r":\s*(.+)$", live, re.M); return m.group(1).strip()
blocks=re.search(r"^\s+max_physical_blocks:\s*(\d+)", live, re.M).group(1)
print(f"""model: {field('model')}
model_artifact_path: {field('model_artifact_path')}
model_artifact_sha256: {field('model_artifact_sha256')}
port: {sys.argv[2]}
ctl_socket_path: "{sys.argv[3]}"
credential_store: protected_file
max_context_override: {field('max_context_override')}
continuous_batching: canary
continuous_batch_queue_limit: {field('continuous_batch_queue_limit')}
mlx_cache_limit_mb: {field('mlx_cache_limit_mb')}
paged_kv:
  enabled: true
  max_physical_blocks: {blocks}
continuous_batching_cached_turns: true
native_mtp_mode: off
max_concurrency_override: {field('max_concurrency_override')}
continuous_batching_accepted_tuples:
  - {{model_id: {field('model')}, model_sha256: {field('model_artifact_sha256')}, tokenizer_sha256: 4baf3a707b1fa2d79540fa901b69203efc844c403bc8d2e5145a29c67c300f12, chat_template_sha256: 4fcb509efcd1c93296c21e44a6a616553ff4cebdb4186d9e80bb77698d0b7824, cache_class: mixed, kv_dtype: fp16, requires_moe: true, hardware_class: "apple-silicon:Apple M3 Ultra:ram-256gb", metallib_sha256: {sys.argv[4]}, kernel_identifier: macprovider_paged_kv_gather_v1, cached_turns_accepted: true}}""")
EOF
}

start_serve() {
  local bin=$1 config=$2 stem=$3
  MACPROVIDER_CB_TRACE=1 $bin serve --config $config --no-join --autotune-candidate > $stem.out 2> $stem.err < /dev/null &
  SERVE_PID=$!
  local i
  for i in {1..240}; do
    kill -0 $SERVE_PID 2>/dev/null || { log "BLOCKER: lab serve exited; see $stem.err"; SERVE_PID=; return 5; }
    if curl -s --max-time 3 http://127.0.0.1:$LAB_PORT/v1/status |
         /usr/bin/python3 -I -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("model_loaded") is True else 1)' 2>/dev/null; then
      [[ $(ps -o comm= -p $SERVE_PID) == $bin ]] || { log "BLOCKER: serve pid is not $bin"; return 5; }
      return 0
    fi
    sleep 5
  done
  log "BLOCKER: lab serve not ready after 1200 s"; return 5
}

run_build() {
  local build=$1 out=$W/$1
  local bin=$L/$build/src/phase3-binary/.build/release/macprovider-cli
  mkdir -p $out
  [[ -x $bin && -f ${bin:h}/mlx.metallib ]] || { log "BLOCKER: no binary for $build"; return 3; }
  shasum -a 256 $bin ${bin:h}/mlx.metallib > $out/identity.sha256
  local free=$(free_gb)
  log "$build free_gb=$free"
  (( free >= MIN_FREE_GB )) || { log "BLOCKER: free memory ${free} GB < ${MIN_FREE_GB} GB before load"; return 3; }
  write_config $(shasum -a 256 ${bin:h}/mlx.metallib | cut -d' ' -f1) $out/config.yaml
  start_serve $bin $out/config.yaml $out/serve || return $?
  log "$build serve ready pid=$SERVE_PID"
  grep -m1 'runtime-identity' $out/serve.err >> $W/wrapper.log
  local cell rc
  for cell in $CELLS; do
    log "$build $cell begin"
    /usr/bin/python3 -I $DRIVER --port $LAB_PORT --model $MODEL_ID --cell $cell --run-id $build-$cell-${W##*/window-} \
      --long-tokens $LONG_TOKENS > $out/$cell.json 2> $out/$cell.err &
    DRIVER_PID=$!
    wait $DRIVER_PID
    rc=$?
    DRIVER_PID=
    /usr/bin/python3 -I $DRIVER --split $out/serve.err $out/$cell.json > $out/$cell.split.json 2>> $out/$cell.err
    log "$build $cell rc=$rc $(cat $out/$cell.split.json 2>/dev/null)"
    (( rc == 0 )) || { log "BLOCKER: $build $cell driver rc=$rc"; return $rc; }
  done
  curl -s http://127.0.0.1:$LAB_PORT/v1/status > $out/status-end.json
  stop_serve
  {
    echo "batching_admitted=$(grep -c 'event=batching_admitted' $out/serve.err)"
    echo "serial_routed_after_ready=$(grep 'serial_routed' $out/serve.err | grep -vc 'model_not_loaded' )"
    echo "forward_failures=$(grep -cE 'batching_forward_failed|batching_prefill_failed' $out/serve.err)"
  } | tee -a $W/wrapper.log
}

if ! mkdir $LOCK 2>/dev/null; then log "refusing: another window holds $LOCK"; exit 3; fi
echo $$ > $LOCK/pid
snapshot > $W/live-before.json; log "before $(cat $W/live-before.json)"
if ! grep -q serving_buyers $W/live-before.json; then
  log "refusing: live provider not serving_buyers before the window"
  rm -f $LOCK/pid; rmdir $LOCK; exit 3
fi
trap restore EXIT
trap 'exit 130' INT TERM HUP
log "pause live"; /usr/bin/python3 -I $LIVE_CTL pause >> $W/wrapper.log 2>&1
n=
for i in {1..120}; do n=$(st | awk '{print $3}'); [[ $n == 0 ]] && break; sleep 5; done
log "drained in_flight=${n:-unknown}"
[[ $n == 0 ]] || { log "BLOCKER: refusing bootout, in_flight=${n:-unknown}"; exit 4; }
launchctl bootout gui/$uid/live.malibu.provider-watchdog 2>/dev/null; launchctl bootout gui/$uid/live.malibu.provider 2>/dev/null
for i in {1..24}; do [[ -z $(lsof -nP -t -iTCP:8080 -sTCP:LISTEN 2>/dev/null) ]] && ! pgrep -f "^$LIVE_BINARY serve" >/dev/null && break; sleep 5; done
pgrep -f "^$LIVE_BINARY serve" >/dev/null && { log "BLOCKER: live serve still running after bootout"; exit 4; }
log "live booted out"
for b in $BUILDS; do
  run_build $b; rc=$?
  log "build $b rc=$rc"
  (( rc == 0 )) || { worst=$rc; break; }
done
log "all builds done rc=$worst"
exit $worst
