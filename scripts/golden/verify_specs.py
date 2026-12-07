#!/usr/bin/env python3
"""Exhaustive BFS state-machine formal verifier for MacProvider golden paths.

Checks:
  1. Every golden/specs/<id>.spec.json:
     - All reachable states stay inside declared variable domains.
     - All safety invariants hold across 100% of reachable states.
     - No unexpected deadlocks outside declared terminal_states.
  2. Every golden/specs/<id>.broken.json:
     - MUST fail an invariant check with a concrete counterexample trace.
       If a broken config passes, verification FAILS (proves the checker
       catches real state-machine bugs).
  3. Optional --verify-trace <spec.json> <trace.jsonl>:
     - Verifies real DB write traces recorded by Go tests against the formal spec.

Zero external dependencies (Python 3 stdlib only). Runs identically on macOS
and Linux CI.
"""

from __future__ import annotations

import argparse
import ast
import copy
import json
import sys
from collections import deque
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
REGISTRY_PATH = REPO_ROOT / "golden" / "registry.json"


class SafeExprError(ValueError):
    pass


def eval_expr(expr: str, env: dict[str, Any]) -> Any:
    """Safely evaluate a declarative spec expression over state variables."""
    tree = ast.parse(expr, mode="eval")
    return _eval_node(tree.body, env)


def _eval_node(node: ast.AST, env: dict[str, Any]) -> Any:
    if isinstance(node, ast.Constant):
        return node.value
    if isinstance(node, ast.Name):
        if node.id in env:
            return env[node.id]
        raise SafeExprError(f"unknown state variable: {node.id}")
    if isinstance(node, ast.List):
        return [_eval_node(e, env) for e in node.elts]
    if isinstance(node, ast.Tuple):
        return tuple(_eval_node(e, env) for e in node.elts)
    if isinstance(node, ast.Set):
        return {_eval_node(e, env) for e in node.elts}
    if isinstance(node, ast.UnaryOp):
        operand = _eval_node(node.operand, env)
        if isinstance(node.op, ast.Not):
            return not operand
        if isinstance(node.op, ast.USub):
            return -operand
        raise SafeExprError(f"unsupported unary op: {type(node.op).__name__}")
    if isinstance(node, ast.BoolOp):
        if isinstance(node.op, ast.And):
            for v in node.values:
                if not _eval_node(v, env):
                    return False
            return True
        if isinstance(node.op, ast.Or):
            for v in node.values:
                if _eval_node(v, env):
                    return True
            return False
        raise SafeExprError(f"unsupported bool op: {type(node.op).__name__}")
    if isinstance(node, ast.BinOp):
        left = _eval_node(node.left, env)
        right = _eval_node(node.right, env)
        if isinstance(node.op, ast.Add):
            return left + right
        if isinstance(node.op, ast.Sub):
            return left - right
        raise SafeExprError(f"unsupported bin op: {type(node.op).__name__}")
    if isinstance(node, ast.Compare):
        left = _eval_node(node.left, env)
        for op, comp in zip(node.ops, node.comparators):
            right = _eval_node(comp, env)
            if isinstance(op, ast.Eq):
                ok = left == right
            elif isinstance(op, ast.NotEq):
                ok = left != right
            elif isinstance(op, ast.Lt):
                ok = left < right
            elif isinstance(op, ast.LtE):
                ok = left <= right
            elif isinstance(op, ast.Gt):
                ok = left > right
            elif isinstance(op, ast.GtE):
                ok = left >= right
            elif isinstance(op, ast.In):
                ok = left in right
            elif isinstance(op, ast.NotIn):
                ok = left not in right
            else:
                raise SafeExprError(f"unsupported compare op: {type(op).__name__}")
            if not ok:
                return False
            left = right
        return True
    raise SafeExprError(f"unsupported AST node: {type(node).__name__}")


def state_key(state: dict[str, Any], var_names: list[str]) -> tuple[Any, ...]:
    return tuple(state[k] for k in var_names)


