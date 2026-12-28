#!/usr/bin/env bash
set -euo pipefail

# Reproducible scaffold for compiling upstream `can1357/oh-my-pi` (omp) AOT into
# iOS-compatible bytecode/static artifacts via Bun 1.5 JITless `bun compile`
# once `libbun-ios` lands in Milestone M0.3.

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NATIVE_DIR="${REPO_ROOT}/Native"

OMP_SRC_DIR="${OMP_SRC_DIR:-${NATIVE_DIR}/vendor/oh-my-pi}"
LIBBUN_IOS_XCF="${LIBBUN_IOS_XCF:-${NATIVE_DIR}/build/libbun-ios.xcframework}"
OMP_NATIVES_XCF="${NATIVE_DIR}/build/VibeArborOmpNatives.xcframework"
OMP_AOT_OUT_DIR="${NATIVE_DIR}/build/omp-aot-ios"

echo "==> Checking prerequisites for oh-my-pi (omp) AOT iOS build"

if [[ ! -d "${OMP_NATIVES_XCF}" ]]; then
  echo "INFO: VibeArborOmpNatives.xcframework not found at ${OMP_NATIVES_XCF}."
  echo "      Run ./Native/scripts/build-omp-natives-ios.sh first."
fi

if [[ ! -d "${LIBBUN_IOS_XCF}" ]]; then
  echo "STATUS: libbun-ios.xcframework is not present at ${LIBBUN_IOS_XCF} (pending M0.3)."
  echo "        Skipping Bun 1.5 JITless AOT compilation of oh-my-pi until M0.3 lands."
  echo "        Expected future steps once M0.3 is available:"
  echo "          1. Checkout/pin upstream can1357/oh-my-pi at ${OMP_SRC_DIR}"
  echo "          2. Build Bun JITless AOT bundle: bun build --compile --bytecode --target=bun-ios-arm64 ..."
  echo "          3. Link against ${OMP_NATIVES_XCF} + ${LIBBUN_IOS_XCF} into AgentRuntimeWorker"
  exit 0
fi

if [[ ! -d "${OMP_SRC_DIR}" ]]; then
  echo "STATUS: upstream oh-my-pi source checkout not found at ${OMP_SRC_DIR}."
  echo "        Clone can1357/oh-my-pi into ${OMP_SRC_DIR} or set OMP_SRC_DIR before building."
  exit 0
fi

if ! command -v bun >/dev/null 2>&1; then
  echo "ERROR: 'bun' CLI not found on PATH; Bun >= 1.5 is required for JITless AOT compilation." >&2
  exit 1
fi

mkdir -p "${OMP_AOT_OUT_DIR}"
echo "==> Building oh-my-pi JITless AOT artifacts from ${OMP_SRC_DIR} -> ${OMP_AOT_OUT_DIR}"
(
  cd "${OMP_SRC_DIR}"
  bun build --bytecode --minify --outdir "${OMP_AOT_OUT_DIR}" ./src/cli.ts
)
echo "==> oh-my-pi AOT artifacts emitted to ${OMP_AOT_OUT_DIR}"
