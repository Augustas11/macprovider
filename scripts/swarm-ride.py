#!/usr/bin/env python3
"""Swarm Riding harness for MacProvider engineering campaigns (Related: #2579, #2600).

Implements dogfooded multi-agent engineering patterns:
  1. under_test vs. supporting-seat lifecycle with process-group cleanup.
  2. Best-of-N (legion) candidate grading and deterministic tie-breaking.
  3. Compile-once pre-flight validation + Flow DSL ("A -> B, C -> D") DAG stages.
  4. Council-as-a-Judge mode (e.g. 4-lane audit gate: 0 CRITICAL / 0 HIGH / 0 MEDIUM).
  5. Bounded-concurrency Grid / Matrix sweep runner for evals and benchmarks.
  6. Fail-closed usage/cost rollup and ATIF v2.0 trajectory export with secret redaction.
"""

from __future__ import annotations

import argparse
import dataclasses
import itertools
import json
import math
import os
import re
import signal
import string
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, IO


_SECRET_PATTERNS: tuple[tuple[re.Pattern[str], str], ...] = (
    (re.compile(r"(?i)\b(bearer|basic)\s+[A-Za-z0-9._~+/=-]{8,}"), r"\1 [REDACTED]"),
    (re.compile(r"\b(?:mp|wses)_[A-Za-z0-9_-]{8,}\b"), "[REDACTED]"),
    (re.compile(r"\bsk-[A-Za-z0-9_-]{12,}\b"), "[REDACTED]"),
    (re.compile(r"\bgh[pousr]_[A-Za-z0-9]{16,}\b"), "[REDACTED]"),
    (re.compile(r"\bgithub_pat_[A-Za-z0-9_]{16,}\b"), "[REDACTED]"),
)

_VERDICT_LINE_RE = re.compile(
    r"(?i)\bVERDICT\s*:\s*(PASS|FAIL)\b"
)
_SEVERITY_COUNT_RE = re.compile(
    r"(?i)\b(\d+)\s+(CRITICAL|HIGH|MEDIUM|LOW|INFO)\b"
)


def redact_secrets(text: str) -> str:
    """Redact credentials and API tokens before persisting logs or ATIF exports."""
    redacted = text
    for pattern, repl in _SECRET_PATTERNS:
        redacted = pattern.sub(repl, redacted)
    return redacted


@dataclasses.dataclass
class SeatSpec:
    seat_id: str
    command: list[str]
    cwd: str = "."
    under_test: bool = True
    grade_command: list[str] | None = None
    env: dict[str, str] = dataclasses.field(default_factory=dict)
    role: str = "worker"


@dataclasses.dataclass
class SeatResult:
    seat_id: str
    under_test: bool
    status: str  # succeeded | failed | cancelled | timed_out | skipped
    exit_code: int | None
    duration_s: float
    grade_passed: bool | None = None
    grade_score: float | None = None
    prompt_tokens: int | None = None
    cached_prompt_tokens: int | None = None
    completion_tokens: int | None = None
    usage_complete: bool = False
    stage: int | None = None


