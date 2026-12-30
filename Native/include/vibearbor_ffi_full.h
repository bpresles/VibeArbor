#ifndef VIBEARBOR_FFI_FULL_H
#define VIBEARBOR_FFI_FULL_H

#include "vibearbor_ffi.h"
#include <stddef.h>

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

/* ---------------------------------------------------------------------------
 * M21 Full-Tooling WebAssembly C ABI (`wasmi 2.0.6` pure-Rust interpreter)
 * ------------------------------------------------------------------------- */

typedef struct VibeArborWasmStore VibeArborWasmStore;
typedef struct VibeArborWasmModule VibeArborWasmModule;

typedef enum {
    VIBEARBOR_WASM_OK = 0,
    VIBEARBOR_WASM_ERR_COMPILE = 1,
    VIBEARBOR_WASM_ERR_LINK = 2,
    VIBEARBOR_WASM_ERR_RUNTIME = 3,
    VIBEARBOR_WASM_ERR_RANGE = 4,
    VIBEARBOR_WASM_ERR_TYPE = 5,
    VIBEARBOR_WASM_ERR_JS_EXCEPTION = 6,
    VIBEARBOR_WASM_ERR_PANIC = -99
} VibeArborWasmStatus;

typedef enum {
    VIBEARBOR_WASM_VAL_I32 = 0,
    VIBEARBOR_WASM_VAL_I64 = 1,
    VIBEARBOR_WASM_VAL_F32 = 2,
    VIBEARBOR_WASM_VAL_F64 = 3,
    VIBEARBOR_WASM_VAL_FUNCREF = 4,
    VIBEARBOR_WASM_VAL_EXTERNREF = 5
} VibeArborWasmValKind;

typedef struct {
    int32_t kind;
    int32_t i32_val;
    int64_t i64_val;
    float f32_val;
    double f64_val;
    uint64_t ref_id;
} VibeArborWasmVal;

typedef struct {
    uint8_t *_Nullable data;
    size_t byte_len;
    uint32_t current_pages;
    int32_t max_pages;
    uint64_t generation;
} VibeArborWasmMemoryView;

typedef int32_t (*VibeArborWasmHostCallFn)(
    void *_Nullable cb_ctx,
    uint64_t import_id,
    const VibeArborWasmVal *_Nullable args,
    size_t args_len,
    VibeArborWasmVal *_Nullable out_results,
    size_t results_cap,
    char *_Nullable *_Nullable out_error_utf8
);

VibeArborWasmStore *_Nullable vibearbor_wasm_store_new(
    const char *_Nullable options_json,
    char *_Nullable *_Nullable out_error_utf8
);
void vibearbor_wasm_store_free(VibeArborWasmStore *_Nullable store);
void vibearbor_wasm_bytes_free(uint8_t *_Nullable ptr, size_t len);

int32_t vibearbor_wasm_validate(
    const uint8_t *_Nullable bytes,
    size_t len,
    char *_Nullable *_Nullable out_error_utf8
);
VibeArborWasmModule *_Nullable vibearbor_wasm_module_compile(
    VibeArborWasmStore *_Nonnull store,
    const uint8_t *_Nullable bytes,
    size_t len,
    char *_Nullable *_Nullable out_error_utf8
);
void vibearbor_wasm_module_free(VibeArborWasmModule *_Nullable module);

char *_Nullable vibearbor_wasm_module_imports_json(
    const VibeArborWasmModule *_Nonnull module
);
char *_Nullable vibearbor_wasm_module_exports_json(
    const VibeArborWasmModule *_Nonnull module
);
char *_Nullable vibearbor_wasm_module_custom_sections_json(
    const VibeArborWasmModule *_Nonnull module,
    const char *_Nonnull section_name
);

int32_t vibearbor_wasm_instantiate(
    VibeArborWasmStore *_Nonnull store,
    const VibeArborWasmModule *_Nonnull module,
    const char *_Nullable imports_manifest_json,
    VibeArborWasmHostCallFn _Nullable host_call_cb,
    VibeArborMemoryFreeFn _Nullable free_cb,
    void *_Nullable cb_ctx,
    char *_Nullable *_Nullable out_exports_json,
    char *_Nullable *_Nullable out_error_utf8
);

