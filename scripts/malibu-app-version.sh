#!/usr/bin/env bash
# Derive the Malibu.app bundle version from the release tag.
#
# Usage: scripts/malibu-app-version.sh <app-vX.Y.Z | vX.Y.Z>
# Prints one line: "<CFBundleShortVersionString> <CFBundleVersion>".
#
# Independent Malibu.app releases use `app-vX.Y.Z` and compute a strictly
# monotonic integer build (`X * 1000000 + Y * 1000 + Z`, always > legacy
# patch builds <= 999 like v1.8.327 -> 327). Legacy combined releases (`vX.Y.Z`)
# retain patch-based CFBundleVersion (`Z >= 1`).
set -euo pipefail

tag="${1:-}"
if [[ "$#" -ne 1 ]]; then
  printf '[malibu-app-version] ERROR: usage: %s <app-vX.Y.Z | vX.Y.Z>\n' "$0" >&2
  exit 1
fi

if [[ "$tag" =~ ^app-v((0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*))$ ]]; then
  short="${BASH_REMATCH[1]}"
  major="${BASH_REMATCH[2]}"
  minor="${BASH_REMATCH[3]}"
  patch="${BASH_REMATCH[4]}"
  if (( minor >= 1000 || patch >= 1000 )); then
    printf '[malibu-app-version] ERROR: app-v tag %s requires minor and patch < 1000 for monotonic Sparkle build numbers\n' \
      "$tag" >&2
    exit 1
  fi
  build=$(( major * 1000000 + minor * 1000 + patch ))
  if (( build <= 0 )); then
    printf '[malibu-app-version] ERROR: app-v tag %s must produce a positive build number\n' \
      "$tag" >&2
    exit 1
  fi
  printf '%s %s\n' "$short" "$build"
elif [[ "$tag" =~ ^v((0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.([1-9][0-9]*))$ ]]; then
  printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[4]}"
else
  printf '[malibu-app-version] ERROR: release tag %s is not app-v<major>.<minor>.<patch> or v<major>.<minor>.<patch> (with positive patch)\n' \
    "$tag" >&2
  exit 1
fi
