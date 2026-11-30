#!/bin/bash
# #2533 Inkling 2 Mini batch-16 continuous-batching decode: the goal measurement (AGENTS rule 12).
# Run ON THE STUDIO by studio-2533.sh (detached, own process group) inside a window whose owner
# already paused live. This job never pauses, restores or restarts anything and refuses to start
# while a server still runs.
#
# Steps (STEPS, default "provider tput parity vlm fork compare"):
#   provider  phase3-binary lab-harness release build (-DMACPROVIDER_LAB_HARNESS) at the shipped
#             commit, against its own Package.resolved fork pin; the metallib beside it;
#   tput      msb-throughput --engine scheduler --scenario throughput, 1024-token prompts, 256 timed
#             decode tokens, 3 runs, at --rows 1, 4, 8 and 16: aggregate decode tok/s (the goal
#             metric) and the same build's production serial row;
#   parity    msb-throughput --scenario parity --rows 16 on prompts.json (16 seeded 1024-token
#             prompts), 256 greedy tokens: every row's batched, standalone and serial tokens;
#   vlm       mlx-vlm (f1618d6d, mlx 0.32.4: the #2467 reference venv, reused when its marker
#             matches) batched greedy decode on the same oQ4e tensors and prompts.json at rows 1, 4,
#             8, 16, plus the 16 prompts one row at a time (mlxvlm_batch_ref.py);
#   fork      the fork at FORK_REF, release test build, Inkling2BatchDecodeBenchTests at rows 1, 4,
#             8, 16 (compiled and plain paths): per-step host-build vs eval-wait (CPU/GPU split),
#             per-phase split (router, experts, attention, ...), batched-vs-alone token parity;
#   compare   compare.py: one T2533_CELL line per row count and T2533_SUMMARY.
# Model: mlx-community/Inkling-2-Mini-oQ4e-mtp @ 3eea0427 (MODEL). Every failure prints `BLOCKER:`;
# the last line is T2533 rc=<n> PASS|FAIL.
set -u
export PATH=/usr/sbin:/opt/homebrew/bin:/usr/bin:/bin
export DEVELOPER_DIR=${DEVELOPER_DIR:-$HOME/Applications/Xcode.app/Contents/Developer}
RUN_ID=${RUN_ID:?RUN_ID unset}
SRC=${SRC:?SRC unset}
COMMIT=${COMMIT:?COMMIT unset}
FORK_REF=${FORK_REF:?FORK_REF unset}
STEPS=${STEPS:-provider tput parity vlm fork compare}
ROWS=${ROWS:-1 4 8 16}
L=$HOME/lab-2533
PKG=$SRC/phase3-binary
HERE=$SRC/scripts/lab/2533
OUT=$L/results/$RUN_ID
MODEL=${MODEL:-$HOME/lab-2467/models/Inkling-2-Mini-oQ4e-mtp@3eea0427}
BUILD=.build-lab-2533
BIN=${BIN:-$PKG/$BUILD/release}
PY312=/opt/homebrew/opt/python@3.12/bin/python3.12
VLM_REV=f1618d6d52be4ef25d3fe65270f7528a59c55df3
VENV=${VENV:-$HOME/lab-2467/venv-vlm-${VLM_REV:0:7}}
[ "$(cat "$VENV/.ok" 2>/dev/null)" = "$VLM_REV mlx==0.32.4" ] || VENV=$L/venv-vlm-${VLM_REV:0:7}
R=$L/src/mlx-swift-lm
RB=$R/.build-tests-release
MIN_FREE_GB=${MIN_FREE_GB:-40}
FAILED=0
mkdir -p "$OUT" "$L/src"
say() { echo "$(date '+%H:%M:%S') $*"; }
done_rc() { say "T2533 rc=$1 $([ "$1" = 0 ] && echo PASS || echo FAIL)"; exit "$1"; }
die() { say "BLOCKER: $1"; done_rc "${2:-90}"; }
blocker() { say "BLOCKER: $*"; FAILED=1; }
has() { case " $STEPS " in *" $1 "*) return 0 ;; esac; return 1; }
listening() { lsof -nP -iTCP:"$1" -sTCP:LISTEN -t >/dev/null 2>&1; }

listening 8080 && die "a server listens on :8080; the Studio is not paused" 3
launchctl print "gui/$(id -u)/live.malibu.provider" >/dev/null 2>&1 && die "live.malibu.provider is loaded" 3
pgrep -f "[m]acprovider-cli serve" >/dev/null 2>&1 && die "a macprovider-cli serve process runs" 3
free_gb=$(df -g "$HOME" | awk 'NR==2{print $4}')
[ "${free_gb:-0}" -ge "$MIN_FREE_GB" ] || die "only ${free_gb:-?} GB free (need $MIN_FREE_GB)" 13
[ -d "$DEVELOPER_DIR" ] || die "no DEVELOPER_DIR at $DEVELOPER_DIR" 92
[ -f "$MODEL/config.json" ] || die "no model at $MODEL" 11
say "JOB_START run=$RUN_ID commit=$COMMIT fork=$FORK_REF steps=\"$STEPS\" rows=\"$ROWS\" free=${free_gb}GB model=$MODEL swift=$(swift --version 2>&1 | head -1)"
say "HOST $(sysctl -n machdep.cpu.brand_string) mem=$(($(sysctl -n hw.memsize) / 1073741824))GB os=$(sw_vers -productVersion)"

