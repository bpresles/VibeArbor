#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

WEBKIT_REF="${VIBEARBOR_WEBKIT_REF:-autobuild-2835cb4ec3883183e65e556c213ca99840a0697c}"
WEBKIT_REPO="${VIBEARBOR_WEBKIT_REPO:-https://github.com/oven-sh/WebKit}"
WEBKIT_DIR="${VIBEARBOR_WEBKIT_DIR:-${REPO_ROOT}/Native/vendor/WebKit}"
PATCH_DIR="${REPO_ROOT}/Native/patches/webkit-ios"
BUILD_DIR="${VIBEARBOR_WEBKIT_BUILD_DIR:-${REPO_ROOT}/Native/build/webkit-jsc-jitless-ios}"
DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-26.0}"
SDK_PATH="${IOS_SDK_PATH:-$(xcrun --sdk iphoneos --show-sdk-path)}"

echo "==> WebKit source dir: ${WEBKIT_DIR} (ref: ${WEBKIT_REF})"
echo "==> iOS SDK: ${SDK_PATH} (deployment target: ${DEPLOYMENT_TARGET})"
echo "==> Build dir: ${BUILD_DIR}"

if [[ -e "${WEBKIT_DIR}" && ! -d "${WEBKIT_DIR}/.git" ]]; then
  echo "ERROR: ${WEBKIT_DIR} exists and is not a git repository; refusing to delete it." >&2
  echo "Move or remove ${WEBKIT_DIR}, or set VIBEARBOR_WEBKIT_DIR to a clean path." >&2
  exit 1
fi

if [[ ! -d "${WEBKIT_DIR}/.git" ]]; then
  PARENT_DIR="$(dirname "${WEBKIT_DIR}")"
  mkdir -p "${PARENT_DIR}"
  TMP_CLONE_DIR="$(mktemp -d "${PARENT_DIR}/.webkit-clone.XXXXXX")"
  cleanup_tmp_clone() {
    if [[ -n "${TMP_CLONE_DIR:-}" && -d "${TMP_CLONE_DIR}" ]]; then
      rm -rf "${TMP_CLONE_DIR}"
    fi
  }
  trap cleanup_tmp_clone EXIT

  if ! git clone --depth 1 --branch "${WEBKIT_REF}" "${WEBKIT_REPO}" "${TMP_CLONE_DIR}/src"; then
    rm -rf "${TMP_CLONE_DIR}/src"
    mkdir -p "${TMP_CLONE_DIR}/src"
    git -C "${TMP_CLONE_DIR}/src" init
    git -C "${TMP_CLONE_DIR}/src" remote add origin "${WEBKIT_REPO}"
    git -C "${TMP_CLONE_DIR}/src" fetch --depth 1 origin "${WEBKIT_REF}"
    git -C "${TMP_CLONE_DIR}/src" checkout FETCH_HEAD
  fi

  mv "${TMP_CLONE_DIR}/src" "${WEBKIT_DIR}"
  rmdir "${TMP_CLONE_DIR}"
  trap - EXIT
fi

if [[ -d "${PATCH_DIR}" ]]; then
  shopt -s nullglob
  for patch in "${PATCH_DIR}"/*.patch; do
    if git -C "${WEBKIT_DIR}" apply --reverse --check "${patch}" >/dev/null 2>&1; then
      echo "==> Patch already applied: $(basename "${patch}")"
    elif git -C "${WEBKIT_DIR}" apply --check "${patch}" >/dev/null 2>&1; then
      echo "==> Applying patch: $(basename "${patch}")"
      git -C "${WEBKIT_DIR}" apply "${patch}"
    else
      echo "ERROR: patch failed to apply cleanly: ${patch}" >&2
      exit 1
    fi
  done
  shopt -u nullglob
fi

echo "==> Configuring WebKit (PORT=JSCOnly, JITless + C-Loop, iphoneos arm64)"
cmake -S "${WEBKIT_DIR}" -B "${BUILD_DIR}" -G Ninja \
  -DPORT=JSCOnly \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_SYSTEM_NAME=iOS \
  -DCMAKE_OSX_SYSROOT="${SDK_PATH}" \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET="${DEPLOYMENT_TARGET}" \
  -DENABLE_STATIC_JSC=ON \
  -DENABLE_JIT=OFF \
  -DENABLE_DFG_JIT=OFF \
  -DENABLE_FTL_JIT=OFF \
  -DENABLE_WEBASSEMBLY=OFF \
  -DENABLE_WEBASSEMBLY_BBQJIT=OFF \
  -DENABLE_WEBASSEMBLY_OMGJIT=OFF \
  -DENABLE_C_LOOP=ON \
  -DENABLE_SAMPLING_PROFILER=OFF \
  -DUSE_SYSTEM_MALLOC=ON \
  -DENABLE_API_TESTS=OFF \
  -DENABLE_JAVASCRIPT_SHELL=OFF \
  -DENABLE_REMOTE_INSPECTOR=OFF \
  -DUSE_BUN_JSC_ADDITIONS=ON \
  -DUSE_BUN_EVENT_LOOP=ON \
  -DALLOW_LINE_AND_COLUMN_NUMBER_IN_BUILTINS=ON

echo "==> Building static JavaScriptCore (bmalloc, WTF, JavaScriptCore)"
if ! cmake --build "${BUILD_DIR}" --target JavaScriptCore; then
  echo "" >&2
  echo "ERROR: JavaScriptCore JITless iOS build failed." >&2
  echo "Known M0.2 upstream blocker on public iPhoneOS SDK:" >&2
  echo "  oven-sh/WebKit assumes OS(DARWIN) provides <mach/mach_vm.h> (blocked by" >&2
  echo "  iPhoneOS SDK's '#error mach_vm.h unsupported.') in OSAllocatorPOSIX.cpp," >&2
  echo "  SequesteredImmortalHeap.h, aot/image/AOTImageLoading.cpp, aot/runtime/AOTHeapHooks.cpp," >&2
  echo "  and ffi/FFIStubs.cpp. See docs/M0_SPIKE_REPORT.md for details." >&2
  exit 1
fi

echo "==> Built static archives:"
find "${BUILD_DIR}/lib" -maxdepth 2 -name '*.a' -exec ls -lh {} +
