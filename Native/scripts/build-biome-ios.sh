#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NATIVE_DIR="${REPO_ROOT}/Native"
MANIFEST_PATH="${NATIVE_DIR}/crates/vibearbor-biome/Cargo.toml"
TARGET_DIR="${NATIVE_DIR}/target-biome"
INCLUDE_DIR="${NATIVE_DIR}/include-biome"
XCFRAMEWORK_PATH="${NATIVE_DIR}/build/VibeArborBiome.xcframework"
LIB_FILENAME="libvibearbor_biome.a"
MODULE_NAME="VibeArborBiomeFFI"

export IPHONEOS_DEPLOYMENT_TARGET="26.0"
export RUSTFLAGS="${RUSTFLAGS:-} -C embed-bitcode=no"
unset SDKROOT || true

STAGING_ROOT="$(mktemp -d)"
trap 'rm -rf "${STAGING_ROOT}"' EXIT

REQUIRED_SYMBOLS=(
  "_vibearbor_biome_version"
  "_vibearbor_biome_check_file"
  "_vibearbor_biome_format_file"
  "_vibearbor_biome_organize_imports"
  "_vibearbor_biome_check_project"
  "_vibearbor_biome_string_free"
)

FORBIDDEN_SYMBOL_REGEX='(^|[^a-zA-Z0-9_])(_fork|_vfork|_execv|_execve|_execvp|_execvP|_execl|_execlp|_execle|_fexecve|_posix_spawn|_posix_spawnp|_popen|_system|_ptrace|_dlopen|MAP_JIT)([^a-zA-Z0-9_]|$)'

echo "==> Building vibearbor-biome for aarch64-apple-ios (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
nice -n 10 cargo build -j 4 \
  --manifest-path "${MANIFEST_PATH}" \
  --target-dir "${TARGET_DIR}" \
  --release \
  --target aarch64-apple-ios

echo "==> Building vibearbor-biome for aarch64-apple-ios-sim (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
nice -n 10 cargo build -j 4 \
  --manifest-path "${MANIFEST_PATH}" \
  --target-dir "${TARGET_DIR}" \
  --release \
  --target aarch64-apple-ios-sim

RAW_IOS_LIB="${TARGET_DIR}/aarch64-apple-ios/release/libvibearbor_biome.a"
RAW_SIM_LIB="${TARGET_DIR}/aarch64-apple-ios-sim/release/libvibearbor_biome.a"

if [[ ! -f "${RAW_IOS_LIB}" ]]; then
  echo "ERROR: missing device static library at ${RAW_IOS_LIB}" >&2
  exit 1
fi
if [[ ! -f "${RAW_SIM_LIB}" ]]; then
  echo "ERROR: missing simulator static library at ${RAW_SIM_LIB}" >&2
  exit 1
fi

IOS_STAGE="${STAGING_ROOT}/ios"
SIM_STAGE="${STAGING_ROOT}/sim"
HEADERS_STAGE="${STAGING_ROOT}/headers/${MODULE_NAME}"
mkdir -p "${IOS_STAGE}" "${SIM_STAGE}" "${HEADERS_STAGE}"

STAGED_IOS_LIB="${IOS_STAGE}/${LIB_FILENAME}"
STAGED_SIM_LIB="${SIM_STAGE}/${LIB_FILENAME}"
cp "${RAW_IOS_LIB}" "${STAGED_IOS_LIB}"
cp "${RAW_SIM_LIB}" "${STAGED_SIM_LIB}"

cp "${INCLUDE_DIR}/vibearbor_biome_ffi.h" "${HEADERS_STAGE}/vibearbor_biome_ffi.h"
cp "${INCLUDE_DIR}/module.modulemap" "${HEADERS_STAGE}/module.modulemap"

rm -rf "${XCFRAMEWORK_PATH}"
mkdir -p "$(dirname "${XCFRAMEWORK_PATH}")"

echo "==> Creating ${XCFRAMEWORK_PATH}"
xcodebuild -create-xcframework \
  -library "${STAGED_IOS_LIB}" -headers "${STAGING_ROOT}/headers" \
  -library "${STAGED_SIM_LIB}" -headers "${STAGING_ROOT}/headers" \
  -output "${XCFRAMEWORK_PATH}"

echo "==> Verifying XCFramework structure"
REQUIRED_PATHS=(
  "${XCFRAMEWORK_PATH}/Info.plist"
  "${XCFRAMEWORK_PATH}/ios-arm64/${LIB_FILENAME}"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/${MODULE_NAME}/vibearbor_biome_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/${MODULE_NAME}/module.modulemap"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/${LIB_FILENAME}"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/${MODULE_NAME}/vibearbor_biome_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/${MODULE_NAME}/module.modulemap"
)

for path in "${REQUIRED_PATHS[@]}"; do
  if [[ ! -e "${path}" ]]; then
    echo "ERROR: expected artifact missing: ${path}" >&2
    exit 1
  fi
done

for slice_lib in \
  "${XCFRAMEWORK_PATH}/ios-arm64/${LIB_FILENAME}" \
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/${LIB_FILENAME}"
do
  echo "==> Verifying exported C ABI symbols in ${slice_lib}"
  [[ -s "${slice_lib}" ]] || { echo "ERROR: empty or missing ${slice_lib}" >&2; exit 1; }
  symbols="$(nm -gU "${slice_lib}" 2>/dev/null || true)"
  if [[ -z "${symbols}" ]]; then
    echo "ERROR: nm -gU produced no symbol output for ${slice_lib}" >&2
    exit 1
  fi
  for sym in "${REQUIRED_SYMBOLS[@]}"; do
    if ! grep -Eq "(^|[[:space:]])${sym}\$" <<< "${symbols}"; then
      echo "ERROR: missing exported symbol ${sym} in ${slice_lib}" >&2
      exit 1
    fi
  done

  echo "==> Checking App Store Guideline 2.5.2 forbidden symbols in ${slice_lib}"
  undefined_symbols="$(nm -u -m "${slice_lib}" 2>/dev/null || true)"
  if [[ -z "${undefined_symbols}" ]]; then
    echo "ERROR: nm -u -m produced no symbol output for ${slice_lib}" >&2
    exit 1
  fi
  forbidden="$(grep -E "${FORBIDDEN_SYMBOL_REGEX}" <<< "${undefined_symbols}" || true)"
  if [[ -n "${forbidden}" ]]; then
    echo "ERROR: forbidden Guideline 2.5.2 symbol(s) found in ${slice_lib}:" >&2
    echo "${forbidden}" >&2
    exit 1
  fi

  dlsym_hits="$(grep -E '(^|[^a-zA-Z0-9_])_dlsym([^a-zA-Z0-9_]|$)' <<< "${undefined_symbols}" || true)"
  if [[ -n "${dlsym_hits}" ]]; then
    echo "INFO: _dlsym reference(s) in static archive (expected from rustix; verified dead-stripped in linked VibeArborApp via audit-release-1.0.sh):"
    sed 's/^/  /' <<< "${dlsym_hits}"
  fi

  slice_bytes="$(stat -f%z "${slice_lib}")"
  slice_mib="$(awk -v b="${slice_bytes}" 'BEGIN { printf "%.2f", b / 1048576.0 }')"
  echo "==> Slice size: ${slice_lib} = ${slice_bytes} bytes (${slice_mib} MiB)"
done

echo "==> VibeArborBiome.xcframework built and verified at ${XCFRAMEWORK_PATH}"
