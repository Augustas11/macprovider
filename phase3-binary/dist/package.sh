#!/usr/bin/env bash
# Operator-side: build Release configuration of phase3-binary
# and package as a relocatable tarball for shipping to M4 partner.
#
# Usage:
#   ./package.sh [VERSION_TAG]
#
# Default VERSION_TAG = current short git rev. Output tarball lands at:
#   phase3-binary/dist/phase3-binary-m4-<TAG>.tar.gz
#
# Tarball size is ~100 MB compressed (two copies of the complete MLX kernel
# library); it must stay under install.sh RELEASE_ASSET_MAX_BYTES.

set -euo pipefail

PHASE3_DIR=$(cd "$(dirname "$0")/.." && pwd)
REPO_ROOT=$(cd "$PHASE3_DIR/.." && pwd)
cd "$PHASE3_DIR"

TAG=${1:-$(git rev-parse --short HEAD)}
PROVIDER_CLI_VERSION=$(sed -n 's/^[[:space:]]*static let binaryVersion = "\([0-9][0-9.]*\)"$/\1/p' \
  "$PHASE3_DIR/Sources/macprovider-cli/CoordinatorClient.swift" | head -1)
[ -n "$PROVIDER_CLI_VERSION" ] || {
  echo "FATAL: could not resolve provider CLI component version" >&2
  exit 1
}
case "$TAG" in
  v[0-9]*.[0-9]*.[0-9]*) MANIFEST_TAG="$TAG" ;;
  *) MANIFEST_TAG="v$PROVIDER_CLI_VERSION" ;;
esac
COMPATIBILITY_SET_DECOUPLE_MALIBU_APP="${COMPATIBILITY_SET_DECOUPLE_MALIBU_APP:-1}"
MALIBU_APP_VERSION=""
if [ "$COMPATIBILITY_SET_DECOUPLE_MALIBU_APP" != "1" ]; then
  # SPEC-025 §3.3: Malibu.app is stamped from the release tag at build time, so
  # the manifest's Malibu component is the tag version, never project.yml's
  # development default.
  MALIBU_APP_VERSION_LINE="$(bash "$REPO_ROOT/scripts/malibu-app-version.sh" "$MANIFEST_TAG")" || {
    echo "FATAL: could not resolve Malibu app component version from $MANIFEST_TAG" >&2
    exit 1
  }
  MALIBU_APP_VERSION="${MALIBU_APP_VERSION_LINE%% *}"
fi
RELEASE_DIR="./build-release"
OUT_DIR="./dist"
TARBALL="$OUT_DIR/phase3-binary-m4-${TAG}.tar.gz"
PACKAGE_WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/macprovider-package.XXXXXX")"
COMPATIBILITY_SET_MANIFEST="$PACKAGE_WORK_DIR/compatibility-set.json"
LOCAL_COMPATIBILITY_SET_DIR="$PACKAGE_WORK_DIR/compatibility-set-local"
PROVIDER_ADMISSION_POLICY="${MACPROVIDER_PROVIDER_ADMISSION_POLICY:-bridge_required}"
COMPATIBILITY_SET_INCLUDE_ENGINE="${COMPATIBILITY_SET_INCLUDE_ENGINE:-1}"

cleanup() {
  if [ -n "${PRODUCT_REPLACEMENT:-}" ]; then
    rm -f "$PRODUCT_REPLACEMENT"
  fi
  rm -rf "$PACKAGE_WORK_DIR"
}
trap cleanup EXIT

mkdir -p "$OUT_DIR"

rm -rf "$LOCAL_COMPATIBILITY_SET_DIR"
mkdir -p "$LOCAL_COMPATIBILITY_SET_DIR"
cp "$PHASE3_DIR/dist/install.sh" "$LOCAL_COMPATIBILITY_SET_DIR/install.sh"
cp "$REPO_ROOT/ops/macprovider-watchdog/watchdog.sh" "$LOCAL_COMPATIBILITY_SET_DIR/watchdog.sh"
cp "$PHASE3_DIR/dist/compatibility-set-assets/provider-launch-agent.plist.template" \
  "$LOCAL_COMPATIBILITY_SET_DIR/provider-launch-agent.plist.template"