class EventLogger:
    """Append-only ATIF v2.0-style NDJSON event writer."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self.path.parent.mkdir(parents=True, exist_ok=True)
        if self.path.exists():
            with self.path.open("r", encoding="utf-8", errors="replace") as f:
                self._seq = sum(1 for _ in f)
        else:
            self._seq = 0

    def emit(self, event_type: str, payload: dict[str, Any]) -> None:
        self._seq += 1
        row = {
            "schema": "malibu.swarm-ride.atif-e.v1",
            "seq": self._seq,
            "ts_unix_ms": int(time.time() * 1000),
            "type": event_type,
            **payload,
        }
        line = redact_secrets(json.dumps(row, sort_keys=True))
        with self.path.open("a", encoding="utf-8") as f:
            f.write(line + "\n")
            f.flush()


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req: Any, fp: Any, code: int, msg: str, headers: Any, newurl: str) -> None:
        return None


def _atomic_write_text(path: Path, content: str, mode: int = 0o600) -> None:
    """Write text atomically with restrictive permissions (default 0600)."""
    path.parent.mkdir(parents=True, exist_ok=True)
    fd, tmp_name = tempfile.mkstemp(prefix=f".{path.name}.", dir=str(path.parent))
    try:
        os.fchmod(fd, mode)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            f.write(content)
            f.flush()
            os.fsync(f.fileno())
        os.replace(tmp_name, path)
    except Exception:
        try:
            os.unlink(tmp_name)
        except OSError:
            pass
        raise


def compile_flow_stages(flow: str, seat_ids: set[str]) -> list[list[str]]:
    """Compile an AgentRearrange-style Flow DSL ('A -> B, C -> D') into DAG stages.

    Validates upfront:
      - Non-empty flow and non-empty stages.
      - Every referenced seat exists in seat_ids.
      - Every seat appears at most once across all stages (acyclic execution plan).
    """
    raw = flow.strip()
    if not raw:
        raise ValueError("flow must not be empty")
    raw_stages = [s.strip() for s in raw.split("->")]
    if any(not s for s in raw_stages):
        raise ValueError(f"flow contains an empty stage: {flow!r}")

    stages: list[list[str]] = []
    seen: set[str] = set()
    for stage_idx, stage_str in enumerate(raw_stages):
        members = [m.strip() for m in stage_str.split(",")]
        if any(not m for m in members):
            raise ValueError(f"flow stage {stage_idx} contains an empty seat name: {stage_str!r}")
        for seat_id in members:
            if seat_id not in seat_ids:
                raise ValueError(f"flow references unknown seat_id: {seat_id!r}")
            if seat_id in seen:
                raise ValueError(f"flow references seat_id {seat_id!r} more than once (cycles are not allowed)")
            seen.add(seat_id)
        stages.append(members)
    return stages


def validate_swarm_plan(
    swarm_id: str,
    seats: list[SeatSpec],
    *,
    flow: str | None = None,
    timeout_s: float = 1800.0,
) -> list[list[str]]:
    """Compile-once pre-flight validation before spawning any subprocess or inference call."""
    if not swarm_id or not swarm_id.strip():
        raise ValueError("swarm_id must be a non-empty string")
    if not seats:
        raise ValueError("seats must not be empty")
    if not math.isfinite(timeout_s) or timeout_s <= 0:
        raise ValueError(f"timeout_s must be finite and > 0, got {timeout_s!r}")

    seen_ids: set[str] = set()
    for spec in seats:
        if not spec.seat_id or not spec.seat_id.strip():
            raise ValueError(f"duplicate or empty seat_id: {spec.seat_id!r}")
        if spec.seat_id in seen_ids:
            raise ValueError(f"duplicate or empty seat_id: {spec.seat_id!r}")
        seen_ids.add(spec.seat_id)
        if not spec.command or not all(isinstance(arg, str) and arg != "" for arg in spec.command):
            raise ValueError(f"seat {spec.seat_id!r} command must be a non-empty list of strings")
        if spec.grade_command is not None and (
            not spec.grade_command or not all(isinstance(arg, str) and arg != "" for arg in spec.grade_command)
        ):
            raise ValueError(f"seat {spec.seat_id!r} grade_command must be a non-empty list of strings")
        if not Path(spec.cwd).is_dir():
            raise ValueError(f"seat {spec.seat_id!r} cwd does not exist: {spec.cwd!r}")

    if flow is not None:
        return compile_flow_stages(flow, seen_ids)
    return [[s.seat_id for s in seats]]


def terminate_process_group(proc: subprocess.Popen[bytes], grace_s: float = 3.0) -> None:
    """Terminate an entire process group cleanly: SIGTERM -> grace -> SIGKILL."""
    if proc.poll() is not None:
        return
    try:
        pgid = os.getpgid(proc.pid)
    except ProcessLookupError:
        return
    try:
        os.killpg(pgid, signal.SIGTERM)
    except ProcessLookupError:
        return
    deadline = time.monotonic() + max(grace_s, 0.1)
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            return
        time.sleep(0.05)
    try:
        os.killpg(pgid, signal.SIGKILL)
    except ProcessLookupError:
        pass
    try:
        proc.wait(timeout=1.0)
    except subprocess.TimeoutExpired:
        pass


def select_legion_winner(results: list[SeatResult]) -> SeatResult | None:
    """Pick the highest-scoring passing under_test candidate; tie-break by seat order."""
    passing = [
        (idx, r)
        for idx, r in enumerate(results)
        if r.under_test and r.status == "succeeded" and r.grade_passed is True
    ]
    if not passing:
        return None
    _, best = min(
        passing,
        key=lambda pair: (
            -(pair[1].grade_score if pair[1].grade_score is not None and math.isfinite(pair[1].grade_score) else 0.0),
            pair[0],
        ),
    )
    return best


def rollup_usage(results: list[SeatResult]) -> dict[str, Any]:
    """Fail-closed token rollup: complete_total_tokens is None if any seat is incomplete."""
    if not results:
        return {
            "seat_count": 0,
            "usage_complete": False,
            "prompt_tokens": 0,
            "cached_prompt_tokens": 0,
            "completion_tokens": 0,
            "total_tokens": 0,
            "complete_total_tokens": None,
        }
    prompt_sum = 0
    cached_sum = 0
    completion_sum = 0
    all_complete = True
    for r in results:
        if not r.usage_complete or r.prompt_tokens is None or r.completion_tokens is None:
            all_complete = False
        p = max(r.prompt_tokens or 0, 0)
        c = min(max(r.cached_prompt_tokens or 0, 0), p)
        o = max(r.completion_tokens or 0, 0)
        prompt_sum += p
        cached_sum += c
        completion_sum += o
    total = prompt_sum + completion_sum
    return {
        "seat_count": len(results),
        "usage_complete": all_complete,
        "prompt_tokens": prompt_sum,
        "cached_prompt_tokens": cached_sum,
        "completion_tokens": completion_sum,
        "total_tokens": total,
        "complete_total_tokens": total if all_complete else None,
    }


def export_atif_v2(summary: dict[str, Any], out_path: Path) -> Path:
    """Export a run summary into ATIF v2.0 JSONL with secret redaction and 0600 atomic write."""
    swarm_id = str(summary.get("swarm_id", "swarm-unknown"))
    now_ms = int(time.time() * 1000)
    lines: list[dict[str, Any]] = [
        {
            "type": "meta",
            "schema_version": "atif/2.0",
            "producer": "malibu.swarm-ride",
            "exported_at_unix_ms": now_ms,
        },
        {
            "type": "session",
            "session_id": swarm_id,
            "mode": summary.get("mode", "swarm"),
            "interrupted": bool(summary.get("interrupted", False)),
            "winner_seat_id": summary.get("winner_seat_id"),
        },
        {
            "type": "trajectory",
            "trajectory_id": f"{swarm_id}:main",
            "session_id": swarm_id,
        },
    ]

    seats = summary.get("seats", [])
    for idx, seat in enumerate(seats, start=1):
        lines.append(
            {
                "type": "step",
                "trajectory_id": f"{swarm_id}:main",
                "step_index": idx,
                "seat_id": seat.get("seat_id"),
                "status": seat.get("status"),
                "exit_code": seat.get("exit_code"),
                "duration_s": seat.get("duration_s"),
                "stage": seat.get("stage"),
                "grade_passed": seat.get("grade_passed"),
                "grade_score": seat.get("grade_score"),
            }
        )

    usage = summary.get("usage", {})
    prompt_tokens = int(usage.get("prompt_tokens") or 0)
    cached_tokens = int(usage.get("cached_prompt_tokens") or 0)
    cache_hit_ratio = (cached_tokens / prompt_tokens) if prompt_tokens > 0 else 0.0
    if not math.isfinite(cache_hit_ratio):
        cache_hit_ratio = 0.0

    ext: dict[str, Any] = {
        "type": "extension",
        "extension_name": "malibu_swarm_usage",
        "session_id": swarm_id,
        "usage_complete": bool(usage.get("usage_complete", False)),
        "prompt_tokens": prompt_tokens,
        "cached_prompt_tokens": cached_tokens,
        "completion_tokens": int(usage.get("completion_tokens") or 0),
        "total_tokens": int(usage.get("total_tokens") or 0),
        "complete_total_tokens": usage.get("complete_total_tokens"),
        "cache_hit_ratio": round(min(max(cache_hit_ratio, 0.0), 1.0), 4),
    }
    if "council" in summary:
        ext["council"] = summary["council"]
    lines.append(ext)

    encoded = "\n".join(redact_secrets(json.dumps(row, sort_keys=True)) for row in lines) + "\n"
    _atomic_write_text(out_path, encoded, mode=0o600)
    return out_path


def fetch_malibu_swarm_usage(base_url: str, api_key: str, swarm_id: str, timeout_s: float = 5.0) -> dict[str, Any] | None:
    """Query Malibu's GET /v1/swarms/{swarm_id}/usage rollup endpoint without following redirects."""
    parsed = urllib.parse.urlparse(base_url)
    if parsed.scheme not in ("http", "https") or not parsed.netloc:
        raise ValueError("base_url must use http or https scheme with a valid host")
    safe_swarm = urllib.parse.quote(swarm_id, safe="")
    url = f"{base_url.rstrip('/')}/v1/swarms/{safe_swarm}/usage"
    req = urllib.request.Request(
        url,
        headers={"Authorization": f"Bearer {api_key}", "Accept": "application/json"},
        method="GET",
    )
    opener = urllib.request.build_opener(_NoRedirectHandler())
    try:
        with opener.open(req, timeout=timeout_s) as resp:
            return json.loads(resp.read().decode("utf-8"))
    except (urllib.error.URLError, TimeoutError, json.JSONDecodeError):
        return None


