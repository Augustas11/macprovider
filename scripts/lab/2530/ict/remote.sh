#!/bin/bash
# Runs ON THE STUDIO, started detached in its own process group by ict/job.sh, which holds the
# Studio GPU lock. Live is paused by the block before this runs; this script never pauses,
# restores or restarts live or the runner, and refuses to start while anything of theirs runs.
#
# Inkling 2 Mini cached-turn CB fix (campaign/inkling-cached-turns, #2530), on a local release
# build of the campaign branch (lab harness: token capture + loopback static feeds):
#  1. preflight; 2. `swift build -c release` (-DMACPROVIDER_LAB_HARNESS) + metallib; the binary must
#     carry the branch's decode-path digest;
#  3. isolated store (APFS clone) + identity; throwaway-key lab release (rehearsal, inkling2 profile)
#     served on 127.0.0.1:FEED_PORT;
#  4. serve `ord`: native MTP off, CB on, cached turns on, operator tuple cached_turns_accepted true.
#     The FR-CB10 self-check's AC-26 probe must pass (cached_turns_decided result=passed) with a
#     `recurrent_checkpoint=` hit. Then AC-26 leg (a) (ac26probe.py, rows 1 and 2, TURNS turns,
#     --retained check), turn-2 TTFT cached vs cold with token parity (ictprobe.py ttft), and the
#     ordinary reference for the keyed native-MTP conversations (ictprobe.py conv);
#  5. serve `nat`: native MTP auto + the lab release, same CB config: the keyed conversations again;
#     token parity against `ord` and decode tok/s (ictprobe.py check-mtp);
#  6. unit tests on this build's tree (debug test build, filtered) and the touched Python tests.
#  7. ac26-proof.json with the evidence id (`ac26` token) on PASS.
# Every failure prints `BLOCKER:`; last line JOB_PASS or JOB_FAIL.
set -u
export PATH=/usr/sbin:/opt/homebrew/bin:/usr/bin:/bin
export HF_HUB_OFFLINE=1 HF_HUB_DISABLE_TELEMETRY=1
LAB=${LAB:-$HOME/lab-inkling-cached-turns}
RUN_ID=${RUN_ID:?RUN_ID unset}
SRC=${SRC:?SRC unset}
COMMIT=${COMMIT:?COMMIT unset}
DIGEST=${DIGEST:?DIGEST unset}
HERE=$SRC/job
RES=$LAB/results/$RUN_ID
WORK=$LAB/work-$RUN_ID
STORE=$WORK/store
BUILD=.build-lab
DEVELOPER_DIR=${DEVELOPER_DIR:-$HOME/Applications/Xcode.app/Contents/Developer}
PORT=${PORT:-18541}
FEED_PORT=${FEED_PORT:-18542}
MIN_FREE_GB=${MIN_FREE_GB:-60}
MIN_FREE_MEM_GB=${MIN_FREE_MEM_GB:-48}
STALL_S=${STALL_S:-1800}
TURNS=${TURNS:-4}
MAX_TOKENS=${MAX_TOKENS:-128}
ROWS=${ROWS:-1 2}
TTFT_CONVS=${TTFT_CONVS:-5}
MTP_CONVS=${MTP_CONVS:-3}
INK_KEY=thinkingmachines/inkling-2-mini
INK_REV=3eea042751cd296b7266628a8342c1749242e1fe
INK_SHA=75509c7fcd864d109d542676ed14763a2c5c570c731f3c1d1180d0207b6b9b34
INK_SRC=${INK_SRC:-$HOME/lab-2467/models/Inkling-2-Mini-oQ4e-mtp@3eea0427}
INK_REL=mlx-community--Inkling-2-Mini-oQ4e-mtp/$INK_REV/$INK_SHA
TEST_FILTER='PagedKVInkling2Tests|PagedKVRuntimeMixedCacheTests|NativeMTPSelectorTests|ContinuousBatchSchedulerTests|PagedKVRuntimeBridgeTests|ServingKnobsConfigTests|ConversationCacheTests/testCachedTurnsProbe'
PY=/usr/bin/python3
PY12=${PY12:-/opt/homebrew/bin/python3.12}
FAILED=0 SERVE_PID="" FEED_PID="" AC26_OK=0
log() { echo "$(date '+%H:%M:%S') $*"; }
blocker() { log "BLOCKER: $*"; FAILED=1; }
die() { log "BLOCKER: $1"; log "ICT_SUMMARY JOB failed_steps=1 stopped=\"$1\""; log "JOB_FAIL rc=${2:-1}"; exit "${2:-1}"; }
listening() { lsof -nP -iTCP:"$1" -sTCP:LISTEN -t >/dev/null 2>&1; }
free_gb() { df -g "$HOME" | awk 'NR==2 {print $4}'; }
mem_gb() { vm_stat | awk '/page size of/ {ps=$8} /Pages free/ {f=$3} /Pages inactive/ {i=$3} END {printf "%d", (f+i)*ps/1073741824}'; }
xc() { env DEVELOPER_DIR="$DEVELOPER_DIR" "$@"; }