def check_spec(spec: dict[str, Any], max_states: int = 50000) -> dict[str, Any]:
    """Exhaustively model-check a declarative state-machine spec."""
    variables: dict[str, list[Any]] = spec["variables"]
    var_names = sorted(variables.keys())
    initial = dict(spec["initial"])
    actions = spec["actions"]
    invariants = spec["invariants"]
    terminal_guards = spec.get("terminal_states", [])

    if set(initial.keys()) != set(var_names):
        return {
            "ok": False,
            "error": f"initial state keys {sorted(initial.keys())} != variables {var_names}",
            "states_explored": 0,
            "transitions_explored": 0,
        }

    queue: deque[tuple[dict[str, Any], list[tuple[str, dict[str, Any]]]]] = deque()
    init_k = state_key(initial, var_names)
    visited: set[tuple[Any, ...]] = {init_k}
    queue.append((initial, [("INIT", initial)]))

    transitions = 0

    while queue:
        state, trace = queue.popleft()

        # Domain check
        for v in var_names:
            if state[v] not in variables[v]:
                return {
                    "ok": False,
                    "violation": "domain_violation",
                    "detail": f"variable {v}={state[v]!r} outside domain {variables[v]!r}",
                    "trace": trace,
                    "states_explored": len(visited),
                    "transitions_explored": transitions,
                }

        # Safety invariants check
        for inv in invariants:
            if not eval_expr(inv["expr"], state):
                return {
                    "ok": False,
                    "violation": inv["name"],
                    "detail": inv.get("description", inv["expr"]),
                    "expr": inv["expr"],
                    "trace": trace,
                    "states_explored": len(visited),
                    "transitions_explored": transitions,
                }

        enabled_count = 0
        for act in actions:
            guard = act.get("guard", "True")
            if not eval_expr(guard, state):
                continue
            enabled_count += 1
            transitions += 1
            next_state = dict(state)
            for k, expr in act["updates"].items():
                if k not in variables:
                    return {
                        "ok": False,
                        "violation": "unknown_variable_update",
                        "detail": f"action {act['name']} updates unknown variable {k}",
                        "trace": trace,
                        "states_explored": len(visited),
                        "transitions_explored": transitions,
                    }
                next_state[k] = eval_expr(expr, state)
            nk = state_key(next_state, var_names)
            if nk not in visited:
                if len(visited) >= max_states:
                    return {
                        "ok": False,
                        "violation": "state_space_limit",
                        "detail": f"exceeded max_states={max_states}",
                        "states_explored": len(visited),
                        "transitions_explored": transitions,
                    }
                visited.add(nk)
                queue.append((next_state, trace + [(act["name"], next_state)]))

        # Deadlock freedom check for non-terminal states
        if enabled_count == 0:
            is_terminal = any(eval_expr(tg, state) for tg in terminal_guards)
            if not is_terminal:
                return {
                    "ok": False,
                    "violation": "unexpected_deadlock",
                    "detail": f"non-terminal state has no enabled actions: {state}",
                    "trace": trace,
                    "states_explored": len(visited),
                    "transitions_explored": transitions,
                }

    return {
        "ok": True,
        "states_explored": len(visited),
        "transitions_explored": transitions,
    }


def apply_broken_overlay(base_spec: dict[str, Any], broken: dict[str, Any]) -> dict[str, Any]:
    merged = copy.deepcopy(base_spec)
    overrides = {a["name"]: a for a in broken.get("override_actions", [])}
    new_actions = []
    for act in merged["actions"]:
        if act["name"] in overrides:
            new_actions.append(overrides.pop(act["name"]))
        else:
            new_actions.append(act)
    for remaining in overrides.values():
        new_actions.append(remaining)
    new_actions.extend(broken.get("extra_actions", []))
    merged["actions"] = new_actions
    return merged


def verify_trace_file(spec_path: Path, trace_path: Path) -> tuple[bool, list[str]]:
    """Verify a JSONL trace of real DB writes against the formal spec."""
    spec = json.loads(spec_path.read_text(encoding="utf-8"))
    actions_by_name = {a["name"]: a for a in spec["actions"]}
    variables = spec["variables"]
    invariants = spec["invariants"]
    errors: list[str] = []

    lines = [ln.strip() for ln in trace_path.read_text(encoding="utf-8").splitlines() if ln.strip()]
    if not lines:
        return False, [f"trace file {trace_path} is empty"]

    prev_after: dict[str, Any] | None = None
    for idx, line in enumerate(lines, start=1):
        rec = json.loads(line)
        act_name = rec["action"]
        before = rec["before"]
        after = rec["after"]

        if idx == 1:
            for k in variables:
                if before.get(k) != spec["initial"].get(k):
                    errors.append(
                        f"step 1 ({act_name}): initial state mismatch before.{k}={before.get(k)!r} != spec.initial.{k}={spec['initial'].get(k)!r}"
                    )
        elif prev_after is not None:
            for k in variables:
                if before.get(k) != prev_after.get(k):
                    errors.append(
                        f"step {idx} ({act_name}): state discontinuity before.{k}={before.get(k)!r} != prev step after.{k}={prev_after.get(k)!r}"
                    )
        prev_after = after

        if act_name not in actions_by_name:
            errors.append(f"step {idx}: unknown action {act_name!r} in spec {spec['id']}")
            continue

        act = actions_by_name[act_name]

        # Check domains and invariants on before state
        for v, dom in variables.items():
            if before.get(v) not in dom:
                errors.append(f"step {idx} ({act_name}): before.{v}={before.get(v)!r} outside domain {dom!r}")
        for inv in invariants:
            if not eval_expr(inv["expr"], before):
                errors.append(f"step {idx} ({act_name}): before state violates invariant {inv['name']}: {before}")

        # Check guard
        guard = act.get("guard", "True")
        if not eval_expr(guard, before):
            errors.append(f"step {idx} ({act_name}): guard {guard!r} is FALSE for before state {before}")
            continue

        # Compute expected next state
        expected = dict(before)
        for k, expr in act["updates"].items():
            expected[k] = eval_expr(expr, before)

        for k in variables:
            if after.get(k) != expected.get(k):
                errors.append(
                    f"step {idx} ({act_name}): DB after.{k}={after.get(k)!r} != spec expected {expected.get(k)!r}"
                )

        # Check invariants on after state
        for inv in invariants:
            if not eval_expr(inv["expr"], after):
                errors.append(f"step {idx} ({act_name}): after state violates invariant {inv['name']}: {after}")

    return len(errors) == 0, errors


