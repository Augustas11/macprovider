#!/usr/bin/env bash
# Inside-out hardened-runtime codesigning for embedded Sparkle.framework 2.6.4.
# Usage: scripts/sign-malibu-sparkle-framework.sh <Malibu.app> <signing-identity> [keychain]
set -euo pipefail

if [[ "$#" -lt 2 || "$#" -gt 3 ]]; then
  echo "usage: $0 <Malibu.app> <signing-identity> [keychain]" >&2
  exit 2
fi

app="$1"
identity="$2"
keychain_args=()
if [[ "$#" -eq 3 && -n "$3" ]]; then
  keychain_args=(--keychain "$3")
fi
framework="$app/Contents/Frameworks/Sparkle.framework"
[[ -d "$framework" ]] || {
  echo "[sign-malibu-sparkle-framework] ERROR: missing Sparkle.framework in $app" >&2
  exit 1
}

version_dir="$framework/Versions/B"
[[ -d "$version_dir" ]] || {
  echo "[sign-malibu-sparkle-framework] ERROR: missing Versions/B in $framework" >&2
  exit 1
}

targets=(
  "$version_dir/XPCServices/Downloader.xpc"
  "$version_dir/XPCServices/Installer.xpc"
  "$version_dir/Autoupdate"
  "$version_dir/Updater.app"
  "$framework"
)

for target in "${targets[@]}"; do
  [[ -e "$target" ]] || {
    echo "[sign-malibu-sparkle-framework] ERROR: missing Sparkle component: $target" >&2
    exit 1
  }
  if [[ "${#keychain_args[@]}" -gt 0 ]]; then
    codesign --force --options runtime --timestamp "${keychain_args[@]}" --sign "$identity" "$target"
  else
    codesign --force --options runtime --timestamp --sign "$identity" "$target"
  fi
done

codesign --verify --strict "$framework"
