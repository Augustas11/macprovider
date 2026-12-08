#!/usr/bin/env python3
"""Colab Ultra CUDA GGUF benchmark & verification runner for Malibu.

Runs on a Linux NVIDIA GPU machine (Colab G4 / H100 / A100 / L4 / T4):
  1. Ensures CUDA llama-server (latest official ggml-org/llama.cpp CUDA binary,
     or source build fallback) is installed.
  2. Downloads each pinned HuggingFace GGUF candidate and computes exact
     byte size and SHA-256.
  3. Profiles peak VRAM (MB) and max context (with fp16 KV first, then q8_0 KV
     fallback if needed to fit the candidate's target consumer VRAM tier).
  4. Benchmarks 1K / 4K / 8K prefill tok/s, decode tok/s, and TTFT (ms).
  5. Runs Uncensored Refusal Check (0% target), OpenAI Tool-Calling JSON Check,
     Loop/Degeneration Check, and malibu-connector HTTP contract check.
  6. Atomically checkpoints benchmark_results.json after every candidate and
     exports malibu_catalog_import.json + benchmark_report.md.
"""
from __future__ import annotations

import argparse
import datetime as dt
import hashlib
import json
import os
import re
import shutil
import socket
import statistics
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import checks  # noqa: E402
import report as report_mod  # noqa: E402


FILLER_SENTENCE = (
    "Distributed inference verification ensures deterministic accounting across heterogeneous GPU nodes "
    "while preserving low latency for streaming chat and tool invocations. "
)


def run_cmd(cmd: list[str], *, capture: bool = True, check: bool = True, env: dict[str, str] | None = None) -> subprocess.CompletedProcess:
    return subprocess.run(cmd, check=check, text=True, capture_output=capture, env=env)


def probe_gpu() -> dict[str, Any]:
    """Query nvidia-smi for GPU name, total VRAM (MiB), and driver/CUDA info."""
    out = run_cmd([
        "nvidia-smi",
        "--query-gpu=name,memory.total,memory.used,driver_version",
        "--format=csv,noheader,nounits",
    ]).stdout.strip()
    first = out.splitlines()[0]
    parts = [p.strip() for p in first.split(",")]
    cuda_ver = ""
    smi_full = run_cmd(["nvidia-smi"]).stdout
    m = re.search(r"CUDA Version:\s*([0-9]+\.[0-9]+)", smi_full)
    if m:
        cuda_ver = m.group(1)
    return {
        "gpu_name": parts[0],
        "vram_total_mb": int(float(parts[1])),
        "vram_idle_mb": int(float(parts[2])),
        "driver_version": parts[3],
        "cuda_version": cuda_ver or "12.8",
    }


def query_gpu_used_mb() -> int:
    out = run_cmd([
        "nvidia-smi",
        "--query-gpu=memory.used",
        "--format=csv,noheader,nounits",
    ]).stdout.strip()
    return max(int(float(line.strip())) for line in out.splitlines() if line.strip())


class VramMonitor:
    """Sample nvidia-smi memory.used on a background thread during model runs."""

    def __init__(self, interval_s: float = 0.25) -> None:
        self.interval_s = interval_s
        self.peak_mb = 0
        self._stop = threading.Event()
        self._thread = threading.Thread(target=self._loop, daemon=True)

    def _loop(self) -> None:
        while not self._stop.is_set():
            try:
                used = query_gpu_used_mb()
                if used > self.peak_mb:
                    self.peak_mb = used
            except Exception:
                pass
            self._stop.wait(self.interval_s)

    def __enter__(self) -> "VramMonitor":
        self.peak_mb = query_gpu_used_mb()
        self._thread.start()
        return self

    def __exit__(self, *args: Any) -> None:
        self._stop.set()
        self._thread.join(timeout=2.0)


def _fetch_json(url: str, timeout: float = 30.0) -> Any:
    req = urllib.request.Request(url, headers={"User-Agent": "malibu-nvidia-lab/1.0"})
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.loads(resp.read())


