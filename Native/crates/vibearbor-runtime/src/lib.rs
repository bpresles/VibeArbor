//! VibeArbor iOS native runtime C ABI implementation matching `Native/include/vibearbor_ffi.h`.

pub mod dep_bundler;
mod http;
pub mod oxc_engine;
#[cfg(feature = "full-tooling")]
pub mod prod_bundler;
pub mod tailwind_scan;
pub mod tar_extract;
#[cfg(feature = "full-tooling")]
pub mod test_hoist;
pub mod vite_server;
#[cfg(feature = "full-tooling")]
pub mod wasm_engine;
pub mod watcher;
mod ws;

use std::ffi::{c_char, c_void, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::ptr;

/// Callback invoked by the dev server and watcher to handle dynamic requests.
pub type VibeArborDynamicRequestCallback =
    Option<unsafe extern "C" fn(cb_ctx: *mut c_void, request_json: *const c_char) -> *mut c_char>;

/// Callback invoked by `vibearbor_runtime_build_bundle` for Rolldown plugin hooks.
#[cfg(feature = "full-tooling")]
pub type VibeArborBundlerPluginCallback =
    Option<unsafe extern "C" fn(cb_ctx: *mut c_void, event_json: *const c_char) -> *mut c_char>;

/// Callback invoked to free buffers returned by `VibeArborDynamicRequestCallback` or `VibeArborBundlerPluginCallback`.
pub type VibeArborMemoryFreeFn = Option<unsafe extern "C" fn(ptr: *mut c_void)>;

const RUNTIME_VERSION: &[u8] = b"vibearbor-runtime 0.2.0 (oxc + safe-tar + tailwind; M0 ABI)\0";
const RUNTIME_VERSION_LINE: &str = "vibearbor-runtime 0.2.0 (oxc + safe-tar + tailwind; M0 ABI)\n";

/// C-compatible command execution result matching `VibeArborCommandResult`.
#[repr(C)]
pub struct VibeArborCommandResult {
    pub exit_code: i32,
    pub stdout_utf8: *mut c_char,
    pub stderr_utf8: *mut c_char,
}

/// C-compatible module transform/check result matching `VibeArborTransformResult`.
#[repr(C)]
pub struct VibeArborTransformResult {
    pub exit_code: i32,
    pub code_utf8: *mut c_char,
    pub map_utf8: *mut c_char,
    pub exports_json: *mut c_char,
    pub error_utf8: *mut c_char,
}

fn into_c_string_ptr(s: &str) -> *mut c_char {
    let sanitized = if s.contains('\0') {
        s.replace('\0', "")
    } else {
        s.to_owned()
    };
    match CString::new(sanitized) {
        Ok(cstr) => cstr.into_raw(),
        Err(_) => ptr::null_mut(),
    }
}

fn into_opt_c_string_ptr(opt: Option<String>) -> *mut c_char {
    match opt {
        Some(s) => into_c_string_ptr(&s),
        None => ptr::null_mut(),
    }
}

unsafe fn read_required_c_str<'a>(ptr: *const c_char, label: &str) -> Result<&'a str, String> {
    if ptr.is_null() {
        return Err(format!("null pointer for required argument '{label}'"));
    }
    // SAFETY: Caller guarantees `ptr` is a valid NUL-terminated string when non-null.
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map_err(|_| format!("invalid UTF-8 in argument '{label}'"))
}

unsafe fn read_optional_c_str<'a>(
    ptr: *const c_char,
    label: &str,
) -> Result<Option<&'a str>, String> {
    if ptr.is_null() {
        return Ok(None);
    }
    // SAFETY: Caller guarantees `ptr` is a valid NUL-terminated string when non-null.
    unsafe { CStr::from_ptr(ptr) }
        .to_str()
        .map(Some)
        .map_err(|_| format!("invalid UTF-8 in argument '{label}'"))
}

fn make_command_result(exit_code: i32, stdout: &str, stderr: &str) -> VibeArborCommandResult {
    VibeArborCommandResult {
        exit_code,
        stdout_utf8: into_c_string_ptr(stdout),
        stderr_utf8: into_c_string_ptr(stderr),
    }
}

fn make_transform_error(message: &str) -> VibeArborTransformResult {
    VibeArborTransformResult {
        exit_code: 1,
        code_utf8: ptr::null_mut(),
        map_utf8: ptr::null_mut(),
        exports_json: ptr::null_mut(),
        error_utf8: into_c_string_ptr(message),
    }
}

// ---------------------------------------------------------------------------
// M0 Backward-Compatible C ABI Functions
// ---------------------------------------------------------------------------

/// Returns a static NUL-terminated runtime version string.
#[no_mangle]
pub extern "C" fn vibearbor_runtime_version() -> *const c_char {
    RUNTIME_VERSION.as_ptr().cast()
}

/// Starts (or restarts) the runtime HTTP + WebSocket loopback server.
///
/// # Safety
/// - `root_dir`, if non-null, must point to a valid NUL-terminated C string.
/// - `out_bound_port`, if non-null, must be writable for a `u16`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_start_http_server(
    requested_port: u16,
    root_dir: *const c_char,
    allow_lan: u8,
    out_bound_port: *mut u16,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let parsed_root = if root_dir.is_null() {
            None
        } else {
            // SAFETY: Caller guarantees `root_dir` is a valid NUL-terminated string when non-null.
            let cstr = unsafe { CStr::from_ptr(root_dir) };
            match cstr.to_str() {
                Ok(s) if !s.is_empty() => Some(PathBuf::from(s)),
                Ok(_) => None,
                Err(_) => return http::StartError::InvalidRootDir as i32,
            }
        };

        match http::start_server(requested_port, parsed_root, allow_lan != 0) {
            Ok(bound_port) => {
                if !out_bound_port.is_null() {
                    // SAFETY: Caller guarantees `out_bound_port` is writable when non-null.
                    unsafe {
                        *out_bound_port = bound_port;
                    }
                }
                0
            }
            Err(err) => err as i32,
        }
    }));

    result.unwrap_or(-99)
}

/// Stops any running runtime HTTP/WebSocket server and joins its threads.
#[no_mangle]
pub extern "C" fn vibearbor_runtime_stop_http_server() {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        http::stop_server();
    }));
}

/// Stops the runtime HTTP/WebSocket server bound on `port` (if any) and joins its threads.
#[no_mangle]
pub extern "C" fn vibearbor_runtime_stop_http_server_on_port(port: u16) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        http::stop_server_on_port(port);
    }));
}

/// Executes a simulated runtime command (`--version`, `echo`, `eval`).
///
/// # Safety
/// - When `argc > 0` and `argv` is non-null, `argv[0..argc]` must be readable and
///   each non-null entry must point to a valid NUL-terminated C string.
/// - `cwd`, if non-null, must point to a valid NUL-terminated C string.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_exec(
    argc: i32,
    argv: *const *const c_char,
    cwd: *const c_char,
) -> VibeArborCommandResult {
    let result = catch_unwind(AssertUnwindSafe(|| {
        if argc <= 0 || argv.is_null() {
            return make_command_result(
                127,
                "",
                "vibearbor-runtime: missing command arguments (supported: --version, echo, eval)\n",
            );
        }

        let _cwd_str: Option<&str> = if cwd.is_null() {
            None
        } else {
            // SAFETY: Caller guarantees `cwd` is a valid NUL-terminated C string when non-null.
            unsafe { CStr::from_ptr(cwd) }.to_str().ok()
        };

        let mut args = Vec::with_capacity(argc as usize);
        for i in 0..(argc as usize) {
            // SAFETY: Caller guarantees `argv` has `argc` readable elements.
            let ptr = unsafe { *argv.add(i) };
            if ptr.is_null() {
                return make_command_result(
                    127,
                    "",
                    "vibearbor-runtime: null argument pointer in argv\n",
                );
            }
            // SAFETY: Caller guarantees non-null `argv[i]` is NUL-terminated.
            let arg = unsafe { CStr::from_ptr(ptr) }
                .to_string_lossy()
                .into_owned();
            args.push(arg);
        }

        let Some(cmd) = args.first().map(String::as_str) else {
            return make_command_result(
                127,
                "",
                "vibearbor-runtime: missing command arguments (supported: --version, echo, eval)\n",
            );
        };

        match cmd {
            "--version" => make_command_result(0, RUNTIME_VERSION_LINE, ""),
            "echo" => {
                let mut out = args[1..].join(" ");
                out.push('\n');
                make_command_result(0, &out, "")
            }
            "eval" => {
                let expr = args[1..].join(" ");
                if expr.trim().is_empty() {
                    make_command_result(1, "", "vibearbor-runtime eval: missing expression\n")
                } else {
                    let out = format!("[vibearbor-runtime eval] {expr}\n");
                    make_command_result(0, &out, "")
                }
            }
            other => {
                let err = format!(
                    "vibearbor-runtime: unknown command '{other}' (supported: --version, echo, eval)\n"
                );
                make_command_result(127, "", &err)
            }
        }
    }));

    result.unwrap_or_else(|_| make_command_result(1, "", "vibearbor-runtime: internal error\n"))
}

/// Frees the heap-allocated UTF-8 strings inside `VibeArborCommandResult`.
///
/// # Safety
/// `result.stdout_utf8` and `result.stderr_utf8` must either be null or have been
/// allocated by `vibearbor_runtime_exec` and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_command_result_free(result: VibeArborCommandResult) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !result.stdout_utf8.is_null() {
            // SAFETY: Allocated by `CString::into_raw`.
            unsafe {
                let _ = CString::from_raw(result.stdout_utf8);
            }
        }
        if !result.stderr_utf8.is_null() {
            // SAFETY: Allocated by `CString::into_raw`.
            unsafe {
                let _ = CString::from_raw(result.stderr_utf8);
            }
        }
    }));
}

/// Backward-compatible alias for `vibearbor_command_result_free`.
///
/// # Safety
/// Same safety requirements as `vibearbor_command_result_free`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_result_free(result: VibeArborCommandResult) {
    // SAFETY: Identical ownership contract as `vibearbor_command_result_free`.
    unsafe {
        vibearbor_command_result_free(result);
    }
}

// ---------------------------------------------------------------------------
// M8.1 C ABI Functions
// ---------------------------------------------------------------------------

/// Transforms or syntax-checks a JS/TS/JSX/TSX/SVG module in-process using `oxc`.
///
/// # Safety
/// Non-null pointers must point to valid NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_transform_module(
    source_utf8: *const c_char,
    filename_utf8: *const c_char,
    mode_utf8: *const c_char,
    defines_json: *const c_char,
) -> VibeArborTransformResult {
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees non-null pointers are valid NUL-terminated C strings.
        let source = match unsafe { read_required_c_str(source_utf8, "source_utf8") } {
            Ok(s) => s,
            Err(err) => return make_transform_error(&err),
        };
        let filename = match unsafe { read_required_c_str(filename_utf8, "filename_utf8") } {
            Ok(s) => s,
            Err(err) => return make_transform_error(&err),
        };
        let mode = match unsafe { read_required_c_str(mode_utf8, "mode_utf8") } {
            Ok(s) => s,
            Err(err) => return make_transform_error(&err),
        };
        let defines = match unsafe { read_optional_c_str(defines_json, "defines_json") } {
            Ok(s) => s,
            Err(err) => return make_transform_error(&err),
        };

        let out = oxc_engine::transform_module(source, filename, mode, defines);
        VibeArborTransformResult {
            exit_code: out.exit_code,
            code_utf8: into_opt_c_string_ptr(out.code),
            map_utf8: into_opt_c_string_ptr(out.map),
            exports_json: into_opt_c_string_ptr(out.exports_json),
            error_utf8: into_opt_c_string_ptr(out.error),
        }
    }));

    result.unwrap_or_else(|_| make_transform_error("vibearbor-runtime: internal panic"))
}

/// Resolves a module `specifier` from `importer_path` via `oxc_resolver`.
///
/// # Safety
/// Non-null pointers must point to valid NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_resolve_specifier(
    specifier: *const c_char,
    importer_path: *const c_char,
    options_json: *const c_char,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees non-null pointers are valid NUL-terminated C strings.
        let spec = match unsafe { read_required_c_str(specifier, "specifier") } {
            Ok(s) => s,
            Err(err) => return into_c_string_ptr(&serde_json::json!({ "error": err }).to_string()),
        };
        let importer = match unsafe { read_required_c_str(importer_path, "importer_path") } {
            Ok(s) => s,
            Err(err) => return into_c_string_ptr(&serde_json::json!({ "error": err }).to_string()),
        };
        let options = match unsafe { read_optional_c_str(options_json, "options_json") } {
            Ok(s) => s,
            Err(err) => return into_c_string_ptr(&serde_json::json!({ "error": err }).to_string()),
        };

        let json = oxc_engine::resolve_specifier(spec, importer, options);
        into_c_string_ptr(&json)
    }));

    result.unwrap_or_else(|_| {
        into_c_string_ptr(r#"{"error":"vibearbor-runtime: internal panic"}"#)
    })
}

/// Frees all heap-allocated UTF-8 strings inside `VibeArborTransformResult`.
///
/// # Safety
/// Every non-null field must have been allocated by `vibearbor_runtime_transform_module`
/// and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_transform_result_free(result: VibeArborTransformResult) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Each field was allocated via `CString::into_raw` by this crate.
        unsafe {
            vibearbor_runtime_string_free(result.code_utf8);
            vibearbor_runtime_string_free(result.map_utf8);
            vibearbor_runtime_string_free(result.exports_json);
            vibearbor_runtime_string_free(result.error_utf8);
        }
    }));
}

/// Scans `root_dir` (or only paths in `changed_paths_json`) for Tailwind CSS candidates.
///
/// # Safety
/// Non-null pointers must point to valid NUL-terminated UTF-8 C strings.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_scan_tailwind_candidates(
    root_dir: *const c_char,
    changed_paths_json: *const c_char,
) -> *mut c_char {
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees non-null pointers are valid NUL-terminated C strings.
        let root = match unsafe { read_required_c_str(root_dir, "root_dir") } {
            Ok(s) => s,
            Err(err) => return into_c_string_ptr(&serde_json::json!({ "error": err }).to_string()),
        };
        let changed =
            match unsafe { read_optional_c_str(changed_paths_json, "changed_paths_json") } {
                Ok(s) => s,
                Err(err) => {
                    return into_c_string_ptr(&serde_json::json!({ "error": err }).to_string())
                }
            };

        let json = tailwind_scan::scan_tailwind_candidates(Path::new(root), changed);
        into_c_string_ptr(&json)
    }));

    result.unwrap_or_else(|_| {
        into_c_string_ptr(r#"{"error":"vibearbor-runtime: internal panic"}"#)
    })
}

