#!/usr/bin/env bash
# Launch and execute the NVIDIA Uncensored GGUF benchmark suite on Google Colab Ultra via google-colab-cli.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$HERE/../../.." && pwd)"

GPU="${GPU:-G4}"
SESSION="${SESSION:-malibu-nvidia-lab}"
BATCH="${BATCH:-1}"
TIER="${TIER:-0}"
MODELS="${MODELS:-}"
RUNS="${RUNS:-3}"
KEEP_SESSION="${KEEP_SESSION:-0}"
OUT_LOCAL="${OUT_LOCAL:-$HERE/out/$SESSION}"
COLAB_AUTH="${COLAB_AUTH:-oauth2}"

usage() {
  cat <<EOF
Usage: $(basename "$0") [options]
  --gpu GPU         Colab GPU: G4 (RTX PRO 6000 96GB), H100, A100, L4, T4 (default: $GPU)
  --session NAME    Colab session name (default: $SESSION)
  --batch N         Candidate batch (1=core parity, 2=extended, 0=all; default: $BATCH)
  --tier GB         VRAM tier filter (0=all, 16, 24, 32, 96; default: $TIER)
  --models IDS      Comma-separated candidate IDs from candidates.json
  --runs N          Timed runs per prompt length (default: $RUNS)
  --auth MODE       oauth2 or adc (default: $COLAB_AUTH)
  --out DIR         Local output directory for downloaded artifacts
  --keep            Keep Colab VM running after completion (default stops VM)
EOF
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --gpu) GPU="$2"; shift 2 ;;
    --session) SESSION="$2"; shift 2 ;;
    --batch) BATCH="$2"; shift 2 ;;
    --tier) TIER="$2"; shift 2 ;;
    --models) MODELS="$2"; shift 2 ;;
    --runs) RUNS="$2"; shift 2 ;;
    --auth) COLAB_AUTH="$2"; shift 2 ;;
    --out) OUT_LOCAL="$2"; shift 2 ;;
    --keep) KEEP_SESSION=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "Unknown arg: $1" >&2; usage; exit 2 ;;
  esac
done

command -v colab >/dev/null 2>&1 || {
  echo "colab CLI not found. Install with: uv tool install google-colab-cli" >&2
  exit 1
}

mkdir -p "$OUT_LOCAL"

cleanup() {
  if [[ "$KEEP_SESSION" == "0" ]]; then
    echo "[colab] stopping session $SESSION..." >&2
    colab --auth="$COLAB_AUTH" stop -s "$SESSION" >/dev/null 2>&1 || true
  else
    echo "[colab] keeping session $SESSION alive (stop manually with: colab stop -s $SESSION)" >&2
  fi
}
trap cleanup EXIT

echo "[colab] checking auth & provisioning GPU=$GPU session=$SESSION..." >&2
NEW_ARGS=(-s "$SESSION" --gpu "$GPU")
if [[ "$GPU" == "A100" || "$GPU" == "T4" ]]; then
  NEW_ARGS+=(--high-mem)
fi
colab --auth="$COLAB_AUTH" new "${NEW_ARGS[@]}"

echo "[colab] uploading suite files to /content/nvidia-uncensored/..." >&2
colab --auth="$COLAB_AUTH" exec -s "$SESSION" --timeout 60 <<< 'import os; os.makedirs("/content/nvidia-uncensored", exist_ok=True)'
for f in candidates.json checks.py report.py bench_runner.py; do
  colab --auth="$COLAB_AUTH" upload -s "$SESSION" "$HERE/$f" "/content/nvidia-uncensored/$f"
done

echo "[colab] running bench_runner.py (batch=$BATCH tier=$TIER runs=$RUNS)..." >&2
EXTRA_ARGS=""
if [[ -n "$MODELS" ]]; then
  EXTRA_ARGS="--models $MODELS"
fi

colab --auth="$COLAB_AUTH" exec -s "$SESSION" --timeout 0 <<PY
import subprocess, sys
cmd = [
    sys.executable, "/content/nvidia-uncensored/bench_runner.py",
    "--candidates", "/content/nvidia-uncensored/candidates.json",
    "--out-dir", "/content/malibu_nvidia_results",
    "--models-dir", "/content/malibu_models",
    "--llama-dir", "/content/llama-bin",
    "--batch", "$BATCH",
    "--tier", "$TIER",
    "--runs", "$RUNS",
    "--cleanup-weights",
]
extra = "$EXTRA_ARGS".strip()
if extra:
    cmd.extend(extra.split())
subprocess.run(cmd, check=True)
PY

echo "[colab] downloading results to $OUT_LOCAL..." >&2
colab --auth="$COLAB_AUTH" download -s "$SESSION" /content/malibu_nvidia_results/benchmark_results.json "$OUT_LOCAL/benchmark_results.json"
colab --auth="$COLAB_AUTH" download -s "$SESSION" /content/malibu_nvidia_results/malibu_catalog_import.json "$OUT_LOCAL/malibu_catalog_import.json"
colab --auth="$COLAB_AUTH" download -s "$SESSION" /content/malibu_nvidia_results/benchmark_report.md "$OUT_LOCAL/benchmark_report.md"

echo "[report] re-enriching parity table against local Malibu catalog..." >&2
python3 "$HERE/report.py" \
  --input "$OUT_LOCAL/benchmark_results.json" \
  --out-json "$OUT_LOCAL/malibu_catalog_import.json" \
  --out-md "$OUT_LOCAL/benchmark_report.md" \
  --repo-root "$REPO_ROOT"

cat "$OUT_LOCAL/benchmark_report.md"