# The 16 prompts every engine decodes: seeded ordinary-text ids, 1024 tokens each.
/usr/bin/python3 -I - "$OUT/prompts.json" <<'PY'
import json, random, sys
rng = random.Random(2533)
json.dump({"prompts": [{"name": f"r{i}", "ids": [rng.randrange(1000, 60000) for _ in range(1024)]} for i in range(16)]},
          open(sys.argv[1], "w"))
PY

if has provider; then
  say "PROVIDER_RELEASE_BUILD lab harness"
  (cd "$PKG" && nice -n 10 swift build -c release --product macprovider-cli --build-path "$BUILD" -Xswiftc -DMACPROVIDER_LAB_HARNESS) \
    > "$OUT/provider-release-build.log" 2>&1 \
    || { grep -E "error:" "$OUT/provider-release-build.log" | sort -u | head -40; die "release build failed" 14; }
  mkdir -p "$OUT/metallib"
  MLX_SWIFT_CHECKOUT="$PKG/$BUILD/checkouts/mlx-swift" bash "$PKG/scripts/build-mlx-metallib.sh" "$OUT/metallib" \
    > "$OUT/metallib.log" 2>&1 || die "metallib build failed: $(tail -3 "$OUT/metallib.log" | tr '\n' ' ')" 94
  cp "$OUT/metallib/mlx.metallib" "$BIN/mlx.metallib" || die "metallib copy failed" 14
  shasum -a 256 "$BIN/macprovider-cli" "$BIN/mlx.metallib" > "$OUT/identity.sha256"
  grep -A6 '"mlx-swift-lm"\|"mlx-swift"' "$PKG/Package.resolved" | grep -E 'identity|revision|version' > "$OUT/pins.txt"
  say "BUILD_DONE $("$BIN/macprovider-cli" --version 2>&1 | head -1) pins=$(tr -s ' \n' ' ' < "$OUT/pins.txt" | cut -c1-300)"
fi

msb() {  # msb LABEL ARGS...
  local label=$1; shift
  say "CELL_START $label $*"
  (cd "$BIN" && ./macprovider-cli msb-throughput --model "$MODEL" --engine scheduler "$@" --output "$OUT/$label.json") \
    > "$OUT/$label.out" 2> "$OUT/$label.err"
  local rc=$?
  say "CELL_DONE $label rc=$rc $(/usr/bin/python3 -I "$HERE/summarize.py" "$OUT/$label.json" 2>&1 | tr '\n' ' ' | cut -c1-600)"
  [ $rc = 0 ] || blocker "$label rc=$rc: $(tail -n 3 "$OUT/$label.err" | tr '\n' ' ' | cut -c1-400)"
}
if has tput || has parity; then
  [ -x "$BIN/macprovider-cli" ] || die "no lab-harness binary at $BIN (run the provider step)" 14
fi
if has tput; then
  for r in $ROWS; do
    msb "tput-r$r" --scenario throughput --rows "$r" --prompt-tokens 1024 --decode-tokens 256 --runs 3
  done
fi
if has parity; then
  msb parity-r16 --scenario parity --rows 16 --prompt-token-file "$OUT/prompts.json" --parity-tokens 256
fi

