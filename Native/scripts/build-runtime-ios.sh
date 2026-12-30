#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"
NATIVE_DIR="${REPO_ROOT}/Native"
MANIFEST_PATH="${NATIVE_DIR}/crates/vibearbor-runtime/Cargo.toml"
TARGET_DIR="${NATIVE_DIR}/target-runtime"
INCLUDE_DIR="${NATIVE_DIR}/include"

export IPHONEOS_DEPLOYMENT_TARGET="26.0"
export RUSTFLAGS="${RUSTFLAGS:-} -C embed-bitcode=no"
unset SDKROOT || true

for stale_path in \
  "${NATIVE_DIR}/build/VibeArborRuntime.xcframework" \
  "${NATIVE_DIR}/build/lite" \
  "${NATIVE_DIR}/build/full"
do
  if [[ -e "${stale_path}" ]]; then
    echo "==> Removing stale ${stale_path}"
    rm -rf "${stale_path}"
  fi
done

STAGING_ROOT="$(mktemp -d)"
trap 'rm -rf "${STAGING_ROOT}"' EXIT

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

REQUIRED_FULL_ONLY_SYMBOLS=(
  "_vibearbor_runtime_build_bundle"
  "_vibearbor_runtime_minify_module"
  "_vibearbor_runtime_transform_module_ex"
  "_vibearbor_wasm_store_new"
  "_vibearbor_wasm_store_free"
  "_vibearbor_wasm_bytes_free"
  "_vibearbor_wasm_validate"
  "_vibearbor_wasm_module_compile"
  "_vibearbor_wasm_module_free"
  "_vibearbor_wasm_module_imports_json"
  "_vibearbor_wasm_module_exports_json"
  "_vibearbor_wasm_module_custom_sections_json"
  "_vibearbor_wasm_instantiate"
  "_vibearbor_wasm_func_call"
  "_vibearbor_wasm_func_type_json"
  "_vibearbor_wasm_memory_new"
  "_vibearbor_wasm_memory_view"
  "_vibearbor_wasm_memory_grow"
  "_vibearbor_wasm_table_new"
  "_vibearbor_wasm_table_size"
  "_vibearbor_wasm_table_get"
  "_vibearbor_wasm_table_set"
  "_vibearbor_wasm_table_grow"
  "_vibearbor_wasm_global_new"
  "_vibearbor_wasm_global_get"
  "_vibearbor_wasm_global_set"
  "_vibearbor_wasm_store_drain_dropped_externrefs"
)

FORBIDDEN_SYMBOL_REGEX='(^|[^a-zA-Z0-9_])(_fork|_vfork|_execv|_execve|_execvp|_execvP|_execl|_execlp|_execle|_fexecve|_posix_spawn|_posix_spawnp|_popen|_system|_ptrace|_dlopen|_dlsym|MAP_JIT)([^a-zA-Z0-9_]|$)'

