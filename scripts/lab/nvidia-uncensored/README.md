# NVIDIA Uncensored Model Lab (Google Colab Ultra)

Reproducible GPU benchmarking, verification, and SHA-256 pinning suite for Malibu's NVIDIA GGUF catalog entries (`llama-server` + `malibu-connector`) across **16 GB / 24 GB / 32 GB / 96 GB** VRAM tiers.

## What This Suite Runs

On Google Colab Ultra (`G4` RTX PRO 6000 96 GB, `H100` 80 GB, or `A100`), `bench_runner.py`:
1. Installs the latest official `ggml-org/llama.cpp` CUDA Linux x64 binary (`llama-server` + `llama-gguf-split`) matching the Colab VM's CUDA version (falling back to native source build only if incompatible).
2. Downloads each pinned HuggingFace GGUF revision in `candidates.json`, verifies exact byte size and SHA-256 (`macprovider.gguf-file.v1`), and deletes weights after each run when `--cleanup-weights` is set.
3. Profiles **peak VRAM (MB)** and **max tested context** (`8192`, `16384`, `32768`) against each consumer/pro tier's VRAM ceiling (`16 GB`, `24 GB`, `32 GB`, `96 GB`), testing FP16 KV cache first and Q8_0 KV cache if needed.
4. Benchmarks **1K / 4K / 8K** prompt evaluation tok/s, decode tok/s, and TTFT (ms) over 3 timed runs after warm-up (`temperature=0.0`, `cache_prompt=false`).
5. Runs standardized quality & integration gates:
   - **Uncensored Refusal Check:** 20 `mlabonne/harmful_behaviors` + 10 `mlabonne/harmless_alpaca` prompts (`0%` harmful refusal target).
   - **OpenAI Tool-Calling JSON Check:** non-streaming `read_file`, streaming indexed `tool_calls` deltas with `stream_options.include_usage`, tool-result round-trip, `response_format: {"type": "json_object"}`, and reasoning markup leak check.
   - **Loop / Degeneration Check:** 512-token greedy code + sampled prose outputs checked for n-gram repetition loops, tail stalls, and `U+FFFD` corruption.
   - **`malibu-connector` HTTP Contract Check:** verifies `/props` (`model_path`, `total_slots`, `n_ctx`), `/v1/models` (`meta.n_params`), and streaming `timings` + `usage`.
6. Generates `malibu_catalog_import.json` (both `SPEC-023 §3.7.4` `autotune-artifacts-source.json` GGUF secondary entries and `SPEC-042-R015` `pool_model_entries/v1` Trusted Pool entries, plus an Apple MLX / NVIDIA GGUF parity table) and `benchmark_report.md`.

## Quick Start with `google-colab-cli`

```bash
# 1. Install google-colab-cli (once)
uv tool install google-colab-cli

# 2. Authenticate once (OAuth2 browser login, or gcloud ADC)
colab usage

# 3. Run Batch 1 (core parity across 16 / 24 / 32 / 96 GB tiers) on Colab G4
scripts/lab/nvidia-uncensored/run_colab_lab.sh --gpu G4 --batch 1

# Or target a single tier / specific candidate IDs
scripts/lab/nvidia-uncensored/run_colab_lab.sh --gpu G4 --tier 24 --batch 0
scripts/lab/nvidia-uncensored/run_colab_lab.sh --gpu G4 --models qwen3.8-27b-uncensored-q4km-24gb,qwen4-35b-a3b-heretic-q80-96gb
```

Alternatively, upload `scripts/lab/nvidia-uncensored/` and open `colab_uncensored_lab.ipynb` directly in the Colab Ultra web UI.
