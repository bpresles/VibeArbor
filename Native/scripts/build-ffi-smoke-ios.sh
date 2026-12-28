#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NATIVE_DIR="${REPO_ROOT}/Native"
MANIFEST_PATH="${NATIVE_DIR}/Cargo.toml"
INCLUDE_DIR="${NATIVE_DIR}/include"
XCFRAMEWORK_PATH="${NATIVE_DIR}/build/VibeArborRuntime.xcframework"

export IPHONEOS_DEPLOYMENT_TARGET="26.0"

echo "==> Building vibearbor-ffi-smoke for aarch64-apple-ios (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
cargo build \
  --manifest-path "${MANIFEST_PATH}" \
  --package vibearbor-ffi-smoke \
  --release \
  --target aarch64-apple-ios

echo "==> Building vibearbor-ffi-smoke for aarch64-apple-ios-sim (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
cargo build \
  --manifest-path "${MANIFEST_PATH}" \
  --package vibearbor-ffi-smoke \
  --release \
  --target aarch64-apple-ios-sim

IOS_LIB="${NATIVE_DIR}/target/aarch64-apple-ios/release/libvibearbor_ffi_smoke.a"
SIM_LIB="${NATIVE_DIR}/target/aarch64-apple-ios-sim/release/libvibearbor_ffi_smoke.a"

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
mkdir -p "${STAGED_HEADERS}/VibeArborRuntimeFFI"
cp "${INCLUDE_DIR}/vibearbor_ffi.h" "${INCLUDE_DIR}/module.modulemap" "${STAGED_HEADERS}/VibeArborRuntimeFFI/"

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
  "${XCFRAMEWORK_PATH}/ios-arm64/libvibearbor_ffi_smoke.a"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/VibeArborRuntimeFFI/vibearbor_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/VibeArborRuntimeFFI/module.modulemap"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/libvibearbor_ffi_smoke.a"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/VibeArborRuntimeFFI/vibearbor_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/VibeArborRuntimeFFI/module.modulemap"
)

for path in "${REQUIRED_PATHS[@]}"; do
  if [[ ! -e "${path}" ]]; then
    echo "ERROR: expected artifact missing: ${path}" >&2
    exit 1
  fi
done

echo "==> VibeArborRuntime.xcframework built and verified at ${XCFRAMEWORK_PATH}"
