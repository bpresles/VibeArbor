#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

BUN_TAG="${VIBEARBOR_BUN_TAG:-bun-v1.5.0}"
BUN_REPO="${VIBEARBOR_BUN_REPO:-https://github.com/oven-sh/bun}"
BUN_DIR="${VIBEARBOR_BUN_DIR:-${REPO_ROOT}/Native/vendor/bun}"
WEBKIT_DIR="${VIBEARBOR_WEBKIT_DIR:-${REPO_ROOT}/Native/vendor/WebKit}"
WEBKIT_BUILD_DIR="${VIBEARBOR_WEBKIT_BUILD_DIR:-${REPO_ROOT}/Native/build/webkit-jsc-jitless-ios}"
PATCH_DIR="${REPO_ROOT}/Native/patches/bun-ios"
TOOLCHAIN="${VIBEARBOR_BUN_RUST_TOOLCHAIN:-nightly-2026-11-14}"
IOS_TARGET="${VIBEARBOR_IOS_TARGET:-aarch64-apple-ios}"

LOLHTML_COMMIT="725ce499aa9b71e38b7a2d0a9fbb6d7294a4079e"
LOLHTML_TARBALL_SHA256="afd83edbe1a2d4accb72e869cd4218bb8665fda2b7cb2c5106fc4be80001a748"
RUST_ARGON2_COMMIT="ed81866f163f0c7026aa6fd8388adf37242eb32a"
RUST_ARGON2_TARBALL_SHA256="e77c797444f191faf488d49c76c4f45c10b3d9275e0364ee10b6d05cfbe57baf"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--build | --check-only]

Options:
  --build       Run release codegen, verify JSC prerequisite, and build for ${IOS_TARGET} (default)
  --check-only  Run debug codegen and Cargo -Zbuild-std cross-check for ${IOS_TARGET}
  -h, --help    Show this help message
EOF
}

MODE=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --check-only)
      if [[ -n "${MODE}" && "${MODE}" != "check" ]]; then
        echo "ERROR: --check-only cannot be combined with --build" >&2
        usage >&2
        exit 2
      fi
      MODE="check"
      shift
      ;;
    --build)
      if [[ -n "${MODE}" && "${MODE}" != "build" ]]; then
        echo "ERROR: --build cannot be combined with --check-only" >&2
        usage >&2
        exit 2
      fi
      MODE="build"
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done
MODE="${MODE:-build}"

sha256_file() {
  local file="$1"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "${file}" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "${file}" | awk '{print $1}'
  else
    echo "ERROR: neither shasum nor sha256sum is available for checksum verification" >&2
    exit 1
  fi
}

fetch_verified_tarball() {
  local name="$1"
  local url="$2"
  local expected_sha256="$3"
  local dest_dir="$4"

  local tmp_dir
  tmp_dir="$(mktemp -d)"
  local archive="${tmp_dir}/${name}.tar.gz"
  local extract_dir="${tmp_dir}/extract"
  mkdir -p "${extract_dir}"

  echo "==> Fetching ${name} tarball"
  if ! curl -fsSL "${url}" -o "${archive}"; then
    rm -rf "${tmp_dir}"
    echo "ERROR: failed to download ${name} from ${url}" >&2
    exit 1
  fi

  local actual_sha256
  actual_sha256="$(sha256_file "${archive}")"
  if [[ "${actual_sha256}" != "${expected_sha256}" ]]; then
    rm -rf "${tmp_dir}"
    echo "ERROR: SHA-256 mismatch for ${name}!" >&2
    echo "  expected: ${expected_sha256}" >&2
    echo "  actual:   ${actual_sha256}" >&2
    exit 1
  fi
  echo "==> Verified ${name} SHA-256 (${actual_sha256})"

  tar -xz -f "${archive}" -C "${extract_dir}" --strip-components=1
  mkdir -p "$(dirname "${dest_dir}")"
  mv "${extract_dir}" "${dest_dir}"
  rm -rf "${tmp_dir}"
}

echo "==> Checking toolchain prerequisites (${TOOLCHAIN}, target=${IOS_TARGET}, mode=${MODE})"
if ! rustup toolchain list | grep -q "^${TOOLCHAIN}"; then
  echo "ERROR: Rust toolchain ${TOOLCHAIN} is not installed." >&2
  echo "Run: rustup toolchain install ${TOOLCHAIN} --component rust-src" >&2
  exit 1
fi
if ! rustup target list --toolchain "${TOOLCHAIN}" --installed | grep -q "^${IOS_TARGET}$"; then
  echo "ERROR: Rust target ${IOS_TARGET} is not installed for ${TOOLCHAIN}." >&2
  echo "Run: rustup target add ${IOS_TARGET} --toolchain ${TOOLCHAIN}" >&2
  exit 1
fi
for tool in git bun curl tar xcrun; do
  if ! command -v "${tool}" >/dev/null 2>&1; then
    echo "ERROR: required host tool missing: ${tool}" >&2
    exit 1
  fi
done

if [[ -e "${BUN_DIR}" && ! -d "${BUN_DIR}/.git" ]]; then
  echo "ERROR: ${BUN_DIR} exists and is not a git repository; refusing to overwrite." >&2
  exit 1
fi

