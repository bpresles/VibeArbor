//! VibeArbor iOS native runtime C ABI implementation matching `Native/include/vibearbor_ffi.h`.

#[path = "../../vibearbor-ffi-smoke/src/http.rs"]
mod http;
#[path = "../../vibearbor-ffi-smoke/src/ws.rs"]
mod ws;

pub mod oxc_engine;
pub mod tailwind_scan;
pub mod tar_extract;

use std::ffi::{c_char, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::{Path, PathBuf};
use std::ptr;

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
    }));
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
}