def _parse_grade_score(stdout: str) -> float | None:
    for line in reversed(stdout.splitlines()):
        line = line.strip()
        if not line:
            continue
        if line.startswith("{"):
            try:
                obj = json.loads(line)
                if isinstance(obj, dict):
                    val = obj.get("score")
                    if isinstance(val, (int, float)) and not isinstance(val, bool):
                        fval = float(val)
                        if math.isfinite(fval):
                            return fval
            except json.JSONDecodeError:
                pass
        if line.startswith("SCORE="):
            try:
                fval = float(line.split("=", 1)[1].strip())
                if math.isfinite(fval):
                    return fval
            except ValueError:
                pass
    return None


def _safe_log_filename(seat_id: str) -> str:
    cleaned = "".join(c if c.isalnum() or c in "._-" else "_" for c in seat_id)
    return f"seat-{cleaned or 'unnamed'}.log"


def parse_council_verdict(text: str) -> dict[str, Any]:
    """Parse a Council-as-a-Judge lane output (JSON line or 'VERDICT: PASS (0 CRITICAL, ...)' text).

    Fails closed: missing or unparseable verdicts return verdict='ERROR' and valid=False.
    """
    counts = {"critical": 0, "high": 0, "medium": 0, "low": 0, "info": 0}
    verdict: str | None = None
    score: float | None = None

    for line in reversed(text.splitlines()):
        stripped = line.strip()
        if not stripped:
            continue
        if stripped.startswith("{"):
            try:
                obj = json.loads(stripped)
                if isinstance(obj, dict) and isinstance(obj.get("verdict"), str):
                    cand = obj["verdict"].strip().upper()
                    if cand in ("PASS", "FAIL"):
                        verdict = cand
                        for sev in counts:
                            raw_val = obj.get(sev, 0)
                            if isinstance(raw_val, int) and not isinstance(raw_val, bool) and raw_val >= 0:
                                counts[sev] = raw_val
                            elif raw_val is not None:
                                return {"valid": False, "verdict": "ERROR", "score": None, **counts}
                        raw_score = obj.get("score")
                        if isinstance(raw_score, (int, float)) and not isinstance(raw_score, bool):
                            fval = float(raw_score)
                            if math.isfinite(fval):
                                score = fval
                        return {"valid": True, "verdict": verdict, "score": score, **counts}
            except json.JSONDecodeError:
                pass

        match = _VERDICT_LINE_RE.search(stripped)
        if match:
            verdict = match.group(1).upper()
            for num_str, sev_str in _SEVERITY_COUNT_RE.findall(stripped):
                counts[sev_str.lower()] = int(num_str)
            return {"valid": True, "verdict": verdict, "score": score, **counts}

    return {"valid": False, "verdict": "ERROR", "score": None, **counts}