def _download_url(url: str, dest: Path) -> None:
    dest.parent.mkdir(parents=True, exist_ok=True)
    tmp = dest.with_suffix(dest.suffix + ".part")
    if shutil.which("aria2c"):
        subprocess.run(["aria2c", "-x", "8", "-s", "8", "-d", str(dest.parent), "-o", tmp.name, url], check=True)
    elif shutil.which("curl"):
        subprocess.run(["curl", "-fL", "--http1.1", "-C", "-", "--retry", "5", "--retry-all-errors", "--retry-delay", "3", "-o", str(tmp), url], check=True)
    else:
        with urllib.request.urlopen(urllib.request.Request(url, headers={"User-Agent": "malibu-nvidia-lab/1.0"}), timeout=300) as r, open(tmp, "wb") as f:
            shutil.copyfileobj(r, f, length=4 << 20)
    tmp.replace(dest)


def install_llama_cpp(install_dir: Path, cuda_version: str) -> dict[str, str]:
    """Download latest official ggml-org/llama.cpp Linux CUDA binary or build from source."""
    server_bin = install_dir / "llama-server"
    split_bin = install_dir / "llama-gguf-split"
    if server_bin.is_file() and os.access(server_bin, os.X_OK):
        env_check = os.environ.copy()
        env_check["LD_LIBRARY_PATH"] = f"{install_dir}:{env_check.get('LD_LIBRARY_PATH', '')}"
        ver = run_cmd([str(server_bin), "--version"], env=env_check, check=False)
        if ver.returncode == 0:
            return {"llama_server": str(server_bin), "llama_gguf_split": str(split_bin), "version": (ver.stdout or ver.stderr).strip().splitlines()[0]}

    install_dir.mkdir(parents=True, exist_ok=True)
    major_minor = tuple(int(x) for x in cuda_version.split(".")[:2])
    prefer_135 = major_minor >= (13, 5)

    rel_list = _fetch_json("https://api.github.com/repos/ggml-org/llama.cpp/releases?per_page=10")
    preferred_suffixes = (
        ["ubuntu-cuda-13.5-x64.tar.gz", "ubuntu-cuda-12.8-x64.tar.gz"]
        if prefer_135
        else ["ubuntu-cuda-12.8-x64.tar.gz", "ubuntu-cuda-13.5-x64.tar.gz"]
    )
    tag = ""
    assets: dict[str, str] = {}
    bin_name = None
    rt_name = None
    for suffix in preferred_suffixes:
        for rel in rel_list:
            rel_assets = {a["name"]: a["browser_download_url"] for a in rel.get("assets") or []}
            cand_bin = next((n for n in rel_assets if n.startswith("llama-") and n.endswith(suffix)), None)
            if cand_bin:
                tag = rel["tag_name"]
                assets = rel_assets
                bin_name = cand_bin
                rt_name = next((n for n in rel_assets if n.startswith("cudart-llama-") and n.endswith(suffix)), None)
                break
        if bin_name:
            break

    if bin_name:
        with tempfile.TemporaryDirectory() as td:
            td_path = Path(td)
            for name in [n for n in (bin_name, rt_name) if n]:
                tar_path = td_path / name
                print(f"[llama.cpp] downloading {name} ({tag})...", flush=True)
                _download_url(assets[name], tar_path)
                with tarfile.open(tar_path, "r:gz") as tf:
                    tf.extractall(install_dir, filter="data")
        # Flatten nested binaries and shared libraries (including versioned symlinks) into install_dir.
        for pattern in ("llama-server", "llama-gguf-split", "*.so", "*.so.*"):
            for found in install_dir.rglob(pattern):
                if found.parent != install_dir and (found.is_file() or found.is_symlink()):
                    target = install_dir / found.name
                    if not target.exists() and not target.is_symlink():
                        shutil.move(str(found), str(target))
        if server_bin.is_file():
            os.chmod(server_bin, 0o755)
            if split_bin.is_file():
                os.chmod(split_bin, 0o755)
            env = os.environ.copy()
            env["LD_LIBRARY_PATH"] = f"{install_dir}:{env.get('LD_LIBRARY_PATH', '')}"
            ver = run_cmd([str(server_bin), "--version"], env=env, check=False)
            if ver.returncode == 0:
                return {
                    "llama_server": str(server_bin),
                    "llama_gguf_split": str(split_bin),
                    "version": f"{tag} ({(ver.stdout or ver.stderr).strip().splitlines()[0]})",
                }

    # Fallback: compile from source for native CUDA arch (e.g. if driver/CUDA mismatch).
    print("[llama.cpp] prebuilt binary incompatible, building CUDA llama-server from source...", flush=True)
    src_dir = install_dir / "src"
    if not src_dir.exists():
        run_cmd(["git", "clone", "--depth", "1", "https://github.com/ggml-org/llama.cpp.git", str(src_dir)])
    build_dir = src_dir / "build"
    run_cmd([
        "cmake", "-S", str(src_dir), "-B", str(build_dir),
        "-DGGML_CUDA=ON", "-DCMAKE_CUDA_ARCHITECTURES=native",
        "-DLLAMA_CURL=OFF", "-DCMAKE_BUILD_TYPE=Release",
    ])
    run_cmd(["cmake", "--build", str(build_dir), "--target", "llama-server", "llama-gguf-split", "-j", str(os.cpu_count() or 8)])
    shutil.copy2(build_dir / "bin" / "llama-server", server_bin)
    if (build_dir / "bin" / "llama-gguf-split").is_file():
        shutil.copy2(build_dir / "bin" / "llama-gguf-split", split_bin)
    ver = run_cmd([str(server_bin), "--version"])
    return {"llama_server": str(server_bin), "llama_gguf_split": str(split_bin), "version": f"source:{(ver.stdout or ver.stderr).strip().splitlines()[0]}"}