cp "$PHASE3_DIR/dist/compatibility-set-assets/watchdog-launch-agent.plist.template" \
  "$LOCAL_COMPATIBILITY_SET_DIR/watchdog-launch-agent.plist.template"
if [ "$COMPATIBILITY_SET_INCLUDE_ENGINE" = "1" ]; then
  cp "$PHASE3_DIR/dist/compatibility-set-assets/engine-launch-agent.plist.template" \
    "$LOCAL_COMPATIBILITY_SET_DIR/engine-launch-agent.plist.template"
fi
if [ "$COMPATIBILITY_SET_INCLUDE_ENGINE" = "1" ] || [ "$COMPATIBILITY_SET_DECOUPLE_MALIBU_APP" = "1" ]; then
  python3 - "$LOCAL_COMPATIBILITY_SET_DIR/updater-rollback.json" \
    "$COMPATIBILITY_SET_INCLUDE_ENGINE" "$COMPATIBILITY_SET_DECOUPLE_MALIBU_APP" <<'PY'
import json, pathlib, sys
path = pathlib.Path(sys.argv[1])
include_engine = sys.argv[2] == "1"
include_malibu_app = sys.argv[3] != "1"
checkpoints = [
    "owned_resources_removed",
    "owned_resources_activated",
    "watchdog_script_activated",
    "provider_plist_activated",
]
if include_engine:
    checkpoints.append("engine_plist_activated")
checkpoints.append("watchdog_plist_activated")
if include_engine:
    checkpoints.append("engine_binary_activated")
checkpoints.append("binary_activated")
if include_malibu_app:
    checkpoints.append("malibu_app_activated")
rollback_order = [
    "release_resources",
    "catalog",
    "updater_rollback",
    "watchdog",
    "launchd",
]
if include_malibu_app:
    rollback_order.append("malibu_app")
if include_engine:
    rollback_order.append("malibu_engine")
rollback_order.append("provider_cli")
plan = {
    "activation_checkpoints": checkpoints,
    "metadata_version": 1,
    "protocol": "macprovider.compatibility-set-transaction.v1",
    "rollback_order": rollback_order,
    "rollback_scope": "all_activated_local_members",
    "schema_version": "macprovider.compatibility-set-rollback-plan.v1",
}
path.write_text(json.dumps(plan, sort_keys=True, separators=(",", ":")) + "\n", encoding="utf-8")
PY
else
  cp "$PHASE3_DIR/dist/compatibility-set-assets/updater-rollback.json" \
    "$LOCAL_COMPATIBILITY_SET_DIR/updater-rollback.json"