int32_t vibearbor_wasm_func_call(
    VibeArborWasmStore *_Nonnull store,
    uint64_t func_id,
    const VibeArborWasmVal *_Nullable args,
    size_t args_len,
    VibeArborWasmVal *_Nullable out_results,
    size_t results_cap,
    size_t *_Nullable out_results_len,
    char *_Nullable *_Nullable out_error_utf8
);

char *_Nullable vibearbor_wasm_func_type_json(
    VibeArborWasmStore *_Nonnull store,
    uint64_t func_id
);

int32_t vibearbor_wasm_memory_new(
    VibeArborWasmStore *_Nonnull store,
    uint32_t initial_pages,
    int64_t max_pages,
    uint8_t shared,
    uint64_t *_Nonnull out_mem_id,
    char *_Nullable *_Nullable out_error_utf8
);
int32_t vibearbor_wasm_memory_view(
    VibeArborWasmStore *_Nonnull store,
    uint64_t mem_id,
    VibeArborWasmMemoryView *_Nonnull out_view,
    char *_Nullable *_Nullable out_error_utf8
);
int32_t vibearbor_wasm_memory_grow(
    VibeArborWasmStore *_Nonnull store,
    uint64_t mem_id,
    uint32_t delta_pages,
    int32_t *_Nullable out_prev_pages,
    char *_Nullable *_Nullable out_error_utf8
);

int32_t vibearbor_wasm_table_new(
    VibeArborWasmStore *_Nonnull store,
    int32_t elem_kind,
    uint32_t initial_len,
    int64_t max_len,
    VibeArborWasmVal init_val,
    uint64_t *_Nonnull out_table_id,
    char *_Nullable *_Nullable out_error_utf8
);
int32_t vibearbor_wasm_table_size(
    VibeArborWasmStore *_Nonnull store,
    uint64_t table_id,
    uint32_t *_Nonnull out_size,
    char *_Nullable *_Nullable out_error_utf8
);
int32_t vibearbor_wasm_table_get(
    VibeArborWasmStore *_Nonnull store,
    uint64_t table_id,
    uint32_t index,
    VibeArborWasmVal *_Nonnull out_val,
    char *_Nullable *_Nullable out_error_utf8
);
int32_t vibearbor_wasm_table_set(
    VibeArborWasmStore *_Nonnull store,
    uint64_t table_id,
    uint32_t index,
    VibeArborWasmVal val,
    char *_Nullable *_Nullable out_error_utf8
);
int32_t vibearbor_wasm_table_grow(
    VibeArborWasmStore *_Nonnull store,
    uint64_t table_id,
    uint32_t delta,
    VibeArborWasmVal init_val,
    int32_t *_Nullable out_prev_size,
    char *_Nullable *_Nullable out_error_utf8
);

int32_t vibearbor_wasm_global_new(
    VibeArborWasmStore *_Nonnull store,
    VibeArborWasmVal init_val,
    uint8_t is_mutable,
    uint64_t *_Nonnull out_global_id,
    char *_Nullable *_Nullable out_error_utf8
);
int32_t vibearbor_wasm_global_get(
    VibeArborWasmStore *_Nonnull store,
    uint64_t global_id,
    VibeArborWasmVal *_Nonnull out_val,
    char *_Nullable *_Nullable out_error_utf8
);
int32_t vibearbor_wasm_global_set(
    VibeArborWasmStore *_Nonnull store,
    uint64_t global_id,
    VibeArborWasmVal val,
    char *_Nullable *_Nullable out_error_utf8
);

int32_t vibearbor_wasm_store_drain_dropped_externrefs(
    VibeArborWasmStore *_Nonnull store,
    uint64_t *_Nullable out_ids,
    size_t cap,
    size_t *_Nullable out_len
);

#ifdef __cplusplus
}
#endif

#endif /* VIBEARBOR_FFI_FULL_H */
