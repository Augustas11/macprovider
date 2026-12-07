# ADR-004: Unbypassable Linter and CI Guards

- **Status:** Accepted
- **Scope:** Golden-path code, golden tests, guard scripts, lint configs, and CI workflows

## Law

No agent or contributor may silence, skip, or weaken the golden-path guards:

1. **No disable comments:** `//nolint`, `// nolint`, `# noqa`, `# type: ignore`,
   `eslint-disable`, `oxlint-disable`, and `swiftlint:disable` are forbidden in
   golden-path owner files, golden tests, and guard scripts.
2. **No skipped golden tests:** `t.Skip`, `t.Skipf`, `t.SkipNow`,
   `@unittest.skip`, and `skipTest` are forbidden in `golden_paths_e2e_test.go`,
   `golden_db_trace_test.go`, `golden_fuzz_test.go`, and
   `scripts/tests/test_golden_guards.py`.
3. **No bypass flags or error swallowing:** `--no-verify`, `SKIP_GOLDEN`,
   `BYPASS_GOLDEN`, `continue-on-error: true` on the `golden-paths` CI job, and
   `|| true` wrapping golden commands are forbidden.
4. **Protected guard files:** `golden/registry.json`, `golden/drift-lock.json`,
   `scripts/golden/*`, `docs/adrs/*`, `.golangci.yml`, and
   `.github/workflows/ci.yml` are protected paths. Editing any of them triggers
   the full golden-path suite plus guard self-tests.

## Enforcement

- `scripts/golden/lint_guards.py` runs unconditionally on every PR inside the
  required `golden-paths` CI job (which is listed in `ci-required`).
- `scripts/tests/test_golden_guards.py` proves every rule catches real
  violations.
- **Fix on failure:** Remove the disable comment, skip call, or bypass flag and
  fix the underlying issue.