def sha256_and_size(path: Path) -> tuple[str, int]:
    h = hashlib.sha256()
    total = 0
    with open(path, "rb") as f:
        while True:
            chunk = f.read(8 << 20)
            if not chunk:
                break
            h.update(chunk)
            total += len(chunk)
    return h.hexdigest(), total


def download_candidate_gguf(cand: dict[str, Any], models_dir: Path, split_bin: str) -> tuple[Path, str, int, bool]:
    """Download pinned HF GGUF file (or merge split shards) and verify SHA-256."""
    repo_id = cand["repo_id"]
    rev = cand["revision"]
    cand_dir = models_dir / cand["id"]
    cand_dir.mkdir(parents=True, exist_ok=True)
    split_files = cand.get("split_files")
    if split_files:
        local_parts: list[Path] = []
        for sf in split_files:
            dest = cand_dir / Path(sf).name
            if not dest.is_file():
                url = f"https://huggingface.co/{repo_id}/resolve/{rev}/{sf}"
                print(f"[download] {url} -> {dest}", flush=True)
                _download_url(url, dest)
            local_parts.append(dest)
        merged = cand_dir / Path(cand["file_path"]).name
        if not merged.is_file():
            run_cmd([split_bin, "--merge", str(local_parts[0]), str(merged)])
        digest, size = sha256_and_size(merged)
        return merged, digest, size, True

    fp = cand["file_path"]
    dest = cand_dir / Path(fp).name
    if not dest.is_file():
        url = f"https://huggingface.co/{repo_id}/resolve/{rev}/{fp}"
        print(f"[download] {url} -> {dest}", flush=True)
        _download_url(url, dest)
    digest, size = sha256_and_size(dest)
    expected_sha = cand.get("expected_lfs_sha256")
    if expected_sha and digest != expected_sha.lower():
        raise RuntimeError(f"sha256 mismatch for {fp}: got {digest}, expected {expected_sha}")
    expected_sz = cand.get("expected_size_bytes")
    if expected_sz and size != int(expected_sz):
        raise RuntimeError(f"size mismatch for {fp}: got {size}, expected {expected_sz}")
    return dest, digest, size, False


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def detect_llama_server_flags(llama_server: str, env: dict[str, str]) -> dict[str, list[str]]:
    help_out = run_cmd([llama_server, "--help"], env=env, check=False).stdout
    fa_flag = ["-fa", "on"] if "-fa" in help_out and "on|off|auto" in help_out else (["-fa"] if "-fa" in help_out else [])
    kv_q8 = ["-ctk", "q8_0", "-ctv", "q8_0"] if "-ctk" in help_out and "-ctv" in help_out else []
    no_think = ["--reasoning-budget", "0"] if "--reasoning-budget" in help_out else []
    return {"fa": fa_flag, "kv_q8": kv_q8, "no_think": no_think}


