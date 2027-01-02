#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

DEFAULT_APP_PATH="${REPO_ROOT}/build/DerivedData-M14Release/Build/Products/Release-iphoneos/VibeArborApp.app"
if [[ $# -ge 1 && -n "${1}" ]]; then
    if [[ "${1}" = /* ]]; then
        APP_PATH="${1}"
    else
        APP_PATH="$(pwd)/${1}"
    fi
else
    APP_PATH="${DEFAULT_APP_PATH}"
fi

PASS_COUNT=0

fail() {
    echo "❌ FAIL: $*" >&2
    exit 1
}

pass() {
    PASS_COUNT=$((PASS_COUNT + 1))
    echo "✅ $*"
}

plist_print() {
    local plist_path="$1"
    local key_path="$2"
    /usr/libexec/PlistBuddy -c "Print :${key_path}" "${plist_path}" 2>/dev/null
}

plist_has_key() {
    local plist_path="$1"
    local key_path="$2"
    /usr/libexec/PlistBuddy -c "Print :${key_path}" "${plist_path}" >/dev/null 2>&1
}

plist_array_contains() {
    local plist_path="$1"
    local key_path="$2"
    local expected="$3"
    local idx=0
    while true; do
        local val
        if ! val="$(/usr/libexec/PlistBuddy -c "Print :${key_path}:${idx}" "${plist_path}" 2>/dev/null)"; then
            return 1
        fi
        if [[ "${val}" == "${expected}" ]]; then
            return 0
        fi
        idx=$((idx + 1))
    done
}

plist_array_count() {
    local plist_path="$1"
    local key_path="$2"
    local idx=0
    while /usr/libexec/PlistBuddy -c "Print :${key_path}:${idx}" "${plist_path}" >/dev/null 2>&1; do
        idx=$((idx + 1))
    done
    echo "${idx}"
}

resolve_appex_dir() {
    local name="$1"
    if [[ -d "${APP_PATH}/Extensions/${name}.appex" ]]; then
        echo "${APP_PATH}/Extensions/${name}.appex"
        return 0
    fi
    if [[ -d "${APP_PATH}/PlugIns/${name}.appex" ]]; then
        echo "${APP_PATH}/PlugIns/${name}.appex"
        return 0
    fi
    return 1
}

echo "========================================================================"
echo "VibeArbor 1.0 Release Audit"
echo "App Bundle: ${APP_PATH}"
echo "Repo Root : ${REPO_ROOT}"
echo "========================================================================"

[[ -d "${APP_PATH}" ]] || fail "App bundle not found at: ${APP_PATH}"

# ------------------------------------------------------------------------
# 1. Info.plist & Assets.car
# ------------------------------------------------------------------------
echo ""
echo "[1/7] Auditing Info.plist & Assets.car..."
INFO_PLIST="${APP_PATH}/Info.plist"
[[ -f "${INFO_PLIST}" ]] || fail "Missing Info.plist at ${INFO_PLIST}"
plutil -lint "${INFO_PLIST}" >/dev/null || fail "plutil -lint failed on ${INFO_PLIST}"

short_version="$(plist_print "${INFO_PLIST}" "CFBundleShortVersionString")" || fail "Missing CFBundleShortVersionString"
[[ "${short_version}" == "1.0" ]] || fail "CFBundleShortVersionString expected '1.0', got '${short_version}'"

expected_bundle_version="$(awk -F'=' '/^CURRENT_PROJECT_VERSION[[:space:]]*=/{gsub(/[[:space:]]/,"",$2); print $2; exit}' "${REPO_ROOT}/Config/Base.xcconfig")"
[[ -n "${expected_bundle_version}" ]] || fail "Could not read CURRENT_PROJECT_VERSION from Config/Base.xcconfig"
bundle_version="$(plist_print "${INFO_PLIST}" "CFBundleVersion")" || fail "Missing CFBundleVersion"
[[ "${bundle_version}" == "${expected_bundle_version}" ]] || fail "CFBundleVersion expected '${expected_bundle_version}', got '${bundle_version}'"

device_family_count="$(plist_array_count "${INFO_PLIST}" "UIDeviceFamily")"
device_family_0="$(plist_print "${INFO_PLIST}" "UIDeviceFamily:0")" || fail "Missing UIDeviceFamily[0]"
[[ "${device_family_count}" -eq 1 && "${device_family_0}" == "2" ]] || fail "UIDeviceFamily must contain strictly [2] (iPad only); count=${device_family_count}, [0]='${device_family_0}'"

# ANSSI dossier 36408545 accepted 2026-12-31; awaiting Apple ITSEncryptionExportComplianceCode.
non_exempt="$(plist_print "${INFO_PLIST}" "ITSAppUsesNonExemptEncryption")" || fail "Missing ITSAppUsesNonExemptEncryption"
[[ "${non_exempt}" == "false" ]] || fail "ITSAppUsesNonExemptEncryption expected 'false', got '${non_exempt}'"

face_id_desc="$(plist_print "${INFO_PLIST}" "NSFaceIDUsageDescription")" || fail "Missing NSFaceIDUsageDescription"
[[ -n "${face_id_desc}" ]] || fail "NSFaceIDUsageDescription must be non-empty"

local_net_desc="$(plist_print "${INFO_PLIST}" "NSLocalNetworkUsageDescription")" || fail "Missing NSLocalNetworkUsageDescription"
[[ -n "${local_net_desc}" ]] || fail "NSLocalNetworkUsageDescription must be non-empty"

for cap in arm64 metal ipad-minimum-performance-m1; do
    plist_array_contains "${INFO_PLIST}" "UIRequiredDeviceCapabilities" "${cap}" || fail "UIRequiredDeviceCapabilities missing '${cap}'"
done

ats_local="$(plist_print "${INFO_PLIST}" "NSAppTransportSecurity:NSAllowsLocalNetworking")" || fail "Missing NSAppTransportSecurity:NSAllowsLocalNetworking"
[[ "${ats_local}" == "true" ]] || fail "NSAppTransportSecurity:NSAllowsLocalNetworking expected 'true', got '${ats_local}'"

if plist_has_key "${INFO_PLIST}" "NSAppTransportSecurity:NSAllowsArbitraryLoads"; then
    fail "Forbidden key NSAppTransportSecurity:NSAllowsArbitraryLoads is present"
fi

plist_array_contains "${INFO_PLIST}" "UIAppFonts" "HackNerdFontMono-Regular.ttf" || fail "UIAppFonts missing HackNerdFontMono-Regular.ttf"

[[ -f "${APP_PATH}/Assets.car" ]] || fail "Missing Assets.car in ${APP_PATH}"
assets_car_bytes="$(stat -f%z "${APP_PATH}/Assets.car")"

app_icon_name="$(plist_print "${INFO_PLIST}" "CFBundleIcons~ipad:CFBundlePrimaryIcon:CFBundleIconName")" || fail "Missing CFBundleIcons~ipad:CFBundlePrimaryIcon:CFBundleIconName"
[[ "${app_icon_name}" == "AppIcon" ]] || fail "CFBundleIcons~ipad:CFBundlePrimaryIcon:CFBundleIconName expected 'AppIcon', got '${app_icon_name}'"

pass "Info.plist valid (v${short_version} (${bundle_version}), iPad-only UIDeviceFamily=[2], ITSAppUsesNonExemptEncryption=false, ATS local-only, HackNerdFontMono-Regular.ttf, Assets.car=${assets_car_bytes} bytes, AppIcon)"

for ext_name in BunRuntimeWorker GitCommandWorker AgentRuntimeWorker VibeArborFileProvider VibeArborWidgets; do
    ext_dir="$(resolve_appex_dir "${ext_name}")" || fail "Missing ${ext_name}.appex in ${APP_PATH}/Extensions or ${APP_PATH}/PlugIns"
    ext_plist="${ext_dir}/Info.plist"
    [[ -f "${ext_plist}" ]] || fail "Missing Info.plist for ${ext_name}.appex at ${ext_plist}"
    plutil -lint "${ext_plist}" >/dev/null || fail "plutil -lint failed on ${ext_plist}"

    ext_short_version="$(plist_print "${ext_plist}" "CFBundleShortVersionString")" || fail "${ext_name}.appex: missing CFBundleShortVersionString"
    ext_bundle_version="$(plist_print "${ext_plist}" "CFBundleVersion")" || fail "${ext_name}.appex: missing CFBundleVersion"
    [[ "${ext_short_version}" == "${short_version}" ]] || fail "${ext_name}.appex: CFBundleShortVersionString '${ext_short_version}' != app '${short_version}'"
    [[ "${ext_bundle_version}" == "${bundle_version}" ]] || fail "${ext_name}.appex: CFBundleVersion '${ext_bundle_version}' != app '${bundle_version}'"
done
pass "5/5 extension Info.plist versions match VibeArborApp (${short_version} (${bundle_version}))"

# ------------------------------------------------------------------------
# 2. AppIcon source check
# ------------------------------------------------------------------------
echo ""
echo "[2/7] Auditing AppIcon-1024.png source..."
APP_ICON_SRC="${REPO_ROOT}/Apps/VibeArborApp/Assets.xcassets/AppIcon.appiconset/AppIcon-1024.png"
[[ -f "${APP_ICON_SRC}" ]] || fail "Missing AppIcon source at ${APP_ICON_SRC}"

sips_out="$(sips -g pixelWidth -g pixelHeight -g hasAlpha -g format "${APP_ICON_SRC}")"
px_w="$(awk '/pixelWidth:/{print $2}' <<<"${sips_out}")"
px_h="$(awk '/pixelHeight:/{print $2}' <<<"${sips_out}")"
has_alpha="$(awk '/hasAlpha:/{print $2}' <<<"${sips_out}")"
img_fmt="$(awk '/format:/{print $2}' <<<"${sips_out}")"

[[ "${px_w}" == "1024" ]] || fail "AppIcon pixelWidth expected 1024, got '${px_w}'"
[[ "${px_h}" == "1024" ]] || fail "AppIcon pixelHeight expected 1024, got '${px_h}'"
[[ "${has_alpha}" == "no" ]] || fail "AppIcon hasAlpha expected 'no', got '${has_alpha}'"
[[ "${img_fmt}" == "png" ]] || fail "AppIcon format expected 'png', got '${img_fmt}'"
icon_src_bytes="$(stat -f%z "${APP_ICON_SRC}")"
pass "AppIcon-1024.png verified (${px_w}x${px_h}, hasAlpha=${has_alpha}, format=${img_fmt}, ${icon_src_bytes} bytes)"

# ------------------------------------------------------------------------
# 3. Entitlements source check
# ------------------------------------------------------------------------
echo ""
echo "[3/7] Auditing Config/*.entitlements..."
APP_ENTITLEMENTS="${REPO_ROOT}/Config/App.entitlements"
[[ -f "${APP_ENTITLEMENTS}" ]] || fail "Missing ${APP_ENTITLEMENTS}"
plutil -lint "${APP_ENTITLEMENTS}" >/dev/null || fail "plutil -lint failed on ${APP_ENTITLEMENTS}"

inc_mem="$(plist_print "${APP_ENTITLEMENTS}" "com.apple.developer.kernel.increased-memory-limit")" || fail "App.entitlements missing com.apple.developer.kernel.increased-memory-limit"
[[ "${inc_mem}" == "true" ]] || fail "App.entitlements increased-memory-limit expected 'true', got '${inc_mem}'"

ext_va="$(plist_print "${APP_ENTITLEMENTS}" "com.apple.developer.kernel.extended-virtual-addressing")" || fail "App.entitlements missing com.apple.developer.kernel.extended-virtual-addressing"
[[ "${ext_va}" == "true" ]] || fail "App.entitlements extended-virtual-addressing expected 'true', got '${ext_va}'"

if ! plist_array_contains "${APP_ENTITLEMENTS}" "com.apple.security.application-groups" '$(APP_GROUP_IDENTIFIER)' && \
   ! plist_array_contains "${APP_ENTITLEMENTS}" "com.apple.security.application-groups" "group.app.vibearbor.ios"; then
    fail "App.entitlements missing \$(APP_GROUP_IDENTIFIER) / group.app.vibearbor.ios"
fi
pass "Config/App.entitlements verified (kernel memory entitlements + App Group)"

for ext_ent in WorkerExtension.entitlements FileProvider.entitlements Widgets.entitlements; do
    ent_path="${REPO_ROOT}/Config/${ext_ent}"
    [[ -f "${ent_path}" ]] || fail "Missing ${ent_path}"
    plutil -lint "${ent_path}" >/dev/null || fail "plutil -lint failed on ${ent_path}"

    if plist_has_key "${ent_path}" "com.apple.developer.kernel.increased-memory-limit"; then
        fail "${ext_ent} must NOT contain com.apple.developer.kernel.increased-memory-limit"
    fi
    if plist_has_key "${ent_path}" "com.apple.developer.kernel.extended-virtual-addressing"; then
        fail "${ext_ent} must NOT contain com.apple.developer.kernel.extended-virtual-addressing"
    fi
    if ! plist_array_contains "${ent_path}" "com.apple.security.application-groups" '$(APP_GROUP_IDENTIFIER)' && \
       ! plist_array_contains "${ent_path}" "com.apple.security.application-groups" "group.app.vibearbor.ios"; then
        fail "${ext_ent} missing \$(APP_GROUP_IDENTIFIER) / group.app.vibearbor.ios"
    fi
    pass "Config/${ext_ent} verified (App Group only, zero kernel entitlements)"
done

# ------------------------------------------------------------------------
# 4. 6/6 PrivacyInfo.xcprivacy
# ------------------------------------------------------------------------
echo ""
echo "[4/7] Auditing 6/6 PrivacyInfo.xcprivacy..."
verify_privacy_manifest() {
    local label="$1"
    local bundle_dir="$2"
    local privacy_file="${bundle_dir}/PrivacyInfo.xcprivacy"
    [[ -f "${privacy_file}" ]] || fail "Missing PrivacyInfo.xcprivacy for ${label} at ${privacy_file}"
    plutil -lint "${privacy_file}" >/dev/null || fail "plutil -lint failed on ${privacy_file}"

    local tracking
    tracking="$(plist_print "${privacy_file}" "NSPrivacyTracking")" || fail "${label}: missing NSPrivacyTracking"
    [[ "${tracking}" == "false" ]] || fail "${label}: NSPrivacyTracking expected 'false', got '${tracking}'"

    plist_has_key "${privacy_file}" "NSPrivacyCollectedDataTypes" || fail "${label}: missing NSPrivacyCollectedDataTypes"
    local collected_count
    collected_count="$(plist_array_count "${privacy_file}" "NSPrivacyCollectedDataTypes")"
    [[ "${collected_count}" -eq 0 ]] || fail "${label}: NSPrivacyCollectedDataTypes count expected 0, got ${collected_count}"

    if [[ "${label}" == "VibeArborApp" ]]; then
        plist_has_key "${privacy_file}" "NSPrivacyAccessedAPITypes" || fail "${label}: missing NSPrivacyAccessedAPITypes"
        local api_types_count
        api_types_count="$(plist_array_count "${privacy_file}" "NSPrivacyAccessedAPITypes")"
        [[ "${api_types_count}" -gt 0 ]] || fail "${label}: NSPrivacyAccessedAPITypes count expected > 0, got ${api_types_count}"
    fi

    pass "PrivacyInfo.xcprivacy OK for ${label} (tracking=${tracking}, collected=${collected_count})"
}

verify_privacy_manifest "VibeArborApp" "${APP_PATH}"
for ext_name in BunRuntimeWorker GitCommandWorker AgentRuntimeWorker VibeArborFileProvider VibeArborWidgets; do
    ext_dir="$(resolve_appex_dir "${ext_name}")" || fail "Missing ${ext_name}.appex in ${APP_PATH}/Extensions or ${APP_PATH}/PlugIns"
    verify_privacy_manifest "${ext_name}.appex" "${ext_dir}"
done

# ------------------------------------------------------------------------
# 5. Embedded resources integrity
# ------------------------------------------------------------------------
echo ""
echo "[5/7] Auditing embedded resources integrity..."
check_strict_dir_files() {
    local label="$1"
    local dir_path="$2"
    shift 2
    local expected_files=("$@")

    [[ -d "${dir_path}" ]] || fail "${label}: directory not found at ${dir_path}"
    local actual_count
    actual_count="$(find "${dir_path}" -mindepth 1 -maxdepth 1 | wc -l | tr -d ' ')"
    local expected_count="${#expected_files[@]}"
    [[ "${actual_count}" -eq "${expected_count}" ]] || fail "${label}: expected strictly ${expected_count} entries in ${dir_path}, found ${actual_count}"

    echo "  ${label} (${dir_path}):"
    local total_bytes=0
    for fname in "${expected_files[@]}"; do
        local fpath="${dir_path}/${fname}"
        [[ -f "${fpath}" ]] || fail "${label}: missing expected file '${fname}' in ${dir_path}"
        local fsize
        fsize="$(stat -f%z "${fpath}")"
        total_bytes=$((total_bytes + fsize))
        printf "    - %-34s %10d bytes\n" "${fname}" "${fsize}"
    done
    pass "${label}: ${expected_count}/${expected_count} files verified (${total_bytes} bytes total)"
}

verify_non_exec_non_symlink_dir() {
    local label="$1"
    local dir_path="$2"
    [[ ! -L "${dir_path}" ]] || fail "${label} must be a real directory, not a symlink (${dir_path})"
    while IFS= read -r -d '' fpath; do
        if [[ -L "${fpath}" ]]; then
            fail "${label} contains unexpected symlink: ${fpath}"
        fi
        if [[ -f "${fpath}" && -x "${fpath}" ]]; then
            fail "${label} contains unexpected executable file: ${fpath}"
        fi
    done < <(find "${dir_path}" -mindepth 1 -print0)
    pass "${label}: non-executable, non-symlink assets verified"
}

check_strict_dir_files "VibeArborApp.app/OmpRuntime" "${APP_PATH}/OmpRuntime" \
    "index.html" "omp-ios.bundle.js" "pi_natives.wasm32-wasip1.wasm"
verify_non_exec_non_symlink_dir "VibeArborApp.app/OmpRuntime" "${APP_PATH}/OmpRuntime"

OMP_BUNDLE_FILE="${APP_PATH}/OmpRuntime/omp-ios.bundle.js"
if omp_leaks="$(grep -oiE 'omp pass|Stencil Cloud|plan_past_due|insufficient_credits|/v1/media/' "${OMP_BUNDLE_FILE}" || true)"; [[ -n "${omp_leaks}" ]]; then
    echo "${omp_leaks}" >&2
    fail "VibeArborApp.app/OmpRuntime/omp-ios.bundle.js contains forbidden billing/media string(s)"
fi
pass "VibeArborApp.app/OmpRuntime/omp-ios.bundle.js CLEAN (zero omp pass / Stencil Cloud / /v1/media/ strings)"

check_strict_dir_files "VibeArborApp.app/BunRuntime" "${APP_PATH}/BunRuntime" \
    "tailwind-v3-compiler.js" "tailwind-v4-compiler.js" "vite-client.js"
verify_non_exec_non_symlink_dir "VibeArborApp.app/BunRuntime" "${APP_PATH}/BunRuntime"

BUN_WORKER_APPEX="$(resolve_appex_dir "BunRuntimeWorker")" || fail "Missing BunRuntimeWorker.appex"
check_strict_dir_files "BunRuntimeWorker.appex/BunRuntime" "${BUN_WORKER_APPEX}/BunRuntime" \
    "tailwind-v3-compiler.js" "tailwind-v4-compiler.js" "vite-client.js"
verify_non_exec_non_symlink_dir "BunRuntimeWorker.appex/BunRuntime" "${BUN_WORKER_APPEX}/BunRuntime"

if [[ -e "${BUN_WORKER_APPEX}/ToolingRuntime" || -L "${BUN_WORKER_APPEX}/ToolingRuntime" ]]; then
    fail "Forbidden ToolingRuntime present inside BunRuntimeWorker.appex (${BUN_WORKER_APPEX}/ToolingRuntime)"
fi
pass "BunRuntimeWorker.appex/ToolingRuntime cleanly absent (extension isolation verified)"

TOOLING_RUNTIME_DIR="${APP_PATH}/ToolingRuntime"
check_strict_dir_files "VibeArborApp.app/ToolingRuntime" "${TOOLING_RUNTIME_DIR}" \
    "eslint-standalone.js" "node26-polyfills.js" "prettier-standalone.js" "test-runtime.js"
verify_non_exec_non_symlink_dir "VibeArborApp.app/ToolingRuntime" "${TOOLING_RUNTIME_DIR}"

CORE_BUNDLE="${APP_PATH}/VibeArborCore_VibeArborCore.bundle"
if [[ -e "${CORE_BUNDLE}/Resources" ]]; then
    fail "Forbidden top-level Resources/ directory inside flat iOS bundle ${CORE_BUNDLE} (breaks Apple codesign)"
fi
OMP_STATS_RES_DIR="${CORE_BUNDLE}/StatsWeb"
if [[ ! -d "${OMP_STATS_RES_DIR}" ]]; then
    fail "Missing OmpStats StatsWeb directory at ${OMP_STATS_RES_DIR}"
fi
check_strict_dir_files "OmpStats StatsWeb (${OMP_STATS_RES_DIR})" "${OMP_STATS_RES_DIR}" \
    "favicon.ico" "index.css" "index.html" "index.js"
verify_non_exec_non_symlink_dir "OmpStats StatsWeb" "${OMP_STATS_RES_DIR}"

FONT_FILE="${APP_PATH}/HackNerdFontMono-Regular.ttf"
FONT_LICENSE="${APP_PATH}/LICENSE-HackNerdFont.txt"
[[ -f "${FONT_FILE}" ]] || fail "Missing HackNerdFontMono-Regular.ttf in ${APP_PATH}"
[[ -f "${FONT_LICENSE}" ]] || fail "Missing LICENSE-HackNerdFont.txt in ${APP_PATH}"
font_bytes="$(stat -f%z "${FONT_FILE}")"
license_bytes="$(stat -f%z "${FONT_LICENSE}")"
pass "Font resources verified (HackNerdFontMono-Regular.ttf=${font_bytes} bytes, LICENSE-HackNerdFont.txt=${license_bytes} bytes)"

# ------------------------------------------------------------------------
# 6 & 7. 6/6 Mach-O binary sizes, nm -u -m audit, and strings DEBUG audit
# ------------------------------------------------------------------------
echo ""
echo "[6/7] Auditing 6/6 Mach-O binary sizes & nm -u -m (Guideline 2.5.2)..."

FORBIDDEN_SYMBOL_REGEX='(^|[^a-zA-Z0-9_])(_fork|_vfork|_execv|_execve|_execvp|_execvP|_execl|_execlp|_execle|_fexecve|_posix_spawn|_posix_spawnp|_popen|_system|_ptrace|_mprotect|MAP_JIT)([^a-zA-Z0-9_]|$)'
TRANSPARENT_SYMBOL_REGEX='(^|[^a-zA-Z0-9_])(_dlopen|_dlsym|_sqlite3_exec)([^a-zA-Z0-9_]|$)'

DEBUG_LEAK_STRINGS=(
    "Dev: Unlock Pro"
    "M5_SMOKE_ALL_PASS"
    "M6_SMOKE_ALL_PASS"
    "M7_SMOKE_ALL_PASS"
    "M8_SMOKE_ALL_PASS"
    "M9_SMOKE_ALL_PASS"
    "M10_SMOKE_ALL_PASS"
    "M11_SMOKE_ALL_PASS"
    "M12_SMOKE_ALL_PASS"
    "debug-open-settings"
    "debug-settings-category"
    "debug-open-omp-tui"
    "debug-open-right-sidebar"
    "debug-open-new-worktree"
    "debug-open-paywall"
    "debug-force-readonly"
    "debug-screenshot-mode"
    "sk-secret-smoke"
    "m9-smoke-probe"
    "Iv1.b507a08c87ecfe98"
    "copilot_internal/v2/token"
    "proxy.individual.githubcopilot.com"
    "api.githubcopilot.com"
    "vscode/1.100.0"
    "GithubCopilot/1.300.0"
    "copilot/1.300.0"
    "Lifetime access is available exclusively"
    "Offline fallback pricing"
    "omp pass"
    "plan_past_due"
    "insufficient_credits"
    "/v1/media/"
)
for m in $(seq 1 12); do
    DEBUG_LEAK_STRINGS+=("auto-m${m}-smoke")
done

BINARY_LABELS=("VibeArborApp")
BINARY_PATHS=("${APP_PATH}/VibeArborApp")
for ext_name in BunRuntimeWorker GitCommandWorker AgentRuntimeWorker VibeArborFileProvider VibeArborWidgets; do
    ext_dir="$(resolve_appex_dir "${ext_name}")" || fail "Missing ${ext_name}.appex"
    BINARY_LABELS+=("${ext_name}")
    BINARY_PATHS+=("${ext_dir}/${ext_name}")
done

for idx in "${!BINARY_LABELS[@]}"; do
    label="${BINARY_LABELS[$idx]}"
    bin_path="${BINARY_PATHS[$idx]}"
    [[ -f "${bin_path}" ]] || fail "Missing Mach-O binary for ${label} at ${bin_path}"

    bin_bytes="$(stat -f%z "${bin_path}")"
    bin_human="$(du -h "${bin_path}" | awk '{print $1}')"
    printf "  %-24s %10d bytes (%s)\n" "${label}" "${bin_bytes}" "${bin_human}"

    nm_out="$(nm -u -m "${bin_path}")"
    if forbidden_hits="$(grep -E "${FORBIDDEN_SYMBOL_REGEX}" <<<"${nm_out}" || true)"; [[ -n "${forbidden_hits}" ]]; then
        echo "${forbidden_hits}" >&2
        fail "${label}: forbidden Guideline 2.5.2 symbol(s) detected in nm -u -m"
    fi

    transparent_hits="$(grep -E "${TRANSPARENT_SYMBOL_REGEX}" <<<"${nm_out}" || true)"
    if [[ -n "${transparent_hits}" ]]; then
        echo "    [transparent system symbols in ${label}]"
        sed 's/^/      /' <<<"${transparent_hits}"
    else
        echo "    [transparent system symbols in ${label}] (none)"
    fi
    pass "nm -u -m CLEAN for ${label}"

    otool_out="$(otool -L "${bin_path}")"
    if private_fw_hits="$(grep -F "/System/Library/PrivateFrameworks/" <<<"${otool_out}" || true)"; [[ -n "${private_fw_hits}" ]]; then
        echo "${private_fw_hits}" >&2
        fail "${label}: forbidden PrivateFrameworks linkage detected in otool -L"
    fi
    pass "otool -L CLEAN for ${label} (no /System/Library/PrivateFrameworks/)"
done

app_total_kb="$(du -sk "${APP_PATH}" | awk '{print $1}')"
app_total_mib="$(awk -v kb="${app_total_kb}" 'BEGIN { printf "%.2f", kb / 1024.0 }')"
bun_worker_macho_path="${BUN_WORKER_APPEX}/BunRuntimeWorker"
bun_worker_macho_bytes="$(stat -f%z "${bun_worker_macho_path}")"
bun_worker_macho_mib="$(awk -v b="${bun_worker_macho_bytes}" 'BEGIN { printf "%.2f", b / 1048576.0 }')"

echo "  Size budgets: VibeArborApp.app=${app_total_mib} MiB (${app_total_kb} KiB), BunRuntimeWorker Mach-O=${bun_worker_macho_mib} MiB (${bun_worker_macho_bytes} bytes)"

if [[ "${bun_worker_macho_bytes}" -gt $((25 * 1024 * 1024)) ]]; then
    fail "BunRuntimeWorker Mach-O size (${bun_worker_macho_mib} MiB) exceeds 25 MiB isolation budget"
fi

if [[ "${app_total_kb}" -gt $((260 * 1024)) ]]; then
    fail "VibeArborApp.app total size (${app_total_mib} MiB) exceeds 260 MiB hard budget"
elif [[ "${app_total_kb}" -gt $((220 * 1024)) ]]; then
    echo "⚠️  WARNING: VibeArborApp.app total size (${app_total_mib} MiB) exceeds 220 MiB soft budget (hard limit 260 MiB)"
fi

pass "Bundle size budgets OK (VibeArborApp.app=${app_total_mib} MiB <= 260 MiB, BunRuntimeWorker=${bun_worker_macho_mib} MiB <= 25 MiB)"

echo ""
echo "[7/7] Auditing 6/6 Mach-O strings for DEBUG/smoke leaks..."
PATTERNS_FILE="$(mktemp)"
trap 'rm -f "${PATTERNS_FILE}"' EXIT
printf '%s\n' "${DEBUG_LEAK_STRINGS[@]}" > "${PATTERNS_FILE}"

for idx in "${!BINARY_LABELS[@]}"; do
    label="${BINARY_LABELS[$idx]}"
    bin_path="${BINARY_PATHS[$idx]}"
    if leak_hits="$(strings -a "${bin_path}" | grep -F -f "${PATTERNS_FILE}" || true)"; [[ -n "${leak_hits}" ]]; then
        echo "${leak_hits}" >&2
        fail "${label}: DEBUG/smoke string leak(s) detected"
    fi
    pass "strings DEBUG/smoke audit CLEAN for ${label}"
done

echo ""
echo "========================================================================"
echo "Summary: ${PASS_COUNT} checks passed."
echo "FINAL_M14_RELEASE_AUDIT_PASS"
echo "========================================================================"
