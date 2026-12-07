# Architecture Decision Records (Core Laws)

These ADRs state the binding architectural laws for MacProvider. Every law is
enforced mechanically by `scripts/golden/lint_guards.py`,
`scripts/golden/verify_specs.py`, `scripts/golden/check_drift_lock.py`, and the
required `golden-paths` CI job.

| ADR | Title | Enforcement |
|---|---|---|
| [ADR-001](ADR-001-one-canonical-path.md) | One Canonical Path | `scripts/golden/lint_guards.py` + `golden/registry.json` |
| [ADR-002](ADR-002-one-owner-per-concept.md) | One Owner Per Concept | `scripts/golden/lint_guards.py` + `.golangci.yml` |
| [ADR-003](ADR-003-golden-paths-require-proof.md) | Golden Paths Change Only With Proofs Passing | `scripts/golden/verify_specs.py`, `check_drift_lock.py`, `run_affected.py` |
| [ADR-004](ADR-004-unbypassable-guards.md) | Unbypassable Linter and CI Guards | `scripts/golden/lint_guards.py` + required `golden-paths` CI job |
