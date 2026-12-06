# ADR-001: One Canonical Path

- **Status:** Accepted
- **Scope:** All golden user paths in `golden/registry.json`

## Law

Every golden user flow (signup/auth, provider onboarding, inference loop,
billing/settlement, provider payouts, receipt verification, trust pools) has
exactly **one canonical execution path**.

Do not add shadow endpoints, duplicate route handlers, or parallel bypass flows
for a concept already owned by a golden path. When a second surface needs the
same behavior (for example, `/v1/privacy-class/directory` and
`/v1/privacy-class/directory/log`), route both through one shared canonical
handler and delete the duplicate.

## Enforcement

- `golden/registry.json` registers the single canonical entry points and owner
  files for each golden path.
- `scripts/golden/lint_guards.py` fails CI if removed duplicate path helpers
  (such as `withWalletSessionCORS` or `githubAuthURL`) are re-introduced.
- **Fix on failure:** Route callers through the canonical owner named in the
  linter error message and delete the duplicate implementation.