for n in PORT FEED_PORT MIN_FREE_GB MIN_FREE_MEM_GB STALL_S TURNS MAX_TOKENS TTFT_CONVS MTP_CONVS; do
  case "${!n}" in ''|*[!0-9]*) die "$n must be a positive integer, got '${!n}'" 64 ;; esac
done
for r in $ROWS; do case "$r" in 1|2) ;; *) die "ROWS takes 1 and/or 2, got '$r'" 64 ;; esac; done
for p in "$PORT" "$FEED_PORT"; do [ "$p" != 8080 ] && [ "$p" != 8000 ] || die "ports must avoid 8080/8000" 64; done

stop_pid() {
  [ -n "$1" ] || return 0
  if kill -0 "$1" 2>/dev/null; then
    kill -TERM "$1" 2>/dev/null
    for _ in $(seq 1 60); do kill -0 "$1" 2>/dev/null || break; sleep 0.5; done
    kill -KILL "$1" 2>/dev/null
  fi
  wait "$1" 2>/dev/null
}
cleanup() { stop_pid "$SERVE_PID"; SERVE_PID=""; stop_pid "$FEED_PID"; FEED_PID=""; chmod -R u+w "${WORK:?}" 2>/dev/null; rm -rf -- "${WORK:?}"; }
trap cleanup EXIT
mkdir -p "$RES" "$WORK"
log "JOB_START run=$RUN_ID commit=$COMMIT digest=$DIGEST port=$PORT rows=\"$ROWS\" turns=$TURNS max_tokens=$MAX_TOKENS"

# 1. Preflight.
listening 8080 && die "a server listens on :8080; live is not paused" 3
listening 8000 && die "a server listens on :8000" 3
for p in "$PORT" "$FEED_PORT"; do listening "$p" && die "port $p is busy" 3; done
launchctl print "gui/$(id -u)/live.malibu.provider" >/dev/null 2>&1 && die "live.malibu.provider is loaded" 3
pgrep -f "[m]acprovider-cli serve" >/dev/null 2>&1 && die "a macprovider-cli serve process runs" 3
fg=$(free_gb); fm=$(mem_gb)
[ "${fg:-0}" -ge "$MIN_FREE_GB" ] || die "only ${fg:-?} GB disk free; need $MIN_FREE_GB" 13
[ "${fm:-0}" -ge "$MIN_FREE_MEM_GB" ] || die "only ${fm:-?} GB free+inactive memory; need $MIN_FREE_MEM_GB" 13
log "DISK free_gb=$fg mem_free_inactive_gb=$fm ram_bytes=$(sysctl -n hw.memsize)"
[ -d "$DEVELOPER_DIR" ] || die "no full Xcode at $DEVELOPER_DIR" 12
[ -x "$PY12" ] || die "no Python 3.12 at $PY12" 12
[ -x /opt/homebrew/opt/openssl@3/bin/openssl ] || die "no OpenSSL 3 (Ed25519 lab key)" 12
for f in "$SRC/phase3-binary/Package.swift" "$SRC/phase3-binary/scripts/build-mlx-metallib.sh" \
         "$SRC/scripts/lab/parity-grid/route_status.py" "$SRC/scripts/lab/2465/snapshot_id.py" \
         "$SRC/scripts/native_mtp_rehearsal_release.py" "$SRC/phase3-binary/catalog/autotune/trusted-keys.json" \
         "$HERE/ac26probe.py" "$HERE/ictprobe.py" "$HERE/feeds2531.py" "$INK_SRC/config.json" "$INK_SRC/mtp.safetensors"; do
  [ -f "$f" ] || die "input missing: $f" 11
done
[ "$(git -C "$SRC" rev-parse HEAD 2>/dev/null)" = "$COMMIT" ] || die "the shipped tree's HEAD is not $COMMIT" 11
git -C "$SRC" diff --quiet HEAD -- phase3-binary scripts specs || die "the shipped tree differs from $COMMIT" 11
grep -q "$DIGEST" "$SRC/phase3-binary/Sources/macprovider-cli/DecodePathIdentity.generated.swift" || die "DecodePathIdentity is not $DIGEST" 11