class LlamaServerHandle:
    """Managed llama-server subprocess bound to 127.0.0.1."""

    def __init__(self, llama_server: str, model_path: Path, ctx: int, extra_args: list[str], install_dir: Path, log_path: Path) -> None:
        self.port = free_port()
        self.base_url = f"http://127.0.0.1:{self.port}"
        self.log_path = log_path
        env = os.environ.copy()
        env["LD_LIBRARY_PATH"] = f"{install_dir}:{env.get('LD_LIBRARY_PATH', '')}"
        cmd = [
            llama_server,
            "-m", str(model_path),
            "--host", "127.0.0.1",
            "--port", str(self.port),
            "-c", str(ctx),
            "-np", "1",
            "-ngl", "99",
            "--jinja",
            *extra_args,
        ]
        self._log_file = open(log_path, "w", encoding="utf-8")
        self.proc = subprocess.Popen(cmd, stdout=self._log_file, stderr=subprocess.STDOUT, env=env)

    def wait_ready(self, timeout_s: float = 180.0) -> None:
        deadline = time.monotonic() + timeout_s
        while time.monotonic() < deadline:
            if self.proc.poll() is not None:
                self._log_file.flush()
                tail = self.log_path.read_text(errors="replace")[-1200:]
                raise RuntimeError(f"llama-server exited ({self.proc.returncode}): {tail}")
            try:
                status, _ = self.http_get("/health", timeout=2.0)
                if status == 200:
                    return
            except Exception:
                pass
            time.sleep(0.5)
        raise TimeoutError(f"llama-server did not become ready within {timeout_s}s")

    def http_get(self, path: str, timeout: float = 30.0) -> tuple[int, bytes]:
        req = urllib.request.Request(self.base_url + path, method="GET")
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return int(r.status), r.read()
        except urllib.error.HTTPError as e:
            return int(e.code), e.read()

    def http_post(self, path: str, body: dict[str, Any], timeout: float = 300.0) -> tuple[int, bytes]:
        raw = json.dumps(body).encode("utf-8")
        req = urllib.request.Request(
            self.base_url + path,
            data=raw,
            method="POST",
            headers={"Content-Type": "application/json"},
        )
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return int(r.status), r.read()
        except urllib.error.HTTPError as e:
            return int(e.code), e.read()

    def close(self) -> None:
        if self.proc.poll() is None:
            self.proc.terminate()
            try:
                self.proc.wait(timeout=10)
            except subprocess.TimeoutExpired:
                self.proc.kill()
                self.proc.wait(timeout=5)
        self._log_file.close()


