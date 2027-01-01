#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NATIVE_DIR="${REPO_ROOT}/Native"
MANIFEST_PATH="${NATIVE_DIR}/crates/vibearbor-git/Cargo.toml"
TARGET_DIR="${NATIVE_DIR}/target-git"
INCLUDE_DIR="${NATIVE_DIR}/include-git"
XCFRAMEWORK_PATH="${NATIVE_DIR}/build/VibeArborGit.xcframework"

export IPHONEOS_DEPLOYMENT_TARGET="26.0"
unset SDKROOT || true

echo "==> Building vibearbor-git for aarch64-apple-ios (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
cargo build \
  --offline \
  --manifest-path "${MANIFEST_PATH}" \
  --target-dir "${TARGET_DIR}" \
  --release \
  --target aarch64-apple-ios

echo "==> Building vibearbor-git for aarch64-apple-ios-sim (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
cargo build \
  --offline \
  --manifest-path "${MANIFEST_PATH}" \
  --target-dir "${TARGET_DIR}" \
  --release \
  --target aarch64-apple-ios-sim

IOS_LIB="${TARGET_DIR}/aarch64-apple-ios/release/libvibearbor_git.a"
SIM_LIB="${TARGET_DIR}/aarch64-apple-ios-sim/release/libvibearbor_git.a"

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
mkdir -p "${STAGED_HEADERS}/VibeArborGitFFI"
cp "${INCLUDE_DIR}/vibearbor_git_ffi.h" "${INCLUDE_DIR}/module.modulemap" "${STAGED_HEADERS}/VibeArborGitFFI/"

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
  "${XCFRAMEWORK_PATH}/ios-arm64/libvibearbor_git.a"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/VibeArborGitFFI/vibearbor_git_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64/Headers/VibeArborGitFFI/module.modulemap"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/libvibearbor_git.a"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/VibeArborGitFFI/vibearbor_git_ffi.h"
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/Headers/VibeArborGitFFI/module.modulemap"
)

for path in "${REQUIRED_PATHS[@]}"; do
  if [[ ! -e "${path}" ]]; then
    echo "ERROR: expected artifact missing: ${path}" >&2
    exit 1
  fi
done

REQUIRED_SYMBOLS=(
  "_vibearbor_git_version"
  "_vibearbor_git_cli_exec"
  "_vibearbor_git_cli_exec_ex"
  "_vibearbor_git_status_json"
  "_vibearbor_git_diff_json"
  "_vibearbor_git_worktree_list_json"
  "_vibearbor_git_worktree_add"
  "_vibearbor_git_worktree_remove"
  "_vibearbor_git_refs_json"
  "_vibearbor_git_log_graph_json"
  "_vibearbor_git_commit_detail_json"
  "_vibearbor_git_result_free"
  "_vibearbor_git_exec_result_free"
)

for slice_lib in \
  "${XCFRAMEWORK_PATH}/ios-arm64/libvibearbor_git.a" \
  "${XCFRAMEWORK_PATH}/ios-arm64-simulator/libvibearbor_git.a"
do
  echo "==> Verifying exported C ABI symbols in ${slice_lib}"
  symbols="$(nm -gU "${slice_lib}" 2>/dev/null || true)"
  for sym in "${REQUIRED_SYMBOLS[@]}"; do
    if ! grep -Eq "(^|[[:space:]])${sym}\$" <<< "${symbols}"; then
      echo "ERROR: missing exported symbol ${sym} in ${slice_lib}" >&2
      exit 1
    fi
  done
done

echo "==> VibeArborGit.xcframework built and verified at ${XCFRAMEWORK_PATH}"