# 2. Build.
BIN=$SRC/phase3-binary/$BUILD/release
log "BUILD_START release lab-harness"
(cd "$SRC/phase3-binary" && xc nice -n 10 swift build -c release --product macprovider-cli --build-path "$BUILD" -Xswiftc -DMACPROVIDER_LAB_HARNESS) \
  > "$RES/build.log" 2>&1 || die "release build failed: $(grep -m5 'error:' "$RES/build.log" | tr '\n' ' ' | cut -c1-500)" 14
grep -aq "macprovider.decode-path-digest.v1:$DIGEST" "$BIN/macprovider-cli" || die "binary does not carry digest $DIGEST" 14
mkdir -p "$RES/metallib"
MLX_SWIFT_CHECKOUT="$SRC/phase3-binary/$BUILD/checkouts/mlx-swift" xc bash "$SRC/phase3-binary/scripts/build-mlx-metallib.sh" "$RES/metallib" \
  > "$RES/metallib.log" 2>&1 || die "metallib build failed: $(tail -n 3 "$RES/metallib.log" | tr '\n' ' ' | cut -c1-300)" 14
cp "$RES/metallib/mlx.metallib" "$BIN/mlx.metallib" || die "metallib copy failed" 14
METALLIB_SHA=$(shasum -a 256 "$BIN/mlx.metallib" | cut -d' ' -f1)
CLI_SHA=$(shasum -a 256 "$BIN/macprovider-cli" | cut -d' ' -f1)
CDHASH=$(codesign -dvvv "$BIN/macprovider-cli" 2>&1 | sed -n 's/^CDHash=//p' | head -n 1 | tr 'A-F' 'a-f')
VER=$("$BIN/macprovider-cli" --version 2>&1 | head -n 1)
log "BUILD_DONE version=\"$VER\" sha256=${CLI_SHA:0:16} cdhash=$CDHASH metallib=${METALLIB_SHA:0:16} free_gb=$(free_gb)"

# 3. Store, identity, lab release.
mkdir -p "$STORE/$(dirname "$INK_REL")" || die "store setup failed" 11
/bin/cp -c -R -L "$INK_SRC" "$STORE/$INK_REL" || die "store clone failed" 11
INK=${STORE:?}/${INK_REL:?}
rm -rf -- "${INK:?}/.cache" "${INK:?}"/.complete-*
mkdir -p "$WORK/identity/home" "$WORK/identity/tmp"
( cd "$BIN" && env CFFIXED_USER_HOME="$WORK/identity/home" TMPDIR="$WORK/identity/tmp/" MACPROVIDER_AUTO_UPDATE_ENABLED=false \
    ./macprovider-cli models native-mtp-identity --model-dir "$INK" --json ) > "$RES/identity.json" 2> "$RES/identity.err" \
  || die "native-mtp-identity failed: $(tail -n 3 "$RES/identity.err" | tr '\n' ' ' | cut -c1-300)" 15
TUPLE=$($PY -I - "$RES/identity.json" "$INK_SHA" "$DIGEST" "$METALLIB_SHA" "$INK_KEY" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); sha, digest, metallib, key = sys.argv[2:6]
bad = [f"{k}={d.get(k)}" for k, v in (("artifact_hash", sha), ("decode_path_digest", digest), ("metallib_sha256", metallib)) if d.get(k) != v]
if bad: sys.exit("identity mismatch: " + "; ".join(bad))
tup = {"cache_class": "mixed", "cached_turns_accepted": True, "chat_template_sha256": d["chat_template_sha256"],
       "hardware_class": d["cb_hardware_class"], "kernel_identifier": d["cb_kernel_identifier"], "kv_dtype": "fp16",
       "metallib_sha256": metallib, "model_id": key, "model_sha256": sha, "requires_moe": True,
       "tokenizer_sha256": d["cb_tokenizer_sha256"]}
print(json.dumps(tup, sort_keys=True))
PY
) || die "$TUPLE" 15
log "IDENTITY artifact=${INK_SHA:0:16} digest=${DIGEST:0:16} metallib=${METALLIB_SHA:0:16} tuple_hw=$(printf '%s' "$TUPLE" | $PY -I -c 'import json,sys; print(json.load(sys.stdin)["hardware_class"])')"
CB_YAML="continuous_batching: on
continuous_batching_cached_turns: true
continuous_batching_accepted_tuples: [$TUPLE]"