/// Safely extracts an npm `.tgz` archive into `dest_dir` with App Store Guideline 2.5.2 gating.
///
/// # Safety
/// - `tgz_path` and `dest_dir` must point to valid NUL-terminated UTF-8 C strings.
/// - `out_report_json`, if non-null, must be writable for a `*mut c_char`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_extract_npm_tgz(
    tgz_path: *const c_char,
    dest_dir: *const c_char,
    is_optional: u8,
    out_report_json: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let write_report = |json: &str| {
            if !out_report_json.is_null() {
                // SAFETY: Caller guarantees `out_report_json` is writable when non-null.
                unsafe {
                    *out_report_json = into_c_string_ptr(json);
                }
            }
        };

        // SAFETY: Caller guarantees non-null pointers are valid NUL-terminated C strings.
        let tgz = match unsafe { read_required_c_str(tgz_path, "tgz_path") } {
            Ok(s) => s,
            Err(err) => {
                write_report(&serde_json::json!({ "status": "error", "reason": err }).to_string());
                return 1;
            }
        };
        let dest = match unsafe { read_required_c_str(dest_dir, "dest_dir") } {
            Ok(s) => s,
            Err(err) => {
                write_report(&serde_json::json!({ "status": "error", "reason": err }).to_string());
                return 1;
            }
        };

        let (code, report_json) =
            tar_extract::extract_npm_tgz(Path::new(tgz), Path::new(dest), is_optional != 0);
        write_report(&report_json);
        code
    }));

    result.unwrap_or_else(|_| {
        if !out_report_json.is_null() {
            // SAFETY: Caller guarantees `out_report_json` is writable when non-null.
            unsafe {
                *out_report_json =
                    into_c_string_ptr(r#"{"status":"error","reason":"internal panic"}"#);
            }
        }
        1
    })
}

/// Evicts internal resolver and runtime caches to release memory under pressure.
#[no_mangle]
pub extern "C" fn vibearbor_runtime_evict_caches() {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        oxc_engine::evict_caches();
        vite_server::evict_caches();
    }));
}

// ---------------------------------------------------------------------------
// M8.3 C ABI Functions
// ---------------------------------------------------------------------------

/// Pre-bundles CJS/ESM npm dependencies into ES modules under `out_dir`.
///
/// # Safety
/// - `project_root` and `out_dir` must point to valid NUL-terminated UTF-8 C strings.
/// - `options_json`, if non-null, must point to a valid NUL-terminated UTF-8 C string.
/// - `out_report_json`, if non-null, must be writable for a `*mut c_char`.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_prebundle_deps(
    project_root: *const c_char,
    out_dir: *const c_char,
    options_json: *const c_char,
    out_report_json: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let write_report = |json: &str| {
            if !out_report_json.is_null() {
                // SAFETY: Caller guarantees `out_report_json` is writable when non-null.
                unsafe {
                    *out_report_json = into_c_string_ptr(json);
                }
            }
        };

        // SAFETY: Caller guarantees non-null pointers are valid NUL-terminated C strings.
        let root = match unsafe { read_required_c_str(project_root, "project_root") } {
            Ok(s) => s,
            Err(err) => {
                write_report(&serde_json::json!({ "status": "error", "error": err }).to_string());
                return 1;
            }
        };
        let out = match unsafe { read_required_c_str(out_dir, "out_dir") } {
            Ok(s) => s,
            Err(err) => {
                write_report(&serde_json::json!({ "status": "error", "error": err }).to_string());
                return 1;
            }
        };
        let opts = match unsafe { read_optional_c_str(options_json, "options_json") } {
            Ok(s) => s,
            Err(err) => {
                write_report(&serde_json::json!({ "status": "error", "error": err }).to_string());
                return 1;
            }
        };

        match dep_bundler::prebundle_deps(Path::new(root), Path::new(out), opts) {
            Ok(report_json) => {
                write_report(&report_json);
                0
            }
            Err(err) => {
                write_report(&serde_json::json!({ "status": "error", "error": err }).to_string());
                1
            }
        }
    }));

    result.unwrap_or_else(|_| {
        if !out_report_json.is_null() {
            // SAFETY: Caller guarantees `out_report_json` is writable when non-null.
            unsafe {
                *out_report_json =
                    into_c_string_ptr(r#"{"status":"error","error":"internal panic"}"#);
            }
        }
        1
    })
}

/// Starts (or restarts) the Vite/Bun dev server and optional stat-poll watcher.
///
/// # Safety
/// - `config_json` must point to a valid NUL-terminated UTF-8 C string.
/// - `dynamic_cb` / `free_cb` / `cb_ctx` must remain thread-safe and valid while the server runs.
/// - `out_bound_port` and `out_error_utf8`, if non-null, must be writable.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_start_dev_server(
    config_json: *const c_char,
    dynamic_cb: VibeArborDynamicRequestCallback,
    free_cb: VibeArborMemoryFreeFn,
    cb_ctx: *mut c_void,
    out_bound_port: *mut u16,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let write_err = |msg: &str| {
            if !out_error_utf8.is_null() {
                // SAFETY: Caller guarantees `out_error_utf8` is writable when non-null.
                unsafe {
                    *out_error_utf8 = into_c_string_ptr(msg);
                }
            }
        };

        // SAFETY: Caller guarantees `config_json` is a valid NUL-terminated C string when non-null.
        let cfg = match unsafe { read_required_c_str(config_json, "config_json") } {
            Ok(s) => s,
            Err(err) => {
                write_err(&err);
                return 1;
            }
        };

        match http::start_dev_server(cfg, dynamic_cb, free_cb, cb_ctx) {
            Ok(port) => {
                if !out_bound_port.is_null() {
                    // SAFETY: Caller guarantees `out_bound_port` is writable when non-null.
                    unsafe {
                        *out_bound_port = port;
                    }
                }
                0
            }
            Err(err) => {
                write_err(&err);
                1
            }
        }
    }));

    result.unwrap_or_else(|_| {
        if !out_error_utf8.is_null() {
            // SAFETY: Caller guarantees `out_error_utf8` is writable when non-null.
            unsafe {
                *out_error_utf8 = into_c_string_ptr("vibearbor-runtime: internal panic");
            }
        }
        -99
    })
}

/// Broadcasts a JSON payload string to all connected `/__vibearbor_hmr` WebSocket clients.
///
/// # Safety
/// `json_payload` must point to a valid NUL-terminated UTF-8 C string when non-null.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_hmr_broadcast(json_payload: *const c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Ok(payload) = unsafe { read_required_c_str(json_payload, "json_payload") } {
            let _ = ws::hmr_broadcast(payload);
        }
    }));
}

/// Broadcasts a JSON payload string only to `/__vibearbor_hmr` WebSocket clients connected on `port`.
///
/// # Safety
/// `json_payload` must point to a valid NUL-terminated UTF-8 C string when non-null.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_hmr_broadcast_on_port(
    port: u16,
    json_payload: *const c_char,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Ok(payload) = unsafe { read_required_c_str(json_payload, "json_payload") } {
            let _ = ws::hmr_broadcast_on_port(port, payload);
        }
    }));
}

/// Returns the number of currently connected `/__vibearbor_hmr` WebSocket clients.
#[no_mangle]
pub extern "C" fn vibearbor_runtime_hmr_client_count() -> u32 {
    catch_unwind(AssertUnwindSafe(ws::hmr_client_count)).unwrap_or(0)
}

/// Returns the number of currently connected `/__vibearbor_hmr` WebSocket clients on `port`.
#[no_mangle]
pub extern "C" fn vibearbor_runtime_hmr_client_count_on_port(port: u16) -> u32 {
    catch_unwind(AssertUnwindSafe(|| ws::hmr_client_count_on_port(port))).unwrap_or(0)
}

/// Notifies the dev server that files changed, invalidating cached module transforms.
///
/// # Safety
/// `paths_json` must point to a valid NUL-terminated UTF-8 C string when non-null.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_notify_files_changed(paths_json: *const c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Ok(paths) = unsafe { read_required_c_str(paths_json, "paths_json") } {
            http::notify_files_changed(paths);
        }
    }));
}

/// Notifies the dev server on `port` that files changed, invalidating cached module transforms.
///
/// # Safety
/// `paths_json` must point to a valid NUL-terminated UTF-8 C string when non-null.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_notify_files_changed_on_port(
    port: u16,
    paths_json: *const c_char,
) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if let Ok(paths) = unsafe { read_required_c_str(paths_json, "paths_json") } {
            http::notify_files_changed_on_port(port, paths);
        }
    }));
}

/// Pauses (`paused != 0`) or resumes (`paused == 0`) the background stat-poll watcher.
#[no_mangle]
pub extern "C" fn vibearbor_runtime_set_watcher_paused(paused: u8) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        http::set_watcher_paused(paused != 0);
    }));
}

// ---------------------------------------------------------------------------
// M18 Full-Tooling C ABI Functions (`rolldown 1.6.0` + `oxc_minifier`)
// ---------------------------------------------------------------------------

/// Runs a production bundle using `rolldown` inside `sandboxRoot`.
///
/// # Safety
/// - `build_config_json` must point to a valid NUL-terminated UTF-8 C string.
/// - `plugin_cb`, `free_cb`, and `cb_ctx` must remain thread-safe and valid for the duration of the call.
/// - `out_report_json`, if non-null, must be writable for a `*mut c_char`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_build_bundle(
    build_config_json: *const c_char,
    plugin_cb: VibeArborBundlerPluginCallback,
    free_cb: VibeArborMemoryFreeFn,
    cb_ctx: *mut c_void,
    out_report_json: *mut *mut c_char,
) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(|| {
        let write_report = |json: &str| {
            if !out_report_json.is_null() {
                // SAFETY: Caller guarantees `out_report_json` is writable when non-null.
                unsafe {
                    *out_report_json = into_c_string_ptr(json);
                }
            }
        };

        // SAFETY: Caller guarantees `build_config_json` is a valid NUL-terminated C string when non-null.
        let cfg = match unsafe { read_required_c_str(build_config_json, "build_config_json") } {
            Ok(s) => s,
            Err(err) => {
                write_report(&prod_bundler::BuildReportJson::error_report(err).to_json_string());
                return 1;
            }
        };

        match prod_bundler::build_bundle(cfg, plugin_cb, free_cb, cb_ctx) {
            Ok(report) => {
                let code = report.exit_code;
                write_report(&report.to_json_string());
                code
            }
            Err(err_report) => {
                let code = if err_report.exit_code == 0 {
                    1
                } else {
                    err_report.exit_code
                };
                write_report(&err_report.to_json_string());
                code
            }
        }
    }));

    result.unwrap_or_else(|_| {
        if !out_report_json.is_null() {
            // SAFETY: Caller guarantees `out_report_json` is writable when non-null.
            unsafe {
                *out_report_json = into_c_string_ptr(
                    &prod_bundler::BuildReportJson::error_report("vibearbor-runtime: internal panic")
                        .to_json_string(),
                );
            }
        }
        -99
    })
}

/// Minifies a JS/TS/JSX module using `oxc_minifier` + `oxc_codegen`.
///
/// # Safety
/// Non-null pointers must point to valid NUL-terminated UTF-8 C strings.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_minify_module(
    source_utf8: *const c_char,
    filename_utf8: *const c_char,
    options_json: *const c_char,
) -> VibeArborTransformResult {
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees non-null pointers are valid NUL-terminated C strings.
        let source = match unsafe { read_required_c_str(source_utf8, "source_utf8") } {
            Ok(s) => s,
            Err(err) => return make_transform_error(&err),
        };
        let filename = match unsafe { read_required_c_str(filename_utf8, "filename_utf8") } {
            Ok(s) => s,
            Err(err) => return make_transform_error(&err),
        };
        let options = match unsafe { read_required_c_str(options_json, "options_json") } {
            Ok(s) => s,
            Err(err) => return make_transform_error(&err),
        };

        let out = prod_bundler::minify_module(source, filename, options);
        VibeArborTransformResult {
            exit_code: out.exit_code,
            code_utf8: into_opt_c_string_ptr(out.code),
            map_utf8: into_opt_c_string_ptr(out.map),
            exports_json: into_opt_c_string_ptr(out.exports_json),
            error_utf8: into_opt_c_string_ptr(out.error),
        }
    }));

    result.unwrap_or_else(|_| make_transform_error("vibearbor-runtime: internal panic"))
}

/// Transforms a JS/TS/JSX module with extended options (e.g. `"test_worker_cjs"` mock hoisting).
///
/// # Safety
/// Non-null pointers must point to valid NUL-terminated UTF-8 C strings.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_transform_module_ex(
    source_utf8: *const c_char,
    filename_utf8: *const c_char,
    mode_utf8: *const c_char,
    options_json: *const c_char,
) -> VibeArborTransformResult {
    let result = catch_unwind(AssertUnwindSafe(|| {
        // SAFETY: Caller guarantees non-null pointers are valid NUL-terminated C strings.
        let source = match unsafe { read_required_c_str(source_utf8, "source_utf8") } {
            Ok(s) => s,
            Err(err) => return make_transform_error(&err),
        };
        let filename = match unsafe { read_required_c_str(filename_utf8, "filename_utf8") } {
            Ok(s) => s,
            Err(err) => return make_transform_error(&err),
        };
        let mode = match unsafe { read_required_c_str(mode_utf8, "mode_utf8") } {
            Ok(s) => s,
            Err(err) => return make_transform_error(&err),
        };
        let options = match unsafe { read_optional_c_str(options_json, "options_json") } {
            Ok(s) => s,
            Err(err) => return make_transform_error(&err),
        };

        let out = test_hoist::transform_module_ex(source, filename, mode, options);
        VibeArborTransformResult {
            exit_code: out.exit_code,
            code_utf8: into_opt_c_string_ptr(out.code),
            map_utf8: into_opt_c_string_ptr(out.map),
            exports_json: into_opt_c_string_ptr(out.exports_json),
            error_utf8: into_opt_c_string_ptr(out.error),
        }
    }));

    result.unwrap_or_else(|_| make_transform_error("vibearbor-runtime: internal panic"))
}

// ---------------------------------------------------------------------------
// M21 Full-Tooling WebAssembly C ABI Functions (`wasmi 2.0.6`)
// ---------------------------------------------------------------------------

#[cfg(feature = "full-tooling")]
pub use wasm_engine::{
    VibeArborWasmHostCallFn, VibeArborWasmMemoryView, VibeArborWasmModule, VibeArborWasmStore,
    VibeArborWasmVal,
};

/// Creates a new isolated `VibeArborWasmStore` bound to the calling thread.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_store_new(
    options_json: *const c_char,
    out_error_utf8: *mut *mut c_char,
) -> *mut VibeArborWasmStore {
    unsafe { wasm_engine::store_new(options_json, out_error_utf8) }
}

/// Frees a `VibeArborWasmStore` previously created by `vibearbor_wasm_store_new`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_store_free(store: *mut VibeArborWasmStore) {
    unsafe { wasm_engine::store_free(store) }
}

/// Frees a byte buffer allocated by the WebAssembly runtime.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_bytes_free(ptr: *mut u8, len: usize) {
    unsafe { wasm_engine::bytes_free(ptr, len) }
}

/// Validates a WebAssembly binary module.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_validate(
    bytes: *const u8,
    len: usize,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe { wasm_engine::validate(bytes, len, out_error_utf8) }
}