def aggregate_council_verdicts(
    lanes: list[dict[str, Any]],
    *,
    max_critical: int = 0,
    max_high: int = 0,
    max_medium: int = 0,
) -> dict[str, Any]:
    """Fail-closed Council-as-a-Judge gate aggregation (default: 0 CRITICAL, 0 HIGH, 0 MEDIUM)."""
    if not lanes:
        return {
            "passed": False,
            "verdict": "FAIL",
            "lane_count": 0,
            "passed_lanes": 0,
            "failed_lanes": 0,
            "totals": {"critical": 0, "high": 0, "medium": 0, "low": 0, "info": 0},
            "thresholds": {"critical": max_critical, "high": max_high, "medium": max_medium},
            "lanes": [],
        }

    totals = {"critical": 0, "high": 0, "medium": 0, "low": 0, "info": 0}
    passed_lanes = 0
    failed_lanes = 0
    all_lanes_pass = True

    for lane in lanes:
        for sev in totals:
            totals[sev] += int(lane.get(sev, 0) or 0)
        lane_ok = (
            lane.get("status") == "succeeded"
            and bool(lane.get("valid", False))
            and lane.get("verdict") == "PASS"
        )
        if lane_ok:
            passed_lanes += 1
        else:
            failed_lanes += 1
            all_lanes_pass = False

    within_thresholds = (
        totals["critical"] <= max_critical
        and totals["high"] <= max_high
        and totals["medium"] <= max_medium
    )
    overall_pass = all_lanes_pass and within_thresholds
    return {
        "passed": overall_pass,
        "verdict": "PASS" if overall_pass else "FAIL",
        "lane_count": len(lanes),
        "passed_lanes": passed_lanes,
        "failed_lanes": failed_lanes,
        "totals": totals,
        "thresholds": {"critical": max_critical, "high": max_high, "medium": max_medium},
        "lanes": lanes,
    }


def _run_stage_processes(
    swarm_id: str,
    stage_idx: int,
    stage_seats: list[SeatSpec],
    out_dir: Path,
    logger: EventLogger,
    deadline: float,
    interrupted_ref: list[int | None],
    extra_env: dict[str, str] | None = None,
) -> dict[str, SeatResult]:
    """Run one concurrent stage of seats and cleanly terminate remaining supporting seats."""
    procs: dict[str, tuple[SeatSpec, subprocess.Popen[bytes], float, IO[bytes]]] = {}
    results: dict[str, SeatResult] = {}

    try:
        for spec in stage_seats:
            env = os.environ.copy()
            env.update(spec.env)
            if extra_env:
                env.update(extra_env)
            env["MALIBU_SWARM_ID"] = swarm_id
            env["MALIBU_SEAT_ID"] = spec.seat_id
            env["MALIBU_SEAT_ROLE"] = spec.role
            env["MALIBU_SWARM_STAGE"] = str(stage_idx)
            log_fh = (out_dir / _safe_log_filename(spec.seat_id)).open("wb")
            try:
                proc = subprocess.Popen(
                    spec.command,
                    cwd=spec.cwd,
                    env=env,
                    stdout=log_fh,
                    stderr=subprocess.STDOUT,
                    start_new_session=True,
                )
            except Exception:
                log_fh.close()
                raise
            procs[spec.seat_id] = (spec, proc, time.monotonic(), log_fh)
            logger.emit(
                "seat_start",
                {"swarm_id": swarm_id, "seat_id": spec.seat_id, "under_test": spec.under_test, "stage": stage_idx},
            )

        under_test_ids = {s.seat_id for s in stage_seats if s.under_test}
        while procs and interrupted_ref[0] is None:
            if time.monotonic() > deadline:
                logger.emit("swarm_timeout", {"swarm_id": swarm_id, "stage": stage_idx})
                break
            finished_now: list[str] = []
            for seat_id, (spec, proc, started_at, _log_fh) in procs.items():
                code = proc.poll()
                if code is not None:
                    finished_now.append(seat_id)
                    status = "succeeded" if code == 0 else "failed"
                    results[seat_id] = SeatResult(
                        seat_id=seat_id,
                        under_test=spec.under_test,
                        status=status,
                        exit_code=code,
                        duration_s=round(time.monotonic() - started_at, 3),
                        stage=stage_idx,
                    )
                    logger.emit(
                        "seat_end",
                        {
                            "swarm_id": swarm_id,
                            "seat_id": seat_id,
                            "status": status,
                            "exit_code": code,
                            "stage": stage_idx,
                        },
                    )
            for sid in finished_now:
                _, _, _, done_log = procs.pop(sid)
                done_log.close()
            if under_test_ids and under_test_ids.issubset(results.keys()):
                break
            if procs:
                time.sleep(0.05)

        for seat_id, (spec, proc, started_at, log_fh) in list(procs.items()):
            terminate_process_group(proc)
            log_fh.close()
            status = (
                "cancelled"
                if (interrupted_ref[0] is not None or not spec.under_test)
                else "timed_out"
            )
            results[seat_id] = SeatResult(
                seat_id=seat_id,
                under_test=spec.under_test,
                status=status,
                exit_code=proc.returncode,
                duration_s=round(time.monotonic() - started_at, 3),
                stage=stage_idx,
            )
            logger.emit(
                "seat_end",
                {
                    "swarm_id": swarm_id,
                    "seat_id": seat_id,
                    "status": status,
                    "exit_code": proc.returncode,
                    "stage": stage_idx,
                },
            )
            procs.pop(seat_id, None)
        return results
    finally:
        for seat_id, (_spec, proc, _started_at, log_fh) in list(procs.items()):
            terminate_process_group(proc)
            log_fh.close()
            procs.pop(seat_id, None)