REL=$WORK/release FEEDS="" CATALOG_YAML="" KEY_ID="" PUB=""
$PY -I -c 'import json,sys; json.dump({"source_commit": sys.argv[1], "binary_sha256": sys.argv[2], "live_executable_cdhash": sys.argv[3], "provider_cli_version": sys.argv[4]}, open(sys.argv[5], "w"), indent=2, sort_keys=True)' \
  "$COMMIT" "$CLI_SHA" "$CDHASH" "$(sed -nE 's/.*static let binaryVersion = "([^"]+)".*/\1/p' "$SRC/phase3-binary/Sources/macprovider-cli/CoordinatorClient.swift" | head -n 1)" "$RES/facts.json"
if ( cd "$SRC" && env -u PYTHONPATH PYTHONDONTWRITEBYTECODE=1 OPENSSL_BIN=/opt/homebrew/opt/openssl@3/bin/openssl \
      "$PY12" -m scripts.native_mtp_rehearsal_release --profile inkling2 --mode rehearsal \
      --facts "$RES/facts.json" --identity-json "$RES/identity.json" --work "$REL" \
      --decode-path-digest "$DIGEST" --cb-max-served-slots 2 --cb-rollout on ) > "$RES/lab-release.out" 2> "$RES/lab-release.err"; then
  out=$($PY -I - "$REL" "$SRC/phase3-binary/catalog/autotune/trusted-keys.json" "$INK_KEY" "$INK_SHA" "$DIGEST" <<'PY'
import hashlib, json, os, sys
root, trusted, key, sha, digest = sys.argv[1:6]
meta = json.load(open(os.path.join(root, "rehearsal-release.json")))
feeds = os.path.join(root, "catalog")
live = json.load(open(trusted))["keys"]
if meta["key_id"] in live or meta["public_key_base64"] in {k.get("public_key_base64") for k in live.values()}:
    sys.exit(f"lab release key {meta['key_id']} is a live trusted key")
if [n for n in os.listdir(feeds) if n.endswith(".pem") or "seed" in n]:
    sys.exit("private key material in the served catalog dir")
entries = [e for e in json.load(open(os.path.join(feeds, "native-mtp-admission.json")))["entries"]
           if e.get("model_key") == key and e.get("mtp_family_adapter") == "inkling2_dspark_v1"]
if len(entries) != 1 or entries[0].get("decode_path_digest") != digest or entries[0].get("artifact_hash") != sha:
    sys.exit(f"admission entries for {key} do not name digest {digest} and {sha}: {len(entries)}")
raw = open(os.path.join(feeds, "autotune-candidates.json"), "rb").read()
doc = json.loads(raw); row = doc["rows"][key]; q = json.dumps
yaml = "\n".join([f"model_catalog_key: {q(key)}", f"model_catalog_model_id: {q(row['model_id'])}",
                  f"model_catalog_revision: {q(row['model_revision'])}", f"model_catalog_sha256: {q(sha)}",
                  f"model_catalog_version: {q(doc['version'])}", f"model_catalog_hash: {q(hashlib.sha256(raw).hexdigest())}"]
                 + (["donor_mode: true"] if row.get("status") == "listed" else []))
print(json.dumps({"feeds": feeds, "key_id": meta["key_id"], "pub": meta["public_key_base64"], "yaml": yaml}))
PY
) || { blocker "lab release: $out"; out=""; }
  if [ -n "$out" ]; then
    jf() { printf '%s' "$out" | $PY -I -c 'import json,sys; print(json.load(sys.stdin)[sys.argv[1]])' "$1"; }
    FEEDS=$(jf feeds) KEY_ID=$(jf key_id) PUB=$(jf pub) CATALOG_YAML=$(jf yaml)
    cp -R "$REL/revocations" "$FEEDS/revocations" || blocker "revocation slots copy failed"
    mkdir -p "$RES/lab-release" && cp "$REL/rehearsal-release.json" "$RES/lab-release/" \
      && rsync -a --include='*/' --include='*.json' --include='*.sig' --exclude='*' "$FEEDS/" "$RES/lab-release/catalog/"
    $PY -I "$HERE/feeds2531.py" "$FEEDS" "$FEED_PORT" > "$RES/feeds.log" 2>&1 &
    FEED_PID=$!
    for _ in $(seq 1 40); do listening "$FEED_PORT" && break; sleep 0.25; done
    listening "$FEED_PORT" || { blocker "loopback feed did not start"; FEEDS=""; }
    [ -n "$FEEDS" ] && log "LAB_RELEASE key_id=$KEY_ID (throwaway) feed=127.0.0.1:$FEED_PORT"
  fi
else
  blocker "lab release failed: $(grep -v '^ ' "$RES/lab-release.err" | tail -n 3 | tr '\n' ' ' | cut -c1-400)"
fi

# Serves.
start_serve() {  # start_serve TAG NATIVE(auto|off)
  local tag=$1 native=$2 d=$WORK/$1
  mkdir -p "$d/home" "$d/tmp" "$RES/$tag"
  {
    printf 'model: "%s"\nmodel_artifact_path: "%s"\nmodel_artifact_sha256: %s\n' "$INK_KEY" "$INK" "$INK_SHA"
    printf 'port: %s\nctl_socket_path: "%s/tmp/ctl.sock"\ncredential_store: protected_file\nnative_mtp_mode: %s\n' "$PORT" "$d" "$native"
    [ "$native" = off ] && printf 'small_m_route: row_invariant\n'
    printf '%s\n' "$CB_YAML"
    [ "$native" = auto ] && printf '%s\n' "$CATALOG_YAML"
  } > "$d/config.yaml"
  cp "$d/config.yaml" "$RES/$tag/config.yaml"
  : > "$RES/$tag/tokens.jsonl"; chmod 600 "$RES/$tag/tokens.jsonl"
  local feedenv=()
  [ -n "$FEEDS" ] && feedenv=(MACPROVIDER_LAB_STATIC_FEED_ORIGIN="http://127.0.0.1:$FEED_PORT" MACPROVIDER_LAB_STATIC_FEED_KEY_ID="$KEY_ID"
    MACPROVIDER_LAB_STATIC_FEED_PUBLIC_KEY="$PUB" MACPROVIDER_LAB_NATIVE_MTP_SOURCE_COMMIT="$COMMIT")
  ( cd "$BIN" && exec env CFFIXED_USER_HOME="$d/home" TMPDIR="$d/tmp/" MACPROVIDER_LIFECYCLE_ROOT="$d/home/lifecycle" \
      MACPROVIDER_CTL_SOCKET_PATH="$d/tmp/ctl.sock" MACPROVIDER_SWITCH_STATE_PATH="$d/tmp/last-switch.ts" \
      MACPROVIDER_WATCHDOG_STATE_DIR="$d/home/watchdog" MACPROVIDER_AUTO_UPDATE_ENABLED=false \
      MACPROVIDER_MODEL_ARTIFACT_ROOT="$STORE" MACPROVIDER_LAB_TOKEN_CAPTURE="$RES/$tag/tokens.jsonl" \
      ${feedenv[@]+"${feedenv[@]}"} \
      ./macprovider-cli serve --config "$d/config.yaml" --no-join > "$RES/$tag/serve.out" 2> "$RES/$tag/serve.err" < /dev/null ) &
  SERVE_PID=$!
  log "SERVE_START $tag native=$native pid=$SERVE_PID feeds=${FEEDS:+lab}"
}
status() { curl -s --max-time 5 "http://127.0.0.1:$PORT/v1/status"; }
wait_for() {  # wait_for TAG REGEX -> the pattern is logged and the model is loaded
  local tag=$1 rx=$2 last="" since cur now
  since=$(date +%s)
  while :; do
    kill -0 "$SERVE_PID" 2>/dev/null || { blocker "$tag serve exited: $(tail -n 3 "$RES/$tag/serve.err" | tr '\n' ' ' | cut -c1-400)"; return 1; }
    grep -Eq "$rx" "$RES/$tag/serve.err" 2>/dev/null && \
      status | $PY -I -c 'import json,sys; sys.exit(0 if json.load(sys.stdin).get("model_loaded") is True else 1)' 2>/dev/null && return 0
    cur=$(stat -f '%m %z' "$RES/$tag/serve.err" 2>/dev/null); now=$(date +%s)
    [ "$cur" != "$last" ] && { last=$cur; since=$now; }
    [ $((now - since)) -lt "$STALL_S" ] || { blocker "$tag: no '$rx' and the serve log stalled ${STALL_S}s: $(grep -E 'event=(cb_self_check|native_mtp_self_check)' "$RES/$tag/serve.err" | tail -n 3 | tr '\n' ' ' | cut -c1-400)"; return 1; }
    sleep 5
  done
}
end_serve() {
  status > "$RES/$1/status-end.json" 2>/dev/null
  stop_pid "$SERVE_PID"; SERVE_PID=""
  for _ in $(seq 1 60); do listening "$PORT" || break; sleep 1; done
  log "SERVE_END $1 free_gb=$(free_gb) mem_gb=$(mem_gb)"
}
cb_events() {  # cb_events TAG
  grep -E 'event=(cb_self_check|continuous_batching_policy|served_slots|native_mtp_self_check)|action=hit .*recurrent_checkpoint|continuous_batching_admission_failed|retained_hybrid_cache_unavailable' \
    "$RES/$1/serve.err" | cut -c1-280 | tail -n 14 | sed "s/^/CB_EVENT $1 /"
}

# 4. Ordinary serve: AC-26 + TTFT + ordinary reference.
start_serve ord off
if wait_for ord 'event=cb_self_check action=cached_turns_(decided|deferred)'; then
  sleep 10
  status > "$RES/ord/status-start.json"
  probe_line=$(grep 'event=cb_self_check action=cached_turns_probe result=' "$RES/ord/serve.err" | tail -n 1)
  decided=$(grep -E 'event=cb_self_check action=cached_turns_(decided|deferred)' "$RES/ord/serve.err" | tail -n 1)
  hit=$(grep -E 'event=conv_cache action=hit .*recurrent_checkpoint=' "$RES/ord/serve.err" | head -n 1)
  log "SELF_CHECK probe=\"$probe_line\""
  log "SELF_CHECK decided=\"$decided\""
  log "SELF_CHECK hit=\"$(printf '%s' "$hit" | grep -oE 'cached_prompt_tokens=[0-9]+ prompt_tokens=[0-9]+ lcp=[0-9]+ trim_by=[0-9]+ recurrent_checkpoint=[0-9]+')\""
  cb_events ord
  case "$probe_line" in *result=passed*) ;; *) blocker "the FR-CB10 self-check AC-26 probe did not pass: $probe_line" ;; esac
  case "$decided" in *cached_turns_decided\ result=passed*) ;; *) blocker "cached_turns not decided passed: $decided" ;; esac
  [ -n "$hit" ] || blocker "no conv_cache hit with recurrent_checkpoint in the self-check"
  grep -q 'continuous_batching_admission_failed' "$RES/ord/serve.err" && blocker "continuous_batching_admission_failed in the ord serve log"
  CBV=$($PY -I -c 'import json,sys; s=json.load(open(sys.argv[1])); cb=s.get("continuous_batching") or {}; print("active=%s mode=%s slots=%s self_check=%s" % (cb.get("active"), cb.get("mode"), (s.get("capacity") or {}).get("max_concurrency"), (cb.get("self_check") or {}).get("decision")))' "$RES/ord/status-start.json" 2>&1)
  log "CB_STATUS ord $CBV"
  case "$CBV" in "active=True "*) ;; *) blocker "CB is not active after the self-check: $CBV" ;; esac

  offset=$(wc -c < "$RES/ord/serve.err" | tr -d ' ')
  runs=()
  for r in $ROWS; do
    log "LEG_START rows=$r turns=$TURNS"
    $PY -I "$HERE/ac26probe.py" run --port "$PORT" --model "$INK_KEY" --rows "$r" --turns "$TURNS" \
      --max-tokens "$MAX_TOKENS" --cold-split inkling --run-id "ac26-$RUN_ID" --out "$RES/leg-rows$r.json" 2> "$RES/leg-rows$r.err" \
      || blocker "rows $r client failed: $(tail -n 2 "$RES/leg-rows$r.err" | tr '\n' ' ' | cut -c1-300)"
    [ -f "$RES/leg-rows$r.json" ] && runs+=(--run "$RES/leg-rows$r.json")
  done
  tail -c +"$((offset + 1))" "$RES/ord/serve.err" > "$RES/serve-legs.err"
  if [ "${#runs[@]}" -gt 0 ]; then
    $PY -I "$HERE/ac26probe.py" check "${runs[@]}" --serve-err "$RES/serve-legs.err" --retained --out "$RES/check.json" \
      > "$RES/check.log" 2>&1 && AC26_OK=1 || FAILED=1
    cat "$RES/check.log"
  else
    blocker "no leg produced results"
  fi

  log "TTFT_START convs=$TTFT_CONVS"
  $PY -I "$HERE/ictprobe.py" ttft --port "$PORT" --model "$INK_KEY" --run-id "ttft-$RUN_ID" --convs "$TTFT_CONVS" \
    --max-tokens "$MAX_TOKENS" --cold-split inkling --out "$RES/ttft.json" 2> "$RES/ttft.err" || blocker "ttft client failed: $(tail -n 2 "$RES/ttft.err" | tr '\n' ' ')"
  $PY -I "$HERE/ictprobe.py" check-ttft --run "$RES/ttft.json" --capture "$RES/ord/tokens.jsonl" --out "$RES/ttft-check.json" \
    || blocker "turn-2 cached vs cold check failed"

  log "CONV_START ord convs=$MTP_CONVS"
  $PY -I "$HERE/ictprobe.py" conv --port "$PORT" --model "$INK_KEY" --run-id "mtp-$RUN_ID" --tag ord --convs "$MTP_CONVS" \
    --out "$RES/conv-ord.json" 2> "$RES/conv-ord.err" || blocker "ord conv client failed: $(tail -n 2 "$RES/conv-ord.err" | tr '\n' ' ')"