/// Compiles a WebAssembly binary module inside `store`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_module_compile(
    store: *mut VibeArborWasmStore,
    bytes: *const u8,
    len: usize,
    out_error_utf8: *mut *mut c_char,
) -> *mut VibeArborWasmModule {
    unsafe { wasm_engine::module_compile(store, bytes, len, out_error_utf8) }
}

/// Frees a `VibeArborWasmModule`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_module_free(module: *mut VibeArborWasmModule) {
    unsafe { wasm_engine::module_free(module) }
}

/// Returns a JSON array describing the module's imports (caller frees via `vibearbor_runtime_string_free`).
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_module_imports_json(
    module: *const VibeArborWasmModule,
) -> *mut c_char {
    unsafe { wasm_engine::module_imports_json(module) }
}

/// Returns a JSON array describing the module's exports (caller frees via `vibearbor_runtime_string_free`).
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_module_exports_json(
    module: *const VibeArborWasmModule,
) -> *mut c_char {
    unsafe { wasm_engine::module_exports_json(module) }
}

/// Returns a JSON array of base64-encoded custom section payloads matching `section_name`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_module_custom_sections_json(
    module: *const VibeArborWasmModule,
    section_name: *const c_char,
) -> *mut c_char {
    unsafe { wasm_engine::module_custom_sections_json(module, section_name) }
}

/// Instantiates a compiled module inside `store`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_instantiate(
    store: *mut VibeArborWasmStore,
    module: *const VibeArborWasmModule,
    imports_manifest_json: *const c_char,
    host_call_cb: VibeArborWasmHostCallFn,
    free_cb: VibeArborMemoryFreeFn,
    cb_ctx: *mut c_void,
    out_exports_json: *mut *mut c_char,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe {
        wasm_engine::instantiate(
            store,
            module,
            imports_manifest_json,
            host_call_cb,
            free_cb,
            cb_ctx,
            out_exports_json,
            out_error_utf8,
        )
    }
}

/// Invokes a WebAssembly function by `func_id`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_func_call(
    store: *mut VibeArborWasmStore,
    func_id: u64,
    args: *const VibeArborWasmVal,
    args_len: usize,
    out_results: *mut VibeArborWasmVal,
    results_cap: usize,
    out_results_len: *mut usize,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe {
        wasm_engine::func_call(
            store,
            func_id,
            args,
            args_len,
            out_results,
            results_cap,
            out_results_len,
            out_error_utf8,
        )
    }
}

/// Returns a JSON object `{"params":[...],"results":[...]}` for `func_id`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_func_type_json(
    store: *mut VibeArborWasmStore,
    func_id: u64,
) -> *mut c_char {
    unsafe { wasm_engine::func_type_json(store, func_id) }
}

/// Allocates a new linear memory inside `store`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_memory_new(
    store: *mut VibeArborWasmStore,
    initial_pages: u32,
    max_pages: i64,
    shared: u8,
    out_mem_id: *mut u64,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe {
        wasm_engine::memory_new(
            store,
            initial_pages,
            max_pages,
            shared,
            out_mem_id,
            out_error_utf8,
        )
    }
}

/// Reads the current linear memory pointer, size, and growth generation.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_memory_view(
    store: *mut VibeArborWasmStore,
    mem_id: u64,
    out_view: *mut VibeArborWasmMemoryView,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe { wasm_engine::memory_view(store, mem_id, out_view, out_error_utf8) }
}

/// Grows a linear memory by `delta_pages`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_memory_grow(
    store: *mut VibeArborWasmStore,
    mem_id: u64,
    delta_pages: u32,
    out_prev_pages: *mut i32,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe { wasm_engine::memory_grow(store, mem_id, delta_pages, out_prev_pages, out_error_utf8) }
}

/// Allocates a new WebAssembly table inside `store`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_table_new(
    store: *mut VibeArborWasmStore,
    elem_kind: i32,
    initial_len: u32,
    max_len: i64,
    init_val: VibeArborWasmVal,
    out_table_id: *mut u64,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe {
        wasm_engine::table_new(
            store,
            elem_kind,
            initial_len,
            max_len,
            init_val,
            out_table_id,
            out_error_utf8,
        )
    }
}

/// Returns the current element count of a table.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_table_size(
    store: *mut VibeArborWasmStore,
    table_id: u64,
    out_size: *mut u32,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe { wasm_engine::table_size(store, table_id, out_size, out_error_utf8) }
}

/// Gets the element at `index` from a table.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_table_get(
    store: *mut VibeArborWasmStore,
    table_id: u64,
    index: u32,
    out_val: *mut VibeArborWasmVal,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe { wasm_engine::table_get(store, table_id, index, out_val, out_error_utf8) }
}

/// Sets the element at `index` in a table.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_table_set(
    store: *mut VibeArborWasmStore,
    table_id: u64,
    index: u32,
    val: VibeArborWasmVal,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe { wasm_engine::table_set(store, table_id, index, val, out_error_utf8) }
}

/// Grows a table by `delta` elements initialized to `init_val`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_table_grow(
    store: *mut VibeArborWasmStore,
    table_id: u64,
    delta: u32,
    init_val: VibeArborWasmVal,
    out_prev_size: *mut i32,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe {
        wasm_engine::table_grow(
            store,
            table_id,
            delta,
            init_val,
            out_prev_size,
            out_error_utf8,
        )
    }
}

/// Creates a new WebAssembly global inside `store`.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_global_new(
    store: *mut VibeArborWasmStore,
    init_val: VibeArborWasmVal,
    is_mutable: u8,
    out_global_id: *mut u64,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe { wasm_engine::global_new(store, init_val, is_mutable, out_global_id, out_error_utf8) }
}

/// Gets the current value of a WebAssembly global.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_global_get(
    store: *mut VibeArborWasmStore,
    global_id: u64,
    out_val: *mut VibeArborWasmVal,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe { wasm_engine::global_get(store, global_id, out_val, out_error_utf8) }
}

/// Sets the value of a mutable WebAssembly global.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_global_set(
    store: *mut VibeArborWasmStore,
    global_id: u64,
    val: VibeArborWasmVal,
    out_error_utf8: *mut *mut c_char,
) -> i32 {
    unsafe { wasm_engine::global_set(store, global_id, val, out_error_utf8) }
}

/// Drains dropped `externref` IDs from `store` for JS table cleanup.
#[cfg(feature = "full-tooling")]
#[no_mangle]
pub unsafe extern "C" fn vibearbor_wasm_store_drain_dropped_externrefs(
    store: *mut VibeArborWasmStore,
    out_ids: *mut u64,
    cap: usize,
    out_len: *mut usize,
) -> i32 {
    unsafe { wasm_engine::store_drain_dropped_externrefs(store, out_ids, cap, out_len) }
}

/// Frees a heap-allocated C string returned by `vibearbor_runtime_*` functions.
///
/// # Safety
/// `ptr` must either be null or have been allocated by `vibearbor_runtime_*` and not yet freed.
#[no_mangle]
pub unsafe extern "C" fn vibearbor_runtime_string_free(ptr: *mut c_char) {
    let _ = catch_unwind(AssertUnwindSafe(|| {
        if !ptr.is_null() {
            // SAFETY: Allocated via `CString::into_raw` by this crate.
            unsafe {
                let _ = CString::from_raw(ptr);
            }
        }
    }));
}