def main() -> int:
    parser = argparse.ArgumentParser(description="Verify golden-path formal specs and broken configs.")
    parser.add_argument("--path-id", action="append", help="Verify only specific golden path ID(s).")
    parser.add_argument(
        "--verify-trace",
        nargs=2,
        metavar=("SPEC_JSON", "TRACE_JSONL"),
        help="Verify a recorded DB write trace JSONL against a formal spec.",
    )
    args = parser.parse_args()

    if args.verify_trace:
        spec_p = Path(args.verify_trace[0])
        trace_p = Path(args.verify_trace[1])
        ok, errs = verify_trace_file(spec_p, trace_p)
        if not ok:
            print(f"FAIL trace verification against {spec_p}:", file=sys.stderr)
            for e in errs:
                print(f"  - {e}", file=sys.stderr)
            print(
                f"Fix (ADR-003): align DB transition logic or update {spec_p} and re-run "
                f"`python3 scripts/golden/verify_specs.py`.",
                file=sys.stderr,
            )
            return 1
        print(f"PASS trace verification: {trace_p} conforms to {spec_p}")
        return 0

    registry = json.loads(REGISTRY_PATH.read_text(encoding="utf-8"))
    selected = set(args.path_id or [])
    known_ids = {entry["id"] for entry in registry["paths"]}
    unknown = sorted(selected - known_ids)
    if unknown:
        print(
            f"FAIL verify_specs: unknown --path-id value(s): {', '.join(unknown)}. "
            f"Known IDs: {', '.join(sorted(known_ids))}",
            file=sys.stderr,
        )
        return 1
    failures = 0

    for entry in registry["paths"]:
        pid = entry["id"]
        if selected and pid not in selected:
            continue

        spec_path = REPO_ROOT / entry["formal_spec"]
        broken_path = REPO_ROOT / entry["broken_config"]

        if not spec_path.exists():
            print(f"FAIL [{pid}]: missing formal spec {entry['formal_spec']}", file=sys.stderr)
            failures += 1
            continue
        if not broken_path.exists():
            print(f"FAIL [{pid}]: missing broken config {entry['broken_config']}", file=sys.stderr)
            failures += 1
            continue

        spec = json.loads(spec_path.read_text(encoding="utf-8"))
        res = check_spec(spec)
        if not res["ok"]:
            print(
                f"FAIL [{pid}] formal spec {entry['formal_spec']} violated {res.get('violation')}: "
                f"{res.get('detail')}",
                file=sys.stderr,
            )
            for step_act, step_st in res.get("trace", []):
                print(f"    {step_act}: {step_st}", file=sys.stderr)
            print(
                f"Fix (ADR-003): fix the state transition or invariant in {entry['formal_spec']} "
                f"and re-run `python3 scripts/golden/verify_specs.py --path-id {pid}`.",
                file=sys.stderr,
            )
            failures += 1
            continue

        broken_overlay = json.loads(broken_path.read_text(encoding="utf-8"))
        broken_spec = apply_broken_overlay(spec, broken_overlay)
        broken_res = check_spec(broken_spec)
        if broken_res["ok"]:
            print(
                f"FAIL [{pid}] broken config {entry['broken_config']} PASSED model checking! "
                f"A broken config MUST fail an invariant to prove the check catches bugs.",
                file=sys.stderr,
            )
            print(
                f"Fix (ADR-003): strengthen invariants in {entry['formal_spec']} or fix the "
                f"planted defect in {entry['broken_config']}.",
                file=sys.stderr,
            )
            failures += 1
            continue

        declared_invariants = {inv["name"] for inv in spec["invariants"]}
        expected_inv = broken_overlay.get("expected_violation")
        if not expected_inv or expected_inv not in declared_invariants:
            print(
                f"FAIL [{pid}] broken config {entry['broken_config']} must declare "
                f"`expected_violation` matching one of {sorted(declared_invariants)}.",
                file=sys.stderr,
            )
            failures += 1
            continue
        if broken_res.get("violation") != expected_inv:
            print(
                f"FAIL [{pid}] broken config {entry['broken_config']} triggered "
                f"{broken_res.get('violation')!r}, expected {expected_inv!r}.",
                file=sys.stderr,
            )
            failures += 1
            continue

        print(
            f"PASS [{pid}]: {res['states_explored']} states, {res['transitions_explored']} transitions "
            f"| broken config caught ({broken_res.get('violation')})"
        )

    if failures:
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