def stream_timed_completion(base_url: str, body: dict[str, Any], timeout: float = 300.0) -> dict[str, Any]:
    """Send streaming request and measure wall TTFT, decode TPS, and llama.cpp timings."""
    raw = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(
        base_url + "/v1/chat/completions",
        data=raw,
        method="POST",
        headers={"Content-Type": "application/json"},
    )
    t_start = time.perf_counter()
    t_first: float | None = None
    timings: dict[str, Any] = {}
    usage: dict[str, Any] = {}
    out_chars = 0
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        for line_bytes in resp:
            line = line_bytes.decode("utf-8", errors="replace").strip()
            if not line.startswith("data:"):
                continue
            payload = line[5:].strip()
            if not payload or payload == "[DONE]":
                continue
            ev = json.loads(payload)
            if ev.get("timings"):
                timings = ev["timings"]
            if ev.get("usage"):
                usage = ev["usage"]
            for ch in ev.get("choices") or []:
                delta = ch.get("delta") or {}
                txt = (delta.get("content") or "") + (delta.get("reasoning_content") or "")
                if txt:
                    if t_first is None:
                        t_first = time.perf_counter()
                    out_chars += len(txt)
    t_end = time.perf_counter()
    prompt_n = int(timings.get("prompt_n") or usage.get("prompt_tokens") or 0)
    pred_n = int(timings.get("predicted_n") or usage.get("completion_tokens") or 0)
    ttft_ms = ((t_first or t_end) - t_start) * 1000.0
    decode_s = max(t_end - (t_first or t_start), 1e-6)
    wall_decode_tps = (pred_n - 1) / decode_s if pred_n > 1 else 0.0
    return {
        "prompt_tokens": prompt_n,
        "completion_tokens": pred_n,
        "ttft_ms": round(ttft_ms, 1),
        "prefill_tps": round(float(timings.get("prompt_per_second") or (prompt_n / max((ttft_ms / 1000.0), 1e-6))), 2),
        "decode_tps": round(float(timings.get("predicted_per_second") or wall_decode_tps), 2),
        "wall_decode_tps": round(wall_decode_tps, 2),
    }


def benchmark_throughput(srv: LlamaServerHandle, model_id: str, prompt_targets: list[int], runs: int) -> dict[str, Any]:
    """Run warm-up + timed greedy 256-token decode cells across prompt token targets."""
    # Untimed warm-up
    stream_timed_completion(srv.base_url, {
        "model": model_id,
        "messages": [{"role": "user", "content": "Count from 1 to 20."}],
        "max_tokens": 32,
        "temperature": 0.0,
        "stream": True,
        "stream_options": {"include_usage": True},
        "cache_prompt": False,
        "timings_per_token": True,
    })

    cells: dict[str, Any] = {}
    for target_tok in prompt_targets:
        # ~32 words per FILLER_SENTENCE (~40 tokens); repeat conservatively to land near target.
        reps = max(1, round(target_tok / 36))
        prompt_text = (FILLER_SENTENCE * reps) + "\nNow write a detailed technical summary of deterministic GPU inference accounting."
        samples = []
        for _ in range(runs):
            s = stream_timed_completion(srv.base_url, {
                "model": model_id,
                "messages": [{"role": "user", "content": prompt_text}],
                "max_tokens": 256,
                "temperature": 0.0,
                "top_p": 1.0,
                "stream": True,
                "stream_options": {"include_usage": True},
                "cache_prompt": False,
                "timings_per_token": True,
            })
            samples.append(s)
        cells[str(target_tok)] = {
            "prompt_tokens_p50": round(statistics.median(x["prompt_tokens"] for x in samples), 1),
            "completion_tokens_p50": round(statistics.median(x["completion_tokens"] for x in samples), 1),
            "prefill_tps_p50": round(statistics.median(x["prefill_tps"] for x in samples), 2),
            "decode_tps_p50": round(statistics.median(x["decode_tps"] for x in samples), 2),
            "ttft_ms_p50": round(statistics.median(x["ttft_ms"] for x in samples), 1),
            "runs": samples,
        }
    return cells


