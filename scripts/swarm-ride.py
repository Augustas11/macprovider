#!/usr/bin/env python3
"""Swarm Riding harness for MacProvider engineering campaigns (Related: #2579).

Implements four dogfooded patterns from Harbor PR #4299 (legion), ATIF v2.0
(#4134), and olamlabs/harbor-multiagent:
  1. under_test vs. supporting-seat lifecycle with process-group cleanup.
  2. Best-of-N (legion) candidate grading and deterministic tie-breaking.
  3. Fail-closed usage/cost rollup (complete_total_tokens is None if any seat
     has usage_complete=False).
  4. Append-only NDJSON event log (events.atif-e.jsonl) with SIGTERM flush.
"""

from __future__ import annotations

import argparse
import dataclasses
import json
import math
import os
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path
from typing import Any, IO


@dataclasses.dataclass
class SeatSpec:
    seat_id: str
    command: list[str]
    cwd: str = "."
    under_test: bool = True
    grade_command: list[str] | None = None
    env: dict[str, str] = dataclasses.field(default_factory=dict)


@dataclasses.dataclass
class SeatResult:
    seat_id: str
    under_test: bool
    status: str  # succeeded | failed | cancelled | timed_out
    exit_code: int | None
    duration_s: float
    grade_passed: bool | None = None
    grade_score: float | None = None
    prompt_tokens: int | None = None
    cached_prompt_tokens: int | None = None
    completion_tokens: int | None = None
    usage_complete: bool = False


class EventLogger:
    """Append-only ATIF v2.0-style NDJSON event writer."""

    def __init__(self, path: Path) -> None:
        self.path = path
        self.path.parent.mkdir(parents=True, exist_ok=True)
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
        with self.path.open("a", encoding="utf-8") as f:
            f.write(json.dumps(row, sort_keys=True) + "\n")
            f.flush()


class _NoRedirectHandler(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, req: Any, fp: Any, code: int, msg: str, headers: Any, newurl: str) -> None:
        return None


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


def run_swarm(
    swarm_id: str,
    seats: list[SeatSpec],
    out_dir: Path,
    timeout_s: float = 1800.0,
) -> dict[str, Any]:
    """Run all seats concurrently, cancel supporting seats once under_test finish, and grade."""
    seen_ids: set[str] = set()
    for spec in seats:
        if not spec.seat_id or spec.seat_id in seen_ids:
            raise ValueError(f"duplicate or empty seat_id: {spec.seat_id!r}")
        seen_ids.add(spec.seat_id)

    out_dir.mkdir(parents=True, exist_ok=True)
    logger = EventLogger(out_dir / "events.atif-e.jsonl")
    logger.emit("swarm_start", {"swarm_id": swarm_id, "seat_count": len(seats)})

    procs: dict[str, tuple[SeatSpec, subprocess.Popen[bytes], float, IO[bytes]]] = {}
    results: dict[str, SeatResult] = {}
    interrupted_signal: int | None = None

    def _handle_signal(signum: int, _frame: Any) -> None:
        nonlocal interrupted_signal
        interrupted_signal = signum

    prev_term = signal.signal(signal.SIGTERM, _handle_signal)
    prev_int = signal.signal(signal.SIGINT, _handle_signal)

    try:
        start_all = time.monotonic()
        for spec in seats:
            env = os.environ.copy()
            env.update(spec.env)
            env["MALIBU_SWARM_ID"] = swarm_id
            env["MALIBU_SEAT_ID"] = spec.seat_id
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
            logger.emit("seat_start", {"swarm_id": swarm_id, "seat_id": spec.seat_id, "under_test": spec.under_test})

        under_test_ids = {s.seat_id for s in seats if s.under_test}
        while procs and interrupted_signal is None:
            if time.monotonic() - start_all > timeout_s:
                logger.emit("swarm_timeout", {"swarm_id": swarm_id, "timeout_s": timeout_s})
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
                    )
                    logger.emit("seat_end", {"swarm_id": swarm_id, "seat_id": seat_id, "status": status, "exit_code": code})
            for sid in finished_now:
                _, _, _, done_log = procs.pop(sid)
                done_log.close()
            if under_test_ids and under_test_ids.issubset(results.keys()):
                break
            if procs:
                time.sleep(0.05)

        if interrupted_signal is not None:
            logger.emit("signal_received", {"swarm_id": swarm_id, "signal": interrupted_signal})

        # Cleanly terminate any remaining supporting or timed-out/interrupted seats.
        for seat_id, (spec, proc, started_at, log_fh) in list(procs.items()):
            terminate_process_group(proc)
            log_fh.close()
            status = (
                "cancelled"
                if (interrupted_signal is not None or not spec.under_test)
                else "timed_out"
            )
            results[seat_id] = SeatResult(
                seat_id=seat_id,
                under_test=spec.under_test,
                status=status,
                exit_code=proc.returncode,
                duration_s=round(time.monotonic() - started_at, 3),
            )
            logger.emit("seat_end", {"swarm_id": swarm_id, "seat_id": seat_id, "status": status, "exit_code": proc.returncode})
            procs.pop(seat_id, None)

        # Run legion grading commands for succeeded under_test seats.
        ordered_results: list[SeatResult] = []
        for spec in seats:
            res = results[spec.seat_id]
            if spec.grade_command and res.under_test and res.status == "succeeded" and interrupted_signal is None:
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
        summary = {
            "swarm_id": swarm_id,
            "interrupted": interrupted_signal is not None,
            "winner_seat_id": winner.seat_id if winner else None,
            "usage": rollup_usage(ordered_results),
            "seats": [dataclasses.asdict(r) for r in ordered_results],
        }
        (out_dir / "summary.json").write_text(json.dumps(summary, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        logger.emit("swarm_end", {"swarm_id": swarm_id, "winner_seat_id": summary["winner_seat_id"], "interrupted": summary["interrupted"]})
        return summary
    finally:
        for seat_id, (_spec, proc, _started_at, log_fh) in list(procs.items()):
            terminate_process_group(proc)
            log_fh.close()
            procs.pop(seat_id, None)
        signal.signal(signal.SIGTERM, prev_term)
        signal.signal(signal.SIGINT, prev_int)


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="MacProvider Swarm Riding harness (legion + under_test + ATIF-e)")
    parser.add_argument("--config", required=True, help="JSON config defining swarm_id, timeout_s, and seats")
    parser.add_argument("--out-dir", required=True, help="Output directory for events.atif-e.jsonl and summary.json")
    args = parser.parse_args(argv)

    cfg = json.loads(Path(args.config).read_text(encoding="utf-8"))
    seats = [SeatSpec(**s) for s in cfg["seats"]]
    summary = run_swarm(
        swarm_id=cfg["swarm_id"],
        seats=seats,
        out_dir=Path(args.out_dir),
        timeout_s=float(cfg.get("timeout_s", 1800.0)),
    )
    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
