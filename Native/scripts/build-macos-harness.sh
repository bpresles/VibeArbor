#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NATIVE_DIR="${REPO_ROOT}/Native"

RUNTIME_MANIFEST="${NATIVE_DIR}/crates/vibearbor-runtime/Cargo.toml"
RUNTIME_TARGET_DIR="${NATIVE_DIR}/target-runtime"
RUNTIME_INCLUDE_DIR="${NATIVE_DIR}/include"

BIOME_MANIFEST="${NATIVE_DIR}/crates/vibearbor-biome/Cargo.toml"
BIOME_TARGET_DIR="${NATIVE_DIR}/target-biome"
BIOME_INCLUDE_DIR="${NATIVE_DIR}/include-biome"

OUT_DIR="${NATIVE_DIR}/build/macos"
mkdir -p "${OUT_DIR}"

export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-15.0}"
export RUSTFLAGS="${RUSTFLAGS:-} -C embed-bitcode=no"
unset IPHONEOS_DEPLOYMENT_TARGET || true
unset SDKROOT || true

STAGING_ROOT="$(mktemp -d)"
trap 'rm -rf "${STAGING_ROOT}"' EXIT

echo "==> [macOS] Building vibearbor-runtime (--features full-tooling) for aarch64-apple-darwin"
nice -n 10 cargo build -j 4 \
  --manifest-path "${RUNTIME_MANIFEST}" \
  --target-dir "${RUNTIME_TARGET_DIR}" \
  --release \
  --target aarch64-apple-darwin \
  --features full-tooling

RAW_RUNTIME_LIB="${RUNTIME_TARGET_DIR}/aarch64-apple-darwin/release/libvibearbor_runtime.a"
if [[ ! -f "${RAW_RUNTIME_LIB}" ]]; then
  echo "ERROR: missing macOS static library at ${RAW_RUNTIME_LIB}" >&2
  exit 1
fi

RUNTIME_STAGE="${STAGING_ROOT}/runtime"
RUNTIME_HEADERS="${RUNTIME_STAGE}/headers/VibeArborRuntimeFullFFI"
mkdir -p "${RUNTIME_STAGE}/lib" "${RUNTIME_HEADERS}"
cp "${RAW_RUNTIME_LIB}" "${RUNTIME_STAGE}/lib/libvibearbor_runtime_full_macos.a"
cp "${RUNTIME_INCLUDE_DIR}/vibearbor_ffi.h" "${RUNTIME_HEADERS}/vibearbor_ffi.h"
cp "${RUNTIME_INCLUDE_DIR}/vibearbor_ffi_full.h" "${RUNTIME_HEADERS}/vibearbor_ffi_full.h"
cat > "${RUNTIME_HEADERS}/module.modulemap" <<'EOF'
module VibeArborRuntimeFullFFI {
    header "vibearbor_ffi_full.h"
    export *
}
EOF

RUNTIME_XCFW="${OUT_DIR}/VibeArborRuntimeFullMac.xcframework"
rm -rf "${RUNTIME_XCFW}"
echo "==> [macOS] Creating ${RUNTIME_XCFW}"
xcodebuild -create-xcframework \
  -library "${RUNTIME_STAGE}/lib/libvibearbor_runtime_full_macos.a" \
  -headers "${RUNTIME_STAGE}/headers" \
  -output "${RUNTIME_XCFW}"

echo "==> [macOS] Building vibearbor-biome for aarch64-apple-darwin"
nice -n 10 cargo build -j 4 \
  --manifest-path "${BIOME_MANIFEST}" \
  --target-dir "${BIOME_TARGET_DIR}" \
  --release \
  --target aarch64-apple-darwin

RAW_BIOME_LIB="${BIOME_TARGET_DIR}/aarch64-apple-darwin/release/libvibearbor_biome.a"
if [[ ! -f "${RAW_BIOME_LIB}" ]]; then
  echo "ERROR: missing macOS static library at ${RAW_BIOME_LIB}" >&2
  exit 1
fi

BIOME_STAGE="${STAGING_ROOT}/biome"
BIOME_HEADERS="${BIOME_STAGE}/headers/VibeArborBiomeFFI"
mkdir -p "${BIOME_STAGE}/lib" "${BIOME_HEADERS}"
cp "${RAW_BIOME_LIB}" "${BIOME_STAGE}/lib/libvibearbor_biome_macos.a"
cp "${BIOME_INCLUDE_DIR}/vibearbor_biome_ffi.h" "${BIOME_HEADERS}/vibearbor_biome_ffi.h"
cat > "${BIOME_HEADERS}/module.modulemap" <<'EOF'
module VibeArborBiomeFFI {
    header "vibearbor_biome_ffi.h"
    export *
}
EOF

BIOME_XCFW="${OUT_DIR}/VibeArborBiomeMac.xcframework"
rm -rf "${BIOME_XCFW}"
echo "==> [macOS] Creating ${BIOME_XCFW}"
xcodebuild -create-xcframework \
  -library "${BIOME_STAGE}/lib/libvibearbor_biome_macos.a" \
  -headers "${BIOME_STAGE}/headers" \
  -output "${BIOME_XCFW}"

echo "==> [macOS] Verifying macOS XCFrameworks"
for p in \
  "${RUNTIME_XCFW}/macos-arm64/libvibearbor_runtime_full_macos.a" \
  "${RUNTIME_XCFW}/macos-arm64/Headers/VibeArborRuntimeFullFFI/vibearbor_ffi_full.h" \
  "${RUNTIME_XCFW}/macos-arm64/Headers/VibeArborRuntimeFullFFI/module.modulemap" \
  "${BIOME_XCFW}/macos-arm64/libvibearbor_biome_macos.a" \
  "${BIOME_XCFW}/macos-arm64/Headers/VibeArborBiomeFFI/vibearbor_biome_ffi.h" \
  "${BIOME_XCFW}/macos-arm64/Headers/VibeArborBiomeFFI/module.modulemap"
do
  if [[ ! -s "${p}" ]]; then
    echo "ERROR: missing or empty artifact ${p}" >&2
    exit 1
  fi
done

echo "==> macOS harness XCFrameworks ready under ${OUT_DIR}"
