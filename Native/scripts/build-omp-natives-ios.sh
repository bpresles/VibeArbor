#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NATIVE_DIR="${REPO_ROOT}/Native"
MANIFEST_PATH="${NATIVE_DIR}/crates/omp-natives-ios/Cargo.toml"
TARGET_DIR="${NATIVE_DIR}/target-omp"
INCLUDE_DIR="${NATIVE_DIR}/include-omp"
XCFRAMEWORK_PATH="${NATIVE_DIR}/build/VibeArborOmpNatives.xcframework"

export IPHONEOS_DEPLOYMENT_TARGET="26.0"

echo "==> Building omp-natives-ios for aarch64-apple-ios (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
cargo build \
  --offline \
  --manifest-path "${MANIFEST_PATH}" \
  --target-dir "${TARGET_DIR}" \
  --release \
  --target aarch64-apple-ios

echo "==> Building omp-natives-ios for aarch64-apple-ios-sim (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
cargo build \
  --offline \
  --manifest-path "${MANIFEST_PATH}" \
  --target-dir "${TARGET_DIR}" \
  --release \
  --target aarch64-apple-ios-sim

IOS_LIB="${TARGET_DIR}/aarch64-apple-ios/release/libomp_natives_ios.a"
SIM_LIB="${TARGET_DIR}/aarch64-apple-ios-sim/release/libomp_natives_ios.a"

if [[ ! -f "${IOS_LIB}" ]]; then
  echo "ERROR: missing device static library at ${IOS_LIB}" >&2
  exit 1
fi
if [[ ! -f "${SIM_LIB}" ]]; then
  echo "ERROR: missing simulator static library at ${SIM_LIB}" >&2
  exit 1
fi

STAGED_HEADERS="$(mktemp -d)"
trap 'rm -rf "${STAGED_HEADERS}"' EXIT
mkdir -p "${STAGED_HEADERS}/VibeArborOmpFFI"
cp "${INCLUDE_DIR}/vibearbor_omp_ffi.h" "${INCLUDE_DIR}/module.modulemap" "${STAGED_HEADERS}/VibeArborOmpFFI/"

rm -rf "${XCFRAMEWORK_PATH}"
mkdir -p "$(dirname "${XCFRAMEWORK_PATH}")"

echo "==> Creating ${XCFRAMEWORK_PATH}"
xcodebuild -create-xcframework \
  -library "${IOS_LIB}" -headers "${STAGED_HEADERS}" \
  -library "${SIM_LIB}" -headers "${STAGED_HEADERS}" \
  -output "${XCFRAMEWORK_PATH}"

echo "==> Verifying XCFramework structure"
REQUIRED_PATHS=(
  "${XCFRAMEWORK_PATH}/Info.plist"
  "${XCFRAMEWORK_PATH}/ios-arm64/libomp_natives_ios.a"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/VibeArborOmpFFI/vibearbor_omp_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/VibeArborOmpFFI/module.modulemap"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/libomp_natives_ios.a"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/VibeArborOmpFFI/vibearbor_omp_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/VibeArborOmpFFI/module.modulemap"
)

for path in "${REQUIRED_PATHS[@]}"; do
  if [[ ! -e "${path}" ]]; then
    echo "ERROR: expected artifact missing: ${path}" >&2
    exit 1
  fi
done

echo "==> Verifying exported _vibearbor_omp_* symbols in both slices"
EXPECTED_SYMBOLS=(
  "_vibearbor_omp_natives_version"
  "_vibearbor_omp_hashline_read"
  "_vibearbor_omp_hashline_apply"
  "_vibearbor_omp_unified_diff"
  "_vibearbor_omp_workspace_search"
  "_vibearbor_omp_result_free"
)

for slice_lib in \
  "${XCFRAMEWORK_PATH}/ios-arm64/libomp_natives_ios.a" \
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/libomp_natives_ios.a"; do
  SYMBOLS_OUTPUT="$(nm -gU "${slice_lib}" 2>/dev/null || true)"
  for sym in "${EXPECTED_SYMBOLS[@]}"; do
    if ! grep -q " ${sym}$" <<< "${SYMBOLS_OUTPUT}"; then
      echo "ERROR: missing symbol ${sym} in ${slice_lib}" >&2
      exit 1
    fi
  done
done

echo "==> VibeArborOmpNatives.xcframework built and verified at ${XCFRAMEWORK_PATH}"
