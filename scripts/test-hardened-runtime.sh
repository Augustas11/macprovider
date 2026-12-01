#!/usr/bin/env bash
# Regression tests for scripts/check-hardened-runtime.sh (SPEC-049, Related: #2552).
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
checker="$root/scripts/check-hardened-runtime.sh"
verifier="$root/scripts/verify-malibu-release-artifacts.sh"
acceptance="$root/scripts/sign-acceptance-candidate.sh"

fail() {
  printf '[test-hardened-runtime] ERROR: %s\n' "$*" >&2
  exit 1
}

[[ -x "$checker" ]] || fail "check-hardened-runtime.sh must be executable"
bash -n "$checker" || fail "check-hardened-runtime.sh failed syntax check"
grep -Fq "check-hardened-runtime.sh" "$verifier" ||
  fail "verify-malibu-release-artifacts.sh must invoke check-hardened-runtime.sh"
grep -Fq "check-hardened-runtime.sh" "$acceptance" ||
  fail "sign-acceptance-candidate.sh must invoke check-hardened-runtime.sh"

# Behavioural proof against throwaway ad-hoc binaries (macOS hosts only).
if command -v codesign >/dev/null 2>&1; then
  work="$(mktemp -d "${TMPDIR:-/tmp}/hardened-runtime-test.XXXXXX")"
  trap 'rm -rf "$work"' EXIT

  # 1. Hardened runtime without forbidden entitlements MUST pass.
  cp /usr/bin/true "$work/hardened"
  codesign --force --options runtime --sign - "$work/hardened" >/dev/null 2>&1 ||
    fail "could not sign hardened probe binary"
  bash "$checker" "$work/hardened" || fail "hardened binary without get-task-allow must pass"

  # 2. Binary without CS_RUNTIME MUST fail.
  cp /usr/bin/true "$work/no-runtime"
  codesign --force --sign - "$work/no-runtime" >/dev/null 2>&1 ||
    fail "could not sign non-hardened probe binary"
  if bash "$checker" "$work/no-runtime" 2>/dev/null; then
    fail "binary without CS_RUNTIME must be rejected"
  fi

  # 3. Hardened binary with get-task-allow=true MUST fail.
  cat > "$work/gta-true.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.get-task-allow</key><true/></dict></plist>
PLIST
  cp /usr/bin/true "$work/gta-true"
  codesign --force --options runtime --entitlements "$work/gta-true.plist" --sign - "$work/gta-true" >/dev/null 2>&1 ||
    fail "could not sign get-task-allow probe binary"
  if bash "$checker" "$work/gta-true" 2>/dev/null; then
    fail "binary with get-task-allow=true must be rejected"
  fi

  # 4. Hardened binary with disable-library-validation=true MUST fail.
  cat > "$work/dlv-true.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.cs.disable-library-validation</key><true/></dict></plist>
PLIST
  cp /usr/bin/true "$work/dlv-true"
  codesign --force --options runtime --entitlements "$work/dlv-true.plist" --sign - "$work/dlv-true" >/dev/null 2>&1 ||
    fail "could not sign disable-library-validation probe binary"
  if bash "$checker" "$work/dlv-true" 2>/dev/null; then
    fail "binary with disable-library-validation=true must be rejected"
  fi

  # 5. Hardened binary with get-task-allow=false MUST pass.
  cat > "$work/gta-false.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>com.apple.security.get-task-allow</key><false/></dict></plist>
PLIST
  cp /usr/bin/true "$work/gta-false"
  codesign --force --options runtime --entitlements "$work/gta-false.plist" --sign - "$work/gta-false" >/dev/null 2>&1 ||
    fail "could not sign get-task-allow=false probe binary"
  bash "$checker" "$work/gta-false" || fail "hardened binary with get-task-allow=false must pass"
fi

printf '[test-hardened-runtime] ok\n'