def run_swarm(
    swarm_id: str,
    seats: list[SeatSpec],
    out_dir: Path,
    timeout_s: float = 1800.0,
    flow: str | None = None,
) -> dict[str, Any]:
    """Validate upfront, run seats (concurrently or via compiled Flow stages), grade, and export ATIF v2.0."""
    stages = validate_swarm_plan(swarm_id, seats, flow=flow, timeout_s=timeout_s)
    seat_by_id = {s.seat_id: s for s in seats}
    scheduled_ids = [sid for stage in stages for sid in stage]
    scheduled_seats = [seat_by_id[sid] for sid in scheduled_ids]

    out_dir.mkdir(parents=True, exist_ok=True)
    logger = EventLogger(out_dir / "events.atif-e.jsonl")
    logger.emit(
        "swarm_start",
        {"swarm_id": swarm_id, "seat_count": len(scheduled_seats), "stage_count": len(stages), "flow": flow},
    )

    results: dict[str, SeatResult] = {}
    interrupted_ref: list[int | None] = [None]

    def _handle_signal(signum: int, _frame: Any) -> None:
        interrupted_ref[0] = signum

    prev_term = signal.signal(signal.SIGTERM, _handle_signal)
    prev_int = signal.signal(signal.SIGINT, _handle_signal)

    try:
        deadline = time.monotonic() + timeout_s
        upstream_board: list[dict[str, str]] = []
        stage_failed = False

        for stage_idx, stage_member_ids in enumerate(stages):
            stage_specs = [seat_by_id[sid] for sid in stage_member_ids]
            if stage_failed or interrupted_ref[0] is not None or time.monotonic() > deadline:
                for spec in stage_specs:
                    results[spec.seat_id] = SeatResult(
                        seat_id=spec.seat_id,
                        under_test=spec.under_test,
                        status="skipped",
                        exit_code=None,
                        duration_s=0.0,
                        stage=stage_idx,
                    )
                    logger.emit(
                        "seat_end",
                        {"swarm_id": swarm_id, "seat_id": spec.seat_id, "status": "skipped", "stage": stage_idx},
                    )
                continue

            extra_env: dict[str, str] = {}
            if flow is not None:
                board_path = out_dir / "stage_outputs.json"
                board_path.write_text(
                    redact_secrets(json.dumps(upstream_board, indent=2, sort_keys=True)) + "\n",
                    encoding="utf-8",
                )
                extra_env["MALIBU_SWARM_UPSTREAM_BOARD"] = str(board_path)

            stage_results = _run_stage_processes(
                swarm_id=swarm_id,
                stage_idx=stage_idx,
                stage_seats=stage_specs,
                out_dir=out_dir,
                logger=logger,
                deadline=deadline,
                interrupted_ref=interrupted_ref,
                extra_env=extra_env,
            )
            results.update(stage_results)

            if flow is not None:
                for spec in stage_specs:
                    log_path = out_dir / _safe_log_filename(spec.seat_id)
                    raw_out = log_path.read_text(encoding="utf-8", errors="replace") if log_path.exists() else ""
                    # Explicit speaker attribution envelope prevents cross-talk across stages.
                    upstream_board.append(
                        {
                            "stage": str(stage_idx),
                            "seat_id": spec.seat_id,
                            "role": spec.role,
                            "attribution": f"[{spec.seat_id} ({spec.role})]",
                            "output": redact_secrets(raw_out[-32768:]),
                        }
                    )
                    if spec.under_test and stage_results[spec.seat_id].status != "succeeded":
                        stage_failed = True

        if interrupted_ref[0] is not None:
            logger.emit("signal_received", {"swarm_id": swarm_id, "signal": interrupted_ref[0]})

        # Run legion grading commands for succeeded under_test seats.
        ordered_results: list[SeatResult] = []
        for spec in scheduled_seats:
            res = results[spec.seat_id]
            if spec.grade_command and res.under_test and res.status == "succeeded" and interrupted_ref[0] is None:
                try:
                    gproc = subprocess.run(
                        spec.grade_command,
                        cwd=spec.cwd,
                        capture_output=True,
                        text=True,
                        timeout=300,
                    )
                    res.grade_passed = gproc.returncode == 0
                    res.grade_score = _parse_grade_score(gproc.stdout)
                except subprocess.TimeoutExpired:
                    res.grade_passed = False
                    res.grade_score = None
                    logger.emit("grade_timeout", {"swarm_id": swarm_id, "seat_id": spec.seat_id})
                logger.emit(
                    "grade",
                    {
                        "swarm_id": swarm_id,
                        "seat_id": spec.seat_id,
                        "passed": res.grade_passed,
                        "score": res.grade_score,
                    },
                )
            ordered_results.append(res)

        winner = select_legion_winner(ordered_results)
        summary: dict[str, Any] = {
            "mode": "flow" if flow is not None else "swarm",
            "swarm_id": swarm_id,
            "flow": flow,
            "interrupted": interrupted_ref[0] is not None,
            "winner_seat_id": winner.seat_id if winner else None,
            "usage": rollup_usage(ordered_results),
            "seats": [dataclasses.asdict(r) for r in ordered_results],
        }
        (out_dir / "summary.json").write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        export_atif_v2(summary, out_dir / "trajectory.atif.jsonl")
        logger.emit(
            "swarm_end",
            {"swarm_id": swarm_id, "winner_seat_id": summary["winner_seat_id"], "interrupted": summary["interrupted"]},
        )
        return summary
    finally:
        signal.signal(signal.SIGTERM, prev_term)
        signal.signal(signal.SIGINT, prev_int)