fi
end_serve ord

# 5. Native serve.
if [ -z "$FEEDS" ]; then
  blocker "no lab release: the native-MTP serve is skipped"
else
  start_serve nat auto
  if wait_for nat 'event=native_mtp_self_check (route=serial )?result=|native_mtp no-join: .*serving with native MTP off'; then
    log "NATIVE_SELF_CHECK $(grep -E 'event=native_mtp_self_check|native_mtp no-join:' "$RES/nat/serve.err" | tail -n 1 | cut -c1-260)"
    $PY -I "$SRC/scripts/lab/parity-grid/route_status.py" gate --port "$PORT" --serve-err "$RES/nat/serve.err" --pid "$SERVE_PID" \
      --stall-s 1200 --poll-s 10 > "$RES/nat/cb-gate.log" 2>&1 || blocker "nat CB self-check gate failed: $(tail -n 2 "$RES/nat/cb-gate.log" | tr '\n' ' ' | cut -c1-300)"
    wait_for nat 'event=cb_self_check action=cached_turns_(decided|deferred)' || true
    status > "$RES/nat/status-start.json"
    log "CB_STATUS nat $($PY -I -c 'import json,sys; s=json.load(open(sys.argv[1])); cb=s.get("continuous_batching") or {}; nm=s.get("native_mtp") or {}; print("active=%s slots=%s native_mtp.enabled=%s" % (cb.get("active"), (s.get("capacity") or {}).get("max_concurrency"), nm.get("enabled")))' "$RES/nat/status-start.json" 2>&1)"
    cb_events nat
    log "CONV_START nat convs=$MTP_CONVS"
    $PY -I "$HERE/ictprobe.py" conv --port "$PORT" --model "$INK_KEY" --run-id "mtp-$RUN_ID" --tag nat --convs "$MTP_CONVS" \
      --out "$RES/conv-nat.json" 2> "$RES/conv-nat.err" || blocker "nat conv client failed: $(tail -n 2 "$RES/conv-nat.err" | tr '\n' ' ')"
    grep -q 'continuous_batching_admission_failed' "$RES/nat/serve.err" && blocker "continuous_batching_admission_failed in the nat serve log"
    grep -E 'rt_native|native_mtp_lease|reason=conversation' "$RES/nat/serve.err" | cut -c1-200 | tail -n 12 | sed 's/^/NAT_TRACE /'
    if [ -f "$RES/conv-ord.json" ] && [ -f "$RES/conv-nat.json" ]; then
      $PY -I "$HERE/ictprobe.py" check-mtp --ord "$RES/conv-ord.json" --ord-capture "$RES/ord/tokens.jsonl" \
        --nat "$RES/conv-nat.json" --nat-capture "$RES/nat/tokens.jsonl" --out "$RES/mtp-check.json" \
        || blocker "keyed native-MTP parity check failed"
    fi
  fi
  end_serve nat
