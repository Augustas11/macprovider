#!/usr/bin/env bash
# Non-interactive release gate verifying that signed macOS release binaries and
# Malibu.app bundles carry Hardened Runtime (CS_RUNTIME = 0x10000) and do not
# enable get-task-allow or library-validation/dyld-env relaxations (SPEC-049,
# Related: #2552).
#
# Usage:
#   bash scripts/check-hardened-runtime.sh <binary-or-app-bundle> [...]
set -euo pipefail

die() {
  printf '[check-hardened-runtime] ERROR: %s\n' "$*" >&2
  exit 1
}

if [[ "$#" -lt 1 ]]; then
  die "usage: $0 <binary-or-app-bundle> [...]"
fi

command -v codesign >/dev/null 2>&1 || die "codesign is required"
command -v python3 >/dev/null 2>&1 || die "python3 is required"

check_one() {
  local target="$1"
  [[ -e "$target" ]] || die "missing target: $target"

  local cs_info
  if ! cs_info="$(codesign -d -vvv "$target" 2>&1)"; then
    die "$target is not code-signed or codesign -d failed"
  fi

  local ents
  ents="$(mktemp "${TMPDIR:-/tmp}/hardened-runtime-ents.XXXXXX")"
  trap 'rm -f "${ents:-}"' RETURN

  if ! codesign -d --entitlements "$ents" --xml "$target" >/dev/null 2>&1; then
    : > "$ents"
    if codesign -d --entitlements "$ents" "$target" >/dev/null 2>&1; then
      if [[ -s "$ents" ]] && command -v plutil >/dev/null 2>&1; then
        plutil -convert xml1 "$ents" >/dev/null 2>&1 || true
      fi
    else
      : > "$ents"
    fi
  fi

  CS_INFO="$cs_info" python3 - "$target" "$ents" <<'PY'
import os
import pathlib
import plistlib
import re
import sys

target = sys.argv[1]
ents_path = pathlib.Path(sys.argv[2])
cs_info = os.environ.get("CS_INFO", "")

CS_GET_TASK_ALLOW = 0x00000004
CS_RUNTIME = 0x00010000
CS_DEBUGGED = 0x10000000

flag_matches = re.findall(r"^CodeDirectory\b[^\n]*\bflags=0x([0-9a-fA-F]+)", cs_info, re.MULTILINE)
if not flag_matches:
    sys.stderr.write(f"[check-hardened-runtime] ERROR: {target} lacks parseable CodeDirectory flags\n")
    sys.exit(1)

for hex_flags in flag_matches:
    flags = int(hex_flags, 16)
    if (flags & CS_RUNTIME) == 0:
        sys.stderr.write(
            f"[check-hardened-runtime] ERROR: {target} lacks Hardened Runtime CS_RUNTIME (flags=0x{flags:x})\n"
        )
        sys.exit(1)
    if (flags & CS_GET_TASK_ALLOW) != 0:
        sys.stderr.write(
            f"[check-hardened-runtime] ERROR: {target} sets CS_GET_TASK_ALLOW (flags=0x{flags:x})\n"
        )
        sys.exit(1)
    if (flags & CS_DEBUGGED) != 0:
        sys.stderr.write(
            f"[check-hardened-runtime] ERROR: {target} sets CS_DEBUGGED (flags=0x{flags:x})\n"
        )
        sys.exit(1)

raw_ents = ents_path.read_bytes() if ents_path.exists() else b""
if raw_ents.strip():
    # Strip any binary DER/CMS prefix before <?xml if codesign emitted a blob.
    xml_start = raw_ents.find(b"<?xml")
    if xml_start > 0:
        raw_ents = raw_ents[xml_start:]
    try:
        plist = plistlib.loads(raw_ents)
    except Exception as exc:
        sys.stderr.write(f"[check-hardened-runtime] ERROR: {target} entitlements unreadable: {exc}\n")
        sys.exit(1)
    if not isinstance(plist, dict):
        sys.stderr.write(f"[check-hardened-runtime] ERROR: {target} entitlements plist is not a dict\n")
        sys.exit(1)
    forbidden = (
        "com.apple.security.get-task-allow",
        "get-task-allow",
        "com.apple.security.cs.disable-library-validation",
        "com.apple.security.cs.allow-dyld-environment-variables",
    )
    for key in forbidden:
        if bool(plist.get(key)):
            sys.stderr.write(
                f"[check-hardened-runtime] ERROR: {target} enables forbidden entitlement {key}\n"
            )
            sys.exit(1)
PY

  rm -f "$ents"
  trap - RETURN

  if [[ -d "$target" && -e "$target/Contents/MacOS/macprovider-cli" ]]; then
    check_one "$target/Contents/MacOS/macprovider-cli"
  fi
}

for target in "$@"; do
  check_one "$target"
done
