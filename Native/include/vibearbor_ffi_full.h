#ifndef VIBEARBOR_FFI_FULL_H
#define VIBEARBOR_FFI_FULL_H

#include "vibearbor_ffi.h"

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Callback invoked by `vibearbor_runtime_build_bundle` for Rolldown plugin hooks
 * (`resolve_id`, `load`, `transform`).
 *
 * `event_json` is a NUL-terminated UTF-8 JSON object (`ProductionBundlerHookEvent`).
 * Returns either NULL or a heap-allocated NUL-terminated UTF-8 JSON string
 * (`ProductionBundlerHookResponse`) that will be freed via `free_cb`.
 */
typedef char *_Nullable (*VibeArborBundlerPluginCallback)(
    void *_Nullable cb_ctx,
    const char *_Nonnull event_json
);

/**
 * Runs a full production bundle using Rolldown (`rolldown 1.6.0`) inside `sandboxRoot`.
 *
 * Returns 0 on success (bundle emitted with exitCode == 0), non-zero on error.
 * If `out_report_json` is non-NULL, writes a heap-allocated JSON report string that must be freed
 * via `vibearbor_runtime_string_free`.
 */
int32_t vibearbor_runtime_build_bundle(
    const char *_Nonnull build_config_json,
    VibeArborBundlerPluginCallback _Nullable plugin_cb,
    VibeArborMemoryFreeFn _Nullable free_cb,
    void *_Nullable cb_ctx,
    char *_Nullable *_Nullable out_report_json
);

/**
 * Minifies a JS module using `oxc_minifier` + `oxc_codegen`.
 *
 * `options_json` is a JSON object (e.g. `{"sourcemap":true,"mangle":true,"compress":true}`).
 * Caller must free the returned struct with `vibearbor_transform_result_free`.
 */
VibeArborTransformResult vibearbor_runtime_minify_module(
    const char *_Nonnull source_utf8,
    const char *_Nonnull filename_utf8,
    const char *_Nonnull options_json
);

/**
 * Extended module transform supporting `"test_worker_cjs"` AST mock/hoist lowering.
 *
 * `options_json` may be NULL or a JSON object (e.g. `{"hoistMocks":true,"jsxRuntime":"automatic","defines":{...}}`).
 * Caller must free the returned struct with `vibearbor_transform_result_free`.
 */
VibeArborTransformResult vibearbor_runtime_transform_module_ex(
    const char *_Nonnull source_utf8,
    const char *_Nonnull filename_utf8,
    const char *_Nonnull mode_utf8,
    const char *_Nullable options_json
);

#ifdef __cplusplus
}
#endif

#endif /* VIBEARBOR_FFI_FULL_H */