build_variant() {
  local variant="$1"
  local extra_features="$2"
  local xcfw_name="$3"
  local lib_filename="$4"
  local module_name="$5"
  local xcframework_path="${NATIVE_DIR}/build/${xcfw_name}"

  local -a feature_args=()
  if [[ -n "${extra_features}" ]]; then
    feature_args=(--features "${extra_features}")
  fi

  echo "==> [${variant}] Building vibearbor-runtime for aarch64-apple-ios (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
  nice -n 10 cargo build -j 4 \
    --manifest-path "${MANIFEST_PATH}" \
    --target-dir "${TARGET_DIR}" \
    --release \
    --target aarch64-apple-ios \
    ${feature_args[@]+"${feature_args[@]}"}

  echo "==> [${variant}] Building vibearbor-runtime for aarch64-apple-ios-sim (IPHONEOS_DEPLOYMENT_TARGET=${IPHONEOS_DEPLOYMENT_TARGET})"
  nice -n 10 cargo build -j 4 \
    --manifest-path "${MANIFEST_PATH}" \
    --target-dir "${TARGET_DIR}" \
    --release \
    --target aarch64-apple-ios-sim \
    ${feature_args[@]+"${feature_args[@]}"}

  local raw_ios_lib="${TARGET_DIR}/aarch64-apple-ios/release/libvibearbor_runtime.a"
  local raw_sim_lib="${TARGET_DIR}/aarch64-apple-ios-sim/release/libvibearbor_runtime.a"

  if [[ ! -f "${raw_ios_lib}" ]]; then
    echo "ERROR: [${variant}] missing device static library at ${raw_ios_lib}" >&2
    exit 1
  fi
  if [[ ! -f "${raw_sim_lib}" ]]; then
    echo "ERROR: [${variant}] missing simulator static library at ${raw_sim_lib}" >&2
    exit 1
  fi

  local variant_stage="${STAGING_ROOT}/${variant}"
  local ios_stage="${variant_stage}/ios"
  local sim_stage="${variant_stage}/sim"
  local headers_stage="${variant_stage}/headers/${module_name}"
  mkdir -p "${ios_stage}" "${sim_stage}" "${headers_stage}"

  local staged_ios_lib="${ios_stage}/${lib_filename}"
  local staged_sim_lib="${sim_stage}/${lib_filename}"
  cp "${raw_ios_lib}" "${staged_ios_lib}"
  cp "${raw_sim_lib}" "${staged_sim_lib}"

  local umbrella_header="vibearbor_ffi.h"
  cp "${INCLUDE_DIR}/vibearbor_ffi.h" "${headers_stage}/vibearbor_ffi.h"
  if [[ "${variant}" == "full" ]]; then
    cp "${INCLUDE_DIR}/vibearbor_ffi_full.h" "${headers_stage}/vibearbor_ffi_full.h"
    umbrella_header="vibearbor_ffi_full.h"
  fi

  cat > "${headers_stage}/module.modulemap" <<EOF
module ${module_name} {
    header "${umbrella_header}"
    export *
}
EOF

  rm -rf "${xcframework_path}"
  mkdir -p "$(dirname "${xcframework_path}")"

  echo "==> [${variant}] Creating ${xcframework_path}"
  xcodebuild -create-xcframework \
    -library "${staged_ios_lib}" -headers "${variant_stage}/headers" \
    -library "${staged_sim_lib}" -headers "${variant_stage}/headers" \
    -output "${xcframework_path}"

  echo "==> [${variant}] Verifying XCFramework structure"
  local required_paths=(
    "${xcframework_path}/Info.plist"
    "${xcframework_path}/ios-arm64/${lib_filename}"
    "${xcframework_path}/ios-arm64/Headers/${module_name}/vibearbor_ffi.h"
    "${xcframework_path}/ios-arm64/Headers/${module_name}/module.modulemap"
    "${xcframework_path}/ios-arm64-simulator/${lib_filename}"
    "${xcframework_path}/ios-arm64-simulator/Headers/${module_name}/vibearbor_ffi.h"
    "${xcframework_path}/ios-arm64-simulator/Headers/${module_name}/module.modulemap"
  )
  if [[ "${variant}" == "full" ]]; then
    required_paths+=(
      "${xcframework_path}/ios-arm64/Headers/${module_name}/vibearbor_ffi_full.h"
      "${xcframework_path}/ios-arm64-simulator/Headers/${module_name}/vibearbor_ffi_full.h"
    )
  fi

  for path in "${required_paths[@]}"; do
    if [[ ! -e "${path}" ]]; then
      echo "ERROR: [${variant}] expected artifact missing: ${path}" >&2
      exit 1
    fi
  done

  for slice_lib in \
    "${xcframework_path}/ios-arm64/${lib_filename}" \
    "${xcframework_path}/ios-arm64-simulator/${lib_filename}"
  do
    echo "==> [${variant}] Verifying exported C ABI symbols in ${slice_lib}"
    [[ -s "${slice_lib}" ]] || { echo "ERROR: [${variant}] empty or missing ${slice_lib}" >&2; exit 1; }
    local symbols
    symbols="$(nm -gU "${slice_lib}" 2>/dev/null || true)"
    if [[ -z "${symbols}" ]]; then
      echo "ERROR: [${variant}] nm -gU produced no symbol output for ${slice_lib}" >&2
      exit 1
    fi
    for sym in "${REQUIRED_SYMBOLS[@]}"; do
      if ! grep -Eq "(^|[[:space:]])${sym}\$" <<< "${symbols}"; then
        echo "ERROR: [${variant}] missing exported symbol ${sym} in ${slice_lib}" >&2
        exit 1
      fi
    done

    if [[ "${variant}" == "full" ]]; then
      for sym in "${REQUIRED_FULL_ONLY_SYMBOLS[@]}"; do
        if ! grep -Eq "(^|[[:space:]])${sym}\$" <<< "${symbols}"; then
          echo "ERROR: [${variant}] missing full-only exported symbol ${sym} in ${slice_lib}" >&2
          exit 1
        fi
      done
    else
      for sym in "${REQUIRED_FULL_ONLY_SYMBOLS[@]}"; do
        if grep -Eq "(^|[[:space:]])${sym}\$" <<< "${symbols}"; then
          echo "ERROR: [${variant}] unexpected full-only symbol ${sym} in lite slice ${slice_lib}" >&2
          exit 1
        fi
      done
    fi

    echo "==> [${variant}] Checking App Store Guideline 2.5.2 forbidden symbols in ${slice_lib}"
    local undefined_symbols
    undefined_symbols="$(nm -u -m "${slice_lib}" 2>/dev/null || true)"
    if [[ -z "${undefined_symbols}" ]]; then
      echo "ERROR: [${variant}] nm -u -m produced no symbol output for ${slice_lib}" >&2
      exit 1
    fi
    local forbidden
    forbidden="$(grep -E "${FORBIDDEN_SYMBOL_REGEX}" <<< "${undefined_symbols}" || true)"
    if [[ -n "${forbidden}" ]]; then
      echo "ERROR: [${variant}] forbidden symbol(s) found in ${slice_lib}:" >&2
      echo "${forbidden}" >&2
      exit 1
    fi
  done

  echo "==> [${variant}] ${xcfw_name} built and verified at ${xcframework_path}"
}

build_variant "lite" "" "VibeArborRuntimeLite.xcframework" "libvibearbor_runtime_lite.a" "VibeArborRuntimeLiteFFI"
build_variant "full" "full-tooling" "VibeArborRuntimeFull.xcframework" "libvibearbor_runtime_full.a" "VibeArborRuntimeFullFFI"