// ---------------------------------------------------------------------------
// Comprehensive Unit & Integration Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use flate2::write::GzEncoder;
    use flate2::Compression;
    use std::fs;
    use std::io::{Read, Write};
    use std::net::TcpStream;
    use std::sync::atomic::AtomicU64;
    use std::sync::Mutex;
    use std::time::Duration;

    static TEST_SERVER_MUTEX: Mutex<()> = Mutex::new(());
    static TEST_DIR_SEQ: AtomicU64 = AtomicU64::new(1);

    fn temp_test_dir(prefix: &str) -> PathBuf {
        let seq = TEST_DIR_SEQ.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "vibearbor-runtime-test-{prefix}-{}-{seq}",
            std::process::id()
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn read_c_str_owned(ptr: *const c_char) -> String {
        assert!(!ptr.is_null());
        unsafe { CStr::from_ptr(ptr) }
            .to_str()
            .expect("valid UTF-8")
            .to_string()
    }

    // --- M0 backward-compatibility tests ---

    #[test]
    fn m0_version_and_exec_and_http_smoke_intact() {
        let version = unsafe { CStr::from_ptr(vibearbor_runtime_version()) }
            .to_str()
            .unwrap();
        assert!(version.contains("vibearbor-runtime"));

        let arg = CString::new("echo").unwrap();
        let val = CString::new("m0-ok").unwrap();
        let argv = [arg.as_ptr(), val.as_ptr()];
        let res = unsafe { vibearbor_runtime_exec(2, argv.as_ptr(), ptr::null()) };
        assert_eq!(res.exit_code, 0);
        assert_eq!(read_c_str_owned(res.stdout_utf8), "m0-ok\n");
        unsafe { vibearbor_command_result_free(res) };

        let _guard = TEST_SERVER_MUTEX.lock().unwrap();
        let mut port: u16 = 0;
        let rc = unsafe { vibearbor_runtime_start_http_server(0, ptr::null(), 0, &mut port) };
        assert_eq!(rc, 0);
        assert_ne!(port, 0);

        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        stream
            .write_all(b"GET /health HTTP/1.1\r\nHost: localhost\r\n\r\n")
            .unwrap();
        let mut resp = String::new();
        let _ = stream.read_to_string(&mut resp);
        assert!(resp.contains(r#""status":"ok""#));

        vibearbor_runtime_stop_http_server();
    }

    // --- oxc_engine tests ---

    #[test]
    fn oxc_browser_esm_transforms_ts_tsx_and_defines() {
        let src = CString::new(
            r#"
            import type { FC } from "react";
            import { useState } from "react";
            interface Props { title: string; }
            export const mode = process.env.NODE_ENV;
            export const App: FC<Props> = ({ title }) => {
                const [count] = useState<number>(0);
                return <div className="p-4">{title}:{count}</div>;
            };
            export default App;
            "#,
        )
        .unwrap();
        let file = CString::new("src/App.tsx").unwrap();
        let mode = CString::new("browser_esm").unwrap();
        let defines = CString::new(r#"{"process.env.NODE_ENV":"\"production\""}"#).unwrap();

        let res = unsafe {
            vibearbor_runtime_transform_module(
                src.as_ptr(),
                file.as_ptr(),
                mode.as_ptr(),
                defines.as_ptr(),
            )
        };
        assert_eq!(res.exit_code, 0);
        let code = read_c_str_owned(res.code_utf8);
        assert!(!code.contains("interface Props"));
        assert!(!code.contains(": FC<Props>"));
        assert!(code.contains("\"production\""));
        assert!(!code.contains("process.env.NODE_ENV"));
        assert!(code.contains("react/jsx-runtime"));

        let map = read_c_str_owned(res.map_utf8);
        assert!(map.contains("\"mappings\""));

        let exports_str = read_c_str_owned(res.exports_json);
        let exports_val: serde_json::Value = serde_json::from_str(&exports_str).unwrap();
        let imports = exports_val["imports"].as_array().unwrap();
        assert!(imports.iter().any(|v| v == "react"));
        assert!(imports.iter().any(|v| v == "react/jsx-runtime"));
        let exports = exports_val["exports"].as_array().unwrap();
        assert!(exports.iter().any(|v| v == "App"));
        assert!(exports.iter().any(|v| v == "mode"));
        assert!(exports.iter().any(|v| v == "default"));

        unsafe { vibearbor_transform_result_free(res) };
    }

    #[test]
    fn oxc_worker_cjs_emits_live_bindings_and_rewrites_imports() {
        let src = CString::new(
            r#"
            import defVal, { count, inc } from "./counter";
            export let total: number = 1;
            export function add(n: number) {
                total += n;
                inc();
                return count + total + defVal;
            }
            export default function main() {
                return { count, total };
            }
            "#,
        )
        .unwrap();
        let file = CString::new("worker.ts").unwrap();
        let mode = CString::new("worker_cjs").unwrap();

        let res = unsafe {
            vibearbor_runtime_transform_module(
                src.as_ptr(),
                file.as_ptr(),
                mode.as_ptr(),
                ptr::null(),
            )
        };
        assert_eq!(res.exit_code, 0);
        let code = read_c_str_owned(res.code_utf8);
        assert!(code.contains(r#"Object.defineProperty(exports, "__esModule""#));
        assert!(code.contains(r#"Object.defineProperty(exports, "total""#));
        assert!(code.contains(r#"Object.defineProperty(exports, "add""#));
        assert!(code.contains(r#"Object.defineProperty(exports, "default""#));
        assert!(code.contains("get: () => total"));
        assert!(code.contains(r#"require("./counter")"#));
        assert!(code.contains("__vibearbor_imp_0.count"));
        assert!(code.contains("__vibearbor_imp_0.default"));
        assert!(code.contains("(0, __vibearbor_imp_0.inc)()"));
        assert!(!code.contains("import "));
        assert!(!code.contains("export "));

        unsafe { vibearbor_transform_result_free(res) };
    }

    #[test]
    fn oxc_check_mode_reports_structured_syntax_diagnostics() {
        let bad_src = CString::new("const x: number = ;\n").unwrap();
        let file = CString::new("broken.ts").unwrap();
        let mode = CString::new("check").unwrap();

        let res = unsafe {
            vibearbor_runtime_transform_module(
                bad_src.as_ptr(),
                file.as_ptr(),
                mode.as_ptr(),
                ptr::null(),
            )
        };
        assert_eq!(res.exit_code, 1);
        let err = read_c_str_owned(res.error_utf8);
        assert!(!err.is_empty());
        let diag_json = read_c_str_owned(res.exports_json);
        let diags: Vec<serde_json::Value> = serde_json::from_str(&diag_json).unwrap();
        assert!(!diags.is_empty());
        assert_eq!(diags[0]["severity"], "error");
        assert_eq!(diags[0]["line"], 1);
        unsafe { vibearbor_transform_result_free(res) };

        let ok_src = CString::new("export const x: number = 42;\n").unwrap();
        let ok_res = unsafe {
            vibearbor_runtime_transform_module(
                ok_src.as_ptr(),
                file.as_ptr(),
                mode.as_ptr(),
                ptr::null(),
            )
        };
        assert_eq!(ok_res.exit_code, 0);
        assert!(ok_res.error_utf8.is_null());
        assert_eq!(read_c_str_owned(ok_res.exports_json), "[]");
        unsafe { vibearbor_transform_result_free(ok_res) };
    }

    #[test]
    fn oxc_svgr_converts_svg_attributes_and_forwards_props() {
        let svg = CString::new(
            r#"<?xml version="1.0" encoding="UTF-8"?>
            <svg class="icon-sm" viewBox="0 0 24 24" stroke-width="2" fill="none">
                <path stroke-linecap="round" d="M5 12h14" />
            </svg>"#,
        )
        .unwrap();
        let file = CString::new("arrow-right.svg").unwrap();
        let mode = CString::new("svgr").unwrap();

        let res = unsafe {
            vibearbor_runtime_transform_module(svg.as_ptr(), file.as_ptr(), mode.as_ptr(), ptr::null())
        };
        assert_eq!(res.exit_code, 0);
        let code = read_c_str_owned(res.code_utf8);
        assert!(code.contains("export default function SvgArrowRight(props)"));
        assert!(code.contains("className"));
        assert!(code.contains("strokeWidth"));
        assert!(code.contains("strokeLinecap"));
        assert!(code.contains("...props"));
        unsafe { vibearbor_transform_result_free(res) };
    }

    #[test]
    fn oxc_resolver_resolves_relative_exports_conditions_and_tsconfig_paths() {
        let root = temp_test_dir("resolver");
        fs::create_dir_all(root.join("src/components")).unwrap();
        fs::create_dir_all(root.join("node_modules/pkg-exports/dist")).unwrap();

        fs::write(root.join("src/index.ts"), "export {};").unwrap();
        fs::write(root.join("src/helper.ts"), "export const h = 1;").unwrap();
        fs::write(root.join("src/components/Button.tsx"), "export const Button = () => null;")
            .unwrap();
        fs::write(
            root.join("tsconfig.json"),
            r#"{
                "compilerOptions": {
                    "baseUrl": ".",
                    "paths": {
                        "@ui/*": ["src/components/*"]
                    }
                }
            }"#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/pkg-exports/package.json"),
            r#"{
                "name": "pkg-exports",
                "exports": {
                    ".": {
                        "browser": "./dist/browser.js",
                        "default": "./dist/node.js"
                    }
                }
            }"#,
        )
        .unwrap();
        fs::write(root.join("node_modules/pkg-exports/dist/browser.js"), "").unwrap();
        fs::write(root.join("node_modules/pkg-exports/dist/node.js"), "").unwrap();

        let importer = CString::new(root.join("src/index.ts").to_str().unwrap()).unwrap();

        // 1. Relative file resolution
        let spec_rel = CString::new("./helper").unwrap();
        let out_rel_ptr = unsafe {
            vibearbor_runtime_resolve_specifier(spec_rel.as_ptr(), importer.as_ptr(), ptr::null())
        };
        let out_rel: serde_json::Value =
            serde_json::from_str(&read_c_str_owned(out_rel_ptr)).unwrap();
        unsafe { vibearbor_runtime_string_free(out_rel_ptr) };
        assert_eq!(
            fs::canonicalize(out_rel["resolved"].as_str().unwrap()).unwrap(),
            fs::canonicalize(root.join("src/helper.ts")).unwrap()
        );

        // 2. package.json exports + conditions
        let spec_pkg = CString::new("pkg-exports").unwrap();
        let opts_pkg = CString::new(r#"{"conditions":["browser","default"]}"#).unwrap();
        let out_pkg_ptr = unsafe {
            vibearbor_runtime_resolve_specifier(
                spec_pkg.as_ptr(),
                importer.as_ptr(),
                opts_pkg.as_ptr(),
            )
        };
        let out_pkg: serde_json::Value =
            serde_json::from_str(&read_c_str_owned(out_pkg_ptr)).unwrap();
        unsafe { vibearbor_runtime_string_free(out_pkg_ptr) };
        assert!(out_pkg["resolved"]
            .as_str()
            .unwrap()
            .ends_with("dist/browser.js"));

        // 3. tsconfig.json paths
        let spec_ts = CString::new("@ui/Button").unwrap();
        let opts_ts = CString::new(
            serde_json::json!({
                "tsconfig_path": root.join("tsconfig.json").to_str().unwrap()
            })
            .to_string(),
        )
        .unwrap();
        let out_ts_ptr = unsafe {
            vibearbor_runtime_resolve_specifier(
                spec_ts.as_ptr(),
                importer.as_ptr(),
                opts_ts.as_ptr(),
            )
        };
        let out_ts: serde_json::Value =
            serde_json::from_str(&read_c_str_owned(out_ts_ptr)).unwrap();
        unsafe { vibearbor_runtime_string_free(out_ts_ptr) };
        assert_eq!(
            fs::canonicalize(out_ts["resolved"].as_str().unwrap()).unwrap(),
            fs::canonicalize(root.join("src/components/Button.tsx")).unwrap()
        );

        vibearbor_runtime_evict_caches();
        let _ = fs::remove_dir_all(&root);
    }

    // --- tar_extract tests ---

    fn build_tgz(path: &Path, build_fn: impl FnOnce(&mut tar::Builder<GzEncoder<fs::File>>)) {
        let f = fs::File::create(path).unwrap();
        let gz = GzEncoder::new(f, Compression::default());
        let mut builder = tar::Builder::new(gz);
        build_fn(&mut builder);
        let gz = builder.into_inner().unwrap();
        gz.finish().unwrap();
    }

    fn append_tar_bytes(
        builder: &mut tar::Builder<GzEncoder<fs::File>>,
        name: &str,
        data: &[u8],
    ) {
        let mut header = tar::Header::new_gnu();
        header.set_size(data.len() as u64);
        header.set_mode(0o644);
        header.set_cksum();
        builder.append_data(&mut header, name, data).unwrap();
    }

    fn append_raw_tar_path(
        builder: &mut tar::Builder<GzEncoder<fs::File>>,
        raw_path_bytes: &[u8],
        entry_type: tar::EntryType,
        link_bytes: Option<&[u8]>,
        data: &[u8],
    ) {
        let mut header = tar::Header::new_ustar();
        header.set_entry_type(entry_type);
        header.set_size(data.len() as u64);
        header.set_mode(0o644);
        let raw = header.as_mut_bytes();
        let name_len = raw_path_bytes.len().min(100);
        raw[..name_len].copy_from_slice(&raw_path_bytes[..name_len]);
        if let Some(link) = link_bytes {
            let l_len = link.len().min(100);
            raw[157..157 + l_len].copy_from_slice(&link[..l_len]);
        }
        header.set_cksum();
        builder.append(&header, data).unwrap();
    }

    #[test]
    fn tar_extract_valid_npm_tarball_strips_package_and_allows_wasm() {
        let root = temp_test_dir("tar-valid");
        let tgz = root.join("pkg.tgz");
        let dest = root.join("out_pkg");

        build_tgz(&tgz, |b| {
            append_tar_bytes(b, "package/package.json", br#"{"name":"demo"}"#);
            append_tar_bytes(b, "package/index.js", b"export const x = 1;\n");
            // Valid WASM magic header `\0asm\x01\0\0\0`
            append_tar_bytes(b, "package/lib/core.wasm", b"\x00asm\x01\x00\x00\x00");
        });

        let tgz_c = CString::new(tgz.to_str().unwrap()).unwrap();
        let dest_c = CString::new(dest.to_str().unwrap()).unwrap();
        let mut report_ptr: *mut c_char = ptr::null_mut();

        let code = unsafe {
            vibearbor_runtime_extract_npm_tgz(tgz_c.as_ptr(), dest_c.as_ptr(), 0, &mut report_ptr)
        };
        assert_eq!(code, 0);
        let report: serde_json::Value =
            serde_json::from_str(&read_c_str_owned(report_ptr)).unwrap();
        unsafe { vibearbor_runtime_string_free(report_ptr) };

        assert_eq!(report["status"], "ok");
        assert_eq!(report["extractedFiles"], 3);
        assert_eq!(report["wasmFiles"], serde_json::json!(["lib/core.wasm"]));
        assert!(dest.join("package.json").is_file());
        assert!(dest.join("index.js").is_file());
        assert!(dest.join("lib/core.wasm").is_file());

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn tar_extract_rejects_path_traversal_and_escaping_symlink() {
        let root = temp_test_dir("tar-sec");

        // 1. Path traversal `../evil.txt`
        let tgz_trav = root.join("trav.tgz");
        let dest_trav = root.join("dest_trav");
        build_tgz(&tgz_trav, |b| {
            append_raw_tar_path(
                b,
                b"package/../../evil.txt",
                tar::EntryType::Regular,
                None,
                b"bad",
            );
        });
        let (code, report_s) = tar_extract::extract_npm_tgz(&tgz_trav, &dest_trav, false);
        assert_ne!(code, 0);
        assert!(report_s.contains("traversal") || report_s.contains("rejected"));
        assert!(!dest_trav.exists());

        // 2. Escaping symlink `package/link -> ../../outside`
        let tgz_sym = root.join("sym.tgz");
        let dest_sym = root.join("dest_sym");
        build_tgz(&tgz_sym, |b| {
            append_tar_bytes(b, "package/index.js", b"ok");
            append_raw_tar_path(
                b,
                b"package/badlink",
                tar::EntryType::Symlink,
                Some(b"../outside"),
                &[],
            );
        });
        let (code_sym, report_sym) = tar_extract::extract_npm_tgz(&tgz_sym, &dest_sym, false);
        assert_ne!(code_sym, 0);
        assert!(report_sym.contains("symlink"));
        assert!(!dest_sym.exists());

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn tar_extract_blocks_macho_elf_pe_magic_and_skips_optional() {
        let root = temp_test_dir("tar-native");

        let cases: &[(&str, &[u8])] = &[
            ("macho.bin", &[0xCF, 0xFA, 0xED, 0xFE, 0, 0, 0, 0]),
            ("elf.bin", &[0x7F, b'E', b'L', b'F', 2, 1, 1, 0]),
            ("pe.bin", &{
                let mut pe = vec![0u8; 128];
                pe[0] = b'M';
                pe[1] = b'Z';
                pe[0x3C] = 64;
                pe[64..68].copy_from_slice(b"PE\0\0");
                pe
            }),
        ];

        for (idx, (fname, magic)) in cases.iter().enumerate() {
            let tgz = root.join(format!("native-{idx}.tgz"));
            let dest_req = root.join(format!("dest-req-{idx}"));
            let dest_opt = root.join(format!("dest-opt-{idx}"));

            build_tgz(&tgz, |b| {
                append_tar_bytes(b, "package/index.js", b"module.exports = {};");
                // Disguised with harmless `.bin` extension; magic byte gate must catch it!
                append_tar_bytes(b, &format!("package/{fname}"), magic);
            });

            // Non-optional -> blocked (non-zero, status="blocked_native")
            let (code_req, rep_req_s) = tar_extract::extract_npm_tgz(&tgz, &dest_req, false);
            assert_eq!(code_req, 2, "expected block for {fname}: {rep_req_s}");
            let rep_req: serde_json::Value = serde_json::from_str(&rep_req_s).unwrap();
            assert_eq!(rep_req["status"], "blocked_native");
            assert_eq!(rep_req["blockedFiles"], serde_json::json!([fname]));
            assert!(!dest_req.exists());

            // Optional -> skipped cleanly (exit 0, status="skipped_optional")
            let (code_opt, rep_opt_s) = tar_extract::extract_npm_tgz(&tgz, &dest_opt, true);
            assert_eq!(code_opt, 0, "expected skip for {fname}: {rep_opt_s}");
            let rep_opt: serde_json::Value = serde_json::from_str(&rep_opt_s).unwrap();
            assert_eq!(rep_opt["status"], "skipped_optional");
            assert_eq!(rep_opt["blockedFiles"], serde_json::json!([fname]));
            assert!(!dest_opt.exists());
        }

        let _ = fs::remove_dir_all(&root);
    }

    // --- tailwind_scan tests ---

    #[test]
    fn tailwind_scan_extracts_variants_arbitrary_and_respects_gitignore() {
        let root = temp_test_dir("tailwind");
        fs::create_dir_all(root.join("src")).unwrap();
        fs::create_dir_all(root.join("node_modules/some-pkg")).unwrap();
        fs::create_dir_all(root.join("ignored_dir")).unwrap();

        fs::write(root.join(".gitignore"), "ignored_dir/\n*.ignored.tsx\n").unwrap();
        fs::write(
            root.join("src/App.tsx"),
            r#"
            export function App() {
                return (
                    <div className="dark:bg-slate-900/50 w-[34.5rem] text-[#1e3a5f] group-hover:opacity-100 p-2.5">
                        Hello
                    </div>
                );
            }
            "#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/some-pkg/index.js"),
            r#"const cls = "bg-red-999-from-node-modules";"#,
        )
        .unwrap();
        fs::write(
            root.join("ignored_dir/Skip.tsx"),
            r#"const cls = "bg-yellow-999-from-ignored-dir";"#,
        )
        .unwrap();
        fs::write(
            root.join("src/Skip.ignored.tsx"),
            r#"const cls = "bg-purple-999-from-ignored-file";"#,
        )
        .unwrap();

        let root_c = CString::new(root.to_str().unwrap()).unwrap();
        let out_ptr =
            unsafe { vibearbor_runtime_scan_tailwind_candidates(root_c.as_ptr(), ptr::null()) };
        let list: Vec<String> = serde_json::from_str(&read_c_str_owned(out_ptr)).unwrap();
        unsafe { vibearbor_runtime_string_free(out_ptr) };

        assert!(list.contains(&"dark:bg-slate-900/50".to_string()));
        assert!(list.contains(&"w-[34.5rem]".to_string()));
        assert!(list.contains(&"text-[#1e3a5f]".to_string()));
        assert!(list.contains(&"group-hover:opacity-100".to_string()));
        assert!(list.contains(&"p-2.5".to_string()));
        assert!(!list.contains(&"bg-red-999-from-node-modules".to_string()));
        assert!(!list.contains(&"bg-yellow-999-from-ignored-dir".to_string()));
        assert!(!list.contains(&"bg-purple-999-from-ignored-file".to_string()));

        // Incremental changed_paths_json scan
        fs::write(root.join("src/Delta.tsx"), r#"<span className="mt-[13px]" />"#).unwrap();
        let changed = CString::new(r#"["src/Delta.tsx"]"#).unwrap();
        let inc_ptr = unsafe {
            vibearbor_runtime_scan_tailwind_candidates(root_c.as_ptr(), changed.as_ptr())
        };
        let inc_list: Vec<String> = serde_json::from_str(&read_c_str_owned(inc_ptr)).unwrap();
        unsafe { vibearbor_runtime_string_free(inc_ptr) };
        assert!(inc_list.contains(&"mt-[13px]".to_string()));
        assert!(!inc_list.contains(&"w-[34.5rem]".to_string()));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn oxc_worker_cjs_reexports_namespaces_shorthand_and_import_meta() {
        let src = CString::new(
            r#"
            import * as ns from "./ns";
            import { item } from "./items";
            export * from "./star";
            export * as subNs from "./sub";
            export { foo as bar } from "./other";
            export const obj = { item, nsRef: ns.value, url: import.meta.url };
            "#,
        )
        .unwrap();
        let file = CString::new("reexport.ts").unwrap();
        let mode = CString::new("worker_cjs").unwrap();

        let res = unsafe {
            vibearbor_runtime_transform_module(
                src.as_ptr(),
                file.as_ptr(),
                mode.as_ptr(),
                ptr::null(),
            )
        };
        assert_eq!(res.exit_code, 0);
        let code = read_c_str_owned(res.code_utf8);
        assert!(code.contains("__exportStar(require(\"./star\"), exports)"));
        assert!(code.contains("Object.defineProperty(exports, \"subNs\""));
        assert!(code.contains("Object.defineProperty(exports, \"bar\""));
        assert!(code.contains("item: __vibearbor_imp_1.item"));
        assert!(code.contains("__vibearbor_imp_0.value"));
        assert!(!code.contains("import.meta"));
        unsafe { vibearbor_transform_result_free(res) };
    }

    #[test]
    fn oxc_defines_respects_local_shadowing_and_shorthand_properties() {
        let src = CString::new(
            r#"
            export const a = __DEV__;
            export const b = { __DEV__ };
            export function f(__DEV__: boolean) { return __DEV__; }
            "#,
        )
        .unwrap();
        let file = CString::new("defs.ts").unwrap();
        let mode = CString::new("browser_esm").unwrap();
        let defines = CString::new(r#"{"__DEV__":"false"}"#).unwrap();

        let res = unsafe {
            vibearbor_runtime_transform_module(
                src.as_ptr(),
                file.as_ptr(),
                mode.as_ptr(),
                defines.as_ptr(),
            )
        };
        assert_eq!(res.exit_code, 0);
        let code = read_c_str_owned(res.code_utf8);
        assert!(code.contains("export const a = false;"));
        assert!(code.contains("__DEV__: false"));
        assert!(code.contains("function f(__DEV__)"));
        assert!(code.contains("return __DEV__;"));
        unsafe { vibearbor_transform_result_free(res) };
    }

    #[test]
    fn tar_extract_blocks_native_extensions_suid_hardlink_and_fat_macho() {
        let root = temp_test_dir("tar-edge");

        // 1. Blocked extensions (.node, .dylib, .so.1, .dll, .exe)
        for (idx, ext_file) in [
            "build/Release/addon.node",
            "lib/libfoo.dylib",
            "lib/libbar.so.1",
            "bin/win.dll",
            "bin/tool.exe",
        ]
        .iter()
        .enumerate()
        {
            let tgz = root.join(format!("ext-{idx}.tgz"));
            let dest = root.join(format!("dest-ext-{idx}"));
            build_tgz(&tgz, |b| {
                append_tar_bytes(b, &format!("package/{ext_file}"), b"not-even-magic-bytes");
            });
            let (code, rep) = tar_extract::extract_npm_tgz(&tgz, &dest, false);
            assert_eq!(code, 2, "expected extension block for {ext_file}: {rep}");
            assert!(!dest.exists());
        }

        // 2. Mach-O fat binary (`CA FE BA BE`, nfat_arch = 2) -> blocked
        let tgz_fat = root.join("fat.tgz");
        let dest_fat = root.join("dest-fat");
        build_tgz(&tgz_fat, |b| {
            append_tar_bytes(
                b,
                "package/universal.bin",
                &[0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x02],
            );
        });
        let (code_fat, _) = tar_extract::extract_npm_tgz(&tgz_fat, &dest_fat, false);
        assert_eq!(code_fat, 2);

        // 3. Java .class (`CA FE BA BE`, version = 52) -> NOT treated as Mach-O fat binary
        let tgz_java = root.join("java.tgz");
        let dest_java = root.join("dest-java");
        build_tgz(&tgz_java, |b| {
            append_tar_bytes(
                b,
                "package/Foo.class",
                &[0xCA, 0xFE, 0xBA, 0xBE, 0x00, 0x00, 0x00, 0x34],
            );
        });
        let (code_java, _) = tar_extract::extract_npm_tgz(&tgz_java, &dest_java, false);
        assert_eq!(code_java, 0);
        assert!(dest_java.join("Foo.class").is_file());

        // 4. Hardlink rejected
        let tgz_hl = root.join("hl.tgz");
        let dest_hl = root.join("dest-hl");
        build_tgz(&tgz_hl, |b| {
            append_tar_bytes(b, "package/a.txt", b"hi");
            append_raw_tar_path(
                b,
                b"package/hardlink.txt",
                tar::EntryType::Link,
                Some(b"package/a.txt"),
                &[],
            );
        });
        let (code_hl, rep_hl) = tar_extract::extract_npm_tgz(&tgz_hl, &dest_hl, false);
        assert_eq!(code_hl, 1);
        assert!(rep_hl.contains("hardlink"));

        // 5. Setuid bit rejected
        let tgz_suid = root.join("suid.tgz");
        let dest_suid = root.join("dest-suid");
        build_tgz(&tgz_suid, |b| {
            let mut header = tar::Header::new_gnu();
            header.set_size(2);
            header.set_mode(0o4755);
            header.set_cksum();
            b.append_data(&mut header, "package/suid.sh", &b"hi"[..]).unwrap();
        });
        let (code_suid, rep_suid) = tar_extract::extract_npm_tgz(&tgz_suid, &dest_suid, false);
        assert_eq!(code_suid, 1);
        assert!(rep_suid.contains("setuid"));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn tailwind_scan_honors_css_at_source_and_skips_binary_and_dist() {
        let root = temp_test_dir("tailwind-source");
        fs::create_dir_all(root.join("src")).unwrap();
        fs::create_dir_all(root.join("dist")).unwrap();
        fs::create_dir_all(root.join("extra-ui")).unwrap();

        fs::write(root.join(".gitignore"), "extra-ui/\n").unwrap();
        fs::write(
            root.join("src/app.css"),
            "@import \"tailwindcss\";\n@source \"../extra-ui\";\n",
        )
        .unwrap();
        fs::write(
            root.join("extra-ui/Card.tsx"),
            r#"<div className="data-[state=open]:animate-in @container/main:grid-cols-2" />"#,
        )
        .unwrap();
        fs::write(
            root.join("dist/bundle.js"),
            r#"const x = "bg-dist-should-be-skipped";"#,
        )
        .unwrap();
        fs::write(root.join("src/bin.js"), b"const a = 'ok';\x00binary").unwrap();

        let out = tailwind_scan::scan_tailwind_candidates(&root, None);
        let list: Vec<String> = serde_json::from_str(&out).unwrap();
        assert!(list.contains(&"data-[state=open]:animate-in".to_string()));
        assert!(list.contains(&"@container/main:grid-cols-2".to_string()));
        assert!(!list.contains(&"bg-dist-should-be-skipped".to_string()));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn ffi_null_pointer_safety() {
        let res = unsafe {
            vibearbor_runtime_transform_module(ptr::null(), ptr::null(), ptr::null(), ptr::null())
        };
        assert_eq!(res.exit_code, 1);
        assert!(!res.error_utf8.is_null());
        unsafe { vibearbor_transform_result_free(res) };

        let resolved =
            unsafe { vibearbor_runtime_resolve_specifier(ptr::null(), ptr::null(), ptr::null()) };
        assert!(read_c_str_owned(resolved).contains("error"));
        unsafe { vibearbor_runtime_string_free(resolved) };

        let scan = unsafe { vibearbor_runtime_scan_tailwind_candidates(ptr::null(), ptr::null()) };
        assert!(read_c_str_owned(scan).contains("error"));
        unsafe { vibearbor_runtime_string_free(scan) };

        let mut report: *mut c_char = ptr::null_mut();
        let rc =
            unsafe { vibearbor_runtime_extract_npm_tgz(ptr::null(), ptr::null(), 0, &mut report) };
        assert_eq!(rc, 1);
        assert!(read_c_str_owned(report).contains("error"));
        unsafe { vibearbor_runtime_string_free(report) };
        unsafe { vibearbor_runtime_string_free(ptr::null_mut()) };
    }

    // --- M8.1 regression tests ---

    #[test]
    fn tar_extract_rejects_chained_symlink_escape() {
        let root = temp_test_dir("tar-chained-symlink");
        let sub = root.join("sub");
        fs::create_dir_all(&sub).unwrap();

        // Chained attack: `a/s1 -> ..`, `a/s1/s2 -> ../..`, `a/s1/s2/evil.txt`.
        let tgz = root.join("chained.tgz");
        let dest = sub.join("out_pkg");
        build_tgz(&tgz, |b| {
            append_raw_tar_path(
                b,
                b"a/s1",
                tar::EntryType::Symlink,
                Some(b".."),
                &[],
            );
            append_raw_tar_path(
                b,
                b"a/s1/s2",
                tar::EntryType::Symlink,
                Some(b"../.."),
                &[],
            );
            append_raw_tar_path(
                b,
                b"a/s1/s2/evil.txt",
                tar::EntryType::Regular,
                None,
                b"pwned",
            );
        });

        let (code, report_s) = tar_extract::extract_npm_tgz(&tgz, &dest, false);
        assert_ne!(code, 0, "chained symlink attack must fail: {report_s}");
        assert!(!dest.exists());
        assert!(!root.join("evil.txt").exists());
        assert!(!sub.join("evil.txt").exists());

        // Chained symlinks alone (without a regular file) must also be rejected in Pass 2.
        let tgz_links = root.join("chained-links.tgz");
        let dest_links = sub.join("out_links");
        build_tgz(&tgz_links, |b| {
            append_raw_tar_path(
                b,
                b"a/s1",
                tar::EntryType::Symlink,
                Some(b".."),
                &[],
            );
            append_raw_tar_path(
                b,
                b"a/s1/s2",
                tar::EntryType::Symlink,
                Some(b"../.."),
                &[],
            );
        });
        let (code_links, report_links) =
            tar_extract::extract_npm_tgz(&tgz_links, &dest_links, false);
        assert_ne!(
            code_links, 0,
            "chained symlink directory traversal must fail: {report_links}"
        );
        assert!(!dest_links.exists());

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn tar_extract_versioned_so_vs_so_js_extensions() {
        let root = temp_test_dir("tar-so-ext");

        // Versioned `.so.<digits>` shared objects must be blocked.
        for (idx, blocked_name) in ["lib/libfoo.so.1", "lib/libfoo.so.1.2.3"].iter().enumerate() {
            let tgz = root.join(format!("blocked-{idx}.tgz"));
            let dest = root.join(format!("dest-blocked-{idx}"));
            build_tgz(&tgz, |b| {
                append_tar_bytes(b, &format!("package/{blocked_name}"), b"dummy");
            });
            let (code, rep) = tar_extract::extract_npm_tgz(&tgz, &dest, false);
            assert_eq!(code, 2, "expected block for {blocked_name}: {rep}");
            assert!(!dest.exists());
        }

        // JS/TS files with `.so.` in their name must be allowed.
        let tgz_ok = root.join("allowed-so-js.tgz");
        let dest_ok = root.join("dest-ok");
        build_tgz(&tgz_ok, |b| {
            append_tar_bytes(b, "package/foo.so.js", b"export const a = 1;\n");
            append_tar_bytes(b, "package/helper.so.ts", b"export const b: number = 2;\n");
        });
        let (code_ok, rep_ok) = tar_extract::extract_npm_tgz(&tgz_ok, &dest_ok, false);
        assert_eq!(code_ok, 0, "expected .so.js/.so.ts to be allowed: {rep_ok}");
        assert!(dest_ok.join("foo.so.js").is_file());
        assert!(dest_ok.join("helper.so.ts").is_file());

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn oxc_worker_cjs_reexports_imported_bindings_without_unbound_refs() {
        let src = CString::new(
            r#"
            import { Button } from "./Button";
            import Foo, { bar as baz } from "./m";
            export { Button };
            export { Foo, baz as renamed };
            "#,
        )
        .unwrap();
        let file = CString::new("index.ts").unwrap();
        let mode = CString::new("worker_cjs").unwrap();

        let res = unsafe {
            vibearbor_runtime_transform_module(
                src.as_ptr(),
                file.as_ptr(),
                mode.as_ptr(),
                ptr::null(),
            )
        };
        assert_eq!(res.exit_code, 0);
        let code = read_c_str_owned(res.code_utf8);
        assert!(
            code.contains("Object.defineProperty(exports, \"Button\""),
            "missing Button export: {code}"
        );
        assert!(
            code.contains("get: () => __vibearbor_imp_0.Button"),
            "expected rewritten Button getter: {code}"
        );
        assert!(
            code.contains("get: () => __vibearbor_imp_1.default"),
            "expected rewritten Foo default getter: {code}"
        );
        assert!(
            code.contains("get: () => __vibearbor_imp_1.bar"),
            "expected rewritten baz->bar getter: {code}"
        );
        assert!(!code.contains("get: () => Button"));
        assert!(!code.contains("get: () => Foo"));
        assert!(!code.contains("get: () => baz"));

        unsafe { vibearbor_transform_result_free(res) };
    }

    #[test]
    fn oxc_defines_replaces_import_meta_env_properties() {
        let src = CString::new(
            r#"
            export const isDev = import.meta.env.DEV;
            export const mode = import.meta.env.MODE;
            export const url = import.meta.url;
            "#,
        )
        .unwrap();
        let file = CString::new("env.ts").unwrap();
        let defines = CString::new(
            r#"{"import.meta.env.DEV":"true","import.meta.env.MODE":"\"development\""}"#,
        )
        .unwrap();

        for mode_name in ["browser_esm", "worker_cjs"] {
            let mode = CString::new(mode_name).unwrap();
            let res = unsafe {
                vibearbor_runtime_transform_module(
                    src.as_ptr(),
                    file.as_ptr(),
                    mode.as_ptr(),
                    defines.as_ptr(),
                )
            };
            assert_eq!(res.exit_code, 0);
            let code = read_c_str_owned(res.code_utf8);
            assert!(
                code.contains("true"),
                "expected DEV replaced with true in {mode_name}: {code}"
            );
            assert!(
                code.contains("\"development\""),
                "expected MODE replaced with \"development\" in {mode_name}: {code}"
            );
            assert!(
                !code.contains("import.meta.env.DEV"),
                "import.meta.env.DEV should be replaced in {mode_name}: {code}"
            );
            assert!(
                !code.contains("import.meta.env.MODE"),
                "import.meta.env.MODE should be replaced in {mode_name}: {code}"
            );
            unsafe { vibearbor_transform_result_free(res) };
        }
    }

    #[test]
    fn tailwind_scan_supports_v4_paren_syntax_and_glob_at_source() {
        let root = temp_test_dir("tailwind-v4");
        fs::create_dir_all(root.join("src")).unwrap();
        fs::create_dir_all(root.join("ui/nested")).unwrap();

        fs::write(root.join(".gitignore"), "ui/\n").unwrap();
        fs::write(
            root.join("src/app.css"),
            "@import \"tailwindcss\";\n@source \"../ui/**/*.tsx\";\n",
        )
        .unwrap();
        fs::write(
            root.join("src/Page.tsx"),
            r#"<div className={clsx("bg-(--brand) text-(--ink-soft) hover:bg-(--brand)/50", p-4)} />"#,
        )
        .unwrap();
        fs::write(
            root.join("ui/nested/Card.tsx"),
            r#"<section className="border-(--card-border) w-[calc(100%-var(--gap))]" />"#,
        )
        .unwrap();

        let out = tailwind_scan::scan_tailwind_candidates(&root, None);
        let list: Vec<String> = serde_json::from_str(&out).unwrap();
        assert!(list.contains(&"bg-(--brand)".to_string()), "list={list:?}");
        assert!(list.contains(&"text-(--ink-soft)".to_string()), "list={list:?}");
        assert!(
            list.contains(&"hover:bg-(--brand)/50".to_string()),
            "list={list:?}"
        );
        assert!(list.contains(&"p-4".to_string()), "list={list:?}");
        assert!(
            list.contains(&"border-(--card-border)".to_string()),
            "glob @source missed ui/nested/Card.tsx: {list:?}"
        );
        assert!(
            list.contains(&"w-[calc(100%-var(--gap))]".to_string()),
            "list={list:?}"
        );

        let _ = fs::remove_dir_all(&root);
    }

    // --- M8.3 HTTP Keep-Alive, Security, WS Hub, Vite Dev Server & FFI Tests ---

    fn send_masked_ws_frame(stream: &mut TcpStream, opcode: u8, payload: &[u8]) {
        let mask = [0x12u8, 0x34, 0x56, 0x78];
        let mut frame = Vec::with_capacity(payload.len() + 6);
        frame.push(0x80 | (opcode & 0x0F));
        assert!(payload.len() < 126);
        frame.push(0x80 | (payload.len() as u8));
        frame.extend_from_slice(&mask);
        for (i, b) in payload.iter().enumerate() {
            frame.push(b ^ mask[i % 4]);
        }
        stream.write_all(&frame).unwrap();
        stream.flush().unwrap();
    }

    fn ws_handshake(port: u16, path: &str) -> TcpStream {
        let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
        stream
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let req = format!(
            "GET {path} HTTP/1.1\r\n\
             Host: 127.0.0.1:{port}\r\n\
             Upgrade: websocket\r\n\
             Connection: Upgrade\r\n\
             Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n\
             Sec-WebSocket-Version: 13\r\n\
             \r\n"
        );
        stream.write_all(req.as_bytes()).unwrap();
        stream.flush().unwrap();

        let mut hdrs = Vec::new();
        let mut byte = [0u8; 1];
        loop {
            stream.read_exact(&mut byte).unwrap();
            hdrs.push(byte[0]);
            if hdrs.ends_with(b"\r\n\r\n") {
                break;
            }
        }
        let hdr_str = String::from_utf8(hdrs).unwrap();
        assert!(hdr_str.starts_with("HTTP/1.1 101 Switching Protocols\r\n"));
        stream
    }

    fn read_single_http_response(stream: &mut TcpStream) -> (String, Vec<u8>) {
        let mut raw_hdrs = Vec::new();
        let mut b = [0u8; 1];
        loop {
            stream.read_exact(&mut b).unwrap();
            raw_hdrs.push(b[0]);
            if raw_hdrs.ends_with(b"\r\n\r\n") {
                break;
            }
        }
        let hdr_str = String::from_utf8(raw_hdrs).unwrap();
        let mut content_len = 0usize;
        for line in hdr_str.lines() {
            if let Some((k, v)) = line.split_once(':') {
                if k.trim().eq_ignore_ascii_case("content-length") {
                    content_len = v.trim().parse().unwrap_or(0);
                }
            }
        }
        let mut body = vec![0u8; content_len];
        if content_len > 0 {
            stream.read_exact(&mut body).unwrap();
        }
        (hdr_str, body)
    }

    unsafe extern "C" fn mock_dynamic_cb(
        cb_ctx: *mut c_void,
        request_json: *const c_char,
    ) -> *mut c_char {
        let req_str = CStr::from_ptr(request_json).to_str().unwrap();
        let val: serde_json::Value = serde_json::from_str(req_str).unwrap();
        let kind = val["kind"].as_str().unwrap_or("");

        if !cb_ctx.is_null() {
            let calls = &*(cb_ctx as *const Mutex<Vec<String>>);
            calls.lock().unwrap().push(req_str.to_string());
        }

        let resp = match kind {
            "vite_client" => serde_json::json!({
                "status": 200,
                "headers": { "Content-Type": "text/javascript; charset=utf-8" },
                "body": "console.log('mock-vite-client');"
            }),
            "css_module" => {
                let p = val["path"].as_str().unwrap_or("/style.css");
                serde_json::json!({
                    "status": 200,
                    "headers": { "Content-Type": "text/javascript; charset=utf-8" },
                    "body": format!("const css = '.x{{color:red}}';\n/* {p} */\nexport default css;\n")
                })
            }
            "css" => serde_json::json!({
                "status": 200,
                "headers": { "Content-Type": "text/css; charset=utf-8" },
                "body": "body { color: red; }\n"
            }),
            "dynamic_request" => {
                let method = val["method"].as_str().unwrap_or("GET");
                let path = val["path"].as_str().unwrap_or("/");
                let body_b64 = val["bodyBase64"].as_str().unwrap_or("");
                let body_bytes = ws::base64_decode(body_b64).unwrap_or_default();
                let body_txt = String::from_utf8_lossy(&body_bytes);
                serde_json::json!({
                    "status": 201,
                    "headers": { "Content-Type": "application/json; charset=utf-8" },
                    "body": serde_json::json!({
                        "echoMethod": method,
                        "echoPath": path,
                        "echoBody": body_txt,
                    }).to_string()
                })
            }
            "files_changed" => return ptr::null_mut(),
            _ => serde_json::json!({ "status": 404, "body": "unknown kind" }),
        };

        into_c_string_ptr(&resp.to_string())
    }

    unsafe extern "C" fn mock_free_cb(ptr: *mut c_void) {
        vibearbor_runtime_string_free(ptr.cast());
    }

    #[test]
    fn http_keepalive_post_body_security_hardening_and_instant_stop() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();
        let root = temp_test_dir("http-sec");
        let outside = temp_test_dir("http-outside");
        fs::write(outside.join("secret.txt"), "top-secret").unwrap();

        fs::create_dir_all(root.join(".git")).unwrap();
        fs::create_dir_all(root.join("VibeArborInternal.noindex/db")).unwrap();
        fs::create_dir_all(root.join("src")).unwrap();
        fs::write(root.join("index.html"), "<html><head></head><body>ok</body></html>").unwrap();
        fs::write(root.join(".env"), "API_KEY=secret").unwrap();
        fs::write(root.join(".env.local"), "LOCAL_SECRET=1").unwrap();
        fs::write(root.join(".git/HEAD"), "ref: refs/heads/main\n").unwrap();
        fs::write(root.join("VibeArborInternal.noindex/db/data.sqlite"), "sqlite").unwrap();
        #[cfg(unix)]
        {
            let _ = std::os::unix::fs::symlink(
                outside.join("secret.txt"),
                root.join("escape-link.txt"),
            );
        }

        let recorded_calls: Mutex<Vec<String>> = Mutex::new(Vec::new());
        let cfg = serde_json::json!({
            "mode": "vite",
            "port": 0,
            "allowLan": false,
            "rootDir": root.to_str().unwrap(),
            "watch": false,
        })
        .to_string();
        let cfg_c = CString::new(cfg).unwrap();
        let mut port: u16 = 0;
        let mut err_ptr: *mut c_char = ptr::null_mut();

        let rc = unsafe {
            vibearbor_runtime_start_dev_server(
                cfg_c.as_ptr(),
                Some(mock_dynamic_cb),
                Some(mock_free_cb),
                (&recorded_calls as *const Mutex<Vec<String>>).cast_mut().cast(),
                &mut port,
                &mut err_ptr,
            )
        };
        assert_eq!(rc, 0);
        assert_ne!(port, 0);
        assert!(err_ptr.is_null());

        // 1. Keep-alive multiple requests (GET + POST with body) on ONE TCP connection
        {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();

            let req1 = format!("GET /health HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n");
            stream.write_all(req1.as_bytes()).unwrap();
            let (h1, b1) = read_single_http_response(&mut stream);
            assert!(h1.starts_with("HTTP/1.1 200 OK\r\n"));
            assert!(h1.to_ascii_lowercase().contains("connection: keep-alive"));
            assert!(String::from_utf8_lossy(&b1).contains("\"status\":\"ok\""));

            let post_body = br#"{"hello":"world"}"#;
            let req2 = format!(
                "POST /api/echo HTTP/1.1\r\nHost: localhost:{port}\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                post_body.len()
            );
            stream.write_all(req2.as_bytes()).unwrap();
            stream.write_all(post_body).unwrap();
            let (h2, b2) = read_single_http_response(&mut stream);
            assert!(h2.starts_with("HTTP/1.1 201 Created\r\n"));
            let json2: serde_json::Value = serde_json::from_slice(&b2).unwrap();
            assert_eq!(json2["echoMethod"], "POST");
            assert_eq!(json2["echoPath"], "/api/echo");
            assert_eq!(json2["echoBody"], r#"{"hello":"world"}"#);
        }

        // 2. Security 403 checks: .env, .env.local, .git/, VibeArborInternal.noindex/db/, .. traversal, escaping symlink
        for forbidden_path in [
            "/.env",
            "/.env.local",
            "/.git/HEAD",
            "/VibeArborInternal.noindex/db/data.sqlite",
            "/src/../../etc/passwd",
            "/%2e%2e/etc/passwd",
            "/escape-link.txt",
        ] {
            let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let req = format!(
                "GET {forbidden_path} HTTP/1.1\r\nHost: localhost:{port}\r\nConnection: close\r\n\r\n"
            );
            s.write_all(req.as_bytes()).unwrap();
            let (h, _) = read_single_http_response(&mut s);
            assert!(
                h.starts_with("HTTP/1.1 403 Forbidden\r\n"),
                "expected 403 for {forbidden_path}, got {h}"
            );
        }

        // 3. Bad Host header (DNS rebinding) rejected with 403 when allow_lan == false
        for bad_host in ["evil.com", &format!("evil.com:{port}"), "127.0.0.1:9999"] {
            let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let req = format!("GET /health HTTP/1.1\r\nHost: {bad_host}\r\nConnection: close\r\n\r\n");
            s.write_all(req.as_bytes()).unwrap();
            let (h, _) = read_single_http_response(&mut s);
            assert!(
                h.starts_with("HTTP/1.1 403 Forbidden\r\n"),
                "expected 403 for Host '{bad_host}', got {h}"
            );
        }

        // 4. Instant stop (< 200ms even with wakeup)
        let stop_t0 = std::time::Instant::now();
        vibearbor_runtime_stop_http_server();
        assert!(
            stop_t0.elapsed() < Duration::from_millis(500),
            "stop took {:?}",
            stop_t0.elapsed()
        );

        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&outside);
    }

    #[test]
    fn ws_m0_compat_and_vibearbor_hmr_multiclient_broadcast() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();
        let root = temp_test_dir("ws-hub");
        fs::write(root.join("index.html"), "<html><head></head></html>").unwrap();

        let cfg = serde_json::json!({
            "mode": "vite",
            "port": 0,
            "allowLan": false,
            "rootDir": root.to_str().unwrap(),
            "watch": false,
        })
        .to_string();
        let cfg_c = CString::new(cfg).unwrap();
        let mut port: u16 = 0;

        let rc = unsafe {
            vibearbor_runtime_start_dev_server(
                cfg_c.as_ptr(),
                None,
                None,
                ptr::null_mut(),
                &mut port,
                ptr::null_mut(),
            )
        };
        assert_eq!(rc, 0);

        let stop = std::sync::atomic::AtomicBool::new(false);

        // 1. M0 `/hmr` compat
        {
            let mut m0 = ws_handshake(port, "/hmr");
            let ready = ws::read_frame(&mut m0, &stop, false).unwrap();
            assert!(String::from_utf8_lossy(&ready.payload).contains("hmr-ready"));
            send_masked_ws_frame(&mut m0, 0x1, b"ping");
            assert_eq!(ws::read_frame(&mut m0, &stop, false).unwrap().payload, b"pong");
            send_masked_ws_frame(&mut m0, 0x1, b"hmr-trigger");
            let reload = ws::read_frame(&mut m0, &stop, false).unwrap();
            assert!(String::from_utf8_lossy(&reload.payload).contains("hmr-reload"));
            send_masked_ws_frame(&mut m0, 0x8, &1000u16.to_be_bytes());
        }

        // 2. `/__vibearbor_hmr` multi-client broadcast to 2 simultaneous clients
        assert_eq!(vibearbor_runtime_hmr_client_count(), 0);
        let mut c1 = ws_handshake(port, "/__vibearbor_hmr");
        let mut c2 = ws_handshake(port, "/__vibearbor_hmr");

        assert_eq!(
            String::from_utf8(ws::read_frame(&mut c1, &stop, false).unwrap().payload).unwrap(),
            r#"{"type":"connected"}"#
        );
        assert_eq!(
            String::from_utf8(ws::read_frame(&mut c2, &stop, false).unwrap().payload).unwrap(),
            r#"{"type":"connected"}"#
        );
        assert_eq!(vibearbor_runtime_hmr_client_count(), 2);

        let msg = CString::new(r#"{"type":"css-update","path":"/src/index.css","css":"a{}"}"#)
            .unwrap();
        unsafe { vibearbor_runtime_hmr_broadcast(msg.as_ptr()) };

        let f1 = ws::read_frame(&mut c1, &stop, false).unwrap();
        let f2 = ws::read_frame(&mut c2, &stop, false).unwrap();
        assert_eq!(
            String::from_utf8(f1.payload).unwrap(),
            r#"{"type":"css-update","path":"/src/index.css","css":"a{}"}"#
        );
        assert_eq!(
            String::from_utf8(f2.payload).unwrap(),
            r#"{"type":"css-update","path":"/src/index.css","css":"a{}"}"#
        );

        send_masked_ws_frame(&mut c1, 0x8, &1000u16.to_be_bytes());
        send_masked_ws_frame(&mut c2, 0x8, &1000u16.to_be_bytes());
        drop(c1);
        drop(c2);

        vibearbor_runtime_stop_http_server();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn vite_server_handles_html_spa_tsx_rewrite_queries_etag_css_and_proxy() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();
        let root = temp_test_dir("vite-full");
        let ws_dir = temp_test_dir("vite-ws");
        let out_dir = root.join("node_modules/.vibearbor/deps");

        fs::create_dir_all(root.join("src/components")).unwrap();
        fs::create_dir_all(root.join("public")).unwrap();
        fs::create_dir_all(root.join("node_modules/react")).unwrap();
        fs::create_dir_all(&out_dir).unwrap();

        fs::write(
            root.join("package.json"),
            r#"{"name":"vite-test","dependencies":{"react":"19.0.0"}}"#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/react/package.json"),
            r#"{"name":"react","main":"index.js"}"#,
        )
        .unwrap();
        fs::write(
            root.join("node_modules/react/index.js"),
            "exports.useState = function(v){ return [v]; };\n",
        )
        .unwrap();

        fs::write(
            root.join("index.html"),
            "<!doctype html><html><head><script src=\"/theme.js\"></script></head><body><div id=\"root\"></div></body></html>",
        )
        .unwrap();
        fs::write(root.join("public/theme.js"), "window.__theme='dark';").unwrap();
        fs::write(root.join("src/index.css"), "body { margin: 0; }").unwrap();
        fs::write(root.join("src/components/Btn.tsx"), "export const Btn = () => <button>Hi</button>;").unwrap();
        fs::write(root.join("src/logo.svg"), "<svg viewBox=\"0 0 10 10\"><path d=\"M0 0h10\"/></svg>").unwrap();
        fs::write(root.join("src/shader.glsl"), "void main() {}").unwrap();
        fs::write(root.join("src/data.json"), "{\"answer\":42}").unwrap();
        fs::write(
            root.join("src/App.tsx"),
            r#"
            import { useState } from "react";
            import { Btn } from "./components/Btn";
            import "./index.css";
            export function App() {
                const [n] = useState(1);
                return <div><Btn />{n}</div>;
            }
            "#,
        )
        .unwrap();
        fs::write(ws_dir.join("font.woff2"), b"wOF2mock").unwrap();

        // Pre-bundle react first via FFI
        let root_c = CString::new(root.to_str().unwrap()).unwrap();
        let out_c = CString::new(out_dir.to_str().unwrap()).unwrap();
        let mut rep_ptr: *mut c_char = ptr::null_mut();
        let rc_pb = unsafe {
            vibearbor_runtime_prebundle_deps(root_c.as_ptr(), out_c.as_ptr(), ptr::null(), &mut rep_ptr)
        };
        assert_eq!(rc_pb, 0);
        let rep: serde_json::Value = serde_json::from_str(&read_c_str_owned(rep_ptr)).unwrap();
        unsafe { vibearbor_runtime_string_free(rep_ptr) };
        let react_dep_file = rep["optimized"]["react"]["file"].as_str().unwrap().to_string();

        let recorded_calls: Mutex<Vec<String>> = Mutex::new(Vec::new());
        let cfg = serde_json::json!({
            "mode": "vite",
            "port": 0,
            "allowLan": false,
            "rootDir": root.to_str().unwrap(),
            "workspaceRoots": [ws_dir.to_str().unwrap()],
            "proxyRules": ["/api", "/rpc"],
            "watch": false,
        })
        .to_string();
        let cfg_c = CString::new(cfg).unwrap();
        let mut port: u16 = 0;
        let rc = unsafe {
            vibearbor_runtime_start_dev_server(
                cfg_c.as_ptr(),
                Some(mock_dynamic_cb),
                Some(mock_free_cb),
                (&recorded_calls as *const Mutex<Vec<String>>).cast_mut().cast(),
                &mut port,
                ptr::null_mut(),
            )
        };
        assert_eq!(rc, 0);

        let fetch = |req_raw: &str| -> (String, String) {
            let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            s.write_all(req_raw.as_bytes()).unwrap();
            let (h, b) = read_single_http_response(&mut s);
            (h, String::from_utf8_lossy(&b).into_owned())
        };

        // 1. index.html injects /@vite/client while preserving theme.js
        let (h_idx, b_idx) = fetch(&format!("GET / HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"));
        assert!(h_idx.starts_with("HTTP/1.1 200 OK\r\n"));
        assert!(b_idx.contains(r#"<script type="module" src="/@vite/client"></script>"#));
        assert!(b_idx.contains("/theme.js"));

        // 2. SPA fallback on extensionless Accept: text/html route
        let (h_spa, b_spa) = fetch(&format!("GET /settings/profile HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAccept: text/html\r\nConnection: close\r\n\r\n"));
        assert!(h_spa.starts_with("HTTP/1.1 200 OK\r\n"));
        assert!(b_spa.contains(r#"<script type="module" src="/@vite/client"></script>"#));

        // 3. /@vibearbor/runtime.js & /@vite/client
        let (h_rt, b_rt) = fetch(&format!("GET /@vibearbor/runtime.js HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"));
        assert!(h_rt.starts_with("HTTP/1.1 200 OK\r\n"));
        assert!(b_rt.contains("__commonJS"));
        let (h_vc, b_vc) = fetch(&format!("GET /@vite/client HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"));
        assert!(h_vc.starts_with("HTTP/1.1 200 OK\r\n"));
        assert!(b_vc.contains("mock-vite-client"));

        // 4. TSX transform + specifier rewrite + ETag/304
        let (h_tsx, b_tsx) = fetch(&format!("GET /src/App.tsx HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"));
        assert!(h_tsx.starts_with("HTTP/1.1 200 OK\r\n"));
        assert!(b_tsx.contains(&format!("/node_modules/.vibearbor/deps/{react_dep_file}")), "tsx={b_tsx}");
        assert!(b_tsx.contains("/src/components/Btn.tsx"), "tsx={b_tsx}");
        assert!(b_tsx.contains("/src/index.css?import"), "tsx={b_tsx}");

        let etag = h_tsx
            .lines()
            .find_map(|l| l.split_once(':').filter(|(k, _)| k.eq_ignore_ascii_case("etag")).map(|(_, v)| v.trim().to_string()))
            .unwrap();
        let (h_304, _) = fetch(&format!("GET /src/App.tsx HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nIf-None-Match: {etag}\r\nConnection: close\r\n\r\n"));
        assert!(h_304.starts_with("HTTP/1.1 304 Not Modified\r\n"));

        // 5. ?raw, ?url, .svg?react, .json
        let (_, b_raw) = fetch(&format!("GET /src/shader.glsl?raw HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"));
        assert_eq!(b_raw.trim(), r#"export default "void main() {}";"#);

        let (_, b_url) = fetch(&format!("GET /src/shader.glsl?url HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"));
        assert_eq!(b_url.trim(), r#"export default "/src/shader.glsl";"#);

        let (_, b_svgr) = fetch(&format!("GET /src/logo.svg?react HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"));
        assert!(b_svgr.contains("export default function SvgLogo(props)"));

        let (_, b_json) = fetch(&format!("GET /src/data.json HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nSec-Fetch-Dest: script\r\nConnection: close\r\n\r\n"));
        assert!(b_json.contains("export default {\"answer\":42};"));

        // 6. CSS ?import vs raw CSS
        let (h_css_m, b_css_m) = fetch(&format!("GET /src/index.css?import HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"));
        assert!(h_css_m.contains("text/javascript"));
        assert!(b_css_m.contains("export default css"));
        let (h_css_r, b_css_r) = fetch(&format!("GET /src/index.css HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nAccept: text/css\r\nConnection: close\r\n\r\n"));
        assert!(h_css_r.contains("text/css"));
        assert!(b_css_r.contains("body { color: red; }"));

        // 7. /@fs/ workspace asset + proxy rule + notify_files_changed + evict_caches
        let fs_path = ws_dir.join("font.woff2");
        let (h_fs, b_fs) = fetch(&format!("GET /@fs{} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n", fs_path.to_str().unwrap()));
        assert!(h_fs.contains("font/woff2"));
        assert_eq!(b_fs, "wOF2mock");

        let (h_rpc, b_rpc) = fetch(&format!("GET /rpc/ping HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"));
        assert!(h_rpc.starts_with("HTTP/1.1 201 Created\r\n"));
        assert!(b_rpc.contains("/rpc/ping"));

        let notify_c = CString::new(r#"["src/App.tsx"]"#).unwrap();
        unsafe { vibearbor_runtime_notify_files_changed(notify_c.as_ptr()) };
        vibearbor_runtime_set_watcher_paused(1);
        vibearbor_runtime_evict_caches();

        vibearbor_runtime_stop_http_server();
        let _ = fs::remove_dir_all(&root);
        let _ = fs::remove_dir_all(&ws_dir);
    }

    #[test]
    fn bun_serve_mode_forwards_all_http_methods_and_enforces_body_cap() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();
        let root = temp_test_dir("bun-serve");
        fs::write(root.join("index.html"), "ignored-by-bun-serve").unwrap();

        let cfg = serde_json::json!({
            "mode": "bun_serve",
            "port": 0,
            "allowLan": false,
            "rootDir": root.to_str().unwrap(),
            "watch": false,
        })
        .to_string();
        let cfg_c = CString::new(cfg).unwrap();
        let mut port: u16 = 0;

        let rc = unsafe {
            vibearbor_runtime_start_dev_server(
                cfg_c.as_ptr(),
                Some(mock_dynamic_cb),
                Some(mock_free_cb),
                ptr::null_mut(),
                &mut port,
                ptr::null_mut(),
            )
        };
        assert_eq!(rc, 0);

        // 1. Root `/` and arbitrary `/users/42` with PUT are forwarded directly to dynamic_cb
        let mut s1 = TcpStream::connect(("127.0.0.1", port)).unwrap();
        s1.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
        let put_body = b"payload-data";
        let req1 = format!(
            "PUT /users/42?flag=1 HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
            put_body.len()
        );
        s1.write_all(req1.as_bytes()).unwrap();
        s1.write_all(put_body).unwrap();
        let (h1, b1) = read_single_http_response(&mut s1);
        assert!(h1.starts_with("HTTP/1.1 201 Created\r\n"));
        let j1: serde_json::Value = serde_json::from_slice(&b1).unwrap();
        assert_eq!(j1["echoMethod"], "PUT");
        assert_eq!(j1["echoPath"], "/users/42");
        assert_eq!(j1["echoBody"], "payload-data");

        // 2. HEAD omits body bytes while preserving Content-Length
        let mut s_head = TcpStream::connect(("127.0.0.1", port)).unwrap();
        s_head
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let req_head = format!(
            "HEAD /anything HTTP/1.1\r\nHost: localhost:{port}\r\nConnection: close\r\n\r\n"
        );
        s_head.write_all(req_head.as_bytes()).unwrap();
        let mut raw_head = Vec::new();
        let _ = s_head.read_to_end(&mut raw_head);
        let raw_head_s = String::from_utf8_lossy(&raw_head);
        assert!(raw_head_s.starts_with("HTTP/1.1 201 Created\r\n"));
        let (_, head_body) = raw_head_s.split_once("\r\n\r\n").unwrap();
        assert!(head_body.is_empty());

        // 3. Content-Length > 16 MiB returns 413 Payload Too Large
        let mut s_big = TcpStream::connect(("127.0.0.1", port)).unwrap();
        s_big
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let req_big = format!(
            "POST /upload HTTP/1.1\r\nHost: localhost:{port}\r\nContent-Length: 16777217\r\nConnection: close\r\n\r\n"
        );
        s_big.write_all(req_big.as_bytes()).unwrap();
        let (h_big, _) = read_single_http_response(&mut s_big);
        assert!(h_big.starts_with("HTTP/1.1 413 Payload Too Large\r\n"));

        vibearbor_runtime_stop_http_server();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn http_pipelining_two_requests_in_one_write_all() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();
        let root = temp_test_dir("http-pipeline");
        fs::write(root.join("index.html"), "<html><body>ok</body></html>").unwrap();

        let cfg = serde_json::json!({
            "mode": "vite",
            "port": 0,
            "allowLan": false,
            "rootDir": root.to_str().unwrap(),
            "watch": false,
        })
        .to_string();
        let cfg_c = CString::new(cfg).unwrap();
        let mut port: u16 = 0;

        let rc = unsafe {
            vibearbor_runtime_start_dev_server(
                cfg_c.as_ptr(),
                None,
                None,
                ptr::null_mut(),
                &mut port,
                ptr::null_mut(),
            )
        };
        assert_eq!(rc, 0);

        {
            let mut stream = TcpStream::connect(("127.0.0.1", port)).unwrap();
            stream
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();

            let pipelined = format!(
                "GET /health HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\n\r\n\
                 GET /health HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"
            );
            stream.write_all(pipelined.as_bytes()).unwrap();
            stream.flush().unwrap();

            let (h1, b1) = read_single_http_response(&mut stream);
            assert!(h1.starts_with("HTTP/1.1 200 OK\r\n"), "h1={h1}");
            assert!(String::from_utf8_lossy(&b1).contains("\"status\":\"ok\""));

            let (h2, b2) = read_single_http_response(&mut stream);
            assert!(h2.starts_with("HTTP/1.1 200 OK\r\n"), "h2={h2}");
            assert!(String::from_utf8_lossy(&b2).contains("\"status\":\"ok\""));
        }

        vibearbor_runtime_stop_http_server();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn http_rejects_transfer_encoding_plus_content_length_and_missing_free_cb() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();
        let root = temp_test_dir("http-smuggling");
        fs::write(root.join("index.html"), "<html><body>ok</body></html>").unwrap();

        let cfg = serde_json::json!({
            "mode": "vite",
            "port": 0,
            "allowLan": false,
            "rootDir": root.to_str().unwrap(),
            "watch": false,
        })
        .to_string();
        let cfg_c = CString::new(cfg).unwrap();

        // dynamic_cb.is_some() && free_cb.is_none() must fail
        let mut bad_port: u16 = 0;
        let mut err_ptr: *mut c_char = ptr::null_mut();
        let bad_rc = unsafe {
            vibearbor_runtime_start_dev_server(
                cfg_c.as_ptr(),
                Some(mock_dynamic_cb),
                None,
                ptr::null_mut(),
                &mut bad_port,
                &mut err_ptr,
            )
        };
        assert_ne!(bad_rc, 0);
        assert!(!err_ptr.is_null());
        unsafe { vibearbor_runtime_string_free(err_ptr) };

        let mut port: u16 = 0;
        let rc = unsafe {
            vibearbor_runtime_start_dev_server(
                cfg_c.as_ptr(),
                None,
                None,
                ptr::null_mut(),
                &mut port,
                ptr::null_mut(),
            )
        };
        assert_eq!(rc, 0);

        // 1. Transfer-Encoding: chunked rejected with 501 + Connection: close
        {
            let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let req = format!(
                "POST /api/echo HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nTransfer-Encoding: chunked\r\n\r\n0\r\n\r\n"
            );
            s.write_all(req.as_bytes()).unwrap();
            let (h, _) = read_single_http_response(&mut s);
            assert!(
                h.starts_with("HTTP/1.1 501 Not Implemented\r\n")
                    || h.starts_with("HTTP/1.1 400 Bad Request\r\n"),
                "expected 501/400 for Transfer-Encoding, got {h}"
            );
            assert!(h.to_ascii_lowercase().contains("connection: close"));
        }

        // 2. Content-Length: +5 rejected with 400 Bad Request + Connection: close
        {
            let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let req = format!(
                "POST /api/echo HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nContent-Length: +5\r\n\r\nhello"
            );
            s.write_all(req.as_bytes()).unwrap();
            let (h, _) = read_single_http_response(&mut s);
            assert!(
                h.starts_with("HTTP/1.1 400 Bad Request\r\n"),
                "expected 400 for Content-Length: +5, got {h}"
            );
            assert!(h.to_ascii_lowercase().contains("connection: close"));
        }

        vibearbor_runtime_stop_http_server();
        let _ = fs::remove_dir_all(&root);
    }

    unsafe extern "C" fn mock_te_header_cb(
        _cb_ctx: *mut c_void,
        _request_json: *const c_char,
    ) -> *mut c_char {
        let resp = serde_json::json!({
            "status": 200,
            "headers": {
                "Content-Type": "text/plain; charset=utf-8",
                "Transfer-Encoding": "chunked",
                "X-Custom": "kept"
            },
            "body": "ok-body"
        });
        into_c_string_ptr(&resp.to_string())
    }

    #[test]
    fn vite_server_blocks_env_symlink_fs_oracle_bad_json_and_strips_te_header() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();
        let root = temp_test_dir("vite-sec-hardening");
        fs::create_dir_all(root.join("public")).unwrap();
        fs::create_dir_all(root.join("src")).unwrap();
        fs::write(root.join("index.html"), "<html><body>ok</body></html>").unwrap();
        fs::write(root.join(".env"), "SECRET=hunter2").unwrap();
        fs::write(root.join("src/bad.json"), "{invalid json").unwrap();

        #[cfg(unix)]
        {
            std::os::unix::fs::symlink(
                Path::new("../.env"),
                root.join("public/leak.txt"),
            )
            .unwrap();
            std::os::unix::fs::symlink(
                Path::new("../.env"),
                root.join("src/leak.txt"),
            )
            .unwrap();
        }

        let cfg = serde_json::json!({
            "mode": "vite",
            "port": 0,
            "allowLan": false,
            "rootDir": root.to_str().unwrap(),
            "proxyRules": ["/api"],
            "watch": false,
        })
        .to_string();
        let cfg_c = CString::new(cfg).unwrap();
        let mut port: u16 = 0;
        let rc = unsafe {
            vibearbor_runtime_start_dev_server(
                cfg_c.as_ptr(),
                Some(mock_te_header_cb),
                Some(mock_free_cb),
                ptr::null_mut(),
                &mut port,
                ptr::null_mut(),
            )
        };
        assert_eq!(rc, 0);

        let fetch = |path: &str| -> (String, Vec<u8>) {
            let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let req = format!(
                "GET {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"
            );
            s.write_all(req.as_bytes()).unwrap();
            read_single_http_response(&mut s)
        };

        // Symlink `public/leak.txt -> ../.env` and `src/leak.txt -> ../.env` return 403
        let (h_pub, _) = fetch("/leak.txt");
        assert!(h_pub.starts_with("HTTP/1.1 403 Forbidden\r\n"), "h_pub={h_pub}");
        let (h_pub2, _) = fetch("/public/leak.txt");
        assert!(h_pub2.starts_with("HTTP/1.1 403 Forbidden\r\n"), "h_pub2={h_pub2}");
        let (h_src, _) = fetch("/src/leak.txt");
        assert!(h_src.starts_with("HTTP/1.1 403 Forbidden\r\n"), "h_src={h_src}");

        // `/@fs/` nonexistent path outside allowed roots returns 403 (no 404 existence oracle)
        let (h_oracle, _) = fetch("/@fs/etc/definitely_nonexistent_vibearbor_probe_12345");
        assert!(h_oracle.starts_with("HTTP/1.1 403 Forbidden\r\n"), "h_oracle={h_oracle}");

        // Invalid `.json` module returns 500 rather than emitting invalid JS
        let (h_json, _) = fetch("/src/bad.json?import");
        assert!(h_json.starts_with("HTTP/1.1 500 Internal Server Error\r\n"), "h_json={h_json}");

        // `transfer-encoding` stripped from dynamic callback response headers
        let (h_api, b_api) = fetch("/api/te-test");
        assert!(h_api.starts_with("HTTP/1.1 200 OK\r\n"), "h_api={h_api}");
        assert!(!h_api.to_ascii_lowercase().contains("transfer-encoding"));
        assert!(h_api.to_ascii_lowercase().contains("x-custom: kept"));
        assert_eq!(b_api, b"ok-body");

        vibearbor_runtime_stop_http_server();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn vite_server_evicts_module_lru_when_metadata_json_changes() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();
        let root = temp_test_dir("vite-meta-lru");
        let out_dir = root.join("node_modules/.vibearbor/deps");
        fs::create_dir_all(root.join("src")).unwrap();
        fs::create_dir_all(&out_dir).unwrap();
        fs::write(root.join("index.html"), "<html><body>ok</body></html>").unwrap();
        fs::write(
            root.join("src/App.tsx"),
            "import { useState } from 'react';\nexport const x = useState;\n",
        )
        .unwrap();

        let meta_v1 = serde_json::json!({
            "hash": "1111111111111111",
            "sharedFile": null,
            "optimized": {
                "react": { "file": "react-11111111.js", "needsInterop": true }
            },
            "warnings": []
        });
        fs::write(out_dir.join("_metadata.json"), meta_v1.to_string()).unwrap();

        let cfg = serde_json::json!({
            "mode": "vite",
            "port": 0,
            "allowLan": false,
            "rootDir": root.to_str().unwrap(),
            "watch": false,
        })
        .to_string();
        let cfg_c = CString::new(cfg).unwrap();
        let mut port: u16 = 0;
        let rc = unsafe {
            vibearbor_runtime_start_dev_server(
                cfg_c.as_ptr(),
                None,
                None,
                ptr::null_mut(),
                &mut port,
                ptr::null_mut(),
            )
        };
        assert_eq!(rc, 0);

        let fetch_app = || -> String {
            let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let req = format!(
                "GET /src/App.tsx HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"
            );
            s.write_all(req.as_bytes()).unwrap();
            let (h, b) = read_single_http_response(&mut s);
            assert!(h.starts_with("HTTP/1.1 200 OK\r\n"));
            String::from_utf8_lossy(&b).into_owned()
        };

        let body1 = fetch_app();
        assert!(body1.contains("react-11111111.js"), "body1={body1}");

        // Update `_metadata.json` with a new hash without modifying `src/App.tsx`
        std::thread::sleep(Duration::from_millis(20));
        let meta_v2 = serde_json::json!({
            "hash": "2222222222222222",
            "sharedFile": null,
            "optimized": {
                "react": { "file": "react-22222222.js", "needsInterop": true }
            },
            "warnings": []
        });
        fs::write(out_dir.join("_metadata.json"), meta_v2.to_string()).unwrap();

        let body2 = fetch_app();
        assert!(
            body2.contains("react-22222222.js"),
            "expected stale MODULE_LRU entry to be invalidated after _metadata.json change, got: {body2}"
        );

        vibearbor_runtime_stop_http_server();
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn oxc_svgr_handles_style_script_cdata_and_braces() {
        let svg = r#"<svg viewBox="0 0 24 24">
            <style>.cls{fill:red}</style>
            <style type="text/css"><![CDATA[.cls2 > path { stroke: blue; }]]></style>
            <script>alert("xss"); const x = { a: 1 };</script>
            <text x="0" y="10">hi {user} <![CDATA[1 < 2]]></text>
            <path class="cls" d="M0 0h10" />
        </svg>"#;
        let res = oxc_engine::transform_module(svg, "Icon.svg", "svgr", None);
        assert_eq!(res.exit_code, 0, "error={:?}", res.error);
        let code = res.code.unwrap();
        assert!(!code.contains("alert("), "script tag was not stripped: {code}");
        assert!(code.contains(".cls{fill:red}"), "missing style css: {code}");
        assert!(code.contains(".cls2 > path { stroke: blue; }"), "missing cdata style css: {code}");
        assert!(code.contains("1 < 2"), "missing cdata text: {code}");
    }

    #[test]
    fn multi_server_auto_increment_isolated_hmr_and_per_port_stop() {
        let _guard = TEST_SERVER_MUTEX.lock().unwrap();
        vibearbor_runtime_stop_http_server();

        let root_a = temp_test_dir("multi-a");
        let root_b = temp_test_dir("multi-b");
        fs::write(root_a.join("index.html"), "<html><body>WORKSPACE_A</body></html>").unwrap();
        fs::write(root_b.join("index.html"), "<html><body>WORKSPACE_B</body></html>").unwrap();

        // Find a consecutive free port pair (base_port, base_port + 1).
        let base_port: u16 = {
            let mut found = None;
            for _ in 0..64 {
                let l1 = std::net::TcpListener::bind(("127.0.0.1", 0)).unwrap();
                let p = l1.local_addr().unwrap().port();
                if p < 65520 {
                    if let Ok(l2) = std::net::TcpListener::bind(("127.0.0.1", p + 1)) {
                        drop(l2);
                        drop(l1);
                        found = Some(p);
                        break;
                    }
                }
            }
            if found.is_none() {
                for p in 49200..49400 {
                    if let Ok(l1) = std::net::TcpListener::bind(("127.0.0.1", p)) {
                        if let Ok(l2) = std::net::TcpListener::bind(("127.0.0.1", p + 1)) {
                            drop(l2);
                            drop(l1);
                            found = Some(p);
                            break;
                        }
                    }
                }
            }
            found.expect("should find two consecutive free loopback ports")
        };

        let cfg_a = serde_json::json!({
            "mode": "vite",
            "port": base_port,
            "allowLan": false,
            "rootDir": root_a.to_str().unwrap(),
            "watch": false,
            "replaceExisting": false,
            "autoIncrementPort": true,
        })
        .to_string();
        let cfg_b = serde_json::json!({
            "mode": "vite",
            "port": base_port,
            "allowLan": false,
            "rootDir": root_b.to_str().unwrap(),
            "watch": false,
            "replaceExisting": false,
            "autoIncrementPort": true,
        })
        .to_string();

        let (port_a, port_b) = std::thread::scope(|s| {
            let h1 = s.spawn(|| {
                let c = CString::new(cfg_a).unwrap();
                let mut p: u16 = 0;
                let rc = unsafe {
                    vibearbor_runtime_start_dev_server(
                        c.as_ptr(),
                        None,
                        None,
                        ptr::null_mut(),
                        &mut p,
                        ptr::null_mut(),
                    )
                };
                assert_eq!(rc, 0);
                p
            });
            let h2 = s.spawn(|| {
                let c = CString::new(cfg_b).unwrap();
                let mut p: u16 = 0;
                let rc = unsafe {
                    vibearbor_runtime_start_dev_server(
                        c.as_ptr(),
                        None,
                        None,
                        ptr::null_mut(),
                        &mut p,
                        ptr::null_mut(),
                    )
                };
                assert_eq!(rc, 0);
                p
            });
            (h1.join().unwrap(), h2.join().unwrap())
        });

        assert_ne!(port_a, port_b);
        let mut ports = [port_a, port_b];
        ports.sort_unstable();
        assert_eq!(ports, [base_port, base_port + 1]);

        let fetch_root = |port: u16| -> (String, String) {
            let mut s = TcpStream::connect(("127.0.0.1", port)).unwrap();
            s.set_read_timeout(Some(Duration::from_secs(2))).unwrap();
            let req = format!(
                "GET / HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: close\r\n\r\n"
            );
            s.write_all(req.as_bytes()).unwrap();
            let (h, b) = read_single_http_response(&mut s);
            (h, String::from_utf8_lossy(&b).into_owned())
        };

        let (ha, ba) = fetch_root(port_a);
        let (hb, bb) = fetch_root(port_b);
        assert!(ha.starts_with("HTTP/1.1 200 OK\r\n"), "ha={ha}");
        assert!(hb.starts_with("HTTP/1.1 200 OK\r\n"), "hb={hb}");
        assert!(ba.contains("WORKSPACE_A"), "ba={ba}");
        assert!(bb.contains("WORKSPACE_B"), "bb={bb}");

        // 2. Per-port HMR isolation
        let stop = std::sync::atomic::AtomicBool::new(false);
        assert_eq!(vibearbor_runtime_hmr_client_count_on_port(port_a), 0);
        assert_eq!(vibearbor_runtime_hmr_client_count_on_port(port_b), 0);

        let mut ws_a = ws_handshake(port_a, "/__vibearbor_hmr");
        let mut ws_b = ws_handshake(port_b, "/__vibearbor_hmr");
        assert_eq!(
            String::from_utf8(ws::read_frame(&mut ws_a, &stop, false).unwrap().payload).unwrap(),
            r#"{"type":"connected"}"#
        );
        assert_eq!(
            String::from_utf8(ws::read_frame(&mut ws_b, &stop, false).unwrap().payload).unwrap(),
            r#"{"type":"connected"}"#
        );
        assert_eq!(vibearbor_runtime_hmr_client_count_on_port(port_a), 1);
        assert_eq!(vibearbor_runtime_hmr_client_count_on_port(port_b), 1);
        assert_eq!(vibearbor_runtime_hmr_client_count(), 2);

        let msg_a = CString::new(r#"{"type":"full-reload","paths":["a.ts"]}"#).unwrap();
        unsafe { vibearbor_runtime_hmr_broadcast_on_port(port_a, msg_a.as_ptr()) };

        let frame_a = ws::read_frame(&mut ws_a, &stop, false).unwrap();
        assert_eq!(
            String::from_utf8(frame_a.payload).unwrap(),
            r#"{"type":"full-reload","paths":["a.ts"]}"#
        );

        // ws_b must NOT receive port_a's HMR broadcast
        ws_b.set_read_timeout(Some(Duration::from_millis(120))).unwrap();
        let mut peek = [0u8; 8];
        let b_read = ws_b.read(&mut peek);
        assert!(
            matches!(b_read, Err(ref e) if e.kind() == std::io::ErrorKind::WouldBlock || e.kind() == std::io::ErrorKind::TimedOut),
            "port_b WS client should not receive port_a HMR message, got {b_read:?}"
        );
        ws_b.set_read_timeout(Some(Duration::from_secs(2))).unwrap();

        // notify_files_changed_on_port should not panic or fail
        let notify_c = CString::new(r#"["index.html"]"#).unwrap();
        unsafe { vibearbor_runtime_notify_files_changed_on_port(port_a, notify_c.as_ptr()) };

        send_masked_ws_frame(&mut ws_a, 0x8, &1000u16.to_be_bytes());
        send_masked_ws_frame(&mut ws_b, 0x8, &1000u16.to_be_bytes());
        drop(ws_a);
        drop(ws_b);

        // 3. Stop only port_a; port_b continues serving HTTP 200
        vibearbor_runtime_stop_http_server_on_port(port_a);
        assert!(TcpStream::connect(("127.0.0.1", port_a)).is_err());

        let (hb2, bb2) = fetch_root(port_b);
        assert!(hb2.starts_with("HTTP/1.1 200 OK\r\n"), "hb2={hb2}");
        assert!(bb2.contains("WORKSPACE_B"), "bb2={bb2}");

        vibearbor_runtime_stop_http_server();
        let _ = fs::remove_dir_all(&root_a);
        let _ = fs::remove_dir_all(&root_b);
    }

    #[cfg(feature = "full-tooling")]
    #[test]
    fn full_tooling_ffi_transform_module_ex_hoists_mocks() {
        let src = CString::new(
            r#"
            import { greet } from "./greet";
            const x = vi.hoisted(() => "ok");
            vi.mock("./greet", () => ({ greet: () => x }));
            export const out = greet();
            "#,
        )
        .unwrap();
        let file = CString::new("ffi_hoist.test.ts").unwrap();
        let mode = CString::new("test_worker_cjs").unwrap();
        let opts = CString::new(r#"{"hoistMocks":true}"#).unwrap();

        let res = unsafe {
            vibearbor_runtime_transform_module_ex(
                src.as_ptr(),
                file.as_ptr(),
                mode.as_ptr(),
                opts.as_ptr(),
            )
        };
        assert_eq!(res.exit_code, 0);
        let code = read_c_str_owned(res.code_utf8);
        assert!(code.find("vi.hoisted").unwrap() < code.find("vi.mock").unwrap());
        assert!(code.find("vi.mock").unwrap() < code.find("require(\"./greet\")").unwrap());
        unsafe { vibearbor_transform_result_free(res) };
    }
}
