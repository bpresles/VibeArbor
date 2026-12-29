#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NATIVE_DIR="${REPO_ROOT}/Native"
MANIFEST_PATH="${NATIVE_DIR}/crates/vibearbor-runtime/Cargo.toml"
TARGET_DIR="${NATIVE_DIR}/target-runtime"
INCLUDE_DIR="${NATIVE_DIR}/include"
XCFRAMEWORK_PATH="${NATIVE_DIR}/build/VibeArborRuntime.xcframework"

export IPHONEOS_DEPLOYMENT_TARGET="26.0"
unset SDKROOT || true

echo "==> Building vibearbor-runtime for aarch64-apple-ios (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
cargo build \
  --manifest-path "${MANIFEST_PATH}" \
  --target-dir "${TARGET_DIR}" \
  --release \
  --target aarch64-apple-ios

echo "==> Building vibearbor-runtime for aarch64-apple-ios-sim (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
cargo build \
  --manifest-path "${MANIFEST_PATH}" \
  --target-dir "${TARGET_DIR}" \
  --release \
  --target aarch64-apple-ios-sim

IOS_LIB="${TARGET_DIR}/aarch64-apple-ios/release/libvibearbor_runtime.a"
SIM_LIB="${TARGET_DIR}/aarch64-apple-ios-sim/release/libvibearbor_runtime.a"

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
  "${XCFRAMEWORK_PATH}/ios-arm64/libvibearbor_runtime.a"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/VibeArborRuntimeFFI/vibearbor_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/VibeArborRuntimeFFI/module.modulemap"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/libvibearbor_runtime.a"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/VibeArborRuntimeFFI/vibearbor_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/VibeArborRuntimeFFI/module.modulemap"
)

for path in "${REQUIRED_PATHS[@]}"; do
  if [[ ! -e "${path}" ]]; then
    echo "ERROR: expected artifact missing: ${path}" >&2
    exit 1
  fi
done

REQUIRED_SYMBOLS=(
  "_vibearbor_runtime_version"
  "_vibearbor_runtime_start_http_server"
  "_vibearbor_runtime_stop_http_server"
  "_vibearbor_runtime_exec"
  "_vibearbor_command_result_free"
  "_vibearbor_runtime_result_free"
  "_vibearbor_runtime_transform_module"
  "_vibearbor_runtime_resolve_specifier"
  "_vibearbor_transform_result_free"
  "_vibearbor_runtime_scan_tailwind_candidates"
  "_vibearbor_runtime_extract_npm_tgz"
  "_vibearbor_runtime_evict_caches"
  "_vibearbor_runtime_string_free"
  "_vibearbor_runtime_start_dev_server"
  "_vibearbor_runtime_hmr_broadcast"
  "_vibearbor_runtime_hmr_client_count"
  "_vibearbor_runtime_notify_files_changed"
  "_vibearbor_runtime_set_watcher_paused"
  "_vibearbor_runtime_stop_http_server_on_port"
  "_vibearbor_runtime_hmr_broadcast_on_port"
  "_vibearbor_runtime_hmr_client_count_on_port"
  "_vibearbor_runtime_notify_files_changed_on_port"
)

for slice_lib in \
  "${XCFRAMEWORK_PATH}/ios-arm64/libvibearbor_runtime.a" \
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/libvibearbor_runtime.a"
do
  echo "==> Verifying exported C ABI symbols in ${slice_lib}"
  symbols="$(nm -gU "${slice_lib}" 2>/dev/null || true)"
  for sym in "${REQUIRED_SYMBOLS[@]}"; do
    if ! grep -Eq "(^|[[:space:]])${sym}\$" <<< "${symbols}"; then
      echo "ERROR: missing exported symbol ${sym} in ${slice_lib}" >&2
      exit 1
    fi
  done

  echo "==> Checking App Store Guideline 2.5.2 forbidden symbols in ${slice_lib}"
  forbidden="$(nm -u -m "${slice_lib}" 2>/dev/null | grep -v '11file_system' | grep -E '_fork|_exec|_posix_spawn|_popen|_system|_ptrace|_dlopen|_dlsym|MAP_JIT' || true)"
  if [[ -n "${forbidden}" ]]; then
    echo "ERROR: forbidden symbol(s) found in ${slice_lib}:" >&2
    echo "${forbidden}" >&2
    exit 1
  fi
done

echo "==> VibeArborRuntime.xcframework built and verified at ${XCFRAMEWORK_PATH}"
