# ADR-003: Golden Paths Change Only With Proofs Passing

- **Status:** Accepted
- **Scope:** Every golden path registered in `golden/registry.json`

## Law

A change to any file owned by a golden path may merge **only** when all five
proofs for that path pass:

1. **Formal state-machine verification:** `golden/specs/<id>.spec.json` passes
   exhaustive BFS model checking (all invariants hold, no unexpected deadlock).
2. **Broken-config proof:** `golden/specs/<id>.broken.json` fails model checking
   with its expected invariant violation (proving the checker catches real bugs).
3. **Drift lock:** `golden/drift-lock.json` matches `golden/registry.json` and
   every spec SHA-256; modifying modeled owner code requires reviewing and
   updating its formal spec in the same diff.
4. **DB write conformance:** For DB-writing paths, real SQLite write traces
   recorded by `TestGoldenDBTrace_*` conform to the formal spec.
5. **Boundary fuzz + seeded-DB E2E:** The path's `FuzzGolden*` seed suite and
   `TestGoldenPath_*_SeededDB` cross-service E2E test pass.

Changes that touch neither golden-path owner files nor `core_files` skip the
heavy path tests and stay fast. Changes to `core_files` run the full suite
across all 7 paths.

## Enforcement

- `scripts/golden/verify_specs.py`
- `scripts/golden/check_drift_lock.py`
- `scripts/golden/run_affected.py`
- Required `golden-paths` job in `.github/workflows/ci.yml`
- **Fix on failure:** Run `make golden-check` (or the exact command printed in
  the failure output), update the formal spec if state semantics changed, then
  run `python3 scripts/golden/check_drift_lock.py --update`.