fi
stop_pid "$FEED_PID"; FEED_PID=""

# 6. Unit tests (debug test build of this tree) and the touched Python tests.
log "UNIT_BUILD_START"
(cd "$SRC/phase3-binary" && xc nice -n 10 swift build --build-tests --build-path .build-test) > "$RES/unit-build.log" 2>&1
if [ $? != 0 ]; then
  blocker "unit test build failed: $(grep -m5 'error:' "$RES/unit-build.log" | tr '\n' ' ' | cut -c1-500)"
else
  cp "$BIN/mlx.metallib" "$SRC/phase3-binary/.build-test/debug/mlx.metallib" 2>/dev/null
  for b in "$SRC/phase3-binary/.build-test/debug/"*PackageTests.xctest; do [ -d "$b" ] && cp "$BIN/mlx.metallib" "$b/Contents/MacOS/mlx.metallib"; done
  [ -e "$SRC/phase3-binary/.build" ] || ln -s .build-test "$SRC/phase3-binary/.build"
  log "UNIT_TESTS_START filter=$TEST_FILTER"
  (cd "$SRC/phase3-binary" && xc swift test --skip-build --build-path .build-test --filter "$TEST_FILTER") > "$RES/unit-tests.log" 2>&1
  rc=$?
  p=$(grep -cE "Test Case '-\[[^ ]* test[A-Za-z0-9_]+\]' passed" "$RES/unit-tests.log")
  f=$(grep -cE "Test Case '-\[[^ ]* test[A-Za-z0-9_]+\]' failed" "$RES/unit-tests.log")
  s=$(grep -cE "Test Case '-\[[^ ]* test[A-Za-z0-9_]+\]' skipped" "$RES/unit-tests.log")
  new=$(grep -cE "PagedKVInkling2Tests (testInklingVisitCachesAreRecurrentForContinuousBatchingCachedTurns|testInklingRealCacheListClassifiesAsMixedAttachesPagedKVAndEnablesCB)\]' passed" "$RES/unit-tests.log")
  grep -E "error: |' failed" "$RES/unit-tests.log" | head -n 30 | cut -c1-300 | sed 's/^/UNIT_CASE /'
  log "ICT_SUMMARY UNIT $([ "$rc" = 0 ] && [ "$f" = 0 ] && [ "$new" = 2 ] && echo PASS || echo FAIL) rc=$rc passed=$p failed=$f skipped=$s new_tests_passed=$new/2"
  [ "$rc" = 0 ] && [ "$f" = 0 ] && [ "$new" = 2 ] || blocker "unit tests failed ($RES/unit-tests.log)"
