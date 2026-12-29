#ifndef VIBEARBOR_FFI_H
#define VIBEARBOR_FFI_H

#include <stdint.h>

#if !defined(__clang__)
#  ifndef _Nonnull
#    define _Nonnull
#  endif
#  ifndef _Nullable
#    define _Nullable
#  endif
#endif

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int32_t exit_code;
    char *_Nullable stdout_utf8;
    char *_Nullable stderr_utf8;
} VibeArborCommandResult;

typedef struct {
    int32_t exit_code;
    char *_Nullable code_utf8;
    char *_Nullable map_utf8;
    char *_Nullable exports_json;
    char *_Nullable error_utf8;
} VibeArborTransformResult;

const char *_Nonnull vibearbor_runtime_version(void);
int32_t vibearbor_runtime_start_http_server(
    uint16_t requested_port,
    const char *_Nonnull root_dir,
    uint8_t allow_lan,
    uint16_t *_Nullable out_bound_port
);
void vibearbor_runtime_stop_http_server(void);
VibeArborCommandResult vibearbor_runtime_exec(
    int32_t argc,
    const char *_Nonnull const *_Nonnull argv,
    const char *_Nullable cwd
);
void vibearbor_command_result_free(VibeArborCommandResult result);

/**
 * Transforms or syntax-checks a JS/TS/JSX/TSX/SVG module using the in-process oxc engine.
 *
 * `mode_utf8` must be one of: "browser_esm", "worker_cjs", "check", "svgr".
 * `defines_json` is an optional JSON object mapping identifier/member expressions to JS literal strings.
 * Caller must free the returned struct with `vibearbor_transform_result_free`.
 */
VibeArborTransformResult vibearbor_runtime_transform_module(
    const char *_Nonnull source_utf8,
    const char *_Nonnull filename_utf8,
    const char *_Nonnull mode_utf8,
    const char *_Nullable defines_json
);

/**
 * Resolves a module `specifier` from `importer_path` using `oxc_resolver`.
 *
 * Returns a heap-allocated JSON string (`{"resolved":"/abs/path"}` or `{"error":"..."}`).
 * Caller must free the returned string with `vibearbor_runtime_string_free`.
 */
char *_Nullable vibearbor_runtime_resolve_specifier(
    const char *_Nonnull specifier,
    const char *_Nonnull importer_path,
    const char *_Nullable options_json
);

/**
 * Frees all heap-allocated UTF-8 strings inside `VibeArborTransformResult`.
 */
void vibearbor_transform_result_free(VibeArborTransformResult result);

/**
 * Scans `root_dir` (or only paths in `changed_paths_json` when provided) for Tailwind CSS candidates.
 *
 * Returns a heap-allocated JSON array of sorted unique candidate strings (or `{"error":"..."}` on invalid input).
 * Caller must free the returned string with `vibearbor_runtime_string_free`.
 */
char *_Nullable vibearbor_runtime_scan_tailwind_candidates(
    const char *_Nonnull root_dir,
    const char *_Nullable changed_paths_json
);

/**
 * Safely extracts an npm `.tgz` archive into `dest_dir` with App Store Guideline 2.5.2 binary gating.
 *
 * Returns 0 on success (or when `is_optional != 0` and native code was skipped), or non-zero on error/block.
 * If `out_report_json` is non-NULL, writes a heap-allocated JSON report string that must be freed
 * via `vibearbor_runtime_string_free`.
 */
int32_t vibearbor_runtime_extract_npm_tgz(
    const char *_Nonnull tgz_path,
    const char *_Nonnull dest_dir,
    uint8_t is_optional,
    char *_Nullable *_Nullable out_report_json
);

/**
 * Evicts internal resolver and runtime caches to release memory under pressure.
 */
void vibearbor_runtime_evict_caches(void);

/**
 * Frees a heap-allocated C string returned by `vibearbor_runtime_*` APIs.
 */
void vibearbor_runtime_string_free(char *_Nullable ptr);

