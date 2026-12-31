#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"

PLAN="deterministic"
DEVICE_OVERRIDE=""
ONLY_FILTER=""
MODEL_ID="z-ai/glm-5.3-20260816:free"
DERIVED_DATA="${REPO_ROOT}/build/DerivedData-UITests"

usage() {
    cat <<'EOF'
Usage: scripts/run-ui-tests.sh [options]

Options:
  --plan deterministic|live-omp|all   Test plan to execute (default: deterministic)
  --device <name-or-udid>             Simulator name or UDID (default: iPad Pro 13-inch (M5))
  --only <TestClass[/testMethod]>     Restrict execution via -only-testing:VibeArborUITests/<filter>
  --model <slug>                      OpenRouter model slug for live-omp (default: z-ai/glm-5.3-20260816:free)
  --derived-data <path>               DerivedData directory (default: build/DerivedData-UITests)
  -h, --help                          Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --plan)
            PLAN="${2:-}"
            shift 2
            ;;
        --device)
            DEVICE_OVERRIDE="${2:-}"
            shift 2
            ;;
        --only)
            ONLY_FILTER="${2:-}"
            shift 2
            ;;
        --model)
            MODEL_ID="${2:-}"
            shift 2
            ;;
        --derived-data)
            DERIVED_DATA="${2:-}"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

case "${PLAN}" in
    deterministic|live-omp|all) ;;
    *)
        echo "Invalid --plan '${PLAN}'. Expected deterministic, live-omp, or all." >&2
        exit 2
        ;;
esac

resolve_simulator_udid() {
    local requested="$1"
    local available_ipad_lines
    available_ipad_lines="$(xcrun simctl list devices available | grep -i 'iPad' || true)"

    if [[ -n "${requested}" ]]; then
        if [[ "${requested}" =~ ^[0-9A-Fa-f-]{36}$ ]]; then
            echo "${requested}"
            return 0
        fi
        local exact_match
        exact_match="$(printf '%s\n' "${available_ipad_lines}" | grep -F "${requested} (" | head -n 1 | sed -E 's/.*\(([0-9A-Fa-f-]{36})\).*/\1/' || true)"
        if [[ -n "${exact_match}" ]]; then
            echo "${exact_match}"
            return 0
        fi
        echo "Simulator '${requested}' not found among available iPad simulators." >&2
        exit 1
    fi

    local m5_udid
    m5_udid="$(printf '%s\n' "${available_ipad_lines}" | grep -F 'iPad Pro 13-inch (M5) (' | head -n 1 | sed -E 's/.*\(([0-9A-Fa-f-]{36})\).*/\1/' || true)"
    if [[ -n "${m5_udid}" ]]; then
        echo "${m5_udid}"
        return 0
    fi

    local first_pro_udid
    first_pro_udid="$(printf '%s\n' "${available_ipad_lines}" | grep -i 'iPad Pro' | head -n 1 | sed -E 's/.*\(([0-9A-Fa-f-]{36})\).*/\1/' || true)"
    if [[ -n "${first_pro_udid}" ]]; then
        echo "${first_pro_udid}"
        return 0
    fi

    echo "No available iPad Pro simulator found." >&2
    exit 1
}

SIM_UDID="$(resolve_simulator_udid "${DEVICE_OVERRIDE}")"
RESULTS_ROOT="${REPO_ROOT}/build/TestResults"
mkdir -p "${RESULTS_ROOT}"

load_live_omp_key() {
    local key_file="${HOME}/.omp/test-key.txt"
    if [[ ! -f "${key_file}" ]]; then
        echo "ERROR: Missing OpenRouter test key file at ${key_file}" >&2
        exit 1
    fi

    local was_xtrace=0
    if [[ $- == *x* ]]; then
        was_xtrace=1
        set +x
    fi

    local trimmed_key
    trimmed_key="$(tr -d '\r\n' < "${key_file}" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')"
    if [[ -z "${trimmed_key}" ]]; then
        if [[ "${was_xtrace}" -eq 1 ]]; then set -x; fi
        echo "ERROR: OpenRouter test key file at ${key_file} is empty" >&2
        exit 1
    fi

    export TEST_RUNNER_OMP_OPENROUTER_KEY="${trimmed_key}"
    export TEST_RUNNER_OMP_MODEL_ID="${MODEL_ID}"
    unset trimmed_key

    if [[ "${was_xtrace}" -eq 1 ]]; then
        set -x
    fi
}

run_test_plan() {
    local plan_name="$1"
    local stamp
    stamp="$(date +%Y%m%d-%H%M%S)"
    local result_bundle="${RESULTS_ROOT}/${plan_name}-${stamp}.xcresult"
    rm -rf "${result_bundle}"

    echo "========================================================================"
    echo "Running UI Test Plan: ${plan_name}"
    echo "Simulator UDID       : ${SIM_UDID}"
    echo "DerivedData          : ${DERIVED_DATA}"
    echo "Result Bundle        : ${result_bundle}"
    echo "========================================================================"

    xcrun simctl terminate "${SIM_UDID}" app.vibearbor.ios >/dev/null 2>&1 || true

    local -a cmd=(
        xcodebuild test
        -project "${REPO_ROOT}/VibeArbor.xcodeproj"
        -scheme VibeArborApp
        -testPlan "${plan_name}"
        -destination "platform=iOS Simulator,id=${SIM_UDID}"
        -derivedDataPath "${DERIVED_DATA}"
        -resultBundlePath "${result_bundle}"
        -skipPackagePluginValidation
        CODE_SIGN_IDENTITY=-
        CODE_SIGNING_REQUIRED=NO
    )

    if [[ -n "${ONLY_FILTER}" ]]; then
        cmd+=("-only-testing:VibeArborUITests/${ONLY_FILTER}")
    fi

    "${cmd[@]}"
}

cd "${REPO_ROOT}"

if [[ "${PLAN}" == "deterministic" || "${PLAN}" == "all" ]]; then
    run_test_plan "DeterministicUI"
fi

if [[ "${PLAN}" == "live-omp" || "${PLAN}" == "all" ]]; then
    load_live_omp_key
    run_test_plan "LiveOMP"
fi