fi
(cd "$SRC" && PYTHONDONTWRITEBYTECODE=1 "$PY12" -m unittest scripts.tests.test_decode_path_digest scripts.tests.test_dsv4_cb_dspark_harness) \
  > "$RES/py-tests.log" 2>&1 && log "ICT_SUMMARY PYTESTS PASS $(tail -n 3 "$RES/py-tests.log" | tr '\n' ' ')" \
  || blocker "python tests failed: $(tail -n 5 "$RES/py-tests.log" | tr '\n' ' ' | cut -c1-300)"

# 7. The bound record.
EVID=inkling2-cached-turns-ac26-${COMMIT:0:12}-${RUN_ID%%T*}
$PY -I - "$RES" "$EVID" "$FAILED" "$AC26_OK" "$CLI_SHA" "$CDHASH" "$VER" "$COMMIT" "$DIGEST" "$TUPLE" <<'PY' || blocker "ac26-proof.json write failed"
import hashlib, json, os, sys
res, evid, failed, ac26_ok, cli_sha, cdhash, ver, commit, digest, tup = sys.argv[1:11]
def load(name):
    p = os.path.join(res, name)
    return json.load(open(p)) if os.path.exists(p) else {}
check = load("check.json")
probe = next((l.strip() for l in open(os.path.join(res, "ord", "serve.err"), errors="replace") if "action=cached_turns_probe result=" in l), "")
decided = next((l.strip() for l in open(os.path.join(res, "ord", "serve.err"), errors="replace") if "action=cached_turns_decided" in l), "")
passed = (failed == "0" and ac26_ok == "1" and check.get("passed") is True and "result=passed" in probe
          and "cached_turns_decided result=passed" in decided)