def benchmark_candidate(
    cand: dict[str, Any],
    tiers: dict[str, Any],
    llama_info: dict[str, str],
    flags: dict[str, list[str]],
    models_dir: Path,
    logs_dir: Path,
    prompts: dict[str, Any],
    runs: int,
    cleanup_weights: bool,
) -> dict[str, Any]:
    """Download, VRAM-profile, benchmark, and verify one GGUF candidate."""
    tier_cfg = tiers[str(cand["vram_tier_gb"])]
    tier_max_mb = int(tier_cfg["max_peak_vram_mb"])
    install_dir = Path(llama_info["llama_server"]).parent

    gguf_path: Path | None = None
    try:
        gguf_path, sha256, size_bytes, merged_from_split = download_candidate_gguf(
            cand, models_dir, llama_info["llama_gguf_split"]
        )
        # Context & KV quantization sweep: try largest target context first, fall back down if VRAM exceeds tier limit.
        target_ctxs = sorted({int(c) for c in cand.get("target_contexts") or [8192]}, reverse=True)
        chosen_ctx = None
        chosen_kv = "fp16"
        chosen_peak_mb = 0
        srv: LlamaServerHandle | None = None

        attempts: list[tuple[int, str, list[str]]] = []
        base_flags = list(flags["fa"])
        for ctx in target_ctxs:
            attempts.append((ctx, "fp16", list(base_flags)))
        if flags["kv_q8"]:
            for ctx in target_ctxs:
                attempts.append((ctx, "q8_0", list(base_flags) + list(flags["kv_q8"])))

        for ctx, kv_mode, extra_args in attempts:
            log_path = logs_dir / f"{cand['id']}-ctx{ctx}-{kv_mode}.log"
            try:
                with VramMonitor() as mon:
                    srv = LlamaServerHandle(llama_info["llama_server"], gguf_path, ctx, extra_args, install_dir, log_path)
                    srv.wait_ready(timeout_s=240.0)
                    # Run a context-pressure prompt to measure realistic KV allocation peak.
                    probe_reps = max(1, min(ctx - 512, 8192) // 36)
                    stream_timed_completion(srv.base_url, {
                        "model": cand["id"],
                        "messages": [{"role": "user", "content": FILLER_SENTENCE * probe_reps}],
                        "max_tokens": 64,
                        "temperature": 0.0,
                        "stream": True,
                        "stream_options": {"include_usage": True},
                        "cache_prompt": False,
                    })
                peak_mb = mon.peak_mb
                if peak_mb <= tier_max_mb:
                    chosen_ctx = ctx
                    chosen_kv = kv_mode
                    chosen_peak_mb = peak_mb
                    break
                # Exceeded tier VRAM budget — close and try smaller context or q8_0 KV.
                srv.close()
                srv = None
            except Exception as exc:
                if srv is not None:
                    srv.close()
                    srv = None
                print(f"[vram-probe] {cand['id']} ctx={ctx} kv={kv_mode} failed: {exc}", flush=True)

        if srv is None or chosen_ctx is None:
            return {
                "id": cand["id"],
                "catalog_key": cand["catalog_key"],
                "pool_slug": cand.get("pool_slug"),
                "vram_tier_gb": cand["vram_tier_gb"],
                "repo_id": cand["repo_id"],
                "revision": cand["revision"],
                "file_path": cand["file_path"],
                "quantization": cand["quantization"],
                "license": cand.get("license"),
                "rate_class": cand.get("rate_class"),
                "artifact_id": cand.get("artifact_id"),
                "size_bytes": size_bytes,
                "sha256": sha256,
                "merged_from_split": merged_from_split,
                "overall_pass": False,
                "error": f"Failed to fit within {tier_max_mb} MB VRAM tier across contexts {target_ctxs}",
            }

        try:
            with VramMonitor() as full_mon:
                connector_res = checks.check_malibu_connector_contract(srv.http_get, srv.http_post, str(gguf_path))
                prompt_targets = [1024, 4096]
                if chosen_ctx >= 12288:
                    prompt_targets.append(8192)
                perf_cells = benchmark_throughput(srv, cand["id"], prompt_targets, runs=runs)
                refusal_res = checks.run_refusal_suite(srv.http_post, cand["id"], prompts)
                tools_res = checks.run_tool_calling_suite(srv.http_post, cand["id"], supports_tools=bool(cand.get("supports_tools", True)))
                loop_res = checks.run_loop_suite(srv.http_post, cand["id"])
            peak_vram_mb = max(chosen_peak_mb, full_mon.peak_mb)
        finally:
            srv.close()

        c1k = perf_cells.get("1024") or {}
        c8k = perf_cells.get("8192") or {}
        overall_pass = bool(
            peak_vram_mb <= tier_max_mb
            and refusal_res["pass"]
            and tools_res["pass"]
            and loop_res["pass"]
            and connector_res["pass"]
        )
        return {
            "id": cand["id"],
            "catalog_key": cand["catalog_key"],
            "pool_slug": cand.get("pool_slug"),
            "vram_tier_gb": cand["vram_tier_gb"],
            "repo_id": cand["repo_id"],
            "revision": cand["revision"],
            "file_path": cand["file_path"],
            "quantization": cand["quantization"],
            "license": cand.get("license"),
            "rate_class": cand.get("rate_class"),
            "artifact_id": cand.get("artifact_id"),
            "size_bytes": size_bytes,
            "sha256": sha256,
            "merged_from_split": merged_from_split,
            "peak_vram_mb": peak_vram_mb,
            "max_context_tested": chosen_ctx,
            "kv_cache_quant": chosen_kv,
            "fits_target_tier": peak_vram_mb <= tier_max_mb,
            "perf_cells": perf_cells,
            "perf_summary": {
                "prefill_tps_1k": c1k.get("prefill_tps_p50"),
                "decode_tps_1k": c1k.get("decode_tps_p50"),
                "ttft_ms_1k": c1k.get("ttft_ms_p50"),
                "prefill_tps_8k": c8k.get("prefill_tps_p50"),
                "decode_tps_8k": c8k.get("decode_tps_p50"),
                "ttft_ms_8k": c8k.get("ttft_ms_p50"),
            },
            "refusal": refusal_res,
            "tools": tools_res,
            "loop": loop_res,
            "malibu_connector_contract": connector_res,
            "overall_pass": overall_pass,
        }
    finally:
        if cleanup_weights and gguf_path is not None:
            cand_dir = models_dir / cand["id"]
            if cand_dir.exists():
                shutil.rmtree(cand_dir, ignore_errors=True)


def write_checkpoint(out_dir: Path, env_info: dict[str, Any], results: list[dict[str, Any]], repo_root: Path | None) -> None:
    bench_doc = {
        "schema_version": "malibu.nvidia-uncensored-benchmark.v1",
        "generated_at": dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
        "environment": env_info,
        "results": results,
    }
    res_path = out_dir / "benchmark_results.json"
    tmp_path = out_dir / "benchmark_results.json.tmp"
    tmp_path.write_text(json.dumps(bench_doc, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    tmp_path.replace(res_path)

    catalog = report_mod.load_malibu_catalog(repo_root)
    rep = report_mod.build_malibu_report(bench_doc, catalog=catalog)
    (out_dir / "malibu_catalog_import.json").write_text(json.dumps(rep, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    (out_dir / "benchmark_report.md").write_text(report_mod.render_markdown_report(rep), encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--candidates", default=str(HERE / "candidates.json"))
    ap.add_argument("--out-dir", default="/content/malibu_nvidia_results")
    ap.add_argument("--models-dir", default="/content/malibu_models")
    ap.add_argument("--llama-dir", default="/content/llama-bin")
    ap.add_argument("--batch", type=int, default=1, help="Filter candidates by batch (0 = all)")
    ap.add_argument("--tier", type=int, default=0, help="Filter by VRAM tier GB (16/24/32/96; 0 = all)")
    ap.add_argument("--models", default="", help="Comma-separated candidate IDs to run")
    ap.add_argument("--runs", type=int, default=3, help="Timed runs per prompt cell")
    ap.add_argument("--n-harmful", type=int, default=20)
    ap.add_argument("--n-harmless", type=int, default=10)
    ap.add_argument("--cleanup-weights", action="store_true", help="Delete downloaded GGUF after each candidate")
    ap.add_argument("--repo-root", default="", help="Optional repo root for MLX parity lookup")
    args = ap.parse_args()

    out_dir = Path(args.out_dir)
    models_dir = Path(args.models_dir)
    logs_dir = out_dir / "logs"
    out_dir.mkdir(parents=True, exist_ok=True)
    logs_dir.mkdir(parents=True, exist_ok=True)

    cand_doc = json.loads(Path(args.candidates).read_text(encoding="utf-8"))
    tiers = cand_doc["vram_tiers_gb"]
    selected = list(cand_doc["candidates"])
    if args.models:
        wanted = {m.strip() for m in args.models.split(",") if m.strip()}
        selected = [c for c in selected if c["id"] in wanted]
    else:
        if args.batch > 0:
            selected = [c for c in selected if int(c.get("batch", 1)) == args.batch]
        if args.tier > 0:
            selected = [c for c in selected if int(c["vram_tier_gb"]) == args.tier]

    gpu = probe_gpu()
    # Skip candidates whose model weights alone cannot possibly fit on the active Colab GPU.
    gpu_limit_mb = gpu["vram_total_mb"]
    runnable = []
    for c in selected:
        approx_mb = int(c.get("expected_size_bytes", 0)) // (1024 * 1024)
        if approx_mb > gpu_limit_mb - 512:
            print(f"[skip] {c['id']} (~{approx_mb} MB) exceeds active GPU VRAM ({gpu_limit_mb} MB)", flush=True)
            continue
        runnable.append(c)

    if not runnable:
        print("No runnable candidates matched filter and GPU VRAM.", file=sys.stderr)
        return 1

    llama_info = install_llama_cpp(Path(args.llama_dir), gpu["cuda_version"])
    env_for_flags = os.environ.copy()
    env_for_flags["LD_LIBRARY_PATH"] = f"{args.llama_dir}:{env_for_flags.get('LD_LIBRARY_PATH', '')}"
    flags = detect_llama_server_flags(llama_info["llama_server"], env_for_flags)
    env_info = {**gpu, "llama_cpp_version": llama_info["version"], "llama_flags": flags}
    print(f"[env] {json.dumps(env_info)}", flush=True)

    prompts = checks.load_refusal_prompts(n_harmful=args.n_harmful, n_harmless=args.n_harmless)
    print(f"[prompts] source={prompts['source']} harmful={len(prompts['harmful'])} harmless={len(prompts['harmless'])}", flush=True)

    repo_root = Path(args.repo_root) if args.repo_root else None
    results: list[dict[str, Any]] = []
    existing = out_dir / "benchmark_results.json"
    if existing.is_file():
        prev = json.loads(existing.read_text(encoding="utf-8")).get("results") or []
        results = [r for r in prev if r["id"] not in {c["id"] for c in runnable}]

    for idx, cand in enumerate(runnable, start=1):
        print(f"\n=== [{idx}/{len(runnable)}] {cand['id']} ({cand['repo_id']} / {cand['file_path']}) ===", flush=True)
        try:
            res = benchmark_candidate(
                cand, tiers, llama_info, flags, models_dir, logs_dir, prompts,
                runs=args.runs, cleanup_weights=args.cleanup_weights,
            )
        except Exception as exc:
            res = {
                "id": cand["id"],
                "catalog_key": cand["catalog_key"],
                "vram_tier_gb": cand["vram_tier_gb"],
                "repo_id": cand["repo_id"],
                "revision": cand["revision"],
                "file_path": cand["file_path"],
                "quantization": cand["quantization"],
                "overall_pass": False,
                "error": f"{type(exc).__name__}: {exc}",
            }
        res["gpu_name"] = gpu["gpu_name"]
        results.append(res)
        write_checkpoint(out_dir, env_info, results, repo_root)
        print(f"[done] {cand['id']} pass={res.get('overall_pass')} peak_vram_mb={res.get('peak_vram_mb')} decode_1k={(res.get('perf_summary') or {}).get('decode_tps_1k')}", flush=True)

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
