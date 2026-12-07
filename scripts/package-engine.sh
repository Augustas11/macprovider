#!/usr/bin/env bash
# Package standalone malibu-engine runtime for macOS arm64.
#
# Usage:
#   scripts/package-engine.sh [engine-vX.Y.Z]
#
# Produces:
#   phase3-binary/dist/malibu-engine-<TAG>-darwin-arm64.tar.gz
#   phase3-binary/dist/malibu-engine-<TAG>-darwin-arm64.tar.gz.sha256
set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
phase3_dir="$repo_root/phase3-binary"
cd "$phase3_dir"

engine_source_version="$(
  sed -nE 's/^[[:space:]]*static let binaryVersion[[:space:]]*=[[:space:]]*"([0-9]+\.[0-9]+\.[0-9]+)".*$/\1/p' \
    "$phase3_dir/Sources/macprovider-cli/CoordinatorClient.swift" | head -n 1
)"
[[ -n "$engine_source_version" ]] || {
  echo "[package-engine] ERROR: could not resolve engine version" >&2
  exit 1
}

tag="${1:-engine-v${engine_source_version}}"
[[ "$tag" =~ ^engine-v[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
  echo "[package-engine] ERROR: tag must be engine-vX.Y.Z (got $tag)" >&2
  exit 2
}

derived_dir="${MACPROVIDER_ENGINE_DERIVED_DATA:-$phase3_dir/build-engine-release}"
out_dir="${MACPROVIDER_ENGINE_OUT_DIR:-$phase3_dir/dist}"
mkdir -p "$out_dir"
tarball="$out_dir/malibu-engine-${tag}-darwin-arm64.tar.gz"
work_dir="$(mktemp -d "${TMPDIR:-/tmp}/malibu-engine-package.XXXXXX")"
build_log="$work_dir/xcodebuild-engine.log"
product_replacement=""
cleanup() {
  if [[ -n "$product_replacement" ]]; then
    rm -f "$product_replacement"
  fi
  rm -rf "$work_dir"
}
trap cleanup EXIT

xcodebuild_arch_settings=()
if [[ "${MACPROVIDER_PACKAGE_BUILD_ARCH:-}" == "arm64" ]]; then
  [[ "$(uname -m)" == "arm64" ]] || {
    echo "[package-engine] ERROR: arm64 build requested on non-arm64 host" >&2
    exit 1
  }
  xcodebuild_arch_settings=("ARCHS=arm64")
fi

xcodebuild_actions=(clean build)
if [[ "${MACPROVIDER_PACKAGE_INCREMENTAL_BUILD:-0}" == "1" && -d "$derived_dir/Build/Intermediates.noindex" ]]; then
  xcodebuild_actions=(build)
fi

echo "==> Building Release malibu-engine ($tag)..."
if ! xcodebuild -scheme malibu-engine \
                -configuration Release \
                -destination 'generic/platform=macOS' \
                -derivedDataPath "$derived_dir" \
                -onlyUsePackageVersionsFromResolvedFile \
                -skipPackagePluginValidation \
                -skipMacroValidation \
                CLANG_COVERAGE_MAPPING=NO \
                ${xcodebuild_arch_settings[@]+"${xcodebuild_arch_settings[@]}"} \
                "${xcodebuild_actions[@]}" >"$build_log" 2>&1; then
  tail -n 200 "$build_log" >&2
  exit 1
fi
tail -n 20 "$build_log"

products="$derived_dir/Build/Products/Release"
engine_bin="$products/malibu-engine"
[[ -f "$engine_bin" && ! -L "$engine_bin" && -x "$engine_bin" ]] || {
  echo "[package-engine] ERROR: built malibu-engine missing at $engine_bin" >&2
  exit 1
}

built_arches="$(/usr/bin/lipo -archs "$engine_bin")"
case " $built_arches " in
  *" arm64 "*) ;;
  *)
    echo "[package-engine] ERROR: built malibu-engine has no arm64 slice ($built_arches)" >&2
    exit 1
    ;;