if [[ ! -d "${BUN_DIR}/.git" ]]; then
  echo "==> Shallow-cloning ${BUN_REPO} (${BUN_TAG}) -> ${BUN_DIR}"
  mkdir -p "$(dirname "${BUN_DIR}")"
  git clone --depth 1 --branch "${BUN_TAG}" "${BUN_REPO}" "${BUN_DIR}"
fi

# Cargo.toml lists vendor/lolhtml and vendor/rust-argon2 as non-member path dependencies.
if [[ ! -f "${BUN_DIR}/vendor/lolhtml/Cargo.toml" ]]; then
  fetch_verified_tarball \
    "lolhtml" \
    "https://github.com/oven-sh/lol-html/archive/${LOLHTML_COMMIT}.tar.gz" \
    "${LOLHTML_TARBALL_SHA256}" \
    "${BUN_DIR}/vendor/lolhtml"
fi
if [[ ! -f "${BUN_DIR}/vendor/rust-argon2/Cargo.toml" ]]; then
  fetch_verified_tarball \
    "rust-argon2" \
    "https://github.com/sru-systems/rust-argon2/archive/${RUST_ARGON2_COMMIT}.tar.gz" \
    "${RUST_ARGON2_TARBALL_SHA256}" \
    "${BUN_DIR}/vendor/rust-argon2"
fi

if [[ -d "${PATCH_DIR}" ]]; then
  shopt -s nullglob
  for patch in "${PATCH_DIR}"/*.patch; do
    if git -C "${BUN_DIR}" apply --reverse --check "${patch}" >/dev/null 2>&1; then
      echo "==> Patch already applied: $(basename "${patch}")"
    elif git -C "${BUN_DIR}" apply --check "${patch}" >/dev/null 2>&1; then
      echo "==> Applying patch: $(basename "${patch}")"
      git -C "${BUN_DIR}" apply "${patch}"
    else
      echo "ERROR: patch failed to apply cleanly: ${patch}" >&2
      exit 1
    fi
  done
  shopt -u nullglob
fi

if [[ ! -d "${WEBKIT_DIR}/Source/JavaScriptCore/aot" ]]; then
  echo "ERROR: WebKit checkout missing at ${WEBKIT_DIR} (needed for Bun AOT codegen)." >&2
  echo "Run Native/scripts/build-jsc-jitless-ios.sh first or set VIBEARBOR_WEBKIT_DIR." >&2
  exit 1
fi

if [[ "${MODE}" == "check" ]]; then
  BUN_PROFILE="debug"
else
  BUN_PROFILE="release"
fi

echo "==> Running Bun codegen (--profile=${BUN_PROFILE} --webkit=local --target=codegen)"
(
  cd "${BUN_DIR}"
  BUN_WEBKIT_PATH="${WEBKIT_DIR}" bun scripts/build.ts --profile="${BUN_PROFILE}" --webkit=local --target=codegen
)

export BUN_CODEGEN_DIR="${BUN_DIR}/build/${BUN_PROFILE}/codegen"
export RUSTUP_TOOLCHAIN="${TOOLCHAIN}"
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-26.0}"

if [[ "${MODE}" == "check" ]]; then
  echo "==> Running empirical Cargo cross-check (-Zbuild-std, target=${IOS_TARGET})"
  cargo check \
    --manifest-path "${BUN_DIR}/Cargo.toml" \
    -Zbuild-std=core,alloc,std,proc_macro,panic_abort \
    -Zbuild-std-features=panic-unwind,default \
    --target "${IOS_TARGET}" \
    -p bun_executable \
    --keep-going
  exit $?
fi

JSC_ARCHIVE="${WEBKIT_BUILD_DIR}/lib/libJavaScriptCore.a"
if [[ ! -f "${JSC_ARCHIVE}" ]]; then
  echo "" >&2
  echo "ERROR: Prerequisite JSC JITless static archive not found at:" >&2
  echo "  ${JSC_ARCHIVE}" >&2
  echo "" >&2
  echo "Upstream M0.2 blockers prevent a full libbun-ios link today:" >&2
  echo "  1. WebKit JSCOnly iOS: <mach/mach_vm.h> is unsupported in public iPhoneOS SDK" >&2
  echo "     (OSAllocatorPOSIX.cpp, SequesteredImmortalHeap.h, AOTImageLoading.cpp, etc.)." >&2
  echo "  2. Bun v1.5.0 Rust workspace: bun_sys, bun_analytics, bun_uws_sys, bun_spawn_sys," >&2
  echo "     bun_crash_handler, bun_watcher, and src/runtime/webview require iOS porting" >&2
  echo "     (plus target_os = \"ios\" stubs in bun_tcc_sys and buildOptionsRs.ts)." >&2
  echo "  3. Bun scripts/build/config.ts restricts jit=false to linux && x64 and has no" >&2
  echo "     target OS \"ios\" profile or staticlib C ABI entrypoint yet." >&2
  echo "" >&2
  echo "Run '$0 --check-only' for the Cargo -Zbuild-std cross-check, and read" >&2
  echo "docs/M0_SPIKE_REPORT.md for the full porting inventory and recommendations." >&2
  exit 1
fi

echo "==> Building Bun Rust crates (-Zbuild-std, target=${IOS_TARGET})"
cargo build \
  --manifest-path "${BUN_DIR}/Cargo.toml" \
  -Zbuild-std=core,alloc,std,proc_macro,panic_abort \
  -Zbuild-std-features=panic-unwind,default \
  --target "${IOS_TARGET}" \
  --release \
  -p bun_executable