files = []
for root, _, names in os.walk(res):
    for n in names:
        rel = os.path.relpath(os.path.join(root, n), res)
        if n.endswith((".json", ".log", ".yaml", ".jsonl")) and not rel.startswith(("lab-release", "metallib")) and "build" not in n:
            files.append(rel)
doc = {
    "schema": "macprovider.cb-ac26-proof.v1",
    "spec": "SPEC-038 AC-26 leg (a)",
    "evidence_id": evid if passed else None,
    "passed": passed,
    "binary": {"kind": "lab release build (swift build -c release, lab harness)", "source_commit": commit,
               "decode_path_digest": digest, "version": ver, "sha256": cli_sha, "cdhash": cdhash},
    "accepted_tuple": json.loads(tup),
    "self_check_probe": probe, "self_check_decided": decided,
    "checks": check.get("checks"), "failed_checks": check.get("failed_checks"), "notes": check.get("notes"),
    "ttft": load("ttft-check.json"), "native_mtp_keyed": load("mtp-check.json"),
    "files_sha256": {f: hashlib.sha256(open(os.path.join(res, f), "rb").read()).hexdigest() for f in sorted(files)},
    "not_covered": ["leg (b) native-MTP rows resumed from a snapshot", "leg (c) receipt and settlement (relay path)"],
}
json.dump(doc, open(os.path.join(res, "ac26-proof.json"), "w"), indent=1, sort_keys=True)
print(f"AC26_PROOF passed={passed} evidence_id={doc['evidence_id']} sha256={hashlib.sha256(open(os.path.join(res, 'ac26-proof.json'), 'rb').read()).hexdigest()}")
PY
log "ICT_SUMMARY JOB failed_steps=$FAILED commit=$COMMIT digest=${DIGEST:0:16}"
grep -q '"passed": true' "$RES/ac26-proof.json" 2>/dev/null && log "AC26_EVIDENCE_ID $EVID"
if [ "$FAILED" = 0 ]; then log "JOB_PASS"; else log "JOB_FAIL rc=1"; exit 1; fi