def run_council(
    swarm_id: str,
    lanes: list[SeatSpec],
    out_dir: Path,
    timeout_s: float = 1800.0,
    max_critical: int = 0,
    max_high: int = 0,
    max_medium: int = 0,
) -> dict[str, Any]:
    """Run Council-as-a-Judge lanes concurrently under one shared swarm_id and aggregate gate verdict."""
    summary = run_swarm(swarm_id=swarm_id, seats=lanes, out_dir=out_dir, timeout_s=timeout_s)
    seat_status_by_id = {s["seat_id"]: s["status"] for s in summary["seats"]}

    lane_verdicts: list[dict[str, Any]] = []
    for spec in lanes:
        log_path = out_dir / _safe_log_filename(spec.seat_id)
        log_text = log_path.read_text(encoding="utf-8", errors="replace") if log_path.exists() else ""
        parsed = parse_council_verdict(log_text)
        lane_verdicts.append(
            {
                "seat_id": spec.seat_id,
                "role": spec.role,
                "status": seat_status_by_id.get(spec.seat_id, "failed"),
                **parsed,
            }
        )

    council = aggregate_council_verdicts(
        lane_verdicts,
        max_critical=max_critical,
        max_high=max_high,
        max_medium=max_medium,
    )
    summary["mode"] = "council"
    summary["council"] = council
    (out_dir / "council_verdict.json").write_text(json.dumps(council, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    (out_dir / "summary.json").write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    export_atif_v2(summary, out_dir / "trajectory.atif.jsonl")
    EventLogger(out_dir / "events.atif-e.jsonl").emit(
        "council_verdict",
        {"swarm_id": swarm_id, "verdict": council["verdict"], "passed": council["passed"], "totals": council["totals"]},
    )
    return summary


def validate_grid_plan(
    swarm_id: str,
    matrix: dict[str, list[Any]],
    command_template: list[str],
    *,
    grade_command_template: list[str] | None = None,
    cwd: str = ".",
    max_concurrency: int = 4,
    timeout_s: float = 1800.0,
) -> list[dict[str, str]]:
    """Compile-once validation for Grid / Matrix sweeps before spawning any cells."""
    if not swarm_id or not swarm_id.strip():
        raise ValueError("swarm_id must be a non-empty string")
    if not matrix:
        raise ValueError("matrix must not be empty")
    if not command_template or not all(isinstance(arg, str) and arg != "" for arg in command_template):
        raise ValueError("command_template must be a non-empty list of strings")
    if grade_command_template is not None and (
        not grade_command_template or not all(isinstance(arg, str) and arg != "" for arg in grade_command_template)
    ):
        raise ValueError("grade_command_template must be a non-empty list of strings")
    if not Path(cwd).is_dir():
        raise ValueError(f"cwd does not exist: {cwd!r}")
    if not isinstance(max_concurrency, int) or isinstance(max_concurrency, bool) or max_concurrency < 1:
        raise ValueError(f"max_concurrency must be an int >= 1, got {max_concurrency!r}")
    if not math.isfinite(timeout_s) or timeout_s <= 0:
        raise ValueError(f"timeout_s must be finite and > 0, got {timeout_s!r}")

    keys = list(matrix.keys())
    value_lists: list[list[str]] = []
    for k in keys:
        vals = matrix[k]
        if not isinstance(vals, list) or not vals:
            raise ValueError(f"matrix axis {k!r} must be a non-empty list")
        value_lists.append([str(v) for v in vals])

    formatter = string.Formatter()
    allowed_keys = set(keys) | {"cell_id", "cell_index"}
    for tmpl_name, tmpl in (("command_template", command_template), ("grade_command_template", grade_command_template or [])):
        for token in tmpl:
            for _, field_name, _, _ in formatter.parse(token):
                if field_name is not None and field_name not in allowed_keys:
                    raise ValueError(f"{tmpl_name} references unknown placeholder {field_name!r}")

    cells: list[dict[str, str]] = []
    for idx, combo in enumerate(itertools.product(*value_lists)):
        cell = dict(zip(keys, combo))
        cell_slug = "_".join(f"{k}-{v}" for k, v in cell.items())
        cleaned = "".join(c if c.isalnum() or c in "._-" else "_" for c in cell_slug)
        cell["cell_index"] = str(idx)
        cell["cell_id"] = f"cell-{idx:03d}-{cleaned[:64]}"
        cells.append(cell)
    return cells


def run_grid(
    swarm_id: str,
    matrix: dict[str, list[Any]],
    command_template: list[str],
    out_dir: Path,
    *,
    grade_command_template: list[str] | None = None,
    cwd: str = ".",
    env: dict[str, str] | None = None,
    max_concurrency: int = 4,
    timeout_s: float = 1800.0,
) -> dict[str, Any]:
    """Execute a Cartesian-product matrix sweep with bounded concurrency and ATIF v2.0 export."""
    cells = validate_grid_plan(
        swarm_id=swarm_id,
        matrix=matrix,
        command_template=command_template,
        grade_command_template=grade_command_template,
        cwd=cwd,
        max_concurrency=max_concurrency,
        timeout_s=timeout_s,
    )

    out_dir.mkdir(parents=True, exist_ok=True)
    logger = EventLogger(out_dir / "events.atif-e.jsonl")
    logger.emit(
        "grid_start",
        {"swarm_id": swarm_id, "cell_count": len(cells), "max_concurrency": max_concurrency},
    )

    pending = list(cells)
    active: dict[str, tuple[dict[str, str], subprocess.Popen[bytes], float, IO[bytes]]] = {}
    results_by_id: dict[str, SeatResult] = {}
    interrupted_ref: list[int | None] = [None]

    def _handle_signal(signum: int, _frame: Any) -> None:
        interrupted_ref[0] = signum

    prev_term = signal.signal(signal.SIGTERM, _handle_signal)
    prev_int = signal.signal(signal.SIGINT, _handle_signal)

    try:
        deadline = time.monotonic() + timeout_s
        while (pending or active) and interrupted_ref[0] is None:
            if time.monotonic() > deadline:
                logger.emit("grid_timeout", {"swarm_id": swarm_id, "timeout_s": timeout_s})
                break

            while pending and len(active) < max_concurrency:
                cell = pending.pop(0)
                cell_id = cell["cell_id"]
                cmd = [tok.format_map(cell) for tok in command_template]
                proc_env = os.environ.copy()
                if env:
                    proc_env.update(env)
                proc_env["MALIBU_SWARM_ID"] = swarm_id
                proc_env["MALIBU_SEAT_ID"] = cell_id
                for k, v in cell.items():
                    proc_env[f"MALIBU_GRID_{k.upper()}"] = v
                log_fh = (out_dir / _safe_log_filename(cell_id)).open("wb")
                try:
                    proc = subprocess.Popen(
                        cmd,
                        cwd=cwd,
                        env=proc_env,
                        stdout=log_fh,
                        stderr=subprocess.STDOUT,
                        start_new_session=True,
                    )
                except Exception:
                    log_fh.close()
                    raise
                active[cell_id] = (cell, proc, time.monotonic(), log_fh)
                logger.emit("seat_start", {"swarm_id": swarm_id, "seat_id": cell_id, "cell": cell})

            finished: list[str] = []
            for cell_id, (_cell, proc, started_at, _log_fh) in active.items():
                code = proc.poll()
                if code is not None:
                    finished.append(cell_id)
                    status = "succeeded" if code == 0 else "failed"
                    results_by_id[cell_id] = SeatResult(
                        seat_id=cell_id,
                        under_test=True,
                        status=status,
                        exit_code=code,
                        duration_s=round(time.monotonic() - started_at, 3),
                    )
                    logger.emit("seat_end", {"swarm_id": swarm_id, "seat_id": cell_id, "status": status, "exit_code": code})
            for cid in finished:
                _, _, _, done_fh = active.pop(cid)
                done_fh.close()
            if active:
                time.sleep(0.05)

        for cell_id, (_cell, proc, started_at, log_fh) in list(active.items()):
            terminate_process_group(proc)
            log_fh.close()
            status = "cancelled" if interrupted_ref[0] is not None else "timed_out"
            results_by_id[cell_id] = SeatResult(
                seat_id=cell_id,
                under_test=True,
                status=status,
                exit_code=proc.returncode,
                duration_s=round(time.monotonic() - started_at, 3),
            )
            logger.emit("seat_end", {"swarm_id": swarm_id, "seat_id": cell_id, "status": status, "exit_code": proc.returncode})
            active.pop(cell_id, None)

        for cell in pending:
            cell_id = cell["cell_id"]
            results_by_id[cell_id] = SeatResult(
                seat_id=cell_id,
                under_test=True,
                status="skipped",
                exit_code=None,
                duration_s=0.0,
            )

        ordered_results: list[SeatResult] = []
        cell_rows: list[dict[str, Any]] = []
        for cell in cells:
            cell_id = cell["cell_id"]
            res = results_by_id[cell_id]
            if grade_command_template and res.status == "succeeded" and interrupted_ref[0] is None:
                gcmd = [tok.format_map(cell) for tok in grade_command_template]
                try:
                    gproc = subprocess.run(gcmd, cwd=cwd, capture_output=True, text=True, timeout=300)
                    res.grade_passed = gproc.returncode == 0
                    res.grade_score = _parse_grade_score(gproc.stdout)
                except subprocess.TimeoutExpired:
                    res.grade_passed = False
                    res.grade_score = None
                logger.emit(
                    "grade",
                    {"swarm_id": swarm_id, "seat_id": cell_id, "passed": res.grade_passed, "score": res.grade_score},
                )
            ordered_results.append(res)
            cell_rows.append({"cell": cell, **dataclasses.asdict(res)})

        winner = select_legion_winner(ordered_results)
        summary: dict[str, Any] = {
            "mode": "grid",
            "swarm_id": swarm_id,
            "interrupted": interrupted_ref[0] is not None,
            "cell_count": len(cells),
            "succeeded_count": sum(1 for r in ordered_results if r.status == "succeeded"),
            "winner_seat_id": winner.seat_id if winner else None,
            "usage": rollup_usage(ordered_results),
            "seats": [dataclasses.asdict(r) for r in ordered_results],
            "cells": cell_rows,
        }
        (out_dir / "grid_summary.json").write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        (out_dir / "summary.json").write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        export_atif_v2(summary, out_dir / "trajectory.atif.jsonl")
        logger.emit("grid_end", {"swarm_id": swarm_id, "winner_seat_id": summary["winner_seat_id"], "interrupted": summary["interrupted"]})
        return summary
    finally:
        for cell_id, (_cell, proc, _started_at, log_fh) in list(active.items()):
            terminate_process_group(proc)
            log_fh.close()
            active.pop(cell_id, None)
        signal.signal(signal.SIGTERM, prev_term)
        signal.signal(signal.SIGINT, prev_int)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        description="MacProvider Swarm Riding harness (legion, flow DAG, council-as-a-judge, grid sweep, ATIF v2.0)"
    )
    parser.add_argument("--config", required=True, help="JSON config defining swarm_id, mode, seats/matrix, and options")
    parser.add_argument("--out-dir", required=True, help="Output directory for events, summary, and trajectory.atif.jsonl")
    parser.add_argument(
        "--mode",
        choices=("auto", "swarm", "council", "grid"),
        default="auto",
        help="Execution mode (defaults to config['mode'] or 'swarm')",
    )
    args = parser.parse_args(argv)

    cfg = json.loads(Path(args.config).read_text(encoding="utf-8"))
    mode = cfg.get("mode", "swarm") if args.mode == "auto" else args.mode
    out_dir = Path(args.out_dir)
    timeout_s = float(cfg.get("timeout_s", 1800.0))

    if mode == "grid":
        summary = run_grid(
            swarm_id=cfg["swarm_id"],
            matrix=cfg["matrix"],
            command_template=cfg["command_template"],
            out_dir=out_dir,
            grade_command_template=cfg.get("grade_command_template"),
            cwd=cfg.get("cwd", "."),
            env=cfg.get("env"),
            max_concurrency=int(cfg.get("max_concurrency", 4)),
            timeout_s=timeout_s,
        )
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0

    seats = [SeatSpec(**s) for s in cfg["seats"]]
    if mode == "council":
        thresholds = cfg.get("thresholds", {})
        summary = run_council(
            swarm_id=cfg["swarm_id"],
            lanes=seats,
            out_dir=out_dir,
            timeout_s=timeout_s,
            max_critical=int(thresholds.get("critical", 0)),
            max_high=int(thresholds.get("high", 0)),
            max_medium=int(thresholds.get("medium", 0)),
        )
        print(json.dumps(summary, indent=2, sort_keys=True))
        return 0 if summary["council"]["passed"] else 1

    summary = run_swarm(
        swarm_id=cfg["swarm_id"],
        seats=seats,
        out_dir=out_dir,
        timeout_s=timeout_s,
        flow=cfg.get("flow"),
    )
    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