/**
 * Callback invoked by the Rust dev server and stat-poll watcher to delegate dynamic requests
 * (`vite_client`, `css`, `css_module`, `dynamic_request`, `files_changed`) to the host runtime.
 *
 * `request_json` is a NUL-terminated UTF-8 JSON object.
 * Returns either NULL or a heap-allocated NUL-terminated UTF-8 JSON string
 * that will be freed via `VibeArborMemoryFreeFn`.
 */
typedef char *_Nullable (*VibeArborDynamicRequestCallback)(
    void *_Nullable cb_ctx,
    const char *_Nonnull request_json
);

/**
 * Frees a buffer previously returned by `VibeArborDynamicRequestCallback`.
 */
typedef void (*VibeArborMemoryFreeFn)(void *_Nullable ptr);

/**
 * Pre-bundles CJS/ESM npm dependencies into ES modules under `out_dir` with shared React singleton
 * splitting and `_metadata.json` caching.
 *
 * Returns 0 on success, non-zero on error.
 * If `out_report_json` is non-NULL, writes a heap-allocated JSON report string that must be freed
 * via `vibearbor_runtime_string_free`.
 */
int32_t vibearbor_runtime_prebundle_deps(
    const char *_Nonnull project_root,
    const char *_Nonnull out_dir,
    const char *_Nullable options_json,
    char *_Nullable *_Nullable out_report_json
);

/**
 * Starts (or restarts) the Vite/Bun dev HTTP + WebSocket (`/hmr` and `/__vibearbor_hmr`) server
 * and optional stat-poll file watcher.
 *
 * Returns 0 on success and writes the bound port to `out_bound_port` if non-NULL.
 * On error, returns a non-zero error code and writes a heap-allocated UTF-8 message to
 * `out_error_utf8` (freed via `vibearbor_runtime_string_free`) if non-NULL.
 */
int32_t vibearbor_runtime_start_dev_server(
    const char *_Nonnull config_json,
    VibeArborDynamicRequestCallback _Nullable dynamic_cb,
    VibeArborMemoryFreeFn _Nullable free_cb,
    void *_Nullable cb_ctx,
    uint16_t *_Nullable out_bound_port,
    char *_Nullable *_Nullable out_error_utf8
);

/**
 * Broadcasts a JSON text frame to all connected `/__vibearbor_hmr` WebSocket clients.
 */
void vibearbor_runtime_hmr_broadcast(const char *_Nonnull json_payload);

/**
 * Returns the number of currently connected `/__vibearbor_hmr` WebSocket clients.
 */
uint32_t vibearbor_runtime_hmr_client_count(void);

/**
 * Notifies the dev server that the given file paths changed, invalidating cached module transforms.
 * `paths_json` must be a JSON array of file paths (relative to `rootDir` or absolute).
 */
void vibearbor_runtime_notify_files_changed(const char *_Nonnull paths_json);

/**
 * Pauses (`paused != 0`) or resumes (`paused == 0`) the background stat-poll file watcher.
 */
void vibearbor_runtime_set_watcher_paused(uint8_t paused);

/**
 * Stops the HTTP/dev server bound on `port` (if any) and joins its threads.
 */
void vibearbor_runtime_stop_http_server_on_port(uint16_t port);

/**
 * Broadcasts a JSON text frame only to `/__vibearbor_hmr` WebSocket clients connected on `port`.
 */
void vibearbor_runtime_hmr_broadcast_on_port(uint16_t port, const char *_Nonnull json_payload);

/**
 * Returns the number of currently connected `/__vibearbor_hmr` WebSocket clients on `port`.
 */
uint32_t vibearbor_runtime_hmr_client_count_on_port(uint16_t port);

/**
 * Notifies the dev server on `port` that the given file paths changed, invalidating cached transforms.
 */
void vibearbor_runtime_notify_files_changed_on_port(uint16_t port, const char *_Nonnull paths_json);

#ifdef __cplusplus
}
#endif

#endif /* VIBEARBOR_FFI_H */