fi
chmod 0755 "$LOCAL_COMPATIBILITY_SET_DIR/install.sh" "$LOCAL_COMPATIBILITY_SET_DIR/watchdog.sh"
chmod 0644 "$LOCAL_COMPATIBILITY_SET_DIR"/*.template "$LOCAL_COMPATIBILITY_SET_DIR/updater-rollback.json"

echo "==> Verifying immutable signed catalog release..."
python3 "$REPO_ROOT/scripts/catalog-release.py" verify

echo "==> Generating deterministic compatibility-set manifest..."
MANIFEST_GEN_EXTRA_ARGS=()
MANIFEST_VAL_EXTRA_ARGS=()
if [ "$COMPATIBILITY_SET_DECOUPLE_MALIBU_APP" = "1" ]; then
  MANIFEST_GEN_EXTRA_ARGS+=(--decouple-malibu-app)
  MANIFEST_VAL_EXTRA_ARGS+=(--decouple-malibu-app)
else
  MANIFEST_GEN_EXTRA_ARGS+=(--malibu-app-version "$MALIBU_APP_VERSION")
  MANIFEST_VAL_EXTRA_ARGS+=(--expected-malibu-app-version "$MALIBU_APP_VERSION")
fi
if [ "$COMPATIBILITY_SET_INCLUDE_ENGINE" = "1" ]; then
  MANIFEST_GEN_EXTRA_ARGS+=(--include-engine-component --malibu-engine-version "$PROVIDER_CLI_VERSION")
fi
python3 "$REPO_ROOT/scripts/compatibility-set-manifest.py" generate \
  --tag "$MANIFEST_TAG" \
  --commit "$(git rev-parse HEAD)" \
  --repository "MalibuAI/malibu-apple" \
  --provider-cli-version "$PROVIDER_CLI_VERSION" \
  --provider-admission-policy "$PROVIDER_ADMISSION_POLICY" \
  --catalog-directory "$PHASE3_DIR/catalog/autotune" \
  --catalog-feed-directory "$PHASE3_DIR/dist/static" \
  --local-artifacts-directory "$LOCAL_COMPATIBILITY_SET_DIR" \
  ${MANIFEST_GEN_EXTRA_ARGS[@]+"${MANIFEST_GEN_EXTRA_ARGS[@]}"} \
  --output "$COMPATIBILITY_SET_MANIFEST"
python3 "$REPO_ROOT/scripts/compatibility-set-manifest.py" validate \
  --input "$COMPATIBILITY_SET_MANIFEST" \
  --expected-tag "$MANIFEST_TAG" \
  --expected-commit "$(git rev-parse HEAD)" \
  --expected-provider-cli-version "$PROVIDER_CLI_VERSION" \
  --expected-provider-admission-policy "$PROVIDER_ADMISSION_POLICY" \
  ${MANIFEST_VAL_EXTRA_ARGS[@]+"${MANIFEST_VAL_EXTRA_ARGS[@]}"}

echo "==> Building Release configuration (this takes ~5-10 min)..."
BUILD_LOG="$PACKAGE_WORK_DIR/package-build.log"
# No command-line SWIFT_ACTIVE_COMPILATION_CONDITIONS / OTHER_SWIFT_FLAGS:
# xcodebuild applies those to every target, which strips SWIFT_PACKAGE and
# package-declared Swift settings from dependencies and breaks the build.
# CLANG_COVERAGE_MAPPING=NO is safe: without it xcodebuild instruments this
# package's Release build for test coverage.
# Release defines neither DEBUG nor MACPROVIDER_LAB_HARNESS; lab builds add
# the harness define only through `swift build -Xswiftc`.
# MACPROVIDER_PACKAGE_BUILD_ARCH=arm64 (the arm64 acceptance-candidate runner)
# compiles only the shipped arm64 slice. Only an arm64 host may set it: there
# the Swift macro host tools are arm64 as well. On an Intel host a global
# architecture override makes those host tools unbuildable, so the default
# builds the generic destination and the step below thins it to arm64.
XCODEBUILD_ARCH_SETTINGS=()
case "${MACPROVIDER_PACKAGE_BUILD_ARCH:-}" in
  "") ;;
  arm64)
    [ "$(uname -m)" = arm64 ] || {
      echo "FATAL: MACPROVIDER_PACKAGE_BUILD_ARCH=arm64 needs an arm64 package host (Swift macro host tools)" >&2
      exit 1
    }
    XCODEBUILD_ARCH_SETTINGS=("ARCHS=arm64")
    ;;
  *)
    echo "FATAL: unsupported MACPROVIDER_PACKAGE_BUILD_ARCH ${MACPROVIDER_PACKAGE_BUILD_ARCH}" >&2
    exit 1
    ;;
esac
XCODEBUILD_ACTIONS=(clean build)
if [ "${MACPROVIDER_PACKAGE_INCREMENTAL_BUILD:-0}" = "1" ] &&
   [ -d "$RELEASE_DIR/Build/Intermediates.noindex" ]; then
  echo "==> Reusing cached Release build intermediates (exact dependency/toolchain hit)..."
  XCODEBUILD_ACTIONS=(build)
fi
for TARGET_SCHEME in macprovider-cli malibu-engine; do
  TARGET_ACTIONS=("${XCODEBUILD_ACTIONS[@]}")
  if [ "$TARGET_SCHEME" != "macprovider-cli" ]; then
    TARGET_ACTIONS=(build)
  fi
  echo "==> Building Release $TARGET_SCHEME..."
  if ! xcodebuild -scheme "$TARGET_SCHEME" \
                  -configuration Release \
                  -destination 'generic/platform=macOS' \
                  -derivedDataPath "$RELEASE_DIR" \
                  -onlyUsePackageVersionsFromResolvedFile \
                  -skipPackagePluginValidation \
                  -skipMacroValidation \
                  CLANG_COVERAGE_MAPPING=NO \
                  ${XCODEBUILD_ARCH_SETTINGS[@]+"${XCODEBUILD_ARCH_SETTINGS[@]}"} \
                  "${TARGET_ACTIONS[@]}" >"$BUILD_LOG" 2>&1; then
    tail -200 "$BUILD_LOG" >&2
    rm -f "$BUILD_LOG"
    exit 1
  fi
  tail -20 "$BUILD_LOG"
  rm -f "$BUILD_LOG"
done

PRODUCTS="$RELEASE_DIR/Build/Products/Release"

# Sanity: binary + Metal kernels present.
if [ ! -f "$PRODUCTS/macprovider-cli" ] ||
   [ -L "$PRODUCTS/macprovider-cli" ] ||
   [ ! -x "$PRODUCTS/macprovider-cli" ]; then
  echo "FATAL: macprovider-cli not found at $PRODUCTS"
  exit 1
fi
BUILT_PROVIDER_CLI_ARCHES=$(/usr/bin/lipo -archs "$PRODUCTS/macprovider-cli")
case " $BUILT_PROVIDER_CLI_ARCHES " in
  *" arm64 "*) ;;
  *)
    echo "FATAL: built provider CLI has no arm64 slice: $BUILT_PROVIDER_CLI_ARCHES" >&2
    exit 1
    ;;
esac
if [ "$BUILT_PROVIDER_CLI_ARCHES" != arm64 ]; then
  THIN_PROVIDER_CLI="$PACKAGE_WORK_DIR/macprovider-cli.arm64"
  PRODUCT_REPLACEMENT="$PRODUCTS/.macprovider-cli.arm64.$$"
  /usr/bin/lipo "$PRODUCTS/macprovider-cli" -thin arm64 -output "$THIN_PROVIDER_CLI"
  THIN_PROVIDER_CLI_ARCHES=$(/usr/bin/lipo -archs "$THIN_PROVIDER_CLI")
  [ "$THIN_PROVIDER_CLI_ARCHES" = arm64 ] || {
    echo "FATAL: thinned provider CLI architecture $THIN_PROVIDER_CLI_ARCHES is not exact arm64" >&2
    exit 1
  }
  cp "$THIN_PROVIDER_CLI" "$PRODUCT_REPLACEMENT"
  chmod 0755 "$PRODUCT_REPLACEMENT"
  mv -f "$PRODUCT_REPLACEMENT" "$PRODUCTS/macprovider-cli"
  PRODUCT_REPLACEMENT=
fi
ACTUAL_PROVIDER_CLI_ARCHES=$(/usr/bin/lipo -archs "$PRODUCTS/macprovider-cli")
[ "$ACTUAL_PROVIDER_CLI_ARCHES" = arm64 ] || {
  echo "FATAL: packaged provider CLI architecture $ACTUAL_PROVIDER_CLI_ARCHES is not exact arm64" >&2
  exit 1
}

if [ ! -f "$PRODUCTS/malibu-engine" ] ||
   [ -L "$PRODUCTS/malibu-engine" ] ||
   [ ! -x "$PRODUCTS/malibu-engine" ]; then
  echo "FATAL: malibu-engine not found at $PRODUCTS" >&2
  exit 1
fi
BUILT_ENGINE_ARCHES=$(/usr/bin/lipo -archs "$PRODUCTS/malibu-engine")
printf ' %s ' "$BUILT_ENGINE_ARCHES" | /usr/bin/grep -Fq ' arm64 ' || {
  echo "FATAL: built malibu-engine has no arm64 slice: $BUILT_ENGINE_ARCHES" >&2
  exit 1
}
if [ "$BUILT_ENGINE_ARCHES" != arm64 ]; then
  THIN_ENGINE="$PACKAGE_WORK_DIR/malibu-engine.arm64"
  PRODUCT_REPLACEMENT="$PRODUCTS/.malibu-engine.arm64.$$"
  /usr/bin/lipo "$PRODUCTS/malibu-engine" -thin arm64 -output "$THIN_ENGINE"
  [ "$(/usr/bin/lipo -archs "$THIN_ENGINE")" = arm64 ] || {
    echo "FATAL: thinned malibu-engine architecture is not exact arm64" >&2
    exit 1
  }
  cp "$THIN_ENGINE" "$PRODUCT_REPLACEMENT"
  chmod 0755 "$PRODUCT_REPLACEMENT"
  mv -f "$PRODUCT_REPLACEMENT" "$PRODUCTS/malibu-engine"
  PRODUCT_REPLACEMENT=
fi
[ "$(/usr/bin/lipo -archs "$PRODUCTS/malibu-engine")" = arm64 ] || {
  echo "FATAL: packaged malibu-engine architecture is not exact arm64" >&2
  exit 1
}
ENGINE_LOAD_COMMANDS=$(/usr/bin/otool -l "$PRODUCTS/malibu-engine")
case "$ENGINE_LOAD_COMMANDS" in
  *__llvm_prf_cnts*|*__LLVM_COV*)
    echo "FATAL: malibu-engine is instrumented for test coverage" >&2
    exit 1
    ;;
esac
PROVIDER_CLI_LOAD_COMMANDS=$(/usr/bin/otool -l "$PRODUCTS/macprovider-cli")
case "$PROVIDER_CLI_LOAD_COMMANDS" in
  *__llvm_prf_cnts*|*__LLVM_COV*)
    echo "FATAL: provider CLI is instrumented for test coverage" >&2
    exit 1
    ;;
esac
PACKAGE_HOST_ARCH=$(uname -m)
case "$PACKAGE_HOST_ARCH" in
  arm64)
    ACTUAL_PROVIDER_CLI_VERSION=$("$PRODUCTS/macprovider-cli" --version | tr -d '\r\n')
    [ "$ACTUAL_PROVIDER_CLI_VERSION" = "$PROVIDER_CLI_VERSION" ] || {
      echo "FATAL: built provider CLI version $ACTUAL_PROVIDER_CLI_VERSION does not match declared component $PROVIDER_CLI_VERSION" >&2
      exit 1
    }
    ACTUAL_ENGINE_VERSION=$("$PRODUCTS/malibu-engine" --version | tr -d '\r\n')
    [ "$ACTUAL_ENGINE_VERSION" = "$PROVIDER_CLI_VERSION" ] || {
      echo "FATAL: built malibu-engine version $ACTUAL_ENGINE_VERSION does not match declared component $PROVIDER_CLI_VERSION" >&2
      exit 1
    }
    ;;
  x86_64)
    echo "==> Deferring arm64 provider runtime checks to the release workflow's arm64 verifier."
    ;;
  *)
    echo "FATAL: unsupported package host architecture $PACKAGE_HOST_ARCH" >&2
    exit 1
    ;;
esac
# Always compile the full MLX kernel library from the resolved mlx-swift
# checkout. SwiftPM's bundled default.metallib holds only the kernel sources
# mlx-swift copied into mlx-generated/metal, which lags the pinned MLX core
# (core v0.32.4 needs gather_mm_offsets, gated_delta_update, ...; the 1.8.254
# candidate shipped that partial library and crash-looped on MoE models).
# Both shipped libraries get the same complete bytes: MLX loads the colocated
# mlx.metallib first and falls back to the bundle's default.metallib.
MLX_SWIFT_RESOLVED_CHECKOUT="$RELEASE_DIR/SourcePackages/checkouts/mlx-swift"
MLX_BUNDLE_METALLIB="$PRODUCTS/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
MLX_REQUIRED_KERNELS="$PHASE3_DIR/mlx-metallib-required-kernels.json"
# The kernels target the package's minimum macOS (Package.swift platforms),
# like the SwiftPM-built library did; derive below compiles the same way.
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
rm -f "$PRODUCTS/mlx.metallib"
if [ -n "${MACPROVIDER_PREBUILT_MLX_METALLIB:-}" ] && [ -f "$MACPROVIDER_PREBUILT_MLX_METALLIB" ]; then
  echo "==> Reusing cached mlx.metallib (exact mlx-swift/toolchain hit; kernel check still runs)..."
  cp "$MACPROVIDER_PREBUILT_MLX_METALLIB" "$PRODUCTS/mlx.metallib"
else
  echo "==> Building mlx.metallib for CLI artifact (macOS $MACOSX_DEPLOYMENT_TARGET)..."
  MLX_SWIFT_CHECKOUT="$MLX_SWIFT_RESOLVED_CHECKOUT" \
    "$PHASE3_DIR/scripts/build-mlx-metallib.sh" "$PRODUCTS"
fi
[ -f "$PRODUCTS/mlx.metallib" ] || {
  echo "FATAL: mlx.metallib not found — Metal toolchain may be missing"
  exit 1
}
if [ -f "$MLX_BUNDLE_METALLIB" ]; then
  cp "$PRODUCTS/mlx.metallib" "$MLX_BUNDLE_METALLIB"
fi
echo "==> Verifying MLX kernel coverage against the pinned mlx-swift checkout..."
python3 "$REPO_ROOT/scripts/mlx-metallib-kernels.py" derive \
  --mlx-swift-checkout "$MLX_SWIFT_RESOLVED_CHECKOUT" \
  --expect "$MLX_REQUIRED_KERNELS"
mlx_shipped_metallibs=("$PRODUCTS/mlx.metallib")
if [ -f "$MLX_BUNDLE_METALLIB" ]; then
  mlx_shipped_metallibs+=("$MLX_BUNDLE_METALLIB")
fi
python3 "$REPO_ROOT/scripts/mlx-metallib-kernels.py" check \
  --manifest "$MLX_REQUIRED_KERNELS" "${mlx_shipped_metallibs[@]}"

echo "==> Build products:"
ls -la "$PRODUCTS/macprovider-cli" "$PRODUCTS/malibu-engine"
ls -la "$PRODUCTS/mlx.metallib"

echo "==> Gathering third-party license notices..."
NOTICES_FILE="$PACKAGE_WORK_DIR/THIRD-PARTY-NOTICES.txt"
"$REPO_ROOT/scripts/gather-third-party-notices.sh" "$NOTICES_FILE" "$RELEASE_DIR/SourcePackages/checkouts"

echo "==> Staging tarball contents..."
STAGE_DIR="$PACKAGE_WORK_DIR/stage"
mkdir -p "$STAGE_DIR"
cp "$PRODUCTS/macprovider-cli" "$STAGE_DIR/"
if [ "$COMPATIBILITY_SET_INCLUDE_ENGINE" = "1" ]; then
  cp "$PRODUCTS/malibu-engine" "$STAGE_DIR/"
fi
cp "$PRODUCTS/mlx.metallib" "$STAGE_DIR/"
if [ -d "$PRODUCTS/mlx-swift_Cmlx.bundle" ]; then
    cp -r "$PRODUCTS/mlx-swift_Cmlx.bundle" "$STAGE_DIR/"
fi
if [ -d "$PRODUCTS/swift-nio_NIOPosix.bundle" ]; then
    cp -r "$PRODUCTS/swift-nio_NIOPosix.bundle" "$STAGE_DIR/"
fi
cp "$NOTICES_FILE" "$STAGE_DIR/THIRD-PARTY-NOTICES.txt"
cp "$COMPATIBILITY_SET_MANIFEST" "$STAGE_DIR/compatibility-set.json"
cp -R "$LOCAL_COMPATIBILITY_SET_DIR" "$STAGE_DIR/compatibility-set-local"
mkdir -p "$STAGE_DIR/catalog-release"
cp "$PHASE3_DIR/catalog/autotune/release.json" "$STAGE_DIR/catalog-release/"
cp "$PHASE3_DIR/catalog/autotune/trusted-keys.json" "$STAGE_DIR/catalog-release/"
cp "$PHASE3_DIR/catalog/autotune/tier2-catalog.json" "$STAGE_DIR/catalog-release/"
cp "$PHASE3_DIR/dist/static/autotune-candidates.json" "$STAGE_DIR/catalog-release/"
cp "$PHASE3_DIR/dist/static/autotune-candidates.json.sig" "$STAGE_DIR/catalog-release/"
cp "$PHASE3_DIR/dist/static/demand-rank.json" "$STAGE_DIR/catalog-release/"
cp "$PHASE3_DIR/dist/static/demand-rank.json.sig" "$STAGE_DIR/catalog-release/"
cp "$PHASE3_DIR/dist/static/rate-card.json" "$STAGE_DIR/catalog-release/"
cp "$PHASE3_DIR/dist/static/rate-card.json.sig" "$STAGE_DIR/catalog-release/"

python3 "$REPO_ROOT/scripts/compatibility-set-manifest.py" validate \
  --input "$STAGE_DIR/compatibility-set.json" \
  --payload-directory "$STAGE_DIR" \
  --expected-tag "$MANIFEST_TAG" \
  --expected-commit "$(git rev-parse HEAD)" \
  --expected-provider-cli-version "$PROVIDER_CLI_VERSION" \
  --expected-provider-admission-policy "$PROVIDER_ADMISSION_POLICY" \
  ${MANIFEST_VAL_EXTRA_ARGS[@]+"${MANIFEST_VAL_EXTRA_ARGS[@]}"}

echo "==> Packaging tarball: $TARBALL"
# Include the binary, mlx.metallib, any SwiftPM bundle resources, and
# THIRD-PARTY-NOTICES.txt, the compatibility-set envelope, the hash-bound local
# launchd/watchdog/install/rollback members, and the verified catalog release
# evidence. Final container hashes intentionally live in the signed release
# checksum set rather than the embedded envelope.
archive_members=(
  macprovider-cli
  mlx.metallib
  THIRD-PARTY-NOTICES.txt
  compatibility-set.json
  compatibility-set-local
  catalog-release
)
swiftpm_bundle_count=0
for swiftpm_bundle in mlx-swift_Cmlx.bundle swift-nio_NIOPosix.bundle; do
  if [ -d "$STAGE_DIR/$swiftpm_bundle" ]; then
    archive_members+=("$swiftpm_bundle")
    swiftpm_bundle_count=$((swiftpm_bundle_count + 1))
  fi
done
[ "$swiftpm_bundle_count" -gt 0 ] || {
  echo "FATAL: no SwiftPM resource bundle found in $PRODUCTS" >&2
  exit 1
}
if [ "$COMPATIBILITY_SET_INCLUDE_ENGINE" = "1" ] && [ -f "$STAGE_DIR/malibu-engine" ]; then
  archive_members+=(malibu-engine)
fi
tar czf "$TARBALL" -C "$STAGE_DIR" "${archive_members[@]}"
# install.sh refuses a release asset above RELEASE_ASSET_MAX_BYTES while it
# streams; never build one it would refuse.
RELEASE_ASSET_MAX_BYTES=$(sed -n 's/^RELEASE_ASSET_MAX_BYTES=\([0-9][0-9]*\)$/\1/p' "$PHASE3_DIR/dist/install.sh")
TARBALL_BYTES=$(wc -c <"$TARBALL" | tr -d ' ')
[ -n "$RELEASE_ASSET_MAX_BYTES" ] && [ "$TARBALL_BYTES" -lt "$RELEASE_ASSET_MAX_BYTES" ] || {
  echo "FATAL: $TARBALL is $TARBALL_BYTES bytes; install.sh accepts at most ${RELEASE_ASSET_MAX_BYTES:-unknown}" >&2
  exit 1
}

echo "==> Tarball stats:"
ls -la "$TARBALL"
echo
echo "==> SHA256:"
shasum -a 256 "$TARBALL"

echo
echo "==> NEXT: test locally before shipping."
echo "  cd /tmp && mkdir m4-test && cd m4-test"
echo "  tar xzf $PHASE3_DIR/$TARBALL"
echo "  ./macprovider-cli --port 18081 --model mlx-community/Qwen2.5-7B-Instruct-4bit &"
echo "  sleep 45 # 7B takes longer to load"
echo "  curl -sS http://127.0.0.1:18081/v1/models | python3 -m json.tool"
echo "  # If model id returns, tarball is shippable. kill %1 to stop."