if has vlm; then
  if [ "$(cat "$VENV/.ok" 2>/dev/null)" != "$VLM_REV mlx==0.32.4" ]; then
    say "VENV_START $VENV"
    rm -rf "$VENV"
    { "$PY312" -m venv "$VENV" \
      && "$VENV/bin/python" -m pip install -q --upgrade pip \
      && "$VENV/bin/python" -m pip install -q "mlx==0.32.4" "mlx-vlm @ git+https://github.com/Blaizzy/mlx-vlm@$VLM_REV" numpy; } \
      > "$OUT/venv.log" 2>&1 || die "venv setup failed: $(tail -n 3 "$OUT/venv.log" | tr '\n' ' ' | cut -c1-300)" 12
    echo "$VLM_REV mlx==0.32.4" > "$VENV/.ok"
  fi
  "$VENV/bin/python" -I -m pip freeze > "$OUT/pip-freeze.txt" 2>/dev/null
  say "VENV $VENV $(grep -E '^(mlx|mlx-metal|mlx-vlm)[ =@]' "$OUT/pip-freeze.txt" | tr '\n' ' ' | cut -c1-200)"
  # The reference loader (oq_adapter) lives in the fork's tools; the fork step's checkout or a
  # sparse fetch of it.
  if [ ! -d "$R/.git" ]; then
    git clone -q https://github.com/Augustas11/mlx-swift-lm.git "$R" || die "fork clone failed" 93
  fi
  git -C "$R" fetch -q origin "$FORK_REF" 2>/dev/null || git -C "$R" fetch -q origin macprovider/2533-inkling-b16 || die "fork fetch failed" 93
  git -C "$R" checkout -q --detach "$FORK_REF" || die "cannot check out $FORK_REF" 93
  say "CELL_START vlm"
  "$VENV/bin/python" -I "$HERE/mlxvlm_batch_ref.py" --model "$MODEL" --prompts "$OUT/prompts.json" \
    --tools "$R/tools/inkling2_parity" --out "$OUT/vlm.json" --rows "$(echo $ROWS | tr ' ' ',')" \
    --decode-tokens 256 --runs 2 --prefill-step 512 --serial-rows 16 > "$OUT/vlm.out" 2> "$OUT/vlm.err"
  rc=$?
  say "CELL_DONE vlm rc=$rc $(grep -E '^VLM_' "$OUT/vlm.out" | tr '\n' ' ')"
  [ $rc = 0 ] || blocker "vlm rc=$rc: $(tail -n 3 "$OUT/vlm.err" | tr '\n' ' ' | cut -c1-400)"
fi

if has fork; then
  if [ ! -d "$R/.git" ]; then
    git clone -q https://github.com/Augustas11/mlx-swift-lm.git "$R" || die "fork clone failed" 93
  fi
  git -C "$R" fetch -q origin "$FORK_REF" 2>/dev/null || git -C "$R" fetch -q origin macprovider/2533-inkling-b16 || die "fork fetch failed" 93
  git -C "$R" checkout -q --detach "$FORK_REF" || die "cannot check out $FORK_REF" 93
  say "FORK $(git -C "$R" rev-parse --short HEAD): $(git -C "$R" log -1 --format=%s)"
  if [ "$(cat "$RB/.built-commit" 2>/dev/null)" != "$(git -C "$R" rev-parse HEAD)" ]; then
    say "FORK_BUILD release tests"
    (cd "$R" && nice -n 10 swift build -c release -Xswiftc -enable-testing --build-tests --build-system native \
      --scratch-path "$RB" && git rev-parse HEAD > "$RB/.built-commit") > "$OUT/fork-build.log" 2>&1 \
      || { grep -E "error:" "$OUT/fork-build.log" | sort -u | head -40; die "fork build failed" 14; }
  fi
  rbundle=$(ls -d "$RB"/release/*PackageTests.xctest 2>/dev/null | head -n 1)
  [ -n "$rbundle" ] || die "no release test bundle under $RB/release" 14
  ML=$OUT/metallib/mlx.metallib
  [ -f "$ML" ] || ML=$BIN/mlx.metallib
  [ -f "$ML" ] || die "no metallib (run the provider step)" 94
  cp "$ML" "$rbundle/Contents/MacOS/mlx.metallib" && cp "$ML" "$RB/release/mlx.metallib" || die "metallib copy failed" 14
  say "CELL_START fork-bench"
  (cd "$R" && INKLING2_BENCH_MODEL="$MODEL" INKLING2_BATCH_ROWS="$(echo $ROWS | tr ' ' ',')" INKLING2_BATCH_CONTEXT=1024 \
    INKLING2_BENCH_PATHS=compiled,plain INKLING2_BENCH_STEPS=64 INKLING2_BENCH_PROFILE_STEPS=8 \
    INKLING2_BENCH_REPORT="$OUT/fork-bench.json" \
    swift test -c release -Xswiftc -enable-testing --build-system native --skip-build --scratch-path "$RB" \
      --filter Inkling2BatchDecodeBenchTests) > "$OUT/fork-bench.log" 2>&1
  rc=$?
  grep -E "^BATCH_(ROW|PARITY)" "$OUT/fork-bench.log"
  say "CELL_DONE fork-bench rc=$rc"
  [ $rc = 0 ] || blocker "fork bench rc=$rc: $(grep -E 'error:|failed' "$OUT/fork-bench.log" | head -3 | tr '\n' ' ' | cut -c1-400)"
fi

if has compare; then
  /usr/bin/python3 -I "$HERE/compare.py" --out "$OUT" --rows "$(echo $ROWS | tr ' ' ',')" | tee "$OUT/summary.txt"
  [ "${PIPESTATUS[0]}" = 0 ] || blocker "compare reported a failed gate"
fi
[ "$FAILED" = 0 ] && done_rc 0
done_rc 1
