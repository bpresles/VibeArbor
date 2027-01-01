#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NATIVE_DIR="${REPO_ROOT}/Native"
MANIFEST_PATH="${NATIVE_DIR}/crates/vibearbor-shell/Cargo.toml"
TARGET_DIR="${NATIVE_DIR}/target-shell"
INCLUDE_DIR="${NATIVE_DIR}/include-shell"
XCFRAMEWORK_PATH="${NATIVE_DIR}/build/VibeArborShell.xcframework"

export IPHONEOS_DEPLOYMENT_TARGET="26.0"

echo "==> Building vibearbor-shell for aarch64-apple-ios (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
cargo build \
  --offline \
  --manifest-path "${MANIFEST_PATH}" \
  --target-dir "${TARGET_DIR}" \
  --release \
  --target aarch64-apple-ios

echo "==> Building vibearbor-shell for aarch64-apple-ios-sim (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
cargo build \
  --offline \
  --manifest-path "${MANIFEST_PATH}" \
  --target-dir "${TARGET_DIR}" \
  --release \
  --target aarch64-apple-ios-sim

IOS_LIB="${TARGET_DIR}/aarch64-apple-ios/release/libvibearbor_shell.a"
SIM_LIB="${TARGET_DIR}/aarch64-apple-ios-sim/release/libvibearbor_shell.a"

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
mkdir -p "${STAGED_HEADERS}/VibeArborShellFFI"
cp "${INCLUDE_DIR}/vibearbor_shell_ffi.h" "${INCLUDE_DIR}/module.modulemap" "${STAGED_HEADERS}/VibeArborShellFFI/"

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
  "${XCFRAMEWORK_PATH}/ios-arm64/libvibearbor_shell.a"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/VibeArborShellFFI/vibearbor_shell_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/VibeArborShellFFI/module.modulemap"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/libvibearbor_shell.a"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/VibeArborShellFFI/vibearbor_shell_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/VibeArborShellFFI/module.modulemap"
)

for path in "${REQUIRED_PATHS[@]}"; do
  if [[ ! -e "${path}" ]]; then
    echo "ERROR: expected artifact missing: ${path}" >&2
    exit 1
  fi
done

echo "==> Verifying exported _vibearbor_shell_* symbols in both slices"
EXPECTED_SYMBOLS=(
  "_vibearbor_shell_version"
  "_vibearbor_shell_create"
  "_vibearbor_shell_destroy"
  "_vibearbor_shell_eval"
  "_vibearbor_shell_eval_ex"
  "_vibearbor_shell_interrupt"
  "_vibearbor_shell_external_allows_streaming"
  "_vibearbor_shell_external_stdout_is_tty"
  "_vibearbor_shell_external_no_color"
  "_vibearbor_shell_external_term_cols"
  "_vibearbor_shell_external_pager_policy"
  "_vibearbor_shell_external_request_pager"
  "_vibearbor_shell_eval_result_free"
  "_vibearbor_shell_eval_result_ex_free"
  "_vibearbor_shell_free_string"
)

for slice_lib in \
  "${XCFRAMEWORK_PATH}/ios-arm64/libvibearbor_shell.a" \
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/libvibearbor_shell.a"; do
  SYMBOLS_OUTPUT="$(nm -gU "${slice_lib}" 2>/dev/null || true)"
  for sym in "${EXPECTED_SYMBOLS[@]}"; do
    if ! grep -q " ${sym}$" <<< "${SYMBOLS_OUTPUT}"; then
      echo "ERROR: missing symbol ${sym} in ${slice_lib}" >&2
      exit 1
    fi
  done
done

echo "==> VibeArborShell.xcframework built and verified at ${XCFRAMEWORK_PATH}"