esac
if [[ "$built_arches" != "arm64" ]]; then
  thin_engine="$work_dir/malibu-engine.arm64"
  product_replacement="$products/.malibu-engine.arm64.$$"
  /usr/bin/lipo "$engine_bin" -thin arm64 -output "$thin_engine"
  [[ "$(/usr/bin/lipo -archs "$thin_engine")" == "arm64" ]] || {
    echo "[package-engine] ERROR: thinned malibu-engine is not exact arm64" >&2
    exit 1
  }
  cp "$thin_engine" "$product_replacement"
  chmod 0755 "$product_replacement"
  mv -f "$product_replacement" "$engine_bin"
  product_replacement=""
fi
[[ "$(/usr/bin/lipo -archs "$engine_bin")" == "arm64" ]] || {
  echo "[package-engine] ERROR: packaged malibu-engine is not exact arm64" >&2
  exit 1
}

if /usr/bin/otool -l "$engine_bin" | /usr/bin/grep -Eq '__llvm_prf_cnts|__LLVM_COV'; then
  echo "[package-engine] ERROR: malibu-engine is instrumented for coverage" >&2
  exit 1
fi

if [[ "$(uname -m)" == "arm64" ]]; then
  reported_version="$("$engine_bin" --version | tr -d '\r\n')"
  [[ "$reported_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
    echo "[package-engine] ERROR: malibu-engine --version invalid: $reported_version" >&2
    exit 1
  }
fi

mlx_checkout="$derived_dir/SourcePackages/checkouts/mlx-swift"
mlx_bundle_metallib="$products/mlx-swift_Cmlx.bundle/Contents/Resources/default.metallib"
mlx_required_kernels="$phase3_dir/mlx-metallib-required-kernels.json"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"
rm -f "$products/mlx.metallib"
if [[ -n "${MACPROVIDER_PREBUILT_MLX_METALLIB:-}" && -f "$MACPROVIDER_PREBUILT_MLX_METALLIB" ]]; then
  cp "$MACPROVIDER_PREBUILT_MLX_METALLIB" "$products/mlx.metallib"
else
  MLX_SWIFT_CHECKOUT="$mlx_checkout" "$phase3_dir/scripts/build-mlx-metallib.sh" "$products"
fi
[[ -f "$products/mlx.metallib" ]] || {
  echo "[package-engine] ERROR: missing mlx.metallib" >&2
  exit 1
}
if [[ -f "$mlx_bundle_metallib" ]]; then
  cp "$products/mlx.metallib" "$mlx_bundle_metallib"
fi
python3 "$repo_root/scripts/mlx-metallib-kernels.py" derive \
  --mlx-swift-checkout "$mlx_checkout" \
  --expect "$mlx_required_kernels"
metallibs=("$products/mlx.metallib")
[[ -f "$mlx_bundle_metallib" ]] && metallibs+=("$mlx_bundle_metallib")
python3 "$repo_root/scripts/mlx-metallib-kernels.py" check \
  --manifest "$mlx_required_kernels" "${metallibs[@]}"

notices_file="$work_dir/THIRD-PARTY-NOTICES.txt"
"$repo_root/scripts/gather-third-party-notices.sh" "$notices_file" "$derived_dir/SourcePackages/checkouts"

stage_dir="$work_dir/stage"
mkdir -p "$stage_dir"
cp "$engine_bin" "$stage_dir/malibu-engine"
cp "$products/mlx.metallib" "$stage_dir/mlx.metallib"
cp "$notices_file" "$stage_dir/THIRD-PARTY-NOTICES.txt"
members=(malibu-engine mlx.metallib THIRD-PARTY-NOTICES.txt)
bundle_count=0
for bundle in mlx-swift_Cmlx.bundle swift-nio_NIOPosix.bundle; do
  if [[ -d "$products/$bundle" ]]; then
    cp -R "$products/$bundle" "$stage_dir/$bundle"
    members+=("$bundle")
    bundle_count=$((bundle_count + 1))
  fi
done
[[ "$bundle_count" -gt 0 ]] || {
  echo "[package-engine] ERROR: no SwiftPM resource bundle found in $products" >&2
  exit 1
}

tar czf "$tarball" -C "$stage_dir" "${members[@]}"
tar_sha="$(shasum -a 256 "$tarball" | awk '{print $1}')"
printf '%s  %s\n' "$tar_sha" "$(basename "$tarball")" > "${tarball}.sha256"
echo "==> Packaged $tarball ($tar_sha)"
